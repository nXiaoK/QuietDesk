import AppKit
import Combine
import QuietDeskCore

enum WorkspaceImage {
    /// A display-only, bounded thumbnail. Decoding, authorization and full size
    /// frames stay in the desktop process. No file or local web server is used.
    @MainActor
    static func jpeg(_ image: CGImage?) -> String? {
        guard let image, image.width > 0, image.height > 0 else { return nil }
        let scale = min(1, 480 / Double(max(image.width, image.height)))
        let width = max(1, Int(Double(image.width) * scale)), height = max(1, Int(Double(image.height) * scale))
        guard let canvas = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                     space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue) else { return nil }
        canvas.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let small = canvas.makeImage(),
              let data = NSBitmapImageRep(cgImage: small).representation(using: .jpeg, properties: [.compressionFactor: 0.65]),
              data.count <= 128 * 1024 else { return nil }
        return data.base64EncodedString()
    }
}

extension WorkspacePanels {
    func preview(_ models: DeskModels, target: FocusedDevicePreview.Target,
                      fetch: @escaping @MainActor () async -> DeviceCardPreview?) -> String? {
        guard models.desktop.focused, !models.viewer.viewerApplicationOnly else {
            devicePreview.update(nil)
            return nil
        }
        devicePreview.update(.init(target: target, isFocused: true), fetch: fetch)
        return WorkspaceImage.jpeg(devicePreview.image(for: target))
    }
}

@MainActor
final class WorkspaceDirectory {
    private let binding: AccountInstallationBinding?
    private let account: AccountModel
    private let wall: ScreenWallModel
    private var subscriptions: Set<AnyCancellable> = []
    private var thumbnails: [UUID: (Date, String)] = [:]

    var nextStaleFrame: Date {
        let now = Date()
        return wall.tiles.compactMap { $0.image == nil ? nil : $0.lastFrame?.addingTimeInterval(5) }
            .filter { $0 > now }.min() ?? .distantPast
    }

    init(_ models: DeskModels) {
        account = models.services.account
        binding = AccountInstallationBinding(snapshot: account.snapshot)
        wall = models.screenWall
        account.$snapshot.sink { [weak self] state in
            guard let self else { return }
            if state?.phase != .loggedIn || AccountInstallationBinding(snapshot: state) != binding {
                stop()
            }
        }.store(in: &subscriptions)
        NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.willSleepNotification)
            .sink { [weak self] _ in self?.pause() }.store(in: &subscriptions)
    }

    func pause() { thumbnails.removeAll(); wall.pause() }

    func stop() {
        thumbnails.removeAll()
        wall.close()
        subscriptions.removeAll()
    }

    private var current: Bool {
        account.snapshot?.phase == .loggedIn && binding != nil && AccountInstallationBinding(snapshot: account.snapshot) == binding
    }

    func state(_ models: DeskModels, _ ui: WorkspacePanels) -> RPC.WallState {
        let t = ui.t
        let config = ScreenWallStream.settings
        var result = RPC.WallState(limit: ScreenWallStream.maximumDevices, edge: config.longestEdge, fps: config.framesPerSecond,
                                   focused: models.desktop.focused, devices: [], tiles: [], error: wall.error.map(QuietDeskText.text))
        guard current, let snapshot = account.snapshot else {
            stop()
            result.error = t("账号或目录已变化，请重新打开。", "The account or directory changed. Reopen this page.")
            return result
        }
        let peers = account.addressBook.ordered(snapshot.devices.filter { !$0.isSelf && $0.representedBy == nil })
        let full = wall.tiles.count >= result.limit
        let watched = Set(wall.tiles.map(\.machineID))
        result.devices = peers.map { peer in
            let watching = watched.contains(peer.uuid)
            return .init(id: ui.rowID(models.desktop.peerID(peer, snapshot)), name: account.addressBook.title(peer),
                         nid: String(peer.nid), platform: peer.platform,
                         enabled: result.focused && !full && !watching && eligible(peer), watching: watching)
        }
        let now = Date()
        var next: [UUID: (Date, String)] = [:]
        result.tiles = wall.tiles.map { tile in
            let session = tile.session
            let label = tile.hostName ?? tile.title
            let live = peers.first { $0.uuid == tile.machineID }.map(eligible) == true
            let active = session.active || session.working || session.connected
            let status = tile.endStatus ?? session.connectionError ?? (tile.image == nil ? session.status :
                tile.isFrameStale(at: now) ? t("画面未更新", "Image stale") : t("在线 · 仅观看", "Online · View only"))
            if result.focused, active, let image = tile.image, let frame = tile.lastFrame {
                if let cached = thumbnails[tile.id], frame == cached.0 { next[tile.id] = cached }
                else if let jpeg = WorkspaceImage.jpeg(image) { next[tile.id] = (frame, jpeg) }
            }
            return .init(id: tile.id.uuidString, name: label, status: QuietDeskText.text(status),
                         lastFrame: tile.lastFrame?.formatted(date: .omitted, time: .standard), image: next[tile.id]?.1,
                         retry: result.focused && live && !active, control: result.focused && live, active: active)
        }
        thumbnails = next
        return result
    }

    private func eligible(_ peer: AccountPeerState) -> Bool {
        peer.online && !peer.isSelf && peer.representedBy == nil && peer.platform.lowercased() == "macos"
    }

    func apply(_ operation: RPC.Operation, _ models: DeskModels, _ ui: WorkspacePanels) throws {
        guard case .wallAction(let input) = operation, current, let snapshot = account.snapshot else { throw RPC.Failure.stale }
        if input.step == .pause { pause(); return }
        guard let id = input.id else { throw RPC.Failure.stale }
        if input.step == .add {
            guard models.desktop.focused, wall.tiles.count < ScreenWallStream.maximumDevices,
                  let peer = snapshot.devices.first(where: { eligible($0) && ui.rowID(models.desktop.peerID($0, snapshot)) == id }),
                  !wall.tiles.contains(where: { $0.machineID == peer.uuid }) else { throw RPC.Failure.stale }
            wall.add(peer, models: models)
            return
        }
        guard let tile = wall.tiles.first(where: { $0.id.uuidString == id }) else { throw RPC.Failure.stale }
        if input.step == .remove {
            thumbnails[tile.id] = nil
            wall.remove(tile)
            return
        }
        guard models.desktop.focused, snapshot.devices.contains(where: { $0.uuid == tile.machineID && eligible($0) }) else {
            throw RPC.Failure.stale
        }
        switch input.step {
        case .retry where !tile.session.active && !tile.session.working && !tile.session.connected: tile.start()
        case .control:
            thumbnails[tile.id] = nil
            tile.end("已结束观看")
            tile.launchControl()
        default: throw RPC.Failure.stale
        }
    }
}
