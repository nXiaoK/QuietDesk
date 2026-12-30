#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileCommunityPage: View {
    @ObservedObject var account: MobileAccountManager
    let signIn: () -> Void

    var body: some View {
        if let scope = MobileHubScope(account.snapshot) {
            MobileCommunityDashboard(account: account, scope: scope).id(scope)
        } else {
            ScrollView {
                VStack(alignment: .leading, spacing: 17) {
                    Image(systemName: "arrow.left.arrow.right.circle.fill")
                        .font(.system(size: 48)).foregroundStyle(MobilePalette.brand).accessibilityHidden(true)
                    Text(QuietDeskText.text("互助流量")).font(.title2.bold())
                    if account.snapshot?.phase == .suspended {
                        CommunityNote("账号已停用")
                    } else {
                        CommunityNote("登录后可查看流量收支，管理节点并浏览社区广场。局域网直连可继续使用。")
                    }
                    Button(QuietDeskText.text("登录账号"), action: signIn).buttonStyle(MobileActionStyle(prominent: true))
                }
                .padding(22).mobileCard().padding(18).frame(maxWidth: 650).frame(maxWidth: .infinity)
            }
        }
    }
}

private struct MobileCommunityDashboard: View {
    @ObservedObject var account: MobileAccountManager
    @StateObject private var controller: MobileHubController
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    init(account: MobileAccountManager, scope: MobileHubScope) {
        self.account = account
        _controller = StateObject(wrappedValue: MobileHubController(account: account, scope: scope))
    }

    var body: some View {
        ScrollView {
            LazyVStack(alignment: .leading, spacing: 14) {
                HStack {
                    if let hub = controller.hub {
                        Text(QuietDeskText.text("更新时间"))
                        Text(Date(timeIntervalSince1970: TimeInterval(hub.updated)), style: .time)
                    }
                    Spacer(minLength: 8)
                    if controller.busy {
                        ProgressView().controlSize(.small)
                        Text(QuietDeskText.text("正在更新…")).frame(minHeight: 42)
                    } else {
                        Button { controller.refresh() } label: {
                            Label(QuietDeskText.text("刷新"), systemImage: "arrow.clockwise").frame(minHeight: 42)
                        }
                        .accessibilityIdentifier("community.refresh")
                    }
                }.font(.footnote).foregroundStyle(MobilePalette.muted)
                if let notice = controller.notice {
                    Label(notice, systemImage: "exclamationmark.triangle")
                        .font(.footnote).foregroundStyle(MobilePalette.danger)
                }
                if let hub = controller.hub, controller.current {
                    MobileTrafficOverview(hub: hub, cached: controller.failed) { controller.web(.billing, open: openURL) }
                        .disabled(controller.busy)
                    MobileCommunityPreferences(hub: hub) { change, reviewed in
                        controller.change(change, from: hub, confirmed: reviewed)
                    }
                    .disabled(!controller.editable)
                    MobileOwnRelays(hub: hub, apply: { change, reviewed in
                        controller.change(change, from: hub, confirmed: reviewed)
                    }, manage: { controller.web(.nodes, open: openURL) })
                    .disabled(!controller.editable)
                    MobileCommunityPlaza(hub: hub, canChange: controller.editable) { id, enabled in
                        controller.change(.favorite(id, enabled), from: hub)
                    }
                } else if let inventory = account.snapshot?.exchangeInventory {
                    CommunityCard(title: "互助流量", symbol: "arrow.left.arrow.right") {
                        CommunityNote("上次同步的余额，仅供参考。")
                        LabeledContent(QuietDeskText.text("可用余额"),
                                       value: MobileTrafficAmount(Int64(inventory.available) ?? -1).text)
                        LabeledContent(QuietDeskText.text("已预留"),
                                       value: MobileTrafficAmount(Int64(inventory.held) ?? -1).text)
                        Button(QuietDeskText.text("管理节点与限额")) { controller.web(.nodes, open: openURL) }
                    }
                }
                if let snapshot = account.snapshot, controller.current {
                    MobileLocalRelays(snapshot: snapshot, controller: controller)
                }
            }
            .padding(.horizontal, 18).padding(.bottom, 26)
            .frame(maxWidth: 680).frame(maxWidth: .infinity)
        }
        .refreshable { await controller.waitForUpdate() }
        .task { await controller.waitForUpdate() }
        .task(id: controller.hub?.mine.filter(\.checking).map(\.id)) {
            // Only watch probes requested by this account. A manual refresh is
            // still available when the service cannot complete one promptly.
            for _ in 0..<8 {
                guard controller.hub?.mine.contains(where: \.checking) == true,
                      !controller.failed, !Task.isCancelled else { return }
                do { try await Task.sleep(for: .seconds(3)) } catch { return }
                guard scenePhase == .active, !Task.isCancelled else { return }
                if !controller.busy { await controller.waitForUpdate() }
            }
        }
        .onChange(of: scenePhase) { _, phase in if phase == .active { controller.refresh() } }
        .onDisappear { controller.stop() }
    }
}

