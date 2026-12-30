import CryptoKit
import Foundation

final class TransferFileSender {
    let id: UUID
    let source: TransferSource
    let window: UInt64
    let pacingID = UUID()
    var pacingPending = false
    private(set) var sent: UInt64
    private(set) var acknowledged: UInt64
    private var digest: SHA256?

    init(id: UUID, source: TransferSource, offset: UInt64, window: UInt32, checksums: Bool) throws {
        guard offset <= source.size, window > 0, window <= FileTransferControl.windowBytes else {
            throw DeskError.invalid("文件偏移或传输窗口无效")
        }
        self.id = id
        self.source = source
        self.window = UInt64(window)
        sent = offset
        acknowledged = offset
        digest = checksums ? try source.hashPrefix(offset) : nil
    }

    var available: Int {
        Int(min(UInt64(128 * 1024), source.size - sent, window - (sent - acknowledged)))
    }

    var fullyAcknowledged: Bool { acknowledged == source.size }

    func nextMessage(maximumBytes: Int = FileTransferDataFrame.maximumChunkBytes) throws -> Message {
        let data = try source.read(offset: sent, count: min(available, maximumBytes))
        let frame = FileTransferDataFrame(transferID: id, offset: sent, bytes: data)
        digest?.update(data: data)
        sent += UInt64(frame.bytes.count)
        return try frame.message()
    }

    var checksum: Data? { digest.map { Data($0.finalize()) } }

    func acknowledge(_ offset: UInt64) throws {
        guard offset >= acknowledged, offset <= sent else { throw DeskError.invalid("文件确认偏移无效") }
        acknowledged = offset
    }
}

public struct FileDistributionRequest: Identifiable, Sendable {
    public let id: UUID
    public let clientName: String
    public let destination: String?
    public let itemCount: Int
}

/// Admits only peers with the standalone ALPN. Policy and pairing admission are owned by the listener.
public final class FileTransferHost: @unchecked Sendable {
    public enum UnattendedAccess: Sendable {
        case unconfigured, denied
        case session(valid: @Sendable () -> Bool)
        case granted(directory: String, read: Bool, write: Bool, valid: @Sendable () -> Bool)
    }

    private struct UploadRequest: Equatable {
        let directory: String
        let path: String
        let size: UInt64
        let modifiedAt: Double?
        let overwrite: Bool
    }

    private final class Session {
        let id = UUID()
        let peer: Peer
        var welcomed = false
        var distribution = false
        var checksums = false
        var revoking = false
        var clientName = ""
        var distributionRequest: FileDistributionRequest?
        var approvedFiles: FileTransferFileSystem?
        var upload: (id: UUID, request: UploadRequest, partial: TransferPartial)?
        var download: TransferFileSender?
        var lastInactiveID: UUID?
        let unattendedAccess: @Sendable () -> UnattendedAccess
        var scopedFiles: FileTransferFileSystem?
        var scopedDirectory: String?
        var readAllowed = true
        var writeAllowed = true
        var unattendedValid: (@Sendable () -> Bool)?

        init(_ peer: Peer, unattendedAccess: @escaping @Sendable () -> UnattendedAccess) {
            self.peer = peer
            self.unattendedAccess = unattendedAccess
        }
    }

    private let queue = DispatchQueue(label: "quietdesk.files.host", qos: .utility)
    private let hostName: String
    private let scope: FileTransferAccessScope
    private let files: FileTransferFileSystem
    private let traffic: PortMappingTraffic?
    private let approveDistribution: (@Sendable (FileDistributionRequest, @escaping @Sendable (String?) -> Void) -> Void)?
    private let onDistributionApproved: (@Sendable (UUID, String) -> Void)?
    private let onDistributionClosed: (@Sendable (UUID) -> Void)?
    private let availableCapacity: (@Sendable (URL) -> UInt64?)?
    private let onActiveSessionsChanged: (@Sendable (Int) -> Void)?
    private var sessions: [UUID: Session] = [:]
    private var completed: [UUID: (request: UploadRequest, path: String)] = [:]
    private var completedIDs: [UUID] = []
    private let lifecycleLock = NSLock()
    private var stopped = false
    private var isStopped: Bool { lifecycleLock.withLock { stopped } }

