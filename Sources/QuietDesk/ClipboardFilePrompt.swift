import AppKit
import SwiftUI
import QuietDeskCore

@MainActor
final class HostFileCard {
    private let card: HostDrawerCard
    private let drawer: HostSessionDrawer
    private var finished = false
    private let offer: ClipboardFileOffer
    private let peerName: String
    private let onDecision: (Bool) -> Void
    private var previousApp: NSRunningApplication?

    init(offer: ClipboardFileOffer, peerName: String, drawer: HostSessionDrawer? = nil,
         onDecision: @escaping (Bool) -> Void) {
        self.offer = offer
        self.peerName = peerName
        self.onDecision = onDecision
        self.drawer = drawer ?? .shared
        card = HostDrawerCard(drawer: self.drawer)
    }

    func present() {
        guard !finished else { return }
        previousApp = NSWorkspace.shared.frontmostApplication
        card.show(QuietDeskText.text("接收文件") + " · " + peerName, tab: .files, required: true, activate: true,
                  close: { [weak self] in self?.decide(false) }) {
            ClipboardFilePromptView(offer: offer, peerName: peerName) { [weak self] accepted, _ in self?.decide(accepted) }
        }
    }

    func dismiss() {
        guard !finished else { return }
        finished = true
        card.dismiss()
        if drawer.items.isEmpty, NSWorkspace.shared.frontmostApplication?.processIdentifier == ProcessInfo.processInfo.processIdentifier,
           let previousApp, previousApp.processIdentifier != ProcessInfo.processInfo.processIdentifier {
            previousApp.activate(options: [])
        }
        previousApp = nil
    }

    private func decide(_ accepted: Bool) {
        guard !finished else { return }
        dismiss()
        onDecision(accepted)
    }
}

/// Bind a review to the offer, not just its ID. A sender can reuse an ID.
struct ClipboardCharge: Equatable {
    let route: String
    let balance: String
    let threshold: UInt64
    let needsReview: Bool
    let unavailable: Bool

    struct Snapshot: Decodable {
        struct Preferences: Decodable { let threshold: String }
        let preferences: Preferences
        let available, platformDaily, platformRemaining: String
    }

    init?(link: SessionLinkSummary?, bytes: UInt64, inventory: AccountExchangeInventory?, snapshot: Snapshot?) {
        guard let link, link.metered else { return nil }
        route = link.name + " · " + link.cost
        let limit = snapshot.flatMap { UInt64($0.preferences.threshold) }.flatMap { $0 > 0 ? $0 : nil }
        threshold = limit ?? (500 << 20)
        unavailable = limit == nil
        // Never silently relax a user's lower threshold on a failed refresh.
        needsReview = unavailable || bytes > threshold
        let fallback = link.path == .mutual ? (snapshot?.available ?? inventory?.available) : snapshot?.platformRemaining
        let remaining = link.usage?.remaining ?? fallback.flatMap(Int64.init)
        if link.path == .platform && snapshot?.platformDaily == "0" {
            balance = QuietDeskText.text("不限额")
        } else if let remaining, remaining >= 0 {
            balance = QuietDeskText.format("余约 %@", SessionLinkSummary.volume(remaining))
        } else {
            balance = QuietDeskText.text("余额暂不可用")
        }
    }
}

@MainActor
struct ClipboardFilePromptView: View {
    let offer: ClipboardFileOffer
    var peerName: String = ""
    var charge: ClipboardCharge? = nil
    var checking = false
    let decide: (Bool, Bool) -> Void
    @State private var reviewed: ClipboardCharge?


