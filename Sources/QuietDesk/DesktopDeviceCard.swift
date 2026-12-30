import AppKit
import QuietDeskCore

extension WorkspacePanels {
    func deviceCard(_ models: DeskModels) -> RPC.DeviceCard? {
        let viewer = models.viewer
        let account = models.services.account
        if let record = viewer.connections.first(where: { models.desktop.savedID($0) == selectedDevice }) {
            let image = preview(models, target: .record(record.id)) { await models.devicePreview(for: record) }
            let endpoint = ConnectionEntryPresentation.endpoint(record, relayNodeNames: viewer.relayNodeNames)
            let live = models.existingSession(for: record)?.activeSessionSummary
            let status = ConnectionEntryPresentation.status(session: live, liveTitle: live?.statusLabel)
            let routes = viewer.switchableRelayOptions(for: record).map { option in
                RPC.NodeOption(id: rowID(option.id), name: viewer.relayNodeDisplayName(option.id), latency: option.latencyLabel)
            }
            let wol = record.wakeOnLAN.map {
                RPC.WakeData(mac: $0.macAddress.formatted, broadcast: $0.broadcastAddress ?? "", port: $0.port)
            }
            return .init(name: record.displayName, endpoint: endpoint, status: QuietDeskText.text(status),
                         route: QuietDeskText.text(ConnectionEntryPresentation.route(record)),
                         quality: QuietDeskText.text(ConnectionEntryPresentation.savedQualityLabel(record)),
                         thumbnail: image, recent: recent(record), saved: true, favorite: record.favorite == true,
                         canConnect: true, files: true, mapping: true, benchmark: true, needsCode: !AccountAddress.hasPrefix(record.address),
                         viewOnly: viewOnly, applications: true, appOnly: viewer.viewerApplicationOnly, order: order(models, record),
                         routes: routes, probing: viewer.relayProbing, wake: .init(saved: wol, adapters: [], status: viewer.wakeStatusNotice))
        }
        guard let state = account.snapshot, account.isLoggedIn,
              let peer = state.devices.first(where: { !$0.isSelf && $0.representedBy == nil && models.desktop.peerID($0, state) == selectedDevice })
        else { devicePreview.update(nil); return nil }
        let available = state.phase == .loggedIn && peer.status == .connectable
        let image = AccountInstallationBinding(snapshot: state).flatMap { owner in
            preview(models, target: .account(owner, peer.id)) { await models.devicePreview(for: peer) }
        }
        let info = [peer.platform, peer.model, peer.appVersion, "ID \(peer.nid)"].filter { !$0.isEmpty }.joined(separator: " · ")
        let record = viewer.connections.first(where: { $0.deviceID == peer.uuid && (try? AccountAddress.parsed($0.address))?.nid == peer.nid })
        let book = account.addressBook
        return .init(name: book.title(peer), endpoint: info, thumbnail: image, lastSeen: peer.lastSeen > 0 ? peer.lastSeen : nil,
                     recent: record.map(recent) ?? [], saved: false, favorite: book.value(peer.bookReference)?.pinned == true,
                     canConnect: available, files: available, mapping: viewer.portMappingRecord(for: peer) != nil, benchmark: false,
                     needsCode: false, viewOnly: viewOnly, applications: peer.platform.lowercased().contains("mac"),
                     appOnly: viewer.viewerApplicationOnly, routes: [], probing: false,
                     book: book.available ? bookRecord(book, peer.bookReference, title: t("个人设备资料", "Address book")) : nil)
    }

    private func recent(_ record: ConnectionRecord) -> [RPC.RecentConnection] {
        ([record.lastConnected] + record.previousConnections).compactMap {
            let date = $0.timeIntervalSince1970
            guard date.isFinite, date > 0, date < 253402300800 else { return nil }
            return .init(time: Int64(date), detail: t("已连接", "Connected"))
        }
    }

    private func order(_ models: DeskModels, _ record: ConnectionRecord) -> RPC.OrderState? {
        let ids = models.arrangedConnections.map(\.id)
        guard let index = ids.firstIndex(of: record.id), ids.count > 1 else { return nil }
        return .init(version: rowID(ids.map(\.uuidString).joined()), index: index, count: ids.count)
    }

