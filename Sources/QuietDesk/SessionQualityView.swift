import QuietDeskCore
import SwiftUI

enum SessionQualityPreset: String, CaseIterable, Equatable {
    case dataSaver
    case clearOffice
    case highRefresh
    case original
    case designGradient

    static let sharingPresets: [Self] = [.dataSaver, .clearOffice, .highRefresh, .original]

    var isScenario: Bool {
        self == .clearOffice || self == .highRefresh || self == .designGradient
    }

    var title: String {
        switch self {
        case .dataSaver: return "省流"
        case .clearOffice: return "清晰办公"
        case .highRefresh: return "高刷流畅"
        case .original: return "原画"
        case .designGradient: return "设计渐变"
        }
    }

    /// True-color HEVC 4:4:4 eliminates 2×2 chroma subsampling blur on fine colored UI text; motion-first
    /// or low-bandwidth presets keep 4:2:0 for lighter frame cost.
    var prefersTrueColor: Bool {
        switch self {
        case .clearOffice, .original: return true
        case .dataSaver, .highRefresh, .designGradient: return false
        }
    }

    func resolvedSettings(longestEdges: [Int], frameRates: [Int], bitRates: [Int]) -> StreamSettings {
        let edge: Int
        let fps: Int
        let mbps: Int
        switch self {
        case .dataSaver:
            edge = longestEdges.contains(1280) ? 1280 : (longestEdges.filter { $0 > 0 }.min() ?? 1280)
            fps = frameRates.contains(30) ? 30 : (frameRates.min() ?? 30)
            mbps = bitRates.filter { $0 <= 3 }.max() ?? (bitRates.min() ?? 3)
        case .clearOffice:
            edge = longestEdges.contains(2560) ? 2560 : (longestEdges.filter { $0 > 0 && $0 <= 2560 }.max() ?? 1920)
            fps = frameRates.contains(30) ? 30 : (frameRates.filter { $0 <= 30 }.max() ?? 30)
            mbps = bitRates.filter { $0 <= 12 }.max() ?? 8
        case .highRefresh:
            edge = longestEdges.contains(1920) ? 1920 : (longestEdges.filter { $0 > 0 && $0 <= 1920 }.max() ?? 1920)
            fps = frameRates.filter { $0 <= 120 }.max() ?? (frameRates.max() ?? 60)
            mbps = bitRates.filter { $0 <= 30 }.max() ?? (bitRates.max() ?? 12)
        case .designGradient:
            edge = longestEdges.last(where: { $0 <= 3840 }) ?? longestEdges.first ?? 1280
            fps = frameRates.last(where: { $0 <= 60 }) ?? frameRates.first ?? 30
            mbps = bitRates.last(where: { $0 <= 60 }) ?? bitRates.first ?? 3
        case .original:
            edge = longestEdges.contains(StreamSettings.nativeLongestEdge)
                ? StreamSettings.nativeLongestEdge
                : (longestEdges.max() ?? 1920)
            fps = frameRates.contains(60) ? 60 : (frameRates.filter { $0 <= 60 }.max() ?? 30)
            mbps = bitRates.filter { $0 <= 60 }.max() ?? (bitRates.max() ?? 30)
        }
        return StreamSettings(longestEdge: edge, framesPerSecond: fps, megabits: mbps)
    }

    static func matching(_ settings: StreamSettings,
                         longestEdges: [Int],
                         frameRates: [Int],
                         bitRates: [Int]) -> SessionQualityPreset? {
        sharingPresets.first {
            $0.resolvedSettings(longestEdges: longestEdges, frameRates: frameRates, bitRates: bitRates) == settings
        }
    }
}

struct SessionPresetPlan: Equatable {
    let settings: StreamSettings
    let codec: VideoCodec
    let chroma: VideoChromaSubsampling
    let acceptsMain10PQ: Bool
}

extension VideoTuningSession {
    mutating func applyPresetFormat(_ plan: SessionPresetPlan?) {
        if let plan { chooseCodec(plan.codec) }
        acceptMain10PQ(plan?.acceptsMain10PQ == true)
    }
}

struct SessionPresetCapabilities {
    let longestEdges: [Int]
    let frameRates: [Int]
    let bitRates: [Int]
    var hostLimit: StreamSettings? = nil
    var hevc = false
    var hevc444 = false
    var main10PQ = false

