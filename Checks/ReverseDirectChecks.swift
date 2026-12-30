import CryptoKit
import Foundation
import Network
@testable import QuietDeskCore

private func blocking<T: Sendable>(_ seconds: Double = 10, _ body: @escaping @Sendable () async throws -> T) throws -> T {
    let outcome = Box<Result<T, Error>?>(nil)
    let done = DispatchSemaphore(value: 0)
    Task {
        do { outcome.set(.success(try await body())) } catch { outcome.set(.failure(error)) }
        done.signal()
    }
    try wait(done, seconds: seconds, "An asynchronous reverse direct step did not finish")
    guard let result = outcome.read() else { throw CheckFailure("Missing asynchronous result") }
    return try result.get()
}

private func readyListener(_ parameters: NWParameters, port: NWEndpoint.Port = .any,
                           accept: @escaping @Sendable (NWConnection) -> Void) throws -> NWListener {
    parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: port)
    let listener = try NWListener(using: parameters)
    let ready = DispatchSemaphore(value: 0)
    listener.newConnectionHandler = accept
    listener.stateUpdateHandler = { state in
        switch state {
        case .ready, .failed, .cancelled: ready.signal()
        default: break
        }
    }
    listener.start(queue: DispatchQueue(label: "reverse-direct-check-listener"))
    try wait(ready, seconds: 5, "A loopback listener did not start")
    guard listener.port != nil, listener.port != .any else { throw CheckFailure("A loopback listener has no port") }
    return listener
}

/// Stands in for the desktop listener of the host: echoes every stream and every datagram.
private final class EchoDesktop: @unchecked Sendable {
    let port: UInt16
    let sources = Box<[NWEndpoint]>([])
    private var streams: NWListener?
    private var datagrams: NWListener?

    init() throws {
        let sources = sources
        func echoStream(_ connection: NWConnection) {
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, ended, error in
                guard error == nil, let data, !data.isEmpty else { connection.cancel(); return }
                connection.send(content: data, completion: .contentProcessed { error in
                    if error != nil || ended { connection.cancel() } else { echoStream(connection) }
                })
            }
        }
        func echoDatagrams(_ connection: NWConnection) {
            connection.receiveMessage { data, _, _, error in
                if let data, !data.isEmpty { connection.send(content: data, completion: .idempotent) }
                if error == nil { echoDatagrams(connection) }
            }
        }
        for _ in 0..<4 {
            let streams = try readyListener(ReverseDirect.streamParameters(loopback: true)) { connection in
                sources.update { $0.append(connection.endpoint) }
                connection.start(queue: .global()); echoStream(connection)
            }
            guard let port = streams.port, let datagrams = try? readyListener(.udp, port: port, accept: { connection in
                connection.start(queue: .global()); echoDatagrams(connection)
            }) else { streams.cancel(); continue }
            self.streams = streams; self.datagrams = datagrams; self.port = port.rawValue
            return
        }
        throw CheckFailure("No free TCP and UDP port pair for the echo desktop")
    }

    func stop() { streams?.cancel(); datagrams?.cancel() }
}

/// Stands in for the viewer's port-forwarded desktop listener: routes dialled streams by their prefix.
private final class PublicIngress: @unchecked Sendable {
    let port: UInt16
    let authenticated = Box(0)
    let refused = Box(0)
    private let listener: NWListener

    init(hub: ReverseDirectViewerHub) throws {
        let authenticated = authenticated, refused = refused
        listener = try readyListener(ReverseDirect.streamParameters(loopback: true)) { connection in
            connection.start(queue: DispatchQueue(label: "reverse-direct-check-ingress"))
            Task {
                do {
                    let first = try await TCPByteStream(connection).read(count: 1)
                    guard try await ReverseDirect.ingress(on: connection, firstByte: first[first.startIndex]) == .link else {
                        refused.update { $0 += 1 }; connection.cancel(); return
                    }
                    let accepted = Box(false)
                    await hub.adopt(connection) { accepted.set(true); authenticated.update { $0 += 1 } }
                    if !accepted.read() { refused.update { $0 += 1 } }
                } catch { refused.update { $0 += 1 } }
                connection.cancel()
            }
        }
        port = listener.port!.rawValue
    }

    func stop() { listener.cancel() }
}

private struct LinkedViewer {
    let hub: ReverseDirectViewerHub
    let ingress: PublicIngress
    let link: ReverseDirectViewerLink
}

/// A viewer hub behind a stand-in public listener whose link holds the UDP twin of that listener's port.
private func linkedViewer() throws -> LinkedViewer {
    for _ in 0..<4 {
        let hub = ReverseDirectViewerHub()
        let ingress = try PublicIngress(hub: hub)
        let link = try blocking { try await hub.makeLink(publicDatagramPort: ingress.port) }
        if link.offersDatagrams { return LinkedViewer(hub: hub, ingress: ingress, link: link) }
        link.stop(); ingress.stop()
    }
    throw CheckFailure("No free UDP twin for a public test port")
}

/// Binds the way a host media session does: every interface, no address reuse.
private func wildcardDatagramListener(_ port: UInt16) -> NWListener? {
    guard let listener = try? NWListener(using: .udp, on: NWEndpoint.Port(rawValue: port)!) else { return nil }
    let settled = DispatchSemaphore(value: 0)
    let ready = Box(false)
    listener.newConnectionHandler = { $0.cancel() }
    listener.stateUpdateHandler = { state in
        switch state {
        case .ready: ready.set(true); settled.signal()
        case .failed, .cancelled: settled.signal()
        default: break
        }
    }
    listener.start(queue: .global())
    _ = settled.wait(timeout: .now() + 5)
    listener.stateUpdateHandler = nil
    if ready.read() { return listener }
    listener.cancel()
    return nil
}

