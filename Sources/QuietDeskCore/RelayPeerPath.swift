import Foundation
import CryptoKit
import Network

/// Whether relayed UDP video may move onto a hole-punched direct path between the two endpoints.
public enum RelayPeerAssistMode: String, Codable, CaseIterable, Sendable {
    case automatic, on, off
    public var title: String {
        switch self { case .automatic: return "自动"; case .on: return "开"; case .off: return "关" }
    }
}

public enum RelayPeerPathState: Equatable, Sendable {
    case relay
    case checking
    case direct(RelayCandidate.Kind)
    /// Automatic mode measured the relay as faster or less lossy than the punched path.
    case relayFaster
    /// No candidate answered or the direct path stopped; video stays on the relay until a later retry.
    case unreachable

    public var isDirect: Bool {
        if case .direct = self { return true }
        return false
    }

    public var diagnosticCode: Int {
        switch self {
        case .relay: return 0
        case .checking: return 1
        case .direct: return 2
        case .relayFaster: return 3
        case .unreachable: return 4
        }
    }
}

/// Only locally observed facts. No reply does not identify the NAT type or
/// imply that the remote device rejected the user's request.
public enum RelayPeerProbeReason: Int, Sendable {
    case notStarted = 1, disabled, waitingForAuthorization, notNegotiated, noCandidates
    case sendFailed, noReply, incomingChecksOnly, noNomination, nominationUnconfirmed
    case direct, relayFaster, localNetworkBlocked, directLost, videoProbeFailed, relayReplyMissing
}

/// Local, numeric observations for one check round. No addresses, ports,
/// device IDs, lease identifiers or packet contents are retained here.
public struct RelayPeerProbeSummary: Equatable, Sendable {
    public fileprivate(set) var outcome: RelayPeerPathState = .relay
    public fileprivate(set) var peerTrace: Int?
    public fileprivate(set) var statusOnly = false
    fileprivate var videoProbeFailed = false
    private var observation: RelayPeerProbeReason?

    static func status(_ reason: RelayPeerProbeReason, state: RelayPeerPathState, trace: Int) -> Self {
        var result = Self()
        result.peerTrace = trace
        result.statusOnly = true
        result.observation = reason
        result.outcome = state
        return result
    }

    func withDelivery(sent: Int, auxiliary: Bool, refresh: Bool, trace: Int,
                      disabled: Bool, localNetworkBlocked: Bool) -> Self {
        var result = self
        result.checksSent = sent
        result.auxiliaryOffered = auxiliary
        result.refreshRequested = refresh
        result.peerTrace = trace
        if disabled { result.observation = .disabled }
        else if !outcome.isDirect, outcome != .relayFaster, directReplies == 0 {
            if localNetworkBlocked { result.observation = .localNetworkBlocked }
            else if sent == 0, checksIssued > 0 { result.observation = .sendFailed }
        }
        return result
    }

    public var reason: RelayPeerProbeReason {
        if let observation { return observation }
        if videoProbeFailed { return .videoProbeFailed }
        if outcome.isDirect { return .direct }
        if outcome == .relayFaster { return .relayFaster }
        if targets == 0 { return .noCandidates }
        if nomination { return .nominationUnconfirmed }
        if directReplies > 0 { return .noNomination }
        if checksReceived > 0 { return .incomingChecksOnly }
        return checksIssued == 0 ? .notStarted : .noReply
    }

    public fileprivate(set) var targets = 0
    public fileprivate(set) var observedIPv4 = 0
    public fileprivate(set) var observedIPv6 = 0
    public fileprivate(set) var checksIssued = 0
    public fileprivate(set) var checksSent = 0
    public fileprivate(set) var checksReceived = 0
    public fileprivate(set) var directReplies = 0
    public fileprivate(set) var relayReplies = 0
    public fileprivate(set) var nomination = false
    public fileprivate(set) var auxiliaryOffered = false
    public fileprivate(set) var refreshRequested = false
    public fileprivate(set) var remoteMapping = RelayPeerMappingClass.unobserved
    public fileprivate(set) var remotePortStep: Int?
    public fileprivate(set) var predictedTargets = 0
    public fileprivate(set) var targetsIPv6 = 0
    public fileprivate(set) var checksReceivedIPv6 = 0
    public fileprivate(set) var checksFromUnlistedSources = 0
    public fileprivate(set) var directRepliesIPv6 = 0
}

public enum RelayPeerMappingClass: Int, Sendable {
    case unobserved = 0, stable = 1, steppedPorts = 2, irregular = 3
}

public enum RelayPeerPathDiagnostic: Equatable, Sendable {
    case localNetworkBlocked
    case peerAndRelayUnsupported
}

/// Counts relayed and punched datagram payload bytes by their outer path and direction.
public final class RelayPeerTrafficCounter: @unchecked Sendable {
    public struct DetailedSnapshot: Equatable, Sendable {
        public var relayedSent: UInt64
        public var relayedReceived: UInt64
        public var directSent: UInt64
        public var directReceived: UInt64

        public init(relayedSent: UInt64 = 0, relayedReceived: UInt64 = 0,
                    directSent: UInt64 = 0, directReceived: UInt64 = 0) {
            self.relayedSent = relayedSent
            self.relayedReceived = relayedReceived
            self.directSent = directSent
            self.directReceived = directReceived
        }
    }

    private let lock = NSLock()
    private var totals = DetailedSnapshot()
    private var inProcessRecords: UInt64 = 0
    /// Authenticated media records delivered in memory, excluding link probes.
    public var inProcessReceived: UInt64 { lock.withLock { inProcessRecords } }
    func recordInProcess() { lock.withLock { inProcessRecords &+= 1 } }
    public init() {}
    public var snapshot: (relayed: UInt64, direct: UInt64) {
        let detail = detailedSnapshot
        return (detail.relayedSent &+ detail.relayedReceived, detail.directSent &+ detail.directReceived)
    }
    public var detailedSnapshot: DetailedSnapshot { lock.withLock { totals } }

