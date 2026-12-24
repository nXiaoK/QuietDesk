import Foundation

@main
enum MobileStageInputChecks {
    static func main() {
        func gate(focused: Bool = true, blocked: Bool = false, controllable: Bool = true,
                  mouse: Bool = true, editing: Bool = false, game: Bool = false) -> MobileStageInputGate {
            MobileStageInputGate(focused: focused, blocked: blocked, controllable: controllable,
                                 mouseMode: mouse, editing: editing, gameKeysActive: game)
        }

        let functions = MobileKeyMap.functionRows.flatMap { $0 }
        precondition(MobileKeyMap.functionRows.map(\.count) == [9, 9, 9])
        precondition(Set(functions.map(\.id)).count == functions.count)
        precondition(MobileKeyMap.primaryQuickKeys.allSatisfy { key in
            functions.contains { $0.id == key.id && $0.keyCode == key.keyCode && $0.extraFlags == key.extraFlags }
        })
        precondition(functions.contains { $0.id == "grave" && $0.keyCode == 0x32 })
        precondition(functions.contains { $0.id == "del" && $0.keyCode == 0x75 })

        precondition(MobileWheelPosition(CGSize(width: 4, height: -3)).delta == .zero)
        let farLeft = MobileWheelPosition(CGSize(width: -100, height: 8))
        precondition(farLeft.offset == CGSize(width: -38, height: 0) && farLeft.delta == CGSize(width: 60, height: 0))
        precondition(MobileWheelPosition(CGSize(width: 100, height: 0)).delta == CGSize(width: -60, height: 0))
        precondition(MobileWheelPosition(CGSize(width: -4, height: -24)).delta == CGSize(width: 0, height: 36))
        precondition(MobileWheelPosition(CGSize(width: 12, height: 24)).delta == CGSize(width: 0, height: -36))
        checkVirtualMouse()
        let safe = CGRect(x: 0, y: 0, width: 764, height: 420)
        let canvas = CGRect(x: 0, y: 0, width: 764, height: 432)
        for point in [CGPoint(x: 6, y: 200), CGPoint(x: 200, y: 6), CGPoint(x: 759, y: 20),
                      CGPoint(x: 200, y: 420), CGPoint(x: 200, y: 430)] {
            precondition(!MobileStageInputGate.acceptsTouch(point, in: canvas, safeFrame: safe))
        }
        precondition(MobileStageInputGate.acceptsTouch(CGPoint(x: 200, y: 416), in: canvas, safeFrame: safe))
        precondition(!MobileStageInputGate.acceptsTouch(CGPoint(x: 200, y: 416), in: safe, safeFrame: safe))
        var taps = MobileTouchTapHistory()
        precondition(taps.register(at: .zero, time: 1, button: 0) == 1)
        precondition(taps.register(at: .zero, time: 1.1, button: 0) == 2)
        precondition(taps.register(at: .zero, time: 1.2, button: 1) == 1)
        precondition(taps.register(at: .zero, time: 1.3, button: 2) == 1)
        precondition(taps.register(at: CGPoint(x: 50, y: 10), time: 1.4, button: 2) == 1)
        taps.reset()
        precondition(taps.register(at: CGPoint(x: 50, y: 10), time: 1.5, button: 2) == 1)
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

    private static func checkVirtualMouse() {
        let landscape = CGSize(width: 760, height: 420)
        let portrait = CGSize(width: 375, height: 750)
        for stage in [portrait, landscape, CGSize(width: 500, height: 280), CGSize(width: 1024, height: 768)] {
            let bounds = CGRect(origin: .zero, size: stage)
            let area = MobileMouseGeometry.tipBounds(in: stage)
            for aspect: CGFloat in [16.0 / 9, 4.0 / 3, 9.0 / 16, 32.0 / 9] {
                for zoom: CGFloat in [1, 2, 5] {
                    let width = min(stage.width, stage.height * aspect) * zoom
                    let video = CGSize(width: width, height: width / aspect)
                    var pan = CGPoint.zero
                    for x: CGFloat in [0, 0.5, 1, 0.97, 0.01, 0] {
                        for y: CGFloat in [0, 0.5, 1, 0.94, 0.03, 0] {
                            let unit = CGPoint(x: x, y: y)
                            pan = MobileMouseGeometry.pan(pan, in: stage, video: video, revealing: unit)
                            let tip = CGPoint(x: stage.width / 2 + (x - 0.5) * video.width + pan.x,
                                              y: stage.height / 2 + (y - 0.5) * video.height + pan.y)
                            let origin = MobileMouseGeometry.corner(for: tip, in: stage)
                            let frame = CGRect(origin: origin, size: MobileMouseGeometry.shell)
                            let close = MobileMouseGeometry.closeCenter(for: origin, in: stage)
                            precondition(area.insetBy(dx: -0.01, dy: -0.01).contains(tip))
                            precondition(bounds.contains(frame) && !frame.contains(tip))
                            precondition(abs(frame.minX - tip.x - MobileMouseGeometry.gap) < 0.01)
                            precondition(abs(frame.minY - tip.y - MobileMouseGeometry.verticalGap) < 0.01)
                            precondition(bounds.contains(CGRect(x: close.x - 22, y: close.y - 22, width: 44, height: 44)))
                            precondition(close.x > frame.maxX)
                            let repeated = MobileMouseGeometry.pan(pan, in: stage, video: video, revealing: unit)
                            precondition(repeated == pan, "layout drifted without pointer input")
                        }
                    }
                }
            }
        }
        let dock = CGPoint(x: 0.5, y: 1)
        let raised = MobileMouseGeometry.pan(.zero, in: landscape, video: landscape, revealing: dock)
        precondition(raised == CGPoint(x: 0, y: -138))
        precondition(MobileMouseGeometry.pan(raised, in: landscape, video: landscape, revealing: nil) == .zero)
        precondition(MobileMouseGeometry.pan(.zero, in: portrait, video: CGSize(width: 375, height: 210),
                                            revealing: dock) == .zero, "portrait letterbox should absorb the shell")
        var drag = MobileMouseDrag()
        let edge = MobileMouseGeometry.tipBounds(in: landscape)
        let corner = CGPoint(x: edge.maxX, y: edge.maxY)
        _ = drag.advance(to: CGSize(width: 1, height: 4), tip: corner, in: landscape)
        precondition(drag.edgeVelocity == .zero)
        _ = drag.advance(to: CGSize(width: 1, height: 6), tip: corner, in: landscape)
        precondition(drag.edgeVelocity.height * 0.65 > -raised.y, "a short push must be enough to reach the Dock")
        _ = drag.advance(to: CGSize(width: 1, height: 80), tip: corner, in: landscape)
        precondition(drag.edgeVelocity == CGSize(width: 0, height: 540))
        let reverse = drag.advance(to: CGSize(width: 1, height: 79), tip: corner, in: landscape)
        precondition(reverse.height == -1 && drag.edgeVelocity == .zero)
        print("PASS: virtual mouse bounds, Dock clearance, zoom, letterboxing, edge hold and reversal")
    }
}
