import AppKit
import Combine
import QuietDeskCore

struct FileTransferTarget {
    let identities: Set<String>
    let title: String
    var recoveryIdentity: String? = nil
    var recoveryOwner: String? = nil
    let routes: @MainActor () throws -> [PortMappingManager.RouteCandidate]

    static func accountOwner(server: String, account: UUID, installation: UUID) -> String {
        "\(account.uuidString)/\(installation.uuidString)/\(server)"
    }
}

enum FileTransferPane: String, CaseIterable, Codable { case local, remote }

func fileTransferDate(_ seconds: Double?, locale: Locale) -> String {
    guard let seconds, abs(seconds) <= 253_402_300_799 else { return "--" }
    return Date(timeIntervalSince1970: seconds).formatted(
        .dateTime.year().month(.twoDigits).day(.twoDigits).locale(locale))
}

struct FileTransferRowDrag {

    let session: UUID
    let pane: FileTransferPane
    let directory: String
    let paths: Set<String>
}

struct FileTransferBrowserState {
    enum Sort: String, CaseIterable {
        case name = "名称", modified = "修改日期", type = "类型", size = "大小"
    }

    private(set) var generation = UUID().uuidString
    var listing: FileDirectoryListing? { didSet { generation = UUID().uuidString } }
    var quickLocations: [FileBrowserEntry] = []
    var history: [String] = []
    private(set) var selectedPaths: Set<String> = []
    private var selectionAnchor: String?
    private var entriesByPath: [String: FileBrowserEntry] = [:]
    var sort = Sort.name
    var ascending = true
    var busy = false
    var error: String?
    private(set) var sortedEntries: [FileBrowserEntry] = []

    var path: String { listing?.path ?? "" }
    var entries: [FileBrowserEntry] { listing?.entries ?? [] }
    var canGoUp: Bool { listing?.parentPath != nil }
    var canGoBack: Bool { !history.isEmpty }

    struct Rows: Sendable {
        let ordered: [FileBrowserEntry]
        let byPath: [String: FileBrowserEntry]

        init(_ entries: [FileBrowserEntry], sort: Sort, ascending: Bool) {
            ordered = FileTransferBrowserState.ordered(entries, sort: sort, ascending: ascending)
            byPath = Dictionary(entries.map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        }
    }

    mutating func apply(_ listing: FileDirectoryListing, rows: Rows) {
        if path == listing.path {
            selectedPaths = selectedPaths.filter { rows.byPath[$0] != nil }
            if let selectionAnchor, rows.byPath[selectionAnchor] == nil { self.selectionAnchor = nil }
        } else {
            selectedPaths.removeAll()
            selectionAnchor = nil
        }
        self.listing = listing
        sortedEntries = rows.ordered
        entriesByPath = rows.byPath
    }

    mutating func select(_ path: String, extending: Bool, toggling: Bool) {
        guard entriesByPath[path] != nil else { return }
        if extending, let selectionAnchor,
           let start = sortedEntries.firstIndex(where: { $0.path == selectionAnchor }),
           let end = sortedEntries.firstIndex(where: { $0.path == path }) {
            let range = sortedEntries[min(start, end)...max(start, end)].map(\.path)
            if toggling { selectedPaths.formUnion(range) }
            else { selectedPaths = Set(range) }
        } else {
            if toggling {
                if !selectedPaths.insert(path).inserted { selectedPaths.remove(path) }
            } else {
                selectedPaths = [path]
            }
            selectionAnchor = path
        }
    }

    mutating func selectAll(_ selected: Bool) {
        selectedPaths = selected ? Set(entriesByPath.keys) : []
        selectionAnchor = nil
    }

    var hasSelectedTransferableEntry: Bool {
        selectedPaths.contains { path in
            guard let entry = entriesByPath[path] else { return false }
            return entry.kind != .volume
        }
    }

    mutating func sortEntries() {
        sortedEntries = Self.ordered(entries, sort: sort, ascending: ascending)
    }

    private static func ordered(_ entries: [FileBrowserEntry], sort: Sort, ascending: Bool) -> [FileBrowserEntry] {
        entries.sorted { lhs, rhs in
            if (lhs.kind == .file) != (rhs.kind == .file) { return lhs.kind != .file }
            let order: ComparisonResult
            switch sort {
            case .name: order = lhs.name.localizedStandardCompare(rhs.name)
            case .modified: order = Self.compare(lhs.modifiedAt ?? -.infinity, rhs.modifiedAt ?? -.infinity)
            case .type: order = lhs.typeLabel.localizedStandardCompare(rhs.typeLabel)
            case .size: order = Self.compare(lhs.size, rhs.size)
            }
            if order == .orderedSame { return lhs.path < rhs.path }
            return ascending ? order == .orderedAscending : order == .orderedDescending
        }
    }

    private static func compare<T: Comparable>(_ lhs: T, _ rhs: T) -> ComparisonResult {
        if lhs == rhs { return .orderedSame }
        return lhs < rhs ? .orderedAscending : .orderedDescending
    }
}

struct FileTransferTaskItem: Identifiable, Codable, Sendable {
    enum Direction: Codable { case upload, download }
    enum State: Equatable, Codable {
        case queued, preparing, transferring, paused, interrupted, completed, failed(String), cancelled

        var finished: Bool { self == .completed || self == .cancelled }
        var canStart: Bool {
            if case .failed = self { return true }
            return self == .paused
        }
        var canPause: Bool { self == .queued || self == .preparing || self == .transferring }

        var label: String {
            switch self {
            case .queued: "排队中"
            case .preparing: "准备中"
            case .transferring: "传送中"
            case .paused: "已暂停"
            case .interrupted: "已中断 · 待复核"
            case .completed: "已完成"
            case .failed(let error): "失败 · " + error
            case .cancelled: "已取消"
            }
        }
    }

    var id = UUID()
    let direction: Direction
    let name: String
    let isDirectory: Bool
    let sourcePath: String
    var destinationDirectory: String
    var destinationPath: String
    var totalBytes: UInt64
    var sourceModifiedAt: Double? = nil
    var transferredBytes: UInt64 = 0
    var speedBytesPerSecond: Double = 0
    var state = State.queued
    var cancelling = false
}

struct FileTransferHistoryEntry: Codable, Identifiable, Sendable {
    struct Manifest: Codable, Sendable {
        let rootName: String
        let entries: [FileTreeManifestEntry]
        let hashes: [String: Data]?
    }

    struct Checkpoint: Codable, Sendable {
        var manifestID: UUID?
        var cursor: Int
        var stepID: UUID?
        var relativePath: String?

        var manifest: Manifest?
        private var rootName: String?
        private var entries: [FileTreeManifestEntry]?
        private var hashes: [String: Data]?

