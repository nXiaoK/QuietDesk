import AppKit
import Combine
import QuietDeskCore

@MainActor
final class ScreenWallModel: ObservableObject {
    @Published private(set) var tiles: [ScreenWallTile] = []
    @Published private(set) var error: String?

    func add(_ peer: AccountPeerState, models: DeskModels) {
        add(title: peer.name, machineID: peer.uuid, models: models,
            prepare: { models.viewer.prepareAccountLaunch(peer) },
            control: { [weak models] in _ = models?.connectAccountDevice(peer) })
    }

    private func add(title: String, machineID: UUID, models: DeskModels,
                     prepare: () -> DeskModel.SessionLaunch?, control: @escaping () -> Void) {
        guard tiles.count < ScreenWallStream.maximumDevices else { return }
        guard !tiles.contains(where: { $0.machineID == machineID }) else {
            error = "已添加此设备"
            return
        }
        guard let launch = prepare() else {
            error = models.viewer.connectionError
            return
        }
        error = nil
        let session = DeskModel(mode: .viewer, services: models.services, screenWallViewer: true)
        let tile = ScreenWallTile(title: title, machineID: machineID, session: session,
                                  launchWall: { [weak session] in session?.startLaunchedSession(launch) },
                                  launchControl: control)
        tiles.append(tile)
        tile.start()
    }

    func remove(_ tile: ScreenWallTile) {
        tile.end("已移除")
        tiles.removeAll { $0 === tile }
    }

    func pause() {
        for tile in tiles where tile.session.active || tile.session.working || tile.session.connected {
            tile.end("已暂停 · 重新发起需对方同意")
        }
    }

    func close() {
        pause()
        tiles.removeAll()
        error = nil
    }
}
