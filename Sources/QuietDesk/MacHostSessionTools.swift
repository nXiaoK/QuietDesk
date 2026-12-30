import Foundation
import QuietDeskCore

@MainActor
final class MacHostSessionTools: ObservableObject {
    @Published private(set) var mayAllowScreenshot = false
    @Published private(set) var screenshotAllowed = false
    private var basePermissions: SessionPermission = []

    @Published private(set) var hasChat = false
    @Published private(set) var localChatConsent = false
    @Published private(set) var peerChatConsent = false
    @Published private(set) var transcript: [ViewerSessionTools.ChatLine] = []

    enum RecordingNotice: Equatable {
        case requested(RecordingTicket)
        case authorized
    }

    private(set) var recordingNotice: RecordingNotice?
    var onRecordingNotice: ((RecordingNotice?) -> Void)?
    private var recording: RecordingConsent?
    private var recordingPermission: SessionPermissionTicket?
    private var recordingTimeout: Task<Void, Never>?
    private static let recordingGrants: SessionPermission = [.view, .recording]

    var onSnapshot: ((SessionPermissionSnapshot) -> Void)?
    let gate: SessionPermissionGate
    private weak var extensions: AppleSessionExtensions?
    private var send: ((Message) -> Void)?
    private var chat: SessionChat?
    private var summary: SessionSystemSummary?
    private let readSummary: () -> SessionSystemSummary

    init(binding: SessionPermissionBinding, readSummary: @escaping () -> SessionSystemSummary = {
        let info = ProcessInfo.processInfo
        #if arch(arm64)
        let architecture = "arm64"
        #else
        let architecture = "x86_64"
        #endif
        return SessionSystemSummary(osVersion: info.operatingSystemVersionString, architecture: architecture,
                                    logicalProcessors: UInt32(clamping: info.processorCount),
                                    memoryMiB: UInt32(clamping: info.physicalMemory / 1_048_576))
    }) {
        gate = SessionPermissionGate(binding: binding, permissions: [])
        self.readSummary = readSummary
    }

    func register(in extensions: AppleSessionExtensions, send: @escaping (Message) -> Void) {
        self.extensions = extensions
        self.send = send
        extensions.registerOutbound(.sessionPermissions)
        extensions.register(.sessionChat, requiring: .textChat, consent: Self.negotiatedConsent,
                            onEnd: { [weak self] in self?.end() }) { [weak self] message in
            try self?.receiveChat(message)
        }
        extensions.register(.sessionSystemSummaryRequest, requiring: .systemSummary,
                            consent: Self.negotiatedConsent) { [weak self] message in
            try self?.replyToSummary(message)
        }
        for kind in [MessageKind.recordingRequest, .recordingStop] {
            extensions.register(kind, requiring: .recordingConsent, consent: Self.negotiatedConsent) { [weak self] message in
                try self?.receiveRecording(message)
            }
        }
    }

    func negotiated() throws {
        guard let capabilities = extensions?.capabilities else { return }
        chat = SessionChat(sessionID: gate.binding.sessionID, capabilities: capabilities)
        hasChat = chat != nil
        recording = RecordingConsent(sessionID: gate.binding.sessionID, role: .host, capabilities: capabilities)
        try sendSnapshot()
    }

    func setScreenshotAllowed(_ allowed: Bool) {
        guard mayAllowScreenshot else { return }
        screenshotAllowed = allowed
        setPermissions(basePermissions)
    }

    func setPermissions(_ permissions: SessionPermission, screenshotEligible: Bool? = nil) {
        if let screenshotEligible {
            mayAllowScreenshot = screenshotEligible
            if !screenshotEligible { screenshotAllowed = false }
        }
        basePermissions = permissions
        var permissions = permissions
        if screenshotAllowed && permissions.contains(.view) { permissions.insert(.screenshot) }
        let previous = gate.snapshot.revision
        let removed = gate.replace(permissions)
        guard gate.snapshot.revision != previous else { return }
        if removed.contains(.chat) { withdrawChat() }
        if !removed.intersection(Self.recordingGrants).isEmpty { stopRecording() }
        try? sendSnapshot()
    }

