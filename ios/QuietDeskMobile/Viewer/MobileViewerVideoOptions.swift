import Foundation
import QuietDeskCore
#if os(iOS)
import UIKit
#endif

/// Session-only choices. The host, local decoder and display must all support the selection.
struct MobileVideoOptions: Equatable {
    let formats: [VideoCodec]
    let trueColor: Bool
    let edges: [Int]
    let rates: [Int]
    let bitrates: [Int]
    let maximum: StreamSettings

    @MainActor static func probe(_ hello: Hello) -> Self {
        #if os(iOS)
        let display = UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }
            .first { $0.activationState == .foregroundActive }?.screen.maximumFramesPerSecond ?? 60
        #else
        let display = 120
        #endif
        return Self(hello, display: display, hevc: hello.hevcVideoV1 == true && VideoDecoder.hardwareHEVCAvailable,
                    av1: hello.av1VideoV1 == true && VideoDecoder.hardwareAV1Available,
                    fullChroma: hello.hevc444VideoV1 == true && VideoDecoder.hardwareHEVC444Available)
    }

    init(_ hello: Hello, display: Int, hevc: Bool, av1: Bool, fullChroma: Bool) {
        let live = hello.liveSettings == true
        var formats: [VideoCodec] = [.h264]
        if live && hello.hevcVideoV1 == true && hevc { formats.append(.hevc) }
        if live && hello.av1VideoV1 == true && av1 { formats.append(.av1) }
        self.formats = formats
        trueColor = formats.contains(.hevc) && hello.hevc444VideoV1 == true && fullChroma
        let extended = live && hello.extendedVideoSettings == true
        let refresh = extended && hello.highRefreshVideoSettings == true
        let fast = refresh && hello.higherFrameRateVideoV1 == true
        let limit = hello.maximumVideoSettings
        let maxRate = min(fast ? 120 : refresh ? 60 : 30, display >= 10 ? display : 60, limit?.framesPerSecond ?? 120)
        let maxEdge = min(extended ? StreamSettings.nativeLongestEdge : 3840, limit?.longestEdge ?? StreamSettings.nativeLongestEdge)
        let maxMbps = min(refresh ? 100 : extended ? 30 : 12, limit?.megabits ?? 100)
        edges = StreamSettings.longestEdges.filter { $0 <= maxEdge }
        rates = StreamSettings.frameRates.filter { $0 <= maxRate }
        bitrates = (extended ? StreamSettings.adaptiveBitRates : StreamSettings.legacyBitRates).filter { $0 <= maxMbps }
        var ceiling = StreamSettings(longestEdge: edges.last ?? 1280, framesPerSecond: rates.last ?? 10, megabits: bitrates.last ?? 1)
        if hello.subMegabitVideoV1 == true { ceiling.relayVideoKbpsV1 = limit?.relayVideoKbpsV1 }
        maximum = ceiling
    }

    func menuRates(current: Int) -> [Int] {
        rates.filter { [15, 30, 60, 120, maximum.framesPerSecond, current].contains($0) }
    }

    func bounded(_ settings: StreamSettings) -> StreamSettings {
        var value = settings
        value.longestEdge = edges.last(where: { $0 <= settings.longestEdge }) ?? 1280
        value.framesPerSecond = rates.last(where: { $0 <= settings.framesPerSecond }) ?? 10
        value.megabits = bitrates.last(where: { $0 <= settings.megabits }) ?? 1
        if let cap = maximum.relayVideoKbpsV1 { value.relayVideoKbpsV1 = min(value.videoKbps, cap) }
        return value
    }

    func accepts(_ result: StreamSettingsResult, for request: StreamSettingsRequest,
                 previous: VideoTuningSession) -> Bool {
        let codec = result.codec ?? .h264
        let chroma = result.chromaSubsampling ?? .yuv420
        if result.error != nil && codec == previous.appliedCodec && chroma == previous.appliedChroma &&
            result.state.settings == previous.applied.settings && result.state.width == previous.applied.width &&
            result.state.height == previous.applied.height { return true }
        guard formats.contains(codec), codec == .h264 || codec == request.codec,
              chroma == .yuv420 || (trueColor && codec == .hevc && request.chromaSubsampling == .yuv444) else { return false }
        let actual = result.state.settings
        return bounded(actual) == actual && (result.error != nil ||
            (actual.longestEdge <= request.settings.longestEdge &&
             actual.framesPerSecond <= request.settings.framesPerSecond && actual.videoKbps <= request.settings.videoKbps))
    }
}

/// Automatic and explicit choices have distinct confirmation semantics even when they use the same codec.
struct MobileCodecPreference: Equatable {
    enum Mode: Equatable { case automatic, explicit(VideoCodec) }
    private(set) var selected: Mode = .automatic
    private(set) var requested: Mode?
    private(set) var av1Unavailable = false
    private(set) var declined = false

    func choices(_ options: MobileVideoOptions, warm: Bool) -> [VideoCodec] {
        options.formats.filter { $0 != .av1 || (!warm && !av1Unavailable) }
    }

    func automatic(_ options: MobileVideoOptions, warm: Bool, chroma: VideoChromaSubsampling?) -> VideoCodec {
        if options.trueColor && chroma == .yuv444 { return .hevc }
        return choices(options, warm: warm).last ?? .h264
    }

    mutating func begin(_ mode: Mode) {
        requested = mode
        declined = false
    }

    mutating func finish(_ applied: VideoCodec, success: Bool) {
        guard let requested else {
            if case .explicit(let selected) = selected, selected != applied {
                self.selected = .automatic
                declined = true
            }
            return
        }
        self.requested = nil
        let accepted = success && (requested == .automatic || requested == .explicit(applied))
        if accepted { selected = requested }
        else if selected != .explicit(applied) { selected = .automatic }
        declined = !accepted
    }

    mutating func rejectAV1() {
        av1Unavailable = true
        requested = nil
        selected = .automatic
        declined = true
    }
}
