import Foundation
@testable import QuietDeskCore

func runSessionClockChecks() {
    run("Session clock reports finite monotonic seconds") {
        let first = SessionClock.now
        var previous = first
        for _ in 0..<1_000 {
            let next = SessionClock.now
            try check(next.isFinite && next >= previous, "Session clock moved backwards")
            previous = next
        }
        Thread.sleep(forTimeInterval: 0.02)
        try check(SessionClock.now - first >= 0.015, "Session clock does not use elapsed seconds")
        let uptime = SessionClock.uptime
        Thread.sleep(forTimeInterval: 0.02)
        try check(SessionClock.uptime - uptime >= 0.015, "Uptime does not use elapsed seconds")
    }

    run("A simulated sleep gap expires idle and RTT state in the same continuous time domain") {
        let beforeSleep = SessionClock.now
        var idle = SessionIdlePolicy(now: beforeSleep)
        var probe = RoundTripProbe()
        guard let old = probe.begin(at: beforeSleep) else { throw CheckFailure("No pre-sleep probe") }
        let afterWake = beforeSleep + 3_600
        try check(idle.tick(now: afterWake, attended: false) && idle.isPaused, "Sleep interval did not count toward idle pause")
        try check(probe.complete(old, at: afterWake) == nil, "Pre-sleep RTT survived a long sleep gap")
        try check(idle.activity(now: afterWake, attended: true), "Attended activity could not resume after wake")
        guard let current = probe.begin(at: afterWake) else { throw CheckFailure("No post-wake probe") }
        try check(probe.complete(old, at: afterWake + 0.01) == nil, "Old echo completed a post-wake probe")
        try check(probe.complete(current, at: afterWake + 0.02) != nil, "Fresh post-wake probe did not recover")
    }

    run("Regular local ticks never extend a dead peer's liveness deadline") {
        var grace = LocalSchedulingGrace(now: 0)
        for tick in 1...100 {
            let now = Double(tick) * 0.1
            try check(!grace.observe(now: now, interval: 0.1, allowance: 1), "Regular tick looked suspended")
            try check(!grace.isActive(at: now), "Regular tick granted grace")
        }
    }
    run("A scheduling gap grants only a bounded fresh response window") {
        var grace = LocalSchedulingGrace(now: 0)
        try check(grace.observe(now: 60, interval: 0.1, allowance: 1), "Suspension was not detected")
        try check(grace.until == 61 && grace.isActive(at: 60), "Missing fresh response window")
        for tick in 1...10 { grace.observe(now: 60 + Double(tick) * 0.1, interval: 0.1, allowance: 1) }
        try check(!grace.isActive(at: 61), "Normal ticks extended grace indefinitely")
        try check(!grace.observe(now: .nan, interval: 0.1, allowance: 1), "Accepted NaN")
        try check(!grace.observe(now: 0, interval: 0.1, allowance: 1), "Accepted backwards time")
        try check(grace.observe(now: 120, interval: 0.1, allowance: 1), "A later local suspension was ignored")
    }
    run("Recurring queue stalls leave time for a real pong and let a silent route expire") {
        var clock = MediaSchedulingClock(uptime: 10)
        var policy = MediaPathPolicy(capable: true, now: clock.now)
        _ = policy.tick(now: clock.now)
        guard let probe = policy.probeID else { throw CheckFailure("No probe") }
        _ = policy.probeSucceeded(id: probe, now: clock.now)
        _ = policy.mediaBecameUsable(epoch: policy.epoch, path: .udp, now: clock.now)
        let challenge = Data([1])
        var challenges = MediaDatagramChallenges()
        challenges.sent(challenge, at: clock.now)

        _ = clock.observe(uptime: 60)
        try check(policy.tick(now: clock.now).isEmpty, "Local scheduling gap immediately killed UDP")
        guard let pong = challenges.answer(challenge, at: clock.now) else { throw CheckFailure("An outstanding nonce was lost at resume") }
        try check(pong.sentAt < clock.lastGapAt, "A pre-gap challenge supplied a fresh RTT")
        policy.receivedPong(epoch: policy.epoch, now: clock.now)
        for tick in 0..<11 {
            _ = clock.observe(uptime: 60.1 + Double(tick) * 0.4)
            try check(policy.tick(now: clock.now).isEmpty, "Repeated stalls overran the pong budget")
            _ = clock.observe(uptime: 60.17 + Double(tick) * 0.4)
            if tick < 10 { try check(policy.tick(now: clock.now).isEmpty, "The route lost its remaining response window") }
        }
        _ = clock.observe(uptime: 64.33)
        try check(!policy.tick(now: clock.now).isEmpty && policy.lastReason == .noPong, "Recurring stalls refreshed silent UDP indefinitely")
    }
    run("A pending initial probe keeps its remaining observation time after a stall") {
        var clock = MediaSchedulingClock(uptime: 10)
        var policy = MediaPathPolicy(capable: true, now: clock.now)
        _ = policy.tick(now: clock.now)
        _ = clock.observe(uptime: 60)
        try check(policy.tick(now: clock.now).isEmpty, "A stalled queue expired the initial probe")
        for tick in 1...15 {
            _ = clock.observe(uptime: 60 + Double(tick) / 10)
            let actions = policy.tick(now: clock.now)
            if tick < 15 { try check(actions.isEmpty, "Initial probe lost its remaining response window") }
            else { try check(!actions.isEmpty && policy.lastReason == .probeTimeout, "Silent initial probe lost its timeout") }
        }
    }
    run("An overdue video trial waits for a pending retry while liveness remains independent") {
        var policy = MediaPathPolicy(capable: true, now: 0)
        _ = policy.tick(now: 0)
        guard let probe = policy.probeID else { throw CheckFailure("No probe") }
        _ = policy.probeSucceeded(id: probe, now: 0.1)
        policy.receivedPong(epoch: policy.epoch, now: 3)
        try check(policy.tick(now: 3.2, allowTrialTimeout: false).isEmpty && policy.udpMediaFailures == 0,
                  "An overdue deadline spent the budget while the coordinator was retrying")
        try check(policy.tick(now: 3.3) == [.reduceLoad(.network), .retryUDP],
                  "An observable silent trial lost its timeout")
        try check(policy.tick(now: 4.1, allowTrialTimeout: false) == [.selectPath(.tcp, epoch: 2, reason: .noPong)],
                  "A pending media retry suppressed lost UDP liveness")
    }
}
