#if os(iOS)
import QuietDeskCore
import SwiftUI

/// A detail page can outlive a directory update. Never use a cached name or numeric ID as authority.
struct MobileDeviceRoute: Hashable {
    let server: String
    let owner: UUID?
    let local: UUID
    let epoch: UInt64?
    let device: UUID
    let nid: Int

    init(_ state: AccountStateSnapshot, _ peer: AccountPeerState) {
        server = state.server.url
        owner = state.account?.id
        local = state.device.uuid
        epoch = state.directoryEpoch
        device = peer.uuid
        nid = peer.nid
    }

    func resolve(_ state: AccountStateSnapshot?) -> AccountPeerState? {
        guard let state, state.phase == .loggedIn || state.phase == .suspended,
              state.server.url == server, state.account?.id == owner, state.device.uuid == local,
              state.directoryEpoch == epoch, !state.revoked.contains(device) else { return nil }
        return state.devices.first { !$0.isSelf && $0.uuid == device && $0.nid == nid }
    }

    func available(_ state: AccountStateSnapshot?) -> Bool {
        guard state?.phase == .loggedIn, let peer = resolve(state) else { return false }
        return peer.online && peer.status == .connectable
    }
}

extension AccountPeerState {
    var mobilePlatformName: String {
        switch platform.lowercased() {
        case "ios": "iOS"
        case "android": "Android"
        case "macos", "darwin": "macOS"
        case "windows": "Windows"
        default: platform
        }
    }

    var mobileDeviceSymbol: String {
        switch platform.lowercased() {
        case "ios": "iphone"
        case "android": "smartphone"
        case "macos", "darwin": "laptopcomputer"
        default: "desktopcomputer"
        }
    }
}

struct MobileDeviceDetails: View {
    @ObservedObject var account: MobileAccountManager
    @ObservedObject var book: AccountAddressBook
    let route: MobileDeviceRoute
    @State private var applicationOnly = false
    let connect: (AccountPeerState, MobileConnectionMode) -> Void
    @State private var files = false
    @State private var editor: AccountDeviceReference?
    @Environment(\.dynamicTypeSize) private var typeSize

    private var peer: AccountPeerState? { route.resolve(account.snapshot) }
    private var available: Bool { route.available(account.snapshot) }

    var body: some View {
        ScrollView {
            if let peer {
                VStack(alignment: .leading, spacing: 18) {
                    HStack(spacing: 8) {
                        Circle().fill(peer.online ? MobilePalette.success : MobilePalette.muted).frame(width: 9, height: 9)
                        Text(peer.online ? "在线" : "离线").font(.headline)
                        if peer.status != .offline {
                            Text(peer.status.connectionMessage).foregroundStyle(MobilePalette.muted)
                        }
                    }
                    if peer.mobilePlatformName == "macOS" {
                        MobileApplicationOnlyToggle(enabled: $applicationOnly)
                    }
                    VStack(spacing: 0) {
                        Button { start(false) } label: {
                            VStack(spacing: 16) {
                                Image(systemName: peer.mobileDeviceSymbol)
                                    .font(.system(size: 56, weight: .light)).accessibilityHidden(true)
                                Label(available ? (applicationOnly ? QuietDeskText.text("请选择远程应用") : "进入桌面") : peer.status.title,
                                      systemImage: available ? "arrow.right.circle" : "info.circle")
                                    .font(.headline)
                            }
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity, minHeight: 192)
                            .background(LinearGradient(colors: [Color(red: 0.21, green: 0.55, blue: 0.72), MobilePalette.action,
                                                                Color(red: 0.09, green: 0.16, blue: 0.34)],
                                                       startPoint: .topLeading, endPoint: .bottomTrailing))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!available)
                        .accessibilityIdentifier("device.desktop")
                        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout()) : AnyLayout(HStackLayout(spacing: 0))
                        layout {
                            Button { if available { files = true } } label: { tool("文件传输", "folder") }
                                .disabled(!available)
                            Button { start(true) } label: { tool("观看模式", "eye") }
                                .disabled(!available)
                                .accessibilityIdentifier("device.observe")
                            NavigationLink { more } label: { tool("更多", "square.grid.2x2") }
                        }
                        .buttonStyle(.borderless)
                        .padding(.vertical, 6)
                    }
                    .background(MobilePalette.surface)
                    .clipShape(RoundedRectangle(cornerRadius: 18))
                    deviceInformation(peer)
                }
                .frame(maxWidth: 610)
                .padding(18)
            } else {
                MobileEmptyState(title: "设备目录已更新", message: "请返回列表重新选择设备。", symbol: "arrow.clockwise")
            }
        }
        .background(MobilePalette.page.ignoresSafeArea())
        .navigationTitle(peer.map { book.title($0) } ?? "设备详情")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar(.visible, for: .navigationBar)
        .sheet(isPresented: $files) {
            if let peer { MobileAccountFilesSheet(account: account, device: peer) }
        }
        .onChange(of: peer == nil) { _, removed in
            if removed { files = false; editor = nil }
        }
    }

    private func start(_ viewOnly: Bool) {
        guard available, let peer else { return }
        connect(peer, .init(viewOnly: viewOnly, applicationOnly: applicationOnly && peer.mobilePlatformName == "macOS"))
    }

    private func tool(_ title: String, _ symbol: String) -> some View {
        VStack(spacing: 7) {
            Image(systemName: symbol).font(.title3)
            Text(title).font(.subheadline)
        }
        .frame(maxWidth: .infinity, minHeight: 62)
        .contentShape(Rectangle())
    }

    private func deviceInformation(_ peer: AccountPeerState) -> some View {
        VStack(spacing: 12) {
            if let address = try? AccountAddress(nid: peer.nid) {
                LabeledContent("设备 ID", value: address.displayName)
            }
            if !peer.platform.isEmpty { LabeledContent("平台", value: peer.mobilePlatformName) }
            if !peer.model.isEmpty { LabeledContent("型号", value: peer.model) }
            if !peer.appVersion.isEmpty { LabeledContent("版本", value: peer.appVersion) }
            if let details = book.details(peer) { LabeledContent("地址簿", value: details) }
            if !peer.online && peer.lastSeen > 0 {
                LabeledContent("最后在线", value: Date(timeIntervalSince1970: TimeInterval(peer.lastSeen))
                    .formatted(date: .abbreviated, time: .shortened))
            }
        }
        .font(.subheadline)
        .padding(16)
        .background(MobilePalette.surface, in: RoundedRectangle(cornerRadius: 16))
    }

    private var more: some View {
        List {
            if let peer {
                Section("连接") {
                    Button { start(false) } label: { Label("进入桌面", systemImage: "display") }
                        .disabled(!available)
                    Button { start(true) } label: { Label("观看模式", systemImage: "eye") }
                        .disabled(!available)
                    Button { files = true } label: { Label("文件传输", systemImage: "folder") }
                        .disabled(!available)
                }
                if book.available {
                    Button { editor = peer.bookReference } label: { Label("编辑设备资料", systemImage: "pencil") }
                }
            } else {
                Text("设备目录已更新，请返回列表重新选择设备。")
            }
        }
        .navigationTitle("更多工具")
        .sheet(item: $editor) { ref in
            NavigationStack { AccountBookEditor(book: book, ref: ref, title: "地址簿资料") }
        }
        .onChange(of: book.generation) { _, _ in editor = nil }
    }
}
#endif
