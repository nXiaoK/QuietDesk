import QuietDeskCore
import SwiftUI

/// All four slots are outlines until there is a recent RTT sample.
struct SessionSignal: View {
    let bars: Int?
    private var tint: Color {
        switch bars {
        case 1: DeskPalette.coral
        case 2: DeskPalette.amber
        case 3, 4: DeskPalette.emerald
        default: DeskPalette.muted
        }
    }
    var body: some View {
        HStack(alignment: .bottom, spacing: 1.5) {
            ForEach(1...4, id: \.self) { step in
                RoundedRectangle(cornerRadius: 0.8)
                    .fill(step <= (bars ?? 0) ? tint : DeskPalette.muted.opacity(0.22))
                    .frame(width: 3, height: CGFloat(2 + step * 2))
            }
        }
        .frame(width: 17, height: 12)
        .accessibilityLabel(bars.map { QuietDeskText.format("信号 %lld / 4", Int64($0)) } ?? QuietDeskText.text("尚无延迟样本"))
    }
}

/// Windowed, pinned and auto-hiding toolbars share one route control.
struct SessionLinkCapsule: View {
    let link: SessionLinkSummary?
    let disconnected: String
    var vertical = false
    var expanded = true
    var selected = false
    let action: () -> Void

    private var description: String {
        guard let link else { return disconnected }
        return [link.latency, link.capsule].compactMap { $0 }.joined(separator: " · ")
    }

    var body: some View {
        Button(action: action) {
            let layout = vertical ? AnyLayout(VStackLayout(spacing: 4)) : AnyLayout(HStackLayout(spacing: 6))
            layout {
                SessionSignal(bars: link?.bars)
                if let link {
                    if let latency = link.latency {
                        Text(verbatim: latency).foregroundStyle(DeskPalette.ink)
                            .fontWeight(.semibold).minimumScaleFactor(0.75).fixedSize(horizontal: !vertical, vertical: true)
                    }
                    if expanded {
                        if vertical {
                            Text(verbatim: link.name).font(.system(size: 10)).lineLimit(2)
                            Text(verbatim: link.charge).font(.system(size: 10)).lineLimit(3)
                        } else {
                            ViewThatFits(in: .horizontal) {
                                Text(verbatim: link.capsule).fixedSize()
                                VStack(alignment: .leading, spacing: 0) {
                                    Text(verbatim: link.name).truncationMode(.middle)
                                    Text(verbatim: link.charge).foregroundStyle(DeskPalette.secondary).minimumScaleFactor(0.78)
                                }
                                .font(.system(size: 10, weight: .medium))
                            }
                            .frame(maxWidth: 280, alignment: .leading)
                        }
                    }
                    if link.usage?.lastBudget == true {
                        Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(DeskPalette.amber)
                            .accessibilityLabel(QuietDeskText.text("已进入最后一段可用额度"))
                    }
                } else if expanded {
                    Text(verbatim: disconnected).lineLimit(1).truncationMode(.tail)
                }
            }
            .font(.system(size: 11.5, weight: .medium)).monospacedDigit().lineLimit(1)
            .foregroundStyle(DeskPalette.ink)
            .padding(.horizontal, vertical ? 4 : 9)
            .padding(.vertical, vertical ? 6 : 0)
            .frame(maxWidth: vertical ? 66 : nil, minHeight: 27, maxHeight: vertical ? nil : 30)
            .background(selected ? DeskPalette.selection : DeskPalette.cardBackground,
                        in: RoundedRectangle(cornerRadius: vertical ? 9 : 14))
            .overlay { RoundedRectangle(cornerRadius: vertical ? 9 : 14).strokeBorder(DeskPalette.hairline, lineWidth: 0.75) }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("session.route")
        .accessibilityLabel(QuietDeskText.text("网络状态与线路"))
        .accessibilityValue(description)
        .help(description)
    }
}

/// The same live card is anchored to the route control or pinned by the
/// viewer. A pinned card never covers the local menus or captures their keys.
struct SessionMetricsPanel<Controls: View>: View {
    let connectedSince: Date?
    let latency, frameRate, traffic, sessionTraffic: String
    let route, transport, loss: String
    let highLoss: Bool
    let videoStatus: SessionVideoStatus
    let resolution, quality, qualityHelp: String
    var link: SessionLinkSummary? = nil
    var pinned = false
    var selection: [FullScreenToolbarMetric] = FullScreenToolbarMetric.allCases
    var openDetails: (() -> Void)? = nil
    @ViewBuilder let controls: Controls

