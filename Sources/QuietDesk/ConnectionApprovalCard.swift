import AppKit
import QuietDeskCore
import SwiftUI

@MainActor
final class ConnectionApprovalCard {
    typealias Decision = AccountHostApproval

    private enum Prompt {
        case manual(deviceName: String, verificationNumber: String)
        case screenWall(deviceName: String, deviceID: Int)
        case presentation(viewer: String)
        case account(deviceName: String, deviceID: AccountAddress)
        case idConnect(deviceName: String, account: String, deviceID: AccountAddress, visitActions: AccountIDVisitActions?)

        var permissionTitle: String {
            switch self {
            case .manual: QuietDeskText.text("同意并信任")
            case .presentation: QuietDeskText.text("批准加入演示")
            default: QuietDeskText.text("同意连接")
            }
        }

        var requiresPhysicalConfirmation: Bool {
            if case .manual = self { return false }
            return true
        }
    }

    private let card: HostDrawerCard
    private let prompt: Prompt
    private var onDecision: ((Decision) -> Void)?
    private var presentedAt: TimeInterval?

    convenience init(deviceName: String, verificationNumber: String, drawer: HostSessionDrawer? = nil, onDecision: @escaping (Bool) -> Void) {
        self.init(prompt: .manual(deviceName: deviceName, verificationNumber: verificationNumber), drawer: drawer) { onDecision($0 != .deny) }
    }

    convenience init(presentationViewer: String, onDecision: @escaping (Bool) -> Void) {
        self.init(prompt: .presentation(viewer: presentationViewer)) { onDecision($0 == .allow) }
    }

    convenience init(screenWallDeviceName: String, deviceID: Int, onDecision: @escaping (Bool) -> Void) {
        self.init(prompt: .screenWall(deviceName: screenWallDeviceName, deviceID: deviceID)) { onDecision($0 == .allow) }
    }

    convenience init(accountDeviceName: String, deviceID: AccountAddress, onDecision: @escaping (Bool) -> Void) {
        self.init(prompt: .account(deviceName: accountDeviceName, deviceID: deviceID)) { onDecision($0 != .deny) }
    }

    convenience init(idDeviceName: String, account: String, deviceID: AccountAddress,
                     visitActions: AccountIDVisitActions? = nil,
                     onDecision: @escaping (Decision) -> Void) {
        self.init(prompt: .idConnect(deviceName: idDeviceName, account: account, deviceID: deviceID, visitActions: visitActions),
                  onDecision: onDecision)
    }

    private init(prompt: Prompt, drawer: HostSessionDrawer? = nil, onDecision: @escaping (Decision) -> Void) {
        self.onDecision = onDecision
        self.prompt = prompt
        self.card = HostDrawerCard(drawer: drawer)
    }

    func present() {
        guard onDecision != nil else { return }
        presentedAt = ProcessInfo.processInfo.systemUptime
        card.show(QuietDeskText.text("连接请求"), tab: nil, required: true, activate: true,
                  close: { [weak self] in self?.decide(.deny) }) {
            Request(prompt: prompt, isLocalAction: { [weak self] in
                self?.onDecision != nil && self?.isLocalConfirmation == true
            }, decide: { [weak self] allowed in self?.decide(allowed) })
        }
    }

    private func decide(_ choice: Decision) {
        guard let decision = onDecision else { return }
        if choice != .deny && prompt.requiresPhysicalConfirmation && !isLocalConfirmation { return }
        dismiss()
        decision(choice)
    }

    private var isLocalConfirmation: Bool {
        guard let presentedAt, let event = NSApp.currentEvent,
              event.timestamp >= presentedAt, let source = event.cgEvent,
              source.getIntegerValueField(.eventSourceUnixProcessID) != Int64(ProcessInfo.processInfo.processIdentifier)
                  || RemoteOperatorTrust.active
        else { return false }
        return [.leftMouseDown, .leftMouseUp, .keyDown, .keyUp].contains(event.type)
    }

    func dismiss() {
        onDecision = nil
        card.dismiss()
    }

    private struct Request: View {
        let prompt: Prompt
        let isLocalAction: () -> Bool
        let decide: (Decision) -> Void
        @State private var showingReport = false
        @State private var blockRequest: Task<Void, Never>?
        @State private var failure: String?

