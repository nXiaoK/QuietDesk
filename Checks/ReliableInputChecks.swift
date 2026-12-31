import Foundation
import QuietDeskCore

/// A viewer and a host joined by a datagram path that loses, delays and reorders, and by an ordered control connection.
private struct ReliableInputLink {
    var sender = ReliableInputSender(maximumDatagramBytes: 1_100)
    let receiver = ReliableInputReceiver()
    var now: TimeInterval = 100
    var loss = 0.0
    var datagramsAvailable = true
    var delivered: [UInt16] = []
    var controlInputs = 0
    var datagrams = 0
    private var seed: UInt64 = 0x9E37_79B9_7F4A_7C15
    private var toHost: [(at: TimeInterval, body: Data)] = []
    private var toViewer: [(at: TimeInterval, sequence: UInt64)] = []
    private var control: [(at: TimeInterval, input: Data)] = []

    private mutating func random() -> Double {
        seed = seed &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        return Double(seed >> 11) / Double(1 << 53)
    }

    private mutating func route(_ outputs: [ReliableInputSender.Output]) {
        for output in outputs {
            switch output {
            case .datagram(let body):
                datagrams += 1
                if random() >= loss { toHost.append((now + 0.01 + random() * 0.01, body)) }
            case .control(let input):
                controlInputs += 1
                control.append((max(now + 0.03, control.last?.at ?? 0), input))
            }
        }
    }

    mutating func press(_ key: UInt16) throws {
        var input = RemoteInput(kind: .keyDown)
        input.keyCode = key
        route(try sender.send(input, now: now, datagramsAvailable: datagramsAvailable))
    }

    mutating func handOff() { route(sender.handOff()) }

    mutating func advance(_ seconds: TimeInterval) throws {
        let end = now + seconds
        while now < end {
            now += 0.005
            for packet in toHost.filter({ $0.at <= now }) {
                for input in try ReliableInputDatagram.decode(packet.body) {
                    receiver.accept(input) { delivered.append($0.keyCode) }
                }
                let encoded = ReliableInputDatagram.encodeAcknowledgement(receiver.acknowledged)
                if random() >= loss {
                    toViewer.append((now + 0.01 + random() * 0.01, try ReliableInputDatagram.decodeAcknowledgement(encoded)))
                }
            }
            toHost.removeAll { $0.at <= now }
            for message in control.filter({ $0.at <= now }) {
                let input = try Wire.readJSON(RemoteInput.self, message.input)
                try input.validate()
                receiver.accept(input) { delivered.append($0.keyCode) }
            }
            control.removeAll { $0.at <= now }
            for acknowledgement in toViewer.filter({ $0.at <= now }) {
                route(sender.acknowledge(acknowledgement.sequence, now: now))
            }
            toViewer.removeAll { $0.at <= now }
            route(sender.tick(now: now, datagramsAvailable: datagramsAvailable, roundTrip: 0.03))
        }
    }
}

