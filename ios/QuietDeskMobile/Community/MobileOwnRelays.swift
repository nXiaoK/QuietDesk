#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileRelaySignals: View {
    let udp: Bool
    let rtt: Int64?
    let load: Int?

    var body: some View {
        let time = rtt.map { String(format: "%.1f ms", Double($0) / 1000) } ?? "—"
        let status = [udp ? "TCP + UDP" : "TCP", "RTT " + time,
                      QuietDeskText.text("负载") + " " + MobileTrafficAmount.percent(load)]
        Text(verbatim: status.joined(separator: " · ")).font(.footnote.monospacedDigit()).foregroundStyle(MobilePalette.muted)
    }
}

extension MobileRelayHub.Relay {
    var statusTitle: String {
        switch state {
        case .personal: "仅自用 · 免费"
        case .pending: "等待探测或审核"
        case .ready: "互助已准入"
        case .blocked: "已封禁"
        case .offline: "离线"
        case .paused: "已暂停"
        }
    }

    var verification: String {
        if checking { return "探测中" }
        if verified { return "已验证" }
        return checked > 0 ? "未通过探测" : "等待探测"
    }

    var limits: String {
        func time(_ minute: Int) -> String { String(format: "%02d:%02d", minute / 60, minute % 60) }
        let unlimited = QuietDeskText.text("不限额")
        let rate = NSDecimalNumber(decimal: Decimal(kbps.bytes) / 1000).stringValue
        let month = monthly.bytes == 0 ? unlimited : monthly.text
        let speed = kbps.bytes == 0 ? unlimited : rate + " Mbps"
        let slots = concurrent == 0 ? unlimited : String(concurrent)
        let schedule = startMinute == endMinute ? QuietDeskText.text("全天") : time(startMinute) + "–" + time(endMinute) + " UTC"
        return [committed.text + " / " + month, speed, QuietDeskText.text("并发") + " " + slots, schedule].joined(separator: " · ")
    }
}

struct MobileOwnRelays: View {
    let hub: MobileRelayHub
    let apply: (MobileHubCommand.Change, Bool) -> Void
    let manage: () -> Void
    @State private var review: MobileRelayHub.Relay?

    var body: some View {
        CommunityCard(title: "我的节点", symbol: "server.rack") {
            if hub.mine.isEmpty { CommunityNote("还没有自有节点。可在网页或桌面端用一行命令部署。") }
            ForEach(hub.mine) { relay in
                if relay.id != hub.mine.first?.id { Divider() }
                row(relay)
            }
            Button(action: manage) {
                Label(QuietDeskText.text("管理节点与限额"), systemImage: "arrow.up.right.square")
                    .frame(maxWidth: .infinity, minHeight: 44)
            }
            .accessibilityIdentifier("community.manage")
        }
        .alert(QuietDeskText.text(review?.shared == true ? "转为仅自用" : "公开参与互助赚取流量"),
               isPresented: Binding(get: { review != nil }, set: { if !$0 { review = nil } }),
               presenting: review) { relay in
            Button(QuietDeskText.text("确认")) {
                if hub.mine.contains(relay) { apply(.share(relay.id, !relay.shared), true) }
            }
            Button(QuietDeskText.text("取消"), role: .cancel) {}
        } message: { relay in
            let body = relay.shared
                ? "停止公开分配，保留自用。已转发的用量仍会结算。"
                : "地区、运营商和运行指标会公开。获授权的设备可获取公网地址和证书指纹。你承担转发消耗，并按他人结算用量获得等额流量。默认全天限速 20 Mbps，每月 100 GB，并发 4 个。通过探测后按平台规则审核。"
            Text(verbatim: relay.name + "\n" + QuietDeskText.text(body))
        }
        .onChange(of: hub.mine) { _, relays in if let review, !relays.contains(review) { self.review = nil } }
    }

    private func row(_ relay: MobileRelayHub.Relay) -> some View {
        VStack(alignment: .leading, spacing: 9) {
            Text(verbatim: relay.name).font(.headline)
            let location = [relay.region, relay.carrier].filter { !$0.isEmpty }.joined(separator: " · ")
            if !location.isEmpty { Text(verbatim: location).font(.subheadline).foregroundStyle(MobilePalette.muted) }
            HStack {
                Text(QuietDeskText.text(relay.statusTitle)).font(.subheadline.weight(.medium))
                    .foregroundStyle(relay.state == .blocked ? MobilePalette.danger : MobilePalette.brand)
                Spacer(minLength: 4)
                if relay.registered {
                    if relay.checking { ProgressView().controlSize(.small) }
                    Text(QuietDeskText.text(relay.verification)).font(.footnote).foregroundStyle(MobilePalette.muted)
                }
            }
            if relay.registered {
                if relay.verified { MobileRelaySignals(udp: relay.udp, rtt: relay.rttUs, load: relay.load) }
                if relay.shared {
                    Text(verbatim: relay.limits).font(.footnote.monospacedDigit()).foregroundStyle(MobilePalette.muted)
                }
                Toggle(QuietDeskText.text("公开互助"), isOn: Binding(get: { relay.shared }, set: { enabled in
                    if enabled != relay.shared { review = relay }
                }))
                .disabled(!relay.shared && (!hub.canShare || relay.state == .blocked))
                .accessibilityIdentifier("community.share." + relay.id)
                Button { apply(.probe(relay.id), false) } label: {
                    Label(QuietDeskText.text("探测"), systemImage: "waveform.path.ecg")
                        .frame(minHeight: 40)
                }
                .disabled(!relay.canProbe || relay.checking)
            }
        }
    }
}
#endif
