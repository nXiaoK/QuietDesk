import AppKit
import QuietDeskCore

/// The draft holds a public certificate and display metadata only. Admission
/// codes are consumed once by DeskModel when the user saves an individual node.
@MainActor
final class WorkspaceRelayDraft {
    let originalNodes: [String]
    let originalNames: [String: String]
    let originalDisabled: Set<String>
    let originalID: String
    let originalEnabled: Bool
    var enabled: Bool
    var nodes: [String]
    var names: [String: String]
    var disabled: Set<String>
    var deviceID: String
    var editing: String?
    var name = ""
    var address = ""
    var rotated = false
    let owner: AccountInstallationBinding?
    var endpoint: RelayEndpoint?
    var certificate: RelayNodeCertificate?
    var candidate: RelayNodeCertificate?
    var probe: RelayCertificateProbe?
    var request = UUID()

    init(_ model: DeskModel) {
        owner = AccountInstallationBinding(snapshot: model.services.account.snapshot)
        originalNodes = model.manualRelayNodes
        originalNames = model.manualRelayNodeNames
        originalDisabled = model.disabledManualRelayNodes
        disabled = originalDisabled
        originalID = model.relayDeviceID
        originalEnabled = model.relayEnabled
        enabled = originalEnabled
        nodes = originalNodes
        names = originalNames
        deviceID = originalID.isEmpty ? UUID().uuidString.lowercased() : originalID
    }

    func current(_ model: DeskModel) -> Bool {
        owner == AccountInstallationBinding(snapshot: model.services.account.snapshot) &&
        originalNodes == model.manualRelayNodes && originalNames == model.manualRelayNodeNames &&
            originalDisabled == model.disabledManualRelayNodes && originalID == model.relayDeviceID && originalEnabled == model.relayEnabled
    }

    func cancel() {
        request = UUID()
        probe?.cancel()
        probe = nil
        candidate = nil
    }

    func edit(_ address: String?) {
        cancel()
        editing = address
        self.address = address ?? ""
        name = names[address ?? ""] ?? ""
        endpoint = nil
        certificate = nil
    }
}

extension WorkspacePanels {
    // Row handles must not change which credentials they select after an
    // account switch, even when two sources advertise the same endpoint.
    func relayRowID(_ address: String, _ model: DeskModel, synced: AccountRelayConfig? = nil) -> String {
        let config = synced ?? model.accountRelayNodes.first { (try? $0.endpoint().address) == address }
        let source = config.flatMap(model.syncedReference) ?? "local"
        return rowID("relay:" + source + ":" + address)
    }

    func relayState(_ model: DeskModel) -> RPC.RelaySettings {
        let draft = relay ?? WorkspaceRelayDraft(model)
        relay = draft
        let locked = model.relaySettingsLocked || !draft.current(model)
        if locked, draft.editing != nil { draft.edit(nil) }
        if !draft.current(model) {
            problem = t("配置已变更，请返回后重新打开。", "The configuration changed. Reopen this page.")
        }
        var nodes: [RPC.ConfiguredNode] = []
        func add(_ address: String, name: String?, config: AccountRelayConfig? = nil) {
            guard (try? RelayEndpoint(address: address)) != nil else { return }
            let synced = config != nil
            let shadowed = synced && (draft.nodes.contains(address) || model.manualRelayNodes.contains(address))
            let inactive = !synced && draft.disabled.contains(address)
            let saved = synced || model.manualRelayNodes.contains(address)
            let available = !shadowed && !inactive && saved && model.relayNodes.contains(address)
            let info = available ? model.relayNodeInfos[address] : nil
            let sample = available ? model.relayNodeMeasurements[address] : nil
            let issue = shadowed
                ? t("本机有相同地址，此节点不参与自动选路和登记。", "A local entry uses this address. Excluded from automatic selection and registration.")
                : available ? model.relayNodeIssues[address] : nil
            let status: String?
            switch info?.versionStatus {
            case .upToDate: status = "current"
            case .updatable: status = "update"
            case .legacyUnversioned: status = "legacy"
            default: status = nil
            }
            let id = synced ? relayRowID(address, model, synced: config) : rowID("relay:local:" + address)
            nodes.append(.init(id: id, name: name ?? address, address: address, synced: synced,
                               disabled: synced ? nil : inactive, issue: issue,
                               registered: available && model.registeredRelayNodeAddresses.contains(address),
                               connect: available && draft.current(model),
                               version: info?.serverVersion, versionStatus: status, capabilities: info?.capabilities.sorted() ?? [],
                               latency: sample?.milliseconds, attempts: sample?.attempts ?? 0, failures: sample?.failures ?? 0))
        }
        for address in draft.nodes { add(address, name: draft.names[address]) }
        for node in model.syncedRelayNodes {
            if let endpoint = try? node.endpoint() {
                add(endpoint.address, name: node.name, config: node)
            }
        }
        let editor = draft.editing.map { editing in
            RPC.RelayEditor(adding: editing.isEmpty, name: draft.name, address: draft.address, endpoint: draft.endpoint?.address,
                            trust: draft.certificate?.fingerprint, candidate: draft.candidate?.fingerprint,
                            expires: draft.candidate?.expires.map { Int64($0.timeIntervalSince1970) }, fetching: draft.probe != nil)
        }
        let dirty = draft.enabled != draft.originalEnabled || draft.nodes != draft.originalNodes ||
            draft.names != draft.originalNames || draft.disabled != draft.originalDisabled || draft.rotated
        return .init(localId: draft.deviceID, enabled: draft.enabled, canToggle: !locked, editable: true, locked: locked,
                     changed: dirty, canMeasure: !dirty && !model.relayNodes.isEmpty && !model.relayProbing, measuring: model.relayProbing,
                     viewOnly: model.viewerViewOnlyLock, nodes: nodes, editor: editor, manualDial: false)
    }

