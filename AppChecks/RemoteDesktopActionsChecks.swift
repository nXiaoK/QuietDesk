import AppKit
import Carbon
import QuietDeskCore

private struct DesktopActionCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@MainActor
private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw DesktopActionCheckFailure(message) }
}

@MainActor
private final class ShortcutRecorder {
    var locked = false
    var trusted = true
    var secureInput = false
    var flags: CGEventFlags = [.maskAlphaShift, .maskCommand, .maskAlternate, .maskShift]
    var events: [CGEvent] = []

    func executor(wait: @escaping () async throws -> Void = {}) -> RemoteDesktopActionExecutor {
        RemoteDesktopActionExecutor(isLocked: { self.locked }, isTrusted: { self.trusted },
            isSecureInput: { self.secureInput }, postEvent: { self.events.append($0) },
            currentFlags: { self.flags }, waitForKeyRelease: wait)
    }
}

@MainActor
private final class ShortcutPause {
    private(set) var entered = false
    private var continuation: CheckedContinuation<Void, Error>?

    func wait() async throws {
        entered = true
        try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func resume() {
        continuation?.resume()
        continuation = nil
    }

    func awaitEntry() async throws {
        for _ in 0..<100 {
            if entered { return }
            await Task.yield()
        }
        throw DesktopActionCheckFailure("Shortcut did not reach its bounded key hold")
    }
}

@main
private struct RemoteDesktopActionsChecks {
    @MainActor
    static func main() async {
        var passed = 0, failed = 0
        func run(_ name: String, _ body: () async throws -> Void) async {
            do { try await body(); passed += 1; print("PASS \(name)") }
            catch { failed += 1; print("FAIL \(name): \(error)") }
        }

        await run("System lock is idempotent and posts no shortcut") {
            var locked = false, locks = 0, events = 0
            let executor = RemoteDesktopActionExecutor(isLocked: { locked }, isTrusted: { true }, postEvent: { _ in events += 1 }, performLockScreen: { _ in locks += 1; return (.submitted, nil) },
                performSystemPower: { _ in (.submitted, nil) })
            let first = await executor.performPower(.lockScreen, authorized: { true }).error
            locked = true
            let second = await executor.performPower(.lockScreen, authorized: { true }).error
            try require(first == nil && second == nil && locks == 1 && events == 0 && !executor.isExecuting,
                        "Lock did not use its injected operation exactly once")
        }

        await run("System power requests propagate errors and reject a locked session") {
            var locked = false, actions: [SystemPowerAction] = []
            let executor = RemoteDesktopActionExecutor(isLocked: { locked }, isTrusted: { true },
                performLockScreen: { _ in (.submitted, nil) },
                performSystemPower: { action in actions.append(action); return (.failed, "power error") })
            let binding = SessionPermissionBinding(actorID: "fixture-viewer", targetID: "fixture-host")
            let grants: SessionPermission = [.input, .power]
            let gate = SessionPermissionGate(binding: binding, permissions: grants)
            guard let ticket = gate.authorize(grants, for: binding) else {
                throw DesktopActionCheckFailure("Expected a power ticket")
            }
            gate.replace([.input])
            gate.replace(grants)
            let revoked = await executor.performPower(.restartSystem) {
                gate.perform(ticket, requiring: grants) {}
            }
            try require(revoked.outcome == .denied && actions.isEmpty, "A stale power ticket reached the system")
            let restart = await executor.performPower(.restartSystem, authorized: { true }).error
            let shutdown = await executor.performPower(.shutDownSystem, authorized: { true }).error
            locked = true
            let blockedRestart = await executor.performPower(.restartSystem, authorized: { true }).error
            let blockedShutdown = await executor.performPower(.shutDownSystem, authorized: { true }).error
            try require(restart == "power error" && shutdown == "power error" && actions == [.restart, .shutDown]
                        && blockedRestart == "远端已锁屏，请先解锁后再重启" && blockedShutdown == "远端已锁屏，请先解锁后再关机",
                        "System power action routing or lock gate failed")
        }

        await run("System power sender respects Automation permission") {
            var status: OSStatus = noErr, prompts: [AEEventID] = [], sent: [AEEventID] = []
            let sender = SystemPowerEventSender(permission: { _ in status }, requestConsent: { prompts.append($0) },
                                                send: { sent.append($0); return noErr })
            try require(sender.perform(.restart).outcome == .submitted && sent == [AEEventID(kAERestart)] && prompts.isEmpty,
                        "Permitted restart did not send its event")
            status = OSStatus(errAEEventWouldRequireUserConsent)
            try require(sender.perform(.shutDown).outcome == .denied && prompts == [AEEventID(kAEShutDown)] && sent.count == 1,
                        "Consent request sent an event or failed to request consent")
            status = OSStatus(errAEEventNotPermitted)
            try require(sender.perform(.restart).outcome == .denied && prompts.count == 1 && sent.count == 1,
                        "Denied permission requested consent or sent an event")
        }

        await run("Each action sends one default shortcut with balanced presses and preserves Caps Lock") {
            for (action, key): (RemoteDesktopAction, Int64) in [(.previousSpace, 123), (.nextSpace, 124), (.missionControl, 126)] {
                let recorder = ShortcutRecorder()
                var waits = 0
                let executor = recorder.executor { waits += 1 }
                let error = await executor.perform(action)
                try require(error == nil && !executor.isExecuting && waits == 1, "Shortcut did not complete one bounded send")
                try require(recorder.events.count == 4, "Shortcut did not post exactly four keyboard events")
                let events = recorder.events
                try require(events.map(\.type) == [.flagsChanged, .keyDown, .keyUp, .flagsChanged],
                            "Shortcut modifiers or keys were not released in reverse order")
                try require(events.map { $0.getIntegerValueField(.keyboardEventKeycode) } == [59, key, key, 59],
                            "Shortcut targeted a different system action")
                let arrow: CGEventFlags = [.maskAlphaShift, .maskControl, .maskSecondaryFn, .maskNumericPad]
                try require(events[0].flags == [.maskAlphaShift, .maskControl] && events[1].flags == arrow
                            && events[2].flags == arrow && events[3].flags == .maskAlphaShift,
                            "Shortcut inherited unrelated modifiers or altered Caps Lock")
                // The window server registers hotkeys 32, 79 and 81 with modifiers 0x840000 (Control | Fn).
                let hotKeyModifiers: CGEventFlags = [.maskShift, .maskControl, .maskAlternate, .maskCommand, .maskSecondaryFn]
                try require(events[1...2].allSatisfy { $0.flags.intersection(hotKeyModifiers).rawValue == 0x840000 },
                            "Arrow presses lack the Fn flag, so macOS delivers them to the front app instead of switching")
                try require(events.allSatisfy { $0.getIntegerValueField(.keyboardEventAutorepeat) == 0 },
                            "Shortcut introduced repeated key presses")
                executor.cancel()
                try require(recorder.events.count == 4, "Cancellation released already released keys again")
            }
        }

        await run("Show Desktop sends one balanced function-key shortcut without holding Control") {
            let recorder = ShortcutRecorder()
            var waits = 0
            let executor = recorder.executor { waits += 1 }
            let error = await executor.perform(.showDesktop)
            try require(error == nil && waits == 1 && !executor.isExecuting, "Show Desktop did not complete one bounded send")
            try require(recorder.events.map(\.type) == [.keyDown, .keyUp]
                        && recorder.events.allSatisfy { $0.getIntegerValueField(.keyboardEventKeycode) == 103 },
                        "Show Desktop did not deliver a balanced F11 press")
            try require(recorder.events.allSatisfy { $0.flags == [.maskAlphaShift, .maskSecondaryFn] },
                        "Show Desktop leaked unrelated modifiers or changed Caps Lock")
        }

        await run("Lock, missing accessibility and secure input reject shortcuts before any input") {
            for blocked in 0..<3 {
                let recorder = ShortcutRecorder()
                recorder.locked = blocked == 0
                recorder.trusted = blocked != 1
                recorder.secureInput = blocked == 2
                var waits = 0
                let executor = recorder.executor { waits += 1 }
                let error = await executor.perform(.missionControl)
                try require(error != nil && recorder.events.isEmpty && waits == 0 && !executor.isExecuting,
                            "Unavailable shortcut posted keyboard input or waited")
            }
        }

        await run("Every event allocation failure leaves the keyboard untouched") {
            for failure in 0..<4 {
                var allocations = 0
                var events: [CGEvent] = []
                let executor = RemoteDesktopActionExecutor(isLocked: { false }, isTrusted: { true },
                    isSecureInput: { false }, postEvent: { events.append($0) }, makeKeyEvent: { key, down in
                        defer { allocations += 1 }
                        if allocations == failure { return nil }
                        return CGEvent(keyboardEventSource: nil, virtualKey: key, keyDown: down)
                    }, currentFlags: { [] }, waitForKeyRelease: {})
                let error = await executor.perform(.previousSpace)
                try require(error != nil && events.isEmpty && !executor.isExecuting,
                            "A partial event allocation left a key pressed")
            }
        }

        await run("State loss before the arrow press releases only Control") {
            var trusted = true
            var events: [CGEvent] = []
            let executor = RemoteDesktopActionExecutor(isLocked: { false }, isTrusted: { trusted },
                isSecureInput: { false }, postEvent: { event in events.append(event); trusted = false },
                currentFlags: { [] }, waitForKeyRelease: {})
            let error = await executor.perform(.nextSpace)
            try require(error != nil && events.count == 2 && events.allSatisfy { $0.type == .flagsChanged }
                        && events.last?.flags.isEmpty == true, "Permission loss left Control pressed or sent an arrow")
        }

        await run("Lock, permission or secure input changes during a send release all shortcut keys") {
            for changed in 0..<3 {
                let recorder = ShortcutRecorder()
                let executor = recorder.executor {
                    recorder.locked = changed == 0
                    recorder.trusted = changed != 1
                    recorder.secureInput = changed == 2
                }
                let error = await executor.perform(.nextSpace)
                try require(error != nil && recorder.events.count == 4 && recorder.events[2].type == .keyUp
                            && recorder.events[3].type == .flagsChanged && !executor.isExecuting,
                            "State change was reported as success or left shortcut keys held")
            }
        }

        await run("Explicit cancellation releases immediately and never posts a second release") {
            let recorder = ShortcutRecorder()
            let pause = ShortcutPause()
            let executor = recorder.executor(wait: pause.wait)
            let task = Task { await executor.perform(.missionControl) }
            try await pause.awaitEntry()
            try require(recorder.events.count == 2 && executor.isExecuting, "Shortcut was not suspended with its keys pressed")
            executor.cancel()
            try require(recorder.events.count == 4 && recorder.events.last?.flags == .maskAlphaShift,
                        "Cancel did not immediately release the shortcut keys")
            pause.resume()
            let error = await task.value
            try require(error != nil && recorder.events.count == 4 && !executor.isExecuting,
                        "Cancelled shortcut succeeded or released twice")
        }

        await run("A cancelled task releases all shortcut keys even when its injected wait ignores cancellation") {
            let recorder = ShortcutRecorder()
            let pause = ShortcutPause()
            let executor = recorder.executor(wait: pause.wait)
            let task = Task { await executor.perform(.previousSpace) }
            try await pause.awaitEntry()
            task.cancel()
            pause.resume()
            let error = await task.value
            try require(error != nil && recorder.events.count == 4 && recorder.events[2].type == .keyUp
                        && !executor.isExecuting, "Task cancellation left shortcut keys held")
        }

        await run("A task already cancelled sends no events") {
            let recorder = ShortcutRecorder()
            let executor = recorder.executor()
            let task = Task {
                withUnsafeCurrentTask { $0?.cancel() }
                return await executor.perform(.nextSpace)
            }
            let error = await task.value
            try require(error != nil && recorder.events.isEmpty, "Already cancelled task sent a shortcut")
        }

        await run("Repeated requests are rejected while busy and do not form a delayed queue") {
            let recorder = ShortcutRecorder()
            let pause = ShortcutPause()
            var waits = 0
            let executor = recorder.executor {
                waits += 1
                if waits == 1 { try await pause.wait() }
            }
            let task = Task { await executor.perform(.previousSpace) }
            try await pause.awaitEntry()
            for _ in 0..<20 {
                let error = await executor.perform(.nextSpace)
                try require(error != nil && recorder.events.count == 2, "Concurrent request posted extra shortcut input")
            }
            executor.cancel()
            let busy = await executor.perform(.missionControl)
            try require(busy != nil && recorder.events.count == 4, "Cancellation admitted a new operation before the old one finished")
            pause.resume()
            _ = await task.value
            let error = await executor.perform(.nextSpace)
            try require(error == nil && recorder.events.count == 8 && waits == 2 && !executor.isExecuting,
                        "A cancelled request was replayed or blocked subsequent fresh input")
        }

        await run("A thrown wait error always releases keys") {
            let recorder = ShortcutRecorder()
            let executor = recorder.executor { throw CancellationError() }
            let error = await executor.perform(.missionControl)
            try require(error != nil && recorder.events.count == 4 && recorder.events[2].type == .keyUp
                        && recorder.events.last?.flags == .maskAlphaShift && !executor.isExecuting,
                        "A failed wait left the shortcut pressed")
        }

        await run("Cancellation during a modifier press never sends the arrow") {
            var executor: RemoteDesktopActionExecutor!
            var events: [CGEvent] = []
            executor = RemoteDesktopActionExecutor(isLocked: { false }, isTrusted: { true },
                isSecureInput: { false }, postEvent: { event in
                    events.append(event)
                    if events.count == 1 { executor.cancel() }
                }, currentFlags: { [] }, waitForKeyRelease: {})
            let error = await executor.perform(.missionControl)
            try require(error != nil && events.count == 2 && events.allSatisfy { $0.type == .flagsChanged }
                        && events.last?.flags.isEmpty == true && !executor.isExecuting,
                        "Cancellation during Control press sent an arrow or left Control held")
        }

        await run("Inline desktop actions expose one-click spatial order, compact labels and concise status") {
            try require(RemoteDesktopAction.inlineOrder == [.previousSpace, .missionControl, .nextSpace],
                        "Inline desktop button order changed")
            try require(RemoteDesktopAction.previousSpace.compactTitle == "上一空间"
                        && RemoteDesktopAction.missionControl.compactTitle == "调度中心"
                        && RemoteDesktopAction.nextSpace.compactTitle == "下一空间",
                        "Inline desktop compact labels changed")
            try require(RemoteDesktopAction.detailText(unavailableReason: nil, status: "", privacyEnabled: false) == nil,
                        "Ready inline desktop row added unnecessary static text")
            try require(RemoteDesktopAction.detailText(unavailableReason: "当前仅观看，需被控端辅助功能权限生效",
                                                            status: "旧状态", privacyEnabled: false) == "当前仅观看，需被控端辅助功能权限生效",
                        "Unavailable reason did not take precedence over stale status")
            try require(RemoteDesktopAction.detailText(unavailableReason: nil, status: "已发送", privacyEnabled: true)
                        == "已发送\n黑屏遮罩不保证覆盖调度中心和空间切换动画。",
                        "Privacy curtain warning or action status was omitted")
            try require(RemoteDesktopAction.missionControl.helpText(unavailableReason: "画面暂停或恢复中，请稍候", privacyEnabled: true)
                        == "画面暂停或恢复中，请稍候",
                        "Disabled tooltip did not surface exact unavailable reason")
        }

        print("\(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }
}
