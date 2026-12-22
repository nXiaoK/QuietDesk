#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileAssistanceView: View {
    @ObservedObject var account: MobileAccountManager
    @StateObject private var assistance: MobileAssistance
    @StateObject private var mapping = MobileStageMapping()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @State private var showBroadcastShare = false
    @State private var showFieldCamera = false
    @State private var inputCode = ""
    @State private var keyboard = false
    @State private var zoom = CGFloat(1)
    @State private var landscape = false

    init(account: MobileAccountManager) {
        self.account = account
        _assistance = StateObject(wrappedValue: MobileAssistance(account: account))
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                if assistance.viewing {
                    Text(assistance.status)
                        .font(.footnote)
                        .frame(maxWidth: .infinity)
                        .padding(8)
                    MobileInteractiveStageRepresentable(session: assistance.stage, mapping: mapping,
                        virtualMouseExpanded: false, keyboardPresented: $keyboard, zoomScale: $zoom, landscape: $landscape)
                    .allowsHitTesting(assistance.control)
                } else {
                    Form {
                        Section {
                            Text(assistance.status)
                                .accessibilityIdentifier("assistanceStatus")
                            if let code = assistance.code {
                                Text(code).font(.title3.monospaced()).textSelection(.enabled)
                                Text("通过你信任的渠道把协助码发给求助者。")
                                    .font(.footnote).foregroundStyle(.secondary)
                            }
                        }
                        if !assistance.running && account.snapshot?.phase == .loggedIn &&
                            account.snapshot?.server.features.temporaryAssist == true {
                            Section {
                                TextField("求助者提供的协助码", text: $inputCode)
                                    .textInputAutocapitalization(.characters)
                                    .autocorrectionDisabled()
                                    .onSubmit(claim)
                                Button("领取邀请", action: claim).disabled(trimmedCode.isEmpty)
                                Button("生成邀请") {
                                    inputCode = ""
                                    assistance.start(code: nil)
                                }
                            } header: {
                                Text("协助他人")
                            }
                            Section {
                                Button("共享此设备屏幕") { showBroadcastShare = true }
                                Button("现场摄像协助") { showFieldCamera = true }
                            } header: {
                                Text("请求协助")
                            } footer: {
                                Text("屏幕共享仅供观看，每次需在系统广播面板确认。企业受管协助当前不可用。")
                            }
                        }
                    }
                }
            }
            .navigationTitle("临时协助")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    if assistance.running {
                        Button("结束协助", role: .destructive) { assistance.finish("已结束协助", reason: .local) }
                    } else {
                        Button("关闭") { dismiss() }
                    }
                }
                ToolbarItem(placement: .primaryAction) {
                    if assistance.viewing && assistance.control {
                        Button { keyboard.toggle() } label: {
                            Label("键盘", systemImage: "keyboard")
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showBroadcastShare) { MobileBroadcastShare(account: account) }
        .sheet(isPresented: $showFieldCamera) { MobileBroadcastShare(account: account, fieldCamera: true) }
        .onChange(of: assistance.control) { _, allowed in if !allowed { keyboard = false } }
        .onChange(of: scenePhase) { _, phase in if phase == .background { assistance.finish("应用进入后台，协助已结束", reason: .local) } }
        .onDisappear { assistance.finish("已关闭临时协助", reason: .local) }
    }

    private var trimmedCode: String { inputCode.trimmingCharacters(in: .whitespacesAndNewlines) }

    private func claim() {
        guard !trimmedCode.isEmpty else { return }
        assistance.start(code: trimmedCode)
        inputCode = ""
    }
}
#endif
