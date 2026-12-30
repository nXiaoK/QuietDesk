import AppKit
import QuietDeskCore
import SwiftUI

@MainActor
final class MacCollaboration: ObservableObject {
    @Published private(set) var annotationAvailable = false
    @Published private(set) var drawable = false
    @Published var drawingEnabled = false
    @Published private(set) var localLayer: [[CollaborationPoint]] = []
    @Published private(set) var remoteLayer: [[CollaborationPoint]] = []
    @Published var annotationConsent = false {
        didSet {
            guard annotationConsent != oldValue else { return }
            if !annotationConsent {
                clear()
                annotationWithdrawn = annotationWithdrawn || snapshot?.permissions.contains(.annotate) == true
            }
            consentChanged?()
            configure()
        }
    }

    struct LabeledPointer {
        let label: String
        let point: ParticipantPointer
        var displayText: String { point.caption.isEmpty ? label : "\(label) · \(point.caption)" }
    }

    @Published private(set) var pointersAvailable = false
    @Published private(set) var participantPointers: [UUID: LabeledPointer] = [:]
    @Published var pointerMode = false {
        didSet { if oldValue && !pointerMode { sendPointer(nil) } }
    }
    @Published var pointerCaption = ""
    var presenterPointer: ((ParticipantPointer?) -> Void)?
    var forwardPointer: ((ParticipantPointer?) -> Void)?
    private var pointerExpiry: [UUID: Task<Void, Never>] = [:]
    private var lastPointerSent: TimeInterval?
    private var lastPointerReceived: TimeInterval?

    private var pointerBinding: (revision: UInt64, canvas: UInt32)? {
        guard pointersAvailable, drawable, let snapshot else { return nil }
        return (snapshot.revision, canvas)
    }

    func point(_ point: CollaborationPoint) {
        let pointer = ParticipantPointer(x: point.x, y: point.y, caption: pointerCaption)
        guard pointer.isValid else { return }
        sendPointer(pointer)
    }

    private func sendPointer(_ point: ParticipantPointer?) {
        guard let binding = pointerBinding else { return }
        let now = SessionClock.uptime
        if point != nil {
            guard lastPointerSent.map({ now - $0 >= 0.060 }) ?? true else { return }
            lastPointerSent = now
        }
        if let presenterPointer {
            presenterPointer(point)
        } else {
            let packet = ParticipantPointerPacket(revision: binding.revision, canvas: binding.canvas, point: point)
            if let message = try? packet.message() { send?(message) }
        }
    }

    func publishPointer(_ point: ParticipantPointer?, participant: UUID, label: String) {
        guard let binding = pointerBinding else { return }
        displayPointer(point, participant: participant, label: label)
        let packet = ParticipantPointerPacket(revision: binding.revision, canvas: binding.canvas,
                                              participant: participant, label: label, point: point)
        if let message = try? packet.message() { send?(message) }
    }

    private func receivePointer(_ message: Message, viewer: Bool) throws {
        guard let binding = pointerBinding else { return }
        let packet = try ParticipantPointerPacket.read(message, fromHost: viewer)
        guard packet.revision == binding.revision, packet.canvas == binding.canvas else { return }
        if let participant = packet.participant, let label = packet.label {
            displayPointer(packet.point, participant: participant, label: label)
        } else {
            let now = SessionClock.uptime
            guard lastPointerReceived.map({ now - $0 >= 0.045 }) ?? true else { return }
            lastPointerReceived = now
            forwardPointer?(packet.point)
        }
    }

