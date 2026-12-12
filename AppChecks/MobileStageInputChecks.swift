import Foundation

@main
enum MobileStageInputChecks {
    static func main() {
        func gate(focused: Bool = true, blocked: Bool = false, controllable: Bool = true,
                  mouse: Bool = true, editing: Bool = false, game: Bool = false) -> MobileStageInputGate {
            MobileStageInputGate(focused: focused, blocked: blocked, controllable: controllable,
                                 mouseMode: mouse, editing: editing, gameKeysActive: game)
        }

        var mouse = MobileHardwareMouseState()
        precondition(!mouse.acceptsInput(gate(), locked: false))
        mouse.hovering = true
        precondition(mouse.acceptsInput(gate(), locked: false))
        precondition(!mouse.acceptsInput(gate(), locked: true))
        mouse.hovering = false
        mouse.lockRequested = true
        precondition(!mouse.acceptsInput(gate(), locked: false))
        precondition(mouse.acceptsInput(gate(), locked: true))
        mouse.hovering = true
        for blocked in [gate(blocked: true), gate(focused: false)] {
            precondition(!blocked.surfaceAvailable && !blocked.gesturesEnabled && !blocked.forwardsKeyboard)
            precondition(!mouse.acceptsInput(blocked, locked: false) && !mouse.acceptsInput(blocked, locked: true))
        }
        for blocked in [gate(controllable: false), gate(mouse: false), gate(editing: true)] {
            precondition(!mouse.acceptsInput(blocked, locked: false) && !mouse.acceptsInput(blocked, locked: true))
        }
        precondition(gate(controllable: false).gesturesEnabled)
        precondition(gate().forwardsKeyboard && !gate(editing: true).forwardsKeyboard && !gate(game: true).forwardsKeyboard)
        for button in 0...2 {
            precondition(mouse.button(button, pressed: true))
            precondition(!mouse.button(button, pressed: true))
        }
        precondition(mouse.pressedButtons.contains(0))
        mouse.reset()
        precondition(!mouse.lockRequested && !mouse.hovering && mouse.pressedButtons.isEmpty)
        for button in 0...2 {
            precondition(!mouse.button(button, pressed: false))
            precondition(mouse.button(button, pressed: true) && mouse.button(button, pressed: false))
        }
        print("PASS: synthetic iPad stage focus, modal blocking, capture confirmation and mouse release")
    }
}
