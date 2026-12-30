import Foundation
import QuietDeskCore

struct WireSamples: Codable, Equatable {
    let legacyHello: [UInt8]
    let unknownFieldHello: [UInt8]
    let legacyFirstFrame: [UInt8]
    let legacyAcknowledgement: [UInt8]
    let offer: [UInt8]

    private static func fixtureHello(name: String = "RWP-01") -> Hello {
        Hello(name: name, width: 32, height: 32, settings: .init(longestEdge: 1920, framesPerSecond: 30, megabits: 8),
              canControl: false, inputActions: nil, clipboardSync: nil, liveSettings: nil,
              controlStatusUpdates: nil, extendedVideoSettings: nil)
    }

    static func checkHelloLimit() throws {
        let baseline = try Wire.json(.hello, fixtureHello(name: ""))
        let maximumName = String(repeating: "a", count: Wire.maximumControlBytes - baseline.payload.count)
        let announcement = try fixtureHello(name: maximumName).announceCapabilities()
        let legacy = try Wire.readJSON(Hello.self, announcement.message.payload)
        try checkWire(legacy.name == maximumName && !announcement.advertised && legacy.capabilityNegotiationV1 == nil,
                      "The capability advertisement displaced a valid legacy Hello")
    }

    static func swift(firstFrame: VideoPacket) throws -> Self {
        let hello = fixtureHello()
        let sorted = JSONEncoder()
        sorted.outputFormatting = .sortedKeys
        let payload = try sorted.encode(hello)
        guard var future = try JSONSerialization.jsonObject(with: payload) as? [String: Any] else {
            throw DeskError.invalid("Could not generate the Hello fixture")
        }
        future["futureExample"] = true
        let futurePayload = try JSONSerialization.data(withJSONObject: future, options: [.sortedKeys])
        var acknowledgement = Data()
        acknowledgement.put(firstFrame.sequence)
        return try Self(legacyHello: Array(Message(.hello, payload).framed()),
                        unknownFieldHello: Array(Message(.hello, futurePayload).framed()),
                        legacyFirstFrame: Array(Message(.video, firstFrame.encode()).framed()),
                        legacyAcknowledgement: Array(Message(.acknowledgement, acknowledgement).framed()),
                        offer: Array(SessionCapabilities.viewer(hostAdvertised: true, local: [.textChat]).initialOffer()!.framed()))
    }

    static func read(_ file: URL) throws -> Self {
        try JSONDecoder().decode(Self.self, from: Data(contentsOf: file))
    }

    func check() throws {
        for bytes in [legacyHello, unknownFieldHello] {
            let message = try Self.decode(bytes, kind: .hello)
            let hello = try Wire.readJSON(Hello.self, message.payload)
            try hello.validate()
            try checkWire(hello.name == "RWP-01" && hello.canControl == false && hello.clipboardSync == nil
                          && hello.capabilityNegotiationV1 == nil, "Legacy Hello changed")
        }
        let frame = try VideoPacket.decode(Self.decode(legacyFirstFrame, kind: .video).payload)
        try checkWire(frame.codec == .h264 && frame.hasParameterSets, "Missing legacy H.264 keyframe")
        var acknowledgement = ByteReader(try Self.decode(legacyAcknowledgement, kind: .acknowledgement).payload)
        let sequence: UInt32 = try acknowledgement.take()
        try checkWire(sequence == frame.sequence && acknowledgement.remaining == 0, "Legacy first-frame credit changed")
        try checkWire(try Self.decode(offer, kind: .capabilityOffer).payload == Data([0, 1]), "Text chat capability number changed")
    }

    private static func decode(_ bytes: [UInt8], kind: MessageKind) throws -> Message {
        var reader = ByteReader(Data(bytes))
        let size: UInt32 = try reader.take()
        try checkWire(size == reader.remaining, "Unexpected frame length")
        let message = try Wire.decodeBody(reader.bytes(Int(size)))
        try checkWire(message.kind == kind, "Unexpected frame kind")
        return message
    }
}

private func checkWire(_ condition: @autoclosure () throws -> Bool, _ reason: String) throws {
    guard try condition() else { throw DeskError.invalid(reason) }
}

struct CapabilityVector: Decodable {
    let name: String
    let enabled: Bool
    let offers: [[UInt8]]
    let error: CapabilityNegotiationError?
    let negotiated: [UInt16]
    let authorizations: [Authorization]

    struct Authorization: Decodable {
        let viewerAllows: Bool
        let hostAllows: Bool
        let permitsChat: Bool
    }

    func check() throws {
        var session = SessionCapabilities.viewer(hostAdvertised: enabled, local: [.textChat])
        var actual: CapabilityNegotiationError?
        do {
            for payload in offers { try session.receive(Data(payload)) }
        } catch let error as CapabilityNegotiationError {
            actual = error
        }
        try checkWire(actual == error, "\(name): unexpected error")
        try checkWire(session.negotiated.map(\.rawValue).sorted() == negotiated, "\(name): unexpected intersection")
        for authorization in authorizations {
            try checkWire(session.permits(.textChat, hostAllows: authorization.hostAllows, viewerAllows: authorization.viewerAllows) == authorization.permitsChat,
                          "\(name): capability influenced chat consent")
        }
    }
}

/// The Rust codec consumes the same records. All identities and display
/// completions are fixtures, independent of the normal desktop session.
struct DesktopTransitionVectors: Decodable {
    let sessionID: UUID
    let mediaSessionID: UUID
    let rows: [Row]

    struct Row: Decodable {
        let surfaceEpoch: UInt64
        let revision: UInt64
        let transportEpoch: UInt32?
        let codecEpoch: UInt32?
        let requestHex: String
        let receiptHex: String