    func record(relayedSent: Int = 0, relayedReceived: Int = 0, directSent: Int = 0, directReceived: Int = 0) {
        lock.withLock {
            totals.relayedSent &+= UInt64(relayedSent)
            totals.relayedReceived &+= UInt64(relayedReceived)
            totals.directSent &+= UInt64(directSent)
            totals.directReceived &+= UInt64(directReceived)
        }
    }
}

/// Connectivity checks, nomination and failover for one relay UDP lease. The viewer (side 0) decides
/// which path carries video; the host (side 1) follows its nomination. Every packet is authenticated
/// with keys derived from the desktop media session, which the relay node never sees. Inputs and
/// outputs are explicit so the state machine runs unchanged under a simulated network.
public final class RelayPeerAgent {
    public struct Timing: Sendable {
        public var tick: TimeInterval = 0.05
        public var attempt: TimeInterval = 5
        public var grace: TimeInterval = 0.3
        public var relayWait: TimeInterval = 1
        public var nominate: TimeInterval = 1
        public var keepalive: TimeInterval = 0.25
        // Shorter than the media layer's one-second UDP pong limit, so a dead direct path returns to
        // the warm relay lease before media gives up on UDP.
        public var timeout: TimeInterval = 0.8
        public var relayProbe: TimeInterval = 1
        /// How often the viewer repeats its nomination on an established path.
        public var renominate: TimeInterval = 1
        public var checkingRelayProbe: TimeInterval = 0.25
        public var reevaluate: TimeInterval = 60
        public var degradedFor: TimeInterval = 5
        public var retry: [TimeInterval] = [30, 60, 120, 300]
        public var stableReset: TimeInterval = 300
        public init() {}
    }

    public enum Action: Equatable {
        case send(Data, RelayPeerAddress)
        case sendViaRelay(Data)
        case state(RelayPeerPathState)
    }

    enum Kind: UInt8 { case data, check, checkAck, nominate, nominateAck, release, attempt, videoProbe }
    private enum Phase {
        case idle(next: TimeInterval?)
        case checking(started: TimeInterval, firstSuccess: TimeInterval?)
        case verifyingVideo(RelayPeerAddress, RelayCandidate.Kind, transaction: UInt64, started: TimeInterval, nextSend: TimeInterval)
        case nominating(RelayPeerAddress, RelayCandidate.Kind, transaction: UInt64, started: TimeInterval, nextSend: TimeInterval, canRetry: Bool)
        case direct(since: TimeInterval)
        case expiredHostPath(RelayPeerAddress, notifyAfter: TimeInterval)
        case relayPreferred(until: TimeInterval)
    }
    private struct Remote {
        let address: RelayPeerAddress
        var kind: RelayCandidate.Kind
        var due: TimeInterval
        var sent = 0
        var roundTrip: TimeInterval?
        var lastReply: TimeInterval = -.infinity
        var fastLAN: Bool {
            kind == .host && IPv4Address(address.host)?.isPrivateLAN == true && (roundTrip ?? .infinity) <= 0.05
        }
    }
    private struct Pending { let target: RelayPeerAddress?; let sent: TimeInterval; let keepalive: Bool }

    static let magic = Data("QDP1".utf8)
    public static let overhead = 64
    public static let maximumPayloadBytes = RelayDatagram.maximumPayloadBytes
    public static func isPeerPacket(_ data: Data) -> Bool { data.starts(with: magic) }

    public static func keys(secret: Data, leaseID: Data) -> (viewer: SymmetricKey, host: SymmetricKey) {
        let material = SymmetricKey(data: secret)
        func derive(_ label: String) -> SymmetricKey {
            HKDF<SHA256>.deriveKey(inputKeyMaterial: material, salt: leaseID,
                                   info: Data("QuietDesk peer path v1 \(label)".utf8), outputByteCount: 32)
        }
        return (derive("viewer"), derive("host"))
    }

    public let side: UInt8
    public private(set) var mode: RelayPeerAssistMode
    public private(set) var state: RelayPeerPathState = .relay
    public private(set) var selected: RelayPeerAddress?
    public private(set) var lastProbeSummary: RelayPeerProbeSummary?
    private var round = RelayPeerProbeSummary()
    private var observedIPv4 = 0
    private var observedIPv6 = 0
    private var remoteMapping = RelayPeerMappingClass.unobserved
    private var remotePortStep: Int?
    private var predictedTargets = 0
    public private(set) var directRoundTrip: TimeInterval?
    public private(set) var relayRoundTrip: TimeInterval?
    public var isSelectedPrivateLAN: Bool {
        guard case .direct(.host) = state, let selected,
              IPv4Address(selected.host)?.isPrivateLAN == true,
              let rtt = directRoundTrip else { return false }
        return rtt <= 0.05
    }
    private let timing: Timing
    private let leaseID: Data
    private let sendKey: SymmetricKey
    private let receiveKey: SymmetricKey
    private let allowLoopback: Bool
    private var phase = Phase.idle(next: nil)
    private var remotes: [Remote] = []
    private static let maximumRemotes = 24
    private var cursor = 0
    private var preferredTargets: [RelayPeerAddress] = []
    private var otherTargets: [RelayPeerAddress] = []
    private var preferredCursor = 0
    private var otherCursor = 0
    private var lastPreferredCheck: TimeInterval = -.infinity
    private var preferPublic = true
    private var pending: [UInt64: Pending] = [:]
    private var failures = 0
    private var videoFailures = 0
    private var videoProbeOffer: UInt64?
    private var videoProbeSupported = false
    private var hostChecksUntil: TimeInterval = 0
    private var lastDirectReceive: TimeInterval = 0
    private var lastRenominate: TimeInterval = 0
    private var lastDirectCheckReceived: TimeInterval = -.infinity
    private var lastAttemptSent: TimeInterval = -.infinity
    private var lastKeepalive: TimeInterval = 0
    private var lastRelayProbe: TimeInterval = -.infinity
    private var lastRelayReply: TimeInterval = -.infinity
    private var candidatesChanged: TimeInterval = -.infinity
    private var degradedSince: TimeInterval?
    private var mediaLossSample: (loss: Double, at: TimeInterval)?
    private var directSamples: [Bool] = []
    private var relaySamples: [Bool] = []
    private var directSequence: UInt64 = 0
    private var relaySequence: UInt64 = 0
    private var directReplay = RelayReplayWindow()
    private var relayReplay = RelayReplayWindow()

