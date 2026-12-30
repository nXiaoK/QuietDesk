import Combine
import Foundation

/// Swift's labelled associated values match the externally tagged Rust enum.
enum WorkspaceChange: Encodable {
    case devices(upsert: [WorkspaceSnapshot.Device], remove: [String], order: [String]?)
    case sessions(value: [WorkspaceSnapshot.Session])
    case sharing(value: WorkspaceSnapshot.Sharing)
    case preferences(value: [WorkspaceSnapshot.Setting])
    case notice(value: WorkspaceSnapshot.Notice?)
    case context(account: String?, signedIn: Bool, pages: [String], busy: Bool)
    case wallTiles(scope: String, upsert: [RPC.WallTile])
    case fileQueue(scope: String, value: RPC.FileQueue)
    case document(value: RPC.Document?)
}

struct WorkspaceUpdate: Encodable {
    let revision: UInt64
    let changes: [WorkspaceChange]
}

struct WorkspaceFeed {
    private var previous: WorkspaceSnapshot?

    mutating func baseline(_ snapshot: WorkspaceSnapshot) -> WorkspaceSnapshot {
        var snapshot = snapshot
        snapshot.revision = (previous?.revision ?? 0) + 1
        previous = snapshot
        return snapshot
    }

    mutating func advance(_ snapshot: WorkspaceSnapshot) -> WorkspaceUpdate? {
        guard let old = previous else { return nil }
        var changes = [WorkspaceChange]()
        if snapshot.devices != old.devices {
            let known = Dictionary(old.devices.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
            let order = snapshot.devices.map(\.id)
            let live = Set(order)
            let removed = old.devices.map(\.id).filter { !live.contains($0) }
            let upsert = snapshot.devices.filter { known[$0.id] != $0 }
            changes.append(.devices(upsert: upsert, remove: removed, order: order == old.devices.map(\.id) ? nil : order))
        }
        if old.sessions != snapshot.sessions { changes.append(.sessions(value: snapshot.sessions)) }
        if old.sharing != snapshot.sharing { changes.append(.sharing(value: snapshot.sharing)) }
        if old.preferences != snapshot.preferences { changes.append(.preferences(value: snapshot.preferences)) }
        if old.notice != snapshot.notice { changes.append(.notice(value: snapshot.notice)) }
        if old.busy != snapshot.busy || old.account != snapshot.account ||
            old.signedIn != snapshot.signedIn || old.pages != snapshot.pages {
            changes.append(.context(account: snapshot.account, signedIn: snapshot.signedIn,
                                    pages: snapshot.pages, busy: snapshot.busy))
        }
        if old.document != snapshot.document {
            if let before = old.document, let after = snapshot.document, before.scope == after.scope,
               before.message == after.message, before.warning == after.warning, before.spending == after.spending,
               case .files(var oldFiles) = before.content, case .files(let nextFiles) = after.content {
                oldFiles.queue = nextFiles.queue
                if oldFiles == nextFiles { changes.append(.fileQueue(scope: after.scope, value: nextFiles.queue)) }
                else { changes.append(.document(value: after)) }
            } else if let before = old.document, let after = snapshot.document, before.scope == after.scope,
                      before.message == after.message, before.warning == after.warning, before.spending == after.spending,
                      case .wall(var wall) = before.content, case .wall(let next) = after.content,
                      wall.tiles.map(\.id) == next.tiles.map(\.id) {
                let changed = zip(wall.tiles, next.tiles).compactMap { old, new in old == new ? nil : new }
                wall.tiles = next.tiles
                if wall == next { changes.append(.wallTiles(scope: after.scope, upsert: changed)) }
                else { changes.append(.document(value: after)) }
            } else { changes.append(.document(value: snapshot.document)) }
        }
        guard !changes.isEmpty else { return nil }
        return .init(revision: baseline(snapshot).revision, changes: changes)
    }
}

/// Observe only native publishers. Coalesce bursts on the main actor, after
/// @Published writes finish. File jobs and wall tiles own separate publishers.
@MainActor
final class WorkspaceEvents {
    private var subscriptions = Set<AnyCancellable>()
    private var live = Set<AnyCancellable>()
    private var pending: Task<Void, Never>?
    private var expiry: Task<Void, Never>?
    private var deadline = Date.distantPast
    private var publish: (() -> Void)?

    func bind(_ models: DeskModels, _ updates: UpdateController, _ ui: WorkspacePanels,
              publish: @escaping () -> Void) {
        subscriptions.removeAll()
        self.publish = publish
        ui.changed = { [weak self] in self?.schedule() }
        let account = models.services.account
        let changes = [models.changes, models.objectWillChange.eraseToAnyPublisher(),
                       updates.objectWillChange.eraseToAnyPublisher(), account.objectWillChange.eraseToAnyPublisher(),
                       account.addressBook.objectWillChange.eraseToAnyPublisher(),
                       models.screenWall.objectWillChange.eraseToAnyPublisher(),
                       ui.devicePreview.objectWillChange.eraseToAnyPublisher()]
        Publishers.MergeMany(changes).receive(on: DispatchQueue.main).sink { [weak self] _ in
            self?.schedule()
        }.store(in: &subscriptions)
    }

    func track(_ models: DeskModels, _ ui: WorkspacePanels) {
        live.removeAll()
        func observe(_ changes: ObservableObjectPublisher) {
            changes.receive(on: DispatchQueue.main).sink { [weak self] _ in self?.schedule() }.store(in: &live)
        }
        for session in models.fileTransfers.sessions { observe(session.objectWillChange) }
        for tile in models.screenWall.tiles {
            observe(tile.objectWillChange)
            observe(tile.session.objectWillChange)
        }
        if ui.page == "sharing" { observe(models.host.applicationSharing.objectWillChange) }
        if let id = ui.inbound?.id {
            let host = models.host
            if let session = host.inboundCollaboration(id) {
                observe(session.objectWillChange)
                observe(session.voice.objectWillChange)
            }
            if let tools = host.inboundTools(id) { observe(tools.objectWillChange) }
            if let printer = host.inboundPDFPrint(id) { observe(printer.objectWillChange) }
            if let bridge = host.inboundSerialBridge(id) { observe(bridge.objectWillChange) }
            if let camera = host.inboundCamera(id) { observe(camera.objectWillChange) }
            if let reverse = host.inboundReverseShare(id) { observe(reverse.objectWillChange) }
        }
        if let assistance = ui.assistance { observe(assistance.objectWillChange) }
        if let benchmark = ui.benchmark { observe(benchmark.objectWillChange) }
        let nextExpiry = [ui.codeExpiry, ui.idExpiry, ui.traffic.expiry, ui.enrollmentExpiry, ui.directory?.nextStaleFrame ?? .distantPast, ui.assistance?.expiry ?? .distantPast].filter { $0 > Date() }.min() ?? .distantPast
        if deadline != nextExpiry {
            expiry?.cancel()
            deadline = nextExpiry
            let seconds = deadline.timeIntervalSinceNow
            if seconds > 0 {
                expiry = Task { [weak self] in
                    try? await Task.sleep(for: .seconds(seconds))
                    if !Task.isCancelled { self?.schedule() }
                }
            }
        }
    }

    func schedule() {
        guard pending == nil else { return }
        pending = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard let self, !Task.isCancelled else { return }
            pending = nil
            publish?()
        }
    }
}
