#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileSessionQualityPanel: View {
    @ObservedObject var session: MobileViewerSession
    let onMessage: (String) -> Void

    @State private var custom = false
    @State private var sliderIndex = 0.0
    @State private var dragging = false
    @State private var expanded = false

    private var active: StreamSettings { session.appliedSettings }
    private var formats: [VideoCodec] { session.selectableCodecs }
    private var available: Bool { session.tuning?.viewAllowed == true && !session.remoteApplications.busy }
    private var presets: [Int] { [4, 8, 15, 30].filter { session.videoOptions?.bitrates.contains($0) == true } }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let limits = session.videoOptions, session.hostSupportsLiveSettings {
                quality(limits)
                codec(limits)
                resolution(limits)
            }
            if !session.remoteApplications.scoped && !session.displays.isEmpty {
                heading("多显示屏管理")
                SessionCard {
                    ForEach(Array(session.displays.enumerated()), id: \.element.id) { index, display in
                        if index > 0 { SessionDivider() }
                        SessionRadioRow(title: QuietDeskText.format("显示屏 %lld（%@）", Int64(index + 1), display.name),
                                        selected: display.id == session.selectedDisplayID) {
                            session.selectDisplay(display.id)
                        }
                        .disabled(!session.supportsDisplaySwitching || session.pendingDisplayRequestID != nil)
                    }
                }
            }
        }
        .onAppear { custom = !presets.contains(active.megabits) }
        .onChange(of: active.megabits, initial: true) { _, value in
            guard !dragging, let values = session.videoOptions?.bitrates else { return }
            sliderIndex = Double(values.indices.min(by: { abs(values[$0] - value) < abs(values[$1] - value) }) ?? 0)
        }
    }

    private func heading(_ label: String) -> some View {
        Text(QuietDeskText.text(label)).font(.subheadline.weight(.semibold)).padding(.leading, 4)
    }

    @ViewBuilder
    private func quality(_ options: MobileVideoOptions) -> some View {
        let rates = options.menuRates(current: active.framesPerSecond)
        heading("帧率与画面")
        SessionCard {
            SessionRow(title: "当前画面", symbol: "display",
                       value: "\(session.videoWidth) × \(session.videoHeight) · \(active.framesPerSecond) fps · \(active.bitrateLabel)")
            SessionDivider()
            SessionSegments(labels: rates.map { "\($0) fps" },
                            selected: rates.firstIndex(of: active.framesPerSecond) ?? -1) { choose(fps: rates[$0]) }
                .padding(5).disabled(!available)
        }
        SessionCard {
            if !presets.isEmpty {
                SessionSegments(labels: ["预设画质", "自定义码率"], selected: custom ? 1 : 0) { custom = $0 == 1 }.padding(5)
            }
            if custom || presets.isEmpty {
                if options.bitrates.count > 1 {
                    bitrateSlider(options.bitrates)
                } else {
                    SessionRow(title: "当前码率", value: active.bitrateLabel)
                }
            } else {
                let values = presets
                let names = [4: "流畅\n4M", 8: "高清\n8M", 15: "超清\n15M", 30: "原画\n30M"]
                SessionSegments(labels: values.map { names[$0] ?? "\($0)M" },
                                selected: values.firstIndex(of: active.megabits) ?? -1, height: 58) { index in
                    choose(mbps: values[index], presetID: "mobile.bitrate.\(values[index])m")
                }.padding(.horizontal, 5).padding(.bottom, 5)
            }
        }.disabled(!available)
        let usage = Int64(active.videoKbps) * 60 * 1_000 / 8
        Text(QuietDeskText.format("使用流量时，预估消耗：约 %@/分钟", usage.formatted(.byteCount(style: .decimal))))
            .font(.caption).foregroundStyle(MobilePalette.Session.secondary)
    }

    private func bitrateSlider(_ values: [Int]) -> some View {
        let bounded = Binding<Double>(get: { min(Double(values.count - 1), max(0, sliderIndex)) }, set: { sliderIndex = $0 })
        return HStack {
            SessionBitrateSlider(values: values, current: active.megabits, index: bounded, editing: $dragging) {
                choose(mbps: $0)
            }
            Text(dragging ? "\(values[Int(bounded.wrappedValue)]) Mbps" : active.bitrateLabel)
                .font(.caption.monospacedDigit())
        }
        .padding(.horizontal, 14).frame(minHeight: 44)
    }

    @ViewBuilder
    private func codec(_ limits: MobileVideoOptions) -> some View {
        let values = formats
        let selected = session.codecPreference.selected
        heading("视频编码")
        SessionCard {
            SessionRow(title: "正在使用", symbol: "film", value: session.appliedCodec.displayName)
            SessionDivider()
            SessionRadioRow(title: "自动", selected: selected == .automatic) { select(.automatic) }
                .disabled(!session.mayChangeCodec)
            ForEach(values, id: \.rawValue) { codec in
                SessionDivider()
                SessionRadioRow(title: "\(codec.displayName) · \(limits.maximum.framesPerSecond) fps · \(limits.maximum.bitrateLabel)",
                                selected: selected == .explicit(codec)) {
                    select(.explicit(codec))
                }.disabled(!session.mayChangeCodec)
            }
            if session.appliedCodec == .hevc && limits.trueColor {
                SessionDivider()
                SessionSwitchRow(title: "HEVC 4:4:4 真彩", value: Binding(
                    get: { session.appliedChroma == .yuv444 },
                    set: { choose(chroma: $0 ? .yuv444 : .yuv420) }
                )).disabled(!session.mayChangeCodec)
            }
        }
        if session.tuning?.pending != nil {
            Label(QuietDeskText.text("正在等待远端确认画质。"), systemImage: "clock").font(.caption)
        } else if session.codecPreference.declined {
            Text(QuietDeskText.text("编码切换未生效，请以当前画面为准。")).font(.caption).foregroundStyle(.orange)
        }
    }

    private func resolution(_ limits: MobileVideoOptions) -> some View {
        SessionCard {
            DisclosureGroup(isExpanded: $expanded) {
                ForEach(limits.edges, id: \.self) { edge in
                    SessionDivider()
                    SessionRadioRow(title: edge == StreamSettings.nativeLongestEdge ? "原分辨率" : "\(edge) px",
                                    selected: active.longestEdge == edge) { choose(edge: edge) }
                }
            } label: {
                HStack {
                    Text(QuietDeskText.text("画面最长边（像素）"))
                    Spacer()
                    Text(QuietDeskText.text(active.longestEdge == StreamSettings.nativeLongestEdge ? "原分辨率" : "\(active.longestEdge)"))
                        .foregroundStyle(MobilePalette.Session.secondary)
                }.font(.subheadline)
            }
            .padding(14).disabled(!available)
        }
    }

    private func select(_ mode: MobileCodecPreference.Mode) {
        do { try session.chooseCodec(mode) }
        catch { onMessage(error.localizedDescription) }
    }

    private func choose(edge: Int? = nil, fps: Int? = nil, mbps: Int? = nil,
                        chroma: VideoChromaSubsampling? = nil, presetID: String? = nil) {
        var current = session.desiredSettings
        if let edge { current.longestEdge = edge }
        if let fps { current.framesPerSecond = fps }
        if let mbps { current.megabits = mbps; current.relayVideoKbpsV1 = nil }
        do { try session.chooseQuality(settings: current, chroma: chroma, presetID: presetID) }
        catch { onMessage(error.localizedDescription) }
    }
}
#endif