    public init(side: UInt8, leaseID: Data, secret: Data, mode: RelayPeerAssistMode, allowLoopback: Bool = false,
                timing: Timing = Timing()) throws {
        guard side <= 1, leaseID.count == 16, secret.count == 32 else { throw RelayServiceError.invalid }
        let keys = Self.keys(secret: secret, leaseID: leaseID)
        self.side = side; self.leaseID = leaseID; self.mode = mode; self.allowLoopback = allowLoopback; self.timing = timing
        sendKey = side == 0 ? keys.viewer : keys.host
        receiveKey = side == 0 ? keys.host : keys.viewer
    }

    // MARK: Inputs

    public func updateCandidates(_ candidates: [RelayCandidate], now: TimeInterval) -> [Action] {
        var merged: [Remote] = []
        var srflxAddresses: [RelayPeerAddress] = []
        for candidate in candidates.prefix(RelayCandidate.maximumPeer) where candidate.kind != .prflx && candidate.port > 0 {
            guard let host = RelayCandidate.canonicalAddress(candidate.address, allowLoopback: allowLoopback && candidate.kind == .srflx) else { continue }
            let address = RelayPeerAddress(host: host, port: candidate.port)
            if candidate.kind == .srflx, IPv4Address(host) != nil { srflxAddresses.append(address) }
            if !merged.contains(where: { $0.address == address }) { merged.append(Remote(address: address, kind: candidate.kind, due: now)) }
        }
        // Count only unique observations, before any prediction or peer learning.
        observedIPv4 = Set(srflxAddresses).count
        observedIPv6 = merged.filter { $0.kind == .srflx && IPv6Address($0.address.host) != nil }.count
        remoteMapping = .unobserved; remotePortStep = nil; predictedTargets = 0
        if let first = srflxAddresses.first, let latest = srflxAddresses.last {
            let remoteNAT = NATClassifier.classify(mappedAddresses: srflxAddresses)
            switch remoteNAT {
            case .cone: remoteMapping = .stable
            case .linearSymmetric: remoteMapping = .steppedPorts
            case .randomSymmetric: remoteMapping = .irregular
            case .blockedOrUnknown: break
            }
            if srflxAddresses.count >= 2 {
                if srflxAddresses.allSatisfy({ $0.host == first.host }) {
                    remotePortStep = max(-4096, min(4096, Int(latest.port) - Int(first.port)))
                }
                let predictions = HolePunchingMatrix.orderedPredictions(observed: srflxAddresses, type: remoteNAT)
                // With endpoint-dependent mappings, checking another destination first
                // can consume the only port on which the peer is about to reach us.
                if let address = predictions.first, !merged.contains(where: { $0.address == address }) {
                    merged.insert(Remote(address: address, kind: .srflx, due: now), at: 0)
                    predictedTargets += 1
                }
                for address in predictions.rest where merged.count < Self.maximumRemotes && !merged.contains(where: { $0.address == address }) {
                    merged.append(Remote(address: address, kind: .srflx, due: now))
                    predictedTargets += 1
                }
            }
        }
        let hasSignalledTarget = !merged.isEmpty
        for learned in remotes where learned.kind == .prflx && !merged.contains(where: { $0.address == learned.address }) && merged.count < Self.maximumRemotes {
            merged.append(learned)
        }
        let changed = Set(merged.map(\.address)) != Set(remotes.map(\.address))
        if !changed {
            for index in remotes.indices {
                if let current = merged.first(where: { $0.address == remotes[index].address }) {
                    remotes[index].kind = current.kind
                }
            }
            // An authenticated host challenge may have taught us the entire
            // first list before signalling arrived. It still needs nomination.
            if hasSignalledTarget, side == 0, mode != .off, case .idle(next: nil) = phase {
                return startAttempt(now)
            }
            return []
        }
        // Only a replacement list means the peer moved; the first list is the ordinary start.
        if !remotes.isEmpty { candidatesChanged = now }
        // A refreshed mapping can arrive halfway through a retry. Keep its
        // original deadline and preserve results for targets that did not move.
        let previous = remotes
        remotes = merged
        guard mode != .off else { return [] }
        if side == 1 { return beginHostChecks(now, reset: true) }
        if case .direct = phase { return [] }
        // A mapping refresh may arrive just after releasing a lossy direct path.
        // Keep the new candidates for the next check without undoing the hold.
        if case .relayPreferred(let until) = phase, state == .relay, now < until { return [] }
        if !merged.isEmpty {
            for i in remotes.indices {
                if let known = previous.first(where: { $0.address == remotes[i].address }) {
                    remotes[i].roundTrip = known.roundTrip
                    remotes[i].lastReply = known.lastReply
                    remotes[i].sent = known.sent
                    remotes[i].due = known.due
                }
            }
            if case .checking(let started, let firstSuccess) = phase {
                phase = .checking(started: started, firstSuccess: remotes.contains { $0.roundTrip != nil } ? firstSuccess : nil)
                resetTargetOrder()
                return []
            }
            if case .nominating(let target, _, _, _, _, _) = phase, remotes.contains(where: { $0.address == target }) {
                return []
            }
            if case .verifyingVideo(let target, _, _, _, _) = phase, remotes.contains(where: { $0.address == target }) {
                return []
            }
        }
        failures = 0
        return startAttempt(now)
    }

