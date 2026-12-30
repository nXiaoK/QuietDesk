#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileRelayNodeEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let relayStore: MobileRelayStore
    let revision: MobileRelayStore.OfflineRevision?
    private var existing: MobileRelayNodeRecord? { revision?.node }
    let onSaved: () -> Void

    @State private var nameText: String
    @State private var addressText: String
    @State private var accessKeyText: String
    @State private var peerAssist: RelayPeerAssistMode
    @State private var usePinnedCertificate: Bool
    @State private var pinnedCertPEMOrBase64: String
    @State private var probing: UUID?
    @State private var trusted = false
    @State private var discard = false
    @State private var errorMessage: String?

    init(relayStore: MobileRelayStore, revision: MobileRelayStore.OfflineRevision?, onSaved: @escaping () -> Void) {
        self.relayStore = relayStore
        self.revision = revision
        let existing = revision?.node
        self.onSaved = onSaved
        _nameText = State(initialValue: existing?.customName ?? "")
        _addressText = State(initialValue: existing?.endpoint.address ?? "")
        _accessKeyText = State(initialValue: "")
        _peerAssist = State(initialValue: existing?.peerAssist ?? .automatic)
        let der = existing?.pinnedCertificateDER
        let cert = der.flatMap { try? RelayNodeCertificate(data: $0) }
        _usePinnedCertificate = State(initialValue: cert != nil)
        _trusted = State(initialValue: cert != nil)
        _pinnedCertPEMOrBase64 = State(initialValue: cert == nil ? "" : der?.base64EncodedString() ?? "")
    }

    private var endpoint: RelayEndpoint? {
        let value = addressText.trimmingCharacters(in: .whitespacesAndNewlines)
        return MobileRelayCode.address(value.contains("://") ? value : "tls://" + value)
    }

    private var reusing: Bool { existing != nil && existing?.endpoint == endpoint }

    private var changed: Bool {
        nameText != existing?.customName ?? "" || addressText != existing?.endpoint.address ?? ""
            || !accessKeyText.isEmpty || peerAssist != (existing?.peerAssist ?? .automatic)
            || usePinnedCertificate != (existing?.pinnedCertificateDER != nil)
            || pinnedCertPEMOrBase64 != (existing?.pinnedCertificateDER?.base64EncodedString() ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                Section(QuietDeskText.text("节点地址")) {
                    TextField(QuietDeskText.text("备注名称（选填）"), text: $nameText)
                    TextField("tls://relay.example:443", text: $addressText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        .onChange(of: addressText) { _, _ in
                            probing = nil
                            if !reusing {
                                if existing != nil { accessKeyText = "" }
                                pinnedCertPEMOrBase64 = ""
                                trusted = false
                            }
                        }
                    if existing != nil && !reusing {
                        Text(QuietDeskText.text("更改地址会添加新节点。请填写对应密钥并重新核对证书。")).foregroundStyle(.secondary)
                    }
                }

                Section(QuietDeskText.text("接入密钥")) {
                    SecureField(QuietDeskText.text(reusing ? "留空保留已保存的密钥" : "64 位十六进制接入密钥"), text: $accessKeyText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section(QuietDeskText.text("QDP1 UDP 打洞")) {
                    Picker(QuietDeskText.text("打洞策略"), selection: $peerAssist) {
                        ForEach(RelayPeerAssistMode.allCases, id: \.self) { mode in
                            Text(QuietDeskText.text(mode.title)).tag(mode)
                        }
                    }
                }

                Section {
                    Toggle(QuietDeskText.text("固定证书 SHA-256"), isOn: $usePinnedCertificate)
                    if usePinnedCertificate {
                        Button {
                            probeServerCertificate()
                        } label: {
                            HStack {
                                Text(QuietDeskText.text("获取证书指纹"))
                                Spacer()
                                if probing != nil {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(probing != nil || endpoint == nil)

                        if let cert = resolvedCertificatePreview {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(QuietDeskText.text("请通过可信渠道核对指纹。仅此节点会使用该证书。"))
                                    .font(.caption.weight(.semibold))
                                Text(cert.fingerprint)
                                    .font(.system(.caption2, design: .monospaced))
                                    .textSelection(.enabled)
                                Toggle(QuietDeskText.text("我已核对并信任此证书"), isOn: $trusted)
                            }
                        }

                        TextField(QuietDeskText.text("或直接粘贴 PEM / Base64 DER 证书"), text: $pinnedCertPEMOrBase64, axis: .vertical)
                            .lineLimit(3...6)
                            .onChange(of: pinnedCertPEMOrBase64) { _, _ in
                                probing = nil
                                trusted = false
                            }
                            .textInputAutocapitalization(.never)
                            .autocorrectionDisabled()
                            .font(.system(.caption2, design: .monospaced))
                    }
                } header: {
                    Text(QuietDeskText.text("TLS 证书校验"))
                } footer: {
                    Text(QuietDeskText.text("探测证书仅读取服务端握手证书并立即断开，不会在用户确认保存前发送任何中继接入密钥。"))
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle(QuietDeskText.text(existing == nil ? "添加离线节点" : "编辑节点"))
            .interactiveDismissDisabled(changed)
            .onDisappear { probing = nil }
            .confirmationDialog(QuietDeskText.text("放弃未保存的更改？"), isPresented: $discard, titleVisibility: .visible) {
                Button(QuietDeskText.text("放弃"), role: .destructive) { dismiss() }
                Button(QuietDeskText.text("取消"), role: .cancel) {}
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(QuietDeskText.text("取消")) { if changed { discard = true } else { dismiss() } }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(QuietDeskText.text("保存")) {
                        saveNode()
                    }
                    .fontWeight(.semibold)
                    .disabled(probing != nil || (usePinnedCertificate && !trusted))
                }
            }
        }
    }

    private var resolvedCertificatePreview: RelayNodeCertificate? {
        return try? parseCertificateInput(pinnedCertPEMOrBase64)
    }

    private func parseCertificateInput(_ raw: String) throws -> RelayNodeCertificate? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.utf8.count < 65536 else { throw RelayTransportError.certificate }
        guard !trimmed.isEmpty else { return nil }
        if trimmed.contains("-----BEGIN") {
            return try RelayNodeCertificate(data: Data(trimmed.utf8))
        }
        guard let decoded = Data(base64Encoded: trimmed) else {
            throw RelayTransportError.certificate
        }
        return try RelayNodeCertificate(data: decoded)
    }

    private func probeServerCertificate() {
        guard let endpoint else { return }
        errorMessage = nil
        let attempt = UUID()
        probing = attempt
        Task { @MainActor in
            let cert = try? await MobileRelayStore.probeCertificate(endpoint: endpoint)
            guard probing == attempt, endpoint == self.endpoint else { return }
            probing = nil
            guard let cert, (try? cert.validate(for: endpoint)) != nil else {
                errorMessage = QuietDeskText.text("无法获取有效证书，请核对节点地址。")
                return
            }
            trusted = false
            pinnedCertPEMOrBase64 = cert.der.base64EncodedString()
        }
    }

    private func saveNode() {
        guard let endpoint else {
            errorMessage = QuietDeskText.text("地址须为 TLS 域名或 IP 与端口，不能包含路径或凭据。")
            return
        }
        guard MobileRelayCode.validName(nameText) else {
            errorMessage = QuietDeskText.text("名称最多 40 个字符，不能包含控制字符。")
            return
        }
        guard let reviewed = reusing ? revision : relayStore.offlineRevision(endpoint),
              reusing || reviewed.node == nil else {
            errorMessage = QuietDeskText.text("此地址已存在，请从列表选择要编辑的节点。")
            return
        }
        let key = reusing && accessKeyText.isEmpty ? (relayStore.offlineKey(reviewed) ?? "") : accessKeyText
        guard (try? MobileRelayStore.parseAccessKeyHex(key)) != nil else {
            errorMessage = QuietDeskText.text("请输入 64 位十六进制接入密钥。")
            return
        }
        do {
            let cert: RelayNodeCertificate?
            if usePinnedCertificate {
                guard trusted, let parsed = try parseCertificateInput(pinnedCertPEMOrBase64) else {
                    throw DeskError.invalid(QuietDeskText.text("请通过可信渠道核对指纹。仅此节点会使用该证书。"))
                }
                cert = parsed
            } else {
                cert = nil
            }
            try relayStore.save(endpoint: endpoint, customName: nameText, accessKeyHex: key,
                                pinnedCertificate: cert, peerAssist: peerAssist, reviewed: reviewed)
            onSaved()
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
#endif
