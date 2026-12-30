import CryptoKit
import Foundation
import Network

public struct FileTransferRemote: Equatable, Sendable {
    public let hostName: String
    public let platform: String
    public let scopeTitle: String
    public let supportsDistribution: Bool
}

public struct FileTransferResult: Equatable, Sendable {
    public let finalPath: String
    public let bytes: UInt64
}

public struct FileTransferProgress: Sendable {
    public let receivedBytes: UInt64
    public let resumeOffset: UInt64
}

public enum FileTransferClientError: LocalizedError, Sendable {
    case disconnected(String, mayTryAlternateRoute: Bool)
    case stopped

    public var errorDescription: String? {
        switch self {
        case .disconnected(let reason, _): reason
        case .stopped: "文件传输已停止"
        }
    }
}

/// A desktop-independent control connection. Directory requests may coexist with one active file stream.
public actor FileTransferClient {
    private enum RequestKind { case listing, directory, manifest, discard, distribution }
    private enum Reply {
        case listing(FileDirectoryListing), directory(FileBrowserEntry), manifest(FileTreeManifest), discarded
        case distribution(String)
    }
    private final class Request {
        let kind: RequestKind
        let reply: CheckedContinuation<Reply, Error>
        var acceptsPages = false
        var directoryEntries: [FileBrowserEntry] = []
        var rootName: String?
        var entries: [FileTreeManifestEntry] = []
        var encodedPathBytes = 0

        init(kind: RequestKind, reply: CheckedContinuation<Reply, Error>) {
            self.kind = kind
            self.reply = reply
        }
    }

    private final class Active {
        enum Direction {
            case upload(TransferSource)
            case download(TransferPartial, expectedModifiedAt: Double?)
        }

        let id: UUID
        let direction: Direction
        let reply: CheckedContinuation<FileTransferResult, Error>
        let progress: @Sendable (FileTransferProgress) -> Void
        let monitorID = UUID()
        var monitorTask: Task<Void, Never>?
        var sender: TransferFileSender?
        var resumeOffset: UInt64?
        var stoppedBy: Error?
        var deletePartial = false
        var stopReplies: [CheckedContinuation<Void, Error>] = []
        var lastActivity = SessionClock.uptime
        var finishing = false
        var lastReport: (bytes: UInt64, time: TimeInterval)?

        init(id: UUID, direction: Direction, reply: CheckedContinuation<FileTransferResult, Error>,
             progress: @escaping @Sendable (FileTransferProgress) -> Void) {
            self.id = id
            self.direction = direction
            self.reply = reply
            self.progress = progress
        }
    }

    private let peer: Peer
    private let name: String
    private let deviceID: UUID?
    private let distribution: Bool
    private let files: FileTransferFileSystem
    private let traffic: PortMappingTraffic?
    private let onDisconnect: @Sendable (FileTransferClientError) -> Void
    private var opening: CheckedContinuation<FileTransferRemote, Error>?
    private var remote: FileTransferRemote?
    private var checksums = false
    private var disconnectError: FileTransferClientError?
    private var requests: [UUID: Request] = [:]
    private var active: Active?

    public init(host: String, port: UInt16, key: PairingKey, clientName: String = ProcessInfo.processInfo.hostName,
                deviceID: UUID? = nil, localScope: FileTransferAccessScope = .userAndVolumes,
                distribution: Bool = false, traffic: PortMappingTraffic? = nil, outboundProxy: OutboundProxy? = nil, onDisconnect: @escaping @Sendable (FileTransferClientError) -> Void = { _ in }) throws {
        let host = host.hasPrefix("[") && host.hasSuffix("]") ? String(host.dropFirst().dropLast()) : host
        guard !host.isEmpty, let port = NWEndpoint.Port(rawValue: port), port != .any else {
            throw DeskError.invalid("远端地址或端口无效")
        }
        let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: [.fileTransfer])
        let endpoint = try outboundProxy?.endpoint(for: host, port: port, using: parameters)
            ?? .hostPort(host: NWEndpoint.Host(host), port: port)
        peer = Peer(connection: NWConnection(to: endpoint, using: parameters), qos: .utility,
                    usesProxy: outboundProxy != nil)
        name = String(clientName.prefix(96))
        self.deviceID = deviceID
        self.distribution = distribution
        files = FileTransferFileSystem(scope: localScope)
        self.traffic = traffic
        self.onDisconnect = onDisconnect
    }

    public func connect() async throws -> FileTransferRemote {
        if let disconnectError { throw disconnectError }
        if let remote { return remote }
        guard opening == nil else { throw DeskError.invalid("文件传输连接正在建立") }
        let hello = try FileTransferControl.hello(clientVersion: FileTransferControl.version, clientName: name, deviceID: deviceID,
                                                  distribution: distribution ? true : nil, checksums: true, unattendedV1: true).message()
        return try await withCheckedThrowingContinuation { continuation in
            opening = continuation
            peer.onReady = { [weak peer] in
                guard let peer else { return }
                guard peer.prepareForFileTransfer() else { peer.close("远端未协商独立文件传输通道"); return }
                peer.send(hello)
            }
            peer.onMessageHandled = { [weak self] message, processed in
                Task { await self?.consume(message, processed: processed) }
            }
            peer.onClose = { [weak self, weak peer] reason in
                let alternate = peer?.allowsUnauthenticatedRouteRetry == true
                let retryable = peer?.closeIsRetryable == true
                // The desktop session already reached this host, so a file handshake that never completes is
                // most likely a host without the file service rather than a wrong address.
                let reason = peer?.closeHandshakeTimedOut == true
                    ? "文件传输连接超时；被控端可能未开启或不支持文件传输" : reason
                Task { await self?.peerClosed(reason, alternate: alternate, retryable: retryable) }
            }
            peer.start()
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(23))
                await self?.checkHelloTimeout()
            }
        }
    }

    public func close() {
        disconnect(.disconnected("文件传输连接已关闭", mayTryAlternateRoute: false))
    }

    private func peerClosed(_ reason: String, alternate: Bool, retryable: Bool) {
        disconnect(.disconnected(reason, mayTryAlternateRoute: alternate || (remote != nil && retryable)))
    }

    private func checkHelloTimeout() {
        guard opening != nil else { return }
        disconnect(.disconnected("等待文件传输服务响应超时；被控端可能未开启或不支持文件传输", mayTryAlternateRoute: true))
    }

    public var supportsVerifiedRecovery: Bool { checksums }

    public func requestDistribution(destination: String?, itemCount: Int) async throws -> String {
        guard distribution, remote?.supportsDistribution == true else {
            throw DeskError.invalid("目标设备不支持批准批量分发")
        }
        let id = UUID()
        guard case .distribution(let approved) = try await request(id,
            .requestDistribution(requestID: id, destination: destination, itemCount: itemCount), kind: .distribution),
            destination == nil || destination == approved else {
            throw DeskError.invalid("目标设备批准的目录与任务不一致")
        }
        return approved
    }

    public func listDirectory(_ path: String, paged: Bool = true) async throws -> FileDirectoryListing {
        let id = UUID()
        guard case .listing(let listing) = try await request(id, .listDirectory(requestID: id, path: path, paged: paged ? true : nil), kind: .listing) else {
            throw DeskError.invalid("文件目录响应无效")
        }
        return listing
    }

    public func createDirectory(parentPath: String, name: String) async throws -> FileBrowserEntry {
        try FileTransferPath.validateName(name)
        let id = UUID()
        guard case .directory(let entry) = try await request(id, .createDirectory(requestID: id, parentPath: parentPath, name: name),
                                                            kind: .directory) else {
            throw DeskError.invalid("新建文件夹响应无效")
        }
        return entry
    }

    public func ensureDirectory(parentPath: String, name: String) async throws {
        try FileTransferPath.validateName(name)
        let id = UUID()
        _ = try await request(id, .ensureDirectory(requestID: id, parentPath: parentPath, name: name), kind: .directory)
    }

    public func statTree(_ path: String) async throws -> FileTreeManifest {
        let id = UUID()
        guard case .manifest(let manifest) = try await request(id, .statTree(requestID: id, sourcePath: path), kind: .manifest) else {
            throw DeskError.invalid("文件清单响应无效")
        }
        return manifest
    }

    public func discardUpload(id: UUID, directory: String, relativePath: String) async throws {
        _ = try await request(id, .discardUpload(transferID: id, destinationDirectory: directory, relativePath: relativePath),
                              kind: .discard)
    }

    public func discardDownload(id: UUID, directory: String, relativePath: String) throws {
        try files.discardPartial(id: id, directory: directory, relativePath: relativePath)
    }

    public func upload(id: UUID, sourcePath: String, destinationDirectory: String, relativePath: String,
                       expectedSize: UInt64, expectedModifiedAt: Double?, resumeIfPartial: Bool = true,
                       overwrite: Bool = false, expectedSHA256: Data? = nil, progress: @escaping @Sendable (FileTransferProgress) -> Void = { _ in })
        async throws -> FileTransferResult {
        try requireIdle()
        let source = try files.openRead(sourcePath)
        guard source.size == expectedSize, expectedModifiedAt == nil || expectedModifiedAt == source.modifiedAt else {
            throw DeskError.invalid("上传源文件已发生变化")
        }
        if let expectedSHA256 {
            guard Data(try source.hashPrefix(source.size).finalize()) == expectedSHA256 else {
                throw DeskError.invalid("上传源文件校验值已变化")
            }
            try source.verifyUnchanged()
        }
        _ = try FileTransferPath.appending(destinationDirectory, relativePath: relativePath)
        let message = try FileTransferControl.uploadBegin(transferID: id, destinationDirectory: destinationDirectory,
            relativePath: relativePath, totalBytes: source.size, modifiedAt: source.modifiedAt,
            resumeIfPartial: resumeIfPartial, overwrite: overwrite).message()
        return try await run(id, direction: .upload(source), begin: message, progress: progress)
    }

    public func download(id: UUID, sourcePath: String, destinationDirectory: String, relativePath: String,
                         expectedSize: UInt64, expectedModifiedAt: Double?, resumeIfPartial: Bool = true,
                         overwrite: Bool = false, progress: @escaping @Sendable (FileTransferProgress) -> Void = { _ in })
        async throws -> FileTransferResult {
        try requireIdle()
        _ = try FileTransferControl.downloadBegin(transferID: id, sourcePath: sourcePath, resumeOffset: UInt64.max,
                                                  windowBytes: FileTransferControl.windowBytes).message()
        let partial = try files.openPartial(id: id, directory: destinationDirectory, relativePath: relativePath, bytes: expectedSize,
                                            modifiedAt: expectedModifiedAt, resume: resumeIfPartial, overwrite: overwrite)
        let message = try FileTransferControl.downloadBegin(transferID: id, sourcePath: sourcePath, resumeOffset: partial.offset,
                                                            windowBytes: FileTransferControl.windowBytes).message()
        return try await run(id, direction: .download(partial, expectedModifiedAt: expectedModifiedAt), begin: message, progress: progress)
    }

    public func stopTransfer(id: UUID, deletePartial: Bool) async throws {
        guard let active, active.id == id else { return }
        try await withCheckedThrowingContinuation { continuation in
            active.stopReplies.append(continuation)
            beginStop(active, delete: deletePartial, error: FileTransferClientError.stopped)
        }
    }

    private func request(_ id: UUID, _ control: FileTransferControl, kind: RequestKind) async throws -> Reply {
        try requireRemote()
        guard requests.count < 8, requests[id] == nil else { throw DeskError.invalid("文件操作请求过多") }
        let message = try control.message()
        return try await withCheckedThrowingContinuation { continuation in
            requests[id] = Request(kind: kind, reply: continuation)
            if case .listDirectory(_, _, true) = control { requests[id]?.acceptsPages = true }
            peer.send(message)
            Task { [weak self] in
                try? await Task.sleep(for: .seconds(90))
                await self?.checkRequestTimeout(id)
            }
        }
    }

    private func checkRequestTimeout(_ id: UUID) {
        guard let request = requests[id] else { return }
        let reason = request.kind == .distribution ? "等待接收端批准超时" : "文件浏览或清单操作超时"
        disconnect(.disconnected(reason, mayTryAlternateRoute: true))
    }

    private func requireRemote() throws {
        if let disconnectError { throw disconnectError }
        guard remote != nil else { throw DeskError.invalid("文件传输连接尚未就绪") }
    }

    private func requireIdle() throws {
        try requireRemote()
        guard active == nil else { throw DeskError.invalid("此连接已有文件正在传输") }
    }

    private func run(_ id: UUID, direction: Active.Direction, begin: Message,
                     progress: @escaping @Sendable (FileTransferProgress) -> Void) async throws -> FileTransferResult {
        try await withCheckedThrowingContinuation { continuation in
            let transfer = Active(id: id, direction: direction, reply: continuation, progress: progress)
            active = transfer
            peer.send(begin)
            transfer.monitorTask = Task { [weak self, monitorID = transfer.monitorID] in
                while !Task.isCancelled {
                    do { try await Task.sleep(for: .seconds(15)) } catch { return }
                    guard await self?.monitor(monitorID) == true else { return }
                }
            }
        }
    }

    private func monitor(_ monitorID: UUID) -> Bool {
        guard let transfer = active, transfer.monitorID == monitorID else { return false }
        guard SessionClock.uptime - transfer.lastActivity < 45 else {
            disconnect(.disconnected("等待文件传输数据超时", mayTryAlternateRoute: true))
            return false
        }
        return true
    }

    private func consume(_ message: Message, processed: @Sendable () -> Void) {
        guard disconnectError == nil else { return }
        do {
            if message.kind == .fileData {
                try receiveData(FileTransferDataFrame.read(message))
            } else {
                try receiveControl(FileTransferControl.read(message, fromClient: false))
            }
            processed()
        } catch {
            disconnect(.disconnected(error.localizedDescription, mayTryAlternateRoute: false))
        }
    }

    private func receiveControl(_ control: FileTransferControl) throws {
        if let opening {
            switch control {
            case let .welcome(version, name, platform, scope, supported, checksums) where version == FileTransferControl.version:
                let info = FileTransferRemote(hostName: name, platform: platform, scopeTitle: scope,
                                              supportsDistribution: supported == true)
                self.checksums = checksums == true
                remote = info
                self.opening = nil
                opening.resume(returning: info)
            case .rejected(let reason):
                disconnect(.disconnected(reason, mayTryAlternateRoute: false))
            default: throw DeskError.invalid("文件传输握手响应无效")
            }
            return
        }
        try requireRemote()
        switch control {
        case let .directoryPage(id, offset, entries):
            guard let request = requests[id], request.kind == .listing, request.acceptsPages,
                  offset == request.directoryEntries.count, !entries.isEmpty else {
                throw DeskError.invalid("文件目录分段无效")
            }
            try appendDirectory(entries, to: request)
        case let .directoryListing(id, path, name, parent, virtual, last, truncated):
            guard let request = requests[id], request.kind == .listing else {
                throw DeskError.invalid("收到未请求的目录")
            }
            try appendDirectory(last, to: request)
            let entries = request.directoryEntries
            guard Set(entries.map(\.path)).count == entries.count, virtual == path.isEmpty else {
                throw DeskError.invalid("文件目录响应无效")
            }
            complete(id, with: .success(.listing(.init(path: path, displayName: name, parentPath: parent,
                                                       isVirtualRoot: virtual, entries: entries, truncated: truncated))))
        case let .directoryCreated(id, entry):
            guard requests[id]?.kind == .directory, entry.kind == .directory else { throw DeskError.invalid("新建文件夹响应无效") }
            complete(id, with: .success(.directory(entry)))
        case let .treeManifest(id, root, entries):
            try receiveManifest(id, root: root, entries: entries, final: true)
        case let .treeManifestPage(id, root, entries, final):
            try receiveManifest(id, root: root, entries: entries, final: final)
        case let .distributionRevoked(reason) where distribution:
            disconnect(.disconnected(reason, mayTryAlternateRoute: false))
        case let .distributionApproved(id, destination):
            guard requests[id]?.kind == .distribution else { throw DeskError.invalid("收到未请求的分发批准") }
            _ = try FileTransferPath.absoluteComponents(destination)
            complete(id, with: .success(.distribution(destination)))
        case let .operationFailed(id, reason):
            guard requests[id] != nil else { throw DeskError.invalid("收到未请求的文件操作结果") }
            complete(id, with: .failure(DeskError.invalid(reason)))
        case let .transferStopped(id, failure) where requests[id]?.kind == .discard:
            if let failure { complete(id, with: .failure(DeskError.invalid(failure))) }
            else { complete(id, with: .success(.discarded)) }
        case let .transferFailed(id, reason) where requests[id]?.kind == .discard:
            complete(id, with: .failure(DeskError.invalid(reason)))
        default:
            try receiveTransfer(control)
        }
    }

    private func appendDirectory(_ entries: [FileBrowserEntry], to request: Request) throws {
        guard entries.count <= FileTransferControl.maximumDirectoryEntries - request.directoryEntries.count else {
            throw DeskError.invalid("文件目录项目过多")
        }
        request.encodedPathBytes += entries.reduce(0) {
            $0 + $1.name.utf8.count + $1.path.utf8.count + $1.typeLabel.utf8.count
        }
        guard request.encodedPathBytes <= 48 * 1024 * 1024 else { throw DeskError.invalid("目录数据过大") }
        request.directoryEntries.append(contentsOf: entries)
    }

    private func receiveManifest(_ id: UUID, root: String, entries: [FileTreeManifestEntry], final: Bool) throws {
        guard let request = requests[id], request.kind == .manifest, !entries.isEmpty,
              request.rootName == nil || request.rootName == root,
              request.entries.count <= FileTransferControl.maximumTreeEntries - entries.count else {
            throw DeskError.invalid("文件清单响应无效")
        }
        request.rootName = root
        request.encodedPathBytes += entries.reduce(0) { $0 + $1.relativePath.utf8.count }
        guard request.encodedPathBytes <= 64 * 1024 * 1024 else { throw DeskError.invalid("文件清单路径数据过大") }
        request.entries.append(contentsOf: entries)
        if final { complete(id, with: .success(.manifest(try FileTreeManifest(rootName: root, entries: request.entries)))) }
    }

    private func complete(_ id: UUID, with result: Result<Reply, Error>) {
        requests.removeValue(forKey: id)?.reply.resume(with: result)
    }

    private func receiveTransfer(_ control: FileTransferControl) throws {
        guard let active else { throw DeskError.invalid("收到未请求的文件传输结果") }
        active.lastActivity = SessionClock.uptime
        switch control {
        case let .uploadReady(id, offset, window) where id == active.id:
            guard active.stoppedBy == nil else { return }
            guard case .upload(let source) = active.direction, active.sender == nil else { throw DeskError.invalid("上传响应无效") }
            let sender = try TransferFileSender(id: id, source: source, offset: offset, window: window,
                                                checksums: checksums)
            active.sender = sender
            active.resumeOffset = offset
            report(active, bytes: offset)
            pump(active, sender: sender)
        case let .uploadAck(id, offset) where id == active.id:
            guard active.stoppedBy == nil else { return }
            guard let sender = active.sender else { throw DeskError.invalid("上传确认无效") }
            try sender.acknowledge(offset)
            report(active, bytes: offset)
            pump(active, sender: sender)
        case let .downloadReady(id, bytes, offset, date) where id == active.id:
            guard active.stoppedBy == nil else { return }
            guard case let .download(partial, expectedDate) = active.direction, active.resumeOffset == nil else {
                throw DeskError.invalid("下载响应无效")
            }
            guard bytes == partial.total, offset == partial.offset, expectedDate == nil || expectedDate == date else {
                beginStop(active, delete: true, error: DeskError.invalid("下载源文件已发生变化"))
                return
            }
            active.resumeOffset = offset
            report(active, bytes: offset)
        case let .downloadEOF(id, checksum) where id == active.id:
            guard active.stoppedBy == nil else { return }
            guard case .download(let partial, _) = active.direction, active.resumeOffset != nil else {
                throw DeskError.invalid("下载结束响应无效")
            }
            finish(active, result: Result {
                guard !checksums || checksum != nil else { throw DeskError.invalid("缺少文件校验值") }
                return .init(finalPath: try partial.finish(checksum: checksums ? checksum : nil), bytes: partial.total)
            })
        case let .transferCompleted(id, path, bytes) where id == active.id:
            guard case .upload(let source) = active.direction, bytes == source.size,
                  active.sender == nil || active.finishing else { throw DeskError.invalid("上传完成响应无效") }
            if active.stoppedBy != nil {
                // The host committed before it received the stop. Wait for its stop acknowledgement.
                active.finishing = true
                return
            }
            finish(active, result: .success(.init(finalPath: path, bytes: bytes)))
        case let .transferStopped(id, failure) where id == active.id:
            guard let stoppedBy = active.stoppedBy else { throw DeskError.invalid("文件停止响应无效") }
            if let failure {
                let error = DeskError.invalid(failure)
                finish(active, result: .failure(error), stopError: error)
                return
            }
            if case .download(let partial, _) = active.direction {
                do { try partial.stop(delete: active.deletePartial) }
                catch { finish(active, result: .failure(error), stopError: error); return }
            }
            finish(active, result: .failure(stoppedBy))
        case let .transferFailed(id, reason) where id == active.id:
            let error = DeskError.invalid(reason)
            if active.stoppedBy != nil { return } // A stop acknowledgement can still be in flight.
            if case .download(let partial, _) = active.direction { try? partial.stop(delete: false) }
            finish(active, result: .failure(error))
        default: throw DeskError.invalid("文件传输响应无效")
        }
    }

    private func receiveData(_ frame: FileTransferDataFrame) throws {
        guard let active, active.id == frame.transferID, case .download(let partial, _) = active.direction else {
            throw DeskError.invalid("收到未请求的下载数据")
        }
        guard active.stoppedBy == nil else { return }
        guard active.resumeOffset != nil else { throw DeskError.invalid("下载数据早于下载响应") }
        active.lastActivity = SessionClock.uptime
        do {
            try partial.write(frame)
            peer.send(try FileTransferControl.downloadAck(transferID: active.id, receivedOffset: partial.offset).message())
            report(active, bytes: partial.offset)
        } catch { beginStop(active, delete: false, error: error) }
    }

    private func pump(_ active: Active, sender: TransferFileSender) {
        guard active.stoppedBy == nil, !active.finishing else { return }
        do {
            if sender.fullyAcknowledged {
                try sender.source.verifyUnchanged()
                peer.send(try FileTransferControl.uploadFinish(transferID: active.id, sha256: sender.checksum).message())
                active.finishing = true
            } else if sender.available > 0, let traffic {
                guard !sender.pacingPending else { return }
                sender.pacingPending = true
                let chunk = min(sender.available, traffic.fileChunkBytes)
                let pacingID = sender.pacingID
                traffic.submit(owner: pacingID, bytes: chunk, incoming: false) { @Sendable [weak self] in
                    Task { await self?.pacedSend(pacingID: pacingID, maximumBytes: chunk) }
                }
            } else {
                while sender.available > 0 { peer.send(try sender.nextMessage()) }
            }
        } catch { beginStop(active, delete: false, error: error) }
    }

    private func pacedSend(pacingID: UUID, maximumBytes: Int) {
        guard let transfer = active, transfer.stoppedBy == nil, let sender = transfer.sender,
              sender.pacingID == pacingID, sender.pacingPending else { return }
        sender.pacingPending = false
        do {
            peer.send(try sender.nextMessage(maximumBytes: maximumBytes))
            pump(transfer, sender: sender)
        } catch { beginStop(transfer, delete: false, error: error) }
    }

    private func beginStop(_ transfer: Active, delete: Bool, error: Error) {
        transfer.deletePartial = transfer.deletePartial || delete
        guard transfer.stoppedBy == nil else { return }
        transfer.stoppedBy = error
        transfer.lastActivity = SessionClock.uptime
        if let sender = transfer.sender { traffic?.cancel(owner: sender.pacingID) }
        do { peer.send(try FileTransferControl.transferStop(transferID: transfer.id, deletePartial: delete).message()) }
        catch { disconnect(.disconnected(error.localizedDescription, mayTryAlternateRoute: false)) }
    }

    private func report(_ transfer: Active, bytes: UInt64) {
        let resume = transfer.resumeOffset ?? 0
        let total: UInt64
        switch transfer.direction {
        case .upload(let source): total = source.size
        case .download(let partial, _): total = partial.total
        }
        let now = SessionClock.uptime
        if let last = transfer.lastReport {
            guard bytes > last.bytes, last.bytes == resume || bytes == total || now - last.time >= 0.1 else { return }
        }
        transfer.lastReport = (bytes, now)
        transfer.progress(.init(receivedBytes: bytes, resumeOffset: resume))
    }

    private func finish(_ transfer: Active, result: Result<FileTransferResult, Error>, stopError: Error? = nil) {
        transfer.monitorTask?.cancel()
        if let sender = transfer.sender { traffic?.cancel(owner: sender.pacingID) }
        active = nil
        transfer.reply.resume(with: result)
        for reply in transfer.stopReplies {
            if let stopError { reply.resume(throwing: stopError) }
            else { reply.resume() }
        }
    }

    private func disconnect(_ error: FileTransferClientError) {
        guard disconnectError == nil else { return }
        disconnectError = error
        peer.close(error.localizedDescription)
        opening?.resume(throwing: error)
        opening = nil
        for request in requests.values { request.reply.resume(throwing: error) }
        requests.removeAll()
        if let active {
            if case .download(let partial, _) = active.direction { try? partial.stop(delete: active.deletePartial) }
            finish(active, result: .failure(error), stopError: error)
        }
        onDisconnect(error)
    }
}
