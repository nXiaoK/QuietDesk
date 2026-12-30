import AppKit
import QuietDeskCore

extension WorkspacePanels {
    func sharingState(_ models: DeskModels) -> RPC.HostState {
        let host = models.host
        let account = models.services.account
        let canStop = host.active || host.working || host.presentationRoom != nil
        let listenerLocked = canStop || host.mappingHosting || host.fileTransferHosting
        let port = host.activeHostListenerPort ?? UInt16(host.hostPort) ?? 0
        let screens = host.screens.map { RPC.OptionName(id: String($0.id), name: $0.name) }
        let selection = screens.first(where: { $0.id == String(host.displayID) })?.id
        let settings = RPC.HostOptions(port: port, display: selection, control: host.hostAllowsRemoteControl)
        let visitors = host.inboundSessionRows.map { row in
            RPC.LiveVisitor(id: row.id.uuidString, name: row.name, status: row.status(english: english), controls: row.selected,
                            canChange: !host.inputHandoffPending && approval == nil && (row.selected || row.canSelect),
                            tools: true, note: false, display: false)
        }
        let trusted = host.approvedConnectionDevices.map {
            RPC.TrustedViewer(id: $0.id.uuidString, name: $0.name, approvedAt: Int64($0.approvedAt.timeIntervalSince1970))
        }
        let endpoint = host.accountPublicEndpoint
        let direct = RPC.DirectEndpoint(ip: endpoint?.ip ?? "", port: endpoint?.port, reverse: host.reverseDirectEnabled)
        let room = host.presentationRoom
        return .init(status: host.status, alert: host.error ?? host.approvedConnectionStorageError ?? host.displayFallbackNotice,
                     settings: settings, displays: screens, locked: listenerLocked, changingDisplay: host.working || host.displaySwitchWorking,
                     canStop: canStop, passwordNeeded: !canStop && host.needsUnattendedPassword, lockArmed: false, badge: badge(account),
                     pairing: sharingCode(host, port: port), visitors: visitors, trusted: trusted, canPresent: host.canStartPresentation,
                     presenting: room != nil, audience: room?.viewers.count ?? 0, maximum: PresentationRoom.maximumViewers,
                     endpoint: account.snapshot?.phase == .loggedIn ? direct : nil, applications: hostApplications(models),
                     tools: inbound?.state(self, models))
    }

    private func sharingCode(_ host: DeskModel, port: UInt16) -> RPC.SharingCode {
        let endpoints = ConnectionInvitationEndpoint.candidates(localAddresses: ConnectionInvitation.localAddresses())
        let choices = endpoints.map { RPC.ShareAddress(address: $0.address, label: $0.endpointLabel(port: String(port))) }
        var result = RPC.SharingCode(available: !host.hostCode.isEmpty && port > 0, canRestore: true, endpoints: choices)
        if let address = qrAddress, codeExpiry > Date(), choices.contains(where: { $0.address == address }),
           let key = try? PairingKey(code: host.hostCode),
           let invitation = try? ConnectionInvitation(address: address, port: port, key: key),
           let matrix = ConnectionQRCode.encodeMatrix(Data(invitation.text.utf8)) {
            result.qrAddress = address
            result.qr = String(decoding: matrix.modules.map { $0 ? UInt8(49) : 48 }, as: UTF8.self)
        }
        return result
    }

