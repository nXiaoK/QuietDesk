#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileDeviceRows: View {
    @ObservedObject var home: MobileHomeViewModel
    @ObservedObject var account: MobileAccountManager
    @ObservedObject var book: AccountAddressBook
    let filter: MobileDeviceFilter
    let perform: (MobileDeviceEntry, MobileDeviceEntry.Action) -> Void
    @State private var selection: MobileDeviceEntry?
    @State private var queued: (MobileDeviceEntry, MobileDeviceEntry.Action)?

    var body: some View {
        let rows = MobileDeviceCatalog(filter, query: home.searchText, snapshot: account.snapshot, book: book,
                                       saved: home.savedRecords, nearby: home.discoveredHosts,
                                       tcpOnly: home.store.isTCPOnly).entries
        List {
            if let state = account.snapshot, filter == .account || filter == .all,
               state.phase == .loggedIn || state.phase == .suspended {
                if book.available || !state.server.reachable {
                    VStack(alignment: .leading, spacing: 8) {
                        AccountBookActions(book: book, peers: state.devices)
                        if !state.server.reachable {
                            Text(QuietDeskText.text("无法连接账号服务，已登录的设备仍可互连。"))
                                .font(.footnote).foregroundStyle(MobilePalette.muted)
                        }
                    }
                    .buttonStyle(.borderless)
                    .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 10, trailing: 0))
                    .listRowBackground(Color.clear).listRowSeparator(.hidden)
                }
            }
            if rows.isEmpty {
                empty.listRowInsets(EdgeInsets()).listRowBackground(Color.clear).listRowSeparator(.hidden)
            }
            ForEach(rows) { entry in
                HStack(spacing: 0) {
                    Button { perform(entry, .desktop) } label: {
                        MobileEntryRow(title: entry.title, subtitle: entry.subtitle, symbol: entry.symbol,
                                       available: entry.online, accessory: "")
                    }
                    .buttonStyle(.plain).disabled(!entry.available)
                    .accessibilityIdentifier("device.open." + entry.id)
                    Button { selection = entry } label: {
                        Image(systemName: "ellipsis")
                            .font(.body.weight(.semibold)).foregroundStyle(MobilePalette.brand)
                            .frame(width: 50, height: 52).contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(QuietDeskText.format("%@的更多操作", entry.title))
                    .accessibilityIdentifier("device.more." + entry.id)
                }
                .listRowInsets(EdgeInsets())
                .listRowBackground(MobilePalette.surface)
            }
        }
        .listStyle(.insetGrouped)
        .contentMargins(.top, 0, for: .scrollContent)
        .scrollContentBackground(.hidden)
        .scrollDismissesKeyboard(.interactively)
        .sheet(item: $selection, onDismiss: {
            if let (entry, action) = queued {
                queued = nil
                perform(entry, action)
            }
        }) { entry in
            MobileDeviceActions(entry: entry, addressBook: book.available) { action in
                queued = (entry, action)
                selection = nil
            }
        }
        .onChange(of: account.snapshot?.directoryEpoch) { _, _ in
            if selection?.route != nil { selection = nil; queued = nil }
        }
    }

    private var empty: some View {
        let title: String
        let message: String
        if !home.searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            title = "没有匹配设备"
            message = "试试设备名、地址、备注或标签。"
        } else {
            switch filter {
            case .nearby:
                title = "暂未发现局域网设备"
                message = "检查手机和远端设备是否在同一网络，并确认对方已开启共享。"
            case .account:
                title = "还没有其他设备"
                message = account.snapshot?.phase == .loggedIn ? "在另一台设备登录同一账号后即可连接。" : "登录账号后可查看和同步设备。"
            case .all, .saved:
                title = "还没有保存的设备"
                message = "扫码、粘贴邀请或新建连接，即可添加设备。"
            }
        }
        return MobileEmptyState(title: LocalizedStringKey(QuietDeskText.text(title)),
                                message: LocalizedStringKey(QuietDeskText.text(message)),
                                symbol: filter == .nearby ? "wifi" : "desktopcomputer")
    }
}

struct MobileDeviceActions: View {
    let entry: MobileDeviceEntry
    let addressBook: Bool
    let select: (MobileDeviceEntry.Action) -> Void
    @State private var details = false
    @Environment(\.dynamicTypeSize) private var typeSize
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        let actions = entry.actions(addressBook: addressBook)
        NavigationStack {
            ScrollView {
                VStack(spacing: 0) {
                    MobileEntryRow(title: entry.title, subtitle: entry.subtitle, symbol: entry.symbol,
                                   available: entry.online, accessory: "")
                        .padding(.vertical, 6)
                    ForEach(actions, id: \.self) { action in
                        Divider().padding(.leading, 16)
                        Button(role: action.destructive ? .destructive : nil) {
                            if action == .details && entry.route == nil { details = true }
                            else { select(action) }
                        } label: {
                            HStack(spacing: 14) {
                                Image(systemName: action.symbol).frame(width: 24).accessibilityHidden(true)
                                Text(QuietDeskText.text(action.rawValue))
                                Spacer(minLength: 8)
                                if action == .details {
                                    Image(systemName: "chevron.right").font(.caption).accessibilityHidden(true)
                                }
                            }
                            .foregroundStyle(action.destructive ? MobilePalette.danger : MobilePalette.ink)
                            .padding(.horizontal, 18).frame(minHeight: 50).contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .disabled(!entry.enabled(action))
                        .accessibilityIdentifier("device.action." + action.symbol)
                    }
                }
                .frame(maxWidth: 590).padding(.horizontal, 12).frame(maxWidth: .infinity)
            }
            .background(MobilePalette.surface.ignoresSafeArea())
            .toolbar(.hidden, for: .navigationBar)
            .navigationDestination(isPresented: $details) { localDetails }
        }
        .presentationDragIndicator(.visible)
        .presentationDetents(typeSize.isAccessibilitySize ? [.large] : [.height(CGFloat(actions.count) * 51 + 120), .large])
    }

    private var localDetails: some View {
        List {
            Section {
                LabeledContent(QuietDeskText.text("设备名称"), value: entry.title)
                if let host = entry.nearby {
                    LabeledContent(QuietDeskText.text("附近"), value: host.endpointLabel)
                }
                if let saved = entry.record {
                    if !saved.address.isEmpty {
                        LabeledContent(QuietDeskText.text("地址"), value: saved.address)
                        if !AccountAddress.hasPrefix(saved.address) {
                            LabeledContent(QuietDeskText.text("端口"), value: String(saved.port))
                        }
                    }
                    if let relay = saved.relay {
                        LabeledContent(QuietDeskText.text("线路策略"), value: relay.strategy.title)
                        LabeledContent(QuietDeskText.text("中继节点"), value: relay.endpoint.address)
                    }
                    if let wake = saved.wakeOnLAN {
                        LabeledContent("MAC", value: wake.macAddress.formatted)
                    }
                }
            }
        }
        .navigationTitle(QuietDeskText.text("设备详情"))
        .navigationBarTitleDisplayMode(.inline).toolbar(.visible, for: .navigationBar)
        .toolbar { Button(QuietDeskText.text("关闭")) { dismiss() } }
    }
}
#endif