    public init(scope: FileTransferAccessScope, hostName: String = ProcessInfo.processInfo.hostName,
                traffic: PortMappingTraffic? = nil, availableCapacity: (@Sendable (URL) -> UInt64?)? = nil,
                approveDistribution: (@Sendable (FileDistributionRequest, @escaping @Sendable (String?) -> Void) -> Void)? = nil,
                onDistributionApproved: (@Sendable (UUID, String) -> Void)? = nil,
                onDistributionClosed: (@Sendable (UUID) -> Void)? = nil,
                onActiveSessionsChanged: (@Sendable (Int) -> Void)? = nil) {
        self.hostName = String(hostName.prefix(128))
        self.scope = scope
        files = FileTransferFileSystem(scope: scope, availableCapacity: availableCapacity)
        self.traffic = traffic
        self.availableCapacity = availableCapacity
        self.approveDistribution = approveDistribution
        self.onDistributionApproved = onDistributionApproved
        self.onDistributionClosed = onDistributionClosed
        self.onActiveSessionsChanged = onActiveSessionsChanged
    }

    /// Call synchronously within the admitted peer's onReady.
    public func accept(_ peer: Peer, unattendedAccess: @escaping @Sendable () -> UnattendedAccess = { .unconfigured }) {
        guard peer.prepareForFileTransfer() else {
            peer.close("未协商独立文件传输通道")
            return
        }
        let session = Session(peer, unattendedAccess: unattendedAccess)
        let id = session.id
        peer.onMessage = nil
        peer.onMessageHandled = { [weak self, weak session] message, done in
            self?.queue.async { [weak self, weak session] in
                guard let self, let session, self.sessions[id] === session, !self.isStopped else { return }
                do {
                    if try self.receive(message, session: session, processed: done) { done() }
                } catch {
                    self.remove(id, reason: error.localizedDescription)
                }
            }
        }
        peer.onClose = { [weak self] reason in
            self?.queue.async { [weak self] in self?.remove(id, reason: reason) }
        }
        queue.async { [self, session] in
            guard !isStopped, sessions.count < 16 else { peer.close("文件传输服务不可用或连接已满"); return }
            sessions[id] = session
            queue.asyncAfter(deadline: .now() + 10) { [weak self, weak session] in
                guard let session, !session.welcomed else { return }
                self?.remove(id, reason: "文件传输握手超时")
            }
        }
    }

    public func refreshUnattendedAccess() {
        queue.async { [self] in
            let invalid = sessions.values.filter { $0.unattendedValid?() == false }.map(\.id)
            for id in invalid { remove(id, reason: "无人值守授权已结束") }
        }
    }

    private func monitorUnattendedAccess(_ session: Session) {
        queue.asyncAfter(deadline: .now() + 1) { [weak self, weak session] in
            guard let self, let session, sessions[session.id] === session, !isStopped else { return }
            if session.unattendedValid?() == true { monitorUnattendedAccess(session) }
            else { remove(session.id, reason: "无人值守授权已结束") }
        }
    }

    public func stop() {
        let wasRunning = lifecycleLock.withLock {
            let wasRunning = !stopped
            stopped = true
            return wasRunning
        }
        guard wasRunning else { return }
        queue.async { [self] in
            for id in Array(sessions.keys) { remove(id, reason: "文件传输服务已关闭") }
        }
    }

    public func revokeDistribution(_ id: UUID) {
        queue.async { [self] in
            guard let session = sessions.values.first(where: { $0.distributionRequest?.id == id }) else { return }
            let reason = "接收端已撤销分发批准"
            session.revoking = true
            guard let message = try? FileTransferControl.distributionRevoked(reason: reason).message() else {
                remove(session.id, reason: reason)
                return
            }
            let sessionID = session.id
            session.peer.send(message) { [weak self] _ in
                self?.queue.async { [weak self] in self?.remove(sessionID, reason: reason) }
            }
        }
    }

