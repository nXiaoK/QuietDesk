import Foundation
import QuietDeskCore

func runMediaSessionProtocolChecks() {
    run("Media transactions bind every step to both epochs, the transaction and the selected path") {
        let id = UUID(), session = UUID()
        let stream = MediaStreamID(sessionID: session, transportEpoch: 3, codecEpoch: 2)
        var pending = MediaSession.Transaction(id: id, stream: stream, path: .udp, started: 4)
        try check(pending.matches(id: id, stream: stream, path: .udp), "Current route rejected")
        for other in [MediaStreamID(sessionID: UUID(), transportEpoch: 3, codecEpoch: 2),
                      MediaStreamID(sessionID: session, transportEpoch: 2, codecEpoch: 2),
                      MediaStreamID(sessionID: session, transportEpoch: 3, codecEpoch: 1)] {
            try check(!pending.matches(id: id, stream: other, path: .udp), "Another stream confirmed the switch")
        }
        try check(!pending.matches(id: UUID(), stream: stream, path: .udp)
                  && !pending.matches(id: id, stream: stream, path: .tcp), "Wrong transaction or transport")
        pending.stage = .ready
        try check(pending.acceptsViewerReady && !pending.acceptsDecodedReady, "Normal ready state")
        pending.fast = true
        pending.livenessFrom = 4
        try check(!pending.acceptsViewerReady && !pending.beginFastFrame(lastAnsweredAt: 3.99), "Bypassed fresh echo")
        try check(pending.beginFastFrame(lastAnsweredAt: 4) && !pending.beginFastFrame(lastAnsweredAt: 5),
                  "Duplicate recovery frame")
        pending.frameSubmitted = true
        try check(!pending.acceptsDecodedReady, "Fast transaction entered a normal commit")
        pending.fast = false
        try check(pending.acceptsDecodedReady, "Ordinary decode confirmation rejected")
    }
    run("Media fast recovery repeats at bounded intervals only until an answer or first pending frame") {
        let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 2, codecEpoch: 2)
        var pending = MediaSession.Transaction(id: UUID(), stream: stream, path: .udp, started: 1)
        pending.fast = true
        pending.stage = .ready
        try check(!pending.shouldRepeat(at: 2, pendingFrames: 0), "Unordered datagram overtook a control-only prepare")
        pending.sentRequest(at: 2)
        try check(!pending.shouldRepeat(at: 2.049, pendingFrames: 0) && pending.shouldRepeat(at: 2.051, pendingFrames: 0)
                  && !pending.shouldRepeat(at: 2.2, pendingFrames: 1)
                  && !pending.shouldRepeat(at: 2.2, pendingFrames: nil), "Retry gate changed")
        pending.hostReady = true
        try check(!pending.shouldRepeat(at: 3, pendingFrames: 0), "Repeated after host answer")
        pending.hostReady = false
        for i in 2...20 {
            try check(pending.shouldRepeat(at: Double(i + 1), pendingFrames: 0), "Stopped before the request cap")
            pending.sentRequest(at: Double(i + 1))
        }
        try check(!pending.shouldRepeat(at: 30, pendingFrames: 0), "Exceeded request cap")
    }
    run("Media switch diagnostic codes are optional, bounded and confined to prepare") {
        let id = UUID(uuidString: "12345678-1234-5678-9abc-def012345678")!
        try check(MediaPathDiagnostic.connectionID(for: id) == 829710127, "Cross-platform session trace changed")
        func prepare(_ code: Int?) throws -> MediaControl {
            let message = try MediaControl(.prepare, sessionID: id, transactionID: UUID(), transportEpoch: 1,
                                           codecEpoch: 1, path: "udp", switchCause: code).message()
            return try MediaControl.read(message.payload)
        }
        try check(prepare(nil).switchCause == nil, "Legacy preparation gained a reason")
        let causes: [MediaSwitchCause] = [.initial, .recovery, .retry, .auxiliaryClosed, .relayHandshakeTimeout, .invalidDatagram]
        for cause in causes + MediaPathReason.allCases.map(MediaSwitchCause.policy) {
            let observed = try prepare(cause.diagnosticCode)
            try check(observed.switchCause.flatMap(MediaSwitchCause.init(diagnosticCode:)) == cause, "Lost switch cause")
        }
        try check(prepare(255).switchCause.flatMap(MediaSwitchCause.init(diagnosticCode:)) == nil, "Unknown cause became policy")
        try rejects("Out of bounds reason") { _ = try prepare(256) }
        try rejects("Invalid reason") { _ = try prepare(0) }
        try rejects("Unexpected reason") { try MediaControl(.request, switchCause: 14).validate() }
    }
    run("Screen scroll patches require explicit request and offer and leave legacy messages unchanged") {
        let legacy = try MediaControl(.request).message()
        try check(MediaControl.read(legacy.payload).scrollPatchV1 == nil
                  && !String(decoding: legacy.payload, as: UTF8.self).contains("scrollPatchV1"), "Legacy opted into patches")
        let request = try MediaControl(.request, scrollPatchV1: true).message()
        try check(MediaControl.read(request.payload).scrollPatchV1 == true, "Missing patch request")
        let key = Data(repeating: 0, count: 32)
        let offer = try MediaControl(.offer, sessionID: UUID(), token: key, datagramKey: key, scrollPatchV1: true).message()
        try check(MediaControl.read(offer.payload).scrollPatchV1 == true, "Missing patch offer")
        try rejects("Patch negotiation outside request/offer") {
            try MediaControl(.stats, sessionID: UUID(), encodeMilliseconds: 1, scrollPatchV1: true).validate()
        }
    }
    run("Mapping activity is optional and confined to host media stats") {
        struct LegacyStats: Decodable {
            let operation: String
            let sessionID: UUID
            let encodeMilliseconds: Double
        }
        let session = UUID()
        let old = try MediaControl(.stats, sessionID: session, encodeMilliseconds: 4).message()
        try check(MediaControl.read(old.payload).mappedTransfer == nil, "Legacy stats reported mapping activity")
        for state in [MappedTransferState.transferring, .waitingForVideoCredit] {
            let report = try MediaControl(.stats, sessionID: session, encodeMilliseconds: 4, mappedTransfer: state).message()
            try check(MediaControl.read(report.payload).mappedTransfer == state, "Mapping evidence changed in transit")
            let legacy = try JSONDecoder().decode(LegacyStats.self, from: report.payload)
            try check(legacy.operation == "stats" && legacy.sessionID == session && legacy.encodeMilliseconds == 4,
                      "Mapping evidence changed fields read by older viewers")
        }
        try rejects("Accepted mapping evidence outside stats") {
            try MediaControl(.request, mappedTransfer: .waitingForVideoCredit).validate()
        }
    }
    run("Media capability is optional and old message numbers remain stable") {
        let original = Hello(name: "legacy", width: 1920, height: 1080, settings: .init(), canControl: true)
        let decoded = try Wire.readJSON(Hello.self, JSONEncoder().encode(original))
        try check(decoded.mediaTransportV1 == nil, "Legacy hello enabled media transport")
        try check(decoded.relayTransportV1 == nil && decoded.relayDeviceID == nil, "Legacy hello enabled relay routing")
        let modern = Hello(name: "modern", width: 1920, height: 1080, settings: .init(), canControl: true, mediaTransportV1: true)
        try check(Wire.readJSON(Hello.self, JSONEncoder().encode(modern)).mediaTransportV1 == true, "Capability was lost")
        try check(MessageKind.hello.rawValue == 1 && MessageKind.sessionPauseResult.rawValue == 25,
                  "Existing wire identifiers changed")
        try check(MessageKind.mediaControl.rawValue == 26, "Media identifiers overlap existing messages")
    }
    run("Media negotiation rejects invalid credentials and incomplete switch transactions") {
        try MediaControl(.request).validate()
        let session = UUID(), token = Data(repeating: 0x51, count: 32)
        let offer = MediaControl(.offer, sessionID: session, token: token, datagramKey: token)
        try check(MediaControl.read(offer.message().payload).sessionID == session, "Offer changed")
        try rejects("Accepted a short media secret") {
            try MediaControl(.offer, sessionID: session, token: token, datagramKey: Data([1])).validate()
        }
        try rejects("Accepted a control-role auxiliary binding") {
            try MediaControl(.bind, sessionID: session, token: token, role: .control).validate()
        }
        try rejects("Accepted a switch without a transaction") {
            try MediaControl(.prepare, sessionID: session, transportEpoch: 1, codecEpoch: 1, path: "udp").validate()
        }
        try rejects("Accepted an unknown media path") {
            try MediaControl(.prepare, sessionID: session, transactionID: UUID(), transportEpoch: 1, codecEpoch: 1, path: "other").validate()
        }
        try MediaControl(.stats, sessionID: session, encodeMilliseconds: 4.2).validate()
        try MediaControl(.stats, sessionID: session, encodeMilliseconds: 4.2, deliveryMilliseconds: 180).validate()
        for delivery in [-1, .nan, .infinity, 60_001] {
            try rejects("Invalid delivery growth was accepted") {
                try MediaControl(.stats, sessionID: session, encodeMilliseconds: 4, deliveryMilliseconds: delivery).validate()
            }
        }
        try rejects("Delivery growth outside stats was accepted") {
            try MediaControl(.recover, sessionID: session, transportEpoch: 1, codecEpoch: 1, deliveryMilliseconds: 10).validate()
        }
        // An older viewer decodes stats with the new field and still sees a valid encode figure.
        let encoded = try JSONEncoder().encode(MediaControl(.stats, sessionID: session, encodeMilliseconds: 4.2, deliveryMilliseconds: 180))
        try check(String(decoding: encoded, as: UTF8.self).contains("encodeMilliseconds"), "Stats lost the field older viewers require")
        let idleStats = MediaControl(.stats, sessionID: session, encodeMilliseconds: 0, deliveryMilliseconds: 195, encodeIdle: true)
        try idleStats.validate()
        let decodedIdle = try MediaControl.read(idleStats.message().payload)
        try check(decodedIdle.encodeIdle == true && decodedIdle.deliveryMilliseconds == 195 && decodedIdle.encodeMilliseconds == 0,
                  "Idle encode delivery stats changed in transit")
        try rejects("Accepted encodeIdle outside stats") {
            try MediaControl(.recover, sessionID: session, transportEpoch: 1, codecEpoch: 1, encodeIdle: true).validate()
        }
        try rejects("Accepted non-finite encoder data") {
            try MediaControl(.stats, sessionID: session, encodeMilliseconds: .infinity).validate()
        }
        try rejects("Accepted media failure on an unrelated operation") {
            try MediaControl(.stats, sessionID: session, mediaFailure: true, encodeMilliseconds: 4).validate()
        }
    }
    run("Relay media capability and delivery hints remain optional and operation-scoped") {
        let session = UUID(), device = UUID()
        let hello = Hello(name: "relay", width: 1920, height: 1080, settings: .init(), canControl: true,
                          relayTransportV1: true, relayDeviceID: device)
        try check(Wire.readJSON(Hello.self, JSONEncoder().encode(hello)).relayDeviceID == device, "Relay identity changed")
        try check(MediaControl.read(MediaControl(.request).message().payload).relayRouting == nil, "Default request changed")
        try check(MediaControl.read(MediaControl(.request, relayRouting: true).message().payload).relayRouting == true, "Capability lost")
        try check(MediaControl.read(MediaControl(.request).message().payload).mediaProbeV1 == nil, "Changed legacy challenge capability")
        try check(MediaControl.read(MediaControl(.request, mediaProbeV1: true).message().payload).mediaProbeV1 == true,
                  "Media-sized challenge capability lost")
        try rejects("Allowed a probe capability on a transaction") {
            try MediaControl(.recover, sessionID: session, transportEpoch: 1, codecEpoch: 1, mediaProbeV1: true).validate()
        }
        try MediaControl(.recover, sessionID: session, transportEpoch: 1, codecEpoch: 1, mediaFailure: true).validate()
        try rejects("Allowed relay capability on a transaction") {
            try MediaControl(.recover, sessionID: session, transportEpoch: 1, codecEpoch: 1, relayRouting: true).validate()
        }
    }
    run("Decoder-aware credits are an optional viewer request on top of the dynamic frame window") {
        struct PreviousRequest: Decodable {
            let operation: String
            let dynamicFrameWindow: Bool
            let receiveFrameWindow: Int
        }
        let legacy = try MediaControl(.request, receiveFrameWindow: 6, dynamicFrameWindow: true).message()
        try check(MediaControl.read(legacy.payload).decodeWindowV1 == nil && !String(decoding: legacy.payload, as: UTF8.self).contains("decodeWindowV1"),
                  "A legacy request opted in to decoder-aware credits")
        let windows = try MediaControl.read(Data(#"{"operation":"request","receiveFrameWindow":6,"dynamicFrameWindow":true,"decodeWindowV1":true}"#.utf8))
        try check(windows.decodeWindowV1 == true, "The Windows opt-in was lost")
        let previous = try JSONDecoder().decode(PreviousRequest.self, from: windows.message().payload)
        try check(previous.operation == "request" && previous.dynamicFrameWindow && previous.receiveFrameWindow == 6, "Legacy frame negotiation changed")
        try rejects("Accepted decoder-aware credits without dynamic support") {
            try MediaControl(.request, decodeWindowV1: true).validate()
        }
        try rejects("Accepted a decoder credit request in an offer") {
            let token = Data(repeating: 7, count: 32)
            try MediaControl(.offer, sessionID: UUID(), token: token, datagramKey: token, dynamicFrameWindow: true, decodeWindowV1: true).validate()
        }
    }
    run("A media request can opt in to marked repairs and legacy requests omit the capability") {
        let legacy = try MediaControl.read(Data(#"{"operation":"request"}"#.utf8))
        let modern = try MediaControl.read(MediaControl(.request, markedRepairs: true, datagramInteractive: true,
                                                        dynamicFrameWindow: true, parityFEC: true, blockFEC: true).message().payload)
        try check(legacy.markedRepairs == nil && legacy.datagramInteractive == nil
                  && legacy.dynamicFrameWindow == nil && legacy.parityFEC == nil && legacy.blockFEC == nil
                  && modern.markedRepairs == true && modern.datagramInteractive == true
                  && modern.dynamicFrameWindow == true && modern.parityFEC == true && modern.blockFEC == true,
                  "Lost the viewer's repair, interactive datagram, dynamic window, parity FEC or block FEC capability")
        let session = UUID(), token = Data(repeating: 0x33, count: 32)
        let offer = try MediaControl.read(MediaControl(.offer, sessionID: session, token: token, datagramKey: token,
                                                       datagramInteractive: true, dynamicFrameWindow: true, parityFEC: true, blockFEC: true).message().payload)
        try check(offer.datagramInteractive == true && offer.dynamicFrameWindow == true && offer.parityFEC == true && offer.blockFEC == true,
                  "Lost offer datagramInteractive, dynamicFrameWindow, parityFEC or blockFEC capability")
        try rejects("Allowed datagramInteractive outside request/offer") {
            try MediaControl(.recover, sessionID: session, transportEpoch: 1, codecEpoch: 1, datagramInteractive: true).validate()
        }
        try rejects("Allowed dynamicFrameWindow outside request/offer") {
            try MediaControl(.recover, sessionID: session, transportEpoch: 1, codecEpoch: 1, dynamicFrameWindow: true).validate()
        }
        try rejects("Allowed parityFEC outside request/offer") {
            try MediaControl(.recover, sessionID: session, transportEpoch: 1, codecEpoch: 1, parityFEC: true).validate()
        }
        try rejects("Allowed blockFEC outside request/offer") {
            try MediaControl(.recover, sessionID: session, transportEpoch: 1, codecEpoch: 1, blockFEC: true).validate()
        }
        // The FEC frame limit is the viewer's own statement: optional, positive and only in its request.
        let limited = try MediaControl.read(MediaControl(.request, blockFEC: true, fecFragmentLimit: 4_096).message().payload)
        try check(legacy.fecFragmentLimit == nil && modern.fecFragmentLimit == nil && limited.fecFragmentLimit == 4_096,
                  "Lost or invented the viewer's FEC frame limit")
        try rejects("Allowed fecFragmentLimit outside the request") {
            try MediaControl(.offer, sessionID: session, token: token, datagramKey: token, fecFragmentLimit: 4_096).validate()
        }
        try rejects("Allowed a non-positive fecFragmentLimit") { try MediaControl(.request, fecFragmentLimit: 0).validate() }
        // Fast recovery is negotiated in request/offer, and only a prepare can use it.
        let fastRequest = try MediaControl.read(MediaControl(.request, fastRecovery: true).message().payload)
        let fastOffer = try MediaControl.read(MediaControl(.offer, sessionID: session, token: token, datagramKey: token,
                                                           fastRecovery: true).message().payload)
        let fastPrepare = try MediaControl.read(MediaControl(.prepare, sessionID: session, transactionID: UUID(), transportEpoch: 2,
                                                             codecEpoch: 2, path: "udp", fast: true).message().payload)
        try check(legacy.fastRecovery == nil && modern.fastRecovery == nil && offer.fastRecovery == nil
                  && fastRequest.fastRecovery == true && fastOffer.fastRecovery == true && fastPrepare.fast == true,
                  "Lost or invented the fast recovery capability")
        try rejects("Allowed fastRecovery outside request/offer") {
            try MediaControl(.recover, sessionID: session, transportEpoch: 1, codecEpoch: 1, fastRecovery: true).validate()
        }
        try rejects("Allowed a fast flag outside prepare") {
            try MediaControl(.ready, sessionID: session, transactionID: UUID(), transportEpoch: 2, codecEpoch: 2, path: "udp", fast: true).validate()
        }
        var move = RemoteInput(kind: .move); move.x = 0.25; move.y = 0.75; move.pointerSequence = 42
        try move.validate()
        var zeroSeq = move; zeroSeq.pointerSequence = 0
        try rejects("Accepted zero pointerSequence") { try zeroSeq.validate() }
        var keySeq = RemoteInput(kind: .keyDown); keySeq.keyCode = 1; keySeq.pointerSequence = 1
        try rejects("Accepted pointerSequence on keyboard event") { try keySeq.validate() }
    }
    run("Auxiliary bindings are session-bound, expiring and consumed once per role") {
        let session = UUID(), token = Data(repeating: 0xA6, count: 32)
        var grant = try MediaBindingGrant(sessionID: session, token: token, now: 10)
        let video = MediaControl(.bind, sessionID: session, token: token, role: .video)
        try check(!grant.consume(video, now: .nan), "Non-finite clock accepted")
        try check(!grant.consume(MediaControl(.bind, sessionID: UUID(), token: token, role: .video), now: 11), "Cross-session token accepted")
        try check(!grant.consume(MediaControl(.bind, sessionID: session, token: Data(repeating: 0, count: 32), role: .video), now: 11), "Wrong token consumed grant")
        try check(grant.consume(video, now: 11), "Valid binding was rejected")
        try check(!grant.consume(video, now: 12), "Replayed binding replaced a channel")
        try check(grant.consume(MediaControl(.bind, sessionID: session, token: token, role: .bulk), now: 12), "Independent bulk role was rejected")
        var expired = try MediaBindingGrant(sessionID: session, token: token, now: 10)
        try check(!expired.consume(video, now: 26), "Expired token accepted")
    }
}