    func setChatConsent(_ allows: Bool) throws {
        guard gate.snapshot.permissions.contains(.chat), let packet = try chat?.setConsent(allows) else { return }
        localChatConsent = allows
        if !allows { transcript.removeAll() }
        send?(packet)
    }

    func sendChat(_ text: String) throws {
        guard gate.snapshot.permissions.contains(.chat), let packet = try chat?.send(text) else {
            throw DeskError.invalid("请确认双方已同意聊天，稍后重试")
        }
        send?(packet)
        appendChat(text, incoming: false)
    }

    private func receiveChat(_ message: Message) throws {
        switch try chat?.receive(message) {
        case .peerConsent(let allows):
            peerChatConsent = allows
        case .text(let text):
            if gate.snapshot.permissions.contains(.chat) { appendChat(text, incoming: true) }
        case nil:
            break
        }
    }

    private func appendChat(_ text: String, incoming: Bool) {
        transcript.append(.init(text: text, incoming: incoming))
        if transcript.count > 100 { transcript.removeFirst() }
    }

    private func withdrawChat() {
        if localChatConsent, let packet = try? chat?.setConsent(false) { send?(packet) }
        chat?.resetConsent()
        localChatConsent = false
        peerChatConsent = false
        transcript.removeAll()
    }

    private func replyToSummary(_ message: Message) throws {
        guard let capabilities = extensions?.capabilities else { return }
        let request = try SessionSystemSummaryRequest.receive(message, sessionID: gate.binding.sessionID, using: capabilities)
        guard let ticket = gate.authorize(.systemSummary, for: gate.binding) else {
            send?(try request.reply(.failed(.denied)))
            return
        }
        let value = summary ?? readSummary()
        summary = value
        try gate.perform(ticket, requiring: .systemSummary) {
            send?(try request.reply(.available(value)))
        }
    }

    func decideRecording(_ ticket: RecordingTicket, allow: Bool) throws {
        guard recordingNotice == .requested(ticket) else { return }
        var decision: Message?
        if allow, let permission = recordingPermission {
            try gate.perform(permission, requiring: Self.recordingGrants) {
                decision = try recording?.decide(ticket, allow: true)
                if let decision { send?(decision) }
            }
        }
        if decision != nil {
            recordingTimeout?.cancel()
            recordingTimeout = nil
            presentRecording(.authorized)
        } else {
            if let reply = try recording?.decide(ticket, allow: false) { send?(reply) }
            stopRecording()
        }
    }

    func stopRecording() {
        if let stop = try? recording?.stop() { send?(stop) }
        clearRecordingNotice()
    }

    private func receiveRecording(_ message: Message) throws {
        switch try recording?.receive(message) {
        case .requested(let ticket, let remoteAudio):
            guard !remoteAudio, let grant = gate.authorize(Self.recordingGrants, for: gate.binding) else {
                if let reply = try recording?.decide(ticket, allow: false) { send?(reply) }
                return
            }
            recordingPermission = grant
            presentRecording(.requested(ticket))
            guard recordingNotice == .requested(ticket) else { return }
            recordingTimeout = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(30)) } catch { return }
                guard let self, let stop = try? self.recording?.expire() else { return }
                self.send?(stop)
                self.clearRecordingNotice()
            }
        case .stopped:
            clearRecordingNotice()
        case .decided, nil:
            break
        }
    }

    private func presentRecording(_ notice: RecordingNotice) {
        recordingNotice = notice
        onRecordingNotice?(notice)
    }

    private func clearRecordingNotice() {
        recordingPermission = nil
        recordingTimeout?.cancel()
        recordingTimeout = nil
        if recordingNotice != nil {
            recordingNotice = nil
            onRecordingNotice?(nil)
        }
    }

    private func sendSnapshot() throws {
        onSnapshot?(gate.snapshot)
        guard let capabilities = extensions?.capabilities,
              let packet = try gate.snapshot.message(using: capabilities) else { return }
        send?(packet)
    }

    private func end() {
        gate.end()
        mayAllowScreenshot = false
        screenshotAllowed = false
        send = nil
        stopRecording()
        recording = nil
        onRecordingNotice = nil
        withdrawChat()
        chat = nil
        hasChat = false
        summary = nil
    }

    static func negotiatedConsent() -> AppleSessionExtensions.Consent {
        .init(hostAllows: true, viewerAllows: true)
    }
}
