import Foundation
import QuietDeskCore
#if os(iOS)
import UIKit
#endif

/// Releasing pressed controls does not reuse a pointer sequence in the
/// same transport. A new attempt owns a new sequence.
struct MobileViewerInputState {
    private var sequence: UInt64 = 0
    var physicalFlags: UInt64 = 0
    var draggingButton: Int?

    mutating func advance() -> UInt64 {
        sequence &+= 1
        return sequence
    }

    mutating func release() {
        physicalFlags = 0
        draggingButton = nil
    }
}

extension MobileViewerSession {
    var inputPeer: Peer? {
        if let assistanceInput { return assistanceInput() }
        return controlPeer
    }

    func configureAssistanceInput(_ transport: @escaping () -> Peer?) {
        assistanceInput = transport
        touchMode = .directTouch
    }

    func updateAssistanceInput(hello: Hello) {
        videoWidth = hello.width
        videoHeight = hello.height
        hostPlatform = hello.hostPlatform
    }

    func updateAssistanceFrame(width: Int, height: Int) {
        if videoWidth != width { videoWidth = width }
        if videoHeight != height { videoHeight = height }
        if phase != .connected { transition(to: .connected) }
    }

    func updateAssistanceControl(_ allowed: Bool) {
        canControl = allowed
        if !allowed { releaseAllInputs() }
    }

    func clearAssistanceFrame() {
        transition(to: .idle)
        mailbox.clear()
    }

    public var effectiveCanControl: Bool {
        #if os(iOS)
        guard assistanceInput != nil || hasPresentedDesktop else { return false }
        #endif
        return phase == .connected && !remoteApplications.blocksInput && canControl && permitsSessionOperation(.input) && !compactViewing && !viewOnly && !isPaused && !isResuming && !isBackgrounded
    }

    public func releaseAllInputs() {
        drivingVirtualMouse = false
        textTransmission.cancel()
        collaboration.releaseContact()
        stickyModifiers.clearAll()
        inputState.release()
        if let peer = inputPeer { sendOrdered(Message(.releaseInput), to: peer) }
    }

    private func sendOrdered(_ message: Message, to peer: Peer) {
        if assistanceInput == nil, mediaSession?.sendAfterReliableInput(message, to: peer) == true { return }
        peer.send(message)
    }

    private func sendInput(_ input: RemoteInput, to peer: Peer, flushMotion: Bool = false) {
        guard (try? input.validate()) != nil else { return }
        if assistanceInput == nil, peer === controlPeer, let media = mediaSession {
            if !flushMotion, media.sendInteractiveInput(input) { return }
            if media.sendReliableInput(input) { return }
        }
        if let message = try? Wire.json(.input, input) { sendOrdered(message, to: peer) }
    }

    // MARK: - Pointer & Gesture Input

    public func moveTrackpad(dxPoints: Double, dyPoints: Double, dtSeconds: Double, dragging: Bool) {
        guard effectiveCanControl else { return }
        let delta = MobileInputMapDelta(dxPoints: dxPoints, dyPoints: dyPoints, dtSeconds: dtSeconds)
        localCursorX = min(1.0, max(0.0, localCursorX + delta.normDX))
        localCursorY = min(1.0, max(0.0, localCursorY + delta.normDY))

        var input = RemoteInput(kind: dragging ? .drag : .move)
        input.x = localCursorX
        input.y = localCursorY
        input.button = inputState.draggingButton ?? 0
        input.flags = activeModifierFlags()
        input.pointerDeltaX = min(RemoteInput.maximumPointerDelta, max(-RemoteInput.maximumPointerDelta, delta.pixelDX))
        input.pointerDeltaY = min(RemoteInput.maximumPointerDelta, max(-RemoteInput.maximumPointerDelta, delta.pixelDY))
        dispatchPointer(input, flush: false)
    }

    public func moveDirectTouch(normX: Double, normY: Double, dragging: Bool) {
        guard effectiveCanControl else { return }
        localCursorX = min(1.0, max(0.0, normX))
        localCursorY = min(1.0, max(0.0, normY))
        var input = RemoteInput(kind: dragging ? .drag : .move)
        input.x = localCursorX
        input.y = localCursorY
        input.button = inputState.draggingButton ?? 0
        input.flags = activeModifierFlags()
        dispatchPointer(input, flush: false)
    }

