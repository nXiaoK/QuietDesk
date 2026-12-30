#if os(iOS)
import QuietDeskCore
import UIKit

@MainActor
final class MobileCollaborationSurface: UIView, UIPencilInteractionDelegate {
    private let collaboration: MobileCollaboration
    private let map: (CGPoint, Bool) -> (Double, Double)?
    private var mode: MobileCollaboration.Mode = .mouse
    private var canvas: UInt32 = 0
    private var revision: UInt64?
    private var contacts: [UITouch: CollaborationPoint] = [:]
    private var nextID: UInt8 = 0
    private var boundaries: [[CollaborationPoint]] = []
    private var annotationTouch: UITouch?
    private var ink: [CollaborationPoint] = []
    private var inkContinues = false
    private var ticker: Timer?
    private var lastContactAt: TimeInterval = 0

    init(collaboration: MobileCollaboration, map: @escaping (CGPoint, Bool) -> (Double, Double)?) {
        self.collaboration = collaboration
        self.map = map
        super.init(frame: .zero)
        isMultipleTouchEnabled = true
        isHidden = true
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func sync(blocked: Bool) {
        let next = collaboration.mode
        if blocked || canvas != collaboration.canvas || revision != collaboration.revision ||
            mode != next || !collaboration.marksEnabled {
            if !contacts.isEmpty || !boundaries.isEmpty || !ink.isEmpty { cancelContacts() }
        }
        canvas = collaboration.canvas
        revision = collaboration.revision
        mode = next
        isHidden = blocked || next == .mouse
    }

    func cancelContacts() {
        contacts.removeAll()
        boundaries.removeAll()
        annotationTouch = nil
        ink.removeAll()
        inkContinues = false
        nextID = 0
        stopTicker()
        collaboration.releaseContact()
    }

    func pencilInteractionDidTap(_ interaction: UIPencilInteraction) {
        guard UIPencilInteraction.preferredTapAction != .ignore else { return }
        collaboration.toggleMarker()
        cancelContacts()
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent?) {
        if mode == .annotation {
            guard annotationTouch == nil, ink.isEmpty, collaboration.canAddInk, collaboration.marksEnabled,
                  let touch = touches.first(where: { $0.type == .pencil || $0.type == .direct }),
                  let point = sample(touch, id: 0, clamp: false) else { return }
            annotationTouch = touch
            ink = [point]
            inkContinues = false
        } else {
            let oldCount = contacts.count
            for touch in touches {
                guard (mode == .pen && touch.type == .pencil && contacts.isEmpty) ||
                        (mode == .touch && touch.type == .direct && nextID < 10),
                      let point = sample(touch, id: mode == .pen ? 0 : nextID, clamp: false) else { continue }
                contacts[touch] = point
                nextID += 1
            }
            guard oldCount != contacts.count else { return }
            enqueueBoundary()
        }
        startTicker()
        flush()
    }

    override func touchesMoved(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = annotationTouch, touches.contains(touch) {
            for sampleTouch in event?.coalescedTouches(for: touch) ?? [touch] {
                appendInk(sampleTouch)
            }
        }
        for touch in touches {
            if let old = contacts[touch] { contacts[touch] = sample(touch, id: old.id, clamp: true) }
        }
        flush()
    }

    override func touchesEstimatedPropertiesUpdated(_ touches: Set<UITouch>) {
        guard mode == .pen else { return }
        for touch in touches where contacts[touch] != nil {
            contacts[touch] = sample(touch, id: 0, clamp: true)
        }
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent?) {
        if let touch = annotationTouch, touches.contains(touch) {
            appendInk(touch)
            annotationTouch = nil
        }
        let oldCount = contacts.count
        for touch in touches { contacts.removeValue(forKey: touch) }
        if oldCount != contacts.count {
            if contacts.isEmpty { nextID = 0 }
            enqueueBoundary()
        }
        flush()
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent?) {
        cancelContacts()
    }

    private func sample(_ touch: UITouch, id: UInt8, clamp: Bool) -> CollaborationPoint? {
        guard let xy = map(touch.preciseLocation(in: self), clamp) else { return nil }
        return .mobileContact(id: id, normalized: xy, pencil: mode == .pen ? touch : nil, in: self)
    }

    private func appendInk(_ touch: UITouch) {
        guard let point = sample(touch, id: 0, clamp: true), point != ink.last else { return }
        if ink.count == 32 { ink.remove(at: 1) }
        ink.append(point)
    }

    private func enqueueBoundary() {
        if boundaries.count == 20 { cancelContacts(); return }
        boundaries.append(snapshot())
    }

    private func snapshot() -> [CollaborationPoint] {
        contacts.values.sorted { $0.id < $1.id }
    }

    private func startTicker() {
        guard ticker == nil else { return }
        let timer = Timer(timeInterval: 0.02, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.flush() }
        }
        RunLoop.main.add(timer, forMode: .common)
        ticker = timer
    }

    private func stopTicker() {
        ticker?.invalidate()
        ticker = nil
    }

    private func flush() {
        guard revision == collaboration.revision, canvas == collaboration.canvas, mode == collaboration.mode else {
            cancelContacts()
            return
        }
        if mode == .annotation {
            guard collaboration.canAddInk, collaboration.marksEnabled else { cancelContacts(); return }
            if !ink.isEmpty, (!inkContinues || ink.count > 1), collaboration.mark(ink) {
                inkContinues = annotationTouch != nil
                ink = inkContinues ? Array(ink.suffix(1)) : []
            }
            if annotationTouch == nil && ink.count <= 1 && inkContinues { ink.removeAll() }
            if annotationTouch == nil && ink.isEmpty { stopTicker() }
            return
        }
        guard let surface = mode.surface else { return }
        let now = CACurrentMediaTime()
        if boundaries.first?.isEmpty == true || now - lastContactAt >= 0.009 {
            if now - lastContactAt >= 0.25 { collaboration.releaseContact() }
            let points = boundaries.isEmpty ? snapshot() : boundaries.removeFirst()
            collaboration.contacts(surface, points: points)
            if !points.isEmpty { lastContactAt = now }
        }
        if boundaries.isEmpty && contacts.isEmpty { stopTicker() }
    }
}
#endif