    private func itemSymbol(for name: String) -> String {
        if name.hasSuffix("/") || (name as NSString).pathExtension.isEmpty {
            return "folder"
        }
        return "doc.text"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 15) {
            VStack(alignment: .leading, spacing: 5) {
                Text(peerName.isEmpty ? "接收来自对端的文件？" : "接收来自 \(peerName) 的文件？")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(DeskPalette.ink)
                    .lineLimit(3)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                Text("确认后才开始下载")
                    .font(.system(size: 13))
                    .foregroundStyle(DeskPalette.secondary)
            }

            DeskSurfaceCard(padding: 0, cornerRadius: 9) {
                VStack(alignment: .leading, spacing: 0) {
                    if offer.names.isEmpty {
                        Text("对方未提供文件名称")
                            .font(.system(size: 13))
                            .foregroundStyle(DeskPalette.secondary)
                            .padding(12)
                    } else {
                        ForEach(Array(offer.names.prefix(3).enumerated()), id: \.offset) { index, name in
                            if index > 0 { Divider().padding(.leading, 38) }
                            HStack(spacing: 10) {
                                Image(systemName: itemSymbol(for: name))
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(DeskPalette.secondary)
                                    .frame(width: 16)
                                Text(verbatim: name)
                                    .font(.system(size: 13.5))
                                    .foregroundStyle(DeskPalette.ink)
                                    .lineLimit(2)
                                    .truncationMode(.middle)
                                    .frame(maxWidth: .infinity, alignment: .leading)
                            }
                            .padding(.horizontal, 14)
                            .padding(.vertical, 9)
                        }
                        if offer.count > min(offer.names.count, 3) {
                            Divider()
                            Text("另有 \(offer.count - min(offer.names.count, 3)) 项，确认面板仅预览前三项名称")
                                .font(.system(size: 11.5))
                                .foregroundStyle(DeskPalette.secondary)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 8)
                        }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("共 \(offer.count) 项\(offer.entryCount == offer.count ? "" : "（含 \(offer.entryCount) 个文件和文件夹）") · \(ByteCountFormatter.string(fromByteCount: Int64(clamping: offer.bytes), countStyle: .file))")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(DeskPalette.secondary)
                    .monospacedDigit()
                Text("保存到接收文件目录，并创建独立子目录。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(DeskPalette.secondary)
                    .help(ClipboardSync.receivingDirectory)
            }

            if let charge {
                VStack(alignment: .leading, spacing: 5) {
                    Text(verbatim: charge.route + " · " + charge.balance)
                    Text(verbatim: QuietDeskText.text("文件总大小") + " · " + String(offer.bytes) + " B")
                        .monospacedDigit()
                    if checking {
                        Text(QuietDeskText.text("正在核对本次流量…"))
                    } else if charge.unavailable {
                        Text(QuietDeskText.text("暂时无法核对流量阈值，本次接收需要再次确认。"))
                    } else if charge.needsReview {
                        Text(QuietDeskText.format("文件总量超过 %@，需要再次确认。", SessionLinkSummary.volume(Int64(clamping: charge.threshold))))
                    }
                    Text(QuietDeskText.text("预估用量按文件大小计算，实际按中继转发量结算，包含传输开销。"))
                        .foregroundStyle(DeskPalette.secondary)
                }
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(DeskPalette.amber)
                .fixedSize(horizontal: false, vertical: true)
            }

            TimelineView(.periodic(from: .now, by: 1)) { _ in
                let remaining = max(0, 90 - (SessionClock.now - offer.createdUptime))
                VStack(alignment: .leading, spacing: 5) {
                    Text(remaining > 0 ? "剩余 \(Int(ceil(remaining))) 秒 · 每次发送都需确认" : "已到确认时限，等待请求清理…")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(DeskPalette.amber)
                        .monospacedDigit()
                    Text("关闭或按 Esc 即拒绝；90 秒未确认自动拒绝。")
                        .font(.system(size: 12))
                        .foregroundStyle(DeskPalette.secondary)
                    GeometryReader { proxy in
                        let fraction = max(0, min(1, remaining / 90))
                        ZStack(alignment: .leading) {
                            Capsule()
                                .fill(DeskPalette.subtleFill)
                            Capsule()
                                .fill(remaining <= 20 ? DeskPalette.amber : DeskPalette.accent)
                                .frame(width: proxy.size.width * fraction)
                        }
                    }
                    .frame(height: 6)
                    .padding(.top, 3)
                    .accessibilityElement()
                    .accessibilityLabel("剩余确认时间")
                    .accessibilityValue(remaining > 0 ? "约 \(Int(ceil(remaining))) 秒" : "等待请求清理")
                }
            }

            HStack(spacing: 10) {
                Spacer()
                Button(QuietDeskText.text("拒绝")) { decide(false, false) }
                    .buttonStyle(DeskButtonStyle(.secondary))
                    .keyboardShortcut(.cancelAction)
                let second = charge?.needsReview == true && reviewed == charge
                Button(QuietDeskText.text(second ? "确认接收并使用中继流量" : "接收")) {
                    if charge?.needsReview == true && !second {
                        reviewed = charge
                    } else {
                        decide(true, second)
                    }
                }
                .buttonStyle(DeskButtonStyle(.primary))
                .disabled(checking)
            }
            .padding(.top, 4)
        }
        .padding(12)
        .frame(maxWidth: .infinity)
        .deskSurface()
        .fixedSize(horizontal: false, vertical: true)
    }
}