    public func sendRelativeMouseDelta(dx: Double, dy: Double, dragging: Bool, pointerLocked: Bool = true) {
        guard effectiveCanControl else { return }
        let w = Double(max(320, videoWidth))
        let h = Double(max(240, videoHeight))
        localCursorX = min(1.0, max(0.0, localCursorX + dx / w))
        localCursorY = min(1.0, max(0.0, localCursorY + dy / h))

        var input = RemoteInput(kind: dragging ? .drag : .move)
        input.x = localCursorX
        input.y = localCursorY
        input.button = inputState.draggingButton ?? 0
        input.flags = activeModifierFlags()
        input.pointerDeltaX = min(RemoteInput.maximumPointerDelta, max(-RemoteInput.maximumPointerDelta, dx))
        input.pointerDeltaY = min(RemoteInput.maximumPointerDelta, max(-RemoteInput.maximumPointerDelta, dy))
        if supportsRelativeMouse && pointerLocked {
            input.relativeMouse = true
        }
        dispatchPointer(input, flush: false)
    }

    public func setMouseDown(_ down: Bool, button: Int = 0, normX: Double? = nil, normY: Double? = nil, clicks: Int = 1) {
        guard effectiveCanControl else { return }
        if let normX, let normY {
            localCursorX = min(1.0, max(0.0, normX))
            localCursorY = min(1.0, max(0.0, normY))
        }
        inputState.draggingButton = down ? button : nil
        var input = RemoteInput(kind: down ? .down : .up)
        input.x = localCursorX
        input.y = localCursorY
        input.button = min(RemoteInput.maximumButtonNumber, max(0, button))
        input.clicks = min(3, max(1, clicks))
        input.flags = activeModifierFlags()
        dispatchPointer(input, flush: true)
        if !down {
            stickyModifiers.consumeOneShot()
        }
    }

    public func click(button: Int = 0, clicks: Int = 1, normX: Double? = nil, normY: Double? = nil) {
        guard effectiveCanControl else { return }
        if let normX, let normY {
            moveDirectTouch(normX: normX, normY: normY, dragging: false)
        }
        setMouseDown(true, button: button, clicks: clicks)
        setMouseDown(false, button: button, clicks: clicks)
    }

    public func sendScroll(
        deltaX: Double,
        deltaY: Double,
        phase: RemoteInput.ScrollPhase? = nil,
        momentum: RemoteInput.MomentumPhase? = nil
    ) {
        guard effectiveCanControl else { return }
        var input = RemoteInput(kind: .scroll)
        input.x = localCursorX
        input.y = localCursorY
        input.deltaX = min(3000, max(-3000, deltaX))
        input.deltaY = min(3000, max(-3000, deltaY))
        input.flags = activeModifierFlags()
        input.scrollPhase = phase
        input.momentumPhase = momentum
        let isBoundary = phase == .began || phase == .ended || phase == .cancelled || momentum == .ended
        dispatchPointer(input, flush: isBoundary)
    }

    public func sendMagnify(magnification: Double, phase: RemoteInput.ScrollPhase) {
        guard effectiveCanControl, supportsTrackpadGestures else { return }
        var input = RemoteInput(kind: .magnify)
        input.x = localCursorX
        input.y = localCursorY
        input.magnification = min(RemoteInput.maximumMagnification, max(-RemoteInput.maximumMagnification, magnification))
        input.gesturePhase = phase
        dispatchPointer(input, flush: phase != .changed)
    }

    // MARK: - Keyboard & Text Typing

    public func sendPhysicalKey(keyCode: UInt16, down: Bool, isRepeat: Bool = false, extraFlags: UInt64 = 0) {
        guard effectiveCanControl, let peer = inputPeer else { return }
        if keyCode == 57 { // Caps Lock
            if down && supportsInputActions {
                sendInputAction(.toggleCapsLock)
            }
            return
        }
        if let modBits = MobileKeyMap.modifierBits(for: keyCode) {
            if down {
                inputState.physicalFlags |= modBits
            } else {
                inputState.physicalFlags &= ~modBits
            }
            sendModifierFlags(keyCode: keyCode, flags: activeModifierFlags() | extraFlags, peer: peer)
            return
        }
        var input = RemoteInput(kind: down ? .keyDown : .keyUp)
        input.applicationEpoch = remoteApplications.selection?.epoch
        input.keyCode = keyCode
        input.isRepeat = down && isRepeat
        input.flags = activeModifierFlags() | extraFlags | MobileKeyMap.intrinsicFlags(for: keyCode)
        sendInput(input, to: peer)
        if !down {
            stickyModifiers.consumeOneShot()
        }
    }

