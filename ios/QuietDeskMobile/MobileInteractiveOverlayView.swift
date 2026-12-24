#if os(iOS)
import GameController
import QuietDeskCore
import SwiftUI
import UIKit
import UIKit.UIGestureRecognizerSubclass

/// Combined UIViewController hosting the aspect-fit hardware video layer, local instant cursor overlay,
/// zoom/pan viewport (1x..5x), dual touch gesture recognizers, CJK-aware soft keyboard proxy,
/// and iPadOS GCKeyboard / GCMouse / UIPointerLockState peripherals.
struct MobileInteractiveStageRepresentable: UIViewControllerRepresentable {
    @ObservedObject var session: MobileViewerSession
    let mapping: MobileStageMapping
    let virtualMouseExpanded: Bool
    var gameKeysActive = false
    var surfaceBlocked = false
    @Binding var keyboardPresented: Bool
    @Binding var zoomScale: CGFloat
    @Binding var landscape: Bool

    func makeUIViewController(context: Context) -> MobileStageViewController {
        let vc = MobileStageViewController(session: session)
        mapping.controller = vc
        vc.onMouseProjection = { [weak mapping] point in mapping?.project(point) }
        vc.onZoomChanged = { scale in
            if abs(zoomScale - scale) > 0.01 {
                zoomScale = scale
            }
        }
        vc.onKeyboardVisibilityChanged = { visible in
            if keyboardPresented != visible {
                keyboardPresented = visible
            }
        }
        vc.onOrientationChanged = { isLandscape in
            DispatchQueue.main.async {
                if landscape != isLandscape {
                    landscape = isLandscape
                }
            }
        }
        return vc
    }

    func updateUIViewController(_ vc: MobileStageViewController, context: Context) {
        vc.syncSessionState(virtualMouseExpanded: virtualMouseExpanded, surfaceBlocked: surfaceBlocked, gameKeysActive: gameKeysActive)
        vc.setKeyboardPresented(keyboardPresented)
        vc.setFloatingAllowed(session.compactViewing)
        if zoomScale == 1.0 && vc.currentZoomScale > 1.01 {
            vc.resetZoom()
        }
    }
}

@MainActor
final class MobileStageMapping: ObservableObject {
    weak var controller: MobileStageViewController?
    @Published private(set) var mouseTip: CGPoint?
    private var pendingTip: CGPoint?

    // UIKit also reprojects on rotation, zoom and incoming cursor updates. Avoid
    // publishing from inside a SwiftUI layout pass or applying an outdated layout.
    func project(_ point: CGPoint?) {
        guard pendingTip != point else { return }
        pendingTip = point
        DispatchQueue.main.async { [weak self] in
            guard let self, self.pendingTip == point, self.mouseTip != point else { return }
            self.mouseTip = point
        }
    }

    @discardableResult
    func move(by delta: CGSize, dragging: Bool) -> Bool {
        guard delta != .zero, let controller, let tip = controller.mouseTip else { return false }
        let target = CGPoint(x: tip.x + delta.width, y: tip.y + delta.height)
        guard controller.moveVirtualPointer(to: target, dragging: dragging) else { return false }
        // A gesture can update the shell in the same transaction as the cursor.
        if mouseTip != controller.mouseTip { mouseTip = controller.mouseTip }
        return true
    }
}

/// The hot spot, including a nonzero hot spot in a remote PNG, is the fixed
/// point of both the cursor transform and the enclosing desktop zoom.
final class MobileCursorOverlay: UIImageView {
    private let fallbackCursorLayer = CAShapeLayer()
    private var lastPNG: Data?

    override init(frame: CGRect) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        contentMode = .scaleToFill
        let path = UIBezierPath()
        path.move(to: CGPoint(x: 0, y: 0))
        path.addLine(to: CGPoint(x: 0, y: 18))
        path.addLine(to: CGPoint(x: 4.8, y: 14.2))
        path.addLine(to: CGPoint(x: 8.2, y: 21.0))
        path.addLine(to: CGPoint(x: 10.6, y: 19.8))
        path.addLine(to: CGPoint(x: 7.2, y: 13.0))
        path.addLine(to: CGPoint(x: 13.0, y: 13.0))
        path.close()
        fallbackCursorLayer.path = path.cgPath
        fallbackCursorLayer.fillColor = UIColor.white.cgColor
        fallbackCursorLayer.strokeColor = UIColor.black.cgColor
        fallbackCursorLayer.lineWidth = 1.2
        fallbackCursorLayer.lineJoin = .round
        layer.addSublayer(fallbackCursorLayer)
        layer.shadowColor = UIColor.white.cgColor
        layer.shadowOffset = .zero
        layer.shadowRadius = 1.2
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func display(_ cursor: CursorImage?, at point: CGPoint, scale: CGFloat, virtualZoom: CGFloat?) {
        if lastPNG != cursor?.png {
            lastPNG = cursor?.png
            image = lastPNG.flatMap { UIImage(data: $0) }
            fallbackCursorLayer.isHidden = image != nil
        }
        let factor: CGFloat
        if let cursor, image != nil {
            let width = CGFloat(cursor.logicalWidth), height = CGFloat(cursor.logicalHeight)
            bounds = CGRect(x: 0, y: 0, width: width, height: height)
            layer.anchorPoint = CGPoint(x: cursor.hotSpotX / width, y: cursor.hotSpotY / height)
            if let virtualZoom {
                // Keep small host cursors legible and oversized ones clear of the mouse buttons.
                let longest = max(width, height)
                factor = min(42, max(28, longest)) / longest / virtualZoom
            } else {
                factor = scale
            }
        } else {
            bounds = CGRect(x: 0, y: 0, width: 16, height: 24)
            layer.anchorPoint = .zero
            factor = 1 / (virtualZoom ?? 1)
        }
        layer.shadowOpacity = virtualZoom != nil && image != nil ? 0.9 : 0
        transform = CGAffineTransform(scaleX: factor, y: factor)
        center = point
    }
}

final class MobileStageViewController: UIViewController, UITextFieldDelegate, UIGestureRecognizerDelegate {
    private static let sentinel = "\u{200B}"

    private enum TwoFingerRoute {
        case zoom, viewportPan, remoteScroll
    }

