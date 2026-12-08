import QuietDeskCore
import SwiftUI

struct AccountDeviceSection: View {
    let devices: [AccountPeerState]
    @ObservedObject var book: AccountAddressBook
    @State private var editor: AccountDeviceReference?
    @State private var wakeDevice: AccountPeerState?
    let locked: Bool
    let openAccountDevice: (AccountPeerState) -> Void
    let openFileTransfer: (AccountPeerState) -> Void
    let openReceivedFiles: () -> Void
    let openPortMapping: ((AccountPeerState) -> Void)?
    var teamDirectory: AccountTeamDirectory?
    var allPeers: [AccountPeerState] = []
    var wakeControls: WakeControls?
    var selectedPeer: AccountPeerState?
    var previewImage: CGImage?

    struct WakeControls {
        let wake: AccountWake
        let bridge: any AccountKernelBridge
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let selectedPeer {
                deviceHero(selectedPeer)
            } else {
                directory
            }
        }
        .sheet(item: $editor) { ref in
            NavigationStack { AccountBookEditor(book: book, ref: ref, title: "地址簿资料") }
        }
        .sheet(item: $wakeDevice) { peer in
            if let wakeControls {
                NavigationStack {
                    AccountWakeView(wake: wakeControls.wake, peer: peer, peers: allPeers, bridge: wakeControls.bridge)
                }
            }
        }
        .onChange(of: book.generation) { _, _ in editor = nil }
    }

    private var directory: some View {
        Group {
            Text(QuietDeskText.text("我的设备 · 个人空间")).font(.system(size: 17, weight: .semibold)).accessibilityAddTraits(.isHeader)
            if devices.isEmpty {
                Text("此账号下暂无其他设备").font(.system(size: 13)).foregroundStyle(DeskPalette.secondary)
            }
            AccountBookActions(book: book, peers: allPeers)
            if wakeControls != nil, let local = allPeers.first(where: { $0.isSelf && $0.managedMachine != nil }) {
                Button("本机站点设置") { wakeDevice = local }.buttonStyle(DeskButtonStyle(.quiet))
            }
            ForEach(book.ordered(devices)) { peer in
                HStack(spacing: 12) {
                    Button { openAccountDevice(peer) } label: {
                        HStack(spacing: 12) {
                            Image(systemName: Self.deviceSymbol(peer.platform)).frame(width: 24)
                            VStack(alignment: .leading, spacing: 3) {
                                Text(book.title(peer)).font(.system(size: 13, weight: .semibold))
                                    .lineLimit(1).truncationMode(.middle)
                                    .help("\(book.title(peer)) · \(peer.nid)")
                                Text(accountDeviceStatus(peer)).font(.system(size: 12)).foregroundStyle(DeskPalette.secondary)
                                if let details = book.details(peer) {
                                    Text(details).font(.footnote).foregroundStyle(DeskPalette.secondary)
                                }
                            }
                            Spacer()
                            if peer.status == .connectable { Image(systemName: "chevron.right").foregroundStyle(DeskPalette.accent) }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(locked || peer.status != .connectable)
                    if peer.status == .offline, wakeControls != nil {
                        Button("唤醒") { wakeDevice = peer }
                            .buttonStyle(DeskButtonStyle(.secondary))
                            .accessibilityLabel("\(peer.name)的唤醒与站点")
                    }
                    Menu {
                        Button("文件传输") { openFileTransfer(peer) }
                            .disabled(locked || peer.status != .connectable)
                        if wakeControls != nil, peer.status != .offline {
                            Button("站点") { wakeDevice = peer }
                        }
                        if let openPortMapping {
                            Button("配置 TCP 端口映射…") { openPortMapping(peer) }
                                .disabled(locked || peer.status != .connectable)
                        }
                        Button(QuietDeskText.text("打开接收文件目录"), action: openReceivedFiles)
                            .disabled(locked)
                        if book.available {
                            Divider()
                            Button("编辑设备资料") { editor = peer.bookReference }
                            if let machine = peer.managedMachine {
                                Button("编辑受管机器资料") { editor = .init(.machine, machine.id) }
                            }
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                    }
                    .fixedSize()
                    .accessibilityLabel(QuietDeskText.text("设备工具"))
                }
                .padding(11)
                .background(DeskPalette.cardBackground, in: RoundedRectangle(cornerRadius: 8))
                .overlay { RoundedRectangle(cornerRadius: 8).strokeBorder(DeskPalette.hairline) }
            }
            teamDirectory
        }
    }

    private func deviceHero(_ peer: AccountPeerState) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            VStack(alignment: .leading, spacing: 12) {
                Label(QuietDeskText.text(peer.status.title), systemImage: Self.deviceSymbol(peer.platform))
                    .font(.system(size: 12, weight: .semibold))
                Text(book.title(peer))
                    .font(.system(size: 34, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                Text(accountDeviceStatus(peer))
                    .font(.system(size: 13))
                if let details = book.details(peer) {
                    Text(details).font(.footnote)
                }
                Button { openAccountDevice(peer) } label: {
                    Label(QuietDeskText.text("进入桌面"), systemImage: "arrow.right")
                }
                .buttonStyle(DeskDeviceHeroButtonStyle(.primary))
                .disabled(locked || peer.status != .connectable)
            }
            .padding(22)
            .frame(maxWidth: .infinity, minHeight: 230, alignment: .leading)
            .foregroundStyle(peer.status == .offline ? DeskPalette.ink : .white)
            .background {
                if peer.status == .offline {
                    DeskPalette.insetBackground
                } else {
                    DeskDeviceHeroArtwork(previewImage: previewImage)
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14))

            DeskSurfaceCard(padding: 10, cornerRadius: 12) {
                HStack(spacing: 8) {
                    Button(QuietDeskText.text("文件传输"), systemImage: "folder") { openFileTransfer(peer) }
                        .buttonStyle(DeskButtonStyle(.secondary))
                        .disabled(locked || peer.status != .connectable)
                    if wakeControls != nil {
                        Button(QuietDeskText.text(peer.status == .offline ? "唤醒" : "站点")) { wakeDevice = peer }
                            .buttonStyle(DeskButtonStyle(.secondary))
                    }
                    Menu {
                        if let openPortMapping {
                            Button(QuietDeskText.text("配置 TCP 端口映射…")) { openPortMapping(peer) }
                                .disabled(peer.status != .connectable)
                        }
                        Button(QuietDeskText.text("打开接收文件目录"), action: openReceivedFiles)
                    } label: {
                        Label(QuietDeskText.text("更多工具"), systemImage: "square.grid.2x2")
                    }
                    .fixedSize()
                    .disabled(locked)
                    if book.available { AccountBookDeviceMenu(peer: peer) { editor = $0 } }
                    Spacer(minLength: 0)
                }
            }
        }
    }

    static func deviceSymbol(_ platform: String) -> String {
        switch platform {
        case "ios": return "ipad"
        case "android": return "iphone"
        case "windows": return "desktopcomputer"
        default: return "laptopcomputer"
        }
    }

    private func accountDeviceStatus(_ peer: AccountPeerState) -> String {
        guard peer.status == .offline, peer.lastSeen > 0 else { return QuietDeskText.text(peer.status.title) }
        let last = Date(timeIntervalSince1970: Double(peer.lastSeen))
        return QuietDeskText.format("离线 · 最后在线 %@", last.formatted(date: .abbreviated, time: .shortened))
    }

}