    func plan(for preset: SessionQualityPreset, ceiling: StreamSettings? = nil) -> SessionPresetPlan {
        let edges = longestEdges.filter { $0 <= min(hostLimit?.longestEdge ?? Int.max, ceiling?.longestEdge ?? Int.max) }
        let rates = frameRates.filter { $0 <= min(hostLimit?.framesPerSecond ?? Int.max, ceiling?.framesPerSecond ?? Int.max) }
        let bits = bitRates.filter { $0 <= min(hostLimit?.megabits ?? Int.max, ceiling?.megabits ?? Int.max) }
        let ideal = preset.resolvedSettings(longestEdges: StreamSettings.longestEdges,
                                            frameRates: StreamSettings.frameRates, bitRates: StreamSettings.bitRates)
        let motionEdge = (rates.last ?? 30) > 60 ? 2560 : ideal.longestEdge
        let edge = preset == .highRefresh ? motionEdge : ideal.longestEdge
        let settings = StreamSettings(longestEdge: edges.last { $0 <= edge } ?? 1280,
                                      framesPerSecond: rates.last { $0 <= ideal.framesPerSecond } ?? 10,
                                      megabits: bits.last { $0 <= ideal.megabits } ?? 1)
        let acceptsPQ = preset == .designGradient && hevc && main10PQ
        let chroma: VideoChromaSubsampling = hevc && hevc444
            && (preset.prefersTrueColor || (preset == .designGradient && !acceptsPQ)) ? .yuv444 : .yuv420
        return SessionPresetPlan(settings: settings, codec: hevc ? .hevc : .h264,
                                 chroma: chroma, acceptsMain10PQ: acceptsPQ)
    }
}

extension SessionDecodedColor {
    var label: String {
        switch self {
        case .sdr: return "SDR"
        case .pq: return "P3 · 10 位 PQ"
        case .toneMappedPQ: return "P3 · 10 位 PQ → SDR"
        }
    }
}

struct SessionQualityReceipt {
    let state: VideoStreamState
    let codec: VideoCodec?
    let chroma: VideoChromaSubsampling
    let color: SessionDecodedColor?
    let audioActive: Bool
    let audioAvailable: Bool
    let preset: SessionQualityPreset?
    let selected: StreamSettings
    let selectedPlan: SessionPresetPlan?
    let displayRefreshLimit: Int?
    let adjustment: String

    var video: String {
        let sampling = chroma == .yuv444 ? "4:4:4" : "4:2:0"
        let format = codec.map { "\($0.displayName) \(sampling)" } ?? "等待解码格式"
        return "\(state.width)×\(state.height) · \(format)" + (color.map { " · " + $0.label } ?? "")
    }

    var rate: String {
        let stream = "编码上限 \(state.settings.framesPerSecond) fps · 目标 \(state.settings.bitrateLabel)"
        return stream + (displayRefreshLimit.map { " · 本机屏幕上限 \($0) Hz" } ?? "")
    }

    var audio: String {
        if audioActive { return "音轨 · Opus 48 kHz 立体声" }
        return audioAvailable ? "音轨 · 未启用" : "音轨 · 此会话不支持"
    }

    var reductions: [String] {
        guard let preset else { return adjustment.isEmpty ? [] : [adjustment] }
        var reasons: [String] = []
        if preset == .highRefresh && state.settings.framesPerSecond < 120 {
            reasons.append("高刷目标 120 fps，当前上限 \(state.settings.framesPerSecond) fps")
        }
        if let codec, selectedPlan?.codec == .hevc, codec != .hevc {
            reasons.append("编码回退至 \(codec.displayName)")
        }
        if preset == .clearOffice, codec != nil, chroma != .yuv444 {
            reasons.append("当前使用 4:2:0 色度")
        }
        if preset == .designGradient, state.settings.longestEdge < 3840 || state.settings.framesPerSecond < 60 {
            reasons.append("当前编码上限低于 4K / 60 fps 目标")
        }
        if preset == .designGradient, let color, color != .pq {
            reasons.append(color == .toneMappedPQ ? "当前屏幕使用 SDR 色调映射" : "当前收到 SDR")
        }
        if state.settings.longestEdge < selected.longestEdge || state.settings.megabits < selected.megabits
            || (preset != .highRefresh && state.settings.framesPerSecond < selected.framesPerSecond) {
            reasons.append("当前参数低于所选上限")
        }
        if !adjustment.isEmpty { reasons.append(adjustment) }
        return reasons
    }
}