    public func setMode(_ newMode: RelayPeerAssistMode, now: TimeInterval) -> [Action] {
        guard newMode != mode else { return [] }
        videoFailures = 0
        let previous = mode
        mode = newMode
        degradedSince = nil
        mediaLossSample = nil
        if newMode == .off {
            let actions = releaseNotice()
            pending.removeAll()
            selected = nil; phase = .idle(next: nil); hostChecksUntil = 0
            return actions + setState(.relay)
        }
        if side == 1 {
            return previous == .off && !remotes.isEmpty ? beginHostChecks(now, reset: true) : []
        }
        if previous == .off { failures = 0; return startAttempt(now) }
        if newMode == .on, case .relayPreferred = phase { return startAttempt(now) }
        return []
    }

    /// The local network changed: our node-observed mapping and interface addresses are about to change too.
    public func networkChanged(now: TimeInterval) -> [Action] {
        failures = 0; videoFailures = 0; candidatesChanged = now
        guard side == 0, mode != .off else { return [] }
        resetRelayComparison()
        pending = pending.filter { $0.value.target != nil }
        switch phase {
        case .idle, .relayPreferred: phase = .idle(next: now + 1)
        default: break
        }
        return []
    }

    public func directSendFailed(now: TimeInterval) -> [Action] {
        guard let selected else { return [] }
        if side == 1 { return expireHostPath(selected, now: now) }
        if case .direct(let since) = phase { return lost(now, since: since) }
        return []
    }

    /// Small authenticated checks can keep succeeding when video fragments do not.
    /// Leave the DTLS session intact and give the node one chance to carry a keyframe.
    func directMediaFailed(now: TimeInterval, missingRelayReply: () -> Void = {}) -> [Action] {
        guard side == 0, case .direct(let since) = phase, selected != nil else { return [] }
        guard recentRelayRTT(now) != nil else {
            missingRelayReply()
            return []
        }
        var actions = releaseNotice()
        // Negotiate this optional QDP1 extension only after a real video
        // outage. An older peer ignores kind 7 and keeps normal nominations.
        if !videoProbeSupported {
            let id = nextTransaction()
            videoProbeOffer = id
            var offer = Data(); offer.put(id)
            if let packet = seal(.videoProbe, offer, viaRelay: true) { actions.append(.sendViaRelay(packet)) }
        }
        if now - since >= timing.stableReset { videoFailures = 0 }
        selected = nil
        pending.removeAll()
        mediaLossSample = nil
        return actions + holdAfterVideoFailure(now)
    }

    private func holdAfterVideoFailure(_ now: TimeInterval) -> [Action] {
        // Keep trying in the background, without interrupting the relay
        // every minute when only small packets get through.
        videoFailures = min(videoFailures + 1, 3)
        let scale: Double = videoFailures == 1 ? 1 : (videoFailures == 2 ? 2 : 5)
        phase = .relayPreferred(until: now + timing.reevaluate * scale)
        return setState(.relay)
    }

    public func observeMediaLoss(_ loss: Double?, now: TimeInterval) {
        guard side == 0, now.isFinite else { return }
        if case .direct = phase, let loss, loss.isFinite, (0...1).contains(loss) {
            mediaLossSample = (loss, now)
        } else {
            mediaLossSample = nil
        }
    }

    public func sealData(_ payload: Data) -> (Data, RelayPeerAddress)? {
        guard let selected, mode != .off, let packet = seal(.data, payload, viaRelay: false) else { return nil }
        return (packet, selected)
    }

    /// `source` is nil for packets that arrived inside the authenticated relay datagram stream.
    public func receive(_ packet: Data, from sourceAddress: RelayPeerAddress?, now: TimeInterval) -> (payload: Data?, actions: [Action]) {
        receive(packet, from: sourceAddress, now: now, onAuthenticatedSource: nil)
    }