    let session: MobileViewerSession
    var onZoomChanged: ((CGFloat) -> Void)?
    var onKeyboardVisibilityChanged: ((Bool) -> Void)?
    var onOrientationChanged: ((Bool) -> Void)?
    var onMouseProjection: ((CGPoint?) -> Void)?

    private lazy var collaborationSurface = MobileCollaborationSurface(
        collaboration: session.collaboration,
        map: { [weak self] point, clamp in self?.normalizedPoint(for: point, clamp: clamp) }
    )
    private let inkLayer = CAShapeLayer()
    private var drawnInkVersion: UInt64?
    private let zoomContainer = UIView()
    private let videoView = MobileSampleBufferUIView()

    func screenshotFrame(for context: MobileScreenshotContext) -> CVPixelBuffer? {
        videoView.screenshotFrame(for: context)
    }

    func setFloatingAllowed(_ allowed: Bool) { videoView.picture.setAllowed(allowed) }
    func prepareForDismissal() { videoView.stopPresentationUpdates() }
    private let cursorImageView = MobileCursorOverlay(frame: .zero)
    private let handleCursor = UIImageView(image: UIImage(systemName: "arrow.up.and.down.and.arrow.left.and.right"))
    private var movingHandle = false
    private let hiddenInput = MobileRemoteImeField()
    private let draggingLabel = UILabel()

    private(set) var currentZoomScale: CGFloat = 1.0
    private var panOffset: CGPoint = .zero
    private var pinchBaseScale: CGFloat = 1.0
    private var pinchAnchor = CGPoint.zero
    private var twoFingerRoute: TwoFingerRoute?
    private var touchPointerGate = MobileTouchPointerGate()
    private var lastPanPoint: CGPoint = .zero
    private var lastPanTimestamp: TimeInterval = 0
    private var lastTwoFingerMidpoint: CGPoint = .zero
    private var oneFingerPanMode: MobileTouchMode?
    private var oneFingerDirectRoute: TwoFingerRoute?
    private var longPressMode: MobileTouchMode?
    private var previousTouchMode: MobileTouchMode?
    private var previousLandscape: Bool?
    private var tapHistory = MobileTouchTapHistory()
    private var virtualMouseExpanded = false
    private var gameKeysActive = false
    private var surfaceBlocked = false
    private var stageVisible = false
    private var keyboardRequested = false
    private var imeFlushTask: Task<Void, Never>?
    private var hardwareMouse = MobileHardwareMouseState()
    private var gcObservers: [NSObjectProtocol] = []