struct SessionQualityPresentation {
    enum Availability { case disconnected, unavailable, unsupported, ready }
    enum Update: Equatable {
        case idle
        case preparing(StreamSettings)
        case awaiting(StreamSettings, latest: StreamSettings?)
    }

    let availability: Availability
    let applied: VideoStreamState?
    let update: Update
    let message: String?

    init(connected: Bool, supportsLiveSettings: Bool, applied: VideoStreamState?, tuning: VideoTuningSession?, status: String, mayView: Bool = true) {
        availability = !connected ? .disconnected : !mayView ? .unavailable : supportsLiveSettings ? .ready : .unsupported
        self.applied = connected && mayView ? applied : nil
        guard availability == .ready else { update = .idle; message = nil; return }
        if let tuning, let pending = tuning.pending {
            update = .awaiting(pending.settings, latest: tuning.desired == pending.settings ? nil : tuning.desired)
        } else if let tuning,
                  tuning.desired != tuning.applied.settings
                  || tuning.desiredCodec != tuning.appliedCodec
                  || tuning.desiredChroma != tuning.appliedChroma || tuning.colorPreferenceChanged {
            update = .preparing(tuning.desired)
        } else { update = .idle }
        message = status.isEmpty || status.hasPrefix("当前生效：") || status.hasPrefix("已生效：") || status.hasPrefix("正在应用：") ? nil : status
    }
}

struct SessionQualityView: View {
    @Binding var settings: StreamSettings
    let presentation: SessionQualityPresentation
    let longestEdges: [Int]
    let frameRates: [Int]
    let bitRates: [Int]
    let supportsMediaTransport: Bool
    let supportsExtendedVideoSettings: Bool
    let supportsAdaptiveVideo: Bool
    var supportsTrueColor: Bool = false
    var trueColor: Binding<Bool>? = nil
    var appliedCodec: VideoCodec = .h264
    var appliedChroma: VideoChromaSubsampling = .yuv420
    var receipt: SessionQualityReceipt? = nil
    var presetSettings: ((SessionQualityPreset) -> StreamSettings)? = nil
    var onSelectPreset: ((SessionQualityPreset) -> Void)? = nil
    var sharpnessFirst: Binding<Bool>? = nil
    let localNetworkQuality: Bool
    let qualityHelp: String
    let compact: Bool
    @State private var showFineTuning = false
    @State private var showHelpPopover = false
    @State private var showReceipt = false

    private var activePresetTitle: String? {
        guard let state = presentation.applied else { return nil }
        return SessionQualityPreset.sharingPresets.first { preset in
            preset.resolvedSettings(longestEdges: longestEdges, frameRates: frameRates, bitRates: bitRates) == state.settings
                && (!supportsTrueColor || preset.prefersTrueColor == (appliedChroma == .yuv444))
        }?.title
    }

