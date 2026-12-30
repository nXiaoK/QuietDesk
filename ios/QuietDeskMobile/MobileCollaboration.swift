import Combine
import QuartzCore
import QuietDeskCore

@MainActor
final class MobileCollaboration: ObservableObject {
    enum Mode: String, CaseIterable {
        case mouse = "鼠标", touch = "原生触控", pen = "原生笔", annotation = "标注"

        var surface: CollaborationSurface? {
            switch self {
            case .mouse: nil
            case .touch: .touch
            case .pen: .pen
            case .annotation: .annotation
            }
        }
    }

    static let outboundSurfaceCapabilities: Set<SessionCapability> = [.penInput, .touchInput, .independentAnnotations]

    @Published private(set) var mode: Mode = .mouse
    @Published private(set) var canvas: UInt32 = 0
    @Published private(set) var localInk: [[CollaborationPoint]] = [] { didSet { inkVersion &+= 1 } }
    @Published private(set) var remoteInk: [[CollaborationPoint]] = [] { didSet { inkVersion &+= 1 } }
    @Published private(set) var marksEnabled = true
    private(set) var inkVersion: UInt64 = 0

    var revision: UInt64? { snapshot?.revision }

    var onAudioEffect: ((CollaborationEffect) -> Void)?

    private var access: CollaborationAccess?
    private var receiver: CollaborationReceiver?
    private var snapshot: SessionPermissionSnapshot?
    private var local: SessionPermission = []
    private var sequence: [CollaborationSurface: UInt64] = [:]
    private var activeContact: CollaborationSurface?
    private var sentPoints = 0
    private var lastInk: TimeInterval?
    private var send: ((Message) -> Void)?

    func connect(_ capabilities: SessionCapabilities, send: @escaping (Message) -> Void) {
        let access = CollaborationAccess(capabilities)
        self.access = access
        receiver = CollaborationReceiver(access: access)
        self.send = send
    }

    func configure(snapshot: SessionPermissionSnapshot?, available: SessionPermission, canvas: UInt32) {
        if self.canvas != canvas || self.snapshot?.revision != snapshot?.revision ||
            !available.isSuperset(of: local.intersection([.view, .input, .pen, .touch])) {
            releaseContact()
        }
        let changedCanvas = self.canvas != canvas
        self.snapshot = snapshot
        self.local = available
        if changedCanvas { self.canvas = canvas }
        if changedCanvas || !allows(.annotation) {
            if !localInk.isEmpty { localInk.removeAll() }
            sentPoints = 0
            lastInk = nil
        }
        if !allows(mode) { select(.mouse) }
        apply(receiver?.configure(snapshot: snapshot, local: available, canvas: canvas) ?? [])
    }

    func allows(_ mode: Mode) -> Bool {
        switch mode {
        case .mouse: true
        case .annotation: canvas > 0 && permits(.annotationUpdate)
        case .pen: canvas > 0 && permits(.penUpdate)
        case .touch: canvas > 0 && permits(.touchUpdate)
        }
    }

    func supportsReceivingTalk() -> Bool {
        access?.requiredPermission(for: .talkControl, sending: false) != nil
    }

    func outboundTalkRevision() -> UInt64? {
        permits(.talkControl) ? revision : nil
    }

    private func permits(_ kind: MessageKind) -> Bool {
        guard let permission = access?.requiredPermission(for: kind, sending: true) else { return false }
        return local.contains(permission) && snapshot?.permissions.contains(permission) == true
    }

    func select(_ next: Mode) {
        guard next != mode, allows(next) else { return }
        releaseContact()
        marksEnabled = true
        mode = next
    }

    func toggleMarker() {
        guard mode == .annotation else { return }
        marksEnabled.toggle()
    }

    func receive(_ message: Message) throws {
        let now = UInt64(CACurrentMediaTime() * 1_000)
        expire(now: now)
        apply(try receiver?.receive(message, now: now) ?? [])
    }

    func expire(now: UInt64 = UInt64(CACurrentMediaTime() * 1_000)) {
        apply(receiver?.expire(now: now) ?? [])
    }

    private func apply(_ effects: [CollaborationEffect]) {
        for effect in effects {
            switch effect {
            case .draw(let points): remoteInk.append(points)
            case .clear: remoteInk.removeAll()
            case .startTalk, .play, .stopTalk: onAudioEffect?(effect)
            case .contacts: break
            }
        }
    }

    var canAddInk: Bool { sentPoints < 4096 }

    func mark(_ points: [CollaborationPoint]) -> Bool {
        let now = CACurrentMediaTime()
        let points = Array(points.prefix(4096 - sentPoints))
        guard !points.isEmpty, marksEnabled,
              lastInk.map({ now - $0 >= 0.016 }) ?? true,
              emit(.annotation, action: .points, points: points) else { return false }
        sentPoints += points.count
        lastInk = now
        localInk.append(points)
        return true
    }

    func clearInk() {
        guard emit(.annotation, action: .clear, points: []) else { return }
        sentPoints = 0
        localInk.removeAll()
    }

    func contacts(_ surface: CollaborationSurface, points: [CollaborationPoint]) {
        if points.isEmpty {
            releaseContact()
        } else if emit(surface, action: activeContact == surface ? .update : .begin, points: points) {
            activeContact = surface
        }
    }

    func releaseContact() {
        guard let activeContact else { return }
        self.activeContact = nil
        _ = emit(activeContact, action: .end, points: [])
    }

    private func emit(_ surface: CollaborationSurface, action: CollaborationUpdate.Action,
                      points: [CollaborationPoint]) -> Bool {
        guard allows(modeForSurface(surface)), let send, let snapshot else { return false }
        let previous = sequence[surface, default: 0]
        guard previous < UInt64.max,
              let message = try? CollaborationPacket.surface(surface, .init(revision: snapshot.revision,
                  sequence: previous + 1, canvas: canvas, action: action, points: points)).message()
        else { return false }
        sequence[surface] = previous + 1
        send(message)
        return true
    }

    private func modeForSurface(_ surface: CollaborationSurface) -> Mode {
        switch surface {
        case .annotation: .annotation
        case .pen: .pen
        case .touch: .touch
        }
    }

    func disconnect() {
        configure(snapshot: nil, available: [], canvas: 0)
        receiver = nil
        access = nil
        sequence.removeAll()
        send = nil
    }
}