    func receive(_ packet: Data, from sourceAddress: RelayPeerAddress?, now: TimeInterval,
                 onAuthenticatedSource: ((RelayPeerAddress) -> Void)?) -> (payload: Data?, actions: [Action]) {
        let source: RelayPeerAddress?
        if let sourceAddress, sourceAddress != selected {
            guard sourceAddress.port > 0, let host = RelayCandidate.canonicalAddress(sourceAddress.host, allowLoopback: allowLoopback) else { return (nil, []) }
            source = RelayPeerAddress(host: host, port: sourceAddress.port)
        } else { source = sourceAddress }
        guard let (kind, payload) = open(packet, viaRelay: source == nil) else { return (nil, []) }
        if let source {
            onAuthenticatedSource?(source)
            if source == selected { lastDirectReceive = now }
        }
        switch kind {
        case .data:
            return (source == nil ? nil : payload, [])
        case .videoProbe:
            return (nil, receiveVideoProbe(payload, from: source, now: now))
        case .check:
            guard mode != .off, payload.count == 8 else { return (nil, []) }
            if let source {
                if state == .checking {
                    round.checksReceived += 1
                    if IPv4Address(source.host) == nil { round.checksReceivedIPv6 += 1 }
                    if !remotes.contains(where: { $0.address == source }) { round.checksFromUnlistedSources += 1 }
                }
                lastDirectCheckReceived = now
                if !verified(source), let challenge = newChallenge(to: source, now: now) {
                    return (nil, challenge)
                }
                // Older viewers can keep a stale nomination alive on check replies
                // alone. Give current viewers two renewals before releasing it once.
                if case .expiredHostPath(let previous, let deadline) = phase,
                   source == previous, now >= deadline, verified(source) {
                    phase = .idle(next: nil)
                    return (nil, releaseNotice(to: source))
                }
            }
            guard let reply = seal(.checkAck, payload, viaRelay: source == nil) else { return (nil, []) }
            return (nil, [source.map { .send(reply, $0) } ?? .sendViaRelay(reply)])
        case .checkAck:
            guard let id = Self.transaction(payload), let entry = pending.removeValue(forKey: id) else { return (nil, []) }
            let roundTrip = max(0.0005, now - entry.sent)
            guard let target = entry.target else {
                guard source == nil else { return (nil, []) }
                if state == .checking { round.relayReplies += 1 }
                lastRelayReply = now
                relayRoundTrip = Self.smooth(relayRoundTrip, roundTrip); Self.record(&relaySamples, true, limit: 20)
                return (nil, [])
            }
            guard source != nil else { return (nil, []) }
            lastDirectCheckReceived = now
            if state == .checking, !entry.keepalive {
                round.directReplies += 1
                if IPv4Address(target.host) == nil { round.directRepliesIPv6 += 1 }
            }
            if entry.keepalive {
                directRoundTrip = Self.smooth(directRoundTrip, roundTrip); Self.record(&directSamples, true, limit: 40)
                // A symmetric NAT may answer from another mapping; the completed round trip still proves the path.
                if target == selected { lastDirectReceive = now }
            } else if let index = indexForVerifiedRemote(target, now: now) {
                remotes[index].roundTrip = remotes[index].roundTrip.map { min($0, roundTrip) } ?? roundTrip
                remotes[index].lastReply = now
                if case .checking(let started, nil) = phase { phase = .checking(started: started, firstSuccess: now) }
            }
            return (nil, [])
        case .nominate:
            guard side == 1, mode != .off, let source, payload.count == 8 else { return (nil, []) }
            if state == .checking { round.nomination = true }
            if !verified(source) {
                return (nil, newChallenge(to: source, now: now) ?? [])
            }
            var actions: [Action] = []
            if selected != source {
                selected = source; phase = .direct(since: now)
                actions += setState(.direct(remotes.first { $0.address == source }?.kind ?? .prflx))
            }
            lastDirectReceive = now
            if let reply = seal(.nominateAck, payload, viaRelay: false) { actions.append(.send(reply, source)) }
            return (nil, actions)
        case .nominateAck:
            guard side == 0, source != nil, case .nominating(let target, let kind, let id, _, _, _) = phase,
                  Self.transaction(payload) == id else { return (nil, []) }
            selected = target; phase = .direct(since: now)
            lastDirectReceive = now; lastKeepalive = now; lastRenominate = now; degradedSince = nil; mediaLossSample = nil; directSamples.removeAll()
            directRoundTrip = remotes.first { $0.address == target }?.roundTrip
            return (nil, setState(.direct(kind)))
        case .release:
            if side == 1 {
                pending.removeAll()
                selected = nil; phase = .idle(next: nil); hostChecksUntil = 0
                return (nil, setState(.relay))
            }
            guard selected != nil else { return (nil, []) }
            return (nil, fail(now))
        case .attempt:
            guard side == 1, source == nil, mode != .off else { return (nil, []) }
            if case .expiredHostPath = phase { phase = .idle(next: nil) }
            return (nil, beginHostChecks(now))
        }
    }

    // An 8-byte offer/echo uses the authenticated relay. The full-size
    // echo is direct-only, never reflected to an unverified destination.
    private func receiveVideoProbe(_ payload: Data, from source: RelayPeerAddress?, now: TimeInterval) -> [Action] {
        guard mode != .off else { return [] }
        guard let source else {
            guard let id = Self.transaction(payload) else { return [] }
            if side == 1, let reply = seal(.videoProbe, payload, viaRelay: true) {
                videoProbeSupported = true
                return [.sendViaRelay(reply)]
            }
            if id == videoProbeOffer { videoProbeSupported = true; videoProbeOffer = nil }
            return []
        }
        guard videoProbeSupported, payload.count == Self.maximumPayloadBytes else { return [] }
        if side == 1 {
            guard verified(source), let reply = seal(.videoProbe, payload, viaRelay: false) else { return [] }
            return [.send(reply, source)]
        }
        guard case .verifyingVideo(let target, let kind, let id, let started, _) = phase,
              source == target, now < started + timing.nominate, Self.transaction(payload.prefix(8)) == id else { return [] }
        return nominate(target, kind, now: now)
    }

    private func fastestReply(excluding target: RelayPeerAddress? = nil, since: TimeInterval = -.infinity) -> Remote? {
        remotes.lazy.filter { $0.address != target && $0.roundTrip != nil && $0.lastReply >= since }
            .min { ($0.roundTrip ?? .infinity) < ($1.roundTrip ?? .infinity) }
    }

    private func preferRelay(over remote: Remote, relayRTT: TimeInterval?) -> Bool {
        guard mode == .automatic, !remote.fastLAN, let direct = remote.roundTrip, let relayRTT else { return false }
        return Self.slower(direct, than: relayRTT)
    }

    private func nominate(_ target: RelayPeerAddress, _ kind: RelayCandidate.Kind, now: TimeInterval, canRetry: Bool = false) -> [Action] {
        round.nomination = true
        phase = .nominating(target, kind, transaction: nextTransaction(), started: now, nextSend: now, canRetry: canRetry)
        return viewerTick(now)
    }

    public func tick(now: TimeInterval) -> [Action] {
        expirePending(now)
        guard mode != .off else { return [] }
        return side == 0 ? viewerTick(now) : hostTick(now)
    }

    // MARK: Viewer