    var body: some View {
        VStack(alignment: .leading, spacing: compact ? 8 : 11) {
            HStack(spacing: 6) {
                Text(presentation.applied != nil ? "当前已生效" : "画质预设")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(DeskPalette.secondary)
                Button {
                    showHelpPopover.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DeskPalette.muted)
                }
                .buttonStyle(.plain)
                .help("查看画质调节与自适应说明")
                .popover(isPresented: $showHelpPopover, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: 7) {
                        Text("连接画质与自适应上限说明")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(DeskPalette.ink)
                        Text("手动选择确认后按连接记录保存，不修改共享端默认；自动降档不会覆盖已保存选择。")
                        Text("帧率为上限、码率为目标而非实测吞吐，实际受屏幕刷新率、硬件与网络限制；超过 60 fps 需两端更新。")
                        if !qualityHelp.isEmpty {
                            Text(qualityHelp)
                        }
                    }
                    .font(.caption)
                    .foregroundStyle(DeskPalette.secondary)
                    .padding(14)
                    .frame(width: 316, alignment: .leading)
                    .background(DeskPalette.cardBackground)
                }

                Spacer(minLength: 4)

                if let state = presentation.applied {
                    HStack(spacing: 6) {
                        Text(compact ? state.settings.summary : activePresetTitle ?? state.settings.summary)
                            .fontWeight(.semibold)
                            .foregroundStyle(DeskPalette.emerald)
                        Circle()
                            .fill(DeskPalette.emerald)
                            .frame(width: 6, height: 6)
                            .accessibilityHidden(true)
                    }
                    .font(.system(size: 12))
                    .help("\(state.settings.summary) · \(state.width)×\(state.height) · \(appliedCodec == .hevc ? (appliedChroma == .yuv444 ? "HEVC 4:4:4" : "HEVC 4:2:0") : appliedCodec.displayName)")
                }
                if compact, receipt != nil {
                    Button {
                        showReceipt.toggle()
                    } label: {
                        Image(systemName: showReceipt ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(DeskPalette.secondary)
                            .frame(width: 24, height: 24)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(QuietDeskText.text(showReceipt ? "收起画质详情" : "展开画质详情"))
                    .help(QuietDeskText.text(showReceipt ? "收起画质详情" : "展开画质详情"))
                }
            }

            if let receipt, !compact || showReceipt {
                VStack(alignment: .leading, spacing: 3) {
                    Text(receipt.video)
                    Text(receipt.rate)
                    Text(receipt.audio)
                    ForEach(receipt.reductions, id: \.self) { reduction in
                        Text(reduction).foregroundStyle(DeskPalette.amber)
                    }
                }
                .font(.caption)
                .foregroundStyle(DeskPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }

            let presetLayout = compact ? AnyLayout(HStackLayout(spacing: 2)) : AnyLayout(VStackLayout(spacing: 2))
            presetLayout {
                ForEach(SessionQualityPreset.allCases, id: \.self) { preset in
                    let resolved = presetSettings?(preset)
                        ?? preset.resolvedSettings(longestEdges: longestEdges, frameRates: frameRates, bitRates: bitRates)
                    let isSelected = receipt?.preset.map { $0 == preset }
                        ?? (preset != .designGradient && settings == resolved
                            && (!supportsTrueColor || (trueColor?.wrappedValue ?? false) == preset.prefersTrueColor))
                    Button {
                        if let onSelectPreset {
                            onSelectPreset(preset)
                        } else {
                            settings = resolved
                            if supportsTrueColor { trueColor?.wrappedValue = preset.prefersTrueColor }
                        }
                    } label: {
                        HStack {
                            Text(QuietDeskText.text(preset.title))
                                .font(.system(size: 12.5, weight: isSelected ? .semibold : .regular))
                                .foregroundStyle(compact && isSelected ? DeskPalette.accent : DeskPalette.ink)
                                .lineLimit(compact ? 1 : nil)
                                .fixedSize(horizontal: compact, vertical: false)
                            if !compact { Spacer(minLength: 6) }
                            if isSelected && !compact {
                                Image(systemName: "checkmark")
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(DeskPalette.accent)
                                    .accessibilityHidden(true)
                            }
                        }
                        .padding(.horizontal, compact ? 5 : 10)
                        .frame(maxWidth: .infinity, minHeight: 28)
                        .background(
                            isSelected ? DeskPalette.accent.opacity(0.11) : Color.clear,
                            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                    .help("\(QuietDeskText.text(preset.title))：\(resolved.summary)\(supportsTrueColor && preset.prefersTrueColor ? " · 4:4:4 真彩" : "")")
                }
            }
            .padding(compact ? 3 : 0)
            .background(compact ? DeskPalette.subtleFill : .clear, in: RoundedRectangle(cornerRadius: 9))
            .disabled(presentation.availability != .ready)
            .opacity(presentation.availability == .ready ? 1 : 0.56)

            if compact {
                Divider()
                Button {
                    withAnimation(.snappy(duration: 0.16)) {
                        showFineTuning.toggle()
                    }
                } label: {
                    HStack {
                        Text("高级设置")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(DeskPalette.ink)
                        Spacer()
                        Text(settings.summary)
                            .font(.system(size: 11.5))
                            .foregroundStyle(DeskPalette.muted)
                            .monospacedDigit()
                        Image(systemName: showFineTuning ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(DeskPalette.muted)
                    }
                    .padding(.vertical, 4)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                if showFineTuning {
                    parameterGrid
                        .padding(.top, 4)
                }
            } else {
                Divider()
                parameterGrid
            }

            switch presentation.availability {
            case .disconnected:
                Text("连接建立后可即时调整画质，无需重启共享。")
                    .font(.caption)
                    .foregroundStyle(DeskPalette.secondary)
            case .unavailable:
                Text("观看权限已撤销")
                    .font(.caption)
                    .foregroundStyle(DeskPalette.amber)
            case .unsupported:
                Label("共享端版本较旧，不支持会话中动态调画质；保留当前状态。", systemImage: "exclamationmark.circle")
                    .font(.caption)
                    .foregroundStyle(DeskPalette.amber)
            case .ready:
                updateStatus
                if let message = presentation.message {
                    Label {
                        Text(message).textSelection(.enabled)
                    } icon: { Image(systemName: "exclamationmark.triangle.fill") }
                    .font(.caption)
                    .foregroundStyle(DeskPalette.coral)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineLimit(compact ? 3 : nil)
                    .help(message)
                }
            }
        }
        .font(.system(size: compact ? 12 : 12.5))
        .help(qualityHelp)
    }

    private var parameterGrid: some View {
        VStack(alignment: .leading, spacing: compact ? 7 : 9) {
            parameterRow("最长边") {
                Picker("最长边", selection: $settings.longestEdge) {
                    ForEach(longestEdges, id: \.self) { Text(StreamSettings.resolutionLabel($0)).tag($0) }
                }
                .labelsHidden()
                .frame(width: 152)
            }
            parameterRow("帧率上限") {
                Picker("帧率上限", selection: $settings.framesPerSecond) {
                    ForEach(frameRates, id: \.self) { Text("\($0) fps").tag($0) }
                }
                .labelsHidden()
                .frame(width: 152)
            }
            parameterRow("目标码率") {
                Picker("目标码率", selection: $settings.megabits) {
                    ForEach(bitRates, id: \.self) { Text("\($0) Mbps").tag($0) }
                }
                .labelsHidden()
                .frame(width: 152)
            }
            if supportsTrueColor, let trueColor {
                HStack {
                    Text("真彩格式")
                        .foregroundStyle(DeskPalette.secondary)
                    Spacer()
                    Text("4:4:4")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(DeskPalette.muted)
                    Toggle("4:4:4 真彩模式", isOn: trueColor)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
            }
            if let sharpnessFirst {
                HStack {
                    Text("清晰优先")
                        .foregroundStyle(DeskPalette.secondary)
                    Spacer()
                    Text("先降帧率")
                        .font(.system(size: 11.5))
                        .foregroundStyle(DeskPalette.muted)
                    Toggle("清晰优先", isOn: sharpnessFirst)
                        .labelsHidden()
                        .toggleStyle(.switch)
                        .controlSize(.small)
                }
                .help("两端编解码跟不上时，先把帧率降到 30 fps 并保持画面尺寸；关闭时保持 60 fps，先改用 4:2:0 再缩小画面。对所有连接生效，局域网不因编解码降档。")
            }
        }
        .pickerStyle(.menu)
        .controlSize(.small)
        .disabled(presentation.availability != .ready)
    }

    private func parameterRow<Control: View>(_ label: String, @ViewBuilder control: () -> Control) -> some View {
        HStack {
            Text(label)
                .foregroundStyle(DeskPalette.secondary)
            Spacer(minLength: 8)
            control()
        }
    }

    @ViewBuilder private var updateStatus: some View {
        switch presentation.update {
        case .idle:
            EmptyView()
        case .preparing(let desired):
            progress("准备参数：请求 \(desired.summary)")
        case .awaiting(let requested, let latest):
            progress("等待远端生效：\(requested.summary)")
            if let latest {
                Text("最新待合并：\(latest.summary)")
                    .font(.caption)
                    .foregroundStyle(DeskPalette.secondary)
                    .monospacedDigit()
            }
        }
    }

    private func progress(_ title: String) -> some View {
        HStack(spacing: 6) {
            ProgressView().controlSize(.mini)
            Text(title)
                .font(.caption)
                .foregroundStyle(DeskPalette.secondary)
                .monospacedDigit()
        }
    }
}
