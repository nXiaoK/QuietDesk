#if os(iOS)
import QuietDeskCore
import SwiftUI

/// Region and favorite filters affect browsing only. Only the explicit
/// favorite action changes routing preferences.
struct MobileCommunityPlaza: View {
    let hub: MobileRelayHub
    let canChange: Bool
    let favorite: (String, Bool) -> Void
    @State private var region = ""
    @State private var onlyFavorites = false
    @State private var count = 10

    var body: some View {
        let choices = hub.filtered(region: region, favorites: onlyFavorites)
        CommunityCard(title: "社区节点广场", symbol: "globe") {
            HStack {
                Text(QuietDeskText.text("地区筛选"))
                Spacer(minLength: 6)
                Menu {
                    Button(QuietDeskText.text("全部地区")) { region = "" }
                    ForEach(hub.regions, id: \.self) { item in
                        Button { region = item } label: {
                            if region == item { Label(item, systemImage: "checkmark") }
                            else { Text(verbatim: item) }
                        }
                    }
                } label: {
                    HStack {
                        Text(verbatim: region.isEmpty ? QuietDeskText.text("全部地区") : region)
                        Image(systemName: "chevron.up.chevron.down").font(.caption)
                    }.frame(minHeight: 44)
                }
                .accessibilityIdentifier("community.filter")
            }
            Toggle(QuietDeskText.text("仅看收藏"), isOn: $onlyFavorites)
                .accessibilityIdentifier("community.onlyFavorites")
            if choices.isEmpty { CommunityNote("暂无符合条件的节点。") }
            ForEach(choices.prefix(count)) { relay in
                Divider()
                row(relay)
            }
            if choices.count > count {
                Button { count += 10 } label: {
                    Text(QuietDeskText.text("显示更多") + " · \(count)/\(choices.count)")
                        .frame(maxWidth: .infinity, minHeight: 44)
                }
            }
        }
        .onChange(of: onlyFavorites) { _, _ in count = 10 }
        .onChange(of: region) { _, _ in count = 10 }
        .onChange(of: hub.regions) { _, choices in
            if !region.isEmpty && !choices.contains(region) { region = "" }
        }
        CommunityCard(title: "近 30 天贡献榜", symbol: "chart.bar") {
            if hub.leaders.isEmpty { CommunityNote("暂无公开贡献记录。") }
            ForEach(Array(hub.leaders.enumerated()), id: \.offset) { index, leader in
                HStack(spacing: 10) {
                    Text(verbatim: String(index + 1))
                        .font(.footnote.bold()).foregroundStyle(MobilePalette.brand)
                        .frame(width: 28, height: 28).background(MobilePalette.tint, in: Circle())
                    Text(verbatim: leader.alias).font(.subheadline.monospaced())
                    Spacer(minLength: 4)
                    Text(verbatim: leader.bytes.text).font(.subheadline.weight(.semibold)).monospacedDigit()
                }.accessibilityElement(children: .combine)
            }
        }
    }

    private func row(_ relay: MobileRelayHub.PublicRelay) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 8) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(verbatim: relay.nickname).font(.headline)
                    let labels = [relay.region, relay.carrier].filter { !$0.isEmpty }.joined(separator: " · ")
                    if !labels.isEmpty { Text(verbatim: labels).font(.subheadline).foregroundStyle(MobilePalette.muted) }
                }
                Spacer(minLength: 2)
                Button { favorite(relay.id, !relay.favorite) } label: {
                    Image(systemName: relay.favorite ? "star.fill" : "star")
                        .font(.title3).frame(width: 48, height: 48)
                        .foregroundStyle(relay.favorite ? Color.orange : MobilePalette.brand)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!canChange || (!hub.enabled && !relay.favorite))
                .accessibilityLabel(QuietDeskText.text(relay.favorite ? "取消收藏" : "收藏") + " · " + relay.nickname)
                .accessibilityIdentifier("community.favorite." + relay.id)
                .accessibilityAddTraits(relay.favorite ? .isSelected : [])
            }
            MobileRelaySignals(udp: relay.udp, rtt: relay.rttUs, load: relay.load)
            let week = QuietDeskText.text("7 天") + " " + MobileTrafficAmount.percent(relay.uptime7)
            let month = QuietDeskText.text("30 天") + " " + MobileTrafficAmount.percent(relay.uptime30)
            Text(verbatim: [QuietDeskText.text("在线率"), week, month].joined(separator: " · "))
                .font(.footnote.monospacedDigit()).foregroundStyle(MobilePalette.muted)
        }
    }
}
#endif