        private enum CodingKeys: String, CodingKey {
            case manifestID, cursor, stepID, relativePath, rootName, entries, hashes
        }

        init(manifestID: UUID, manifest: Manifest, cursor: Int, stepID: UUID?, relativePath: String?) {
            self.manifestID = manifestID
            self.manifest = manifest
            self.cursor = cursor
            self.stepID = stepID
            self.relativePath = relativePath
        }

        mutating func loadManifest(from directory: URL) throws {
            if let manifestID {
                manifest = try JSONDecoder().decode(Manifest.self,
                    from: Data(contentsOf: directory.appendingPathComponent(manifestID.uuidString)))
            } else if let rootName, let entries {
                manifest = Manifest(rootName: rootName, entries: entries, hashes: hashes)
                manifestID = UUID()
                self.rootName = nil
                self.entries = nil
                hashes = nil
            } else {
                throw DeskError.invalid("文件传输清单无效")
            }
        }
    }

    let id: UUID
    let target: String
    let owner: String?
    let title: String
    let folder: URL?
    let distribution: Bool
    let destination: String?
    let mapping: String?
    var tasks: [FileTransferTaskItem]
    var checkpoints: [UUID: Checkpoint]

    mutating func interrupt() {
        for index in tasks.indices where !tasks[index].state.finished {
            tasks[index].state = .interrupted
            tasks[index].speedBytesPerSecond = 0
            tasks[index].transferredBytes = 0
        }
    }
}

private final class FileTransferHistoryWriter: @unchecked Sendable {
    let queue = DispatchQueue(label: "QuietDesk.FileTransferHistory", qos: .utility)
    let url: URL
    let manifests: URL
    private var persistedManifests: Set<UUID> = []

    init(url: URL) {
        self.url = url
        manifests = url.appendingPathExtension("manifests")
    }

    func load() throws -> [FileTransferHistoryEntry] {
        var records = try JSONDecoder().decode([FileTransferHistoryEntry].self, from: Data(contentsOf: url))
        for index in records.indices {
            for id in Array(records[index].checkpoints.keys) {
                try records[index].checkpoints[id]?.loadManifest(from: manifests)
            }
        }
        persistedManifests = Set(((try? FileManager.default.contentsOfDirectory(atPath: manifests.path)) ?? []).compactMap {
            UUID(uuidString: $0)
        })
        return records
    }

    func write(_ records: [FileTransferHistoryEntry]) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        var retained: Set<UUID> = []
        let encoder = JSONEncoder()
        for record in records {
            for checkpoint in record.checkpoints.values {
                guard let id = checkpoint.manifestID, let manifest = checkpoint.manifest else {
                    throw DeskError.invalid("文件传输清单无效")
                }
                retained.insert(id)
                if !persistedManifests.contains(id) {
                    try FileManager.default.createDirectory(at: manifests, withIntermediateDirectories: true,
                        attributes: [.posixPermissions: 0o700])
                    try encoder.encode(manifest).write(to: manifests.appendingPathComponent(id.uuidString), options: .atomic)
                    persistedManifests.insert(id)
                }
            }
        }
        try encoder.encode(records).write(to: url, options: .atomic)
        for id in persistedManifests.subtracting(retained) {
            do {
                try FileManager.default.removeItem(at: manifests.appendingPathComponent(id.uuidString))
                persistedManifests.remove(id)
            } catch {}
        }
    }
}

@MainActor
final class FileTransferManager: ObservableObject {
    @Published private(set) var sessions: [FileTransferWindowSession] = []
    @Published private(set) var history: [FileTransferHistoryEntry] = []
    @Published private(set) var historyError: String?
    private let writer: FileTransferHistoryWriter?
    private var saved: [FileTransferHistoryEntry] = []
    private var historyReadable = true
    private var pendingWrite: Task<Void, Never>?
    private var revision = 0
    private var persistedRevision = 0
    private var observations: [UUID: AnyCancellable] = [:]

    init() { writer = nil }