private func stream(to port: UInt16) throws -> NWConnection {
    let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: ReverseDirect.streamParameters(loopback: true))
    let ready = DispatchSemaphore(value: 0)
    let succeeded = Box(false)
    connection.stateUpdateHandler = { state in
        switch state {
        case .ready: succeeded.set(true); ready.signal()
        case .failed, .cancelled, .waiting: ready.signal()
        default: break
        }
    }
    connection.start(queue: .global())
    try wait(ready, seconds: 5, "A loopback stream did not settle")
    connection.stateUpdateHandler = nil
    guard succeeded.read() else { connection.cancel(); throw CheckFailure("A loopback stream was refused") }
    return connection
}

private func echo(_ payload: Data, over connection: NWConnection, seconds: Double = 10) throws -> Data {
    let received = Box(Data())
    let done = DispatchSemaphore(value: 0)
    func read() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, ended, error in
            if let data { received.update { $0.append(data) } }
            if received.read().count >= payload.count || error != nil || ended { done.signal() } else { read() }
        }
    }
    read()
    connection.send(content: payload, completion: .contentProcessed { _ in })
    try wait(done, seconds: seconds, "A stream echo did not return")
    return received.read()
}

/// Datagrams before the host's mapping is pinned are dropped, as a DTLS hello would be; retry like one.
private func datagramEcho(_ payload: Data, port: UInt16, seconds: Double = 4) throws -> Data? {
    let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .udp)
    let received = Box<Data?>(nil)
    let done = DispatchSemaphore(value: 0)
    connection.start(queue: .global())
    connection.receiveMessage { data, _, _, _ in received.set(data); done.signal() }
    let deadline = Date().addingTimeInterval(seconds)
    while Date() < deadline {
        connection.send(content: payload, completion: .idempotent)
        if done.wait(timeout: .now() + 0.1) == .success { break }
    }
    connection.cancel()
    return received.read()
}

private func closed(_ connection: NWConnection, seconds: Double = 6) -> Bool {
    let done = DispatchSemaphore(value: 0)
    connection.receive(minimumIncompleteLength: 1, maximumLength: 64) { data, _, ended, error in
        if error != nil || ended || data?.isEmpty != false { done.signal() }
    }
    return done.wait(timeout: .now() + seconds) == .success
}

