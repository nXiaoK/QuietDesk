import Foundation
import QuietDeskCore

func runSessionLinkSummaryChecks() {
    run("Session signal uses only fresh RTT and reduces bars for observed loss") {
        func bars(_ rtt: Double?, _ loss: Double? = nil) -> Int? {
            SessionLinkSummary(path: .direct, rtt: rtt, loss: loss).bars
        }
        try check(bars(nil) == nil && bars(-1) == nil && bars(.nan) == nil && bars(.infinity) == nil, "missing RTT")
        try check(bars(0) == 4 && bars(50) == 3 && bars(120) == 2 && bars(220) == 1, "RTT bands")
        try check(bars(2, 0.01) == 3 && bars(2, 0.03) == 2 && bars(2, 0.10) == 1, "loss ceiling")
    }
    run("A direct video path never erases the charge of a live exchange control channel") {
        let exchange = SessionLinkSummary(path: .mutual, node: "Tokyo", punched: true, rtt: 12)
        let free = SessionLinkSummary(path: .lan, rtt: 3)
        try check(exchange.metered && exchange.cost != free.cost && exchange.name.contains("Tokyo"), "mixed paths")
        try check(!exchange.charge.contains("0 MB") && free.usage == nil && !free.metered, "missing sample")
        try check(SessionLinkSummary(path: .owned, node: "bad\nname", rtt: nil).node == nil, "untrusted title")
        try check(SessionLinkSummary.volume(18_000_000).hasSuffix("MB"), "volume scale")
    }
    run("Assistance charges require the current handoff, session and monotonic acknowledged bytes") {
        let session = UUID().uuidString
        func reading(_ id: String, own: Bool = false, tunnel: Bool = true, usage: String = "80", platform: Bool = false,
                     invitation: String = "current", remaining: String = "120") throws -> TemporaryAssistance.Status {
            let raw = """
            {"state":"approved","invite":"\(invitation)",
             "handoff":{"session":"\(session)", "owned":\(own), "localPort":\(tunnel ? "47888" : "null"),
                        "password":"synthetic","relay":{"deviceID":"\(session)","endpoint":"invalid","ticket":""}},
             "consumption":{"session":"\(id)","name":"Relay TEST",
                   "usage":{"lastBudget":true,"platform":\(platform),"used":"\(usage)","reserved":"30","remaining":"\(remaining)"}}}
            """
            return try JSONDecoder().decode(TemporaryAssistance.Status.self, from: Data(raw.utf8))
        }
        guard var link = TemporaryAssistance.Link(try reading(UUID().uuidString)) else { throw DeskError.invalid("Bad test handoff") }
        try check(link.summary(rtt: nil).path == .unclassifiedRelay && link.summary(rtt: nil).metered, "wrong session shown as free")
        link.renew(try reading(session, invitation: "old"))
        link.renew(try reading(session, usage: "-1"))
        link.renew(try reading(session, remaining: "29"))
        try check(link.summary(rtt: nil).usage == nil, "stale or invalid billing accepted")
        link.renew(try reading(session))
        link.renew(try reading(session, usage: "1"))
        link.renew(try reading(session, usage: "100", platform: true))
        let current = link.summary(rtt: 45)
        try check(current.usage?.lastBudget == true && current.usage?.used == 80 && current.path == .mutual &&
                  current.bars == 4 && current.usage?.remaining == 120, "inconsistent session meter")
        let own = TemporaryAssistance.Link(try reading(session, own: true, tunnel: false))?.summary(rtt: nil)
        try check(own?.path == .owned && own?.usage == nil, "private session charged")
        let bad = try reading(session, own: true)
        try check(TemporaryAssistance.Link(bad) == nil, "ambiguous path accepted")
    }
}
