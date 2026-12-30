#if os(iOS)
import QuietDeskCore
import SwiftUI

/// One copy per signed-in installation. Only a response from this owner
/// can replace its values. Never make a pending toggle look committed.
@MainActor
final class MobileHubController: ObservableObject {
    typealias Change = MobileHubCommand.Change
    let scope: MobileHubScope
    private let account: MobileAccountManager
    @Published private(set) var hub: MobileRelayHub?
    @Published private(set) var busy = false
    @Published private(set) var failed = false
    @Published private(set) var notice: String?
    private var operation: Task<Void, Never>?
    private var epoch = UUID()

    init(account: MobileAccountManager, scope: MobileHubScope) {
        self.account = account
        self.scope = scope
    }

    var current: Bool { MobileHubScope(account.snapshot) == scope }
    var editable: Bool { current && !failed && !busy && hub != nil }

    func stop() {
        epoch = UUID()
        operation?.cancel()
        operation = nil
        busy = false
    }

    func refresh() {
        request { [self] in hub = try await scope.request(account) }
    }

    func waitForUpdate() async {
        refresh()
        await operation?.value
    }

    func change(_ change: Change, from displayed: MobileRelayHub, confirmed: Bool = false) {
        guard editable, displayed == hub else { changed(); return }
        request { [self] in
            let command = try MobileHubCommand.change(change, in: displayed, scope: scope, confirmed: confirmed)
            hub = try await scope.request(account, command)
        }
    }

    func local(_ id: String, kind: MobileHubScope.LocalKind, enabled: Bool) {
        request(requiresRefresh: false) { [self] in
            try await scope.setLocal(id, kind: kind, enabled: enabled, through: account)
        }
    }

    func web(_ section: MobileHubScope.Section, open: OpenURLAction) {
        request(requiresRefresh: false) { [self] in
            let url = try await scope.link(section, through: account)
            open(url)
        }
    }

    private func changed() { notice = QuietDeskText.text("账号或节点已变化，请刷新后重试。") }

    private func request(requiresRefresh: Bool = true, _ body: @escaping @MainActor () async throws -> Void) {
        guard current && !busy else { return }
        epoch = UUID()
        let ticket = epoch
        notice = nil
        busy = true
        operation = Task {
            defer {
                if epoch == ticket {
                    operation = nil
                    busy = false
                }
            }
            do {
                try scope.validate(account)
                try await body()
                guard current, epoch == ticket, !Task.isCancelled else { return }
                if requiresRefresh { failed = false }
            } catch is CancellationError {
            } catch {
                guard current, epoch == ticket, !Task.isCancelled else { return }
                if requiresRefresh { failed = true }
                notice = QuietDeskText.text(requiresRefresh ? "暂时无法更新，请检查网络后重试。" : "账号或节点已变化，请刷新后重试。")
            }
        }
    }
}

struct CommunityCard<Content: View>: View {
    let title: String
    let symbol: String
    @ViewBuilder let content: () -> Content

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label(QuietDeskText.text(title), systemImage: symbol)
                .font(.headline).foregroundStyle(MobilePalette.ink).accessibilityAddTraits(.isHeader)
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16).mobileCard()
    }
}

struct CommunityNote: View {
    let key: String
    init(_ key: String) { self.key = key }
    var body: some View {
        Text(QuietDeskText.text(key)).font(.footnote).foregroundStyle(MobilePalette.muted)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct MobileTrafficOverview: View {
    let hub: MobileRelayHub
    let cached: Bool
    let openLedger: () -> Void
    @Environment(\.dynamicTypeSize) private var type

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(alignment: .firstTextBaseline) {
                Text(QuietDeskText.text("可用余额")).font(.subheadline.weight(.medium))
                Spacer()
                Button(action: openLedger) {
                    Label(QuietDeskText.text("流量账单"), systemImage: "arrow.up.right.square")
                        .font(.subheadline.weight(.medium)).frame(minHeight: 38)
                }.buttonStyle(.plain)
            }
            Text(verbatim: hub.available.text)
                .font(.system(.largeTitle, design: .rounded, weight: .bold)).monospacedDigit()
                .lineLimit(1).minimumScaleFactor(0.54)
                .accessibilityIdentifier("community.balance")
            if cached {
                Label(QuietDeskText.text("上次同步的余额，仅供参考。"), systemImage: "clock")
                    .font(.footnote)
            }
            Divider().overlay(Color.white.opacity(0.27))
            let layout = type.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 12))
                                                 : AnyLayout(HStackLayout(alignment: .top, spacing: 8))
            layout {
                counter("今日赚取", hub.earned.text)
                counter("今日消耗", hub.spent.text)
                counter("已预留", hub.held.text)
            }
            ViewThatFits(in: .horizontal) {
                HStack {
                    Text(QuietDeskText.text("平台剩余 / 日配额"))
                    Spacer()
                    Text(verbatim: hub.quota).monospacedDigit()
                }.fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading) {
                    Text(QuietDeskText.text("平台剩余 / 日配额"))
                    Text(verbatim: hub.quota).monospacedDigit()
                }
            }.font(.subheadline)
        }
        .foregroundStyle(.white)
        .padding(.horizontal, 18).padding(.top, 8).padding(.bottom, 18)
        .background(LinearGradient(colors: [Color(red: 0.16, green: 0.37, blue: 0.81), Color(red: 0.13, green: 0.23, blue: 0.56)],
                                   startPoint: .topLeading, endPoint: .bottomTrailing),
                    in: RoundedRectangle(cornerRadius: 19, style: .continuous))
    }

    private func counter(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            Text(QuietDeskText.text(label)).font(.caption)
            Text(verbatim: value).font(.subheadline.weight(.semibold)).monospacedDigit()
                .lineLimit(2).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }
}
#endif