    init(historyURL: URL) {
        let writer = FileTransferHistoryWriter(url: historyURL)
        self.writer = writer
        do {
            saved = try writer.load()
            for index in saved.indices { saved[index].interrupt() }
            history = saved
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile {
        } catch {
            historyReadable = false
            historyError = "无法读取文件传输历史"
        }
    }

    private func store(_ records: [FileTransferHistoryEntry]) throws {
        guard historyReadable else { throw DeskError.invalid("无法读取文件传输历史") }
        saved = records
        revision += 1
        history = saved.filter { record in !sessions.contains { $0.id == record.id } }
        if pendingWrite == nil, writer != nil {
            pendingWrite = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(200)) } catch { return }
                self?.pendingWrite = nil
                try? await self?.flushHistory()
            }
        }
    }

    func flushHistory() async throws {
        guard let writer else { return }
        guard historyReadable else { throw DeskError.invalid("无法读取文件传输历史") }
        pendingWrite?.cancel()
        pendingWrite = nil
        guard revision != persistedRevision else { return }
        let writingRevision = revision
        let snapshot = saved
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                writer.queue.async { continuation.resume(with: Result { try writer.write(snapshot) }) }
            }
            if writingRevision >= persistedRevision {
                persistedRevision = writingRevision
                historyError = nil
            }
        } catch {
            if writingRevision > persistedRevision { historyError = "无法保存文件传输历史" }
            throw DeskError.invalid("无法保存文件传输历史")
        }
    }

    func removeHistory(_ id: UUID) {
        try? store(saved.filter { $0.id != id })
    }

    func mapping(for target: FileTransferTarget, folder: URL) -> String? {
        if let session = session(for: target.identities, folder: folder), session.target.recoveryIdentity == target.recoveryIdentity {
            return session.mappedRemotePath
        }
        guard let identity = target.recoveryIdentity else { return nil }
        return saved.first { !$0.distribution && $0.target == identity && $0.owner == target.recoveryOwner && $0.folder == folder }?.mapping
    }

    func restore(_ requested: FileTransferHistoryEntry, target: FileTransferTarget, deviceID: UUID?,
                 traffic: PortMappingTraffic) -> UUID? {
        guard requested.target == target.recoveryIdentity, requested.owner == target.recoveryOwner,
              let entry = history.first(where: { $0.id == requested.id }),
              entry.target == requested.target, entry.owner == requested.owner else { return nil }
        let session = FileTransferWindowSession(target: target, deviceID: deviceID, traffic: traffic,
            localScope: entry.folder.map(FileTransferAccessScope.directoryOnly) ?? .userAndVolumes,
            initialLocalPath: entry.folder?.path,
            distribution: entry.distribution ? .init(destination: entry.destination) : nil,
            restored: entry)
        observe(session)
        history.removeAll { $0.id == entry.id }
        return session.id
    }

    var hasWindowsOrTasks: Bool { sessions.contains { $0.windowVisible || $0.hasTasks } }

    func open(_ target: FileTransferTarget, deviceID: UUID?, traffic: PortMappingTraffic,
              folder: URL? = nil) -> UUID {
        if let existing = sessions.first(where: { !$0.isDistribution && $0.localFolder == folder
            && $0.target.recoveryOwner == target.recoveryOwner && $0.target.recoveryIdentity == target.recoveryIdentity
            && !$0.identities.isDisjoint(with: target.identities) }) {
            existing.reopen(target)
            return existing.id
        }
        let session = FileTransferWindowSession(target: target, deviceID: deviceID, traffic: traffic,
                                                localScope: folder.map(FileTransferAccessScope.directoryOnly) ?? .userAndVolumes,
                                                initialLocalPath: folder?.path)
        if let folder { session.loadMapping(mapping(for: target, folder: folder)) }
        observe(session)
        session.open()
        return session.id
    }

    func distribute(_ sources: [URL], in folder: URL, to targets: [FileTransferTarget], deviceID: UUID?,
                    traffic: PortMappingTraffic) -> [UUID] {
        let jobs = targets.map { target in
            let destination = mapping(for: target, folder: folder)
            let session = FileTransferWindowSession(target: target, deviceID: deviceID, traffic: traffic,
                                                    localScope: .directoryOnly(folder),
                                                    distribution: .init(destination: destination))
            observe(session)
            session.enqueueDistribution(sources, prepare: writer != nil && target.recoveryIdentity != nil)
            return session
        }
        let persistent = jobs.filter { writer != nil && $0.target.recoveryIdentity != nil }
        if !persistent.isEmpty {
            let files = FileTransferFileSystem(scope: .directoryOnly(folder))
            Task {
                for source in sources {
                    let result = await Task.detached(priority: .utility) {
                        Result { try files.recoveryFingerprint(source.path) }
                    }.value
                    for job in persistent { job.prepareDistribution(source.path, result: result) }
                }
                for job in persistent { job.reconnect() }
            }
        }
        return jobs.map(\.id)
    }

    private func observe(_ session: FileTransferWindowSession) {
        session.saveHistory = { [weak self] record in
            guard let self, self.writer != nil, let record else { return }
            var next = self.saved.filter { $0.id != record.id }
            if !record.distribution, record.folder != nil {
                for index in next.indices where !next[index].distribution && next[index].target == record.target
                    && next[index].owner == record.owner && next[index].folder == record.folder {
                    let old = next[index]
                    next[index] = .init(id: old.id, target: old.target, owner: old.owner, title: old.title,
                        folder: old.folder, distribution: false, destination: nil, mapping: nil,
                        tasks: old.tasks, checkpoints: old.checkpoints)
                }
            }
            if !record.tasks.isEmpty || record.mapping != nil { next.insert(record, at: 0) }
            next.removeAll { $0.tasks.isEmpty && $0.mapping == nil }
            try self.store(next)
        }
        session.flushHistory = { [weak self] in try await self?.flushHistory() }
        observations[session.id] = session.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        sessions.append(session)
    }

    func session(_ id: UUID?) -> FileTransferWindowSession? { sessions.first { $0.id == id } }

    func session(for identities: Set<String>, folder: URL? = nil) -> FileTransferWindowSession? {
        sessions.first { !$0.isDistribution && $0.localFolder == folder && !$0.identities.isDisjoint(with: identities) }
    }

    func focus(_ session: FileTransferWindowSession) -> UUID {
        session.showWindow()
        return session.id
    }

    func dismiss(_ id: UUID) {
        guard let session = session(id) else { return }
        session.windowClosed()
        if session.tasks.isEmpty && session.mappedRemotePath == nil {
            sessions.removeAll { $0.id == id }
            observations[id] = nil
        }
    }

    func shutdown() {
        pendingWrite?.cancel()
        pendingWrite = nil
        if let writer, historyReadable, revision != persistedRevision {
            let snapshot = saved
            do {
                try writer.queue.sync { try writer.write(snapshot) }
                persistedRevision = revision
            }
            catch { historyError = "无法保存文件传输历史" }
        }
        for session in sessions { session.shutdown() }
        sessions.removeAll()
        observations.removeAll()
        history = saved
        for index in history.indices { history[index].interrupt() }
    }
}

@MainActor
final class FileTransferWindowSession: ObservableObject, Identifiable {
    enum Connection: Equatable {
        case connecting, awaitingApproval, connected(FileTransferRemote, route: String), disconnected(String)
        var ready: Bool {
            if case .connected = self { return true }
            return false
        }
    }

    struct Distribution {
        var destination: String?
    }

    private enum Navigation { case push, back, refresh }
    private enum Intent { case pause, cancel }
    private final class Work {
        var manifestID = UUID()
        let manifest: FileTreeManifest
        var hashes: [String: Data]?
        var cursor = 0
        var committed: UInt64 = 0
        var stepID: UUID?
        var relativePath: String?
        var lastProgress: (time: TimeInterval, bytes: UInt64)?

        init(_ manifest: FileTreeManifest) { self.manifest = manifest }
    }
    private final class Attempt {
        let candidate: PortMappingManager.RouteCandidate
        var closeRoute: (() -> Void)?
        var client: FileTransferClient?
        var opened = false

        init(_ candidate: PortMappingManager.RouteCandidate) { self.candidate = candidate }
    }

    let id: UUID
    private(set) var identities: Set<String>
    private(set) var target: FileTransferTarget
    private let deviceID: UUID?
    private let traffic: PortMappingTraffic
    private let files: FileTransferFileSystem
    private let localScope: FileTransferAccessScope
    private let initialLocalPath: String
    private var distribution: Distribution?
    var isDistribution: Bool { distribution != nil }
    private var attempt: Attempt?
    private var remainingRoutes: [PortMappingManager.RouteCandidate] = []
    private var retry: Task<Void, Never>?
    private var reconnectNumber = 0
    private var worker: Task<Void, Never>?
    private var runningID: UUID?
    private var work: [UUID: Work] = [:]
    private var intents: [UUID: Intent] = [:]
    var saveHistory: ((FileTransferHistoryEntry?) throws -> Void)?
    var flushHistory: (() async throws -> Void)?
    private var recoveryStarts: Set<UUID> = []
    private var recoveryChecks: Set<UUID> = []
    private var navigationIDs: [FileTransferPane: UUID] = [:]