    func changeRelay(_ operation: RPC.Operation, _ models: DeskModels) throws {
        let model = models.viewer
        if case .dialRelay(let value) = operation {
            let live = relayState(model)
            guard live.editor == nil, let id = value.id, live.nodes.contains(where: { $0.id == id && $0.connect }),
                  value.access == nil, value.address == nil, value.fingerprint == nil else { throw RPC.Failure.stale }
            do {
                try launch(.dial(.init(kind: .address, target: "", port: 5908, secret: value.code, viewOnly: value.viewOnly,
                                       applicationOnly: false, remember: false, mode: .desktop, path: .relay, node: id, device: value.device)), models)
            } catch let failure as RPC.Failure where failure.field == "secret" {
                throw RPC.Failure.invalid("code", failure.message ?? t("配对码无效。", "Check the pairing code."))
            }
        } else {
            try editRelay(operation, model)
        }
    }

    func editRelay(_ operation: RPC.Operation, _ model: DeskModel) throws {
        let view = relayState(model)
        guard let draft = relay, draft.current(model) else { throw RPC.Failure.stale }
        if case .changeRelay(let input) = operation, draft.editing == nil {
            if input.action == .copyId { copy(draft.deviceID); return }
            if input.action == .measure, view.canMeasure { model.measureRelayNodes(); return }
        }
        guard !view.locked else { throw RPC.Failure(code: "busy") }
        switch operation {
        case .relayRegistration(let enabled) where draft.editing == nil && enabled.synced != true:
            draft.enabled = enabled.enabled
        case .changeRelay(let input) where draft.editing == nil:
            switch input.action {
            case .save:
                if draft.enabled && view.nodes.isEmpty {
                    throw RPC.Failure.invalid("nodes", t("请先添加至少一个节点。", "Add at least one relay first."))
                }
                try model.saveRelayConfiguration(enabled: draft.enabled, nodes: draft.nodes, nodeNames: draft.names,
                                                 deviceID: draft.deviceID, disabled: draft.disabled)
                relay = nil
                resetFields()
                message = t("中继配置已保存。", "Relay configuration saved.")
            case .renewId:
                draft.deviceID = UUID().uuidString.lowercased()
                draft.rotated = true
            case .add:
                draft.edit("")
                resetFields()
            case .edit, .toggle, .remove:
                guard let item = view.nodes.first(where: { $0.id == input.id && !$0.synced }) else { throw RPC.Failure.stale }
                if input.action == .edit { draft.edit(item.address); resetFields(); return }
                if input.action == .toggle {
                    if !draft.disabled.insert(item.address).inserted { draft.disabled.remove(item.address) }
                    message = t("节点状态已更改，请保存中继配置。", "Save the relay configuration to apply this change.")
                } else {
                    draft.nodes.removeAll { $0 == item.address }
                    draft.disabled.remove(item.address)
                    draft.names[item.address] = nil
                    message = t("节点已移出草稿，请保存配置。", "Removed from draft. Save to apply.")
                }
                if draft.nodes.allSatisfy(draft.disabled.contains) && model.accountRelayNodes.isEmpty {
                    draft.enabled = false
                }
            default: throw RPC.Failure.stale
            }
        case .changeRelay(let input) where input.action == .cancelEdit && draft.editing != nil:
            draft.edit(nil)
            resetFields()
        case .setRelayAddress(let input) where draft.editing != nil && draft.endpoint == nil:
            guard input.name.unicodeScalars.count <= 64, input.name.rangeOfCharacter(from: .controlCharacters) == nil else {
                throw RPC.Failure.invalid("name", t("节点名称无效。", "Invalid relay name."))
            }
            guard let value = try? RelayEndpoint(address: input.address) else {
                throw RPC.Failure.invalid("address", t("请使用域名或 IP 与端口。", "Enter a hostname or IP and port."))
            }
            guard value.address == draft.editing || !draft.nodes.contains(value.address) else {
                throw RPC.Failure.invalid("address", t("此节点已经存在。", "This node already exists."))
            }
            draft.certificate = try draft.nodes.contains(value.address) ? model.relayCertificate(for: value) : nil
            draft.name = input.name
            draft.address = input.address
            draft.endpoint = value
            resetFields()
        default:
            guard let editing = draft.editing, let endpoint = draft.endpoint else { throw RPC.Failure.stale }
            switch operation {
            case .changeRelay(let input): try updateTrust(input, draft, endpoint)
            case .storeRelay(let secret) where draft.candidate == nil && draft.probe == nil && secret.fingerprint == nil:
                try draft.certificate?.validate(for: endpoint)
                if !secret.access.isEmpty && (try? PairingKey(code: secret.access.trimmingCharacters(in: .whitespacesAndNewlines))) == nil {
                    throw RPC.Failure.invalid("access", t("请检查中继接入码。", "Check the server access code."))
                }
                let address: String
                do { address = try model.saveRelayNode(address: endpoint.address, accessCode: secret.access, certificate: draft.certificate) }
                catch { throw RPC.Failure.invalid("access", t(error.localizedDescription, "Check the server access code and credential store.")) }
                if let index = draft.nodes.firstIndex(of: editing) {
                    draft.nodes[index] = address
                    if draft.disabled.remove(editing) != nil { draft.disabled.insert(address) }
                    draft.names[editing] = nil
                } else { draft.nodes.append(address) }
                draft.names[address] = RelayNodeNaming.sanitize(draft.name)
                draft.edit(nil)
                resetFields()
                message = t("节点凭据已保存，请保存中继配置以应用节点列表。", "Credentials saved. Save the configuration to apply the relay list.")
            default: throw RPC.Failure.stale
            }
        }
    }