    func changeSharing(_ operation: RPC.Operation, _ models: DeskModels) throws {
        let host = models.host
        let live = sharingState(models)
        let account = models.services.account
        if let inbound {
            if case .hostSession(let input) = operation, input.step == .back, input.key == inbound.id.uuidString {
                inbound.pause()
                approval?.cancelRequest()
                self.inbound = nil
                resetFields()
                return
            }
            try inbound.execute(operation, self, models)
            return
        }
        switch operation {
        case .identityCode(let input): try changeCode(input, account)
        case .checkPermission(let request): try handlePermission(request.action, models)
        case .configureHost(let input):
            if input.start {
                guard !live.canStop else { throw RPC.Failure.stale }
                if live.passwordNeeded {
                    open("access")
                    message = t("请先设置六位无人值守密码，再开启共享。", "Set a six-digit PIN before sharing.")
                    return
                }
                if host.hostCode.isEmpty && account.snapshot?.phase != .loggedIn {
                    throw RPC.Failure.invalid("pairing", t("请先生成或恢复配对码。", "Generate or restore a pairing code first."))
                }
            }
            try configure(host, input.settings, live)
            if input.start {
                host.startHosting()
                if host.working || host.active, let badge = live.badge, badge.canReveal {
                    try? changeCode(.init(key: badge.key, step: .show), account)
                }
            } else { message = t("共享设置已更新。", "Sharing settings updated.") }
        case .endHost where live.canStop: hideCodes(); host.stop()
        case .setPairing(let request): try changePairing(request, host, live)
        case .trustRefresh: host.refreshApprovedConnectionDevices()
        case .trustRevoke(let target):
            guard let id = UUID(uuidString: target.id), host.approvedConnectionDevices.contains(where: { $0.id == id }) else { throw RPC.Failure.stale }
            host.revokeApprovedConnectionDevice(id: id)
        case .presentScreen(let target):
            guard live.canPresent, let display = host.screens.first(where: { String($0.id) == target.id }) else { throw RPC.Failure.stale }
            host.startPresentation(displayID: display.id)
        case .changeViewer(let request):
            guard let row = host.inboundSessionRows.first(where: { $0.id.uuidString == request.id }) else { throw RPC.Failure.stale }
            switch request.step {
            case .tools:
                hideCodes()
                inbound = WorkspaceInbound(row.id)
                resetFields()
            case .disconnect: host.disconnectInboundSession(row.id)
            case .grant, .withdraw:
                let holder = host.inboundSessionRows.first(where: { $0.selected })?.id
                guard holder?.uuidString == request.expectedOwner, (request.step == .withdraw) == row.selected,
                      !host.inputHandoffPending, approval == nil, row.selected || row.canSelect else { throw RPC.Failure.stale }
                requestHandoff(host, row, expected: holder)
            default: throw RPC.Failure.stale
            }
        case .clearEndpoint where live.endpoint?.port != nil: host.setAccountPublicEndpoint(nil)
        case .setEndpoint(let request) where live.endpoint != nil:
            if !request.ip.isEmpty || request.port != nil {
                switch AccountPublicDirectEndpoint.Draft(ip: request.ip, port: request.port.map(String.init) ?? "") {
                case .valid(let endpoint): host.setAccountPublicEndpoint(endpoint)
                case .missingIP, .invalidIP: throw RPC.Failure.invalid("ip", t("请输入有效的公网 IP。", "Enter a valid public IP address."))
                case .missingPort, .invalidPort: throw RPC.Failure.invalid("publicPort", t("请检查公网端口。", "Check the public port."))
                }
            }
            host.reverseDirectEnabled = request.reverse
            message = t("公网直连设置已保存。", "Direct connection settings saved.")
        case .changeApplications(let request): try changeApplications(request, models)
        default: throw RPC.Failure.stale
        }
    }

    private func configure(_ host: DeskModel, _ values: RPC.HostOptions, _ state: RPC.HostState) throws {
        guard !host.working, values.lockNext == nil else { throw RPC.Failure.stale }
        guard values.port > 0 else {
            throw RPC.Failure.invalid("port", t("端口须为 1 到 65535。", "Use a port from 1 to 65535."))
        }
        guard !state.locked || values.port == state.settings.port,
              values.display == state.settings.display || (!state.changingDisplay && state.displays.contains(where: { $0.id == values.display }))
        else { throw RPC.Failure.stale }
        if !state.locked { host.hostPort = String(values.port) }
        if let display = values.display.flatMap(UInt32.init), display != host.displayID { host.chooseDisplay(display) }
        if host.hostAllowsRemoteControl != values.control { host.setHostAllowsRemoteControl(values.control) }
    }

    private func changePairing(_ request: RPC.PairRequest, _ host: DeskModel, _ state: RPC.HostState) throws {
        switch request.step {
        case .copy where state.pairing.available:
            host.copyHostCode()
            message = host.clipboardStatus
        case .generate where !state.locked: host.regenerateKey(); hideCodes()
        case .restore where !state.locked:
            guard let secret = request.secret, host.restoreHostCode(secret) else {
                throw RPC.Failure.invalid("pairing", host.error ?? t("配对码无效", "Invalid pairing code"))
            }
            hideCodes()
        case .hideQr: qrAddress = nil; codeExpiry = .distantPast
        case .showQr, .copyInvite:
            guard state.pairing.available, let address = request.address, request.port == state.settings.port,
                  state.pairing.endpoints.contains(where: { $0.address == address }) else { throw RPC.Failure.stale }
            if request.step == .copyInvite { message = host.copyConnectionInvitation(address: address) }
            else {
                qrAddress = address
                codeExpiry = Date().addingTimeInterval(60)
                if sharingCode(host, port: state.settings.port).qr == nil {
                    qrAddress = nil
                    throw RPC.Failure(code: "failed", message: t("无法生成连接二维码。", "Could not generate a QR code."))
                }
            }
        default: throw RPC.Failure.stale
        }
    }
    private func requestHandoff(_ host: DeskModel, _ row: InboundSessionRow, expected: UUID?) {
        guard approval == nil else { return }
        let current = token
        let label = row.selected ? t("收回键鼠控制？", "Revoke control?") : t("将键鼠控制交给此设备？", "Allow this device to control the desktop?")
        let since = ProcessInfo.processInfo.systemUptime
        approval = WorkspaceLocalApproval(label, detail: row.name + "\n" + row.status(english: english), approve: { [weak self, weak host] in
            guard let self, let host, token == current, host.hasLocalDisplayConfirmation(since: since),
                  !host.inputHandoffPending, host.inboundSessionRows.first(where: { $0.selected })?.id == expected,
                  host.inboundSessionRows.contains(where: { $0.id == row.id && $0.selected == row.selected && (row.selected || $0.canSelect) }) else { return }
            host.selectInboundController(row.selected ? nil : row.id)
        }, dismissed: { [weak self] in self?.approval = nil })
        approval?.present()
    }

}
