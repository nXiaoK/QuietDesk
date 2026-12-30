#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileRelayImportSheet: View {
    let code: MobileRelayCode
    let revision: MobileRelayStore.OfflineRevision?
    let store: MobileRelayStore
    let onSaved: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var saving = false
    @State private var message: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    Text(QuietDeskText.text("仅从可信来源导入。保存后可在这台设备上使用该节点。"))
                    if !code.name.isEmpty { Text(verbatim: code.name).font(.headline) }
                    Text(verbatim: code.endpoint.address).font(.body.monospaced())
                    LabeledContent(QuietDeskText.text("QDP1 UDP 打洞"), value: QuietDeskText.text(code.assist.title))
                }
                Section {
                    if code.fingerprint.isEmpty {
                        Label(QuietDeskText.text("使用系统信任证书"), systemImage: "checkmark.shield")
                    } else {
                        Text(QuietDeskText.text("固定证书 SHA-256")).font(.headline)
                        Text(verbatim: code.fingerprint).font(.callout.monospaced())
                        Text(QuietDeskText.text("请通过可信渠道核对指纹。仅此节点会使用该证书。")).font(.footnote)
                    }
                }
                Section {
                    if let revision {
                        if revision.node != nil {
                            Text(QuietDeskText.text("此地址已有本机配置。保存会替换原密钥和证书设置。"))
                                .foregroundStyle(.orange)
                        }
                        Button { saving = true } label: {
                            if saving {
                                ProgressView(QuietDeskText.text("正在核验证书…"))
                            } else {
                                Text(QuietDeskText.text(code.fingerprint.isEmpty ? "保存节点" : "核验证书并保存"))
                                    .frame(maxWidth: .infinity)
                            }
                        }
                        .buttonStyle(.borderedProminent).disabled(saving || scenePhase != .active)
                    } else {
                        Text(QuietDeskText.text("账号节点由服务器管理。需要调整时，请到互助页管理节点。"))
                    }
                    if let message { Text(message).font(.footnote).foregroundStyle(.red) }
                }
            }
            .navigationTitle(QuietDeskText.text("确认导入中继"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(QuietDeskText.text("取消")) { saving = false; dismiss() }
                }
            }
            .onChange(of: scenePhase) { _, phase in if phase != .active { saving = false } }
            .onDisappear { saving = false }
            .task(id: saving) {
                guard saving, let revision else { return }
                message = nil
                let cert: RelayNodeCertificate?
                do {
                    cert = code.fingerprint.isEmpty ? nil : try await MobileRelayStore.probeCertificate(endpoint: code.endpoint)
                } catch {
                    guard !Task.isCancelled, saving else { return }
                    message = QuietDeskText.text("无法获取有效证书，请核对节点地址。")
                    saving = false
                    return
                }
                guard !Task.isCancelled, saving, scenePhase == .active else { return }
                do {
                    try code.save(in: store, reviewed: revision, certificate: cert)
                    onSaved()
                    dismiss()
                } catch {
                    message = error.localizedDescription
                    saving = false
                }
            }
        }
    }
}

struct MobileRelayExportSheet: View {
    let revision: MobileRelayStore.OfflineRevision
    let store: MobileRelayStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.isSceneCaptured) private var captured
    @State private var image: CGImage?
    @State private var failed = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text(verbatim: revision.endpoint.address).font(.headline)
                    Label(QuietDeskText.text("二维码含长期接入密钥，仅向自己的设备展示。二维码会在 60 秒后隐藏，已拍下的副本仍可使用。"),
                          systemImage: "lock.shield").font(.callout)
                    if captured {
                        Text(QuietDeskText.text("请先停止本机屏幕共享。")).foregroundStyle(.orange)
                    } else if let image, scenePhase == .active {
                        Image(decorative: image, scale: 1).interpolation(.none).resizable().scaledToFit()
                            .frame(maxWidth: 380).frame(maxWidth: .infinity).privacySensitive()
                            .transition(.identity)
                            .task {
                                do { try await Task.sleep(for: .seconds(60)) } catch { return }
                                self.image = nil
                            }
                    } else {
                        Button { reveal() } label: {
                            Label(QuietDeskText.text("显示二维码"), systemImage: "qrcode")
                                .frame(maxWidth: .infinity, minHeight: 36)
                        }
                        .disabled(scenePhase != .active)
                        .buttonStyle(.borderedProminent)
                    }
                    if failed {
                        Text(QuietDeskText.text("无法生成二维码，请检查本机密钥或缩短名称。")).foregroundStyle(.red)
                    }
                }.frame(maxWidth: 470).padding(22)
            }
            .navigationTitle(QuietDeskText.text("显示离线二维码"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(QuietDeskText.text("关闭")) { image = nil; dismiss() }
                }
            }
            .onChange(of: scenePhase) { _, phase in if phase != .active { image = nil } }
            .onChange(of: captured) { _, active in if active { image = nil } }
            .onDisappear { image = nil }
        }
    }

    private func reveal() {
        guard scenePhase == .active, !captured else { return }
        image = MobileRelayCode.export(revision, from: store).flatMap { ConnectionQRCode.cgImage(forText: $0) }
        failed = image == nil
    }
}
#endif