    private func receive(_ message: Message, session: Session, processed: @escaping () -> Void) throws -> Bool {
        if session.revoking { return true }
        guard session.unattendedValid?() != false else { throw DeskError.invalid("无人值守授权已结束") }
        if message.kind == .fileData, session.welcomed {
            let frame = try FileTransferDataFrame.read(message)
            if let upload = session.upload, upload.id == frame.transferID {
                try transfer(frame.transferID, in: session) {
                    try upload.partial.write(frame)
                    try send(.uploadAck(transferID: upload.id, receivedOffset: upload.partial.offset), to: session)
                }
            } else if session.lastInactiveID != frame.transferID {
                throw DeskError.invalid("未请求的上传数据")
            }
            return true
        }
        let control = try FileTransferControl.read(message, fromClient: true)
        guard session.welcomed else {
            guard case let .hello(version, name, _, distribution, checksums, unattendedV1) = control, version == FileTransferControl.version,
                  name.utf8.count <= 512 else {
                let response = try FileTransferControl.rejected(reason: "文件传输协议版本不兼容").message()
                session.peer.send(response) { [weak session] _ in session?.peer.close("文件传输握手失败") }
                return false
            }
            switch session.unattendedAccess() {
            case .unconfigured: break
            case .session(let valid):
                guard valid() else { throw DeskError.invalid("无人值守授权已结束") }
                session.unattendedValid = valid
                monitorUnattendedAccess(session)
            case .denied:
                guard distribution == true, unattendedV1 != true else {
                    throw DeskError.invalid("此设备未获当前的无人值守文件授权")
                }
            case .granted(let directory, let read, let write, let valid):
                if unattendedV1 == true {
                    guard valid(), read || write else { throw DeskError.invalid("无人值守授权已结束") }
                    let path = try files.checkedDirectoryPath(directory)
                    session.scopedDirectory = path
                    session.scopedFiles = FileTransferFileSystem(scope: .directoryOnly(URL(fileURLWithPath: path)),
                                                                 availableCapacity: availableCapacity)
                    session.readAllowed = read
                    session.writeAllowed = write
                    session.unattendedValid = valid
                    monitorUnattendedAccess(session)
                } else if distribution != true {
                    throw DeskError.invalid("此设备需要新版文件传输客户端")
                }
            }
            session.welcomed = true
            session.distribution = distribution == true
            session.checksums = checksums == true
            session.clientName = String(name.unicodeScalars.filter {
                $0.properties.generalCategory != .control && $0.properties.generalCategory != .format
            })
            onActiveSessionsChanged?(sessions.values.filter(\.welcomed).count)
            #if os(macOS)
            let platform = "macOS"
            #else
            let platform = "iOS"
            #endif
            try send(.welcome(serverVersion: FileTransferControl.version, hostName: hostName, platform: platform,
                              scopeTitle: session.scopedDirectory ?? scope.title,
                              distribution: session.distribution && (session.unattendedValid != nil || approveDistribution != nil) ? true : nil,
                              checksums: session.checksums ? true : nil), to: session)
            return true
        }
        if case let .requestDistribution(id, destination, count) = control {
            try operation(id, in: session) { try requestDistribution(id, destination: destination, count: count, in: session) }
            return true
        }
        let files: FileTransferFileSystem
        if session.distribution {
            guard let approved = session.approvedFiles else { throw DeskError.invalid("接收端尚未批准分发") }
            switch control {
            case .uploadBegin(_, _, _, _, _, _, false), .uploadFinish, .transferStop, .discardUpload, .ensureDirectory:
                break
            default: throw DeskError.invalid("分发授权仅允许接收文件及清理未完成传输")
            }
            files = approved
        } else { files = session.scopedFiles ?? self.files }
        switch control {
        case .listDirectory(_, let path, _) where path.isEmpty:
            break
        case .statTree(let id, _):
            if !session.readAllowed {
                try send(.operationFailed(requestID: id, message: "此设备未获文件读取授权"), to: session)
                return true
            }
        case .downloadBegin, .downloadAck:
            guard session.readAllowed else { throw DeskError.invalid("此设备未获文件读取授权") }
        case .createDirectory, .ensureDirectory, .uploadBegin, .uploadFinish, .discardUpload:
            guard session.writeAllowed else { throw DeskError.invalid("此设备未获文件写入授权") }
        default: break
        }
        switch control {
        case let .listDirectory(id, path, paged):
            do {
                if !session.readAllowed, !path.isEmpty {
                    guard let root = session.scopedDirectory, path == root else {
                        throw DeskError.invalid("此设备未获文件读取授权")
                    }
                    _ = try files.checkedDirectoryPath(root)
                    try send(.directoryListing(requestID: id, path: root,
                        displayName: (root as NSString).lastPathComponent, parentPath: "",
                        isVirtualRoot: false, entries: [], truncated: false), to: session)
                    return true
                }
                let listing = try files.listDirectory(path, paged: paged == true)
                let ranges = try directoryPages(listing, paged: paged == true)
                sendDirectory(listing, ranges: ranges, index: 0, requestID: id, to: session, processed: processed)
                return false
            } catch {
                try send(.operationFailed(requestID: id, message: error.localizedDescription), to: session)
            }
        case let .createDirectory(id, parent, name):
            try operation(id, in: session) {
                let entry = try files.createDirectory(parentPath: parent, name: name)
                try send(.directoryCreated(requestID: id, entry: entry), to: session)
            }
        case let .ensureDirectory(id, parent, name):
            try operation(id, in: session) {
                try files.ensureDirectory(parentPath: parent, name: name)
                let entry = try FileTransferPath.appending(parent, relativePath: name)
                try send(.directoryCreated(requestID: id, entry: .init(name: name, path: entry, kind: .directory,
                                                                        typeLabel: "文件夹")), to: session)
            }
        case let .statTree(id, path):
            do {
                let manifest = try files.statTree(path)
                try sendManifest(manifest, requestID: id, to: session, processed: processed)
                return false
            } catch {
                try send(.operationFailed(requestID: id, message: error.localizedDescription), to: session)
            }
        case let .uploadBegin(id, directory, path, size, date, resume, overwrite):
            let request = UploadRequest(directory: directory, path: path, size: size, modifiedAt: date, overwrite: overwrite)
            try transfer(id, in: session) { try beginUpload(id, request: request, resume: resume, files: files, in: session) }
        case let .uploadFinish(id, checksum):
            try transfer(id, in: session) {
                guard let upload = session.upload, upload.id == id else {
                    if session.lastInactiveID == id { return }
                    throw DeskError.invalid("找不到上传任务")
                }
                guard !session.checksums || checksum != nil else { throw DeskError.invalid("缺少文件校验值") }
                let path = try upload.partial.finish(checksum: session.checksums ? checksum : nil)
                completed[id] = (upload.request, path)
                completedIDs.append(id)
                if completedIDs.count > 512 { completed.removeValue(forKey: completedIDs.removeFirst()) }
                session.upload = nil
                session.lastInactiveID = id
                try send(.transferCompleted(transferID: id, finalPath: path, bytes: upload.partial.total), to: session)
            }
        case let .downloadBegin(id, path, offset, window):
            try transfer(id, in: session) {
                try requireIdle(session)
                let source = try files.openRead(path)
                let sender = try TransferFileSender(id: id, source: source, offset: offset, window: window,
                                                    checksums: session.checksums)
                session.download = sender
                try send(.downloadReady(transferID: id, totalBytes: source.size, resumeOffset: offset,
                                        modifiedAt: source.modifiedAt), to: session)
                try pump(sender, in: session)
            }
        case let .downloadAck(id, offset):
            try transfer(id, in: session) {
                guard let sender = session.download, sender.id == id else {
                    if session.lastInactiveID == id { return }
                    throw DeskError.invalid("找不到下载任务")
                }
                try sender.acknowledge(offset)
                try pump(sender, in: session)
            }
        case let .transferStop(id, delete):
            var failure: String?
            if let upload = session.upload, upload.id == id {
                session.upload = nil
                do { try upload.partial.stop(delete: delete) }
                catch { failure = error.localizedDescription }
            }
            if let sender = session.download, sender.id == id { stopDownload(sender, in: session) }
            session.lastInactiveID = id
            try send(.transferStopped(transferID: id, failure: failure), to: session)
        case let .discardUpload(id, directory, path):
            try transfer(id, in: session) {
                try requireIdle(session)
                try files.discardPartial(id: id, directory: directory, relativePath: path)
                try send(.transferStopped(transferID: id), to: session)
            }
        default:
            throw DeskError.invalid("无效的文件传输请求")
        }
        return true
    }