        func bytes(_ hex: String) throws -> Data {
            var bytes = Data()
            var rest = hex[...]
            while !rest.isEmpty {
                guard rest.count >= 2, let byte = UInt8(rest.prefix(2), radix: 16) else {
                    throw DeskError.invalid("Invalid transition vector")
                }
                bytes.append(byte)
                rest = rest.dropFirst(2)
            }
            return bytes
        }
    }

    func check() throws {
        typealias Viewer = DesktopTransitionViewer
        let both: Set<SessionCapability> = [.sessionPermissions, .desktopTransitionV1]
        var host = SessionCapabilities.host(local: both)
        var viewer = SessionCapabilities.viewer(hostAdvertised: true, local: both)
        let expires = ContinuousClock.now + .seconds(60)
        func make(_ caps: SessionCapabilities) -> Viewer? {
            Viewer(capabilities: caps, sessionID: sessionID, expires: expires, waitLimit: .seconds(10))
        }
        try checkWire(make(viewer) == nil, "Unnegotiated viewer admitted")
        guard let offer = viewer.initialOffer(), let reply = try host.receive(offer.payload) else {
            throw DeskError.invalid("Missing desktop transition offer")
        }
        try viewer.receive(reply.payload)
        try checkWire(make(host) == nil, "A host accepted a viewer role")
        for only in both {
            var partial = SessionCapabilities.viewer(hostAdvertised: true, local: [only])
            try partial.receive(reply.payload)
            try checkWire(make(partial) == nil, "Partial negotiation admitted")
        }
        guard let display = make(viewer), rows.count == 3 else { throw DeskError.invalid("Missing transition fixture") }
        let binding = SessionPermissionBinding(sessionID: sessionID, actorID: "fixture", targetID: "fixture")
        let gate = SessionPermissionGate(binding: binding, permissions: [], deadline: expires)
        func snapshot(_ grants: SessionPermission) throws -> Message {
            _ = gate.replace(grants)
            guard let message = try gate.snapshot.message(using: host) else { throw DeskError.invalid("Missing snapshot") }
            return message
        }
        let initial = try snapshot([])
        try checkWire(try display.receive(initial) == .awaitingSource(1), "Expected a blank first source")
        var previous: (Viewer.Stamp, MediaStreamID)?
        var lastClear: Viewer.Request?
        for row in rows {
            let observed: Viewer.Change
            if let transport = row.transportEpoch, let codec = row.codecEpoch {
                let stream = MediaStreamID(sessionID: mediaSessionID, transportEpoch: transport, codecEpoch: codec)
                let header = MediaFrameHeader(stream: stream, frameID: 1, isIDR: true)
                let view = try snapshot(.view)
                guard case let .viewOnly(stamp) = try display.receive(view) else { throw DeskError.invalid("Expected view only") }
                try checkWire(!display.allowsInput(stamp, stream: stream), "Input before presentation")
                if let (_, old) = previous {
                    let late = MediaFrameHeader(stream: old, frameID: 1, isIDR: true)
                    try checkWire(!display.committed(stamp, header: late), "Retired media was accepted")
                } else {
                    let request = try row.bytes(row.requestHex)
                    var emptyNonce = request
                    emptyNonce.replaceSubrange(33..<49, with: Data(count: 16))
                    for bad in [Data(request.dropLast()), request + Data([0]), emptyNonce, try row.bytes(row.receiptHex)] {
                        guard let test = make(viewer) else { throw DeskError.invalid("Test admission failed") }
                        _ = try test.receive(initial)
                        _ = try test.receive(view)
                        try checkWire(test.committed(stamp, header: header), "Fixture commit failed")
                        let unexpected = try? test.receive(Message(.desktopTransition, bad))
                        try checkWire(unexpected == nil && test.phase == .ended, "Malformed request retained rights")
                    }
                }
                try checkWire(display.committed(stamp, header: header), "Commit failed")
                observed = .present(header)
            } else {
                guard case .clearing = try display.receive(snapshot([])), let (old, stream) = previous else {
                    throw DeskError.invalid("Expected an explicit clear")
                }
                try checkWire(!display.allowsInput(old, stream: stream), "Queued input survived a clear")
                observed = .clear
            }
            let request = Message(.desktopTransition, try row.bytes(row.requestHex))
            guard case let .confirm(work) = try display.receive(request) else { throw DeskError.invalid("Missing display request") }
            try checkWire(work.stamp.revision == row.revision && work.stamp.surfaceEpoch == row.surfaceEpoch, "Stamp changed")
            if let lastClear {
                try checkWire(display.completed(lastClear, observed: .clear) == nil, "Late callback consumed the request")
            }
            if case .present = observed {
                try checkWire(display.completed(work, observed: .clear) == nil, "Clear confirmed a frame")
            }
            guard let message = display.completed(work, observed: observed) else { throw DeskError.invalid("Missing receipt") }
            let expected = try row.bytes(row.receiptHex)
            try checkWire(message.kind == .desktopTransition && message.payload == expected, "Receipt bytes changed")
            try checkWire(display.completed(work, observed: observed) == nil, "Repeated receipt")
            if case let .present(header) = observed {
                guard case let .interactive(stamp) = try display.receive(snapshot([.view, .input])) else {
                    throw DeskError.invalid("Missing input grant")
                }
                try checkWire(display.allowsInput(stamp, stream: header.stream), "Current input rejected")
                if let (retired, stream) = previous {
                    try checkWire(!display.allowsInput(retired, stream: header.stream), "Stale permission was accepted")
                    try checkWire(!display.allowsInput(stamp, stream: stream), "Stale stream was accepted")
                }
                previous = (stamp, header.stream)
            } else {
                lastClear = work
            }
        }
        try checkWire(try display.receive(snapshot([])) == .ended && display.deadline == nil, "End retained input")
    }
}
