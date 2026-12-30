import Foundation
import QuietDeskCore

/// A loopback bridge is local even when its far end crosses the Internet.
/// Keep the user's intended ceiling separate from the running encoder settings.
struct MobileRelayQuality {
    var policy: MediaQualityPolicy
    private let fractional: Bool
    private(set) var bypassesRelay = false

    static func preference(hello: Hello, saved: StreamSettings?, localPeer: Bool,
                           relay: Bool, proxy: Bool) -> StreamSettings {
        if let saved { return saved }
        if hello.automaticDefaultQualityV1 == true && localPeer && !relay && !proxy {
            return .automaticLocalDefault
        }
        if hello.higherFrameRateVideoV1 == true, let fast = hello.preferredHigherFrameRateSettings { return fast }
        return hello.preferredHighRefreshSettings ?? hello.preferredSettings ?? hello.settings
    }

    init?(hello: Hello, preferred: StreamSettings, relay: Bool, ticketKbps: Int?, now: TimeInterval) throws {
        guard relay, hello.mediaTransportV1 == true, hello.liveSettings == true,
              hello.adaptiveVideoV1 == true else { return nil }
        fractional = hello.subMegabitVideoV1 == true
        let ladder = StreamSettings.adaptiveBitRates
        let budget = RelayTicketRateLimit.videoBudget(forTicketKbps: ticketKbps, ladder: ladder)
        policy = try MediaQualityPolicy(hostDefault: hello.settings, preferred: preferred, applied: hello.settings,
                                        bitRates: ladder, appliedSize: (hello.width, hello.height),
                                        initialRouteBitrateLimit: budget?.rung,
                                        initialSubMegabitKbps: fractional ? budget?.fractional : nil, now: now)
    }

    /// A probe or a direct outer path alongside committed TCP is insufficient to lift a ticket ceiling.
    mutating func updateRoute(committedUDP: Bool, direct: Bool, ticketKbps: Int?, now: TimeInterval) -> StreamSettings? {
        let peer = committedUDP && direct
        let fallback = bypassesRelay && !peer
        if peer != bypassesRelay {
            bypassesRelay = peer
            policy.videoRouteChanged(now: now)
        }
        let budget = RelayTicketRateLimit.videoBudget(forTicketKbps: peer ? nil : ticketKbps,
                                                       ladder: StreamSettings.adaptiveBitRates)
        return policy.setRouteBitrateLimit(budget?.rung, subMegabitKbps: fractional ? budget?.fractional : nil,
                                           fallbackMaximum: fallback ? MediaQualityPolicy.relayStartingMegabits : nil,
                                           now: now)
    }

    mutating func apply(_ proposal: StreamSettings, to tuning: inout VideoTuningSession, now: TimeInterval) -> Bool {
        guard tuning.viewAllowed, tuning.pending == nil, tuning.desired == tuning.applied.settings,
              tuning.desiredChroma == tuning.appliedChroma, tuning.desiredCodec == tuning.appliedCodec,
              !tuning.colorPreferenceChanged else {
            policy.rejectPending(now: now)
            return false
        }
        do { try tuning.choose(proposal) }
        catch { policy.rejectPending(now: now); return false }
        if let trueColor = policy.pendingTrueColor {
            tuning.chooseChromaSubsampling(trueColor ? .yuv444 : .yuv420)
        }
        return true
    }
}

/// The peer state describes a UDP bridge which can stay alive alongside TCP.
/// Use the last committed transport for the label, account summary and bitrate.
struct MobileRelayVideo {
    let path: MediaSession.DiagnosticVideoPath
    let peer: RelayPeerPathState
    var privateLAN = false

    var media: DiagnosticRoute.Media { path.diagnosticMedia(relayControl: true, directPeer: peer.isDirect) }
    var punched: Bool { media == .punchedUDP }

    var label: String {
        switch media {
        case .relayTCP: return "中继 TCP 视频"
        case .relayCompatibleTCP: return "中继 TCP 兼容模式"
        case .punchedUDP: return peer == .direct(.host) && privateLAN ? "打洞直连 · 局域网" : "打洞直连 · P2P UDP"
        case .relayUDP:
            switch peer {
            case .checking: return "中继 UDP · 正在打洞"
            case .relayFaster: return "中继 UDP · 中继更优"
            case .unreachable: return "中继 UDP · 直连暂不可用"
            default: return "中继 UDP 视频"
            }
        case .directUDP: return "UDP 视频"
        default: return "中继 · 正在准备视频"
        }
    }
}