    private func requestDistribution(_ id: UUID, destination: String?, count: Int, in session: Session) throws {
        guard session.distribution, session.distributionRequest == nil, session.approvedFiles == nil,
              (1...1_000).contains(count) else { throw DeskError.invalid("分发批准请求无效") }
        if session.unattendedValid != nil {
            guard session.writeAllowed else { throw DeskError.invalid("此设备未获文件写入授权") }
            let root: String
            if let scopedDirectory = session.scopedDirectory {
                root = scopedDirectory
            } else if case .directoryOnly(let folder) = scope {
                root = folder.path
            } else {
                root = URL(fileURLWithPath: NSHomeDirectory()).appendingPathComponent("Downloads").path
            }
            let path = try (session.scopedFiles ?? files).checkedDirectoryPath(destination ?? root)
            try send(.distributionApproved(requestID: id, destination: path), to: session)
            session.approvedFiles = FileTransferFileSystem(scope: .directoryOnly(URL(fileURLWithPath: path)),
                                                            availableCapacity: availableCapacity)
            return
        }
        guard let approveDistribution else { throw DeskError.invalid("分发批准请求无效") }
        let requested = try destination.map(files.checkedDirectoryPath)
        // A local identifier keeps requests from different peers independent.
        let request = FileDistributionRequest(id: UUID(), clientName: session.clientName, destination: requested, itemCount: count)
        session.distributionRequest = request
        let sessionID = session.id
        approveDistribution(request) { [weak self] selected in
            self?.queue.async { [weak self] in
                guard let self, let session = self.sessions[sessionID],
                      !self.isStopped, !session.revoking, session.approvedFiles == nil else { return }
                do {
                    try self.operation(id, in: session) {
                        guard let selected else { throw DeskError.invalid("接收端拒绝了分发请求") }
                        let path = try self.files.checkedDirectoryPath(selected)
                        guard requested == nil || requested == path else { throw DeskError.invalid("请选择请求中的映射目录") }
                        let scoped = FileTransferFileSystem(scope: .directoryOnly(URL(fileURLWithPath: path)),
                                                            availableCapacity: self.availableCapacity)
                        try self.send(.distributionApproved(requestID: id, destination: path), to: session)
                        session.approvedFiles = scoped
                        self.onDistributionApproved?(request.id, path)
                    }
                } catch { self.remove(session.id, reason: error.localizedDescription) }
            }
        }
    }