    func changeDevice(_ operation: RPC.Operation, _ models: DeskModels) throws {
        let viewer = models.viewer
        let account = models.services.account
        if let record = viewer.connections.first(where: { models.desktop.savedID($0) == selectedDevice }) {
            switch operation {
            case .deviceAction(let request): try savedAction(request, record, models)
            case .setFavorite(let input): viewer.setFavorite(record.id, enabled: input.enabled)
            case .renameDevice(let input):
                do { try viewer.renameConnection(id: record.id, to: input.name) }
                catch { throw RPC.Failure.invalid("name", error.localizedDescription) }
                message = t("名称已保存。", "Name saved.")
            case .saveWake(let input):
                let mac: MACAddress
                do { mac = try MACAddress(parsing: input.mac) }
                catch { throw RPC.Failure.invalid("mac", error.localizedDescription) }
                guard input.port > 0 else { throw RPC.Failure.invalid("port", t("请填写有效的端口。", "Enter a valid port.")) }
                let value: WakeOnLANConfiguration
                do { value = try .init(macAddress: mac, broadcastAddress: input.broadcast, port: input.port) }
                catch { throw RPC.Failure.invalid("broadcast", error.localizedDescription) }
                try viewer.saveWakeOnLAN(value, for: record.id)
                message = t("网络唤醒配置已保存。", "Wake on LAN saved.")
            case .reorderDevice(let input):
                guard let live = order(models, record), live.version == input.version,
                      input.direction == .up ? live.index > 0 : live.index < live.count - 1 else { throw RPC.Failure.stale }
                models.moveDevices(from: IndexSet(integer: live.index), to: input.direction == .up ? live.index - 1 : live.index + 2)
            default: throw RPC.Failure.stale
            }
            return
        }
        guard let state = account.snapshot, account.isLoggedIn,
              let peer = state.devices.first(where: { !$0.isSelf && $0.representedBy == nil && models.desktop.peerID($0, state) == selectedDevice })
        else { throw RPC.Failure.stale }
        switch operation {
        case .editBook(let input):
            try changeBook(input, book: account.addressBook, ref: peer.bookReference)
        case .deviceAction(let request):
            switch request.task {
            case .mapping:
                guard let record = viewer.portMappingRecord(for: peer) else { throw RPC.Failure.stale }
                openMapping(record.id)
            case .connect, .files:
                guard state.phase == .loggedIn, peer.status == .connectable else { throw RPC.Failure.stale }
                if request.task == .files {
                    models.openFileTransfer(peer)
                    consumeFileError(models)
                } else {
                    try attempt(models, applicationOnly: request.applicationOnly == true) {
                        models.connectAccountDevice(peer, startViewOnly: request.viewOnly ?? viewOnly)
                    }
                }
            default: throw RPC.Failure.stale
            }
        default: throw RPC.Failure.stale
        }
    }

    private func savedAction(_ request: RPC.DeviceRequest, _ record: ConnectionRecord, _ models: DeskModels) throws {
        let viewer = models.viewer
        switch request.task {
        case .connect, .files:
            let secret = request.secret ?? ""
            guard secret.isEmpty || (!AccountAddress.hasPrefix(record.address) && (try? PairingKey(code: secret)) != nil) else {
                throw RPC.Failure.invalid("secret", t("请检查配对码。", "Check the pairing code."))
            }
            let draft = ConnectionEntryDraft(address: record.address, port: String(record.port), code: secret, strategy: record.relay?.strategy ?? .direct,
                                             deviceID: record.relay?.deviceID.uuidString ?? "", recordID: record.id)
            if request.task == .files {
                if !secret.isEmpty { try openFiles(models, draft: draft); return }
                guard models.canOpenFileTransferWithoutPrompt(record) else {
                    throw RPC.Failure.invalid("secret", t("请填写配对码。", "Enter a pairing code."))
                }
                models.openFileTransfer(record)
                consumeFileError(models)
                return
            }
            let watch = request.viewOnly ?? viewOnly
            if let node = request.node {
                guard let route = viewer.switchableRelayOptions(for: record).first(where: { rowID($0.id) == node }) else { throw RPC.Failure.stale }
                try attempt(models, applicationOnly: request.applicationOnly == true) {
                    models.connectSavedRecord(record, viaRelayNode: route.id, startViewOnly: watch)
                }
            } else {
                try attempt(models, draft: secret.isEmpty ? nil : draft, applicationOnly: request.applicationOnly == true) {
                    secret.isEmpty ? models.quickConnect(record, startViewOnly: watch) : models.connectFromHub(startViewOnly: watch)
                }
            }
        case .wake:
            guard record.wakeOnLAN != nil else { throw RPC.Failure.stale }
            viewer.sendWakeOnLAN(for: record)
        case .clearWake: try viewer.saveWakeOnLAN(nil, for: record.id)
        case .probe:
            guard !viewer.relayProbing, !viewer.switchableRelayOptions(for: record).isEmpty else { throw RPC.Failure.stale }
            viewer.probeRelayNodes(for: record)
        case .mapping: openMapping(record.id)
        case .benchmark:
            open("benchmark")
            benchmark = RouteQualityBenchmarkRunner(model: viewer, record: record)
        case .forget:
            viewer.removeConnection(record)
            if viewer.error == nil { dismiss() }
        }
    }
}