    private func viewerTick(_ now: TimeInterval) -> [Action] {
        switch phase {
        case .expiredHostPath: return []
        case .idle(let next):
            guard let next, now >= next else { return [] }
            return startAttempt(now)
        case .relayPreferred(let until):
            return now >= until ? startAttempt(now) : []
        case .checking(let started, let firstSuccess):
            var actions = dueCheck(now)
            if firstSuccess == nil, lastDirectCheckReceived < started,
               now - lastAttemptSent >= 0.5, now - started < timing.attempt - 1 {
                lastAttemptSent = now
                if let packet = seal(.attempt, Data(), viaRelay: true) { actions.append(.sendViaRelay(packet)) }
            }
            if now - lastRelayProbe >= timing.checkingRelayProbe { actions += probeRelay(now) }
            if let firstSuccess, let best = fastestReply() {
                let settled = now - firstSuccess >= timing.grace || remotes.allSatisfy { $0.roundTrip != nil }
                let recentRelay = recentRelayRTT(now)
                let relayKnown = best.fastLAN || recentRelay != nil || mode == .on || now - firstSuccess >= timing.relayWait
                guard settled, relayKnown else { return actions }
                if preferRelay(over: best, relayRTT: recentRelay) {
                    // With a single candidate, allSatisfy is true on the first reply. Let later
                    // probes correct startup jitter before committing to the relay retry interval.
                    if remotes.count == 1, now - firstSuccess < timing.grace { return actions }
                    phase = .relayPreferred(until: now + timing.reevaluate)
                    return actions + setState(.relayFaster)
                }
                // A path update can reset the hold early. It does not prove
                // video delivery or cancel the negotiated check.
                if videoProbeSupported {
                    phase = .verifyingVideo(best.address, best.kind, transaction: nextTransaction(), started: now, nextSend: now)
                    return actions + viewerTick(now)
                }
                return actions + nominate(best.address, best.kind, now: now, canRetry: true)
            }
            return now - started >= timing.attempt ? actions + fail(now) : actions
        case .verifyingVideo(let target, let kind, let id, let started, let nextSend):
            if now >= started + timing.nominate {
                round.videoProbeFailed = true
                return holdAfterVideoFailure(now)
            }
            guard now >= nextSend else { return [] }
            phase = .verifyingVideo(target, kind, transaction: id, started: started, nextSend: now + 0.25)
            var payload = Data(); payload.put(id)
            payload.append(Data(repeating: 0, count: Self.maximumPayloadBytes - payload.count))
            return seal(.videoProbe, payload, viaRelay: false).map { [.send($0, target)] } ?? []
        case .nominating(let target, let kind, let id, let started, let nextSend, let canRetry):
            if now - started >= timing.nominate {
                // A check can succeed before the host verifies the reverse mapping.
                // Never reuse the video probe of one address to nominate another.
                guard canRetry, !videoProbeSupported,
                      let other = fastestReply(excluding: target, since: now - 3),
                      !preferRelay(over: other, relayRTT: recentRelayRTT(now)) else { return fail(now) }
                return nominate(other.address, other.kind, now: now)
            }
            guard now >= nextSend else { return [] }
            phase = .nominating(target, kind, transaction: id, started: started, nextSend: now + 0.1, canRetry: canRetry)
            var payload = Data(); payload.put(id)
            return seal(.nominate, payload, viaRelay: false).map { [.send($0, target)] } ?? []
        case .direct(let since):
            guard let selected else { return fail(now) }
            if now - lastDirectReceive > timing.timeout { return lost(now, since: since) }
            var actions: [Action] = []
            if now - lastKeepalive >= timing.keepalive { lastKeepalive = now; actions += check(selected, now, keepalive: true) }
            // The host drops the path after its own timeout or when our source port moves, and only a
            // nomination makes it send here again. Without one it relays video while we report a direct path.
            if now - lastRenominate >= timing.renominate {
                lastRenominate = now
                var payload = Data(); payload.put(nextTransaction())
                if let packet = seal(.nominate, payload, viaRelay: false) { actions.append(.send(packet, selected)) }
            }
            // Both timers can fire together. Keep the relay last in this burst so a
            // direct renewal cannot displace its return path on a shared UDP mapping.
            if now - lastRelayProbe >= timing.relayProbe { actions += probeRelay(now) }
            if mode == .automatic, degraded(now) {
                actions += releaseNotice()
                self.selected = nil; mediaLossSample = nil; phase = .relayPreferred(until: now + timing.reevaluate)
                actions += setState(.relayFaster)
            }
            return actions
        }
    }

    private func startAttempt(_ now: TimeInterval) -> [Action] {
        guard !remotes.isEmpty else { phase = .idle(next: nil); return [] }
        reschedule(now); pending.removeAll(); selected = nil
        resetRelayComparison()
        phase = .checking(started: now, firstSuccess: nil)
        lastAttemptSent = now
        // Ask the host to punch toward us at the same time; one-sided checks cannot open port-restricted NATs.
        var actions = seal(.attempt, Data(), viaRelay: true).map { [Action.sendViaRelay($0)] } ?? []
        actions += setState(.checking)
        return actions + viewerTick(now)
    }

    private func fail(_ now: TimeInterval) -> [Action] {
        selected = nil; mediaLossSample = nil; failures += 1
        phase = .idle(next: now + timing.retry[min(failures - 1, timing.retry.count - 1)])
        return setState(.unreachable)
    }

    private func lost(_ now: TimeInterval, since: TimeInterval) -> [Action] {
        // The host may still receive our keepalives while its video toward us is lost, so tell it explicitly.
        let actions = releaseNotice()
        if now - since >= timing.stableReset { failures = 0 }
        if now - candidatesChanged < 10 {
            selected = nil; mediaLossSample = nil; phase = .idle(next: now + 1)
            return actions + setState(.unreachable)
        }
        return actions + fail(now)
    }

    private func resetRelayComparison() {
        lastRelayReply = -.infinity
        lastRelayProbe = -.infinity
        relayRoundTrip = nil
        relaySamples.removeAll(keepingCapacity: true)
        degradedSince = nil
    }