    private func beginUpload(_ id: UUID, request: UploadRequest, resume: Bool,
                             files: FileTransferFileSystem, in session: Session) throws {
        try requireIdle(session)
        if session.scopedFiles != nil { _ = try files.checkedDirectoryPath(request.directory) }
        if let prior = completed[id] {
            guard resume, prior.request == request else { throw DeskError.invalid("上传任务标识已使用") }
            try send(.transferCompleted(transferID: id, finalPath: prior.path, bytes: request.size), to: session)
            return
        }
        let partial = try files.openPartial(id: id, directory: request.directory, relativePath: request.path,
                                            bytes: request.size, modifiedAt: request.modifiedAt, resume: resume,
                                            overwrite: request.overwrite)
        session.upload = (id, request, partial)
        session.lastInactiveID = nil
        try send(.uploadReady(transferID: id, resumeOffset: partial.offset, windowBytes: FileTransferControl.windowBytes), to: session)
    }

    private func requireIdle(_ session: Session) throws {
        guard session.upload == nil, session.download == nil else { throw DeskError.invalid("此连接已有文件正在传输") }
    }

    private func pump(_ sender: TransferFileSender, in session: Session) throws {
        guard session.unattendedValid?() != false else { throw DeskError.invalid("无人值守授权已结束") }
        if sender.fullyAcknowledged {
            try sender.source.verifyUnchanged()
            stopDownload(sender, in: session)
            try send(.downloadEOF(transferID: sender.id, sha256: sender.checksum), to: session)
        } else if sender.available > 0, let traffic {
            guard !sender.pacingPending else { return }
            sender.pacingPending = true
            let chunk = min(sender.available, traffic.fileChunkBytes)
            traffic.submit(owner: sender.pacingID, bytes: chunk, incoming: false) { [weak self, weak session, weak sender] in
                self?.queue.async { [weak self, weak session, weak sender] in
                    guard let self, let session, let sender, session.download === sender, !self.isStopped else { return }
                    sender.pacingPending = false
                    do {
                        guard session.unattendedValid?() != false else { throw DeskError.invalid("无人值守授权已结束") }
                        try self.transfer(sender.id, in: session) {
                            session.peer.send(try sender.nextMessage(maximumBytes: chunk))
                            try self.pump(sender, in: session)
                        }
                    } catch { self.remove(session.id, reason: error.localizedDescription) }
                }
            }
        } else {
            while sender.available > 0 { session.peer.send(try sender.nextMessage()) }
        }
    }