func runReliableInputChecks() {
    let keys = (0..<100).map { UInt16($0) }

    run("Reliable input negotiation is optional and confined to request and offer") {
        let legacy = try MediaControl(.request).message()
        try check(!String(decoding: legacy.payload, as: UTF8.self).contains("reliableInputV1"), "Legacy request opted in")
        try check(MediaControl.read(MediaControl(.request, reliableInputV1: true).message().payload).reliableInputV1 == true,
                  "Missing request")
        try rejects("Reliable input outside request/offer") {
            try MediaControl(.stats, sessionID: UUID(), encodeMilliseconds: 1, reliableInputV1: true).validate()
        }
        let plain = try JSONEncoder().encode(RemoteInput(kind: .keyDown))
        try check(!String(decoding: plain, as: UTF8.self).contains("reliableSequence"), "Legacy input gained a sequence")
        var zero = RemoteInput(kind: .keyDown); zero.reliableSequence = 0
        try rejects("Zero sequence") { try zero.validate() }
        try rejects("Unsequenced input in a reliable datagram") {
            _ = try ReliableInputDatagram.decode(ReliableInputDatagram.encode([plain]))
        }
        try rejects("Empty reliable datagram") { _ = try ReliableInputDatagram.decode(Data()) }
        try rejects("Truncated reliable datagram") { _ = try ReliableInputDatagram.decode(Data([0, 9, 1])) }
        try rejects("Short acknowledgement") { _ = try ReliableInputDatagram.decodeAcknowledgement(Data([1])) }
    }

    run("Reliable input stream binding is optional, consistent, and survives handoff") {
        let request = MediaControl(.request, datagramInteractive: true, reliableInputV1: true, streamInputV1: true)
        try check(MediaControl.read(request.message().payload).streamInputV1 == true, "Missing canvas capability")
        try rejects("Canvas without reliable input") { try MediaControl(.request, datagramInteractive: true, streamInputV1: true).validate() }
        try rejects("Canvas outside negotiation") { try MediaControl(.stats, sessionID: UUID(), encodeMilliseconds: 1, streamInputV1: true).validate() }
        var input = RemoteInput(kind: .down)
        let stream = MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 2)
        input.inputStreamV1 = CursorStreamBinding(stream)
        var sender = ReliableInputSender(maximumDatagramBytes: 1100)
        let outputs = try sender.send(input, now: 0, datagramsAvailable: true)
        guard case .datagram(let packet) = outputs.first,
              case .control(let bytes) = sender.handOff().first else { throw DeskError.invalid("No fallback") }
        let datagram = try ReliableInputDatagram.decode(packet)[0]
        let fallback = try Wire.readJSON(RemoteInput.self, bytes)
        try check(datagram.inputStreamV1?.stream == stream && fallback.inputStreamV1 == datagram.inputStreamV1
            && fallback.reliableSequence == datagram.reliableSequence, "Stream changed across handoff")
        for kind in [RemoteInput.Kind.move, .drag, .switchInputSource] {
            var invalid = RemoteInput(kind: kind); invalid.reliableSequence = 1
            try rejects("Motion or source change used the reliable lane") { try invalid.validate() }
        }
    }

    run("Reliable input pending events cannot cross release or a permission revision") {
        let binding = SessionPermissionBinding(actorID: "viewer", targetID: "host")
        let gate = SessionPermissionGate(binding: binding, permissions: [.view, .input])
        let receiver = ReliableInputReceiver { _ in gate.authorize(.input, for: binding) }
        var applied: [UInt64] = []
        func send(_ sequence: UInt64) {
            var input = RemoteInput(kind: .keyDown); input.reliableSequence = sequence
            receiver.accept(input) { applied.append($0.reliableSequence!) }
        }
        send(2)
        _ = gate.replace(.view)
        send(3)
        _ = gate.replace([.view, .input])
        send(2); send(1); send(5)
        receiver.discardWaiting()
        send(4); send(5); send(6)
        try check(applied == [1, 6] && receiver.acknowledged == 6, "Stale key after re-grant or release")
    }

    run("Reliable input over a clean datagram path never touches the control connection") {
        var link = ReliableInputLink()
        for key in keys { try link.press(key); try link.advance(0.02) }
        try link.advance(1)
        try check(link.delivered == keys, "Inputs were lost, repeated or reordered: \(link.delivered)")
        try check(link.controlInputs == 0 && link.sender.usesDatagrams && link.sender.pendingCount == 0,
                  "A clean path fell back: \(link.controlInputs)")
    }

    run("Reliable input repairs occasional datagram loss without leaving the datagram path") {
        var link = ReliableInputLink()
        link.loss = 0.05
        for key in keys { try link.press(key); try link.advance(0.05) }
        try link.advance(1)
        try check(link.delivered == keys, "Inputs were lost, repeated or reordered: \(link.delivered)")
        try check(link.controlInputs == 0 && link.sender.usesDatagrams, "Occasional loss fell back: \(link.controlInputs)")
    }

    run("Reliable input falls back to the control connection under heavy loss and returns afterwards") {
        var link = ReliableInputLink()
        link.loss = 0.6
        for key in keys { try link.press(key); try link.advance(0.05) }
        try link.advance(1)
        try check(link.delivered == keys, "Inputs were lost, repeated or reordered: \(link.delivered)")
        try check(link.controlInputs > 0, "Heavy loss never fell back")
        try check(link.datagrams < keys.count * 2, "Heavy loss kept using datagrams: \(link.datagrams)")
        link.loss = 0
        try link.advance(ReliableInputSender.maximumCooldown + 1)
        let before = link.controlInputs
        for key in keys { try link.press(key); try link.advance(0.02) }
        try link.advance(1)
        try check(link.delivered == keys + keys, "Inputs after recovery were lost or reordered")
        try check(link.controlInputs == before && link.sender.usesDatagrams, "A recovered path stayed on the control connection")
    }

    run("Reliable input survives a datagram path that stops entirely") {
        var link = ReliableInputLink()
        for key in keys.prefix(20) { try link.press(key); try link.advance(0.02) }
        link.loss = 1
        for key in keys.dropFirst(20) { try link.press(key); try link.advance(0.02) }
        try link.advance(1)
        try check(link.delivered == keys, "Inputs were lost, repeated or reordered: \(link.delivered)")
        try check(!link.sender.usesDatagrams, "A dead path was still in use")
    }

    run("Reliable input moves to the control connection without a penalty when datagrams become unavailable") {
        var link = ReliableInputLink()
        for key in keys.prefix(30) { try link.press(key) }
        link.datagramsAvailable = false
        for key in keys.dropFirst(30) { try link.press(key); try link.advance(0.01) }
        try link.advance(0.5)
        try check(link.delivered == keys, "Inputs were lost, repeated or reordered: \(link.delivered)")
        link.datagramsAvailable = true
        try link.press(120); try link.advance(0.2)
        try check(link.delivered.last == 120 && link.sender.usesDatagrams, "The datagram path was not resumed at once")
    }

    run("A control message waits for inputs still on the datagram path") {
        var link = ReliableInputLink()
        link.loss = 1
        for key in keys.prefix(5) { try link.press(key) }
        link.handOff()
        try check(link.controlInputs == 5 && link.sender.pendingCount == 0, "Pending inputs were not handed off")
        try link.advance(0.2)
        try check(link.delivered == Array(keys.prefix(5)), "Handed-off inputs were lost or repeated")
    }

    run("The host applies each sequenced input once and bounds what it holds") {
        let receiver = ReliableInputReceiver()
        var applied: [UInt64] = []
        func offer(_ sequence: UInt64) {
            var input = RemoteInput(kind: .keyDown); input.reliableSequence = sequence
            receiver.accept(input) { applied.append($0.reliableSequence!) }
        }
        for sequence in [3, 1, 1, 2, 3, 2, 5, 1_000_000, 4, 4] as [UInt64] { offer(sequence) }
        try check(applied == [1, 2, 3, 4, 5] && receiver.acknowledged == 5, "Host applied \(applied)")
        receiver.accept(RemoteInput(kind: .keyDown)) { _ in applied.append(0) }
        try check(applied.count == 5, "An unsequenced input was applied")
    }

    run("Reliable input fresh traffic leaves each older repair deadline intact") {
        var sender = ReliableInputSender(maximumDatagramBytes: 1_100)
        for i in 0..<10 {
            _ = try sender.send(RemoteInput(kind: .keyDown), now: 50 + Double(i) * 0.008, datagramsAvailable: true)
        }
        let due = sender.tick(now: 50.073, datagramsAvailable: true, roundTrip: 0.04)
        guard due.count == 1, case .datagram(let data) = due[0] else { throw CheckFailure("First RTO was postponed") }
        try check(ReliableInputDatagram.decode(data).map(\.reliableSequence) == [1], "Repeated inputs before their RTO")
    }

    run("High-rate scroll bursts emit one datagram per send without starving the newest input or fourth-packet repairs") {
        var sender = ReliableInputSender(maximumDatagramBytes: 1_100)
        let receiver = ReliableInputReceiver()
        var now: TimeInterval = 200
        var sentDatagrams = 0
        var immediateTailDelivered: [Int] = []

        // 24 scroll inputs at 120 Hz (8 ms apart) all within one 200 ms WAN RTT:
        // earlier 3-packet head truncation starved inputs #16..#24 and emitted 3 datagrams per send.
        for step in 1...24 {
            now += 0.008
            var scroll = RemoteInput(kind: .scroll)
            scroll.x = 0.5; scroll.y = 0.5
            scroll.deltaY = -Double(step)
            scroll.scrollPhase = .changed
            let outputs = try sender.send(scroll, now: now, datagramsAvailable: true)
            try check(outputs.count == 1, "High-rate scroll send fanned out into \(outputs.count) datagrams")
            guard case .datagram(let body) = outputs[0] else {
                throw CheckFailure("High-rate scroll unexpectedly left on control connection")
            }
            sentDatagrams += 1
            let decoded = try ReliableInputDatagram.decode(body)
            try check(decoded.count == 1, "A fresh input repeated older unacknowledged scrolls")
            try check(Int(decoded.last?.deltaY.rounded() ?? 0) == -step,
                      "Newest scroll #\(step) was starved behind older unacknowledged inputs")
            immediateTailDelivered.append(step)
        }
        try check(sentDatagrams == 24 && immediateTailDelivered.count == 24,
                  "Expected 1 datagram per scroll input, got \(sentDatagrams)")

        // Simulate complete loss of those 24 initial packets: tick() must retransmit the first 3 datagrams,
        // and the very next tick must retransmit the remaining overdue tail rather than blocking on oldest.lastSent.
        now += 0.08
        let firstRepair = sender.tick(now: now, datagramsAvailable: true, roundTrip: 0.04)
        try check(firstRepair.count == 3, "Expected 3 repair datagrams on first tick, got \(firstRepair.count)")
        now += 0.01
        let secondRepair = sender.tick(now: now, datagramsAvailable: true, roundTrip: 0.04)
        try check(!secondRepair.isEmpty, "Fourth repair datagram starved behind refreshed oldest.lastSent")
        for output in firstRepair + secondRepair {
            guard case .datagram(let body) = output else { throw CheckFailure("Expected datagram repair") }
            for input in try ReliableInputDatagram.decode(body) {
                receiver.accept(input) { _ in }
            }
        }
        try check(receiver.acknowledged == 24, "Multi-batch repair only recovered up to \(receiver.acknowledged) of 24")
    }

    run("Loss-aware reliable input piggybacks the previous unacknowledged event for zero-RTT single-drop healing") {
        var sender = ReliableInputSender(maximumDatagramBytes: 1_100)
        let receiver = ReliableInputReceiver()
        var delivered: [Int] = []
        var first = RemoteInput(kind: .scroll); first.deltaY = -10; first.scrollPhase = .changed
        var second = RemoteInput(kind: .scroll); second.deltaY = -20; second.scrollPhase = .changed
        let out1 = try sender.send(first, now: 10.000, datagramsAvailable: true, recentLoss: true)
        let out2 = try sender.send(second, now: 10.008, datagramsAvailable: true, recentLoss: true)
        guard out1.count == 1, out2.count == 1, case .datagram(let body2) = out2[0] else {
            throw CheckFailure("Expected single datagram per send")
        }
        for item in try ReliableInputDatagram.decode(body2) {
            receiver.accept(item) { delivered.append(Int($0.deltaY.rounded())) }
        }
        try check(delivered == [-10, -20] && receiver.acknowledged == 2,
                  "Single lost scroll packet was not healed by successor datagram: \(delivered)")
        _ = sender.acknowledge(receiver.acknowledged, now: 10.020)
        try check(sender.pendingCount == 0 && sender.usesDatagrams, "Sender retained acknowledged piggybacked entries")
    }
}