    @Published private(set) var windowVisible = true
    @Published private(set) var connection = Connection.connecting
    @Published private(set) var local = FileTransferBrowserState()
    @Published private(set) var remote = FileTransferBrowserState()
    @Published private(set) var tasks: [FileTransferTaskItem] = []
    @Published private(set) var mappedRemotePath: String?
    @Published private(set) var finderDropErrors: [FileTransferPane: String] = [:]

    var localFolder: URL? {
        if case .directoryOnly(let folder) = localScope { return folder }
        return nil
    }

    func saveMapping() {
        guard localFolder != nil, connection.ready, !remote.busy, remote.error == nil, !remote.path.isEmpty else { return }
        loadMapping(remote.path)
        try? checkpoint()
    }

    func loadMapping(_ path: String?) { mappedRemotePath = path }

    func clearMapping() {
        loadMapping(nil)
        try? checkpoint()
    }

    private func checkpoint() throws {
        guard let targetID = target.recoveryIdentity else { return }
        let plans = work.mapValues { plan in
            FileTransferHistoryEntry.Checkpoint(manifestID: plan.manifestID,
                manifest: .init(rootName: plan.manifest.rootName, entries: plan.manifest.entries, hashes: plan.hashes),
                cursor: plan.cursor, stepID: plan.stepID, relativePath: plan.relativePath)
        }
        var snapshots = tasks
        for index in snapshots.indices {
            if case .failed = snapshots[index].state { snapshots[index].state = .interrupted }
            snapshots[index].speedBytesPerSecond = 0
        }
        try saveHistory?(.init(id: id, target: targetID, owner: target.recoveryOwner, title: title,
            folder: localFolder, distribution: isDistribution, destination: distribution?.destination,
            mapping: mappedRemotePath, tasks: snapshots, checkpoints: plans))
    }

    var title: String { target.title }
    var connectionLabel: String {
        switch connection {
        case .connecting: "正在连接"
        case .awaitingApproval: "等待接收端批准"
        case .connected(_, let route): route
        case .disconnected(let reason):
            isDistribution && !hasTasks ? "分发已结束" : reason
        }
    }
    var hasTasks: Bool { tasks.contains { !$0.state.finished } }
    var trafficQuote: AccountTrafficQuote? { connection.ready ? attempt?.candidate.tool?.quote : nil }
    var connectedClient: FileTransferClient? { connection.ready ? attempt?.client : nil }

    init(target: FileTransferTarget, deviceID: UUID?, traffic: PortMappingTraffic,
         localScope: FileTransferAccessScope = .userAndVolumes, initialLocalPath: String? = nil,
         distribution: Distribution? = nil, restored: FileTransferHistoryEntry? = nil) {
        id = restored?.id ?? UUID()
        self.target = target
        identities = target.identities
        self.deviceID = deviceID
        self.traffic = traffic
        self.localScope = localScope
        files = FileTransferFileSystem(scope: localScope)
        self.distribution = distribution
        windowVisible = restored == nil && distribution == nil
        self.initialLocalPath = initialLocalPath ?? FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Documents", isDirectory: true).path
        if let restored {
            var entry = restored
            entry.interrupt()
            tasks = entry.tasks
            mappedRemotePath = entry.mapping
            connection = .disconnected("已中断 · 待复核")
            for (id, saved) in entry.checkpoints {
                guard let payload = saved.manifest, let manifestID = saved.manifestID,
                      let manifest = try? FileTreeManifest(rootName: payload.rootName, entries: payload.entries),
                      (0...manifest.entries.count).contains(saved.cursor) else { continue }
                let plan = Work(manifest)
                plan.manifestID = manifestID
                plan.hashes = payload.hashes
                plan.cursor = saved.cursor
                plan.committed = manifest.entries.prefix(saved.cursor).reduce(0) { $0 + $1.size }
                plan.stepID = saved.stepID
                plan.relativePath = saved.relativePath
                work[id] = plan
            }
        }
    }

    func open() {
        let files = files
        let path = initialLocalPath
        Task {
            let root = try? await Task.detached(priority: .utility) { try files.listDirectory("") }.value
            local.quickLocations = root?.entries ?? []
            let fallback: String
            switch localScope {
            case .userAndVolumes: fallback = NSHomeDirectory()
            case .directoryOnly: fallback = local.quickLocations.first?.path ?? ""
            }
            if !(await navigate(.local, to: path, mode: .refresh)) {
                _ = await navigate(.local, to: fallback, mode: .refresh)
            }
        }
        reconnect()
    }

    func enqueueDistribution(_ urls: [URL], prepare: Bool = false) {
        guard isDistribution else { return }
        tasks = urls.map { url in
            let folder = distribution?.destination ?? ""
            return .init(direction: .upload, name: url.lastPathComponent, isDirectory: url.hasDirectoryPath,
                         sourcePath: url.path, destinationDirectory: folder,
                         destinationPath: (try? FileTransferPath.appending(folder, relativePath: url.lastPathComponent)) ?? folder,
                         totalBytes: 0, state: prepare ? .preparing : .queued)
        }
        try? checkpoint()
        if !prepare { reconnect() }
    }

    func prepareDistribution(_ source: String, result: Result<(FileTreeManifest, [String: Data]), any Error>) {
        guard let item = tasks.first(where: { $0.sourcePath == source && $0.state == .preparing }) else { return }
        switch result {
        case .success(let fingerprint):
            let plan = Work(fingerprint.0)
            plan.hashes = fingerprint.1
            work[item.id] = plan
            edit(item.id) {
                $0.totalBytes = plan.manifest.entries.reduce(0) { $0 + $1.size }
                $0.state = .queued
            }
        case .failure(let error):
            edit(item.id) { $0.state = .failed(error.localizedDescription) }
        }
        try? checkpoint()
    }

    func reopen(_ target: FileTransferTarget) {
        identities.formUnion(target.identities)
        self.target = target
        showWindow()
    }

    func showWindow() {
        windowVisible = true
        if case .disconnected = connection, !tasks.contains(where: { $0.state == .interrupted }) { reconnect() }
    }

    func windowClosed() {
        windowVisible = false
        if !hasTasks { shutdown() }
    }

    func shutdown() {
        retry?.cancel()
        retry = nil
        clearAttempt()
        connection = .disconnected("文件传输已断开")
    }

    func reconnect() {
        reconnectNumber = 0
        beginConnection()
    }

    private func beginConnection() {
        guard !isDistribution || tasks.contains(where: { !$0.state.finished && $0.state != .interrupted }) else { return }
        retry?.cancel()
        retry = nil
        clearAttempt()
        connection = .connecting
        do {
            remainingRoutes = try target.routes()
            tryNextRoute(after: "没有可用的文件传输线路")
        } catch { markDisconnected(error.localizedDescription) }
    }