    private func stopDownload(_ sender: TransferFileSender, in session: Session) {
        traffic?.cancel(owner: sender.pacingID)
        session.download = nil
        session.lastInactiveID = sender.id
    }

    private func directoryPages(_ listing: FileDirectoryListing, paged: Bool) throws -> [Range<Int>] {
        guard paged else { return [listing.entries.indices] }
        let limit = FileTransferControl.maximumResponseBytes - 2048 - listing.path.utf8.count * 4
        let encoder = JSONEncoder()
        var ranges: [Range<Int>] = []
        var start = 0, remaining = limit
        for (index, row) in listing.entries.enumerated() {
            let size = try encoder.encode(row).count + 1
            guard size <= limit else { throw DeskError.invalid("目录项目过大") }
            if size > remaining {
                ranges.append(start..<index)
                start = index
                remaining = limit
            }
            remaining -= size
        }
        ranges.append(start..<listing.entries.count)
        return ranges
    }

    // Backpressure is per frame. Never queue a complete large directory on
    // the socket, and recheck authorization between frames.
    private func sendDirectory(_ listing: FileDirectoryListing, ranges: [Range<Int>], index: Int, requestID: UUID,
                               to session: Session, processed: @escaping () -> Void) {
        guard sessions[session.id] === session, !isStopped else { return }
        guard !session.revoking, session.unattendedValid?() != false,
              session.readAllowed || listing.isVirtualRoot else {
            remove(session.id, reason: "文件浏览授权已结束")
            return
        }
        let final = index == ranges.count - 1
        let entries = Array(listing.entries[ranges[index]])
        let control: FileTransferControl = final
            ? .directoryListing(requestID: requestID, path: listing.path, displayName: listing.displayName,
                parentPath: listing.parentPath, isVirtualRoot: listing.isVirtualRoot, entries: entries, truncated: listing.truncated)
            : .directoryPage(requestID: requestID, offset: ranges[index].lowerBound, entries: entries)
        do {
            session.peer.send(try control.message()) { [weak self, weak session] sent in
                guard sent else { return }
                if final { processed(); return }
                self?.queue.async { [weak self, weak session] in
                    guard let session else { return }
                    self?.sendDirectory(listing, ranges: ranges, index: index + 1, requestID: requestID,
                                        to: session, processed: processed)
                }
            }
        } catch { remove(session.id, reason: error.localizedDescription) }
    }

