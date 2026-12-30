import Foundation
import QuietDeskCore

struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func check(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw CheckFailure(message) }
}

func rejects(_ message: String, _ body: () throws -> Void) throws {
    do { try body() } catch { return }
    throw CheckFailure(message)
}

func wait(_ semaphore: DispatchSemaphore, seconds: Double = 10, _ message: String) throws {
    try check(semaphore.wait(timeout: .now() + seconds) == .success, message)
}

final class Box<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func read() -> Value { lock.withLock { value } }
    func set(_ value: Value) { lock.withLock { self.value = value } }
}

private var successes = 0, failures = 0
func run(_ name: String, _ body: () throws -> Void) {
    do { try body(); successes += 1; print("PASS \(name)") }
    catch { failures += 1; print("FAIL \(name): \(error)") }
}

@main
private struct SessionQualityChecks {
    static func main() {
        print("Quality checks use synthetic states, JSON and generated video frames; no connections, capture, credentials, clipboard or permission changes.")
        let initial = VideoStreamState(settings: .init(), width: 1920, height: 1080)
        let low = StreamSettings(longestEdge: 1280, framesPerSecond: 10, megabits: 1)
        let high = StreamSettings.highest
        func presentation(_ tuning: VideoTuningSession?, applied: VideoStreamState? = initial, status: String = "") -> SessionQualityPresentation {
            SessionQualityPresentation(connected: true, supportsLiveSettings: true, applied: applied, tuning: tuning, status: status)
        }

        run("Disconnected quality never presents a stale applied state, request or error") {
            var tuning = try VideoTuningSession(applied: initial, preferred: high)
            _ = tuning.nextRequest()
            let value = SessionQualityPresentation(connected: false, supportsLiveSettings: true, applied: initial,
                                                   tuning: tuning, status: "调整失败：旧连接")
            try check(value.availability == .disconnected && value.applied == nil && value.update == .idle && value.message == nil,
                      "Disconnected quality showed the previous connection's state")
        }
        run("Older hosts show their actual quality without suggesting live adjustment is available") {
            let value = SessionQualityPresentation(connected: true, supportsLiveSettings: false, applied: initial,
                                                   tuning: nil, status: "主机需更新到 0.4.0 才能动态调整画质")
            try check(value.availability == .unsupported && value.applied == initial && value.update == .idle && value.message == nil,
                      "An older host lost its actual state or appeared adjustable")
        }
        run("Missing stream state is not fabricated from defaults or a status string") {
            let value = presentation(nil, applied: nil, status: "已生效：\(high.summary)")
            try check(value.applied == nil && value.update == .idle && value.message == nil, "A status string fabricated applied quality")
        }
        run("A debounced choice remains preparing until a real request exists") {
            var tuning = try VideoTuningSession(applied: initial)
            try tuning.choose(high)
            let value = presentation(tuning, status: "当前生效：\(initial.settings.summary)")
            try check(value.update == .preparing(high) && value.applied == initial && tuning.pending == nil,
                      "A local choice was presented as a sent request or applied state")
        }
        run("Sent requests, coalesced latest choices and actual settings stay distinct") {
            var tuning = try VideoTuningSession(applied: initial, preferred: low)
            let first = tuning.nextRequest()!
            try check(presentation(tuning).update == .awaiting(low, latest: nil), "Sent request not shown")
            try tuning.choose(high)
            let value = presentation(tuning, status: "正在应用：\(low.summary)")
            try check(value.update == .awaiting(low, latest: high) && value.applied == initial && value.message == nil,
                      "Latest choice replaced the in-flight request or applied state")
            try check(tuning.pending?.id == first.id && tuning.desired == high && tuning.applied == initial,
                      "Presentation mutated the quality transaction")
            try tuning.choose(initial.settings)
            try check(presentation(tuning).update == .awaiting(low, latest: initial.settings),
                      "Choosing the current value hid the queued correction")
        }
        run("Matched replies update actual quality without claiming the newer choice has applied") {
            var tuning = try VideoTuningSession(applied: initial, preferred: low)
            let first = tuning.nextRequest()!
            try tuning.choose(high)
            let actual = VideoStreamState(settings: low, width: 1280, height: 720)
            _ = try tuning.receive(StreamSettingsResult(id: first.id, state: actual))
            let value = presentation(tuning, applied: actual, status: "已生效：\(low.summary)")
            try check(value.applied == actual && value.update == .preparing(high) && value.message == nil,
                      "An earlier reply appeared to confirm the newer choice")
        }
        run("Codec-only updates also wait for a real acknowledgement") {
            var tuning = try VideoTuningSession(applied: initial)
            tuning.chooseCodec(.hevc)
            try check(presentation(tuning).update == .preparing(initial.settings), "Codec preparation appeared idle")
            let request = tuning.nextRequest()!
            try check(presentation(tuning).update == .awaiting(initial.settings, latest: nil), "Codec request appeared applied")
            _ = try tuning.receive(StreamSettingsResult(id: request.id, state: initial, codec: .hevc))
            try check(presentation(tuning).update == .idle, "Confirmed codec stayed pending")
        }
        run("Rejected requests keep the actual state and the full failure message") {
            var tuning = try VideoTuningSession(applied: initial, preferred: high)
            let request = tuning.nextRequest()!
            _ = try tuning.receive(StreamSettingsResult(id: request.id, state: initial, error: "合成编码失败"))
            let value = presentation(tuning, status: "调整失败：合成编码失败")
            try check(value.update == .idle && value.applied == initial && value.message == "调整失败：合成编码失败",
                      "A rejection was hidden or presented as applied")
        }
        run("Presentation retains a supplied save failure alongside preparing state") {
            var tuning = try VideoTuningSession(applied: initial)
            let status = "画质已生效，但保存记录失败：合成写入失败"
            try check(presentation(tuning, status: status).message == status, "Applied quality hid a save failure")
            try tuning.choose(high)
            try check(presentation(tuning, status: status).message == status, "Preparing another setting hid a save failure")
        }
        run("Automatic reductions can be settled below the selected ceiling without changing the preference") {
            var policy = ViewerQualityPolicy(preferred: high)
            _ = policy.settingsForConnection(hostDefault: initial.settings, supportsExtended: true, supportsHighRefresh: true)
            let actual = VideoStreamState(settings: low, width: 1280, height: 720)
            let tuning = try VideoTuningSession(applied: actual)
            try check(!policy.confirm(low, maySave: false) && policy.preferred == high, "Automatic reduction replaced saved choice")
            let value = presentation(tuning, applied: actual, status: "已生效：\(low.summary)")
            try check(value.update == .idle && value.applied == actual && value.message == nil,
                      "A lower settled automatic setting was mistaken for a pending manual choice")
            try check(policy.settingsForConnection(hostDefault: low, supportsExtended: true, supportsHighRefresh: true) == high,
                      "Reconnect did not restore the selected ceiling")
        }
        run("Protocol success strings never claim a durable save or measured throughput") {
            for status in ["", "当前生效：\(high.summary)", "正在应用：\(high.summary)", "已生效：\(high.summary)"] {
                let value = presentation(try VideoTuningSession(applied: initial), status: status)
                try check(value.applied == initial && value.update == .idle && value.message == nil,
                          "Status text changed actual quality or implied a separate success state")
            }
            let status = "超过 60 fps 的档位需两端更新后使用"
            try check(presentation(nil, status: status).message == status, "Compatibility error was discarded")
        }
        run("Scenario quality presets resolve within peer capabilities and match selected settings") {
            let modernEdges = StreamSettings.longestEdges
            let modernFPS = StreamSettings.frameRates
            let modernBits = StreamSettings.bitRates
            let saver = SessionQualityPreset.dataSaver.resolvedSettings(longestEdges: modernEdges, frameRates: modernFPS, bitRates: modernBits)
            let office = SessionQualityPreset.clearOffice.resolvedSettings(longestEdges: modernEdges, frameRates: modernFPS, bitRates: modernBits)
            let highRefresh = SessionQualityPreset.highRefresh.resolvedSettings(longestEdges: modernEdges, frameRates: modernFPS, bitRates: modernBits)
            let original = SessionQualityPreset.original.resolvedSettings(longestEdges: modernEdges, frameRates: modernFPS, bitRates: modernBits)
            try check(saver == StreamSettings(longestEdge: 1280, framesPerSecond: 30, megabits: 3), "Unexpected dataSaver preset: \(saver)")
            try check(office == StreamSettings(longestEdge: 2560, framesPerSecond: 30, megabits: 12), "Unexpected clearOffice preset: \(office)")
            try check(highRefresh == StreamSettings(longestEdge: 1920, framesPerSecond: 120, megabits: 30), "Unexpected highRefresh preset: \(highRefresh)")
            try check(original == StreamSettings(longestEdge: StreamSettings.nativeLongestEdge, framesPerSecond: 60, megabits: 60),
                      "Unexpected original preset: \(original)")
            try check(SessionQualityPreset.matching(highRefresh, longestEdges: modernEdges, frameRates: modernFPS, bitRates: modernBits) == .highRefresh,
                      "Preset matching failed for highRefresh")

            let legacyEdges = StreamSettings.legacyLongestEdges
            let legacyFPS = StreamSettings.legacyFrameRates
            let legacyBits = StreamSettings.legacyBitRates
            for preset in SessionQualityPreset.allCases {
                let resolved = preset.resolvedSettings(longestEdges: legacyEdges, frameRates: legacyFPS, bitRates: legacyBits)
                try resolved.validateControlValues()
                try check(legacyEdges.contains(resolved.longestEdge) && legacyFPS.contains(resolved.framesPerSecond) && legacyBits.contains(resolved.megabits),
                          "Preset \(preset) exceeded legacy capabilities: \(resolved)")
            }
            try check(SessionQualityPreset.clearOffice.prefersTrueColor && SessionQualityPreset.original.prefersTrueColor,
                      "Office and Original presets should prefer 4:4:4 true color when available")
            try check(!SessionQualityPreset.dataSaver.prefersTrueColor && !SessionQualityPreset.highRefresh.prefersTrueColor,
                      "Data-saver and High-refresh presets should keep 4:2:0")
        }
        run("Scenario plans choose probed formats and obey lower host and saved ceilings") {
            var caps = SessionPresetCapabilities(longestEdges: StreamSettings.longestEdges,
                frameRates: StreamSettings.frameRates, bitRates: StreamSettings.bitRates,
                hevc: true, hevc444: true, main10PQ: true)
            let office = caps.plan(for: .clearOffice)
            let motion = caps.plan(for: .highRefresh)
            let design = caps.plan(for: .designGradient)
            try check(office.chroma == .yuv444 && !office.acceptsMain10PQ, "Office lost fine chroma")
            try check(motion.settings == .init(longestEdge: 2560, framesPerSecond: 120, megabits: 30)
                && motion.chroma == .yuv420 && !motion.acceptsMain10PQ, "Motion exceeded its format or timing budget")
            try check(design.settings.longestEdge == 3840 && design.acceptsMain10PQ && design.chroma == .yuv420,
                      "The gradient profile did not request the negotiated PQ path")
            caps.hostLimit = .init(longestEdge: 1920, framesPerSecond: 60, megabits: 12)
            caps.hevc = false
            let fallback = caps.plan(for: .designGradient)
            try check(fallback.settings == caps.hostLimit && fallback.codec == .h264 && fallback.chroma == .yuv420
                && !fallback.acceptsMain10PQ, "A low-end peer inherited advanced format flags")
            caps.hostLimit = nil
            let saved = StreamSettings(longestEdge: 1280, framesPerSecond: 30, megabits: 3)
            try check(caps.plan(for: .designGradient, ceiling: saved).settings == saved,
                      "A reconnect exceeded the saved ceiling")
            try check(caps.plan(for: .highRefresh).settings == motion.settings,
                      "The independent high refresh choice inherited another window's ceiling")
        }
        run("Voluntary downgrade and hostile upward acknowledgements preserve the preset ceiling") {
            let target = StreamSettings(longestEdge: 2560, framesPerSecond: 120, megabits: 30)
            var tuning = try VideoTuningSession(applied: initial, preferred: target)
            tuning.chooseCodec(.hevc)
            let request = tuning.nextRequest()!
            try rejects("A successful acknowledgement exceeded the target") {
                let inflated = VideoStreamState(settings: .init(longestEdge: 2560, framesPerSecond: 144, megabits: 30),
                                                width: 2560, height: 1440)
                _ = try tuning.completeRequest(.init(id: request.id, state: inflated, codec: .hevc), enforceRequestedCeiling: true)
            }
            let lower = VideoStreamState(settings: .init(longestEdge: 1920, framesPerSecond: 60, megabits: 12),
                                         width: 1920, height: 1080)
            _ = try tuning.completeRequest(.init(id: request.id, state: lower, codec: .h264), enforceRequestedCeiling: true)
            try check(tuning.applied == lower && tuning.appliedCodec == .h264 && tuning.nextRequest() == nil,
                      "The lower reply was lost or the unavailable format was requested again")
        }
        run("Mac viewer sends PQ only for a selected Design Gradient preset") {
            let caps = SessionPresetCapabilities(longestEdges: StreamSettings.longestEdges,
                frameRates: StreamSettings.frameRates, bitRates: StreamSettings.bitRates,
                hevc: true, hevc444: false, main10PQ: true)
            var tuning = try VideoTuningSession(applied: initial)
            tuning.chooseCodec(.hevc)
            tuning.applyPresetFormat(nil)
            guard let startup = tuning.initialConfirmationRequest() else { throw CheckFailure("Missing initial request") }
            try check(startup.codec == .hevc && startup.main10DecodeColorV1 == nil,
                      "Startup requested PQ for a Mac with no selected preset")
            _ = try tuning.receive(.init(id: startup.id, state: initial, codec: .hevc))
            tuning.applyPresetFormat(caps.plan(for: .designGradient))
            guard let design = tuning.nextRequest() else { throw CheckFailure("Missing Design Gradient request") }
            try check(design.main10DecodeColorV1 == .main10PQ, "An explicit gradient selection lost HDR")
            _ = try tuning.receive(.init(id: design.id, state: initial, codec: .hevc))
            tuning.applyPresetFormat(nil)
            guard let original = tuning.nextRequest() else { throw CheckFailure("Missing SDR format request") }
            try check(original.codec == .hevc && original.main10DecodeColorV1 == nil,
                      "Original inherited HDR on a Mac without HEVC 4:4:4")
        }
        run("Receipt distinguishes tone mapping, missing format, stereo and revoked view") {
            var tuning = try VideoTuningSession(applied: initial)
            tuning.chooseCodec(.hevc)
            tuning.acceptMain10PQ(true)
            let request = tuning.nextRequest()!
            let other = try VideoTuningSession(applied: initial)
            try check(other.pending == nil && !other.acceptsMain10PQ, "A second session inherited the format request")
            let hidden = SessionQualityPresentation(connected: true, supportsLiveSettings: true, applied: initial,
                                                    tuning: tuning, status: "synthetic", mayView: false)
            try check(hidden.availability == .unavailable && hidden.applied == nil && hidden.update == .idle,
                      "Revoked view exposed a stale receipt or request")
            _ = try tuning.receive(.init(id: request.id, state: initial, codec: .hevc))
            tuning.acceptMain10PQ(false)
            try check(presentation(tuning).update == .preparing(initial.settings),
                      "A color-only reduction was reported as already applied")
            let receipt = SessionQualityReceipt(state: initial, codec: .hevc, chroma: .yuv420,
                color: .toneMappedPQ, audioActive: true, audioAvailable: true, preset: .designGradient,
                selected: high, selectedPlan: nil, displayRefreshLimit: 60, adjustment: "")
            try check(receipt.video.contains("PQ → SDR") && receipt.audio.contains("立体声")
                && receipt.rate.contains("编码上限") && receipt.rate.contains("60 Hz")
                && receipt.reductions.contains("当前屏幕使用 SDR 色调映射"),
                "The receipt misstated observed transport or presented color")
            let startup = SessionQualityReceipt(state: initial, codec: nil, chroma: .yuv420,
                color: nil, audioActive: false, audioAvailable: true, preset: nil,
                selected: high, selectedPlan: nil, displayRefreshLimit: nil, adjustment: "")
            try check(startup.video.contains("等待解码格式") && startup.audio.contains("未启用"),
                      "Startup claimed an observed format or audio track")
        }
        run("Existing host hello and connection records survive optional preset fields") {
            let legacy = Hello(name: "fixture", width: 1920, height: 1080, settings: initial.settings, canControl: false)
            let modern = Hello(name: "fixture", width: 1920, height: 1080, settings: initial.settings, canControl: false,
                               maximumVideoSettings: low)
            let encoder = JSONEncoder()
            let decoder = JSONDecoder()
            let legacyDecoded = try decoder.decode(Hello.self, from: encoder.encode(legacy))
            let modernDecoded = try decoder.decode(Hello.self, from: encoder.encode(modern))
            try modernDecoded.validate()
            try check(legacyDecoded.maximumVideoSettings == nil && modernDecoded.maximumVideoSettings == low,
                      "The Windows capability limit was lost or fabricated for older hosts")
            var record = ConnectionRecord(address: "192.0.2.1", port: 55055, name: "fixture", videoSettings: high)
            let older = try decoder.decode(ConnectionRecord.self, from: encoder.encode(record))
            record.videoPresetID = SessionQualityPreset.designGradient.rawValue
            let restored = try decoder.decode(ConnectionRecord.self, from: encoder.encode(record))
            try check(older.videoPresetID == nil && restored.videoPresetID == record.videoPresetID && restored.videoSettings == high,
                      "A legacy record or saved preset ceiling failed its round trip")
        }
        run("Chroma-only 4:4:4 updates wait for host acknowledgement before showing idle") {
            var tuning = try VideoTuningSession(applied: initial)
            tuning.chooseCodec(.hevc)
            let codecReq = tuning.nextRequest()!
            _ = try tuning.receive(StreamSettingsResult(id: codecReq.id, state: initial, codec: .hevc))
            try check(presentation(tuning).update == .idle, "Confirmed HEVC 4:2:0 was not idle")
            tuning.chooseChromaSubsampling(.yuv444)
            try check(presentation(tuning).update == .preparing(initial.settings),
                      "Debounced 4:4:4 toggle appeared idle before sending request")
            let chromaReq = tuning.nextRequest()!
            try check(presentation(tuning).update == .awaiting(initial.settings, latest: nil),
                      "In-flight 4:4:4 request appeared idle before acknowledgement")
            _ = try tuning.receive(StreamSettingsResult(id: chromaReq.id, state: initial, codec: .hevc, chromaSubsampling: .yuv444))
            try check(presentation(tuning, status: "已生效：\(initial.settings.summary) · HEVC 4:4:4").update == .idle,
                      "Confirmed 4:4:4 stream stayed pending")
            try check(presentation(tuning, status: "已生效：\(initial.settings.summary) · HEVC 4:4:4").message == nil,
                      "Status with HEVC 4:4:4 suffix leaked as an error message")
        }

        runLiveSettingsChecks()
        runRemoteAudioChecks()
        print("\(successes) passed, \(failures) failed")
        if failures != 0 { exit(1) }
    }
}
