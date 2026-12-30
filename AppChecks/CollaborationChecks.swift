import Foundation
#if canImport(QuietDeskCore)
import QuietDeskCore
#endif

@main
enum CollaborationChecks {
    static let features: Set<SessionCapability> = [.sessionPermissions, .annotation, .penInput, .touchInput, .talkToHost, .talkToViewer]

    static func main() throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1])
        try checkCanvasState(exchangingAt: CommandLine.arguments.contains("--emit") ? root : nil)
        let samples = try fixtures()
        if CommandLine.arguments.contains("--emit") {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys, .prettyPrinted]
            try encoder.encode(samples).write(to: root.appendingPathComponent("swift.json"))
        }
        try check(samples)
        let foreign = try JSONDecoder().decode([String: [UInt8]].self, from: Data(contentsOf: root.appendingPathComponent("rust.json")))
        try check(foreign)
        print("Swift accepted Rust frames and passed collaboration lifecycle checks")
    }

    static func checkCanvasState(exchangingAt directory: URL?) throws {
        struct LegacyVideoState: Codable, Equatable {
            let settings: StreamSettings
            let width: Int
            let height: Int
        }
        let legacy = LegacyVideoState(settings: .automaticDefault, width: 1920, height: 1080)
        let encoder = JSONEncoder()
        let decoder = JSONDecoder()
        let oldPayload = try encoder.encode(legacy)
        let fromLegacy = try decoder.decode(VideoStreamState.self, from: oldPayload)
        try fromLegacy.validate()
        precondition(fromLegacy.canvasGeneration == nil && fromLegacy.canvasBinding == nil)

        let sessionID = UUID(uuidString: "168B7134-4B82-4F10-A3B8-5066A2CD9667")!
        let binding = CursorStreamBinding(.init(sessionID: sessionID, transportEpoch: 2, codecEpoch: 3))
        let current = VideoStreamState(settings: legacy.settings, width: legacy.width, height: legacy.height,
                                       canvasGeneration: 42, canvasBinding: binding)
        let newPayload = try encoder.encode(current)
        let readByLegacy = try decoder.decode(LegacyVideoState.self, from: newPayload)
        let readByCurrent = try decoder.decode(VideoStreamState.self, from: newPayload)
        precondition(readByLegacy == legacy && readByCurrent == current)
        try readByCurrent.validate()
        if let directory {
            let rustPayload = try Data(contentsOf: directory.appendingPathComponent("rust-canvas.json"))
            let foreign = try decoder.decode(VideoStreamState.self, from: rustPayload)
            try foreign.validate()
            precondition(foreign.canvasGeneration == current.canvasGeneration && foreign.canvasBinding == binding)
            let foreignLegacy = try decoder.decode(LegacyVideoState.self, from: rustPayload)
            precondition(foreignLegacy.width == 1920)
            try newPayload.write(to: directory.appendingPathComponent("swift-canvas.json"))
        }
        let generationOnly = VideoStreamState(settings: legacy.settings, width: legacy.width, height: legacy.height,
                                              canvasGeneration: 42)
        let generationOnlyPayload = try encoder.encode(generationOnly)
        let readGenerationOnly = try decoder.decode(VideoStreamState.self, from: generationOnlyPayload)
        precondition(readGenerationOnly.canvasGeneration == 42 && readGenerationOnly.canvasBinding == nil)
        try readGenerationOnly.validate()

        let invalid = VideoStreamState(settings: legacy.settings, width: legacy.width, height: legacy.height,
                                       canvasGeneration: 0)
        var rejectedZero = false
        do { try invalid.validate() } catch { rejectedZero = true }
        precondition(rejectedZero)
    }

    static func fixtures() throws -> [String: [UInt8]] {
        let viewer = SessionCapabilities.viewer(hostAdvertised: true, local: features)
        let point = CollaborationPoint(id: 0, x: 2500, y: 7500)
        let pen = CollaborationPoint(id: 0, x: 2500, y: 7500, pressure: 8000, tiltX: -3000, tiltY: 2000)
        let second = CollaborationPoint(id: 1, x: 10000, y: 0)
        func surface(_ kind: CollaborationSurface, _ sequence: UInt64, _ action: CollaborationUpdate.Action,
                     _ points: [CollaborationPoint], revision: UInt64 = 1, canvas: UInt32 = 1) throws -> Message {
            try CollaborationPacket.surface(kind, .init(revision: revision, sequence: sequence, canvas: canvas, action: action, points: points)).message()
        }
        func control(_ epoch: UInt32, _ action: CollaborationTalkControl.Action) throws -> Message {
            try CollaborationPacket.talkControl(.init(revision: 1, epoch: epoch, action: action)).message()
        }
        func frame(_ epoch: UInt32, _ sequence: UInt64) throws -> Message {
            try CollaborationPacket.talkFrame(revision: 1, .init(epoch: epoch, sequence: sequence, channels: 2,
                                                               opusPayload: Data([0xfc, 0xff, 0xfe]))).message()
        }

        let messages: [String: Message] = try [
            "offer": viewer.initialOffer()!,
            "draw": surface(.annotation, 1, .points, [point]),
            "drawFast": surface(.annotation, 2, .points, [point]),
            "clear": surface(.annotation, 3, .clear, []),
            "oldCanvas": surface(.annotation, 4, .points, [point]),
            "badPoint": Message(.annotationUpdate, Data(#"{"revision":1,"sequence":5,"canvas":2,"action":"points","points":[{"id":0,"x":10001,"y":0}]}"#.utf8)),
            "tooMany": Wire.json(.annotationUpdate, CollaborationUpdate(revision: 1, sequence: 5, canvas: 2,
                                                                       action: .points, points: Array(repeating: point, count: 33))),
            "penBegin": surface(.pen, 1, .begin, [pen]),
            "penUpdate": surface(.pen, 2, .update, [pen]),
            "penAgain": surface(.pen, 3, .begin, [pen]),
            "penEnd": surface(.pen, 4, .end, []),
            "touchBegin": surface(.touch, 1, .begin, [point, second]),
            "touchUpdate": surface(.touch, 2, .update, [second]),
            "touchEnd": surface(.touch, 3, .end, []),
            "start": control(1, .start),
            "frame": frame(1, 1),
            "stop": control(1, .stop),
            "lateFrame": frame(1, 2),
            "newStart": control(2, .start),
            "newFrame": frame(2, 1),
            "staleRevision": surface(.pen, 5, .begin, [pen]),
            "newRevision": surface(.pen, 5, .begin, [pen], revision: 2),
        ]
        return try messages.mapValues { Array(try $0.framed()) }
    }

    static func check(_ samples: [String: [UInt8]]) throws {
        func message(_ key: String) throws -> Message {
            guard let sample = samples[key] else { throw DeskError.invalid(key) }
            var reader = ByteReader(Data(sample))
            let size: UInt32 = try reader.take()
            precondition(size == reader.remaining)
            return try Wire.decodeBody(reader.bytes(Int(size)))
        }

        let legacy = SessionCapabilities.viewer(hostAdvertised: false, local: features)
        precondition(legacy.initialOffer() == nil)
        let offer = try message("offer").payload
        var host = SessionCapabilities.host(local: features)
        let response = try host.receive(offer)!
        precondition(host.negotiated == features)
        var viewer = SessionCapabilities.viewer(hostAdvertised: true, local: [.sessionPermissions, .talkToHost, .penInput])
        try viewer.receive(response.payload)
        let viewerAccess = CollaborationAccess(viewer)
        precondition(viewerAccess.requiredPermission(for: .talkFrame, sending: true) == [.view, .talkToHost])
        precondition(viewerAccess.requiredPermission(for: .talkFrame, sending: false) == nil)
        precondition(viewerAccess.requiredPermission(for: .penUpdate, sending: false) == nil)
        var unimplemented = SessionCapabilities.host(local: [.sessionPermissions])
        try unimplemented.receive(offer)
        precondition(CollaborationAccess(unimplemented).requiredPermission(for: .annotationUpdate, sending: false) == nil)

        let gate = SessionPermissionGate(binding: .init(actorID: "fixture-viewer", targetID: "fixture-host"),
                                         permissions: [.view, .input, .annotate, .pen, .touch, .talkToHost])
        var receiver = CollaborationReceiver(access: CollaborationAccess(host))
        let all = gate.snapshot.permissions
        precondition(receiver.configure(snapshot: gate.snapshot, local: [.view, .annotate], canvas: 1).isEmpty)
        func receive(_ key: String, _ now: UInt64) throws -> [String] {
            precondition(receiver.expire(now: now).isEmpty)
            return try receiver.receive(message(key), now: now).map(label)
        }
        func expect(_ key: String, _ now: UInt64, _ expected: [String] = []) throws {
            let actual = try receive(key, now)
            precondition(actual == expected, "\(key): \(actual)")
        }
        try expect("penBegin", 0)
        try expect("touchBegin", 0)
        try expect("start", 0)
        try expect("draw", 0, ["draw"])
        try expect("drawFast", 1)
        try expect("clear", 2, ["clear"])
        try expect("clear", 3)
        try expect("draw", 30)
        precondition(receiver.configure(snapshot: gate.snapshot, local: all, canvas: 2).isEmpty)
        try expect("oldCanvas", 31)
        for key in ["badPoint", "tooMany"] {
            do {
                _ = try receive(key, 32)
                preconditionFailure("\(key) bypassed validation")
            } catch { }
        }
        precondition(receiver.configure(snapshot: gate.snapshot, local: all, canvas: 1).isEmpty)
        try expect("penBegin", 40, ["pen:1"])
        try expect("touchBegin", 40, ["touch:2"])
        try expect("touchUpdate", 50, ["touch:1"])
        try expect("touchEnd", 51, ["touch:0"])
        precondition(receiver.expire(now: 340).map(label) == ["pen:0"])
        try expect("penUpdate", 341)
        try expect("penAgain", 342, ["pen:1"])
        try expect("penEnd", 343, ["pen:0"])
        try expect("start", 350, ["start:1"])
        try expect("frame", 351, ["play:1"])
        try expect("frame", 369)
        try expect("stop", 370, ["stop"])
        try expect("lateFrame", 371)
        try expect("start", 372)
        try expect("newStart", 410, ["start:2"])
        try expect("stop", 411)
        try expect("newFrame", 412, ["play:1"])
        gate.replace(all.subtracting(.talkToHost))
        precondition(receiver.configure(snapshot: gate.snapshot, local: all, canvas: 1).map(label) == ["stop"])
        try expect("newFrame", 500)
        try expect("staleRevision", 501)
        try expect("newRevision", 502, ["pen:1"])
        precondition(receiver.configure(snapshot: nil, local: [], canvas: 0).map(label) == ["pen:0"])
    }

    static func label(_ effect: CollaborationEffect) -> String {
        switch effect {
        case .draw: "draw"
        case .clear: "clear"
        case let .contacts(surface, points): "\(surface):\(points.count)"
        case .startTalk(let epoch): "start:\(epoch)"
        case .play(let packet): "play:\(packet.sequence)"
        case .stopTalk: "stop"
        }
    }
}