    private func sendManifest(_ manifest: FileTreeManifest, requestID: UUID, to session: Session,
                              processed: @escaping () -> Void) throws {
        let encoder = JSONEncoder()
        var bounds: [Range<Int>] = []
        var start = 0
        var pageBytes = 0
        for (index, entry) in manifest.entries.enumerated() {
            let bytes = try encoder.encode(entry).count + 1
            if pageBytes + bytes > FileTransferControl.maximumResponseBytes - 2048 {
                bounds.append(start..<index)
                start = index
                pageBytes = 0
            }
            pageBytes += bytes
        }
        bounds.append(start..<manifest.entries.count)
        guard session.unattendedValid?() != false else { throw DeskError.invalid("无人值守授权已结束") }
        if bounds.count == 1 {
            let frame = try FileTransferControl.treeManifest(requestID: requestID, rootName: manifest.rootName,
                                                             entries: manifest.entries).message()
            session.peer.send(frame) { _ in processed() }
            return
        }
        sendManifestPage(manifest, ranges: bounds, index: 0, requestID: requestID, to: session, processed: processed)
    }

    private func sendManifestPage(_ manifest: FileTreeManifest, ranges: [Range<Int>], index: Int, requestID: UUID,
                                  to session: Session, processed: @escaping () -> Void) {
        guard sessions[session.id] === session, !isStopped else { return }
        guard session.unattendedValid?() != false else {
            remove(session.id, reason: "无人值守授权已结束")
            return
        }
        let final = index == ranges.count - 1
        do {
            let frame = try FileTransferControl.treeManifestPage(requestID: requestID, rootName: manifest.rootName,
                entries: Array(manifest.entries[ranges[index]]), final: final).message()
            session.peer.send(frame) { [weak self, weak session] sent in
                guard sent else { return }
                if final { processed(); return }
                self?.queue.async { [weak self, weak session] in
                    guard let session else { return }
                    self?.sendManifestPage(manifest, ranges: ranges, index: index + 1, requestID: requestID,
                                           to: session, processed: processed)
                }
            }
        } catch { remove(session.id, reason: error.localizedDescription) }
    }

    private func send(_ control: FileTransferControl, to session: Session) throws {
        guard session.unattendedValid?() != false else { throw DeskError.invalid("无人值守授权已结束") }
        session.peer.send(try control.message())
    }

    private func operation(_ id: UUID, in session: Session, _ body: () throws -> Void) throws {
        do { try body() }
        catch { try send(.operationFailed(requestID: id, message: error.localizedDescription), to: session) }
    }

    private func transfer(_ id: UUID, in session: Session, _ body: () throws -> Void) throws {
        do { try body() }
        catch {
            if let upload = session.upload, upload.id == id {
                try? upload.partial.stop(delete: false)
                session.upload = nil
            }
            if let sender = session.download, sender.id == id { stopDownload(sender, in: session) }
            session.lastInactiveID = id
            try send(.transferFailed(transferID: id, message: error.localizedDescription), to: session)
        }
    }

    private func remove(_ id: UUID, reason: String, retryable: Bool = false) {
        guard let session = sessions.removeValue(forKey: id) else { return }
        if let upload = session.upload { try? upload.partial.stop(delete: false); session.upload = nil }
        if let download = session.download { stopDownload(download, in: session) }
        session.peer.close(reason, retryable: retryable)
        if let request = session.distributionRequest { onDistributionClosed?(request.id) }
        if session.welcomed { onActiveSessionsChanged?(sessions.values.filter(\.welcomed).count) }
    }
}