private struct MobileLocalRelays: View {
    let snapshot: AccountStateSnapshot
    @ObservedObject var controller: MobileHubController
    @State private var disable: LocalNode?

    private struct LocalNode: Identifiable {
        let id, name: String
        let kind: MobileHubScope.LocalKind
    }

    var body: some View {
        let platform = snapshot.platformRelays ?? []
        let exchange = snapshot.exchangeInventory?.nodes ?? []
        CommunityCard(title: "本机选用", symbol: "iphone") {
            if OutboundProxyRouting.required(.relay) { CommunityNote("当前要求中继使用代理，互助线路已暂停。") }
            if let warning = AccountLinePresentation.relayWarning(platform) { CommunityNote(warning) }
            if platform.isEmpty && exchange.isEmpty { CommunityNote("暂无可选线路。") }
            ForEach(platform) { node in
                let details = [node.region, QuietDeskText.text(AccountLinePresentation.relayTitle(node)),
                               AccountLinePresentation.registeredPeers(node.id, in: snapshot)]
                    .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
                toggle(.init(id: node.id, name: node.name, kind: .platform), details, enabled: node.enabled)
            }
            ForEach(exchange) { node in
                toggle(.init(id: node.id, name: node.name, kind: .exchange),
                       QuietDeskText.text(node.platform ? "平台日配额" : "互助流量 1∶1"), enabled: node.disabled != true)
            }
            if !platform.isEmpty || !exchange.isEmpty { CommunityNote("停用只影响本机。通过该节点连接的会话可能中断。") }
        }
        .disabled(controller.busy)
        .alert(QuietDeskText.text("本机停用此节点？"), isPresented: Binding(
            get: { disable != nil }, set: { if !$0 { disable = nil } }
        ), presenting: disable) { item in
            Button(QuietDeskText.text("停用"), role: .destructive) { controller.local(item.id, kind: item.kind, enabled: false) }
            Button(QuietDeskText.text("取消"), role: .cancel) {}
        } message: { item in
            Text(verbatim: item.name + "\n" + QuietDeskText.text("停用只影响本机。通过该节点连接的会话可能中断。"))
        }
    }

    private func toggle(_ node: LocalNode, _ detail: String, enabled: Bool) -> some View {
        Toggle(isOn: Binding(get: { enabled }, set: { next in
            if next == enabled { return }
            if next { controller.local(node.id, kind: node.kind, enabled: true) }
            else { disable = node }
        })) {
            VStack(alignment: .leading, spacing: 4) {
                Text(verbatim: node.name).font(.body.weight(.medium))
                Text(verbatim: detail).font(.footnote).foregroundStyle(MobilePalette.muted)
            }
        }
    }
}
#endif