    private func tryNextRoute(after failure: String) {
        guard !remainingRoutes.isEmpty else {
            markDisconnected(failure)
            if (1..<3).contains(reconnectNumber), windowVisible || hasTasks {
                reconnectNumber += 1
                scheduleReconnect()
            }
            return
        }
        let candidate = remainingRoutes.removeFirst()
        let current = Attempt(candidate)
        attempt = current
        do {
            let close = try candidate.open({ [weak self, weak current] host, port, key, direct in
                guard let self, let current, self.attempt === current, current.client == nil else { return }
                self.openClient(host: host, port: port, key: key, direct: direct, in: current)
            }, { [weak self, weak current] failure in
                guard let self, let current, self.attempt === current else { return }
                if current.opened {
                    if !failure.mayTryAlternateRoute {
                        self.connectionLost(.disconnected(failure.localizedDescription, mayTryAlternateRoute: false))
                    }
                } else { self.routeFailed(current, failure: failure) }
            })
            if attempt === current { current.closeRoute = close }
            else { close() }
        } catch {
            routeFailed(current, failure: (error as? PortMappingManager.RouteOpenFailure) ?? .terminal(error.localizedDescription))
        }
    }

    private func openClient(host: String, port: UInt16, key: PairingKey,
                            direct: Bool, in current: Attempt) {
        let client: FileTransferClient
        do {
            client = try FileTransferClient(host: host, port: port, key: key, clientName: Host.current().localizedName ?? "QuietDesk Mac",
                                            deviceID: deviceID, localScope: localScope, distribution: isDistribution, traffic: traffic,
                                            outboundProxy: direct ? try OutboundProxyRouting.proxy(.direct) : nil) { [weak self, weak current] error in
                Task { @MainActor in
                    guard let self, let current, self.attempt === current, current.opened else { return }
                    self.connectionLost(error)
                }
            }
        } catch { routeFailed(current, failure: .terminal(error.localizedDescription)); return }
        current.client = client
        Task { [weak self, weak current] in
            do {
                let remote = try await client.connect()
                guard let self, let current, attempt === current else { await client.close(); return }
                current.opened = true
                if let distribution {
                    connection = .awaitingApproval
                    let destination = try await client.requestDistribution(destination: distribution.destination,
                        itemCount: tasks.filter { !$0.state.finished && $0.state != .interrupted }.count)
                    guard attempt === current else { return }
                    let paths = try tasks.map {
                        try FileTransferPath.appending(destination, relativePath: $0.name)
                    }
                    guard distribution.destination == nil || distribution.destination == destination else {
                        throw DeskError.invalid("接收端批准的目录与任务记录不同")
                    }
                    self.distribution?.destination = destination
                    for (index, path) in paths.enumerated() where tasks[index].destinationDirectory.isEmpty {
                        tasks[index].destinationDirectory = destination
                        tasks[index].destinationPath = path
                    }
                    try checkpoint()
                    try await flushHistory?()
                    guard attempt === current else { return }
                    connection = .connected(remote, route: current.candidate.tool?.routeLabel ?? current.candidate.label)
                    beginWork()
                    return
                }
                connection = .connected(remote, route: current.candidate.tool?.routeLabel ?? current.candidate.label)
                reconnectNumber = 0
                beginWork()
                let locations: FileDirectoryListing?
                do { locations = try await client.listDirectory("") }
                catch let error as FileTransferClientError {
                    if attempt === current { connectionLost(error) }
                    return
                } catch { locations = nil }
                guard attempt === current else { return }
                self.remote.quickLocations = locations?.entries ?? []
                let path = self.mappedRemotePath ?? self.remote.path
                let opened = await navigate(.remote, to: path, mode: .refresh)
                if !opened, !path.isEmpty, attempt === current {
                    _ = await navigate(.remote, to: "", mode: .refresh)
                }
            } catch {
                guard let self, let current, attempt === current else { return }
                if current.opened {
                    clearAttempt()
                    markDisconnected(error.localizedDescription)
                } else if case FileTransferClientError.disconnected(let reason, true) = error {
                    routeFailed(current, failure: current.candidate.viewerNetworkFailure(reason))
                } else { routeFailed(current, failure: .terminal(error.localizedDescription)) }
            }
        }
    }

    private func routeFailed(_ current: Attempt, failure: PortMappingManager.RouteOpenFailure) {
        guard attempt === current else { return }
        clearAttempt()
        if failure.mayTryAlternateRoute {
            tryNextRoute(after: failure.localizedDescription)
        } else { markDisconnected(failure.localizedDescription) }
    }

    private func clearAttempt() {
        let previous = attempt
        attempt = nil
        if let client = previous?.client { Task { await client.close() } }
        previous?.closeRoute?()
    }

    private func connectionLost(_ error: FileTransferClientError) {
        clearAttempt()
        if isDistribution || (runningID.map { recoveryChecks.contains($0) } ?? false) {
            markDisconnected(error.localizedDescription)
            return
        }
        connection = .disconnected(error.localizedDescription)
        guard case .disconnected(_, true) = error, (windowVisible || hasTasks), reconnectNumber < 3 else { return }
        reconnectNumber += 1
        scheduleReconnect()
    }

    private func markDisconnected(_ reason: String) {
        connection = .disconnected(reason)
        for index in tasks.indices where tasks[index].state == .queued
            || (tasks[index].cancelling && tasks[index].state != .interrupted) {
            if recoveryChecks.contains(tasks[index].id) {
                tasks[index].state = .interrupted
                recoveryError = reason
            } else if isDistribution {
                tasks[index].state = .failed(tasks[index].cancelling ? "取消待清理 · " + reason : reason)
            }
        }
    }