    init(session: MobileViewerSession) {
        self.session = session
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    private var inputGate: MobileStageInputGate {
        let window = viewIfLoaded?.window
        return MobileStageInputGate(
            focused: stageVisible && window?.isKeyWindow == true && window?.windowScene?.activationState == .foregroundActive,
            blocked: surfaceBlocked, controllable: session.effectiveCanControl,
            mouseMode: session.collaboration.mode == .mouse, editing: hiddenInput.isFirstResponder,
            gameKeysActive: gameKeysActive
        )
    }

    private var pointerLocked: Bool {
        viewIfLoaded?.window?.windowScene?.pointerLockState?.isLocked == true
    }

    override var prefersPointerLocked: Bool {
        hardwareMouse.lockRequested && inputGate.forwardsMouse && session.supportsRelativeMouse
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black
        view.clipsToBounds = true
        view.isMultipleTouchEnabled = true

        zoomContainer.backgroundColor = .black
        view.addSubview(zoomContainer)

        videoView.attach(mailbox: session.mailbox)
        videoView.picture.onActiveChange = { [weak session] floating in
            guard let session else { return }
            session.pictureFloating = floating
            session.setSceneBackgrounded(!floating && UIApplication.shared.applicationState != .active)
        }
        videoView.onFirstPicture = { [weak session] token in
            session?.presentedFirstPicture(connection: token)
        }
        videoView.onDisplayedGeometry = { [weak session] width, height, stream in
            session?.presentedCollaborationFrame(width: width, height: height, stream: stream)
        }
        zoomContainer.addSubview(videoView)
        inkLayer.strokeColor = UIColor.systemYellow.cgColor
        inkLayer.fillColor = nil
        inkLayer.lineWidth = 3
        inkLayer.lineCap = .round
        inkLayer.lineJoin = .round
        videoView.layer.addSublayer(inkLayer)

        view.addSubview(collaborationSurface)
        let pencil = UIPencilInteraction()
        pencil.delegate = collaborationSurface
        collaborationSurface.addInteraction(pencil)

        zoomContainer.addSubview(cursorImageView)
        handleCursor.isUserInteractionEnabled = false
        handleCursor.contentMode = .scaleAspectFit
        handleCursor.tintColor = .systemBlue
        handleCursor.isHidden = true
        view.addSubview(handleCursor)

        configureHiddenKeyboardField()
        configureGestureRecognizers()
        configureHardwarePeripherals()
        configureDraggingLabel()
        let center = NotificationCenter.default
        for name in [UIWindow.didResignKeyNotification, UIWindow.didBecomeKeyNotification,
                     UIScene.willDeactivateNotification, UIScene.didActivateNotification] {
            center.addObserver(self, selector: #selector(focusChanged(_:)), name: name, object: nil)
        }
        center.addObserver(self, selector: #selector(pointerLockChanged(_:)),
                           name: UIPointerLockState.didChangeNotification, object: nil)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        if collaborationSurface.frame != view.bounds {
            collaborationSurface.cancelContacts()
            collaborationSurface.frame = view.bounds
        }
        layoutVideoAspectFit()
        reportOrientation()
    }

    override func viewWillTransition(to size: CGSize, with coordinator: any UIViewControllerTransitionCoordinator) {
        discardImeText()
        collaborationSurface.cancelContacts()
        finishTwoFingerGesture(cancelled: true)
        _ = touchPointerGate.endButton()
        cancelSingleFinger(release: false)
        tapHistory.reset()
        setMovingHandle(false)
        releaseHardwareInput()
        super.viewWillTransition(to: size, with: coordinator)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        stageVisible = true
        syncInputGate()
        reportOrientation()
        setKeyboardPresented(keyboardRequested)
    }

    override func viewWillDisappear(_ animated: Bool) {
        super.viewWillDisappear(animated)
        stageVisible = false
        syncInputGate()
        discardImeText()
        session.releaseAllInputs()
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
        for obs in gcObservers {
            NotificationCenter.default.removeObserver(obs)
        }
        videoView.detach()
    }

    func syncSessionState(virtualMouseExpanded: Bool, surfaceBlocked: Bool, gameKeysActive: Bool) {
        self.gameKeysActive = gameKeysActive
        self.surfaceBlocked = surfaceBlocked
        self.virtualMouseExpanded = virtualMouseExpanded
        syncInputGate()
        layoutVideoAspectFit()
    }

    private func syncInputGate() {
        let gate = inputGate
        if !gate.forwardsMouse { hardwareMouse.reset() }
        collaborationSurface.sync(blocked: !gate.surfaceAvailable)
        for gesture in view.gestureRecognizers ?? [] where gesture.isEnabled != gate.gesturesEnabled {
            gesture.isEnabled = gate.gesturesEnabled
        }
        if previousTouchMode != session.touchMode || !gate.gesturesEnabled || (!gate.controllable && twoFingerRoute == .remoteScroll) {
            finishTwoFingerGesture(cancelled: true)
        }
        if previousTouchMode != session.touchMode || !gate.controllable || !gate.gesturesEnabled {
            _ = touchPointerGate.endButton()
            cancelSingleFinger(release: false)
        }
        previousTouchMode = session.touchMode
        setNeedsUpdateOfPrefersPointerLocked()
    }

    func setKeyboardPresented(_ wantVisible: Bool) {
        keyboardRequested = wantVisible
        guard isViewLoaded, view.window != nil else { return }
        if wantVisible && !hiddenInput.isFirstResponder {
            discardImeText()
            hardwareMouse.reset()
            setNeedsUpdateOfPrefersPointerLocked()
            session.releaseAllInputs()
            if !hiddenInput.becomeFirstResponder() {
                DispatchQueue.main.async { [weak self] in self?.onKeyboardVisibilityChanged?(false) }
            }
        } else if !wantVisible && hiddenInput.isFirstResponder {
            discardImeText()
            hiddenInput.resignFirstResponder()
        }
    }

    func resetZoom() {
        currentZoomScale = 1.0
        panOffset = .zero
        collaborationSurface.cancelContacts()
        applyZoomTransform(animated: true)
        onZoomChanged?(1.0)
    }

    // MARK: - Aspect-Fit Video + Local Cursor Overlay

    private func videoContentRect() -> CGRect {
        let bounds = view.bounds
        guard bounds.width > 1, bounds.height > 1 else { return bounds }
        let vw = CGFloat(max(2, session.videoWidth))
        let vh = CGFloat(max(2, session.videoHeight))
        let scale = min(bounds.width / vw, bounds.height / vh)
        let targetW = vw * scale
        let targetH = vh * scale
        return CGRect(
            x: (bounds.width - targetW) * 0.5,
            y: (bounds.height - targetH) * 0.5,
            width: targetW,
            height: targetH
        )
    }

    private func layoutVideoAspectFit() {
        let previousSize = videoView.frame.size
        zoomContainer.bounds = view.bounds
        zoomContainer.center = CGPoint(x: view.bounds.midX, y: view.bounds.midY)
        videoView.frame = videoContentRect()
        if previousSize.width > 1 && previousSize.height > 1 && videoView.frame.size != previousSize {
            panOffset.x *= videoView.frame.width / previousSize.width
            panOffset.y *= videoView.frame.height / previousSize.height
        }
        redrawInk()
        applyZoomTransform(animated: false)
    }

    private func redrawInk() {
        let collaboration = session.collaboration
        guard inkLayer.frame != videoView.bounds || drawnInkVersion != collaboration.inkVersion else { return }
        inkLayer.frame = videoView.bounds
        drawnInkVersion = collaboration.inkVersion
        let path = UIBezierPath()
        func location(_ point: CollaborationPoint) -> CGPoint {
            CGPoint(x: CGFloat(point.x) * inkLayer.bounds.width / 10_000,
                    y: CGFloat(point.y) * inkLayer.bounds.height / 10_000)
        }
        for batch in collaboration.remoteInk + collaboration.localInk {
            guard let first = batch.first else { continue }
            let start = location(first)
            path.move(to: start)
            if batch.count == 1 { path.addLine(to: CGPoint(x: start.x + 0.01, y: start.y)) }
            for point in batch.dropFirst() { path.addLine(to: location(point)) }
        }
        inkLayer.path = path.cgPath
    }

    private func applyZoomTransform(animated: Bool) {
        let content = videoView.frame
        let scaled = CGSize(width: content.width * currentZoomScale, height: content.height * currentZoomScale)
        let cursor = virtualMouseExpanded ? CGPoint(x: session.localCursorX, y: session.localCursorY) : nil
        panOffset = MobileMouseGeometry.pan(panOffset, in: view.bounds.size, video: scaled, revealing: cursor)

        let transform = CGAffineTransform(translationX: panOffset.x, y: panOffset.y)
            .scaledBy(x: currentZoomScale, y: currentZoomScale)
        if animated {
            UIView.animate(withDuration: 0.18) {
                self.zoomContainer.transform = transform
                self.updateCursorOverlayPosition()
            }
        } else {
            zoomContainer.transform = transform
            updateCursorOverlayPosition()
        }
        onMouseProjection?(mouseTip)
    }

    func setMovingHandle(_ active: Bool) {
        movingHandle = active
        updateCursorOverlayPosition()
    }

    private func updateCursorOverlayPosition() {
        let showsDirectCursor = virtualMouseExpanded || (session.cursorEnabled && GCMouse.current != nil)
        let shouldShow = session.collaboration.mode == .mouse && session.effectiveCanControl && (session.touchMode == .trackpad || showsDirectCursor)
        let handle = virtualMouseExpanded && movingHandle && !surfaceBlocked && handleCursor.image != nil
        cursorImageView.isHidden = !shouldShow || handle
        handleCursor.isHidden = !shouldShow || !handle
        guard shouldShow else { return }

        let rect = videoView.frame
        guard rect.width > 1, rect.height > 1 else { return }
        let remoteScaleX = rect.width / CGFloat(max(320, session.videoWidth))
        let remoteScaleY = rect.height / CGFloat(max(240, session.videoHeight))
        let cursorScale = max(0.65, min(2.0, min(remoteScaleX, remoteScaleY)))

        let px = rect.minX + CGFloat(session.localCursorX) * rect.width
        let py = rect.minY + CGFloat(session.localCursorY) * rect.height
        if handle {
            let center = zoomContainer.convert(CGPoint(x: px, y: py), to: view)
            handleCursor.frame = CGRect(x: center.x - 11, y: center.y - 11, width: 22, height: 22)
        }

        cursorImageView.display(session.cursorImage, at: CGPoint(x: px, y: py), scale: cursorScale,
                                virtualZoom: virtualMouseExpanded ? currentZoomScale : nil)
    }

    func normalizedPoint(for locationInView: CGPoint, clamp: Bool = false) -> (Double, Double)? {
        let localInContainer = zoomContainer.convert(locationInView, from: view)
        let rect = videoView.frame
        guard rect.width > 1, rect.height > 1 else { return nil }
        let nx = Double((localInContainer.x - rect.minX) / rect.width)
        let ny = Double((localInContainer.y - rect.minY) / rect.height)
        guard clamp || ((0...1).contains(nx) && (0...1).contains(ny)) else { return nil }
        return (min(1.0, max(0.0, nx)), min(1.0, max(0.0, ny)))
    }

    func stagePoint(x: Double, y: Double) -> CGPoint {
        let rect = videoView.frame
        let local = CGPoint(x: rect.minX + CGFloat(x) * rect.width, y: rect.minY + CGFloat(y) * rect.height)
        return zoomContainer.convert(local, to: view)
    }

    var mouseTip: CGPoint? {
        guard virtualMouseExpanded, videoView.bounds.width > 1, videoView.bounds.height > 1 else { return nil }
        return stagePoint(x: session.localCursorX, y: session.localCursorY)
    }

    // The saved launcher position is relative to the stage with the mouse closed.
    var restingMouseTip: CGPoint? {
        guard let tip = mouseTip else { return nil }
        let scaled = CGSize(width: videoView.bounds.width * currentZoomScale,
                            height: videoView.bounds.height * currentZoomScale)
        let resting = MobileMouseGeometry.pan(panOffset, in: view.bounds.size, video: scaled, revealing: nil)
        return CGPoint(x: tip.x + resting.x - panOffset.x, y: tip.y + resting.y - panOffset.y)
    }

    @discardableResult
    func moveVirtualPointer(to point: CGPoint, dragging: Bool) -> Bool {
        guard inputGate.forwardsMouse, session.touchMode == .directTouch,
              let (x, y) = normalizedPoint(for: point, clamp: true),
              abs(x - session.localCursorX) > 1e-9 || abs(y - session.localCursorY) > 1e-9 else { return false }
        session.moveDirectTouch(normX: x, normY: y, dragging: dragging)
        applyZoomTransform(animated: false)
        return true
    }

    private func reportOrientation() {
        guard let orientation = view.window?.windowScene?.effectiveGeometry.interfaceOrientation,
              orientation != .unknown else { return }
        let landscape = orientation.isLandscape
        guard landscape != previousLandscape else { return }
        collaborationSurface.cancelContacts()
        previousLandscape = landscape
        onOrientationChanged?(landscape)
    }

    private func configureDraggingLabel() {
        draggingLabel.text = "  拖动  "
        draggingLabel.font = UIFontMetrics.default.scaledFont(for: .systemFont(ofSize: 16, weight: .semibold))
        draggingLabel.adjustsFontForContentSizeCategory = true
        draggingLabel.textColor = .white
        draggingLabel.backgroundColor = UIColor(MobilePalette.Session.hint)
        draggingLabel.layer.cornerRadius = 6
        draggingLabel.clipsToBounds = true
        draggingLabel.isHidden = true
        draggingLabel.translatesAutoresizingMaskIntoConstraints = false
        view.addSubview(draggingLabel)
        NSLayoutConstraint.activate([
            draggingLabel.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 10),
            draggingLabel.topAnchor.constraint(equalTo: view.topAnchor, constant: 10),
            draggingLabel.heightAnchor.constraint(greaterThanOrEqualToConstant: 32)
        ])
    }

    // MARK: - Multi-Touch Gestures

    private func configureGestureRecognizers() {
        let singleTap = UITapGestureRecognizer(target: self, action: #selector(handleSingleTap(_:)))
        singleTap.numberOfTouchesRequired = 1
        singleTap.numberOfTapsRequired = 1

        let twoFingerTap = UITapGestureRecognizer(target: self, action: #selector(handleTwoFingerTap(_:)))
        twoFingerTap.numberOfTouchesRequired = 2
        twoFingerTap.numberOfTapsRequired = 1

        let oneFingerPan = UIPanGestureRecognizer(target: self, action: #selector(handleOneFingerPan(_:)))
        oneFingerPan.minimumNumberOfTouches = 1
        oneFingerPan.maximumNumberOfTouches = 1

        let twoFingerMotion = MobileTwoFingerMotion(target: self, action: #selector(handleTwoFingerMotion(_:)))
        twoFingerMotion.onFirstContact = { [weak self] in self?.touchPointerGate.beginSequence() }
        twoFingerMotion.onAdditionalContact = { [weak self] in self?.touchPointerGate.rejectTwoFingerTap() }
        twoFingerMotion.onTakeover = { [weak self] in
            guard let self else { return }
            let release = self.touchPointerGate.takeOver()
            self.cancelSingleFinger(release: release)
        }
        twoFingerMotion.onMotionFinished = { [weak self] cancelled in
            self?.finishTwoFingerGesture(cancelled: cancelled)
        }
        singleTap.require(toFail: twoFingerMotion)
        twoFingerTap.require(toFail: twoFingerMotion)

        let longPress = UILongPressGestureRecognizer(target: self, action: #selector(handleLongPress(_:)))
        longPress.minimumPressDuration = 0.45
        longPress.allowableMovement = 8
        longPress.numberOfTouchesRequired = 1
        for recognizer in [singleTap, oneFingerPan, longPress] as [UIGestureRecognizer] {
            recognizer.delegate = self
        }

        view.addGestureRecognizer(singleTap)
        view.addGestureRecognizer(twoFingerTap)
        view.addGestureRecognizer(oneFingerPan)
        view.addGestureRecognizer(twoFingerMotion)
        view.addGestureRecognizer(longPress)
    }

    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        guard touch.type == .direct else { return true }
        let safeFrame = view.bounds.inset(by: view.safeAreaInsets)
        let start = touch.location(in: view)
        return safeFrame.insetBy(dx: 7, dy: 7).contains(start) && start.y <= safeFrame.maxY - 12
    }

    @objc private func handleSingleTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended, touchPointerGate.allowsSingleFinger, session.effectiveCanControl else { return }
        let location = gr.location(in: view)
        if inputGate.forwardsMouse && session.supportsRelativeMouse && GCMouse.current != nil && !pointerLocked {
            hardwareMouse.lockRequested = true
            setNeedsUpdateOfPrefersPointerLocked()
        }
        switch session.touchMode {
        case .trackpad:
            session.click(button: 0, clicks: tapCount(at: location))
        case .directTouch:
            guard let (nx, ny) = normalizedPoint(for: location) else {
                tapHistory.reset()
                return
            }
            session.click(button: 0, clicks: tapCount(at: location), normX: nx, normY: ny)
        }
        updateCursorOverlayPosition()
    }

    private func cancelSingleFinger(release: Bool) {
        finishOneFingerDirectRoute(cancelled: true)
        oneFingerPanMode = nil
        longPressMode = nil
        draggingLabel.isHidden = true
        tapHistory.reset()
        if release { session.setMouseDown(false, button: 0) }
    }

    private func tapCount(at location: CGPoint) -> Int {
        tapHistory.register(at: location, time: CACurrentMediaTime())
    }

    @objc private func handleTwoFingerTap(_ gr: UITapGestureRecognizer) {
        guard gr.state == .ended, touchPointerGate.allowsTwoFingerTap, session.effectiveCanControl else { return }
        tapHistory.reset()
        switch session.touchMode {
        case .trackpad:
            session.click(button: 1, clicks: 1)
        case .directTouch:
            guard let (nx, ny) = normalizedPoint(for: gr.location(in: view)) else { return }
            session.click(button: 1, clicks: 1, normX: nx, normY: ny)
        }
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        updateCursorOverlayPosition()
    }

    /// 屏幕触控下单指滑动只调整显示：画面已放大时平移显示区域，否则滚动远端内容；拖动由长按后移动完成。
    @objc private func handleOneFingerPan(_ gr: UIPanGestureRecognizer) {
        let loc = gr.location(in: view)
        let now = CACurrentMediaTime()
        switch gr.state {
        case .began:
            guard touchPointerGate.allowsSingleFinger else { return }
            let zoomed = session.touchMode == .directTouch && currentZoomScale > 1.05
            guard zoomed || session.effectiveCanControl else { return }
            tapHistory.reset()
            lastPanPoint = loc
            lastPanTimestamp = now
            if session.touchMode == .directTouch {
                oneFingerDirectRoute = zoomed ? .viewportPan : .remoteScroll
                if !zoomed { session.sendScroll(deltaX: 0, deltaY: 0, phase: .began) }
            }
            oneFingerPanMode = session.touchMode
        case .changed:
            guard let oneFingerPanMode else { return }
            let dt = max(0.004, now - lastPanTimestamp)
            let rawX = loc.x - lastPanPoint.x
            let rawY = loc.y - lastPanPoint.y
            lastPanPoint = loc
            lastPanTimestamp = now

            if oneFingerPanMode == .trackpad {
                session.moveTrackpad(dxPoints: Double(rawX) / Double(currentZoomScale),
                                     dyPoints: Double(rawY) / Double(currentZoomScale), dtSeconds: dt, dragging: false)
                updateCursorOverlayPosition()
            } else if oneFingerDirectRoute == .viewportPan {
                panOffset.x += rawX
                panOffset.y += rawY
                applyZoomTransform(animated: false)
            } else if oneFingerDirectRoute == .remoteScroll {
                session.sendScroll(deltaX: Double(rawX) * 1.6, deltaY: Double(rawY) * 1.6, phase: .changed)
            }
        case .ended, .cancelled, .failed:
            finishOneFingerDirectRoute(cancelled: gr.state != .ended)
            oneFingerPanMode = nil
        default:
            break
        }
    }

    private func finishOneFingerDirectRoute(cancelled: Bool) {
        let route = oneFingerDirectRoute
        oneFingerDirectRoute = nil
        if route == .remoteScroll {
            session.sendScroll(deltaX: 0, deltaY: 0, phase: cancelled ? .cancelled : .ended)
        }
    }

    @objc private func handleLongPress(_ gr: UILongPressGestureRecognizer) {
        let loc = gr.location(in: view)
        switch gr.state {
        case .began:
            guard touchPointerGate.allowsSingleFinger, session.effectiveCanControl else { return }
            tapHistory.reset()
            lastPanPoint = loc
            lastPanTimestamp = CACurrentMediaTime()
            switch session.touchMode {
            case .trackpad:
                guard touchPointerGate.beginButton() else { return }
                session.setMouseDown(true, button: 0)
                draggingLabel.isHidden = false
            case .directTouch:
                guard let (nx, ny) = normalizedPoint(for: loc), touchPointerGate.beginButton() else { return }
                session.setMouseDown(true, button: 0, normX: nx, normY: ny)
            }
            longPressMode = session.touchMode
            UIImpactFeedbackGenerator(style: .medium).impactOccurred()
        case .changed:
            switch longPressMode {
            case .trackpad:
                let now = CACurrentMediaTime()
                let dt = max(0.004, now - lastPanTimestamp)
                let dx = Double(loc.x - lastPanPoint.x) / Double(currentZoomScale)
                let dy = Double(loc.y - lastPanPoint.y) / Double(currentZoomScale)
                lastPanPoint = loc
                lastPanTimestamp = now
                session.moveTrackpad(dxPoints: dx, dyPoints: dy, dtSeconds: dt, dragging: true)
            case .directTouch:
                guard let (nx, ny) = normalizedPoint(for: loc, clamp: true) else { return }
                session.moveDirectTouch(normX: nx, normY: ny, dragging: true)
            case nil:
                return
            }
            updateCursorOverlayPosition()
        case .ended, .cancelled, .failed:
            if longPressMode != nil {
                longPressMode = nil
                draggingLabel.isHidden = true
                if touchPointerGate.endButton() { session.setMouseDown(false, button: 0) }
            }
        default:
            break
        }
    }

    @objc private func handleTwoFingerMotion(_ gr: MobileTwoFingerMotion) {
        switch gr.state {
        case .began:
            tapHistory.reset()
            lastTwoFingerMidpoint = gr.initialMidpoint
            switch gr.intent {
            case .zoom:
                twoFingerRoute = .zoom
                pinchBaseScale = currentZoomScale
                pinchAnchor = zoomContainer.convert(gr.initialMidpoint, from: view)
            case .pan:
                if currentZoomScale > 1.05 && (session.touchMode == .directTouch || !session.effectiveCanControl) {
                    twoFingerRoute = .viewportPan
                } else if session.effectiveCanControl {
                    twoFingerRoute = .remoteScroll
                    session.sendScroll(deltaX: 0, deltaY: 0, phase: .began)
                }
            case nil:
                break
            }
            updateTwoFingerMotion(gr)
        case .changed:
            updateTwoFingerMotion(gr)
        case .ended, .cancelled, .failed:
            finishTwoFingerGesture(cancelled: gr.state != .ended)
        default:
            break
        }
    }

    private func updateTwoFingerMotion(_ gr: MobileTwoFingerMotion) {
        let dx = gr.midpoint.x - lastTwoFingerMidpoint.x
        let dy = gr.midpoint.y - lastTwoFingerMidpoint.y
        lastTwoFingerMidpoint = gr.midpoint
        switch twoFingerRoute {
        case .zoom:
            let next = min(5.0, max(1.0, pinchBaseScale * gr.scale))
            currentZoomScale = next
            if next <= 1.01 {
                panOffset = .zero
            } else {
                panOffset.x = gr.midpoint.x - view.bounds.midX - (pinchAnchor.x - zoomContainer.bounds.midX) * next
                panOffset.y = gr.midpoint.y - view.bounds.midY - (pinchAnchor.y - zoomContainer.bounds.midY) * next
            }
            applyZoomTransform(animated: false)
            onZoomChanged?(currentZoomScale)
        case .viewportPan:
            panOffset.x += dx
            panOffset.y += dy
            applyZoomTransform(animated: false)
        case .remoteScroll:
            session.sendScroll(deltaX: Double(dx) * 1.6, deltaY: Double(dy) * 1.6, phase: .changed)
        case nil:
            break
        }
    }

    private func finishTwoFingerGesture(cancelled: Bool) {
        let route = twoFingerRoute
        twoFingerRoute = nil
        if route == .remoteScroll {
            session.sendScroll(deltaX: 0, deltaY: 0, phase: cancelled ? .cancelled : .ended)
        }
    }

    // MARK: - Hidden Soft Keyboard Input (CJK Marked-Text Safe)

    private func configureHiddenKeyboardField() {
        hiddenInput.frame = CGRect(x: -200, y: -200, width: 40, height: 30)
        hiddenInput.autocorrectionType = .no
        hiddenInput.autocapitalizationType = .none
        hiddenInput.spellCheckingType = .no
        hiddenInput.smartQuotesType = .no
        hiddenInput.smartDashesType = .no
        hiddenInput.returnKeyType = .default
        hiddenInput.text = Self.sentinel
        hiddenInput.delegate = self
        hiddenInput.onCompositionChange = { [weak self] in self?.hiddenTextDidChange() }
        hiddenInput.addTarget(self, action: #selector(hiddenTextDidChange), for: .editingChanged)
        view.addSubview(hiddenInput)
    }

    private var canForwardIme: Bool {
        keyboardRequested && hiddenInput.isFirstResponder && inputGate.surfaceAvailable && session.effectiveCanControl
    }

    @objc private func hiddenTextDidChange() {
        imeFlushTask?.cancel()
        imeFlushTask = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled else { return }
            self?.flushImeText()
        }
    }

    private func flushImeText(submitReturn: Bool = false) {
        guard canForwardIme, hiddenInput.markedTextRange == nil else { return }
        let raw = hiddenInput.text ?? ""
        let composed = hiddenInput.hadComposition
        let committed = raw.hasPrefix(Self.sentinel) ? String(raw.dropFirst()) : raw
        discardImeText()
        if !committed.isEmpty {
            session.sendCommittedText(committed, submitReturn: submitReturn, composed: composed)
        } else if submitReturn {
            session.tapKey(0x24)
        } else if raw.isEmpty && !composed {
            session.tapKey(0x33)
        }
    }

    private func discardImeText() {
        imeFlushTask?.cancel()
        imeFlushTask = nil
        hiddenInput.hadComposition = false
        hiddenInput.text = Self.sentinel
    }

    @objc private func focusChanged(_ note: Notification) {
        guard let window = viewIfLoaded?.window,
              note.object as? UIWindow === window || note.object as? UIWindowScene === window.windowScene else { return }
        if note.name == UIWindow.didResignKeyNotification || note.name == UIScene.willDeactivateNotification {
            discardImeText()
            hardwareMouse.reset()
            session.releaseAllInputs()
        }
        syncInputGate()
    }

    @objc private func pointerLockChanged(_ note: Notification) {
        guard let scene = note.userInfo?[UIPointerLockState.sceneUserInfoKey] as? UIWindowScene,
              scene === viewIfLoaded?.window?.windowScene, !pointerLocked else { return }
        releaseHardwareInput()
    }

    private func releaseHardwareInput() {
        hardwareMouse.reset()
        setNeedsUpdateOfPrefersPointerLocked()
        session.releaseAllInputs()
    }

    func textFieldShouldReturn(_ textField: UITextField) -> Bool {
        if canForwardIme && textField.markedTextRange == nil {
            flushImeText(submitReturn: true)
        }
        return false
    }

    func textFieldDidEndEditing(_ textField: UITextField) {
        discardImeText()
        onKeyboardVisibilityChanged?(false)
    }

    // MARK: - iPadOS Hardware Keyboard & Mouse (GCKeyboard + GCMouse)

    private func configureHardwarePeripherals() {
        view.addGestureRecognizer(UIHoverGestureRecognizer(target: self, action: #selector(mouseHover(_:))))
        if let keyboard = GCKeyboard.coalesced {
            bindHardwareKeyboard(keyboard)
        }
        for mouse in GCMouse.mice() {
            bindHardwareMouse(mouse)
        }

        let kbObs = NotificationCenter.default.addObserver(
            forName: .GCKeyboardDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] note in
            if let kb = note.object as? GCKeyboard {
                self?.bindHardwareKeyboard(kb)
            }
        }
        let mouseObs = NotificationCenter.default.addObserver(
            forName: .GCMouseDidConnect,
            object: nil,
            queue: .main
        ) { [weak self] note in
            if let mouse = note.object as? GCMouse {
                self?.bindHardwareMouse(mouse)
            }
        }
        gcObservers.append(contentsOf: [kbObs, mouseObs])
        for name in [Notification.Name.GCMouseDidDisconnect, .GCKeyboardDidDisconnect] {
            gcObservers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                MainActor.assumeIsolated { self?.releaseHardwareInput() }
            })
        }
    }

    @objc private func mouseHover(_ gesture: UIHoverGestureRecognizer) {
        hardwareMouse.hovering = gesture.state == .began || gesture.state == .changed
        if !hardwareMouse.hovering && !pointerLocked && !hardwareMouse.pressedButtons.isEmpty {
            releaseHardwareInput()
        }
    }

    private func bindHardwareKeyboard(_ keyboard: GCKeyboard) {
        keyboard.handlerQueue = .main
        keyboard.keyboardInput?.keyChangedHandler = { [weak self] _, _, keyCode, pressed in
            guard let macCode = MobileKeyMap.macKeyCode(for: keyCode) else { return }
            MainActor.assumeIsolated {
                guard let self else { return }
                if keyCode == .escape && pressed && self.hardwareMouse.lockRequested {
                    self.releaseHardwareInput()
                }
                guard self.inputGate.forwardsKeyboard else { return }
                self.session.sendPhysicalKey(keyCode: macCode, down: pressed)
            }
        }
    }

    private func bindHardwareMouse(_ mouse: GCMouse) {
        guard let input = mouse.mouseInput else { return }
        mouse.handlerQueue = .main
        input.mouseMovedHandler = { [weak self] _, dx, dy in
            MainActor.assumeIsolated {
                guard let self, self.hardwareMouse.acceptsInput(self.inputGate, locked: self.pointerLocked) else { return }
                self.session.sendRelativeMouseDelta(dx: Double(dx), dy: Double(-dy),
                                                    dragging: self.hardwareMouse.pressedButtons.contains(0),
                                                    pointerLocked: self.pointerLocked)
                self.updateCursorOverlayPosition()
            }
        }
        for (number, button) in [input.leftButton, input.rightButton, input.middleButton].enumerated() {
            button?.pressedChangedHandler = { [weak self] _, _, pressed in
                MainActor.assumeIsolated {
                    guard let self, self.hardwareMouse.acceptsInput(self.inputGate, locked: self.pointerLocked),
                          self.hardwareMouse.button(number, pressed: pressed) else { return }
                    self.session.setMouseDown(pressed, button: number)
                }
            }
        }
        input.scroll.valueChangedHandler = { [weak self] _, scrollX, scrollY in
            MainActor.assumeIsolated {
                guard let self, self.hardwareMouse.acceptsInput(self.inputGate, locked: self.pointerLocked) else { return }
                self.session.sendScroll(deltaX: Double(scrollX * 18), deltaY: Double(scrollY * 18))
            }
        }
    }
}

private final class MobileTwoFingerMotion: UIGestureRecognizer {
    enum Intent { case zoom, pan }

    private var contacts: [UITouch] = []
    private var motionFinished = false
    private var initialSpan: CGFloat = 0
    private(set) var intent: Intent?
    private(set) var initialMidpoint = CGPoint.zero
    private(set) var midpoint = CGPoint.zero
    private(set) var scale: CGFloat = 1
    var onFirstContact: (() -> Void)?
    var onAdditionalContact: (() -> Void)?
    var onTakeover: (() -> Void)?
    var onMotionFinished: ((Bool) -> Void)?

    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool { false }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        let previousCount = contacts.count
        contacts.append(contentsOf: touches)
        if previousCount == 0 { onFirstContact?() }
        if previousCount < 2, contacts.count >= 2 { onTakeover?() }
        switch contacts.count {
        case 2 where !motionFinished:
            let positions = fingerPositions()
            initialSpan = max(positions.span, 1)
            initialMidpoint = positions.midpoint
            midpoint = positions.midpoint
        case 3...:
            onAdditionalContact?()
            finishMotion(cancelled: true)
        default:
            break
        }
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent) {
        guard contacts.count == 2, !motionFinished else { return }
        let positions = fingerPositions()
        midpoint = positions.midpoint
        scale = positions.span / initialSpan
        if intent == nil {
            let panTravel = hypot(midpoint.x - initialMidpoint.x, midpoint.y - initialMidpoint.y)
            let zoomTravel = abs(positions.span - initialSpan) * 0.5
            guard max(panTravel, zoomTravel) >= 6 else { return }
            // Compare movement of the pair's midpoint with the per-finger change in separation.
            intent = zoomTravel >= panTravel * 0.85 ? .zoom : .pan
            state = .began
        } else {
            state = .changed
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        endContacts(touches, cancelled: false)
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        endContacts(touches, cancelled: true)
    }

    private func endContacts(_ touches: Set<UITouch>, cancelled: Bool) {
        contacts.removeAll { touches.contains($0) }
        finishMotion(cancelled: cancelled)
        if contacts.isEmpty {
            state = intent == nil ? .failed : (cancelled ? .cancelled : .ended)
        }
    }

    private func finishMotion(cancelled: Bool) {
        guard !motionFinished else { return }
        motionFinished = true
        if intent != nil { onMotionFinished?(cancelled) }
    }

    override func reset() {
        super.reset()
        contacts.removeAll()
        motionFinished = false
        intent = nil
        scale = 1
    }

    private func fingerPositions() -> (midpoint: CGPoint, span: CGFloat) {
        let first = contacts[0].location(in: view)
        let second = contacts[1].location(in: view)
        let center = CGPoint(x: (first.x + second.x) * 0.5, y: (first.y + second.y) * 0.5)
        return (center, hypot(first.x - second.x, first.y - second.y))
    }
}

private final class MobileRemoteImeField: UITextField {
    var hadComposition = false
    var onCompositionChange: (() -> Void)?

    override func setMarkedText(_ markedText: String?, selectedRange: NSRange) {
        hadComposition = hadComposition || !(markedText?.isEmpty ?? true)
        super.setMarkedText(markedText, selectedRange: selectedRange)
        onCompositionChange?()
    }

    override func unmarkText() {
        super.unmarkText()
        onCompositionChange?()
    }

    override func deleteBackward() {
        super.deleteBackward()
        onCompositionChange?()
    }
}

/// Floating sticky-modifier & special-key accessory bar for mobile touch sessions.
struct MobileKeyboardAccessoryBar: View {
    @ObservedObject var session: MobileViewerSession
    let onOpenPasswordSheet: () -> Void

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                modifierPill(session.usesWindowsKeyboard ? "Win" : "⌘",
                             name: session.usesWindowsKeyboard ? "Windows" : "Command",
                             state: $session.stickyModifiers.command)
                modifierPill(session.usesWindowsKeyboard ? "Ctrl" : "⌃",
                             name: "Control", state: $session.stickyModifiers.control)
                modifierPill(session.usesWindowsKeyboard ? "Alt" : "⌥",
                             name: session.usesWindowsKeyboard ? "Alt" : "Option",
                             state: $session.stickyModifiers.option)
                modifierPill("⇧", name: "Shift", state: $session.stickyModifiers.shift)

                if session.canSwitchInputSource {
                    quickButton("中/英") { session.sendInputAction(.switchInputSource) }
                }

                ForEach(MobileKeyMap.primaryQuickKeys) { key in
                    quickButton(key.title) {
                        UIImpactFeedbackGenerator(style: .rigid).impactOccurred()
                        session.tapQuickKey(key)
                    }
                }

                Button(action: onOpenPasswordSheet) {
                    Image(systemName: "key.horizontal")
                        .font(.caption.weight(.semibold))
                        .frame(width: 44, height: 44)
                        .background(MobilePalette.Session.keyboardBg, in: RoundedRectangle(cornerRadius: 8))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("模拟键入密码")
            }
            .padding(.horizontal, 5)
        }
        .padding(.vertical, 4)
        .background(MobilePalette.Session.keyboardTabs, in: RoundedRectangle(cornerRadius: 6))
        .disabled(!session.effectiveCanControl)
    }

    private func quickButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(title, action: action)
            .font(.system(.caption, design: .monospaced).weight(.semibold))
            .padding(.horizontal, 8)
            .frame(minWidth: 44, minHeight: 44)
            .background(MobilePalette.Session.keyboardBg, in: RoundedRectangle(cornerRadius: 8))
            .buttonStyle(.plain)
    }