    private func recentRelayRTT(_ now: TimeInterval) -> TimeInterval? {
        now - lastRelayReply <= 3 * timing.relayProbe ? relayRoundTrip : nil
    }

    private func degraded(_ now: TimeInterval) -> Bool {
        guard let direct = directRoundTrip, let relay = recentRelayRTT(now) else { degradedSince = nil; return false }
        let directLoss = Self.loss(directSamples), relayLoss = Self.loss(relaySamples)
        let probeLossy = directSamples.count >= 10 && relaySamples.count >= 5 && directLoss >= 0.1 && directLoss > relayLoss + 0.05
        let mediaLoss = mediaLossSample.flatMap { now - $0.at <= 3 ? $0.loss : nil } ?? 0
        let mediaLossy = relaySamples.count >= 5 && mediaLoss >= 0.08 && mediaLoss > relayLoss + 0.05
        let slow = Self.slower(direct, than: relay)
        guard slow || probeLossy || mediaLossy else { degradedSince = nil; return false }
        let since = degradedSince ?? now
        degradedSince = since
        guard now - since >= timing.degradedFor else { return false }
        // Keep the full comparison window for recurring bursts. A single
        // old burst cannot retire a path with ten healthy keepalives.
        return slow || mediaLossy || directSamples.suffix(10).contains(false)
    }

    private func probeRelay(_ now: TimeInterval) -> [Action] {
        lastRelayProbe = now
        return check(nil, now, keepalive: true)
    }

    // MARK: Host

    private func beginHostChecks(_ now: TimeInterval, reset: Bool = false) -> [Action] {
        let alreadyChecking = now < hostChecksUntil
        hostChecksUntil = max(hostChecksUntil, now + timing.attempt)
        if reset || !alreadyChecking {
            reschedule(now)
        }
        return (selected == nil ? setState(.checking) : []) + hostTick(now)
    }

    private func expireHostPath(_ address: RelayPeerAddress, now: TimeInterval) -> [Action] {
        selected = nil
        phase = .expiredHostPath(address, notifyAfter: now + 2 * timing.renominate)
        return setState(.relay)
    }

    private func hostTick(_ now: TimeInterval) -> [Action] {
        var actions: [Action] = []
        if let selected, now - lastDirectReceive > timing.timeout {
            actions += expireHostPath(selected, now: now)
        }
        if selected == nil {
            if now < hostChecksUntil { actions += dueCheck(now) }
            else if state == .checking { actions += setState(.relay) }
        }
        return actions
    }

    // MARK: Shared

    private func reschedule(_ now: TimeInterval) {
        for index in remotes.indices { remotes[index].due = now; remotes[index].sent = 0; remotes[index].roundTrip = nil }
        resetTargetOrder()
    }

    private func resetTargetOrder() {
        cursor = 0
        preferredTargets.removeAll(keepingCapacity: true)
        otherTargets.removeAll(keepingCapacity: true)
        for remote in remotes {
            if remote.address.isPublicTarget { preferredTargets.append(remote.address) }
            else { otherTargets.append(remote.address) }
        }
        preferredCursor = 0; otherCursor = 0
        lastPreferredCheck = -.infinity; preferPublic = true
    }

    // Reuse the original round-robin time slots and packet limits. Until the first
    // verified reply, split slots between public and other addresses when LAN or
    // tunnel candidates would otherwise crowd out a sparse public mapping.
    private func targetForSlot(_ index: Int, now: TimeInterval) -> RelayPeerAddress {
        guard !preferredTargets.isEmpty, preferredTargets.count < otherTargets.count,
              !remotes.contains(where: { $0.roundTrip != nil }) else { return remotes[index].address }
        if preferPublic, now - lastPreferredCheck >= 0.1 - 0.000001 {
            let target = preferredTargets[preferredCursor]
            preferredCursor = (preferredCursor + 1) % preferredTargets.count
            lastPreferredCheck = now; preferPublic = false
            return target
        }
        let target = otherTargets[otherCursor]
        otherCursor = (otherCursor + 1) % otherTargets.count
        preferPublic = true
        return target
    }

    // One check per tick across all candidates keeps punching near 20 packets per second.
    private func dueCheck(_ now: TimeInterval) -> [Action] {
        guard !remotes.isEmpty else { return [] }
        let interval = max(0.1, timing.tick * Double(remotes.count))
        let limit = Int((timing.attempt / interval).rounded(.up))
        for pass in 0..<2 {
            for offset in 0..<remotes.count {
                let index = (cursor + offset) % remotes.count
                guard (pass == 0) == (remotes[index].roundTrip == nil),
                      remotes[index].due <= now, remotes[index].sent < limit else { continue }
                remotes[index].due = now + interval; remotes[index].sent += 1
                cursor = (index + 1) % remotes.count
                return check(targetForSlot(index, now: now), now, keepalive: false)
            }
        }
        return []
    }

    private func check(_ target: RelayPeerAddress?, _ now: TimeInterval, keepalive: Bool) -> [Action] {
        let id = nextTransaction()
        var payload = Data(); payload.put(id)
        guard let packet = seal(.check, payload, viaRelay: target == nil) else { return [] }
        if pending.count >= 128, let oldest = pending.min(by: { $0.value.sent < $1.value.sent }) { pending.removeValue(forKey: oldest.key) }
        if target != nil, !keepalive, state == .checking { round.checksIssued += 1 }
        pending[id] = Pending(target: target, sent: now, keepalive: keepalive)
        return [target.map { .send(packet, $0) } ?? .sendViaRelay(packet)]
    }

    private func expirePending(_ now: TimeInterval) {
        for (id, entry) in pending where now - entry.sent > 1 {
            pending.removeValue(forKey: id)
            guard entry.keepalive else { continue }
            if entry.target == nil { Self.record(&relaySamples, false, limit: 20) } else { Self.record(&directSamples, false, limit: 40) }
        }
    }