    private func updateTrust(_ input: RPC.RelayChange, _ draft: WorkspaceRelayDraft, _ endpoint: RelayEndpoint) throws {
        switch input.action {
        case .returnToAddress:
            draft.cancel()
            draft.endpoint = nil
            draft.certificate = nil
            resetFields()
        case .stopProbe where draft.probe != nil, .discardCertificate where draft.candidate != nil:
            draft.cancel()
        case .acceptCertificate:
            guard let candidate = draft.candidate, candidate.fingerprint == input.id else { throw RPC.Failure.stale }
            try candidate.validate(for: endpoint)
            draft.certificate = candidate
            draft.cancel()
        default:
            guard draft.candidate == nil, draft.probe == nil else { throw RPC.Failure.stale }
            switch input.action {
            case .systemTrust: draft.certificate = nil
            case .importCertificate: importCertificate(draft, endpoint: endpoint)
            case .fetchCertificate:
                draft.cancel()
                let token = draft.request
                let probe = RelayCertificateProbe(endpoint: endpoint) { [weak self, weak draft] result in
                    DispatchQueue.main.async {
                        guard let self, let draft, draft === self.relay, draft.request == token else { return }
                        draft.probe = nil
                        do { draft.candidate = try result.get() }
                        catch { self.problem = self.t("无法获取有效的节点证书，请检查网络、地址和证书有效期。", "Check the network, address and certificate expiry.") }
                        self.changed?()
                    }
                }
                draft.probe = probe
                probe.start()
            default: throw RPC.Failure.stale
            }
        }
    }

    private func importCertificate(_ draft: WorkspaceRelayDraft, endpoint: RelayEndpoint) {
        draft.cancel()
        let token = draft.request
        let picker = NSOpenPanel()
        picker.title = t("导入中继证书", "Import relay certificate")
        picker.message = t("选择节点的 PEM 或 DER 证书，请勿选择私钥。", "Select the PEM or DER certificate, never a private key.")
        picker.allowsMultipleSelection = false
        picker.canChooseDirectories = false
        NSApp.activate(ignoringOtherApps: true)
        picker.begin { [weak self, weak draft] response in
            guard let self, let draft, draft.request == token, response == .OK, let url = picker.url else { return }
            do {
                guard try url.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { throw RelayTransportError.certificate }
                let file = try FileHandle(forReadingFrom: url)
                defer { try? file.close() }
                let data = try file.read(upToCount: RelayNodeCertificate.maximumBytes + 1) ?? Data()
                let certificate = try RelayNodeCertificate(data: data)
                try certificate.validate(for: endpoint)
                draft.candidate = certificate
                self.changed?()
            } catch { self.problem = self.t("请检查证书文件、地址及有效期。", "Check the certificate file, address and expiration.") }
        }
    }
}

/// How a node's measured connection is shown next to its address.
enum RelayNodeLabel {
    static func latency(_ measurement: RelayNodeProbe.Measurement?) -> String? {
        guard let measurement else { return nil }
        guard let milliseconds = measurement.milliseconds else { return "不可达" }
        let value = milliseconds < 10 ? String(format: "%.1f ms", milliseconds) : String(format: "%.0f ms", milliseconds)
        return measurement.failures > 0 ? "\(value) · \(measurement.failures)/\(measurement.attempts) 次未连上" : value
    }
}