    var body: some View {
        VStack(alignment: .leading, spacing: pinned ? 6 : 11) {
            HStack(spacing: 7) {
                SessionSignal(bars: link?.bars)
                Text(videoStatus.title).font(.system(size: 12, weight: .semibold)).lineLimit(1)
                Spacer(minLength: 0)
                Text(verbatim: link?.name ?? route).lineLimit(1).truncationMode(.middle)
                    .font(.system(size: 11, weight: .medium)).foregroundStyle(DeskPalette.secondary)
            }
            .accessibilityElement(children: .combine)
            .accessibilityAddTraits(.isHeader)
            if let link, link.metered {
                billing(link)
            }
            LazyVGrid(columns: [GridItem(.flexible()), GridItem(.flexible())], alignment: .leading, spacing: 6) {
                ForEach(selection) { metric in
                    if metric == .duration, let connectedSince {
                        cell(metric, value: Text(connectedSince, style: .timer))
                    } else if let label = value(metric), !label.isEmpty {
                        cell(metric, value: Text(verbatim: label))
                    }
                }
            }
            if !pinned {
                if !quality.isEmpty {
                    Label(quality, systemImage: "display").font(.caption).foregroundStyle(DeskPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true).help(qualityHelp)
                }
                if let link, !route.isEmpty, route != link.name {
                    Text(verbatim: route).font(.caption).foregroundStyle(DeskPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                controls
                if let openDetails {
                    Divider()
                    Button(action: openDetails) {
                        HStack {
                            Text(QuietDeskText.text("流量与指标统计…"))
                            Spacer()
                            Image(systemName: "arrow.up.right").font(.caption)
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain).font(.system(size: 12, weight: .medium)).foregroundStyle(DeskPalette.accent)
                }
            }
        }
        .frame(width: pinned ? 238 : 260, alignment: .leading)
        .padding(pinned ? 0 : 14)
        .fixedSize(horizontal: false, vertical: true)
        .monospacedDigit()
        .foregroundStyle(DeskPalette.ink)
        .accessibilityIdentifier("session.metrics")
    }

    @ViewBuilder private func billing(_ link: SessionLinkSummary) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(verbatim: link.charge)
                .font(.system(size: 12, weight: .semibold)).foregroundStyle(DeskPalette.ink)
            if let usage = link.usage {
                if !pinned {
                    Text(QuietDeskText.format("本段预留剩余 %@，已计入预计余额。", SessionLinkSummary.volume(usage.reserved)))
                        .font(.caption).foregroundStyle(DeskPalette.secondary)
                    Text(QuietDeskText.text("按节点确认的流量统计，余额在续费时更新。最终以账单为准。"))
                        .font(.caption).foregroundStyle(DeskPalette.secondary)
                }
                if usage.lastBudget {
                    Label(QuietDeskText.text("已进入最后一段可用额度"), systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.bold()).foregroundStyle(DeskPalette.amber)
                }
            }
        }
        .lineLimit(nil).fixedSize(horizontal: false, vertical: true)
        .padding(9).frame(maxWidth: .infinity, alignment: .leading)
        .background(DeskPalette.selection, in: RoundedRectangle(cornerRadius: 8))
    }

    private func value(_ metric: FullScreenToolbarMetric) -> String? {
        switch metric {
        case .latency: latency
        case .frameRate: frameRate
        case .traffic: traffic
        case .loss: loss.replacingOccurrences(of: "丢包 ", with: "")
        case .duration: nil
        case .transport: QuietDeskText.text(transport)
        case .sessionTraffic: sessionTraffic
        case .resolution: resolution.replacingOccurrences(of: " × ", with: "×")
        }
    }

    private func cell(_ metric: FullScreenToolbarMetric, value: Text) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(QuietDeskText.text(metric.title)).font(.system(size: 10.5)).foregroundStyle(DeskPalette.secondary)
            value.font(.system(size: pinned ? 11 : 12.5, weight: .semibold))
                .foregroundStyle(metric == .loss && highLoss ? DeskPalette.coral : DeskPalette.ink)
                .lineLimit(1).minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 8).padding(.vertical, pinned ? 4 : 7)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(DeskPalette.insetBackground, in: RoundedRectangle(cornerRadius: 7))
        .accessibilityElement(children: .combine)
    }
}
