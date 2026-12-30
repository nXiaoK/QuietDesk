import Foundation
import Network
import QuietDeskCore

func runRelayNodeProbeChecks() {
    run("Relay nodes rank by delay with failed attempts penalised, unmeasured before failed routes") {
        let a = try RelayEndpoint(address: "tls://a.example:7443"), b = try RelayEndpoint(address: "tls://b.example:7443")
        let c = try RelayEndpoint(address: "tls://c.example:7443"), d = try RelayEndpoint(address: "tls://d.example:7443")
        let measured: [RelayEndpoint: RelayNodeProbe.Measurement] = [
            a: .init(milliseconds: 30, attempts: 3, failures: 1),   // 230
            b: .init(milliseconds: 80, attempts: 3, failures: 0),   // 80
            c: .init(milliseconds: nil, attempts: 3, failures: 3)]
        try check(RelayNodeProbe.ranked([d, c, a, b], by: measured).map(\.endpoint) == [b, a, d, c], "Nodes ranked in the wrong order")
        try check(RelayNodeProbe.ranked([a, b], by: [:]).map(\.endpoint) == [a, b], "Unmeasured nodes lost their configured order")
        let tie: [RelayEndpoint: RelayNodeProbe.Measurement] = [a: .init(milliseconds: 40, attempts: 3, failures: 0),
                                                                 b: .init(milliseconds: 40, attempts: 3, failures: 0)]
        try check(RelayNodeProbe.ranked([b, a], by: tie).map(\.endpoint) == [b, a], "Equal nodes were reordered")
    }

    run("Relay node selection handles a simulated regional outage and old nodes") {
        let a = try RelayEndpoint(address: "a.example"), b = try RelayEndpoint(address: "b.example")
        let c = try RelayEndpoint(address: "c.example"), d = try RelayEndpoint(address: "d.example")
        let measurements: [RelayEndpoint: RelayNodeProbe.Measurement] = [
            a: .init(milliseconds: 50, attempts: 3, failures: 0),
            b: .init(milliseconds: 10, attempts: 3, failures: 0),
            c: .init(milliseconds: 1, attempts: 3, failures: 0),
            d: .init(milliseconds: nil, attempts: 3, failures: 3)
        ]
        let ranks: [RelayEndpoint: RelayNodeProbe.Presence] = [a: .online, b: .online, c: .offline, d: .online]
        let selected = RelayNodeProbe.ranked([a, b, c, d], by: measurements, presence: ranks)
        try check(selected.map(\.endpoint) == [b, a, c, d],
                  "A failed or offline region took precedence over a reachable online region")
        try check(selected.first?.reason == .relayHostOnline, "The selection lost its authenticated presence evidence")
        let unknown = RelayNodeProbe.ranked([d, c], by: [:], presence: [c: .sharedConfiguration])
        try check(unknown.map(\.endpoint) == [c, d] && unknown.first?.reason == .relaySharedConfiguration,
                  "Unmeasured legacy paths lost their shared-configuration fallback")
    }

    run("A relay probe times a local TCP accept and reports a closed port as unreachable") {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { $0.cancel() }
        listener.start(queue: DispatchQueue(label: "relay-probe-check"))
        defer { listener.cancel() }
        try wait(ready, "Probe listener did not start")
        guard let port = listener.port?.rawValue else { throw CheckFailure("Probe listener has no port") }
        let open = try RelayEndpoint(address: "tls://127.0.0.1:\(port)")
        let result = Box<RelayNodeProbe.Measurement?>(nil)
        let done = DispatchSemaphore(value: 0)
        Task { result.set(await RelayNodeProbe.measure(open, attempts: 2, timeout: 2)); done.signal() }
        try wait(done, "Probe of an open port did not finish")
        let measured = result.read()
        try check(measured?.failures == 0 && (measured?.milliseconds ?? -1) >= 0 && (measured?.milliseconds ?? 9_999) < 2_000,
                  "Open port was not measured: \(String(describing: measured))")
        listener.cancel()
        Thread.sleep(forTimeInterval: 0.2)
        let closed = try RelayEndpoint(address: "tls://127.0.0.1:\(port)")
        let started = Date()
        Task { result.set(await RelayNodeProbe.measure(closed, attempts: 1, timeout: 2)); done.signal() }
        try wait(done, "Probe of a closed port did not finish")
        try check(result.read()?.milliseconds == nil && result.read()?.failures == 1, "Closed port was reported reachable")
        try check(Date().timeIntervalSince(started) < 2.5, "Closed port probe outlived its timeout")

        let recoveryParameters = NWParameters.tcp
        recoveryParameters.allowLocalEndpointReuse = true
        recoveryParameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: port)!)
        let recovered = try NWListener(using: recoveryParameters)
        defer { recovered.cancel() }
        recovered.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        recovered.newConnectionHandler = { $0.cancel() }
        recovered.start(queue: DispatchQueue(label: "relay-probe-recovery"))
        try wait(ready, "Relay fixture did not recover on the same endpoint")
        Task { result.set(await RelayNodeProbe.measure(open, attempts: 1, timeout: 2)); done.signal() }
        try wait(done, "Recovered relay was not measured")
        try check(result.read()?.milliseconds != nil && result.read()?.failures == 0,
                  "A previous outage prevented the recovered endpoint from being selected")
    }
}