    private func displayPointer(_ point: ParticipantPointer?, participant: UUID, label: String) {
        pointerExpiry[participant]?.cancel()
        if let point, participantPointers[participant] != nil || participantPointers.count < 8 {
            participantPointers[participant] = .init(label: label, point: point)
            pointerExpiry[participant] = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                self?.displayPointer(nil, participant: participant, label: label)
            }
        } else {
            pointerExpiry.removeValue(forKey: participant)
            participantPointers.removeValue(forKey: participant)
        }
        layersChanged?()
    }

    private func resetPointers() {
        forwardPointer?(nil)
        presenterPointer?(nil)
        guard !participantPointers.isEmpty else { return }
        for task in pointerExpiry.values { task.cancel() }
        pointerExpiry.removeAll()
        participantPointers.removeAll()
        layersChanged?()
    }

    @Published private(set) var canOfferTalkSend = false
    @Published private(set) var canOfferTalkReceive = false
    @Published private(set) var canSpeak = false
    @Published var speakConsent = false {
        didSet {
            guard speakConsent != oldValue else { return }
            if !speakConsent { speechWithdrawn = speechWithdrawn || currentlyGranted(talkSendGrant) }
            voiceConsentChanged()
        }
    }
    @Published var listenConsent = false {
        didSet {
            guard listenConsent != oldValue else { return }
            if !listenConsent { listeningWithdrawn = listeningWithdrawn || currentlyGranted(talkReceiveGrant) }
            voiceConsentChanged()
        }
    }
    @Published private(set) var penAvailable = false
    @Published var penConsent = false {
        didSet { if !penConsent { endPen() } }
    }
    @Published private(set) var tabletDetected = false
    var surfaceAvailable: Bool { annotationAvailable || penAvailable }

    let voice: MacPushToTalk

    init(voice: MacPushToTalk? = nil) { self.voice = voice ?? MacPushToTalk() }

    private var talkSendGrant: SessionPermission?
    private var talkReceiveGrant: SessionPermission?
    private var transportSend: ((Message, ((Bool) -> Void)?) -> Void)?
    private var audioRouteAvailable = true
    private var annotationWithdrawn = false
    private var speechWithdrawn = false
    private var listeningWithdrawn = false

    private func currentlyGranted(_ grant: SessionPermission?) -> Bool {
        grant.flatMap { snapshot?.permissions.contains($0) } == true
    }

    var hostVoiceGrants: SessionPermission {
        var result: SessionPermission = []
        if speakConsent, canOfferTalkSend { result.insert(.talkToViewer) }
        if listenConsent, canOfferTalkReceive { result.insert(.talkToHost) }
        return result
    }

    private func voiceConsentChanged() {
        consentChanged?()
        configure()
    }

    var consentChanged: (() -> Void)?
    var layersChanged: (() -> Void)?
    private var send: ((Message) -> Void)?
    private weak var extensions: AppleSessionExtensions?
    private var access: CollaborationAccess?
    private var receiver: CollaborationReceiver?
    private var snapshot: SessionPermissionSnapshot?
    private var canvas: UInt32 = 0
    private var sequence: UInt64 = 0
    private var pointCount = 0
    private var lastBatch: TimeInterval?
    private(set) var declaration: VideoStreamState?
    private var generation: UInt32 = 0
    private var lastHostStream: MediaStreamID?
    private var preparedCanvas: (VideoStreamState, MediaStreamID)?
    private(set) var hostCanvasConfiguration = UUID()

    func prepareHostBinding(_ state: VideoStreamState, stream: MediaStreamID) {
        preparedCanvas = (state, stream)
    }

    func commitHostBinding(stream: MediaStreamID) -> Bool {
        guard let (state, pending) = preparedCanvas, pending == stream else { return false }
        preparedCanvas = nil
        return bindHost(state, stream: stream) != nil
    }
    private var penGrant: SessionPermission?
    private var penSequence: UInt64 = 0
    private var activePen: (revision: UInt64, point: CollaborationPoint)?
    private var penTimer: Timer?
    private var lastPenUpdate: TimeInterval?

    var canSendPen: Bool {
        penConsent && canvas != 0 && penRevision != nil
    }

    private var penRevision: UInt64? {
        guard let snapshot, let penGrant, snapshot.permissions.contains(penGrant) else { return nil }
        return snapshot.revision
    }

    func setTabletDetected(_ detected: Bool) {
        if tabletDetected != detected { tabletDetected = detected }
    }

    func beginPen(_ point: CollaborationPoint) -> Bool {
        guard canSendPen, activePen == nil, let revision = penRevision,
              lastPenUpdate.map({ SessionClock.uptime - $0 >= 0.010 }) ?? true,
              sendPen(.begin, [point], revision: revision) else { return false }
        activePen = (revision, point)
        let timer = Timer(timeInterval: 0.030, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, let pen = self.activePen else { return }
                _ = self.sendPen(.update, [pen.point], revision: pen.revision)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
        penTimer = timer
        return true
    }

    func updatePen(_ point: CollaborationPoint) {
        activePen?.point = point
    }

    func endPen() {
        penTimer?.invalidate()
        penTimer = nil
        guard let pen = activePen else { return }
        activePen = nil
        _ = sendPen(.end, [], revision: pen.revision)
    }

    private func sendPen(_ action: CollaborationUpdate.Action, _ points: [CollaborationPoint],
                         revision: UInt64) -> Bool {
        guard penSequence < .max else { return false }
        penSequence += 1
        let update = CollaborationUpdate(revision: revision, sequence: penSequence, canvas: canvas, action: action, points: points)
        guard let message = try? CollaborationPacket.surface(.pen, update).message(), let send else { return false }
        if action != .end { lastPenUpdate = SessionClock.uptime }
        send(message)
        return true
    }

    func register(in extensions: AppleSessionExtensions, viewer: Bool = false, send: @escaping (Message, ((Bool) -> Void)?) -> Void) {
        self.extensions = extensions
        self.send = { send($0, nil) }
        transportSend = send
        // The payload kinds are shared by both directions. CollaborationAccess checks direction.
        extensions.registerOutbound(.talkToHost)
        extensions.registerOutbound(.talkToViewer)
        extensions.registerLegacy(.talkControl, onEnd: { [weak self] in self?.end() }) { [weak self] in
            try self?.receive($0)
        }
        extensions.registerLegacy(.talkFrame) { [weak self] in try self?.receive($0) }

        if #available(macOS 14.4, *) {
            if viewer {
                extensions.registerOutbound(.penInput)
                extensions.registerOutbound(.independentAnnotations)
            }
            extensions.register(.participantPointer, requiring: .participantPointers, consent: {
                .init(hostAllows: true, viewerAllows: true)
            }) { [weak self] in
                try self?.receivePointer($0, viewer: viewer)
            }
            extensions.register(.annotationUpdate, requiring: .annotation, consent: {
                .init(hostAllows: true, viewerAllows: true)
            }) { [weak self] in
                try self?.receive($0)
            }
        }
    }

    func negotiated() {
        guard access == nil, let capabilities = extensions?.capabilities,
              capabilities.negotiated.contains(.sessionPermissions) else { return }
        let access = CollaborationAccess(capabilities)
        self.access = access
        receiver = CollaborationReceiver(access: access)
        annotationAvailable = access.requiredPermission(for: .annotationUpdate, sending: true) != nil
        pointersAvailable = annotationAvailable && capabilities.negotiated.contains(.participantPointers)
        penGrant = access.requiredPermission(for: .penUpdate, sending: true)
        penAvailable = penGrant != nil
        talkSendGrant = access.requiredPermission(for: .talkControl, sending: true)
        talkReceiveGrant = access.requiredPermission(for: .talkControl, sending: false)
        canOfferTalkSend = talkSendGrant != nil
        canOfferTalkReceive = talkReceiveGrant != nil
        if let transportSend, canOfferTalkSend || canOfferTalkReceive {
            voice.connect(revision: { [weak self] in
                guard let self, self.canSpeak else { return nil }
                return self.snapshot?.revision
            }, send: transportSend, onAudioLoss: { [weak self] in
                guard let self else { return }
                self.audioRouteAvailable = false
                self.configure()
                self.audioRouteAvailable = true
                self.configure()
            })
        }
        if annotationAvailable, let generation = declaration?.canvasGeneration { setCanvas(generation) }
        configure()
    }

    func updateSnapshot(_ snapshot: SessionPermissionSnapshot?) {
        func regranted(_ grant: SessionPermission?) -> Bool {
            guard let snapshot, let grant else { return false }
            return !currentlyGranted(grant) && snapshot.permissions.contains(grant)
        }
        if regranted(.annotate) { annotationWithdrawn = false }
        if regranted(talkSendGrant) { speechWithdrawn = false }
        if regranted(talkReceiveGrant) { listeningWithdrawn = false }
        if self.snapshot?.revision != snapshot?.revision { resetPointers() }
        self.snapshot = snapshot
        if let pen = activePen, penRevision != pen.revision { endPen() }
        configure()
    }

    func bindHost(_ state: VideoStreamState, stream: MediaStreamID) -> VideoStreamState? {
        if lastHostStream == stream { return declaration }
        guard generation < .max else { return nil }
        lastHostStream = stream
        generation += 1
        let bound = VideoStreamState(settings: state.settings, width: state.width, height: state.height,
                                     canvasGeneration: generation, canvasBinding: .init(stream))
        declaration = bound
        if annotationAvailable { setCanvas(generation) }
        return bound
    }

    func invalidateHostBinding() {
        hostCanvasConfiguration = UUID()
        preparedCanvas = nil
        declaration = nil
        setCanvas(0)
    }

    func setCanvas(_ canvas: UInt32) {
        guard canvas != self.canvas else { return }
        endPen()
        resetPointers()
        self.canvas = canvas
        clearLocal()
        configure()
    }

    @discardableResult
    func draw(_ points: [CollaborationPoint]) -> Bool {
        guard drawable, let snapshot, !points.isEmpty, pointCount + points.count <= 4096 else { return false }
        let now = SessionClock.uptime
        guard lastBatch.map({ now - $0 >= 0.017 }) ?? true,
              sendAnnotation(.points, points, revision: snapshot.revision) else { return false }
        lastBatch = now
        pointCount += points.count
        localLayer.append(points)
        layersChanged?()
        return true
    }

    func clear() {
        if drawable, let snapshot { _ = sendAnnotation(.clear, [], revision: snapshot.revision) }
        clearLocal()
    }

    private func clearLocal() {
        guard pointCount > 0 else { return }
        pointCount = 0
        localLayer.removeAll()
        layersChanged?()
    }

    private func sendAnnotation(_ action: CollaborationUpdate.Action, _ points: [CollaborationPoint],
                                revision: UInt64) -> Bool {
        guard sequence < .max else { return false }
        sequence += 1
        let update = CollaborationUpdate(revision: revision, sequence: sequence, canvas: canvas, action: action, points: points)
        guard let message = try? CollaborationPacket.surface(.annotation, update).message() else { return false }
        send?(message)
        return send != nil
    }

    private func configure() {
        let annotationAllowed = annotationConsent && !annotationWithdrawn
        var grants: SessionPermission = annotationAllowed ? [.view, .annotate] : [.view]
        if listenConsent, audioRouteAvailable, !listeningWithdrawn, let talkReceiveGrant {
            grants.formUnion(talkReceiveGrant)
        }
        let maySpeak = speakConsent && !speechWithdrawn && currentlyGranted(talkSendGrant)
        if canSpeak != maySpeak { canSpeak = maySpeak }
        voice.synchronize()
        let allowed = canvas != 0 && annotationAvailable && annotationAllowed
            && snapshot?.permissions.contains([.view, .annotate]) == true
        if drawable != allowed { drawable = allowed }
        if !allowed {
            clearLocal()
            resetPointers()
        }
        let effects = receiver?.configure(snapshot: snapshot, local: grants, canvas: canvas) ?? []
        apply(effects)
    }

    private func expire() {
        let effects = receiver?.expire(now: UInt64(SessionClock.uptime * 1000)) ?? []
        apply(effects)
    }

    private func receive(_ message: Message) throws {
        expire()
        let effects = try receiver?.receive(message, now: UInt64(SessionClock.uptime * 1000)) ?? []
        apply(effects)
    }

    private func apply(_ effects: [CollaborationEffect]) {
        for effect in effects {
            switch effect {
            case .draw(let points): remoteLayer.append(points)
            case .clear: remoteLayer.removeAll()
            case .startTalk, .play, .stopTalk:
                voice.receive(effect, expire: { [weak self] in self?.expire() })
                continue
            case .contacts: continue
            }
            layersChanged?()
        }
    }

    private func end() {
        updateSnapshot(nil)
        invalidateHostBinding()
        voice.disconnect()
        send = nil
        transportSend = nil
        receiver = nil
        canOfferTalkSend = false
        canOfferTalkReceive = false
        annotationAvailable = false
        drawingEnabled = false
        pointersAvailable = false
        penAvailable = false
        tabletDetected = false
    }
}

