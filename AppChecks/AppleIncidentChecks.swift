@testable import QuietDeskCore
import Foundation

private actor Receiver: AccountKernelBridge {
    var received: [String] = []

    func request(_ data: Data) async throws -> Data {
        let input = try JSONSerialization.jsonObject(with: data) as! [String: Any]
        precondition(input["op"] as? String == "account.telemetry.send")
        let params = input["params"] as! [String: Any]
        precondition(Set(params.keys) == ["incident", "revision"])
        precondition(params["revision"] as? String == String(repeating: "f", count: 32))
        let item = params["incident"] as! [String: Any]
        precondition(Set(item.keys) == ["role", "stage", "kind", "reason", "version", "build", "arch"])
        precondition(item["role"] as? String == "app" && item["stage"] as? String == "app")
        precondition(item["version"] as? String == "0.9.1" && item["build"] as? Int == 9)
        precondition(item["reason"] as? String == "unknown")
        received.append((item["kind"] as! String) + "/" + (item["arch"] as! String))
        return try JSONSerialization.data(withJSONObject: ["id": input["id"]!, "result": ["ok": true]])
    }
}

@main
private struct AppleIncidentChecks {
    static func main() async throws {
        let rev = String(repeating: "f", count: 32)
        let start = Date(timeIntervalSince1970: 1_700_000_000)
        let now = start.addingTimeInterval(120)
        func sample(_ begin: Double = 15, _ end: Double = 45, kind: AppleIncidentSample.Kind = .crash,
                    version: String = "0.9.1", build: UInt32 = 9, arch: String = "arm64e") -> AppleIncidentSample {
            .init(begin: start.addingTimeInterval(begin), end: start.addingTimeInterval(end), version: version,
                  build: build, kind: kind, architecture: arch)
        }
        var window = AppleIncidentWindow(revision: rev, saved: nil, now: start)
        func claim(_ items: [AppleIncidentSample]) -> AppleIncidentSample? {
            window.claim(items, now: now, version: "0.9.1", build: 9)
        }
        let invalid = [sample(-12), sample(-3, -1), sample(56, 55), sample(15, 121), sample(version: "0.9.0"), sample(build: 8)]
        precondition(claim(invalid) == nil)
        let crash = claim([sample(kind: .hang), sample()])!
        precondition(crash.kind == .crash && claim([sample()]) == nil)
        let saved = try JSONEncoder().encode(window)
        precondition(!String(decoding: saved, as: UTF8.self).contains(rev))
        window = AppleIncidentWindow(revision: rev, saved: saved, now: now)
        precondition(window.since == start && claim([sample()]) == nil)
        let hang = claim([sample(59, 64, kind: .hang, arch: "x86_64")])!
        let unknown = claim([sample(65, 68, arch: "do-not-forward")])!
        precondition(window.claim([sample(70, 80)], now: now.addingTimeInterval(14 * 86_400),
                                  version: "0.9.1", build: 9) == nil)
        for stale in [AppleIncidentWindow(revision: "changed", saved: saved, now: now),
                      AppleIncidentWindow(revision: rev, saved: Data([0, 1]), now: now),
                      AppleIncidentWindow(revision: rev, saved: saved, now: start.addingTimeInterval(20))] {
            window = stale
            precondition(claim([sample()]) == nil)
        }
        let receiver = Receiver()
        for item in [crash, hang, unknown] { await item.send(revision: rev, through: receiver) }
        let received = await receiver.received
        precondition(received == ["nativeCrash/arm64", "notResponding/x64", "nativeCrash/unknown"])
        print("PASS Apple crash and hang classification, consent boundary, restart, expiry and payload allowlist")
    }
}