func runReverseDirectChecks() {
    let credentialID = UUID()
    let credentialKey = Data((0..<32).map { UInt8($0) })
    @Sendable func offer(host: String = "203.0.113.9", port: UInt16 = 5908, issued: Date = Date()) -> ReverseDirectOffer {
        ReverseDirectOffer(link: Data(repeating: 7, count: 16), key: Data(repeating: 9, count: 32),
                           endpoint: .init(host: host, port: port), udp: true, issued: issued)
    }

    run("Dial-back offers open only under the session credential they were sealed for") {
        let original = offer()
        let sealed = try ReverseDirect.sealOffer(original, credentialID: credentialID, credentialKey: credentialKey)
        let id = withUnsafeBytes(of: credentialID.uuid) { Data($0) }
        try check(sealed.prefix(5) == ReverseDirect.offerPrefix && sealed.dropFirst(5).prefix(16) == id &&
                  sealed.first == ReverseDirect.firstByte && sealed.first != 0x16 && sealed.first != 0x51 && sealed.first != 0x50,
                  "The offer prefix collides with an existing ingress route or lost its credential")
        let box = Data(sealed.dropFirst(23))
        try check(Int(sealed[21]) << 8 | Int(sealed[22]) == box.count && !box.contains(original.key), "The sealed offer is misframed or leaks the link key")
        try check(try ReverseDirect.openOffer(box, credentialID: credentialID, credentialKey: credentialKey) == original, "The offer did not round-trip")
        try rejects("Another credential key opened the offer") {
            _ = try ReverseDirect.openOffer(box, credentialID: credentialID, credentialKey: Data(repeating: 1, count: 32))
        }
        try rejects("Another credential identifier opened the offer") {
            _ = try ReverseDirect.openOffer(box, credentialID: UUID(), credentialKey: credentialKey)
        }
        for index in [0, 12, box.count - 1] {
            var tampered = box; tampered[index] ^= 0x01
            try rejects("A tampered offer was accepted") { _ = try ReverseDirect.openOffer(tampered, credentialID: credentialID, credentialKey: credentialKey) }
        }
        let stale = try ReverseDirect.sealOffer(offer(issued: Date().addingTimeInterval(-ReverseDirect.maximumOfferAge - 5)),
                                                credentialID: credentialID, credentialKey: credentialKey)
        let opened = try ReverseDirect.openOffer(Data(stale.dropFirst(23)), credentialID: credentialID, credentialKey: credentialKey)
        try check(!opened.isFresh() && offer().isFresh() && !offer(issued: Date().addingTimeInterval(ReverseDirect.maximumOfferAge + 5)).isFresh(),
                  "Offer freshness does not bound both directions of clock skew")
        try rejects("A malformed link identifier was sealed") {
            _ = try ReverseDirect.sealOffer(ReverseDirectOffer(link: Data(count: 8), key: Data(count: 32), endpoint: .init(host: "203.0.113.9", port: 1), udp: false),
                                            credentialID: credentialID, credentialKey: credentialKey)
        }
        let reply = try ReverseDirect.sealReply(.refused(.unreachable), link: offer().link, credentialID: credentialID, credentialKey: credentialKey)
        try check(try ReverseDirect.openReply(Data(reply.dropFirst(2)), link: offer().link, credentialID: credentialID, credentialKey: credentialKey)
                  == ReverseDirectReply(v: 1, ok: false, reason: "unreachable"), "The reply did not round-trip")
        try rejects("A reply for another link was accepted") {
            _ = try ReverseDirect.openReply(Data(reply.dropFirst(2)), link: Data(repeating: 8, count: 16), credentialID: credentialID, credentialKey: credentialKey)
        }
        try rejects("An offer box was accepted as a reply") {
            _ = try ReverseDirect.openReply(box, link: offer().link, credentialID: credentialID, credentialKey: credentialKey)
        }
    }

    run("Dial-back hellos bind the link, stream kind, circuit and nonce to the link key") {
        let key = Data(repeating: 5, count: 32), link = Data(repeating: 3, count: 16), circuit = Data(repeating: 4, count: 16)
        let hello = ReverseDirectHello(link: link, kind: .circuit, circuit: circuit, key: key)
        try check(hello.wire.count == ReverseDirect.helloBytes && hello.wire.prefix(5) == ReverseDirect.linkPrefix, "The hello has the wrong shape")
        guard let parsed = ReverseDirectHello(hello.wire) else { throw CheckFailure("The hello did not parse") }
        try check(parsed == hello && parsed.verifies(key: key) && !parsed.verifies(key: Data(repeating: 6, count: 32)),
                  "The hello tag does not depend on the link key")
        for index in [5, 21, 22, 38, 60] {
            var wire = hello.wire; wire[index] ^= 0x01
            try check(ReverseDirectHello(wire)?.verifies(key: key) != true, "A hello changed at byte \(index) still verified")
        }
        try check(ReverseDirectHello(hello.wire.dropLast()) == nil && ReverseDirectHello(ReverseDirect.offerPrefix + hello.wire.dropFirst(5)) == nil,
                  "A truncated or foreign hello parsed")
        var control = ReverseDirectHello(link: link, kind: .control, key: key).wire
        control[30] = 1
        try check(ReverseDirectHello(control) == nil, "A control hello carried a circuit")
        let acknowledgement = hello.acknowledgement(key: key)
        let other = ReverseDirectHello(link: link, kind: .circuit, circuit: circuit, key: key)
        try check(acknowledgement.count == ReverseDirect.acknowledgementBytes && hello.accepts(acknowledgement, key: key) &&
                  !other.accepts(acknowledgement, key: key) && !hello.accepts(hello.tag, key: key),
                  "An acknowledgement was not bound to its own hello and direction")
    }

    run("Dial-back bindings are fixed-size, authenticated and never look like a DTLS record") {
        let key = Data(repeating: 5, count: 32), link = Data(repeating: 3, count: 16)
        let datagram = ReverseDirectBinding.encode(.bind, link: link, counter: 0x0102_0304_0506_0708, key: key)
        guard let binding = ReverseDirectBinding(datagram) else { throw CheckFailure("The binding did not parse") }
        try check(datagram.count == ReverseDirect.datagramBytes && !(20...25).contains(datagram[0]) && binding.kind == .bind &&
                  binding.link == link && binding.counter == 0x0102_0304_0506_0708 && binding.verifies(key: key) &&
                  !binding.verifies(key: Data(repeating: 6, count: 32)), "The binding lost a field or its authentication")
        for index in [4, 5, 21, 28, 44] {
            var changed = datagram; changed[index] ^= 0x01
            try check(ReverseDirectBinding(changed)?.verifies(key: key) != true, "A binding changed at byte \(index) still verified")
        }
        try check(ReverseDirectBinding(datagram + Data([0])) == nil && ReverseDirectBinding(Data([22, 254, 253]) + datagram.dropFirst(3)) == nil,
                  "A media datagram could be taken for a binding")
    }

    run("Dial-back hosts refuse private endpoints, stale offers and unreachable viewers without keeping a link") {
        let hub = ReverseDirectHostHub()
        for host in ["192.168.1.9", "10.0.0.2", "127.0.0.1", "169.254.1.1", "fe80::1", "198.18.0.5", "printer.local"] {
            try check(try blocking { await hub.accept(offer(host: host), localPort: 5908) } == .refused(.invalid),
                      "A dial-back to \(host) was not refused as invalid")
        }
        try check(try blocking { await hub.accept(offer(issued: Date().addingTimeInterval(-600)), localPort: 5908) } == .refused(.invalid),
                  "A stale offer started a dial-back")
        try check(try blocking { await hub.accept(offer(), localPort: 0) } == .refused(.invalid), "A missing desktop listener was accepted")
        let loopback = ReverseDirectHostHub(allowLoopback: true)
        let unused = try readyListener(ReverseDirect.streamParameters(loopback: true)) { $0.cancel() }
        let port = unused.port!.rawValue
        unused.cancel()
        Thread.sleep(forTimeInterval: 0.2)
        try check(try blocking { await loopback.accept(offer(host: "127.0.0.1", port: port), localPort: 5908) } == .refused(.unreachable),
                  "A refused dial-back was not reported as unreachable")
        try check(loopback.linkCount == 0 && hub.linkCount == 0, "A refused offer left a link behind")
    }

    run("Dial-back startup settles if sharing stops or the UDP port is handed over while binding") {
        // Hold back exactly one listener. Cancelling it must not depend on another Network.framework callback.
        for handover in [false, true] {
            let paused = DispatchSemaphore(value: 0)
            let starts = Box(0)
            let viewer = ReverseDirectViewerHub { listener, queue in
                starts.update { $0 += 1 }
                if handover && starts.read() == 1 { listener.start(queue: queue) }
                else { paused.signal() }
            }
            let ingress = try PublicIngress(hub: viewer)
            defer { ingress.stop(); viewer.stopAll() }
            let opening = Task.detached { try await viewer.makeLink(publicDatagramPort: handover ? ingress.port : nil) }
            try wait(paused, seconds: 3, "The viewer did not reach the expected binding stage")
            if handover {
                let released = DispatchSemaphore(value: 0)
                viewer.releaseDatagramPort(ingress.port) { released.signal() }
                try wait(released, seconds: 2, "A pending UDP bind held the public socket")
                let link = try blocking(2) { try await opening.value }
                try check(starts.read() == 2 && link.port > 0 && !link.offersDatagrams && viewer.linkCount == 1,
                          "Releasing the UDP port did not publish the already-bound TCP listener")
                link.stop()
            } else {
                viewer.stopAll()
                do {
                    _ = try blocking(2) { try await opening.value }
                    throw CheckFailure("A stopped listener was published")
                } catch let error as ReverseDirectError {
                    try check(error == .closed && viewer.linkCount == 0, "Stopping a pending bind left it active or awaiting timeout")
                }
            }
        }
    }

    run("Dial-back cancellation during DNS cannot dial or release a replacement with the same link ID") {
        typealias Target = AccountPublicDirectEndpoint.ResolvedTarget
        let resolving = DispatchSemaphore(value: 0)
        let lookups = Box<[CheckedContinuation<[Target], Never>]>([])
        let host = ReverseDirectHostHub(allowLoopback: true) { _ in
            await withCheckedContinuation { continuation in
                lookups.update { $0.append(continuation) }
                resolving.signal()
            }
        }
        let viewer = ReverseDirectViewerHub()
        let ingress = try PublicIngress(hub: viewer)
        defer { host.stopAll(); viewer.stopAll(); ingress.stop() }
        let link = try blocking { try await viewer.makeLink(publicDatagramPort: nil) }
        let invitation = ReverseDirectOffer(link: link.id, key: link.key, endpoint: .init(host: "desk.example.com", port: ingress.port), udp: false)
        let old = UUID(), current = UUID()
        let first = Task.detached { await host.accept(invitation, localPort: 5908, attemptID: old) }
        try wait(resolving, seconds: 2, "The first reservation never started resolving")
        host.stopAll()
        let second = Task.detached { await host.accept(invitation, localPort: 5908, attemptID: current) }
        try wait(resolving, seconds: 2, "The cancelled reservation blocked a replacement")
        let target = Target(host: "127.0.0.1", port: ingress.port)
        lookups.read()[0].resume(returning: [target])
        try check(try blocking { await first.value }.ok == false && ingress.authenticated.read() == 0,
                  "A cancelled DNS result started a dial")
        host.stop(link: invitation.link, attemptID: old)
        lookups.read()[1].resume(returning: [target])
        try check(try blocking { await second.value } == .accepted && ingress.authenticated.read() == 1,
                  "The old attempt released or stopped a newer reservation")
        host.stop(link: invitation.link, attemptID: old)
        try check(host.linkCount == 1, "A stale credential callback closed the replacement")
        host.stop(link: invitation.link, attemptID: current)
        try check(host.linkCount == 0, "The live credential callback could not stop its own link")
    }

    run("Dial-back rejects synthetic DNS answers and revocation while waiting for a control acknowledgement") {
        let waiting = DispatchSemaphore(value: 0)
        let connection = Box<NWConnection?>(nil)
        let ingress = try readyListener(ReverseDirect.streamParameters(loopback: true)) { stream in
            stream.start(queue: .global())
            stream.receive(minimumIncompleteLength: ReverseDirect.helloBytes, maximumLength: ReverseDirect.helloBytes) { data, _, _, _ in
                guard let data, ReverseDirectHello(data) != nil else { stream.cancel(); return }
                connection.set(stream)
                waiting.signal()
            }
        }
        defer { ingress.cancel(); connection.read()?.cancel() }
        let port = ingress.port!.rawValue
        let synthetic = ReverseDirectHostHub(allowLoopback: true) { _ in
            [.init(host: "127.0.0.1", port: port, isFakeIP: true)]
        }
        try check(try blocking { await synthetic.accept(offer(host: "desk.example.com", port: port), localPort: 5908) } == .refused(.unreachable)
                  && connection.read() == nil, "A synthetic DNS answer triggered an outbound connection")
        let host = ReverseDirectHostHub(allowLoopback: true)
        let pending = offer(host: "127.0.0.1", port: port)
        let id = UUID(), ended = Box(0)
        let result = Task.detached {
            await host.accept(pending, localPort: 5908, attemptID: id, onClose: { ended.update { $0 += 1 } })
        }
        try wait(waiting, seconds: 3, "The control peer never received the hello")
        guard let stream = connection.read() else { throw CheckFailure("The pending handshake disappeared") }
        host.stop(link: pending.link, attemptID: id)
        try check(closed(stream, seconds: 1), "Revocation did not close the pending connection before the handshake timeout")
        try check(try blocking { await result.value }.ok == false && host.linkCount == 0 && ended.read() == 0,
                  "A revoked offer was installed or reported as previously accepted")
        try check(try blocking { await host.accept(pending, localPort: 5908, attemptID: UUID(), isCurrent: { false }) } == .refused(.invalid),
                  "A credential revoked before reservation still started a dial")
    }

    run("A dial-back host dials the viewer and carries streams and datagrams through both loopback bridges") {
        let desktop = try EchoDesktop()
        defer { desktop.stop() }
        let linked = try linkedViewer()
        let (viewer, ingress, link) = (linked.hub, linked.ingress, linked.link)
        defer { ingress.stop() }
        try check(link.port > 0 && link.id.count == 16 && link.key.count == 32, "The viewer link has no loopback port or key")
        try check(!link.datagramsAvailable && link.remoteEndpoint == nil, "Datagrams were reported before the host reached the public port")
        try check(try echo(Data([1]), over: stream(to: link.port), seconds: 3) != Data([1]), "A stream was carried before the host dialled back")

        let host = ReverseDirectHostHub(allowLoopback: true)
        let invitation = ReverseDirectOffer(link: link.id, key: link.key, endpoint: .init(host: "127.0.0.1", port: ingress.port), udp: true)
        try check(try blocking { await host.accept(invitation, localPort: desktop.port) } == .accepted, "The host did not dial back")
        try blocking { try await link.waitForControl(timeout: 3) }
        try check(host.linkCount == 1 && ingress.authenticated.read() == 1, "The control stream was not attached exactly once")
        try check(link.remoteEndpoint.flatMap(RelayHostRegistration.loopbackPort(of:)) != nil, "The link does not know where the host dialled from")
        try check(try blocking { await host.accept(invitation, localPort: desktop.port) } == .refused(.busy), "A replayed offer opened a second link")

        let first = try stream(to: link.port)
        try check(try echo(Data("reverse direct".utf8), over: first) == Data("reverse direct".utf8), "A dialled stream did not carry bytes both ways")
        let large = Data((0..<400_000).map { UInt8(truncatingIfNeeded: $0 &* 31) })
        let second = try stream(to: link.port)
        try check(try echo(large, over: second, seconds: 20) == large, "A large transfer was corrupted or stalled")
        try check(try echo(Data([9, 8, 7]), over: first) == Data([9, 8, 7]), "A second stream disturbed the first")
        try check(ingress.authenticated.read() == 3 && desktop.sources.read().count == 2 &&
                  desktop.sources.read().allSatisfy { host.ownsLocalEndpoint($0) }, "Forwarded streams were not attributed to the dial-back link")
        second.cancel()
        Thread.sleep(forTimeInterval: 0.3)
        try check(!host.ownsLocalEndpoint(desktop.sources.read()[1]) && host.ownsLocalEndpoint(desktop.sources.read()[0]),
                  "A closed stream kept its loopback attribution")

        try check(try datagramEcho(Data("datagram one".utf8), port: link.port) == Data("datagram one".utf8), "Datagrams did not reach the host and return")
        try check(link.datagramsAvailable, "A pinned host mapping was not reported")
        try check(try datagramEcho(Data("datagram two".utf8), port: link.port) == Data("datagram two".utf8), "A new local flow did not replace the previous one")

        link.stop()
        try check(closed(first), "Stopping the link left a stream open")
        Thread.sleep(forTimeInterval: 0.5)
        try check(host.linkCount == 0 && viewer.linkCount == 0, "Stopping the viewer link left the host link alive")
        try rejects("The loopback bridge outlived its link") { _ = try echo(Data([1]), over: stream(to: link.port), seconds: 1) }
    }

    run("Dial-back never resets the first UDP flow and waits for the matching pong before a retry") {
        let linked = try linkedViewer()
        let link = linked.link
        let control = try stream(to: linked.ingress.port)
        defer { control.cancel(); link.stop(); linked.ingress.stop() }
        let hello = ReverseDirectHello(link: link.id, kind: .control, key: link.key)
        let wire = TCPByteStream(control)
        let reply = try blocking {
            try await wire.send(hello.wire)
            return try await wire.read(count: ReverseDirect.acknowledgementBytes)
        }
        try check(hello.accepts(reply, key: link.key), "Missing control acknowledgement")
        func datagram(_ port: UInt16) -> NWConnection {
            let socket = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!, using: .udp)
            socket.start(queue: .global())
            return socket
        }
        let host = datagram(linked.ingress.port)
        let first = datagram(link.port), retry = datagram(link.port)
        defer { first.cancel(); retry.cancel(); host.cancel() }
        let messages = Box<[Data]>([])
        let arrived = DispatchSemaphore(value: 0)
        @Sendable func receive() {
            host.receiveMessage { data, _, _, error in
                if let data { messages.update { $0.append(data) }; arrived.signal() }
                if error == nil { receive() }
            }
        }
        receive()
        host.send(content: ReverseDirectBinding.encode(.bind, link: link.id, counter: 1, key: link.key), completion: .idempotent)
        try wait(arrived, seconds: 2, "No UDP binding acknowledgement")
        first.send(content: Data([1]), completion: .idempotent)
        try wait(arrived, seconds: 2, "First flow waited for an unnecessary reset")
        retry.send(content: Data([2]), completion: .idempotent)
        let nonce = try blocking(3) {
            let reset = try await wire.read(count: 3)
            let ping = try await wire.read(count: 3)
            try check(reset == ReverseDirect.frame(.datagramReset) && ping == Data([ReverseDirect.Frame.ping.rawValue, 0, 16]),
                      "A new flow did not issue exactly one ordered reset and ping")
            return try await wire.read(count: 16)
        }
        try blocking { try await wire.send(ReverseDirect.frame(.pong, Data(nonce.dropLast()))) }
        try check(arrived.wait(timeout: .now() + 0.15) == .timedOut, "UDP overtook the reset or a stale pong released it")
        try blocking { try await wire.send(ReverseDirect.frame(.pong, nonce)) }
        try wait(arrived, seconds: 2, "The first datagram of the retry was lost")
        try check(Array(messages.read().dropFirst()) == [Data([1]), Data([2])], "Unexpected UDP order")
    }

    run("Dial-back viewers never attach unknown links, forged hellos or a second control stream") {
        let viewer = ReverseDirectViewerHub()
        let ingress = try PublicIngress(hub: viewer)
        defer { ingress.stop() }
        let link = try blocking { try await viewer.makeLink(publicDatagramPort: nil) }
        defer { link.stop() }
        try check(!link.datagramsAvailable, "A link without a public UDP port advertised datagrams")
        func attempt(_ hello: Data) throws -> Bool {
            let connection = try stream(to: ingress.port)
            defer { connection.cancel() }
            connection.send(content: hello, completion: .contentProcessed { _ in })
            return closed(connection)
        }
        try check(try attempt(ReverseDirectHello(link: Data(repeating: 1, count: 16), kind: .control, key: link.key).wire), "An unknown link was kept open")
        try check(try attempt(ReverseDirectHello(link: link.id, kind: .control, key: Data(repeating: 2, count: 32)).wire), "A forged hello was kept open")
        try check(try attempt(ReverseDirectHello(link: link.id, kind: .circuit, circuit: Data(repeating: 3, count: 16), key: link.key).wire),
                  "A circuit nobody asked for was kept open")
        try check(try attempt(Data([0x52, 0x44, 0x50, 0x58, 0x01]) + Data(count: 81)), "An unknown prefix was kept open")
        try check(ingress.authenticated.read() == 0 && ingress.refused.read() == 4, "A rejected stream was counted as authenticated")

        let control = try stream(to: ingress.port)
        let hello = ReverseDirectHello(link: link.id, kind: .control, key: link.key)
        let acknowledgement = Box(Data())
        let answered = DispatchSemaphore(value: 0)
        control.receive(minimumIncompleteLength: 32, maximumLength: 32) { data, _, _, _ in acknowledgement.set(data ?? Data()); answered.signal() }
        control.send(content: hello.wire, completion: .contentProcessed { _ in })
        try wait(answered, seconds: 5, "The viewer did not answer a valid control hello")
        try check(hello.accepts(acknowledgement.read(), key: link.key), "The viewer's answer does not prove the link key")
        try blocking { try await link.waitForControl(timeout: 2) }
        let replayed = try attempt(hello.wire)
        let duplicate = try attempt(ReverseDirectHello(link: link.id, kind: .control, key: link.key).wire)
        try check(replayed && duplicate, "A replayed or second control stream was attached")
        control.cancel()
        Thread.sleep(forTimeInterval: 0.3)
        try check(viewer.linkCount == 0, "A lost control stream left the link registered")
    }

    run("A dial-back link gives the public UDP port back to this Mac's own inbound video and keeps its streams") {
        let desktop = try EchoDesktop()
        defer { desktop.stop() }
        let linked = try linkedViewer()
        let (viewer, ingress, link) = (linked.hub, linked.ingress, linked.link)
        defer { ingress.stop(); link.stop() }
        let host = ReverseDirectHostHub(allowLoopback: true)
        let ended = Box(0)
        let invitation = ReverseDirectOffer(link: link.id, key: link.key, endpoint: .init(host: "127.0.0.1", port: ingress.port), udp: true)
        try check(try blocking { await host.accept(invitation, localPort: desktop.port) { ended.update { $0 += 1 } } } == .accepted,
                  "The host did not dial back")
        try blocking { try await link.waitForControl(timeout: 3) }
        let first = try stream(to: link.port)
        try check(try echo(Data([1, 2, 3]), over: first) == Data([1, 2, 3]), "The stream did not open")
        try check(try datagramEcho(Data("before".utf8), port: link.port) == Data("before".utf8) && link.datagramsAvailable &&
                  host.sendsDatagrams(link: link.id), "Datagrams did not flow before the port was released")
        try check(wildcardDatagramListener(ingress.port) == nil, "A media listener could bind the port the link still holds")

        let released = DispatchSemaphore(value: 0)
        viewer.releaseDatagramPort(ingress.port) { released.signal() }
        try wait(released, seconds: 3, "The public UDP port was not released")
        guard let media = wildcardDatagramListener(ingress.port) else { throw CheckFailure("The released port could not be bound at once") }
        defer { media.cancel() }
        try check(!link.datagramsAvailable && !link.offersDatagrams, "A link without the public port still advertised datagrams")
        try check(try echo(Data([4, 5, 6]), over: first) == Data([4, 5, 6]), "Releasing the UDP port disturbed an open stream")
        try check(try echo(Data([7]), over: try stream(to: link.port)) == Data([7]), "A new stream could not open after the release")
        try check(try datagramEcho(Data("after".utf8), port: link.port, seconds: 1) == nil, "Datagrams still crossed a link without its port")
        Thread.sleep(forTimeInterval: 0.3)
        try check(!host.sendsDatagrams(link: link.id), "The host kept sending bindings to a port it was told to leave")

        let second = try blocking { try await viewer.makeLink(publicDatagramPort: ingress.port) }
        defer { second.stop() }
        try check(!second.offersDatagrams, "A new link took the port back from the media listener")
        let idle = DispatchSemaphore(value: 0)
        viewer.releaseDatagramPort(ingress.port) { idle.signal() }
        try wait(idle, seconds: 3, "Releasing a port the hub does not hold never completed")

        try check(ended.read() == 0, "The link reported its end while it was alive")
        host.stop(link: link.id)
        try check(closed(first), "Stopping the host link left a stream open")
        Thread.sleep(forTimeInterval: 0.3)
        try check(ended.read() == 1 && host.linkCount == 0 && viewer.linkCount == 1, "The link did not end exactly once on both sides")
    }

    run("A dial-back link stays on streams when another socket holds the public UDP port") {
        let desktop = try EchoDesktop()
        defer { desktop.stop() }
        let viewer = ReverseDirectViewerHub()
        let ingress = try PublicIngress(hub: viewer)
        defer { ingress.stop() }
        guard let media = wildcardDatagramListener(ingress.port) else { throw CheckFailure("Could not occupy the UDP twin of the test port") }
        defer { media.cancel() }
        let link = try blocking { try await viewer.makeLink(publicDatagramPort: ingress.port) }
        defer { link.stop() }
        try check(!link.offersDatagrams && !link.datagramsAvailable, "A link claimed a UDP port another socket holds")
        let host = ReverseDirectHostHub(allowLoopback: true)
        let invitation = ReverseDirectOffer(link: link.id, key: link.key, endpoint: .init(host: "127.0.0.1", port: ingress.port),
                                            udp: link.offersDatagrams)
        try check(try blocking { await host.accept(invitation, localPort: desktop.port) } == .accepted, "The host did not dial back")
        try blocking { try await link.waitForControl(timeout: 3) }
        try check(try echo(Data("streams only".utf8), over: try stream(to: link.port)) == Data("streams only".utf8),
                  "Streams did not work without the public UDP port")
        try check(!host.sendsDatagrams(link: link.id), "The host sent bindings although the offer carried no datagram port")
    }

    run("A desktop TLS session and its DTLS flow cross a dial-back link behind the real listener ingress") {
        let credential = try AccountSessionCredential(id: UUID(), key: PairingKey.generate().data, scope: .full,
                                                      exp: Int64(Date().timeIntervalSince1970) + 600, persistent: false)
        let mediaKey = try PairingKey.generate().data
        let mediaIdentity = Data(UUID().uuidString.utf8)
        let hostHub = ReverseDirectHostHub(allowLoopback: true)
        let viewerHub = ReverseDirectViewerHub()
        let peers = Box<[Peer]>([])
        defer { for peer in peers.read() { peer.close() } }

        // Host: the desktop listener with its ingress framer and, like a media session, DTLS on the same port number.
        let hostPort = Box<UInt16>(0), hostSources = Box<[NWEndpoint]>([]), inputs = Box<[Double]>([]), rawRoutes = Box(0)
        var hostListeners: [NWListener] = []
        defer { for listener in hostListeners { listener.cancel() } }
        for _ in 0..<4 where hostListeners.isEmpty {
            let desktop = try readyListener(ConnectionApproval.serverParameters(legacyKey: PairingKey.generate(), lookup: { id in
                id == credential.id ? credential.pairingKey : nil
            })) { connection in
                let peer = Peer(connection: connection, handshakeTimeout: 6)
                peers.update { $0.append(peer) }
                // As in the app: a stream that failed its handshake only lets go of its socket with the last reference to it.
                peer.onClose = { [weak peer] _ in peers.update { $0.removeAll { $0 === peer } } }
                peer.onUnsecuredReady = { raw in
                    rawRoutes.update { $0 += 1 }
                    Task {
                        guard let first = try? await TCPByteStream(raw).read(count: 1),
                              (try? await ReverseDirect.ingress(on: raw, firstByte: first[first.startIndex])) == .offer else { raw.cancel(); return }
                        try? await ReverseDirect.serveOffer(on: raw, credentialKey: { $0 == credential.id ? credential.key : nil }) { offer, _ in
                            await hostHub.accept(offer, localPort: hostPort.read())
                        }
                    }
                }
                peer.onReady = { [weak peer] in
                    guard ConnectionApproval.authenticatedCredential(on: connection)?.id == credential.id else { peer?.close(); return }
                    hostSources.update { $0.append(connection.endpoint) }
                    if let hello = try? Wire.json(.hello, Hello(name: "dial-back host", width: 1440, height: 900, settings: .init(), canControl: true)) {
                        peer?.send(hello)
                    }
                }
                peer.onMessage = { message in
                    if message.kind == .input, let input = try? Wire.readJSON(RemoteInput.self, message.payload) { inputs.update { $0.append(input.x) } }
                }
                peer.start()
            }
            guard let port = desktop.port, let datagrams = try? readyListener(
                try MediaSecureTransport.dtlsParameters(sessionKey: mediaKey, identity: mediaIdentity), port: port, accept: { connection in
                    connection.start(queue: .global())
                    func echo() {
                        connection.receiveMessage { data, _, _, error in
                            if let data, !data.isEmpty { connection.send(content: data, completion: .idempotent) }
                            if error == nil { echo() }
                        }
                    }
                    echo()
                }) else { desktop.cancel(); continue }
            hostPort.set(port.rawValue)
            hostListeners = [desktop, datagrams]
        }
        guard !hostListeners.isEmpty else { throw CheckFailure("No free TCP and UDP port pair for the host listener") }

        // Viewer: its published listener, also behind the ingress framer, hands dialled streams to the hub.
        var published: (listener: NWListener, link: ReverseDirectViewerLink)?
        let adopted = Box(0), secured = Box(0)
        for _ in 0..<4 where published == nil {
            let listener = try readyListener(ConnectionApproval.serverParameters(legacyKey: PairingKey.generate(), lookup: { _ in nil })) { connection in
                let peer = Peer(connection: connection, handshakeTimeout: 6)
                peers.update { $0.append(peer) }
                peer.onClose = { [weak peer] _ in peers.update { $0.removeAll { $0 === peer } } }
                peer.onReady = { secured.update { $0 += 1 } }
                peer.onUnsecuredReady = { raw in
                    Task {
                        guard let first = try? await TCPByteStream(raw).read(count: 1),
                              (try? await ReverseDirect.ingress(on: raw, firstByte: first[first.startIndex])) == .link else { raw.cancel(); return }
                        await viewerHub.adopt(raw) { adopted.update { $0 += 1 } }
                    }
                }
                peer.start()
            }
            let link = try blocking { try await viewerHub.makeLink(publicDatagramPort: listener.port!.rawValue) }
            if link.offersDatagrams { published = (listener, link) } else { link.stop(); listener.cancel() }
        }
        guard let published else { throw CheckFailure("No free UDP twin for the viewer's published port") }
        defer { published.listener.cancel(); published.link.stop() }
        let link = published.link, publicPort = published.listener.port!.rawValue

        // The ingress refuses a prefix it does not know before any handler sees the stream.
        let junk = try stream(to: publicPort)
        junk.send(content: Data([0x52, 0x44, 0x50, 0x58, 0x01]) + Data(count: 81), completion: .contentProcessed { _ in })
        try check(closed(junk) && adopted.read() == 0 && secured.read() == 0, "An unknown prefix passed the listener ingress")

        // The offer reaches the host as it would through a relay: a plain stream into its desktop listener.
        let offer = ReverseDirectOffer(link: link.id, key: link.key, endpoint: .init(host: "127.0.0.1", port: publicPort), udp: link.offersDatagrams)
        try check(try blocking { try await ReverseDirect.request(offer, over: stream(to: hostPort.read()), credential: credential) } == .accepted,
                  "The host did not accept the offer through its listener ingress")
        try blocking { try await link.waitForControl(timeout: 3) }
        try check(rawRoutes.read() == 1 && adopted.read() == 1, "The offer or the control stream missed its raw route")

        // Desktop control: the trusted prefix and TLS-PSK of the session credential, end to end across the link.
        let greeted = DispatchSemaphore(value: 0)
        let remoteName = Box("")
        let viewer = Peer(connection: NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: link.port)!,
                                                   using: SecureTransport.parameters(key: credential.pairingKey, responsiveAcknowledgements: true)),
                          handshakeTimeout: 6)
        peers.update { $0.append(viewer) }
        viewer.onMessage = { [weak viewer] message in
            guard message.kind == .hello, let hello = try? Wire.readJSON(Hello.self, message.payload) else { return }
            remoteName.set(hello.name)
            var move = RemoteInput(kind: .move)
            move.x = 0.625; move.y = 0.5
            if let wire = try? Wire.json(.input, move) { viewer?.send(wire) { _ in greeted.signal() } }
        }
        viewer.start()
        try wait(greeted, seconds: 10, "The TLS session did not come up across the link")
        let deadline = Date().addingTimeInterval(3)
        while inputs.read().isEmpty, Date() < deadline { Thread.sleep(forTimeInterval: 0.02) }
        try check(remoteName.read() == "dial-back host" && inputs.read() == [0.625], "Framed messages did not cross the link both ways")
        try check(adopted.read() == 2 && hostSources.read().count == 1 && hostSources.read().allSatisfy { hostHub.ownsLocalEndpoint($0) },
                  "The session's stream was not attributed to the dial-back link at the host")

        // A stranger's key fails inside TLS at the host; the link itself grants nothing. As on a direct
        // route, the host does not tell the stranger, whose own handshake deadline ends the attempt.
        let stranger = Peer(connection: NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: link.port)!,
                                                     using: SecureTransport.parameters(key: PairingKey(data: try PairingKey.generate().data,
                                                         approvedConnectionID: credential.id, scope: .full), responsiveAcknowledgements: true)),
                            handshakeTimeout: 1, heartbeatInterval: 0.5)
        peers.update { $0.append(stranger) }
        let refused = DispatchSemaphore(value: 0)
        let strangerReady = Box(false)
        stranger.onReady = { strangerReady.set(true) }
        stranger.onClose = { _ in refused.signal() }
        stranger.start()
        try wait(refused, seconds: 8, "A stream with the wrong session key was left open")
        try check(!strangerReady.read() && hostSources.read().count == 1, "A wrong session key completed TLS across the link")

        // Video datagrams: DTLS with the media session key between the link's loopback port and the host's listener.
        let dtls = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: link.port)!,
                                using: try MediaSecureTransport.dtlsParameters(sessionKey: mediaKey, identity: mediaIdentity))
        defer { dtls.cancel() }
        let secure = DispatchSemaphore(value: 0)
        let echoed = Box<Data?>(nil)
        dtls.stateUpdateHandler = { state in if case .ready = state { secure.signal() } }
        dtls.start(queue: .global())
        try wait(secure, seconds: 8, "DTLS did not complete across the datagram bridge")
        let answered = DispatchSemaphore(value: 0)
        dtls.receiveMessage { data, _, _, _ in echoed.set(data); answered.signal() }
        let fragment = Data((0..<1_100).map { UInt8(truncatingIfNeeded: $0) })
        dtls.send(content: fragment, completion: .idempotent)
        try wait(answered, seconds: 5, "A full-size media datagram did not return across the link")
        try check(echoed.read() == fragment && link.datagramsAvailable, "The media datagram was changed in transit")
    }

    run("Dial-back is a local public direct route and a capability the peer has to advertise") {
        let route = AccountRoutePlan.Route.reverseDirect(host: "203.0.113.9", port: 15908)
        try check(route.kind == .publicDirect && route.usesDirectSocket && route.host == "203.0.113.9" && route.port == 15908 &&
                  route.relay == nil && route == .reverseDirect(host: "203.0.113.9", port: 15908),
                  "The dial-back route is not an ordinary public direct route")
        let text = String(decoding: try JSONEncoder().encode(route), as: UTF8.self)
        try check(!text.contains("relayAttempt") && !text.contains("selectedNode"), "The dial-back route encoded an ephemeral handle: \(text)")
        func peer(_ extra: String) throws -> AccountPeerState {
            try JSONDecoder().decode(AccountPeerState.self, from: Data(("""
            {"uuid":"7B0F6C0E-5A39-4B8C-9C4D-0D7E7C0A1F11","nid":123456789,"name":"Desk","platform":"macos","model":"Mac","appVersion":"1.0",
             "self":false,"online":true,"lastSeen":0,"status":"connectable"\(extra)}
            """).utf8))
        }
        try check(try peer("").dialBack == nil && peer(",\"dialBack\":true").dialBack == true,
                  "A snapshot without the capability was not read as an older device")
        let encoded = String(decoding: try JSONEncoder().encode(try peer("")), as: UTF8.self)
        try check(!encoded.contains("dialBack"), "An absent capability was written back into a snapshot")
    }

    run("Dial-back offers travel over a plain stream and a listener without the route reads as unsupported") {
        let credential = try AccountSessionCredential(id: credentialID, key: credentialKey, scope: .full, exp: Int64(Date().timeIntervalSince1970) + 60, persistent: false)
        let seen = Box<[ReverseDirectOffer]>([])
        let answer = Box(ReverseDirectReply.accepted)
        let host = try readyListener(ReverseDirect.streamParameters(loopback: true)) { connection in
            connection.start(queue: .global())
            Task {
                guard let first = try? await TCPByteStream(connection).read(count: 1),
                      (try? await ReverseDirect.ingress(on: connection, firstByte: first[first.startIndex])) == .offer else { connection.cancel(); return }
                try? await ReverseDirect.serveOffer(on: connection, credentialKey: { $0 == credentialID ? credentialKey : nil }) { offer, id in
                    seen.update { $0.append(offer) }
                    return id == credentialID ? answer.read() : .refused(.invalid)
                }
            }
        }
        defer { host.cancel() }
        let port = host.port!.rawValue
        let sent = offer()
        try check(try blocking { try await ReverseDirect.request(sent, over: stream(to: port), credential: credential) } == .accepted &&
                  seen.read() == [sent], "The offer or its answer was lost in transit")
        answer.set(.refused(.disabled))
        try check(try blocking { try await ReverseDirect.request(offer(), over: stream(to: port), credential: credential) } == .refused(.disabled),
                  "A refusal was not delivered")
        let stranger = try AccountSessionCredential(id: UUID(), key: credentialKey, scope: .full, exp: Int64(Date().timeIntervalSince1970) + 60, persistent: false)
        try rejects("An offer under an unknown credential was answered") {
            _ = try blocking { try await ReverseDirect.request(offer(), over: stream(to: port), credential: stranger) }
        }
        try check(seen.read().count == 2, "An unauthenticated offer reached the decision")

        let legacy = try readyListener(ReverseDirect.streamParameters(loopback: true)) { connection in
            connection.start(queue: .global())
            connection.receive(minimumIncompleteLength: 1, maximumLength: 1) { _, _, _, _ in connection.cancel() }
        }
        defer { legacy.cancel() }
        do {
            _ = try blocking { try await ReverseDirect.request(offer(), over: stream(to: legacy.port!.rawValue), credential: credential) }
            throw CheckFailure("A listener that closed the request was treated as an answer")
        } catch let error as ReverseDirectError {
            try check(error == .unsupported, "A closed request was reported as \(error)")
        }
    }
}
