import AppKit
import QuietDeskCore

extension WorkspacePanels {
    private func binding(_ account: AccountModel) -> String? {
        guard account.isLoggedIn, let state = account.snapshot, state.phase == .loggedIn, let owner = state.account?.id else { return nil }
        return rowID("dial:\(owner):\(state.device.uuid)")
    }

    func launcher(_ models: DeskModels) -> RPC.Launcher {
        let viewer = models.viewer
        let nearby = viewer.discoveredLANHosts.map { device in
            let match = BonjourDiscovery.matchingRecord(for: device, in: viewer.connections)
            let address = device.host.contains(":") ? "[\(device.host)]" : device.host
            return RPC.Nearby(id: rowID(device.id + device.endpointLabel), name: device.serviceName,
                              endpoint: "\(address):\(device.port)", saved: match.map(models.desktop.savedID))
        }
        let options = viewer.canDialRelay ? viewer.relayNodes.map {
            RPC.OptionName(id: relayRowID($0, viewer), name: viewer.relayNodeDisplayName($0))
        } : []
        return .init(requested: requestedID.map(String.init), viewOnly: requestedID != nil ? viewOnly : viewer.viewerViewOnlyLock,
                     applications: true, appOnly: viewer.viewerApplicationOnly, directTools: true, routes: options,
                     handoff: [.rdp, .vnc, .ssh],
                     lan: .init(items: nearby, adapters: [], busy: viewer.lanScanning,
                                status: viewer.lanScanStatus.isEmpty ? nil : QuietDeskText.text(viewer.lanScanStatus)),
                     binding: binding(models.services.account))
    }

    func launch(_ operation: RPC.Operation, _ models: DeskModels) throws {
        let viewer = models.viewer
        switch operation {
        case .discover(let input):
            switch input.step {
            case .start, .refresh:
                guard !viewer.lanScanning, !viewer.working, !viewer.active else { throw RPC.Failure(code: "busy") }
                scanningModel = viewer
                viewer.startLANScan()
            case .stop:
                viewer.stopLANScan()
                scanningModel = nil
            case .resolve: throw RPC.Failure.stale
            }
        case .openSystemClient(let input):
            guard let service = SystemClientService(rawValue: input.service.rawValue.uppercased()) else { throw RPC.Failure.stale }
            let target: SystemClientTarget
            do { target = try SystemClientTarget(service: service, host: input.host, port: input.port.map(String.init) ?? "", user: input.user) }
            catch { throw RPC.Failure.invalid("host", error.localizedDescription) }
            let current = token
            Task {
                do { try await target.open() }
                catch { if self.token == current { self.problem = error.localizedDescription } }
            }
        case .dial(let input):
            guard input.target.utf8.count <= 512, input.secret.utf8.count <= 512,
                  input.target.rangeOfCharacter(from: .controlCharacters) == nil,
                  input.secret.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw RPC.Failure.invalid("target", t("请检查目标和凭据格式。", "Check the target and credential."))
            }
            guard !viewer.isRunningRouteBenchmark, !viewer.working, !viewer.active else { throw RPC.Failure(code: "busy") }
            if input.kind == .deviceId { try dialID(input, models) }
            else { try dialAddress(input, models) }
        default: throw RPC.Failure.stale
        }
    }

    private func dialID(_ input: RPC.Dial, _ models: DeskModels) throws {
        let account = models.services.account
        guard let current = binding(account), current == input.binding, let state = account.snapshot else { throw RPC.Failure.stale }
        guard !account.busy else { throw RPC.Failure(code: "busy") }
        guard input.mode == .desktop, input.path == .automatic, input.node == nil,
              let address = try? AccountIDConnection.parseAddress(input.target), address.nid != state.device.nid else {
            throw RPC.Failure.invalid("target", t("请输入其他设备的 9 位 ID。", "Enter another device's nine-digit ID."))
        }
        guard !input.secret.isEmpty || state.devices.contains(where: { !$0.isSelf && $0.nid == address.nid }) else {
            throw RPC.Failure.invalid("secret", t("请输入目标设备的密码或临时码。", "Enter the remote password or temporary code."))
        }
        try attempt(models, applicationOnly: input.applicationOnly) {
            models.connectByID(address, secret: input.secret.isEmpty ? nil : input.secret, save: input.remember, startViewOnly: input.viewOnly)
        }
    }

    func connectionDraft(_ input: RPC.Dial, relayEnabled: Bool) throws -> ConnectionEntryDraft {
        var result = ConnectionEntryDraft(address: input.target, port: String(input.port), code: input.secret,
                                          strategy: RelayConnectionStrategy(rawValue: input.path.rawValue) ?? .direct,
                                          deviceID: input.device ?? "", startViewOnly: input.viewOnly)
        if input.kind == .invitation {
            guard input.secret.isEmpty, input.path == .direct, let invitation = ConnectionInvitation(text: input.target) else {
                throw RPC.Failure.invalid("target", t("邀请链接不完整或无效。", "The invitation is incomplete or invalid."))
            }
            result.address = invitation.address
            result.port = String(invitation.port)
            result.code = invitation.code
        } else if input.kind != .address || input.target.contains("@") || AccountAddress.hasPrefix(input.target) {
            throw RPC.Failure.invalid("target", t("请使用主机名或 IP 地址。", "Enter a host name or an IP address."))
        }
        guard result.strategy == .direct || relayEnabled else { throw RPC.Failure.stale }
        if let field = ConnectionEntryPresentation.firstIncompleteField(relayEnabled: relayEnabled, strategy: result.strategy,
                address: result.address, port: result.port, deviceID: result.deviceID, code: result.code) {
            switch field {
            case .address: throw RPC.Failure.invalid("target", t("请检查连接地址。", "Check the address."))
            case .port: throw RPC.Failure.invalid("target", t("端口须为 1 到 65535。", "Use a port from 1 to 65535."))
            case .deviceID: throw RPC.Failure.invalid("device", t("请填写完整的中继设备标识。", "Enter the complete relay device ID."))
            case .code: throw RPC.Failure.invalid("secret", t("请填写有效的配对码。", "Enter a valid pairing code."))
            }
        }
        return result
    }

    private func dialAddress(_ input: RPC.Dial, _ models: DeskModels) throws {
        let viewer = models.viewer
        let draft = try connectionDraft(input, relayEnabled: viewer.canDialRelay)
        let previous = viewer.relayNodeChoice
        if draft.strategy != .direct {
            if let selected = input.node {
                guard let node = viewer.relayNodes.first(where: { relayRowID($0, viewer) == selected }) else { throw RPC.Failure.stale }
                viewer.relayNodeChoice = node
            } else { viewer.relayNodeChoice = "" }
        }
        do {
            switch input.mode {
            case .desktop:
                try attempt(models, draft: draft, applicationOnly: input.applicationOnly) {
                    models.connectFromHub(startViewOnly: input.viewOnly)
                }
            case .files:
                defer { viewer.relayNodeChoice = previous }
                try openFiles(models, draft: draft)
            case .mapping:
                let old = viewer.hubConnectionDraft
                defer { viewer.hubConnectionDraft = old; viewer.relayNodeChoice = previous }
                viewer.hubConnectionDraft = draft
                openMapping(try viewer.savePortMappingDevice())
            }
        } catch {
            if previous != viewer.relayNodeChoice { viewer.relayNodeChoice = previous }
            throw error
        }
    }
}