    func sendGameKey(_ code: UInt16, down: Bool) {
        guard effectiveCanControl, let peer = inputPeer else { return }
        sendKeyEdge(code, down: down, flags: 0, peer: peer)
    }

    func sendKeyEdge(_ code: UInt16, down: Bool, flags: UInt64, peer: Peer) {
        var input = RemoteInput(kind: down ? .keyDown : .keyUp)
        input.applicationEpoch = remoteApplications.selection?.epoch
        input.keyCode = code
        input.flags = MobileKeyMap.intrinsicFlags(for: code) | flags
        sendInput(input, to: peer)
    }

    public func tapQuickKey(_ quickKey: MobileKeyMap.QuickKey) {
        tapKey(quickKey.keyCode, extraFlags: quickKey.extraFlags)
    }

    func tapKey(_ keyCode: UInt16, extraFlags: UInt64 = 0) {
        guard effectiveCanControl, let peer = inputPeer else { return }
        if textTransmission.busy {
            guard extraFlags == 0, activeModifierFlags() == 0, MobileKeyMap.modifierBits(for: keyCode) == nil else {
                typingNotice = "正在键入，快捷键未发送"
                return
            }
            textTransmission.enqueueEditingKey(keyCode)
            return
        }
        if let flags = MobileKeyMap.modifierBits(for: keyCode) {
            guard inputState.physicalFlags & flags != flags else { return }
            sendModifierFlags(keyCode: keyCode, flags: inputState.physicalFlags | flags, peer: peer)
            sendModifierFlags(keyCode: keyCode, flags: inputState.physicalFlags, peer: peer)
            return
        }
        var synthetic: [(code: UInt16, flags: UInt64)] = []
        if usesWindowsKeyboard {
            let requested = activeModifierFlags() | extraFlags
            var sentFlags = inputState.physicalFlags
            let modifiers: [(UInt16, UInt64)] = [
                (59, MobileKeyMap.flagControl), (56, MobileKeyMap.flagShift), (58, MobileKeyMap.flagOption), (54, 0x10)
            ]
            for (code, requestedBit) in modifiers {
                guard let flags = MobileKeyMap.modifierBits(for: code),
                      requested & requestedBit != 0, sentFlags & flags != flags else { continue }
                sentFlags |= flags
                synthetic.append((code, flags))
                sendModifierFlags(keyCode: code, flags: sentFlags, peer: peer)
            }
        }
        sendPhysicalKey(keyCode: keyCode, down: true, extraFlags: extraFlags)
        sendPhysicalKey(keyCode: keyCode, down: false, extraFlags: extraFlags)
        while let modifier = synthetic.popLast() {
            let flags = synthetic.reduce(inputState.physicalFlags) { $0 | $1.flags }
            sendModifierFlags(keyCode: modifier.code, flags: flags, peer: peer)
        }
    }

    private func sendModifierFlags(keyCode: UInt16, flags: UInt64, peer: Peer) {
        var input = RemoteInput(kind: .flags)
        input.applicationEpoch = remoteApplications.selection?.epoch
        input.keyCode = keyCode
        input.flags = flags
        sendInput(input, to: peer)
    }

    var canSwitchInputSource: Bool {
        effectiveCanControl && supportsInputActions && remoteApplications.allowsInputSourceSwitch
    }

    public func sendInputAction(_ kind: RemoteInput.Kind) {
        guard effectiveCanControl, supportsInputActions, let peer = inputPeer else { return }
        guard (kind == .switchInputSource && canSwitchInputSource) || kind == .toggleCapsLock else { return }
        var input = RemoteInput(kind: kind)
        input.applicationEpoch = remoteApplications.selection?.epoch
        input.independentCapsLock = true
        sendInput(input, to: peer)
    }