    private func scheduleReconnect() {
        let delay = 1 << max(0, reconnectNumber - 1)
        retry = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(delay)) }
            catch { return }
            self?.beginConnection()
        }
    }

    func browser(_ pane: FileTransferPane) -> FileTransferBrowserState { pane == .local ? local : remote }

    private func mutateBrowser(_ pane: FileTransferPane, _ body: (inout FileTransferBrowserState) -> Void) {
        if pane == .local { body(&local) } else { body(&remote) }
    }

    func navigate(_ pane: FileTransferPane, to path: String) { Task { _ = await navigate(pane, to: path, mode: .push) } }
    func goBack(_ pane: FileTransferPane) {
        guard let path = browser(pane).history.last else { return }
        Task { _ = await navigate(pane, to: path, mode: .back) }
    }

    func goUp(_ pane: FileTransferPane) {
        if let path = browser(pane).listing?.parentPath { navigate(pane, to: path) }
    }

    func refresh(_ pane: FileTransferPane) {
        let path = browser(pane).path
        Task { _ = await navigate(pane, to: path, mode: .refresh) }
    }

    private func navigate(_ pane: FileTransferPane, to path: String, mode: Navigation) async -> Bool {
        let request = UUID()
        navigationIDs[pane] = request
        if finderDropErrors[pane] != nil { finderDropErrors[pane] = nil }
        mutateBrowser(pane) { $0.busy = true; $0.error = nil }
        do {
            let listing: FileDirectoryListing
            if pane == .local {
                let files = files
                listing = try await Task.detached(priority: .utility) { try files.listDirectory(path, paged: true) }.value
            } else {
                guard let client = connectedClient else { throw DeskError.invalid("请先连接远端") }
                listing = try await client.listDirectory(path)
            }
            guard navigationIDs[pane] == request else { return false }
            let (sort, ascending) = (browser(pane).sort, browser(pane).ascending)
            let rows = await Task.detached(priority: .userInitiated) {
                FileTransferBrowserState.Rows(listing.entries, sort: sort, ascending: ascending)
            }.value
            guard navigationIDs[pane] == request else { return false }
            mutateBrowser(pane) { state in
                if mode == .push, state.path != listing.path { state.history.append(state.path) }
                if mode == .back, !state.history.isEmpty { state.history.removeLast() }
                state.apply(listing, rows: rows)
                state.busy = false
            }
            return true
        } catch {
            guard navigationIDs[pane] == request else { return false }
            mutateBrowser(pane) { $0.busy = false; $0.error = error.localizedDescription }
            return false
        }
    }

    func createFolder(_ pane: FileTransferPane, name: String) {
        let parent = browser(pane).path
        guard !parent.isEmpty else { return }
        let files = files
        Task {
            do {
                if pane == .local {
                    _ = try await Task.detached(priority: .utility) { try files.createDirectory(parentPath: parent, name: name) }.value
                } else {
                    guard let client = connectedClient else { throw DeskError.invalid("请先连接远端") }
                    _ = try await client.createDirectory(parentPath: parent, name: name)
                }
                if browser(pane).path == parent { refresh(pane) }
            } catch { mutateBrowser(pane) { $0.error = error.localizedDescription } }
        }
    }

    func toggle(_ pane: FileTransferPane, path: String) {
        select(pane, path: path, toggling: true)
    }

    func select(_ pane: FileTransferPane, path: String, extending: Bool = false, toggling: Bool = false) {
        mutateBrowser(pane) { $0.select(path, extending: extending, toggling: toggling) }
    }

    func selectAll(_ pane: FileTransferPane, selected: Bool) {
        mutateBrowser(pane) { $0.selectAll(selected) }
    }

    func sort(_ pane: FileTransferPane, by column: FileTransferBrowserState.Sort) {
        guard !browser(pane).busy else { return }
        mutateBrowser(pane) {
            if $0.sort == column { $0.ascending.toggle() }
            else { $0.sort = column; $0.ascending = true }
            $0.sortEntries()
        }
    }

    func canSend(_ pane: FileTransferPane, entry: FileBrowserEntry? = nil) -> Bool {
        let other = browser(pane == .local ? .remote : .local)
        guard connection.ready, !other.busy, !other.path.isEmpty else { return false }
        if let entry { return entry.kind != .volume }
        return browser(pane).hasSelectedTransferableEntry
    }

    @discardableResult
    func enqueue(from pane: FileTransferPane, entry: FileBrowserEntry? = nil) -> Bool {
        guard canSend(pane, entry: entry) else { return false }
        let state = browser(pane)
        let other: FileTransferPane = pane == .local ? .remote : .local
        guard let first = entry ?? state.sortedEntries.first(where: { state.selectedPaths.contains($0.path) && $0.kind != .volume }),
              let rows = makeRowDrag(pane, entry: first) else { return false }
        return dropRows(rows, into: other, at: browser(other).path)
    }

    func makeRowDrag(_ pane: FileTransferPane, entry: FileBrowserEntry) -> FileTransferRowDrag? {
        guard entry.kind != .volume else { return nil }
        let state = browser(pane)
        return .init(session: id, pane: pane, directory: state.path,
                     paths: state.selectedPaths.contains(entry.path) ? state.selectedPaths : [entry.path])
    }

    func canDrop(into pane: FileTransferPane, at directory: String, finder: Bool) -> Bool {
        let state = browser(pane)
        return !directory.isEmpty && state.path == directory && !state.busy && state.error == nil &&
            (connection.ready || (finder && pane == .local))
    }

    @discardableResult
    func dropRows(_ drag: FileTransferRowDrag, into pane: FileTransferPane, at directory: String) -> Bool {
        guard drag.session == id, drag.pane != pane,
              canDrop(into: pane, at: directory, finder: false) else { return false }
        let source = browser(drag.pane)
        guard source.path == drag.directory, !source.busy, source.error == nil else { return false }
        let chosen = source.sortedEntries.filter { drag.paths.contains($0.path) && $0.kind != .volume }
        return queue(chosen, from: drag.pane, virtualRoot: source.path.isEmpty, to: directory)
    }

    func dropFinderFiles(_ urls: [URL], into pane: FileTransferPane, at directory: String) async {
        guard canDrop(into: pane, at: directory, finder: true) else { return }
        if finderDropErrors[pane] != nil { finderDropErrors[pane] = nil }
        let files = files
        let result = await Task.detached(priority: .userInitiated) {
            var seen: Set<String> = []
            var entries: [FileBrowserEntry] = []
            var error: String?
            for url in urls where url.isFileURL && (url.host == nil || url.host == "" || url.host == "localhost") {
                let path = url.standardizedFileURL.path
                guard seen.insert(path).inserted else { continue }
                do {
                    if pane == .local { try files.copyFromFinder(path, to: directory) }
                    else { entries.append(try files.browserEntry(at: path)) }
                } catch let failure {
                    if error == nil { error = failure.localizedDescription }
                }
            }
            return (entries, error)
        }.value
        guard browser(pane).path == directory else { return }
        if pane == .local {
            if !browser(pane).busy { _ = await navigate(.local, to: directory, mode: .refresh) }
        } else if canDrop(into: pane, at: directory, finder: true) {
            queue(result.0, from: .local, virtualRoot: false, to: directory)
        }
        if let error = result.1, browser(pane).path == directory { finderDropErrors[pane] = error }
    }

    @discardableResult
    private func queue(_ entries: [FileBrowserEntry], from pane: FileTransferPane, virtualRoot: Bool, to destination: String) -> Bool {
        let items: [FileTransferTaskItem] = entries.compactMap { entry in
            guard entry.kind != .volume else { return nil }
            let name = virtualRoot ? (entry.path as NSString).lastPathComponent : entry.name
            guard let path = try? FileTransferPath.appending(destination, relativePath: name) else { return nil }
            return .init(direction: pane == .local ? .upload : .download, name: name,
                         isDirectory: entry.kind == .directory, sourcePath: entry.path,
                         destinationDirectory: destination, destinationPath: path, totalBytes: entry.size, sourceModifiedAt: entry.modifiedAt)
        }
        guard !items.isEmpty else { return false }
        tasks.append(contentsOf: items)
        try? checkpoint()
        beginWork()
        return true
    }

    func startAll() {
        for item in tasks where item.state.canStart && !item.cancelling { edit(item.id) { $0.state = .queued } }
        if case .disconnected = connection, tasks.contains(where: { $0.state == .queued || ($0.cancelling && $0.state != .interrupted) }) { reconnect() }
        beginWork()
    }

    func pauseAll() {
        for item in tasks where item.state.canPause { pause(item.id) }
    }

    func cancelAll() {
        for item in tasks where !item.state.finished { cancel(item.id) }
    }

    func clearFinished() {
        tasks.removeAll { $0.state.finished }
        try? checkpoint()
    }

    func remove(_ id: UUID) {
        guard let item = item(id), item.state.finished || item.state == .interrupted else { return }
        work[id] = nil
        tasks.removeAll { $0.id == id }
        try? checkpoint()
    }

    func resumeInterrupted(_ id: UUID) {
        guard let item = item(id), item.state == .interrupted,
              !isDistribution || (attempt == nil && recoveryStarts.isEmpty),
              recoveryStarts.insert(id).inserted else { return }
        recoveryError = nil
        let files = files
        let prior = work[id]
        let manifest = prior?.manifest
        let hashes = prior?.hashes
        Task {
            defer { recoveryStarts.remove(id) }
            do {
                try await Task.detached(priority: .utility) {
                    if item.direction == .download {
                        try files.verifyWritableDirectory(item.destinationDirectory)
                    } else {
                        guard let manifest, let hashes else {
                            throw DeskError.invalid("任务中断前尚未记录源文件校验值，请重新选择文件")
                        }
                        let current = try files.recoveryFingerprint(item.sourcePath)
                        guard manifest == current.0, hashes == current.1 else {
                            throw DeskError.invalid("源文件元数据或校验值已变化")
                        }
                    }
                }.value
                guard self.item(id)?.state == .interrupted else { return }
                recoveryChecks.insert(id)
                edit(id) { $0.state = .queued }
                try checkpoint()
                if case .disconnected = connection { reconnect() }
                beginWork()
            } catch {
                edit(id) { $0.state = .interrupted }
                recoveryError = error.localizedDescription
            }
        }
    }

    @Published private(set) var recoveryError: String?


    func start(_ id: UUID) {
        guard let item = item(id), item.state.canStart, !item.cancelling else { return }
        edit(id) { $0.state = .queued }
        if case .disconnected = connection { reconnect() }
        beginWork()
    }

    func pause(_ id: UUID) {
        guard let item = item(id), item.state.canPause, !item.cancelling else { return }
        if runningID != id { edit(id) { $0.state = .paused }; return }
        intents[id] = .pause
        signalStop(id, deleting: false)
    }

    func cancel(_ id: UUID) {
        guard let item = item(id), !item.state.finished, item.state != .interrupted, !item.cancelling else { return }
        if runningID != id, work[id]?.stepID == nil {
            endCancellation(id)
            if isDistribution, !hasTasks { shutdown() }
            return
        }
        intents[id] = .cancel
        edit(id) { $0.cancelling = true; $0.speedBytesPerSecond = 0 }
        try? checkpoint()
        if runningID == id { signalStop(id, deleting: true) }
        if isDistribution, case .disconnected = connection { reconnect() }
        beginWork()
    }

    private func signalStop(_ id: UUID, deleting: Bool) {
        guard let step = work[id]?.stepID, let client = connectedClient else { return }
        Task { try? await client.stopTransfer(id: step, deletePartial: deleting) }
    }

    private func beginWork() {
        guard worker == nil else { return }
        let canClean = tasks.contains { $0.state != .interrupted && $0.cancelling && ($0.direction == .download || connectedClient != nil) }
        guard canClean || (connectedClient != nil && tasks.contains { $0.state == .queued && !$0.cancelling }) else { return }
        worker = Task { [weak self] in await self?.processQueue() }
    }

    private func processQueue() async {
        defer {
            worker = nil
            if !windowVisible, !hasTasks || (isDistribution && tasks.allSatisfy({ $0.state.finished || $0.state == .interrupted })) {
                shutdown()
            }
        }
        while !Task.isCancelled {
            if let item = tasks.first(where: { $0.state != .interrupted && $0.cancelling && ($0.direction == .download || connectedClient != nil) }) {
                if !(await cleanup(item)) { return }
            } else if let client = connectedClient, let item = tasks.first(where: { $0.state == .queued && !$0.cancelling }) {
                await run(item, client: client)
            } else { return }
        }
    }

    private func cleanup(_ item: FileTransferTaskItem) async -> Bool {
        do {
            if let step = work[item.id], let id = step.stepID, let path = step.relativePath {
                if item.direction == .upload {
                    guard let client = connectedClient else { return false }
                    try await client.discardUpload(id: id, directory: item.destinationDirectory, relativePath: path)
                } else {
                    let files = files
                    try await Task.detached(priority: .utility) {
                        try files.discardPartial(id: id, directory: item.destinationDirectory, relativePath: path)
                    }.value
                }
            }
            endCancellation(item.id)
            return true
        } catch {
            if case FileTransferClientError.disconnected = error { return false }
            intents[item.id] = nil
            edit(item.id) { $0.cancelling = false; $0.state = .failed(error.localizedDescription) }
            return true
        }
    }

    private func endCancellation(_ id: UUID) {
        work[id] = nil
        intents[id] = nil
        edit(id) { $0.state = .cancelled; $0.cancelling = false; $0.speedBytesPerSecond = 0 }
        try? checkpoint()
    }

    private func run(_ item: FileTransferTaskItem, client: FileTransferClient) async {
        let id = item.id
        runningID = id
        defer { runningID = nil; try? checkpoint() }
        do {
            if recoveryChecks.contains(id), !(await client.supportsVerifiedRecovery) {
                throw DeskError.invalid("对端不支持带校验的恢复")
            }
            let plan: Work
            if let existing = work[id] {
                if item.direction == .download {
                    guard try await client.statTree(item.sourcePath) == existing.manifest else {
                        throw DeskError.invalid("远端文件元数据已变化")
                    }
                }
                plan = existing
            }
            else {
                edit(id) { $0.state = .preparing }
                let manifest: FileTreeManifest
                if item.direction == .upload {
                    let files = files
                    if target.recoveryIdentity != nil {
                        let fingerprint = try await Task.detached(priority: .utility) { try files.recoveryFingerprint(item.sourcePath) }.value
                        manifest = fingerprint.0
                        plan = Work(manifest)
                        plan.hashes = fingerprint.1
                    } else {
                        manifest = try await Task.detached(priority: .utility) { try files.statTree(item.sourcePath) }.value
                        plan = Work(manifest)
                    }
                } else {
                    manifest = try await client.statTree(item.sourcePath)
                    if recoveryChecks.contains(id), let root = manifest.entries.first {
                        guard root.isDirectory == item.isDirectory, root.size == item.totalBytes,
                              root.modifiedAt == item.sourceModifiedAt else { throw DeskError.invalid("远端文件元数据已变化") }
                    }
                    plan = Work(manifest)
                }
                work[id] = plan
                edit(id) { $0.totalBytes = manifest.entries.reduce(0) { total, entry in
                    total.addingReportingOverflow(entry.size).overflow ? .max : total + entry.size
                } }
            }
            if let tool = attempt?.candidate.tool {
                let pendingBytes = plan.manifest.entries.dropFirst(plan.cursor).reduce(UInt64(0)) { bytes, entry in
                    bytes.addingReportingOverflow(entry.size).overflow ? .max : bytes + entry.size
                }
                let approved = try await tool.confirmBatch(bytes: pendingBytes)
                guard approved, connectedClient === client, intents[id] == nil, !Task.isCancelled else {
                    if intents[id] != .cancel { edit(id) { $0.state = .paused } }
                    return
                }
            }
            try checkpoint()
            edit(id) { $0.state = .transferring }
            while plan.cursor < plan.manifest.entries.count {
                guard intents[id] == nil else { break }
                let entry = plan.manifest.entries[plan.cursor]
                let resolved = try await runStep(entry, plan: plan, item: item, client: client)
                plan.cursor += 1
                plan.committed += entry.size
                plan.stepID = nil
                plan.relativePath = nil
                edit(id) {
                    $0.transferredBytes = plan.committed
                    if entry.relativePath.isEmpty { $0.destinationPath = resolved }
                }
                try checkpoint()
            }
            if intents[id] == .cancel { return }
            if plan.cursor == plan.manifest.entries.count {
                try await flushHistory?()
                if intents[id] == .cancel { return }
                work[id] = nil
                complete(item)
            } else { edit(id) { $0.state = .paused; $0.speedBytesPerSecond = 0 } }
        } catch {
            if case let error as FileTransferClientError = error,
               case .disconnected = error, connectedClient === client { connectionLost(error) }
            if intents[id] == .cancel { return }
            edit(id) {
                $0.speedBytesPerSecond = 0
                if recoveryChecks.contains(id) {
                    $0.state = .interrupted
                    recoveryError = error.localizedDescription
                } else if intents[id] == .pause { $0.state = .paused }
                else if !isDistribution, case FileTransferClientError.disconnected(_, true) = error { $0.state = .queued }
                else { $0.state = .failed(error.localizedDescription) }
            }
        }
        intents[id] = nil
    }

    private func runStep(_ entry: FileTreeManifestEntry, plan: Work, item: FileTransferTaskItem,
                         client: FileTransferClient) async throws -> String {
        let relative = entry.relativePath.isEmpty ? item.name : item.name + "/" + entry.relativePath
        let destination = try FileTransferPath.appending(item.destinationDirectory, relativePath: relative)
        if entry.isDirectory {
            let parent = (destination as NSString).deletingLastPathComponent
            let name = (destination as NSString).lastPathComponent
            if item.direction == .upload { try await client.ensureDirectory(parentPath: parent, name: name) }
            else {
                let files = files
                try await Task.detached(priority: .utility) { try files.ensureDirectory(parentPath: parent, name: name) }.value
            }
            return destination
        }
        let source = entry.relativePath.isEmpty ? item.sourcePath
            : try FileTransferPath.appending(item.sourcePath, relativePath: entry.relativePath)
        let step = plan.stepID ?? (entry.relativePath.isEmpty ? item.id : UUID())
        plan.stepID = step
        plan.relativePath = relative
        plan.lastProgress = nil
        try checkpoint()
        if target.recoveryIdentity != nil { try await flushHistory?() }
        guard connectedClient === client else {
            throw FileTransferClientError.disconnected("文件传输已断开", mayTryAlternateRoute: true)
        }
        guard intents[item.id] == nil else { throw CancellationError() }
        let progress: @Sendable (FileTransferProgress) -> Void = { [weak self] progress in
            Task { @MainActor in self?.recordProgress(progress, id: item.id, step: step) }
        }
        let result: FileTransferResult
        if item.direction == .upload {
            result = try await client.upload(id: step, sourcePath: source, destinationDirectory: item.destinationDirectory,
                relativePath: relative, expectedSize: entry.size, expectedModifiedAt: entry.modifiedAt, expectedSHA256: plan.hashes?[entry.relativePath], progress: progress)
        } else {
            result = try await client.download(id: step, sourcePath: source, destinationDirectory: item.destinationDirectory,
                relativePath: relative, expectedSize: entry.size, expectedModifiedAt: entry.modifiedAt, progress: progress)
        }
        return result.finalPath
    }

    private func recordProgress(_ progress: FileTransferProgress, id: UUID, step: UUID) {
        guard let plan = work[id], plan.stepID == step, runningID == id, intents[id] == nil else { return }
        let now = SessionClock.uptime
        let offset = progress.receivedBytes
        if let last = plan.lastProgress {
            guard offset >= last.bytes, plan.committed + offset >= (item(id)?.transferredBytes ?? 0) else { return }
            if now - last.time >= 0.3 {
                plan.lastProgress = (now, offset)
                edit(id) {
                    $0.speedBytesPerSecond = Double(offset - last.bytes) / (now - last.time)
                }
            }
        } else {
            plan.lastProgress = (now, progress.resumeOffset)
            edit(id) { $0.speedBytesPerSecond = 0 }
        }
        edit(id) { $0.transferredBytes = plan.committed + offset }
    }

    private func complete(_ item: FileTransferTaskItem) {
        edit(item.id) { $0.state = .completed; $0.speedBytesPerSecond = 0 }
        guard !isDistribution else { return }
        let pane: FileTransferPane = item.direction == .upload ? .remote : .local
        if browser(pane).path == item.destinationDirectory { refresh(pane) }
    }

    private func item(_ id: UUID) -> FileTransferTaskItem? { tasks.first { $0.id == id } }

    private func edit(_ id: UUID, _ body: (inout FileTransferTaskItem) -> Void) {
        if let index = tasks.firstIndex(where: { $0.id == id }) { body(&tasks[index]) }
    }
}
