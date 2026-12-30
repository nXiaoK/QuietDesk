#if os(iOS)
import QuietDeskCore
import SwiftUI

enum MobileTab: String, CaseIterable, Identifiable {
    case devices = "设备", share = "共享", mutual = "互助", me = "我的"

    var id: String {
        switch self {
        case .devices: "devices"
        case .share: "share"
        case .mutual: "mutual"
        case .me: "me"
        }
    }

    var symbol: String {
        switch self {
        case .devices: "desktopcomputer"
        case .share: "rectangle.on.rectangle"
        case .mutual: "arrow.left.arrow.right.circle"
        case .me: "person.crop.circle"
        }
    }
}

struct MobileTabBar: View {
    @Binding var selection: MobileTab
    @Environment(\.verticalSizeClass) private var heightClass

    var body: some View {
        HStack(spacing: 0) {
            ForEach(MobileTab.allCases) { tab in
                let selected = tab == selection
                Button { selection = tab } label: {
                    let layout = heightClass == .compact ? AnyLayout(HStackLayout(spacing: 8)) : AnyLayout(VStackLayout(spacing: 4))
                    layout {
                        Image(systemName: tab.symbol)
                            .font(.system(size: 20, weight: selected ? .semibold : .regular))
                            .symbolVariant(selected ? .fill : .none)
                            .accessibilityHidden(true)
                        Text(QuietDeskText.text(tab.rawValue))
                            .font(.caption.weight(selected ? .semibold : .regular))
                            .lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .foregroundStyle(selected ? MobilePalette.brand : MobilePalette.muted)
                    .frame(maxWidth: .infinity, minHeight: heightClass == .compact ? 44 : 56)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("workspace." + tab.id)
                .accessibilityAddTraits(selected ? .isSelected : [])
            }
        }
        .frame(maxWidth: 720).frame(maxWidth: .infinity)
        .background(MobilePalette.surface.ignoresSafeArea(edges: .bottom))
        .overlay(alignment: .top) { Rectangle().fill(MobilePalette.line).frame(height: 1).allowsHitTesting(false) }
    }
}

enum MobileShareAction: String, Identifiable {
    case broadcast, camera, assist

    var id: String { rawValue }
    var title: String {
        switch self {
        case .broadcast: "屏幕广播共享"
        case .camera: "现场摄像协助"
        case .assist: "协助他人"
        }
    }
    var symbol: String {
        switch self {
        case .broadcast: "rectangle.on.rectangle"
        case .camera: "video"
        case .assist: "person.2"
        }
    }
    var detail: String {
        switch self {
        case .broadcast: "对方只能观看，每次开始都需通过系统广播面板确认。"
        case .camera: "核对对方身份后，选择后置镜头展示现场。"
        case .assist: "输入对方的协助码，或生成邀请交给对方。"
        }
    }
}

/// Each action owns one presentation. Sharing is always explicitly started
/// inside the system broadcast or on-site camera flow.
struct MobileSharingPage: View {
    @ObservedObject var account: MobileAccountManager
    let signIn: () -> Void
    @State private var action: MobileShareAction?
    private var member: MobileAccountMembership? { MobileAccountMembership(account.snapshot) }
    private var enabled: Bool { member != nil && account.snapshot?.server.features.temporaryAssist == true }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if !enabled {
                    if member == nil {
                        Button(action: signIn) {
                            MobileEntryRow(title: QuietDeskText.text("登录账号"), subtitle: QuietDeskText.text("登录账号以发起或接受协助。"),
                                           symbol: "person.crop.circle")
                                .mobileCard()
                        }.buttonStyle(.plain)
                    } else {
                        Text(QuietDeskText.text("账号服务未启用临时协助。")).font(.callout).foregroundStyle(MobilePalette.muted)
                    }
                }
                VStack(alignment: .leading, spacing: 9) {
                    title("请求协助")
                    VStack(spacing: 0) {
                        entry(.broadcast)
                        Divider().padding(.leading, 62)
                        entry(.camera)
                    }.mobileCard()
                    Text(QuietDeskText.text("本次共享由你确认，可随时结束。"))
                        .font(.footnote).foregroundStyle(MobilePalette.muted).padding(.horizontal, 4)
                }
                entry(.assist).mobileCard()
            }
            .padding(18).frame(maxWidth: 680).frame(maxWidth: .infinity)
        }
        .onChange(of: member) { _, _ in action = nil }
        .fullScreenCover(item: $action) { item in
            switch item {
            case .broadcast: MobileBroadcastShare(account: account)
            case .camera: MobileBroadcastShare(account: account, fieldCamera: true)
            case .assist: MobileAssistanceView(account: account)
            }
        }
    }

    private func title(_ key: String) -> some View {
        Text(QuietDeskText.text(key)).font(.headline).foregroundStyle(MobilePalette.ink)
            .padding(.leading, 4).accessibilityAddTraits(.isHeader)
    }

    private func entry(_ mode: MobileShareAction) -> some View {
        Button { if enabled { action = mode } } label: {
            MobileEntryRow(title: QuietDeskText.text(mode.title), subtitle: QuietDeskText.text(mode.detail),
                           symbol: mode.symbol, accessory: enabled ? "chevron.right" : "")
                .padding(.vertical, 12)
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .accessibilityIdentifier("share." + mode.id)
    }
}

struct MobileAccountCard: View {
    let snapshot: AccountStateSnapshot?
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 14) {
                Image(systemName: "person.crop.circle.fill")
                    .font(.system(size: 46)).foregroundStyle(MobilePalette.brand)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 5) {
                    if let account = snapshot?.account, snapshot?.phase == .loggedIn || snapshot?.phase == .suspended {
                        Text(verbatim: account.displayName.isEmpty ? account.username : account.displayName)
                            .font(.headline).foregroundStyle(MobilePalette.ink)
                        Text(QuietDeskText.text(snapshot?.phase == .suspended ? "账号已停用" : "登录与设备管理"))
                            .font(.subheadline).foregroundStyle(MobilePalette.muted)
                    } else {
                        Text(QuietDeskText.text("登录账号")).font(.headline).foregroundStyle(MobilePalette.ink)
                        Text(QuietDeskText.text("登录后同步设备，管理共享与互助。"))
                            .font(.subheadline).foregroundStyle(MobilePalette.muted)
                    }
                }
                Spacer(minLength: 4)
                Image(systemName: "chevron.right").foregroundStyle(MobilePalette.muted).accessibilityHidden(true)
            }
            .padding(16).contentShape(Rectangle()).mobileCard()
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("me.account")
    }
}
#endif