        var body: some View {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 13) {
                        if showingReport, case .idConnect(let name, _, _, let actions) = prompt, let report = actions?.report {
                            AccountIDReportFlow(subject: name, cancel: { showingReport = false },
                                                permitsSubmission: isLocalAction, submit: report)
                        } else {
                            promptBody
                        }
                    }
                    .padding(24)
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                if !showingReport {
                    Divider()
                    promptActions
                        .padding(.horizontal, 24)
                        .padding(.vertical, 12)
                }
            }
            .frame(minWidth: 360, minHeight: 220)
            .deskSurface()
            .onDisappear { blockRequest?.cancel() }
        }

        @ViewBuilder private var promptBody: some View {
            HStack(spacing: 10) {
                DeskWorkspaceGlyph(symbol: "lock.shield", size: 40)
                Text(QuietDeskText.text("允许这台设备远程连接？"))
                    .font(.title2.weight(.semibold))
                    .accessibilityAddTraits(.isHeader)
            }
            switch prompt {
            case .manual(let name, let number):
                Text(QuietDeskText.format("请求设备  %@", name))
                    .font(.headline)
                    .fixedSize(horizontal: false, vertical: true)
                    .textSelection(.enabled)
                Text(QuietDeskText.text("请确认下方数字与控制端显示的一致。"))
                    .foregroundStyle(DeskPalette.secondary)
                Text(number)
                    .font(.system(size: 27, weight: .semibold, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .foregroundStyle(DeskPalette.accent)
                    .background(DeskPalette.selection, in: RoundedRectangle(cornerRadius: 8))
                Text(QuietDeskText.text("同意后，此设备可在共享开启时直接连接。可在「本机共享」撤销信任。"))
                    .foregroundStyle(DeskPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .screenWall(let name, let id):
                Text("「\(name)」（设备 ID \(String(id))）请求通过屏幕墙观看本机画面。")
                    .foregroundStyle(.secondary)
                Text("本次只共享缩略画面。可随时在「本机共享」断开。")
                    .foregroundStyle(.secondary)
            case .presentation(let viewer):
                Text("「\(viewer)」请求加入本次演示。").font(.headline)
                Text("批准后，这位参加者可以观看所选显示器。发言和反向共享各自需要授权。")
                    .foregroundStyle(.secondary)
            case .account(let name, let id):
                Text(QuietDeskText.format("「%@」（%@）请求连接此设备。它与此设备登录了同一账号。", name, id.displayName))
                    .foregroundStyle(DeskPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            case .idConnect(let name, let account, let id, let actions):
                Text(QuietDeskText.format("「%@」（账号 %@，设备 ID %@）请求远程此设备。验证码已核对正确。", name, account, id.displayName))
                    .foregroundStyle(DeskPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if let actions {
                    HStack(spacing: 10) {
                        Button(blockRequest == nil ? QuietDeskText.text("加入黑名单") : QuietDeskText.text("正在加入…"), role: .destructive) {
                            block(actions)
                        }.buttonStyle(DeskButtonStyle(.quiet))
                        if actions.report != nil {
                            Button(QuietDeskText.text("举报…")) { showingReport = true }
                                .buttonStyle(DeskButtonStyle(.quiet))
                        }
                    }.disabled(blockRequest != nil)
                    if let failure {
                        Text(failure).font(.caption).foregroundStyle(DeskPalette.amber)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        }

        private var promptActions: some View {
            HStack(spacing: 10) {
                Spacer()
                Button(QuietDeskText.text("拒绝"), role: .cancel) { decide(.deny) }
                    .buttonStyle(DeskButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                if case .idConnect = prompt {
                    Button(QuietDeskText.text("同意并信任")) { decide(.trust) }.buttonStyle(DeskButtonStyle(.secondary)).disabled(blockRequest != nil)
                    Button(QuietDeskText.text("同意")) { decide(.allow) }.buttonStyle(DeskButtonStyle(.primary)).disabled(blockRequest != nil)
                } else {
                    Button(prompt.permissionTitle) { decide(.allow) }
                        .buttonStyle(DeskButtonStyle(.primary))
                }
            }
        }

        private func block(_ actions: AccountIDVisitActions) {
            guard blockRequest == nil, isLocalAction() else { return }
            failure = nil
            blockRequest = Task {
                defer { blockRequest = nil }
                do {
                    try await actions.block()
                    try Task.checkCancellation()
                    decide(.deny)
                } catch is CancellationError {
                    return
                } catch {
                    failure = accountIDActionMessage(error, fallback: QuietDeskText.text("暂时无法加入黑名单，请重试"))
                }
            }
        }
    }
}
