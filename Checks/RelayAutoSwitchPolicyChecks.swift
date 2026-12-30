import Foundation
import QuietDeskCore

func runRelayAutoSwitchPolicyChecks() {
    run("Relay auto switch waits for a sustained stall and the settle time") {
        var policy = RelayAutoSwitchPolicy()
        policy.begin(node: "a", at: 0)
        for step in 1...3 {
            try check(!policy.observe(roundTrip: 500, lossHigh: false, at: Double(step) * 5), "Switched before the stall was sustained")
        }
        try check(!policy.observe(roundTrip: 500, lossHigh: false, at: 20), "Switched while the node was still settling")
        try check(!policy.observe(roundTrip: 40, lossHigh: false, at: 25), "A good sample did not clear the stall")
        for step in 0..<3 {
            try check(!policy.observe(roundTrip: 500, lossHigh: false, at: 60 + Double(step) * 5), "Stall streak survived a good sample")
        }
        try check(policy.observe(roundTrip: 500, lossHigh: false, at: 75), "A sustained stall was not reported")
        try check(!policy.observe(roundTrip: .nan, lossHigh: false, at: 80), "An invalid sample was counted")
    }

    run("Relay auto switch counts moderate delay only with media loss") {
        var policy = RelayAutoSwitchPolicy()
        policy.begin(node: "a", at: 0)
        var reported = false
        for step in 0..<6 { reported = policy.observe(roundTrip: 200, lossHigh: false, at: 100 + Double(step) * 5) || reported }
        try check(!reported, "Moderate delay without loss was treated as a stall")
        for step in 0..<4 { reported = policy.observe(roundTrip: 200, lossHigh: true, at: 200 + Double(step) * 5) }
        try check(reported, "Moderate delay with loss was not treated as a stall")
    }

    run("Relay auto switch tries unknown nodes once and then keeps the fastest") {
        var policy = RelayAutoSwitchPolicy()
        policy.begin(node: "a", at: 0)
        for step in 0..<4 { _ = policy.observe(roundTrip: 400, lossHigh: false, at: 100 + Double(step) * 5) }
        try check(policy.target(among: ["a"], at: 120) == nil, "A single node offered a target")
        try check(policy.target(among: ["a", "b", "c"], at: 120) == "b", "The first unmeasured node was not chosen")
        policy.begin(node: "b", at: 120)
        for step in 0..<4 { _ = policy.observe(roundTrip: 380, lossHigh: false, at: 200 + Double(step) * 5) }
        try check(policy.target(among: ["a", "b", "c"], at: 220) == "c", "The remaining unmeasured node was not chosen")
        policy.begin(node: "c", at: 220)
        for step in 0..<4 { _ = policy.observe(roundTrip: 390, lossHigh: false, at: 300 + Double(step) * 5) }
        try check(policy.target(among: ["a", "b", "c"], at: 320) == nil, "Switched between nodes that are equally slow")
        policy.begin(node: "a", at: 320)
        for step in 0..<4 { _ = policy.observe(roundTrip: 900, lossHigh: false, at: 400 + Double(step) * 5) }
        try check(policy.target(among: ["a", "b", "c"], at: 420) == "b", "The fastest measured node was not chosen")
        try check(policy.target(among: ["a", "b", "c"], at: 2_000) == nil, "A target was chosen without a current measurement")
    }

    run("Relay auto switch rests after an attempt") {
        var policy = RelayAutoSwitchPolicy()
        policy.begin(node: "a", at: 0)
        for step in 0..<3 { _ = policy.observe(roundTrip: 500, lossHigh: false, at: 100 + Double(step) * 5) }
        try check(policy.observe(roundTrip: 500, lossHigh: false, at: 115), "The stall was not reported")
        policy.rest(at: 115)
        for step in 1...11 {
            try check(!policy.observe(roundTrip: 500, lossHigh: false, at: 115 + Double(step) * 5), "Retried during the rest")
        }
        try check(policy.observe(roundTrip: 500, lossHigh: false, at: 175), "Did not retry after the rest")
    }
}