    /// Routes local text commits without carrying shortcut modifiers into IME candidates.
    public func sendCommittedText(_ text: String, submitReturn: Bool = false, composed: Bool = false) {
        guard effectiveCanControl, !text.isEmpty, let peer = inputPeer else { return }

        if !composed, text.count == 1, let onlyChar = text.first, let (code, needsShift) = MobileKeyMap.asciiKey(for: onlyChar) {
            if stickyModifiers.hasNonShiftActive || !supportsTypeText {
                guard !textTransmission.busy else {
                    typingNotice = "正在键入，快捷键未发送"
                    return
                }
                let shiftFlag = needsShift ? MobileKeyMap.flagShift : 0
                tapKey(code, extraFlags: shiftFlag)
                if submitReturn {
                    tapKey(0x24)
                }
                return
            }
        }

        if supportsTypeText {
            do {
                try textTransmission.enqueue(text, submitReturn: submitReturn, peer: peer, hostPlatform: hostPlatform,
                                             applicationEpoch: remoteApplications.selection?.epoch)
                stickyModifiers.consumeOneShot()
            } catch { typingNotice = error.localizedDescription }
            return
        }

        guard text.allSatisfy({ MobileKeyMap.asciiKey(for: $0) != nil }) else {
            typingNotice = "远端旧版本仅支持 ASCII 键入，本次文字未发送"
            return
        }
        func sendAsciiKey(_ code: UInt16, flags: UInt64 = 0) {
            if composed {
                sendKeyEdge(code, down: true, flags: flags, peer: peer)
                sendKeyEdge(code, down: false, flags: flags, peer: peer)
            } else {
                tapKey(code, extraFlags: flags)
            }
        }
        for ch in text {
            guard let (code, needsShift) = MobileKeyMap.asciiKey(for: ch) else { continue }
            sendAsciiKey(code, flags: needsShift ? MobileKeyMap.flagShift : 0)
        }
        if submitReturn { sendAsciiKey(0x24) }
        if composed { stickyModifiers.consumeOneShot() }
    }

    public func sendSecurePassword(_ password: String, submitReturn: Bool) throws {
        guard effectiveCanControl, let peer = controlPeer else {
            throw DeskError.invalid("当前会话尚未就绪或处于仅观看模式")
        }
        if supportsTypeText {
            var req = try TypeTextRequest(text: password, submitReturn: submitReturn)
            req.applicationEpoch = remoteApplications.selection?.epoch
            try textTransmission.sendSecure(req, peer: peer, hostPlatform: hostPlatform)
            return
        }
        guard password.allSatisfy({ MobileKeyMap.asciiKey(for: $0) != nil }) else {
            throw DeskError.invalid("远端旧版本不支持直接键入非 ASCII 字符密码")
        }
        for ch in password {
            guard let (code, needsShift) = MobileKeyMap.asciiKey(for: ch) else { continue }
            let shiftFlag = needsShift ? MobileKeyMap.flagShift : 0
            tapKey(code, extraFlags: shiftFlag)
        }
        if submitReturn { tapKey(0x24) }
    }

    private func activeModifierFlags() -> UInt64 {
        var stickyFlags = stickyModifiers.macFlags
        if usesWindowsKeyboard && stickyModifiers.command.isActive {
            // Right Command carries the explicit Windows key regardless of the host's Command-as-Control setting.
            stickyFlags = (stickyFlags & ~0x08) | 0x10
        }
        return inputState.physicalFlags | stickyFlags
    }

    private func MobileInputMapDelta(dxPoints: Double, dyPoints: Double, dtSeconds: Double) -> (normDX: Double, normDY: Double, pixelDX: Double, pixelDY: Double) {
        MobileKeyMap.trackpadDelta(
            dxPoints: dxPoints,
            dyPoints: dyPoints,
            dtSeconds: dtSeconds,
            remoteWidth: videoWidth,
            remoteHeight: videoHeight
        )
    }

    private func dispatchPointer(_ base: RemoteInput, flush: Bool) {
        guard let peer = inputPeer else { return }
        var input = base
        input.applicationEpoch = remoteApplications.selection?.epoch
        input.pointerSequence = inputState.advance()
        sendInput(input, to: peer, flushMotion: flush)
    }

    func requestIndependentCursorIfNeeded() {
        guard hostSupportsIndependentCursor, sessionTools.snapshot?.permissions.contains(.view) != false,
              mediaSession != nil, case .committed = committedVideoPath,
              !cursorRequested,
              tuning?.pending == nil,
              let peer = controlPeer else {
            return
        }
        let reqID = UUID()
        if let msg = try? CursorControl(.request, requestID: reqID, enabled: true).message() {
            cursorRequested = true
            pendingCursorRequestID = reqID
            peer.send(msg)
        }
    }

    func syncPublishedCursorState(fromRemoteMove: Bool) {
        cursorEnabled = cursorState.enabled
        cursorImage = cursorState.image
        if fromRemoteMove, touchMode == .directTouch, !drivingVirtualMouse,
           let pos = cursorState.position, pos.insideDisplay {
            localCursorX = pos.x
            localCursorY = pos.y
        }
    }
}