func participantColor(_ id: UUID) -> NSColor {
    let colors: [NSColor] = [.systemCyan, .systemYellow, .systemPink, .systemGreen, .systemOrange, .systemPurple]
    return colors[Int(id.uuid.0) % colors.count]
}

func annotationPath(_ batches: [[CollaborationPoint]], in bounds: CGRect, flipped: Bool) -> CGPath {
    let path = CGMutablePath()
    for batch in batches {
        let points = batch.map {
            CGPoint(x: bounds.minX + bounds.width * CGFloat($0.x) / 10000,
                    y: bounds.minY + bounds.height * (flipped ? CGFloat($0.y) : CGFloat(10000 - $0.y)) / 10000)
        }
        guard let first = points.first else { continue }
        path.move(to: first)
        if points.count == 1 {
            path.addLine(to: CGPoint(x: first.x + 0.25, y: first.y))
        } else {
            for point in points.dropFirst() { path.addLine(to: point) }
        }
    }
    return path
}

struct MacAnnotationControls: View {
    @ObservedObject var collaboration: MacCollaboration
    let drawingChanged: (Bool) -> Void

    var body: some View {
        if collaboration.annotationAvailable {
            Toggle("同意本次会话标注", isOn: $collaboration.annotationConsent)
            Toggle("在画面上标注", isOn: Binding(get: { collaboration.drawingEnabled && !collaboration.pointerMode }, set: { enabled in
                collaboration.pointerMode = false
                drawingChanged(enabled)
            }))
            .disabled(!collaboration.drawable && !collaboration.drawingEnabled)
            if collaboration.drawable {
                if collaboration.pointersAvailable {
                    Toggle("使用参与者指针", isOn: Binding(get: {
                        collaboration.pointerMode && collaboration.drawingEnabled
                    }, set: { enabled in
                        collaboration.pointerMode = enabled
                        drawingChanged(enabled)
                    }))
                    if collaboration.pointerMode {
                        TextField("指针字幕", text: $collaboration.pointerCaption)
                    }
                }
                Button("清除我的标注", action: collaboration.clear)
            }
        }
    }
}

func normalizedAnnotationPoint(_ location: CGPoint, in rect: CGRect, flipped: Bool) -> CollaborationPoint? {
    guard rect.width > 0, rect.height > 0, rect.contains(location) else { return nil }
    let x = (location.x - rect.minX) / rect.width
    let y = (location.y - rect.minY) / rect.height
    return .init(id: 0, x: UInt16((x * 10000).rounded()),
                 y: UInt16(((flipped ? y : 1 - y) * 10000).rounded()))
}

struct MacPenControls: View {
    @ObservedObject var collaboration: MacCollaboration

    var body: some View {
        if collaboration.penAvailable {
            Toggle("转发数位笔", isOn: $collaboration.penConsent)
            if collaboration.penConsent {
                Text(collaboration.tabletDetected ? "已检测到数位笔" : "等待数位笔进入感应范围")
                    .foregroundStyle(.secondary)
            }
        }
    }
}