    private func verified(_ address: RelayPeerAddress) -> Bool {
        selected == address || remotes.contains { $0.address == address && $0.roundTrip != nil }
    }

    // A new source gets at most one reply per incoming packet. It enters the timed
    // probe schedule only after answering a challenge sent to that address.
    private func newChallenge(to source: RelayPeerAddress, now: TimeInterval) -> [Action]? {
        guard !pending.values.contains(where: { $0.target == source }) else { return nil }
        return check(source, now, keepalive: false)
    }

    private func indexForVerifiedRemote(_ address: RelayPeerAddress, now: TimeInterval) -> Int? {
        if let index = remotes.firstIndex(where: { $0.address == address }) { return index }
        if remotes.count == Self.maximumRemotes {
            let replaceable = remotes.indices.filter { remotes[$0].kind == .prflx && remotes[$0].address != selected }
            guard let oldest = replaceable.min(by: { remotes[$0].lastReply < remotes[$1].lastReply }) else { return nil }
            remotes.remove(at: oldest)
        }
        remotes.append(Remote(address: address, kind: .prflx, due: now))
        return remotes.count - 1
    }

    private func releaseNotice(to previous: RelayPeerAddress? = nil) -> [Action] {
        var actions = seal(.release, Data(), viaRelay: true).map { [Action.sendViaRelay($0)] } ?? []
        if let target = previous ?? selected, let packet = seal(.release, Data(), viaRelay: false) { actions.append(.send(packet, target)) }
        return actions
    }

    private func setState(_ next: RelayPeerPathState) -> [Action] {
        guard next != state else { return [] }
        lastProbeSummary = nil
        if next == .checking {
            round = RelayPeerProbeSummary()
        } else if state == .checking {
            round.outcome = next
            round.targets = remotes.count
            round.targetsIPv6 = remotes.filter { IPv4Address($0.address.host) == nil }.count
            round.predictedTargets = predictedTargets
            round.observedIPv4 = observedIPv4
            round.observedIPv6 = observedIPv6
            round.remoteMapping = remoteMapping
            round.remotePortStep = remotePortStep
            lastProbeSummary = round
        }
        state = next
        return [.state(next)]
    }

    private func nextTransaction() -> UInt64 {
        // A paired peer can observe earlier IDs. Its next challenge must still be unpredictable.
        var id: UInt64
        repeat { id = UInt64.random(in: 1...UInt64.max) } while pending[id] != nil
        return id
    }

    private static func transaction(_ payload: Data) -> UInt64? {
        guard payload.count == 8 else { return nil }
        var reader = ByteReader(payload)
        return try? reader.take()
    }

    private static func slower(_ direct: TimeInterval, than relay: TimeInterval) -> Bool {
        direct > relay + max(0.02, relay * 0.3)
    }

    private static func smooth(_ current: TimeInterval?, _ sample: TimeInterval) -> TimeInterval {
        current.map { $0 * 0.75 + sample * 0.25 } ?? sample
    }

    private static func record(_ samples: inout [Bool], _ value: Bool, limit: Int) {
        samples.append(value)
        if samples.count > limit { samples.removeFirst(samples.count - limit) }
    }

    private static func loss(_ samples: [Bool]) -> Double {
        samples.isEmpty ? 0 : Double(samples.filter { !$0 }.count) / Double(samples.count)
    }

    static func isDirectCheck(_ packet: Data) -> Bool {
        packet.count >= overhead && packet[packet.startIndex + 5] == Kind.check.rawValue
    }

    // MARK: Wire format
    // "QDP1", sender side, kind (high bit: carried inside the relay stream), sequence, lease ID,
    // payload length, payload, HMAC-SHA256. The fixed 64-byte overhead matches relay datagrams.

    private func seal(_ kind: Kind, _ payload: Data, viaRelay: Bool) -> Data? {
        guard payload.count <= Self.maximumPayloadBytes else { return nil }
        let sequence: UInt64
        if viaRelay {
            guard relaySequence < .max else { return nil }
            relaySequence += 1; sequence = relaySequence
        } else {
            guard directSequence < .max else { return nil }
            directSequence += 1; sequence = directSequence
        }
        var data = Data(capacity: Self.overhead + payload.count)
        data.append(Self.magic)
        data.append(side); data.append(kind.rawValue | (viaRelay ? 0x80 : 0))
        data.put(sequence); data.append(leaseID); data.put(UInt16(payload.count)); data.append(payload)
        data.append(contentsOf: HMAC<SHA256>.authenticationCode(for: data, using: sendKey))
        return data
    }

    private func open(_ data: Data, viaRelay: Bool) -> (Kind, Data)? {
        guard data.count >= Self.overhead, data.count <= Self.overhead + Self.maximumPayloadBytes, Self.isPeerPacket(data) else { return nil }
        let tagStart = data.endIndex - 32
        let body = data[data.startIndex..<tagStart]
        guard HMAC<SHA256>.isValidAuthenticationCode(data[tagStart...], authenticating: body, using: receiveKey) else { return nil }
        var reader = ByteReader(body)
        guard (try? reader.skip(4)) != nil, let sender: UInt8 = try? reader.take(), let flags: UInt8 = try? reader.take(),
              let sequence: UInt64 = try? reader.take(), let lease = try? reader.bytes(16), let length: UInt16 = try? reader.take(),
              sender == 1 - side, lease == leaseID, Int(length) == reader.remaining, (flags & 0x80 != 0) == viaRelay,
              let kind = Kind(rawValue: flags & 0x7f), let payload = try? reader.bytes(Int(length)) else { return nil }
        let fresh = viaRelay ? relayReplay.accept(sequence) : directReplay.accept(sequence)
        return fresh ? (kind, payload) : nil
    }
}
