import Foundation
import QuietDeskCore

func runPointerMovePacingChecks() {
    func move(_ value: Double) -> RemoteInput {
        var input = RemoteInput(kind: .move)
        input.x = value; input.y = 1 - value
        return input
    }

    func same(_ actual: RemoteInput?, _ expected: RemoteInput) throws -> Bool {
        guard let actual else { return false }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(actual) == encoder.encode(expected)
    }

    run("Pointer pacing sends the first move immediately and retains the complete latest payload") {
        var pacer = PointerMovePacer()
        let first = move(0.1)
        try check(try same(pacer.offer(first, now: 0), first), "First movement was delayed")
        try check(pacer.nextDelay(now: 0) == nil, "A sent move was still pending")
        _ = pacer.offer(move(0.2), now: 0.005)
        var latest = move(0.9)
        latest.flags = 0x20_000; latest.button = 2; latest.clicks = 3
        latest.keyCode = 42; latest.deltaX = 1.5; latest.deltaY = -2.5
        latest.isRepeat = true; latest.independentCapsLock = true
        try check(pacer.offer(latest, now: 0.01) == nil, "An early move exceeded the sending rate")
        try check(abs((pacer.nextDelay(now: 0.01) ?? -1) - (PointerMovePacer.interval - 0.01)) < 1e-12,
                  "Replacing the payload postponed its deadline")
        try check(pacer.takeDue(now: PointerMovePacer.interval - 0.000_001) == nil, "A timer emitted early")
        try check(try same(pacer.takeDue(now: PointerMovePacer.interval), latest), "Latest move lost fields or was not sent")
        try check(pacer.takeDue(now: PointerMovePacer.interval) == nil && pacer.nextDelay(now: 1) == nil,
                  "A coalesced move was emitted more than once")
    }

    run("125 Hz input uses approximately 60 Hz timer slots instead of dropping to 41 Hz") {
        var pacer = PointerMovePacer()
        var sends: [(TimeInterval, RemoteInput)] = []
        var now = 0.0
        if let input = pacer.offer(move(0), now: now) { sends.append((now, input)) }
        for index in 1...125 {
            let eventAt = Double(index) / 125
            while let delay = pacer.nextDelay(now: now), now + delay <= eventAt {
                now += delay
                if let input = pacer.takeDue(now: now) { sends.append((now, input)) }
            }
            now = eventAt
            if let input = pacer.offer(move(Double(index) / 125), now: now) { sends.append((now, input)) }
        }
        if let delay = pacer.nextDelay(now: now) {
            now += delay
            if let input = pacer.takeDue(now: now) { sends.append((now, input)) }
        }
        try check((60...62).contains(sends.count), "125 Hz input produced \(sends.count) moves instead of about 60 per second")
        for pair in zip(sends, sends.dropFirst()) {
            try check(abs(pair.1.0 - pair.0.0 - PointerMovePacer.interval) < 1e-10,
                      "Input timing changed the established timer cadence")
        }
        try check(sends.last?.1.x == 1 && pacer.nextDelay(now: now) == nil, "The final 125 Hz position was lost")
    }

    run("A stopped mouse still emits its final pending position without a later input event") {
        var pacer = PointerMovePacer()
        _ = pacer.offer(move(0), now: 0)
        let final = move(0.7)
        try check(pacer.offer(final, now: 0.004) == nil, "The final movement bypassed pacing")
        guard let delay = pacer.nextDelay(now: 0.004) else { throw CheckFailure("No timer was requested for the final position") }
        try check(try same(pacer.takeDue(now: 0.004 + delay), final), "Stopping the mouse discarded the final position")
        try check(pacer.takeDue(now: 1) == nil && pacer.nextDelay(now: 1) == nil, "An idle mouse replayed a previous move")
    }

    run("A late pointer timer sends one latest move without spending missed slots as a burst") {
        var pacer = PointerMovePacer()
        _ = pacer.offer(move(0), now: 0)
        _ = pacer.offer(move(0.4), now: 0.001)
        try check(pacer.takeDue(now: 1)?.x == 0.4, "A delayed timer lost the pending move")
        try check(pacer.offer(move(0.8), now: 1.001) == nil && pacer.takeDue(now: 1.002) == nil,
                  "Late timer credit created a burst")
        guard let delay = pacer.nextDelay(now: 1.002) else { throw CheckFailure("No deadline after a late timer") }
        try check(pacer.takeDue(now: 1.002 + delay)?.x == 0.8, "Late timer recovery lost new movement")
    }

    run("Flushing before buttons, dragging, scrolling and release leaves no old move after the event") {
        for kind in [RemoteInput.Kind.down, .drag, .scroll, .up] {
            var pacer = PointerMovePacer()
            var wire: [RemoteInput] = []
            if let input = pacer.offer(move(0), now: 0) { wire.append(input) }
            _ = pacer.offer(move(0.5), now: 0.001)
            if let input = pacer.flush(now: 0.002) { wire.append(input) }
            wire.append(RemoteInput(kind: kind))
            try check(wire.map(\.kind) == [.move, .move, kind] && wire[1].x == 0.5,
                      "Pending movement crossed a reliable \(kind) event")
            try check(pacer.flush(now: 0.002) == nil && pacer.takeDue(now: 1) == nil,
                      "A move was replayed after \(kind)")
        }
    }

    run("Cancel and reentry discard old movement and stale timer calls cannot replay it") {
        var pacer = PointerMovePacer()
        _ = pacer.offer(move(0), now: 0)
        _ = pacer.offer(move(0.2), now: 0.001)
        pacer.cancel(); pacer.cancel()
        try check(pacer.nextDelay(now: 0.002) == nil && pacer.takeDue(now: 0.002) == nil,
                  "Cancellation retained an old movement")
        try check(pacer.offer(move(0.8), now: 0.003)?.x == 0.8, "Reentry delayed the first fresh move")
        _ = pacer.offer(move(0.9), now: 0.004)
        try check(pacer.takeDue(now: PointerMovePacer.interval) == nil, "An old timer emitted the previous burst's move")
        try check(pacer.takeDue(now: 0.003 + PointerMovePacer.interval)?.x == 0.9,
                  "Reentry lost its new pending move")
    }

    run("Invalid or reversed times cannot replace pending movement or advance its deadline") {
        var pacer = PointerMovePacer()
        _ = pacer.offer(move(0), now: 10)
        _ = pacer.offer(move(0.4), now: 10.005)
        for invalid in [Double.nan, .infinity, -.infinity, -1, 9, .greatestFiniteMagnitude] {
            try check(pacer.offer(move(0.9), now: invalid) == nil && pacer.takeDue(now: invalid) == nil
                      && pacer.nextDelay(now: invalid) == nil, "Invalid time changed pacing")
        }
        try check(pacer.takeDue(now: 10 + PointerMovePacer.interval)?.x == 0.4,
                  "Invalid time discarded or replaced the previous valid input")
    }

    run("An invalid boundary flush cancels pending movement instead of replaying it later") {
        var pacer = PointerMovePacer()
        _ = pacer.offer(move(0), now: 10)
        _ = pacer.offer(move(0.4), now: 10.005)
        try check(pacer.flush(now: 9) == nil && pacer.takeDue(now: 11) == nil,
                  "A failed flush replayed movement beyond a reliable event boundary")
    }

    run("Non-move events and invalid payloads never overwrite a valid pending pointer position") {
        var pacer = PointerMovePacer()
        _ = pacer.offer(move(0), now: 0)
        let pending = move(0.3)
        _ = pacer.offer(pending, now: 0.001)
        var badX = move(0); badX.x = .nan
        var badY = move(0); badY.y = 1.1
        var badKey = move(0); badKey.keyCode = 128
        var badDelta = move(0); badDelta.deltaX = .infinity
        for invalid in [RemoteInput(kind: .down), RemoteInput(kind: .drag), badX, badY, badKey, badDelta] {
            try check(pacer.offer(invalid, now: 0.005) == nil, "An invalid or non-move input was emitted")
        }
        try check(try same(pacer.takeDue(now: PointerMovePacer.interval), pending), "Rejected input poisoned the pending move")
    }

    run("High-refresh pointer pacing scales to 120 Hz and drag pacing coalesces bursts safely") {
        try check(abs(PointerMovePacer.interval(forFramesPerSecond: 30) - (1.0 / 60)) < 1e-12, "Sub-60 fps lowered pointer rate")
        try check(abs(PointerMovePacer.interval(forFramesPerSecond: 90) - (1.0 / 90)) < 1e-12, "90 fps did not use 90 Hz pointer rate")
        try check(abs(PointerMovePacer.interval(forFramesPerSecond: 240) - (1.0 / 120)) < 1e-12, "240 fps exceeded the 120 Hz pointer ceiling")
        var pacer = PointerMovePacer()
        _ = pacer.offer(move(0.1), now: 0)
        _ = pacer.offer(move(0.5), now: 0.002)
        pacer.setInterval(1.0 / 120)
        try check(abs((pacer.nextDelay(now: 0.002) ?? -1) - ((1.0 / 120) - 0.002)) < 1e-12,
                  "Switching to 120 Hz kept the slower 60 Hz deadline")
        try check(pacer.takeDue(now: 1.0 / 120)?.x == 0.5, "120 Hz deadline did not emit pending move")

        var dragPacer = PointerMovePacer(interval: 1.0 / 120, allowsDrag: true)
        var d1 = RemoteInput(kind: .drag); d1.x = 0.2; d1.y = 0.3; d1.button = 0
        var d2 = RemoteInput(kind: .drag); d2.x = 0.4; d2.y = 0.5; d2.button = 0
        var d3 = RemoteInput(kind: .drag); d3.x = 0.8; d3.y = 0.9; d3.button = 0
        try check(dragPacer.offer(d1, now: 0)?.x == 0.2, "First drag in a gesture was delayed")
        try check(dragPacer.offer(d2, now: 0.001) == nil && dragPacer.offer(d3, now: 0.002) == nil,
                  "Back-to-back drags bypassed pacing")
        try check(dragPacer.pendingButton == 0, "Pending drag button was not exposed")
        try check(dragPacer.takeDue(now: 1.0 / 120)?.x == 0.8, "Coalesced drag lost final position")
    }

    run("Extended mouse buttons and coalesced pointer relative deltas validate and accumulate accurately") {
        for validButton in [0, 1, 2, 3, 4, 31] {
            var down = RemoteInput(kind: .down); down.x = 0.5; down.y = 0.5; down.button = validButton
            try down.validate()
        }
        for invalidButton in [-1, 32] {
            var down = RemoteInput(kind: .down); down.x = 0.5; down.y = 0.5; down.button = invalidButton
            try check((try? down.validate()) == nil, "Accepted out-of-range button \(invalidButton)")
        }

        var partialDelta = move(0.5); partialDelta.pointerDeltaX = 4
        try check((try? partialDelta.validate()) == nil, "Accepted single-axis pointerDelta without matching axis")
        var clickWithDelta = RemoteInput(kind: .down); clickWithDelta.pointerDeltaX = 1; clickWithDelta.pointerDeltaY = 1
        try check((try? clickWithDelta.validate()) == nil, "Accepted pointerDelta on a button-down event")
        var hugeDelta = move(0.5); hugeDelta.pointerDeltaX = RemoteInput.maximumPointerDelta + 1; hugeDelta.pointerDeltaY = 0
        try check((try? hugeDelta.validate()) == nil, "Accepted out-of-bounds pointerDelta")

        var pacer = PointerMovePacer(interval: 1.0 / 120, allowsDrag: true)
        var m0 = move(0.1); m0.pointerDeltaX = 3; m0.pointerDeltaY = -2
        try check(pacer.offer(m0, now: 0)?.pointerDeltaX == 3, "Initial move delta was delayed")

        var m1 = move(0.2); m1.pointerDeltaX = 4.5; m1.pointerDeltaY = -1.5
        var m2 = move(0.3); m2.pointerDeltaX = 6.25; m2.pointerDeltaY = 3.5
        let m3 = move(0.4) // Synthetic zero-delta follow-up preserves accumulated hardware delta
        try check(pacer.offer(m1, now: 0.001) == nil && pacer.offer(m2, now: 0.002) == nil && pacer.offer(m3, now: 0.003) == nil,
                  "Coalesced moves emitted before pacing slot")
        guard let coalesced = pacer.takeDue(now: 1.0 / 120) else {
            throw CheckFailure("Coalesced move was not emitted on slot")
        }
        try check(coalesced.x == 0.4 && coalesced.pointerDeltaX == 10.75 && coalesced.pointerDeltaY == 2.0,
                  "Coalesced move lost accumulated relative deltas: (\(String(describing: coalesced.pointerDeltaX)), \(String(describing: coalesced.pointerDeltaY)))")
    }

    run("Scroll pacing coalesces 120 Hz continuous phases while preserving phase boundaries, modifiers and overflow splits") {
        func phasedScroll(dy: Double, phase: RemoteInput.ScrollPhase? = nil,
                          momentum: RemoteInput.MomentumPhase? = nil, x: Double = 0.5, flags: UInt64 = 0) -> RemoteInput {
            var input = RemoteInput(kind: .scroll)
            input.x = x; input.y = 0.5; input.deltaY = dy; input.flags = flags
            input.scrollPhase = phase; input.momentumPhase = momentum
            return input
        }

        var pacer = ScrollInputPacer(interval: 1.0 / 60)
        var emitted: [RemoteInput] = []
        emitted += pacer.offer(phasedScroll(dy: 0, phase: .began), now: 0)
        // First .changed after .began leaves immediately with zero latency.
        emitted += pacer.offer(phasedScroll(dy: -4, phase: .changed, x: 0.2), now: 0.001)
        try check(emitted.count == 2 && emitted[0].scrollPhase == .began && emitted[1].deltaY == -4,
                  "Opening scroll phase or first changed sample was delayed")

        // Three 120 Hz samples inside the 16.67 ms window coalesce into one pending delta (-5 - 7 - 9 = -21).
        try check(pacer.offer(phasedScroll(dy: -5, phase: .changed, x: 0.3), now: 0.005).isEmpty, "Early scroll bypassed pacing")
        try check(pacer.offer(phasedScroll(dy: -7, phase: .changed, x: 0.4), now: 0.009).isEmpty, "Second early scroll bypassed pacing")
        try check(pacer.offer(phasedScroll(dy: -9, phase: .changed, x: 0.6), now: 0.013).isEmpty, "Third early scroll bypassed pacing")
        guard let due = pacer.takeDue(now: 0.001 + ScrollInputPacer.interval) else {
            throw CheckFailure("Coalesced scroll was not emitted at slot deadline")
        }
        try check(due.deltaY == -21 && due.x == 0.6 && due.scrollPhase == .changed,
                  "Coalesced scroll lost total pixels or latest pointer coordinate: \(due.deltaY) @ \(due.x)")
        emitted.append(due)

        // Ending flushes any pending changed motion before the .ended boundary, and momentum .began/.changed stay ordered.
        try check(pacer.offer(phasedScroll(dy: -6, phase: .changed), now: 0.020).isEmpty, "Pending before end was not queued")
        let endBatch = pacer.offer(phasedScroll(dy: 0, phase: .ended), now: 0.024)
        try check(endBatch.count == 2 && endBatch[0].scrollPhase == .changed && endBatch[0].deltaY == -6
                  && endBatch[1].scrollPhase == .ended && endBatch[1].deltaY == 0,
                  "Phase ending overtook or dropped pending changed motion")

        // Overflow past +/-3000 splits cleanly into two valid events instead of clamping away pixels.
        _ = pacer.offer(phasedScroll(dy: -10, momentum: .changed), now: 1.0)
        try check(pacer.offer(phasedScroll(dy: -2_000, momentum: .changed), now: 1.004).isEmpty, "First large momentum was not held")
        let split = pacer.offer(phasedScroll(dy: -1_800, momentum: .changed), now: 1.008)
        try check(split.count == 1 && split[0].deltaY == -2_000, "Overflow split did not flush the first chunk")
        try check(pacer.flush(now: 1.009)?.deltaY == -1_800, "Overflow split lost the second chunk")

        // Modifier changes flush the prior unmodified scroll instead of merging across flags.
        _ = pacer.offer(phasedScroll(dy: -3, phase: .changed, flags: 0), now: 2.0)
        _ = pacer.offer(phasedScroll(dy: -8, phase: .changed, flags: 0), now: 2.004)
        let modSplit = pacer.offer(phasedScroll(dy: -5, phase: .changed, flags: 0x40_000), now: 2.008)
        try check(modSplit.count == 1 && modSplit[0].flags == 0 && modSplit[0].deltaY == -8,
                  "Modifier change merged across modifier flags")
        try check(pacer.flush(now: 2.009)?.flags == 0x40_000, "Modified scroll after split was lost")

        try check(abs(ScrollInputPacer.interval(forFramesPerSecond: 60) - (1.0 / 60)) < 1e-12, "60 fps scroll rate mismatch")
        try check(abs(ScrollInputPacer.interval(forFramesPerSecond: 90) - (1.0 / 90)) < 1e-12, "90 fps scroll rate mismatch")
        try check(abs(ScrollInputPacer.interval(forFramesPerSecond: 120) - (1.0 / 120)) < 1e-12, "120 fps clamped below 120 Hz")
        try check(abs(ScrollInputPacer.interval(forFramesPerSecond: 240) - (1.0 / 120)) < 1e-12, "240 fps exceeded 120 Hz scroll ceiling")
    }
}