    private func modifierPill(_ symbol: String, name: String, state: Binding<StickyModifierState>) -> some View {
        Button {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            state.wrappedValue.cycle()
        } label: {
            HStack(spacing: 2) {
                Text(symbol)
                if state.wrappedValue == .locked {
                    Image(systemName: "pin.fill")
                        .font(.system(size: 8))
                }
            }
            .font(.system(.caption, design: .monospaced).weight(.bold))
            .padding(.horizontal, 5)
            .frame(minWidth: 44, minHeight: 44)
            .background(
                state.wrappedValue == .off
                    ? MobilePalette.Session.keyboardBg
                    : MobilePalette.Session.accent,
                in: RoundedRectangle(cornerRadius: 7)
            )
            .foregroundStyle(.white)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(name))
        .accessibilityAddTraits(state.wrappedValue.isActive ? .isSelected : [])
    }
}

struct MobileMouseButton: View {
    let session: MobileViewerSession
    let button: Int
    let title: String
    @GestureState private var pressed = false
    @State private var lastTranslation: CGSize?
    @State private var lastTime: TimeInterval = 0

    var body: some View {
        MobilePointerGlyph(button: button, pressed: pressed)
            .contentShape(Circle())
            .gesture(DragGesture(minimumDistance: 0, coordinateSpace: .global)
                .updating($pressed) { _, state, _ in state = true }
                .onChanged { drag in
                    let now = drag.time.timeIntervalSinceReferenceDate
                    if let lastTranslation {
                        session.moveTrackpad(
                            dxPoints: Double(drag.translation.width - lastTranslation.width),
                            dyPoints: Double(drag.translation.height - lastTranslation.height),
                            dtSeconds: now - lastTime,
                            dragging: true
                        )
                    } else {
                        session.setMouseDown(true, button: button)
                    }
                    lastTranslation = drag.translation
                    lastTime = now
                }
                .onEnded { _ in release() }
            )
            .onChange(of: pressed) { _, value in
                if !value { release() }
            }
            .onDisappear(perform: release)
            .accessibilityLabel(title)
            .accessibilityAddTraits(.isButton)
            .accessibilityAction { session.click(button: button) }
    }

    private func release() {
        guard lastTranslation != nil else { return }
        lastTranslation = nil
        session.setMouseDown(false, button: button)
    }
}

/// Types a password directly as simulated keystrokes on the remote host without touching either clipboard.
struct MobileSecurePasswordSheet: View {
    @ObservedObject var session: MobileViewerSession
    @Environment(\.dismiss) private var dismiss
    @State private var password = ""
    @State private var submitReturn = true
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("模拟键入密码（不写入剪贴板）") {
                    SecureField("输入要发送到远端焦点输入框的内容", text: $password)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("输入完成后自动按下回车（Return）", isOn: $submitReturn)
                }
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("安全键入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("立即键入") {
                        do {
                            try session.sendSecurePassword(password, submitReturn: submitReturn)
                            password = ""
                            dismiss()
                        } catch {
                            errorMessage = error.localizedDescription
                        }
                    }
                    .disabled(password.isEmpty)
                }
            }
        }
        .presentationDetents([.medium])
    }
}
#endif
