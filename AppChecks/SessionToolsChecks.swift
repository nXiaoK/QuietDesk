import AppKit
import Foundation
import SwiftUI

private struct ToolsCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@main
private struct SessionToolsChecks {
    static func main() {
        var passed = 0, failed = 0
        func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
            if !condition() { throw ToolsCheckFailure(message) }
        }
        func run(_ name: String, _ body: () throws -> Void) {
            do { try body(); passed += 1; print("PASS \(name)") }
            catch { failed += 1; print("FAIL \(name): \(error)") }
        }
        func control(reconnecting: Bool = false, paused: Bool = false, suspended: Bool = false,
                     allowed: Bool = true, focused: Bool = false, localViewOnly: Bool = false) -> SessionControlPresentation {
            SessionControlPresentation(reconnecting: reconnecting, sessionPaused: paused,
                inputSuspended: suspended, canControl: allowed, controlling: focused, localViewOnly: localViewOnly)
        }
        func tools(connected: Bool = true, reconnecting: Bool = false, hasSession: Bool = true, fullScreen: Bool = false,
                   latency: String = "12 ms", control state: SessionControlPresentation? = nil) -> SessionToolsPresentation {
            SessionToolsPresentation(connected: connected, reconnecting: reconnecting, hasSession: hasSession, fullScreen: fullScreen,
                remoteName: "SYNTHETIC Mac", latency: latency, control: state ?? control(), keyboardSummary: "Caps Lock 待生效")
        }
        run("Transport, privacy confirmation and playback direction are distinct") {
            for protection in [true, false] {
                let offline = SessionProtection(authenticated: false, pending: false, privacy: protection, dimmed: true)
                try require(offline == .disconnected && offline.symbol == "shield.slash", "offline shield cannot report privacy")
                let pending = SessionProtection(authenticated: true, pending: true, privacy: protection, dimmed: false)
                try require(pending == .changing, "pending is not confirmed")
                let ready = SessionProtection(authenticated: true, pending: false, privacy: protection, dimmed: false)
                try require(ready == (protection ? .curtain : .encrypted), "ordinary TLS and curtain are different")
                for streaming in [true, false] {
                    let symbol = SessionProtection.playbackSymbol(enabled: protection, streaming: streaming)
                    try require(symbol.hasPrefix("speaker") && symbol.contains("slash") == !protection,
                                "playback must never use a microphone glyph")
                }
            }
        }
        print("Session tools checks use pure presentation and local callbacks only; no app model, permission API, input posting, network or clipboard access.")
        run("Window and full-screen control state preserve the original precedence for every input combination") {
            for reconnecting in [false, true] {
                for paused in [false, true] {
                    for suspended in [false, true] {
                        for allowed in [false, true] {
                            for focused in [false, true] {
                                let value = control(reconnecting: reconnecting, paused: paused, suspended: suspended, allowed: allowed, focused: focused)
                                let expected: SessionControlPresentation.State
                                if paused && reconnecting { expected = .pausedReconnect }
                                else if suspended { expected = .suspended }
                                else if reconnecting { expected = .reconnecting }
                                else if !allowed { expected = .viewing }
                                else { expected = focused ? .controlling : .released }
                                try require(value.state == expected, "Changed control precedence")
                            }
                        }
                    }
                }
            }
        }
        run("Released and controlling states explain explicit refocus and the emergency release key") {
            try require(control().title == "已释放 · 点按画面开始控制", "Release suggested automatic control")
            try require(control(focused: true).title == "正在控制远端 · ⌃⌥Esc 释放键盘鼠标", "Emergency release missing")
        }
        run("Viewing, local view-only, suspended and reconnecting states never claim remote input is active") {
            try require(control(allowed: false, focused: true).title == "仅观看 · 共享端未允许控制或辅助功能未生效", "Permission was inferred from focus")
            try require(control(allowed: true, focused: true, localViewOnly: true).state == .localViewOnly
                && control(allowed: true, focused: true, localViewOnly: true).title == "仅观看 · 本机已开启键鼠防误触锁定",
                "Local view-only lock did not override focused controlling state")
            try require(control(allowed: false, focused: false, localViewOnly: true).state == .viewing,
                "Host disallowing control must take precedence over local view-only lock")
            try require(control(suspended: true, focused: true).title.contains("暂不发送"), "Suspension hidden by focus")
            try require(control(reconnecting: true, focused: true).title.contains("暂不发送"), "Reconnect hidden by focus")
            try require(control(reconnecting: true, paused: true).title == "空闲暂停 · 返回窗口后继续连接", "Paused retry state lost")
        }
        run("Connection summaries do not append stale RTT to a disconnected or reconnecting session") {
            try require(tools(connected: false, reconnecting: true, control: control(reconnecting: true)).connectionSummary == "正在重连", "Stale reconnect RTT exposed")
            try require(tools(connected: false).connectionSummary == "未连接", "Disconnected summary claimed RTT")
            try require(tools(latency: "").connectionSummary == "已连接", "Empty latency left a separator")
            try require(tools().connectionSummary == "已连接 · 12 ms", "Real supplied RTT missing")
        }
        run("Fresh-frame suspension during wake reconnect cannot hide the explicit connection state") {
            let value = tools(connected: false, reconnecting: true,
                control: control(reconnecting: true, suspended: true))
            try require(value.control.state == .suspended && value.connectionSummary == "正在重连",
                        "Wake reconnect was mislabeled as disconnected when input waits for a fresh frame")
        }
        run("A live heartbeat cannot mask missing, suspended or recovering video") {
            func status(waiting: Bool = false, suspended: String? = nil, changing: Bool = false,
                        loss: Bool = false) -> SessionVideoStatus {
                SessionVideoStatus(waitingForFirstFrame: waiting, suspension: suspended, recovering: changing, highLoss: loss)
            }
            try require(status(waiting: true, changing: true) == .waiting &&
                        status(waiting: true, loss: true).title == "正在等待远端首帧…", "Initial wait hidden")
            try require(status(waiting: true, suspended: "空闲暂停") == .suspended("空闲暂停"),
                        "Intentional pause shown as a startup failure")
            try require(status(changing: true, loss: true) == .recovering, "Stale measurements masked recovery")
            try require(status(loss: true) == .unstable && status().title == "已连接",
                        "Unknown loss or a static desktop should not imply good or bad throughput")
        }
        run("Both surfaces use the same action set, labels and existing shortcuts") {
            try require(SessionToolAction.allCases.count == 11 && SessionToolAction.allCases.contains(.portMapping)
                        && SessionToolAction.allCases.contains(.fileTransfer),
                        "Shared mapping action is missing")
            for action in SessionToolAction.allCases where action != .fullScreen {
                try require(action.title(fullScreen: false) == action.title(fullScreen: true), "Window and full-screen names differ")
                try require(!action.symbol().isEmpty && !action.help.isEmpty, "Missing accessible action description")
            }
            try MainActor.assumeIsolated {
                _ = NSApplication.shared
                let menu = SessionMenu()
                for action in SessionToolAction.allCases { menu.addTool(action, in: tools()) {} }
                let shortcuts = menu.menu.items.filter { !$0.keyEquivalent.isEmpty }
                try require(shortcuts.map(\.keyEquivalent) == ["\u{1b}", "f", "s"], "Local shortcuts changed")
                try require(shortcuts.map(\.keyEquivalentModifierMask) == [[.control, .option], [.control, .command],
                                                                      [.control, .command]], "Local modifiers changed")
            }
        }
        run("Screen switching and ending the session retain separate labels and meanings") {
            try require(SessionToolAction.fullScreen.title() == "进入全屏"
                && SessionToolAction.fullScreen.title(fullScreen: true) == "退出全屏", "Incorrect screen direction")
            try require(SessionToolAction.endSession.title(hasSession: false) == "返回连接"
                && SessionToolAction.endSession.title() == "断开", "Return confused with disconnect")
            try require(SessionToolAction.fullScreen.help.contains("不结束连接"), "Screen switching implies disconnect")
        }
        run("Native tool selections dispatch exactly once and retain their accessibility help") {
            try MainActor.assumeIsolated {
                for action in SessionToolAction.allCases {
                    let menu = SessionMenu()
                    var calls = 0
                    menu.addTool(action, in: tools()) { calls += 1 }
                    try require(menu.menu.items.first?.toolTip == action.help, "Missing tool help")
                    menu.menu.performActionForItem(at: 0)
                    try require(calls == 1, "Unexpected dispatch count for \(action)")
                }
            }
        }
        run("Disconnected, unpermitted and unavailable tools cannot dispatch a stale callback") {
            try MainActor.assumeIsolated {
                let menu = SessionMenu()
                var offline = tools(connected: false)
                offline.standaloneServicesAvailable = false
                for action in [SessionToolAction.sendText, .receiveText, .captureFrame, .portMapping, .fileTransfer] {
                    menu.addTool(action, in: offline) { fatalError("Disabled action") }
                }
                menu.addTool(.sendText, in: tools(), enabled: false) { fatalError("No grant") }
                menu.menu.update()
                try require(menu.menu.items.allSatisfy { !$0.isEnabled && $0.action == nil }, "Disabled tool has an action")
            }
        }
        run("Read-only sessions keep clipboard and screenshots independent of remote input permission") {
            let viewing = tools(control: control(allowed: false))
            for action in [SessionToolAction.sendText, .receiveText, .captureFrame] {
                try require(viewing.isEnabled(action), "Viewing permission incorrectly disabled existing non-input tools")
            }
        }
        run("Local release, keyboard and settings stay reachable during reconnect") {
            let reconnecting = tools(connected: false, reconnecting: true, control: control(reconnecting: true))
            for action in [SessionToolAction.releaseControl, .keyboard, .privacy, .traffic, .fullScreen, .endSession] {
                try require(reconnecting.isEnabled(action), "Local recovery tool unavailable")
            }
        }
        run("Control Center exposes each settings group once and keeps read-only presentations scoped") {
            var normal = tools()
            try require(normal.optionSections == [.display, .input, .connection], "Incomplete settings menu")
            try require(Set(normal.optionSections.map(\.symbol)).count == 3, "Indistinguishable menu icons")
            normal.readOnlyPresentation = true
            try require(normal.optionSections.isEmpty, "Offered full session options in a presentation")
            normal.standaloneServicesAvailable = false
            try require(!normal.isEnabled(.portMapping) && !normal.isEnabled(.fileTransfer), "Desktop ID exposed standalone services")
        }
        run("Native parameter submenus keep the negotiated choices and dispatch only the selected value") {
            try MainActor.assumeIsolated {
                var selected: [Int] = []
                let root = SessionMenu()
                root.addChoices("帧率上限", "film", values: [30, 15, 10], selected: 15,
                                label: { "\($0) fps" }) { selected.append($0) }
                guard let choices = root.menu.items.first?.submenu else { throw ToolsCheckFailure("Missing choices") }
                try require(choices.items.map(\.title) == ["30 fps", "15 fps", "10 fps"], "Invented a frame rate")
                try require(choices.items.map(\.state) == [.off, .on, .off], "Incorrect checkmark")
                choices.performActionForItem(at: 0)
                try require(selected == [30], "Wrong frame rate dispatched")
            }
        }
        run("Session menu keeps its submenu and checkmarks until the next opening") {
            try MainActor.assumeIsolated {
                _ = NSApplication.shared
                var fps = 60
                var calls = 0
                @MainActor func build() -> NSMenu {
                    let root = SessionMenu()
                    let quality = root.group("画质", "photo")
                    quality.add("60 帧", checked: fps == 60) { calls += 1 }
                    quality.add("120 帧", checked: fps == 120, enabled: false) {}
                    root.divider()
                    root.add("进入全屏", key: "f", modifiers: [.control, .command]) {}
                    return root.menu
                }
                let menu = build()
                guard let group = menu.items.first, let submenu = group.submenu else {
                    throw ToolsCheckFailure("Missing quality submenu")
                }
                fps = 120
                for _ in 0..<60 { menu.update(); submenu.update() }
                try require(menu.items.first === group && group.submenu === submenu, "Replaced an active submenu")
                try require(group.image != nil && submenu.items[0].state == .on, "Lost the menu snapshot")
                try require(!submenu.items[1].isEnabled, "Auto-validation enabled an unavailable action")
                try require(menu.items[2].keyEquivalent == "f"
                    && menu.items[2].keyEquivalentModifierMask == [.control, .command], "Lost the full-screen shortcut")
                submenu.performActionForItem(at: 0)
                try require(calls == 1, "Selected menu action was lost or repeated")
                try require(build().items.first?.submenu?.items[1].state == .on, "Reopening kept stale state")
            }
        }
        run("Docked control menus open inward without covering the toolbar button") {
            try MainActor.assumeIsolated {
                let button = NSRect(x: 0, y: 0, width: 84, height: 28)
                let size = NSSize(width: 260, height: 270)
                for edge in [Edge.top, .bottom, .leading, .trailing] {
                    let point = SessionMenuAnchor.origin(in: button, size: size, toward: edge)
                    switch edge {
                    case .bottom: try require(point.y < button.minY, "Top toolbar covered")
                    case .top: try require(point.y - size.height > button.maxY, "Bottom toolbar covered")
                    case .leading: try require(point.x + size.width < button.minX, "Right toolbar covered")
                    case .trailing: try require(point.x > button.maxX, "Left toolbar covered")
                    }
                }
            }
        }
        run("Windowed and full-screen drawers have the same four permission-aware tabs") {
            for fullScreen in [false, true] {
                var state = tools(fullScreen: fullScreen)
                let tabs = SessionDrawerTab.allCases
                try require(tabs == [.collaboration, .files, .capture, .devices], "Wrong drawer order")
                try require(tabs.allSatisfy { $0.available(state, applicationOnly: false) }, "Missing desktop tool")
                try require(tabs.filter { $0.available(state, applicationOnly: true) } == [.capture, .devices],
                            "App-only exposes unrelated tools")
                state.readOnlyPresentation = true
                try require(tabs.filter { $0.available(state, applicationOnly: false) } == [.collaboration, .capture],
                            "Read-only presentations cannot request desktop services")
            }
        }
        run("Return is unavailable in an idle window and remains available in disconnected full screen") {
            try require(!tools(connected: false, hasSession: false).isEnabled(.endSession), "Idle window disconnect is active")
            try require(tools(connected: false, hasSession: false, fullScreen: true).isEnabled(.endSession), "No return from disconnected full screen")
        }
        run("Keyboard summary is real supplied state rather than a grant inferred by the panel") {
            let value = tools()
            try require(value.keyboardSummary == "Caps Lock 待生效", "Pending permission replaced with success")
            try require(SessionToolAction.keyboard.help.contains("实际生效"), "Keyboard entry lost actual-state explanation")
        }
        print("\(passed) passed, \(failed) failed")
        if failed != 0 { exit(1) }
    }
}
