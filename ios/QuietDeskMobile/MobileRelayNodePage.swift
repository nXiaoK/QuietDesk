#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileRelayNodePage: View {
    @ObservedObject var session: MobileViewerSession
    let scope: MobileRelayMenu.Scope
    @Environment(\.scenePhase) private var scenePhase
    @State private var menu: MobileRelayMenu?
    @State private var refresh = 0
    @State private var pending: MobileRelayMenu.Choice?
    @State private var failure: String?
    @State private var challenge: MobileRelayMenu.Choice?
    @State private var askPIN = false
    @State private var incorrect = false
    @State private var pin = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            SessionCard {
                SessionRow(title: "当前节点", symbol: "network",
                           value: menu?.choices.first(where: { $0.id == scope.current })?.name ?? session.currentRelayName ?? scope.current)
                SessionDivider()
                SessionRow(title: session.sessionLink.cost, value: session.measuredTraffic)
            }
            if let pending {
                SessionCard {
                    SessionRow(title: pending.name, value: pending.detail)
                    SessionDivider()
                    SessionRow(title: "正在准备新节点，当前连接仍可用", value: "取消") { cancel() }
                }
            } else if let menu, menu.scope == scope {
                MobileRelayChoices(choices: menu.choices.filter { $0.id != scope.current }) { choice in
                    guard session.relayMenuScope == menu.scope, scenePhase == .active else { return }
                    pending = choice
                }.id(refresh)
            } else if failure == nil {
                ProgressView(QuietDeskText.text("正在获取节点…")).padding()
            }
            if let failure { Text(verbatim: failure).font(.footnote).foregroundStyle(.orange) }
            if pending == nil {
                Button(QuietDeskText.text("刷新节点")) { refresh += 1 }.frame(minHeight: 44)
            }
        }
        .task(id: refresh) {
            failure = nil
            menu = nil
            do {
                let options = try await session.relayMenu()
                guard !Task.isCancelled, options.scope == scope else { return }
                menu = options
            } catch {
                if !Task.isCancelled { failure = error.localizedDescription }
            }
        }
        .task(id: pending) {
            guard let choice = pending, let menu, scope == menu.scope else { return }
            let input = pin
            pin = ""
            failure = nil
            do {
                try Task.checkCancellation()
                try await session.switchPlatformRelay(to: choice, in: menu, unattendedPIN: input)
            } catch {
                guard !Task.isCancelled, pending == choice else { return }
                pending = nil
                if let request = error as? MobileUnattendedPINRequired {
                    challenge = choice
                    incorrect = request.incorrect
                    askPIN = true
                } else {
                    failure = QuietDeskText.text("暂时无法切换，当前连接已保留") + " · " + error.localizedDescription
                }
            }
        }
        .alert(QuietDeskText.text(incorrect ? "无人值守密码有误" : "需要无人值守密码"), isPresented: $askPIN) {
            SecureField(QuietDeskText.text("无人值守密码"), text: $pin)
            Button(QuietDeskText.text("取消"), role: .cancel) { cancel() }
            Button(QuietDeskText.text("继续")) { pending = challenge; challenge = nil }.disabled(pin.isEmpty)
        }
        .onChange(of: scope) { _, _ in cancel(); refresh += 1 }
        .onChange(of: scenePhase) { _, phase in if phase != .active { cancel() } }
        .onDisappear { cancel() }
    }

    private func cancel() {
        pin = ""
        askPIN = false
        challenge = nil
        pending = nil
    }
}

/// Confirm in place so neither the cost nor the current session is obscured by another sheet.
struct MobileRelayChoices: View {
    let choices: [MobileRelayMenu.Choice]
    let choose: (MobileRelayMenu.Choice) -> Void
    @State private var reviewed: MobileRelayMenu.Choice?

    var body: some View {
        SessionCard {
            if let reviewed, choices.contains(reviewed) {
                SessionRow(title: reviewed.name, value: reviewed.detail)
                SessionDivider()
                Text(QuietDeskText.text("切换时会短暂重连。当前会话的录制和进行中的操作可能中断。"))
                    .font(.footnote).foregroundStyle(MobilePalette.Session.secondary)
                    .frame(maxWidth: .infinity, alignment: .leading).padding(14)
                SessionDivider()
                SessionRow(title: "切换到这个节点", symbol: "arrow.triangle.swap") { choose(reviewed) }
                SessionDivider()
                SessionRow(title: "取消", symbol: "xmark") { self.reviewed = nil }
            } else if choices.isEmpty {
                SessionRow(title: "暂无可选节点")
            } else {
                ForEach(Array(choices.enumerated()), id: \.element.id) { index, choice in
                    if index != 0 { SessionDivider() }
                    Button { reviewed = choice } label: {
                        HStack(spacing: 8) {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(verbatim: choice.name).font(.subheadline.weight(.medium))
                                Text(verbatim: choice.detail).font(.caption).foregroundStyle(MobilePalette.Session.secondary)
                            }.frame(maxWidth: .infinity, alignment: .leading)
                            Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
                        }
                        .padding(14).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }
    }
}
#endif
