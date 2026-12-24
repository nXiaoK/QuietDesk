import CoreMedia
import CoreVideo
import CryptoKit
import Darwin
import Foundation
import Network
import VideoToolbox
import QuietDeskCore

struct MobileCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

func require(_ condition: @autoclosure () throws -> Bool, _ message: @autoclosure () -> String) throws {
    guard try condition() else { throw MobileCheckFailure(message()) }
}

final class SharedBox<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: Value
    init(_ value: Value) { self.value = value }
    func get() -> Value { lock.withLock { value } }
    func update<R>(_ body: (inout Value) throws -> R) rethrows -> R { try lock.withLock { try body(&value) } }
}

private func waitUntil(_ label: String, seconds: Double = 12, _ condition: () -> Bool) throws {
    let deadline = Date().addingTimeInterval(seconds)
    while !condition() {
        guard Date() < deadline else { throw MobileCheckFailure("Timed out waiting for \(label)") }
        if Thread.isMainThread {
            _ = RunLoop.current.run(mode: .default, before: Date().addingTimeInterval(0.005))
        } else {
            usleep(5_000)
        }
    }
}

private func encodeSyntheticFrames(width: Int = 320, height: Int = 240, count: Int = 12) throws -> [VideoPacket] {
    let settings = StreamSettings(longestEdge: 1280, framesPerSecond: 30, megabits: 5)
    let encoder = try VideoEncoder(width: width, height: height, settings: settings, codec: .h264)
    defer { encoder.stop() }
    let out = SharedBox<[VideoPacket]>([])
    encoder.onOutput = { result in
        if case .success(let packet) = result { out.update { $0.append(packet) } }
    }

    for index in 0..<count {
        var buffer: CVPixelBuffer?
        let status = CVPixelBufferCreate(
            kCFAllocatorDefault,
            width,
            height,
            kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary,
            &buffer
        )
        guard status == kCVReturnSuccess, let pixelBuffer = buffer else {
            throw MobileCheckFailure("Failed to allocate synthetic CVPixelBuffer")
        }
        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        if let base = CVPixelBufferGetBaseAddress(pixelBuffer) {
            let bytesPerRow = CVPixelBufferGetBytesPerRow(pixelBuffer)
            memset(base, Int32((index * 23) & 0xFF), bytesPerRow * height)
        }
        CVPixelBufferUnlockBaseAddress(pixelBuffer, [])
        let pts = CMTime(value: Int64(index), timescale: 30)
        try encoder.encode(pixelBuffer, time: pts, sequence: UInt32(index + 1), forceKeyFrame: index == 0)
    }
    try waitUntil("synthetic H.264 frames encode") { out.get().count == count }
    return out.get()
}

private func encodeSyntheticOpusPayloads(count: Int = 12) throws -> (magicCookie: Data?, payloads: [Data]) {
    let encoder = try OpusAudioEncoder()
    let framesPerChunk = RemoteAudioControl.framesPerPacket
    var payloads: [Data] = []
    var frameCursor = 0
    for _ in 0..<count {
        var chunk = [Float]()
        chunk.reserveCapacity(framesPerChunk * 2)
        for _ in 0..<framesPerChunk {
            let phase = Float(frameCursor) * 2.0 * .pi * 440.0 / Float(RemoteAudioControl.sampleRate)
            let s = sin(phase) * 0.35
            chunk.append(s)
            chunk.append(-s)
            frameCursor += 1
        }
        payloads.append(contentsOf: try encoder.encode(interleavedStereoSamples: chunk))
    }
    try require(payloads.count >= count, "Expected \(count) Opus payloads, got \(payloads.count)")
    return (encoder.magicCookie, payloads)
}

@MainActor
final class MacToolsLoopback {
    let extensions = AppleSessionExtensions()
    var holdOffer = false
    var heldOffer: Message?
    var initialPermissions: SessionPermission = [.view, .input, .chat, .systemSummary, .recording]
    let tools = MacHostSessionTools(binding: .init(actorID: "fixture-mobile", targetID: "fixture-mac")) {
        .init(osVersion: "Synthetic Mac", logicalProcessors: 4)
    }

    // Only the remote-app fixture opts into these virtual windows. No capture or host input is used.
    var offersApplications = false
    private var applicationOnly = false
    private(set) var desktopRequests = 0
    let sampleApp = RemoteApplication(name: "Synthetic editor", key: String(repeating: "1", count: 32),
                                      windows: [.init(title: "Fixture A"), .init(title: "Fixture B")])
    var selectedApplication: RemoteApplicationSelection?
    private var canvas: UInt32 = 0
    private var publishesCanvas = false

    func registerApplications(peer: Peer, host: SyntheticMacHost) {
        guard offersApplications else { return }
        applicationOnly = host.state.get().applicationOnly
        if applicationOnly { extensions.registerOutbound(.applicationOnly) }
        extensions.register(.remoteApplication, requiring: .remoteApplication, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }) { [weak self, weak peer, weak host] message in
            guard let self, let peer, let host else { return }
            let request = try RemoteApplicationRequest.read(message.payload)
            switch request.operation {
            case .list:
                peer.send(try RemoteApplicationResponse.catalog([self.sampleApp], id: request.id).message())
            case .dismiss: break
            case .select, .desktop:
                if request.operation == .desktop {
                    self.desktopRequests += 1
                    guard !self.applicationOnly else { throw MobileCheckFailure("Unexpected desktop request") }
                }
                try require(request.operation == .desktop || request.activate == true, "Controller lost the activation flag")
                let window = self.sampleApp.windows.first { $0.id == request.windowID }
                if request.operation == .select && (self.sampleApp.id != request.applicationID ||
                    (request.windowID != nil && window == nil)) {
                    peer.send(try RemoteApplicationResponse.failure("Unknown window", id: request.id).message())
                    return
                }
                let scope: RemoteApplicationSelection? = request.operation == .desktop ? nil :
                    .init(name: self.sampleApp.name, windowTitle: window?.title, focused: true)
                let ack = try RemoteApplicationResponse.state(scope, id: request.id).message()
                let state = host.state.get()
                let display = try DisplayControl.state(displays: host.displays, selectedDisplayID: state.selectedDisplayID,
                                                       videoState: state.applied).message()
                guard let media = state.media else { throw MobileCheckFailure("Missing application media") }
                media.suspendForConfiguration { [weak media, weak peer, weak self] in
                    DispatchQueue.main.async {
                        guard let self, let peer, let media else { return }
                        self.publishesCanvas = true
                        self.selectedApplication = scope
                        peer.send(ack)
                        peer.send(display)
                        if state.applicationOnly && !state.applicationSelected {
                            host.state.update { $0.applicationSelected = true; $0.streaming = true }
                            media.applicationSelected()
                        } else {
                            media.resumeAfterConfiguration()
                        }
                    }
                }
            }
        }
    }

    func commit(_ stream: MediaStreamID, host: SyntheticMacHost, peer: Peer) {
        guard publishesCanvas else { return }
        canvas &+= 1
        let state = host.state.get()
        let bound = VideoStreamState(settings: state.applied.settings, width: state.applied.width, height: state.applied.height,
                                     canvasGeneration: canvas, canvasBinding: CursorStreamBinding(stream))
        if let message = try? DisplayControl.state(displays: host.displays, selectedDisplayID: state.selectedDisplayID,
                                                  videoState: bound).message() {
            peer.send(message)
        }
    }

    func begin(peer: Peer) {
        tools.register(in: extensions) { [weak peer] in peer?.send($0) }
        tools.setPermissions(applicationOnly ? [.view, .input] : initialPermissions)
        extensions.beginHost(advertised: true, limitingTo: applicationOnly ? SessionCapabilities.applicationOnlySet : nil)
    }

    func receive(_ message: Message, peer: Peer) throws {
        if holdOffer, message.kind == .capabilityOffer {
            heldOffer = message
            return
        }
        _ = try extensions.receive(message, reply: { peer.send($0) })
        if message.kind == .capabilityOffer { try tools.negotiated() }
    }
}

/// Real `QuietDeskCore` host listener speaking TLS 1.2 PSK + ALPN + `MediaSession.host` over loopback.
final class SyntheticMacHost {
    struct State {
        var accepted: [Peer] = []
        var peer: Peer?
        var media: MediaSession?
        var clipboard: MobileClipboardCoordinator?
        var relayRegistration: RelayHostRegistration?
        var applied: VideoStreamState
        var selectedDisplayID: UInt32 = 1
        var applicationOnly = false
        var requestedApplicationOnly = false
        var applicationSelected = false
        var audioEnabled: Bool = false
        var audioRedundant: Bool = false
        var audioTick: UInt64 = 0
        var audioSeq: UInt64 = 0
        var audioPayloads: [Data] = []
        var effects = SessionEffectsState()
        var unlockPasswords: [String] = []
        var desktopActions: [RemoteDesktopAction] = []
        var receivedClipboardTexts: [String] = []
        var streaming = false
        var prepared = false
        var paused = false
        var pauseRequests: [SessionPauseRequest] = []
        var holdPauseResult = false
        var advertisePause = true
        var holdVideo = false
        var nextIndex = 0
        var sequence: UInt32 = 0
        var waiting: Set<UInt32> = []
        var receiverLimit: Int?
        var commits: Int = 0
        var activeStreamID: MediaStreamID?
        var releaseInputCount: Int = 0
        var receivedDeviceID: UUID?
        var receivedInputs: [RemoteInput] = []
        var receivedTypeTexts: [(text: String, submitReturn: Bool)] = []
        var holdTyping = false
        var typingRequests: [UUID] = []
        var typingEpochs: [UUID] = []
        var typingCancellations: [UUID] = []
        var advertiseTyping = true
        var failures: [String] = []
    }

    let port: UInt16
    let hostDeviceID: UUID
    let key: PairingKey
    let packets: [VideoPacket]
    let displays: [RemoteDisplayInfo]
    let state: SharedBox<State>
    let allowedMappingTargets = SharedBox<Set<PortMappingTarget>?> (nil)
    let accountCredentials = SharedBox<[UUID: PairingKey]>([:])
    let unattendedPIN = SharedBox<String?>(nil)
    let advertisedDeviceID = SharedBox<UUID?>(nil)
    private let idAdmission: MobileIDHostAdmission?
    private let accountBridge: (any AccountKernelBridge)?
    private var portMappingHost: PortMappingHost!
    private let listener: NWListener
    private var timer: DispatchSourceTimer?
    private let tempClipboardDir: URL
    private let macTools: MacToolsLoopback?
    private let forceApplicationOnly: Bool

    init(key: PairingKey, packets: [VideoPacket], preferredPort: UInt16? = nil, hostDeviceID: UUID = UUID(),
         width: Int = 320, height: Int = 240, localHost: NWEndpoint.Host = "127.0.0.1",
         accountBridge: (any AccountKernelBridge)? = nil, idAdmission: MobileIDHostAdmission? = nil,
         macTools: MacToolsLoopback? = nil, forceApplicationOnly: Bool = false) throws {
        self.forceApplicationOnly = forceApplicationOnly
        self.macTools = macTools
        self.key = key
        self.packets = packets
        self.hostDeviceID = hostDeviceID
        self.accountBridge = accountBridge
        self.idAdmission = idAdmission
        self.displays = [
            RemoteDisplayInfo(id: 1, name: "内建视网膜显示器", width: width, height: height, isMain: true),
            RemoteDisplayInfo(id: 2, name: "Studio Display", width: 640, height: 480, isMain: false)
        ]
        self.tempClipboardDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("quietdesk-host-clip-\(UUID().uuidString)", isDirectory: true)
        let initialSettings = StreamSettings(longestEdge: 1920, framesPerSecond: 30, megabits: 8)
        self.state = SharedBox(State(applied: VideoStreamState(settings: initialSettings, width: width, height: height)))

        let params: NWParameters
        if accountBridge != nil {
            let credentials = accountCredentials
            params = try ConnectionApproval.serverParameters(legacyKey: key, lookup: { credentials.get()[$0] })
        } else {
            params = try MediaSecureTransport.tlsParameters(key: key, roles: MediaChannelRole.desktopRoles)
        }
        params.allowLocalEndpointReuse = true
        let endpointPort = preferredPort.flatMap { NWEndpoint.Port(rawValue: $0) } ?? .any
        params.requiredLocalEndpoint = .hostPort(host: localHost, port: endpointPort)
        listener = try NWListener(using: params)
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        var handler: ((NWConnection) -> Void)?
        listener.newConnectionHandler = { handler?($0) }
        listener.start(queue: DispatchQueue(label: "mobile.interop.listener"))
        guard ready.wait(timeout: .now() + 10) == .success, let boundPort = listener.port?.rawValue else {
            throw MobileCheckFailure("SyntheticMacHost listener failed to bind")
        }
        self.port = boundPort
        let allowedBox = self.allowedMappingTargets
        self.portMappingHost = PortMappingHost { target, _, reply in
            if let whitelist = allowedBox.get() {
                reply(whitelist.contains(target))
            } else {
                reply(true)
            }
        }
        handler = { [weak self] conn in self?.accept(conn) }
    }

    func stageClipboardText(_ text: String) {
        state.get().clipboard?.pushText(text)
    }

    func sendFiles(_ urls: [URL]) {
        state.get().clipboard?.sendFiles(urls)
    }

    func attachRelayRegistration(_ registration: RelayHostRegistration) {
        state.update { $0.relayRegistration = registration }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        listener.cancel()
        accountCredentials.update { $0.removeAll() }
        let (accepted, peer, media, clip, reg) = state.update { s -> ([Peer], Peer?, MediaSession?, MobileClipboardCoordinator?, RelayHostRegistration?) in
            let all = s.accepted; let p = s.peer; let m = s.media; let c = s.clipboard; let r = s.relayRegistration
            s.accepted.removeAll(); s.peer = nil; s.media = nil; s.clipboard = nil; s.relayRegistration = nil
            return (all, p, m, c, r)
        }
        reg?.stop()
        portMappingHost?.stop()
        clip?.stop()
        media?.stop()
        peer?.close("Host stopped")
        for p in accepted { p.close("Host stopped") }
        try? FileManager.default.removeItem(at: tempClipboardDir)
    }

    private func accept(_ connection: NWConnection) {
        let peer = Peer(connection: connection)
        state.update { $0.accepted.append(peer) }
        if let accountBridge {
            let credentials = accountCredentials
            let idAdmission = self.idAdmission
            let requiredPIN = unattendedPIN
            peer.onUnsecuredReady = { connection in
                Task {
                    let issued = SharedBox<UUID?>(nil)
                    do {
                        try await AccountExchange.serve(connection: connection, bridge: accountBridge) { decision in
                            let persistent = decision.scope == .desktop
                            if persistent {
                                guard let idAdmission, decision.action == .confirm,
                                      await idAdmission.confirm(decision) else { return .deny }
                            } else if let expected = requiredPIN.get() {
                                guard decision.mode == .account, decision.peer.sameAccount,
                                      let offered = decision.unattendedPIN else { return .deny }
                                if offered != expected {
                                    return .rejectUnattended(offered.isEmpty ? "unattended_pin_required" : "unattended_pin_invalid")
                                }
                            } else if decision.action != .approve { return .deny }
                            guard let secret = try? PairingKey.generate(),
                                  let credential = try? AccountSessionCredential(id: UUID(), key: secret.data,
                                      scope: decision.scope, exp: persistent ? 0 : decision.exp,
                                      persistent: persistent) else { return .deny }
                            if persistent { idAdmission?.remember(credential.id, decision: decision) }
                            credentials.update { $0[credential.id] = credential.pairingKey }
                            issued.update { $0 = credential.id }
                            return .allow(credential)
                        }
                    } catch {
                        if let revoked = issued.get() {
                            _ = credentials.update { $0.removeValue(forKey: revoked) }
                            idAdmission?.remove(revoked)
                        }
                    }
                }
            }
        }
        peer.onClose = { [weak self, weak peer] _ in
            guard let self, let peer else { return }
            let (media, clip) = self.state.update { s -> (MediaSession?, MobileClipboardCoordinator?) in
                guard s.peer === peer else { return (nil, nil) }
                let m = s.media; let c = s.clipboard
                s.peer = nil; s.media = nil; s.clipboard = nil; s.streaming = false; s.waiting.removeAll()
                return (m, c)
            }
            clip?.stop()
            media?.stop()
        }
        let startDesktop = { [weak self, weak peer] in
            guard let self, let peer else { return }
            do {
                let role = MediaSecureTransport.negotiatedRole(on: connection)
                if role == .portMapping {
                    self.portMappingHost.accept(peer)
                    return
                }
                if let role, role == .video || role == .bulk {
                    guard let media = self.state.get().media else { peer.close("No media session"); return }
                    media.acceptAuxiliary(peer, role: role)
                    return
                }
                guard role == nil || role == .control || role == .applicationOnly, self.state.get().peer == nil else {
                    peer.close("Busy")
                    return
                }
                let applicationOnly = self.forceApplicationOnly || role == .applicationOnly
                self.state.update {
                    $0.applicationOnly = applicationOnly
                    $0.requestedApplicationOnly = role == .applicationOnly
                    $0.applicationSelected = false
                }
                let applied = self.state.get().applied
                let relayReg = self.state.get().relayRegistration
                let media = try MediaSession.host(
                    control: peer,
                    key: self.accountBridge == nil ? self.key : (ConnectionApproval.authenticatedKey(on: connection) ?? self.key),
                    port: self.port,
                    settings: applied.settings,
                    relayRouting: relayReg != nil, applicationOnly: applicationOnly
                )
                if let relayReg {
                    media.hostDatagramBinding = { [weak relayReg] endpoint in
                        relayReg?.datagramBinding(for: endpoint)
                    }
                    media.onPeerAssistCapability = { [weak media, weak relayReg] endpoint, supported in
                        relayReg?.setPeerControlSupported(supported, for: endpoint) { [weak media] id, candidates in
                            media?.sendPeerAssistCandidates(datagramID: id, candidates: candidates)
                        }
                    }
                    media.onPeerAssistCandidates = { [weak relayReg] id, candidates in
                        relayReg?.receiveDirectPeerCandidates(datagramID: id, candidates: candidates)
                    }
                }
                media.onPrepareStream = { [state = self.state] streamID, done in
                    state.update { $0.prepared = true; $0.activeStreamID = streamID; $0.waiting.removeAll() }
                    done(true)
                }
                if let macTools = self.macTools {
                    media.onHostStreamPrepared = { [weak self, weak peer] stream in
                        DispatchQueue.main.async {
                            guard let self, let peer else { return }
                            macTools.commit(stream, host: self, peer: peer)
                        }
                    }
                }
                media.onReceiveFrameWindow = { [state = self.state] limit in state.update { $0.receiverLimit = limit } }
                media.onProduceRecoveryFrame = { [weak self] in self?.emitFrame(recovery: true) }
                media.onResumeFrames = { [state = self.state] in state.update { $0.prepared = false; $0.commits += 1 } }
                media.onAcknowledged = { [state = self.state] seq in state.update { _ = $0.waiting.remove(seq) } }
                media.onInteractiveInput = { [state = self.state] input in state.update { $0.receivedInputs.append(input) } }
                media.onReliableData = { [state = self.state] bulkMsg in
                    _ = state.get().clipboard?.receive(bulkMsg)
                }
                let hostClip = MobileClipboardCoordinator(baseDirectory: self.tempClipboardDir) { [weak peer] msg in
                    peer?.send(msg)
                }
                hostClip.bindMediaSession(media)
                hostClip.onReceivedText = { [state = self.state] text in
                    state.update { $0.receivedClipboardTexts.append(text) }
                }
                media.start()
                self.state.update { $0.peer = peer; $0.media = media; $0.clipboard = hostClip }
                self.startTimer()

                var hello = applicationOnly ? Hello.applicationPicker(name: "Synthetic Mac", settings: applied.settings,
                    canControl: true, deviceID: self.hostDeviceID) : Hello(
                    name: "移动端互通检查主机",
                    width: applied.width,
                    height: applied.height,
                    settings: applied.settings,
                    canControl: true,
                    clipboardSync: true,
                    liveSettings: true,
                    controlStatusUpdates: true,
                    extendedVideoSettings: true,
                    deviceID: self.advertisedDeviceID.get() ?? self.hostDeviceID,
                    deviceIdentityExchange: true,
                    highRefreshVideoSettings: true,
                    sessionEffects: true,
                    sessionPause: self.state.get().advertisePause ? true : nil,
                    mediaTransportV1: true,
                    independentCursorV1: true,
                    relayTransportV1: relayReg != nil ? true : nil,
                    relayDeviceID: relayReg != nil ? self.hostDeviceID : nil,
                    sessionLockV1: true,
                    sessionUnlockV1: true,
                    screenLocked: true,
                    displayDimmingV1: true,
                    builtInDisplayDimmable: true,
                    sessionTerminationV1: true,
                    desktopActionsV1: true,
                    initialStreamNegotiationV1: true,
                    displaySwitchingV1: true,
                    displays: self.displays,
                    selectedDisplayID: 1,
                    remoteAudioV1: true,
                    relativeMouseV1: true,
                    trackpadGesturesV1: true,
                    typeTextV1: self.state.get().advertiseTyping ? true : nil,
                    showDesktopV1: true,
                    lockScreenActionV1: true,
                    restartSystemV1: true,
                    hostPlatform: "macos"
                )
                if let macTools = self.macTools {
                    hello.applicationInputActionsV1 = true
                    DispatchQueue.main.async { [hello] in
                        macTools.registerApplications(peer: peer, host: self)
                        macTools.begin(peer: peer)
                        if let handshake = try? hello.announceCapabilities() { peer.send(handshake.message) }
                    }
                } else {
                    peer.send(try Wire.json(.hello, hello))
                }
                DispatchQueue.global().asyncAfter(deadline: .now() + .milliseconds(120)) { [weak self] in
                    self?.state.update { $0.streaming = true }
                }
            } catch {
                self.state.update { $0.failures.append("accept: \(error)") }
                peer.close("\(error)")
            }
        }
        peer.onReady = { [weak peer, idAdmission] in
            let key = ConnectionApproval.authenticatedKey(on: connection)
            if MediaSecureTransport.negotiatedRole(on: connection) == .control,
               let idAdmission, let key, key.scope == .desktop, let id = key.approvedConnectionID {
                Task {
                    guard let peer else { return }
                    do {
                        try await idAdmission.begin(credentialID: id)
                        peer.queue.async { startDesktop() }
                    } catch {
                        peer.close("Fixture refused ID session admission")
                    }
                }
            } else {
                startDesktop()
            }
        }
        peer.onMessage = { [weak self, weak peer] message in
            guard let self, let peer else { return }
            if let macTools = self.macTools {
                switch message.kind {
                case .capabilityOffer, .sessionChat, .sessionSystemSummaryRequest, .recordingRequest, .recordingStop, .remoteApplication:
                    DispatchQueue.main.async {
                        do { try macTools.receive(message, peer: peer) }
                        catch { peer.close(error.localizedDescription) }
                    }
                    return
                default: break
                }
            }
            do {
                if self.state.get().media?.receive(message) == true { return }
                if message.kind == .clipboardSettings {
                    let clip = self.state.get().clipboard
                    _ = clip?.receive(message)
                    clip?.greetPeer()
                    return
                }
                if self.state.get().clipboard?.receive(message) == true { return }
                switch message.kind {
                case .streamSettingsRequest:
                    let req = try Wire.readJSON(StreamSettingsRequest.self, message.payload)
                    try req.validate()
                    let current = self.state.get().applied
                    let applied = VideoStreamState(settings: req.settings, width: current.width, height: current.height)
                    let restart = self.state.update { s -> Bool in
                        let r = s.streaming && s.applied != applied
                        s.applied = applied
                        if r { s.nextIndex = 0; s.waiting.removeAll(); if s.commits > 0 { s.prepared = true } }
                        s.streaming = true
                        return r
                    }
                    self.state.get().media?.updateSettings(applied.settings, restartsStream: restart)
                    peer.send(try Wire.json(.streamSettingsResult, StreamSettingsResult(id: req.id, state: applied, error: nil, restartsStream: restart)))
                case .displayControl:
                    let ctrl = try DisplayControl.read(message.payload)
                    switch ctrl.operation {
                    case .subscribe:
                        let s = self.state.get()
                        guard !s.applicationOnly else { return }
                        peer.send(try DisplayControl.state(
                            displays: self.displays,
                            selectedDisplayID: s.selectedDisplayID,
                            videoState: s.applied
                        ).message())
                    case .select:
                        guard let id = ctrl.id, let targetID = ctrl.displayID,
                              let info = self.displays.first(where: { $0.id == targetID }) else { break }
                        let nextState = self.state.update { s -> VideoStreamState in
                            s.selectedDisplayID = targetID
                            let vs = VideoStreamState(settings: s.applied.settings, width: info.width, height: info.height)
                            s.applied = vs
                            return vs
                        }
                        peer.send(try DisplayControl.result(
                            id: id,
                            selectedDisplayID: targetID,
                            displays: self.displays,
                            videoState: nextState
                        ).message())
                    default:
                        break
                    }
                case .audioControl:
                    let ctrl = try RemoteAudioControl.read(message.payload)
                    guard ctrl.operation == .request else { break }
                    if ctrl.enabled {
                        let encoded = try encodeSyntheticOpusPayloads(count: 16)
                        self.state.update {
                            $0.audioEnabled = true
                            $0.audioRedundant = ctrl.redundantOpus == true
                            $0.audioSeq = 0
                            $0.audioPayloads = encoded.payloads
                        }
                        peer.send(try RemoteAudioControl.status(
                            requestID: ctrl.requestID,
                            enabled: true,
                            epoch: 1,
                            magicCookie: encoded.magicCookie,
                            redundantOpus: ctrl.redundantOpus == true ? true : nil
                        ).message())
                    } else {
                        self.state.update { $0.audioEnabled = false }
                        peer.send(try RemoteAudioControl.status(requestID: ctrl.requestID, enabled: false).message())
                    }
                case .sessionEffectsRequest:
                    let req = try Wire.readJSON(SessionEffectsRequest.self, message.payload)
                    self.state.update { $0.effects = req.state }
                    peer.send(try Wire.json(.sessionEffectsResult, SessionEffectsResult(id: req.id, state: req.state, error: nil)))
                case .sessionUnlockRequest:
                    let req = try Wire.readJSON(SessionUnlockRequest.self, message.payload)
                    self.state.update { $0.unlockPasswords.append(req.password) }
                    peer.send(try Wire.json(.sessionUnlockResult, SessionUnlockResult(id: req.id, outcome: .unlocked, error: nil)))
                case .desktopActionRequest:
                    let req = try Wire.readJSON(DesktopActionRequest.self, message.payload)
                    self.state.update { $0.desktopActions.append(req.action) }
                    peer.send(try Wire.json(.desktopActionResult, DesktopActionResult(id: req.id,
                        error: req.action == .restartSystem ? "合成主机拒绝重启" : nil)))
                case .controlStatus:
                    peer.send(try Wire.json(.controlStatus, ControlStatus(canControl: true)))
                case .sessionTermination:
                    break
                case .deviceIdentity:
                    let ident = try Wire.readJSON(DeviceIdentity.self, message.payload)
                    self.state.update { $0.receivedDeviceID = ident.id }
                case .releaseInput:
                    self.state.update { $0.releaseInputCount += 1 }
                case .sessionPauseRequest:
                    let req = try Wire.readJSON(SessionPauseRequest.self, message.payload)
                    let held = self.state.update { state in
                        state.pauseRequests.append(req)
                        state.paused = req.paused
                        return state.holdPauseResult
                    }
                    self.state.get().media?.setPaused(req.paused)
                    if held { return }
                    peer.send(try Wire.json(.sessionPauseResult, SessionPauseResult(id: req.id, paused: req.paused, error: nil)))
                case .input:
                    let input = try Wire.readJSON(RemoteInput.self, message.payload)
                    try input.validate()
                    self.state.update { $0.receivedInputs.append(input) }
                    if input.kind == .switchInputSource || input.kind == .toggleCapsLock {
                        peer.send(try Wire.json(.inputStatus, InputFeedback(message: "ABC", capsLocked: false)))
                    }
                case .cursorControl:
                    let ctrl = try CursorControl.read(message.payload)
                    if ctrl.operation == .request, let reqID = ctrl.requestID {
                        let cursorID = UUID()
                        peer.send(try CursorControl(.status, requestID: reqID, cursorID: cursorID, epoch: 1, enabled: ctrl.enabled).message())
                        if let streamID = self.state.get().activeStreamID {
                            peer.send(try CursorControl(.binding, cursorID: cursorID, epoch: 1, enabled: ctrl.enabled, stream: streamID).message())
                        }
                        let png = Data([
                            0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
                            0x00, 0x00, 0x00, 0x0D, 0x49, 0x48, 0x44, 0x52,
                            0x00, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x01,
                            0x08, 0x06, 0x00, 0x00, 0x00, 0x1F, 0x15, 0xC4, 0x89,
                            0x00, 0x00, 0x00, 0x0D, 0x49, 0x44, 0x41, 0x54,
                            0x78, 0x9C, 0x63, 0xF8, 0xFF, 0xFF, 0xFF, 0x7F,
                            0x00, 0x09, 0xFB, 0x03, 0xFD, 0x28, 0x86, 0xE3, 0x87,
                            0x00, 0x00, 0x00, 0x00, 0x49, 0x45, 0x4E, 0x44,
                            0xAE, 0x42, 0x60, 0x82
                        ])
                        let img = try CursorImage(png: png, pixelWidth: 1, pixelHeight: 1, logicalWidth: 16, logicalHeight: 24, hotSpotX: 1, hotSpotY: 1)
                        let shape = try CursorShape(cursorID: cursorID, epoch: 1, revision: 1, image: img)
                        peer.send(Message(.cursorShape, shape.encode()))
                        let pos = try CursorPosition(cursorID: cursorID, epoch: 1, sequence: 1, insideDisplay: true, x: 0.75, y: 0.25)
                        peer.send(Message(.cursorPosition, pos.encode()))
                    }
                case .typeTextRequest:
                    let req = try Wire.readJSON(TypeTextRequest.self, message.payload)
                    let held = self.state.update { state in
                        if req.cancel {
                            state.typingCancellations.append(req.id)
                        } else {
                            state.typingRequests.append(req.id)
                            if let epoch = req.applicationEpoch { state.typingEpochs.append(epoch) }
                            state.receivedTypeTexts.append((req.text, req.submitReturn))
                        }
                        return state.holdTyping
                    }
                    if held { return }
                    let res = try TypeTextResult(id: req.id, typedCount: req.text.count, cancelled: req.cancel, error: nil)
                    peer.send(try Wire.json(.typeTextResult, res))
                case .acknowledgement:
                    var reader = ByteReader(message.payload)
                    let seq: UInt32 = try reader.take()
                    self.state.update { _ = $0.waiting.remove(seq) }
                default:
                    break
                }
            } catch {
                self.state.update { $0.failures.append("\(message.kind): \(error)") }
                peer.close("\(error)")
            }
        }
        peer.start()
    }

    private func startTimer() {
        let t = DispatchSource.makeTimerSource(queue: DispatchQueue(label: "mobile.interop.pump"))
        t.schedule(deadline: .now(), repeating: .milliseconds(10))
        t.setEventHandler { [weak self] in self?.emitFrame(recovery: false) }
        timer = t
        t.resume()
    }

    private func emitFrame(recovery: Bool) {
        state.update { s in
            if !recovery { s.audioTick &+= 1 }
            if !recovery, s.audioEnabled, !s.paused, !s.audioPayloads.isEmpty, s.audioTick % 2 == 0 {
                let idx = Int(s.audioSeq) % s.audioPayloads.count
                let prevIdx = Int(s.audioSeq > 0 ? (s.audioSeq - 1) : 0) % s.audioPayloads.count
                s.audioSeq &+= 1
                let prev = (s.audioRedundant && s.audioSeq > 1) ? s.audioPayloads[prevIdx] : nil
                if let pkt = try? RemoteAudioPacket(epoch: 1, sequence: s.audioSeq, opusPayload: s.audioPayloads[idx], previousOpusPayload: prev) {
                    if s.media?.sendAudioPacket(pkt) != true {
                        s.peer?.send(Message(.audioFrame, pkt.encode()))
                    }
                }
            }
            let limit = s.receiverLimit ?? 6
            guard !s.applicationOnly || s.applicationSelected,
                  s.streaming, !s.paused, !s.holdVideo, s.prepared == recovery, let media = s.media,
                  s.waiting.count < limit else {
                return
            }
            if recovery { s.nextIndex = 0 }
            let src = packets[s.nextIndex]
            s.nextIndex = (s.nextIndex + 1) % packets.count
            s.sequence &+= 1
            s.waiting.insert(s.sequence)
            media.sendVideo(VideoPacket(sequence: s.sequence, codec: .h264, vps: Data(), sps: src.sps, pps: src.pps, avcc: src.avcc))
        }
    }
}

/// Dynamic loader for `libquietdesk_mobile_jni.dylib` built from `android/rust-jni`.
final class AndroidNativeDylib: AccountKernelBridge, @unchecked Sendable {
    struct FrameMeta {
        var sequence: UInt32 = 0
        var codec: UInt32 = 0
        var isKeyframe: UInt32 = 0
        var isMediaFrame: UInt32 = 0
    }

    private let handle: UnsafeMutableRawPointer
    private let fnParseInvitation: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnNormalizeCode: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnEncodeQr: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnDecodeQrLuminance: @convention(c) (UnsafePointer<UInt8>, Int, UInt32, UInt32, UInt32) -> UnsafeMutablePointer<CChar>?
    private let fnViewerStart: @convention(c) (UnsafePointer<UInt8>, Int) -> UInt64
    private let fnViewerCommand: @convention(c) (UInt64, UnsafePointer<UInt8>, Int) -> Int32
    private let fnViewerPollEvents: @convention(c) (UInt64, UInt32) -> UnsafeMutablePointer<CChar>?
    private let fnViewerPopFrame: @convention(c) (UInt64, UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>, Int) -> Int
    private let fnViewerDecoded: @convention(c) (UInt64, UInt32) -> Bool
    private let fnViewerCursorPng: @convention(c) (UInt64, UnsafeMutablePointer<UInt8>, Int) -> Int
    private let fnViewerPopAudioPcm: @convention(c) (UInt64, UnsafeMutablePointer<Float>, Int) -> Int
    private let fnViewerPopReceivedPng: @convention(c) (UInt64, UnsafeMutablePointer<UInt8>, Int) -> Int
    private let fnViewerStageClipboardPng: @convention(c) (UInt64, UnsafePointer<UInt8>, Int) -> Int32
    private let fnRelayProbeCert: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnRelayInspect: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnAccountCmd: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnTailnetCmd: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnPortMappingCmd: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnVerifyAndroidUpdate: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnVerifyApkFile: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnHostStart: @convention(c) (UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnHostHasFrameCredit: @convention(c) (UInt64) -> Bool
    private let fnHostSubmitH264: @convention(c) (UInt64, UnsafePointer<UInt8>, Int) -> Int32
    private let fnHostSubmitAudioPcmI16: @convention(c) (UInt64, UnsafePointer<UInt8>, Int) -> Int32
    private let fnHostPollEvents: @convention(c) (UInt64) -> UnsafeMutablePointer<CChar>?
    private let fnHostCommand: @convention(c) (UInt64, UnsafePointer<UInt8>, Int) -> UnsafeMutablePointer<CChar>?
    private let fnHostStop: @convention(c) (UInt64) -> Void
    private let fnViewerStop: @convention(c) (UInt64) -> Void
    private let fnStringFree: @convention(c) (UnsafeMutablePointer<CChar>?) -> Void

    init(path: String) throws {
        guard let lib = dlopen(path, RTLD_NOW | RTLD_LOCAL) else {
            let err = dlerror().map { String(cString: $0) } ?? "unknown dlopen error"
            throw MobileCheckFailure("Could not load \(path): \(err)")
        }
        self.handle = lib
        func sym<T>(_ name: String) throws -> T {
            guard let ptr = dlsym(lib, name) else { throw MobileCheckFailure("Missing symbol \(name)") }
            return unsafeBitCast(ptr, to: T.self)
        }
        fnParseInvitation = try sym("qd_mobile_parse_invitation")
        fnNormalizeCode = try sym("qd_mobile_normalize_pairing_code")
        fnEncodeQr = try sym("qd_mobile_encode_qr")
        fnDecodeQrLuminance = try sym("qd_mobile_decode_qr_luminance")
        fnViewerStart = try sym("qd_mobile_viewer_start")
        fnViewerCommand = try sym("qd_mobile_viewer_command")
        fnViewerPollEvents = try sym("qd_mobile_viewer_poll_events")
        fnViewerPopFrame = try sym("qd_mobile_viewer_pop_video_frame")
        fnViewerDecoded = try sym("qd_mobile_viewer_decoded")
        fnViewerCursorPng = try sym("qd_mobile_viewer_cursor_png")
        fnViewerPopAudioPcm = try sym("qd_mobile_viewer_pop_audio_pcm")
        fnViewerPopReceivedPng = try sym("qd_mobile_viewer_pop_received_png")
        fnViewerStageClipboardPng = try sym("qd_mobile_viewer_stage_clipboard_png")
        fnRelayProbeCert = try sym("qd_mobile_relay_probe_cert")
        fnRelayInspect = try sym("qd_mobile_relay_inspect")
        fnAccountCmd = try sym("qd_mobile_account_command")
        fnTailnetCmd = try sym("qd_mobile_tailnet_command")
        fnPortMappingCmd = try sym("qd_mobile_port_mapping_command")
        fnVerifyAndroidUpdate = try sym("qd_mobile_verify_android_update")
        fnVerifyApkFile = try sym("qd_mobile_verify_apk_file")
        fnHostStart = try sym("qd_mobile_host_start")
        fnHostHasFrameCredit = try sym("qd_mobile_host_has_frame_credit")
        fnHostSubmitH264 = try sym("qd_mobile_host_submit_h264")
        fnHostSubmitAudioPcmI16 = try sym("qd_mobile_host_submit_audio_pcm_i16")
        fnHostPollEvents = try sym("qd_mobile_host_poll_events")
        fnHostCommand = try sym("qd_mobile_host_command")
        fnHostStop = try sym("qd_mobile_host_stop")
        fnViewerStop = try sym("qd_mobile_viewer_stop")
        fnStringFree = try sym("qd_mobile_string_free")
    }

    deinit { dlclose(handle) }

    private func takeString(_ ptr: UnsafeMutablePointer<CChar>?) -> String {
        guard let ptr else { return "" }
        defer { fnStringFree(ptr) }
        return String(cString: ptr)
    }

    func parseInvitation(_ text: String) throws -> [String: Any] {
        let jsonStr = text.utf8.withContiguousStorageIfAvailable { buf in
            takeString(fnParseInvitation(buf.baseAddress!, buf.count))
        } ?? Data(text.utf8).withUnsafeBytes { raw in
            takeString(fnParseInvitation(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count))
        }
        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] else {
            throw MobileCheckFailure("Invalid JSON from qd_mobile_parse_invitation")
        }
        return obj
    }

    func normalizePairingCode(_ code: String) -> String {
        Data(code.utf8).withUnsafeBytes { raw in
            takeString(fnNormalizeCode(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count))
        }
    }

    func decodeQrLuminance(_ yPlane: [UInt8], width: Int, height: Int, rowStride: Int) throws -> [String: Any] {
        let jsonStr = yPlane.withUnsafeBufferPointer { buf in
            takeString(fnDecodeQrLuminance(buf.baseAddress!, buf.count, UInt32(width), UInt32(height), UInt32(rowStride)))
        }
        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] else {
            throw MobileCheckFailure("Invalid JSON from qd_mobile_decode_qr_luminance")
        }
        return obj
    }

    func startViewer(config: [String: Any]) throws -> UInt64 {
        let data = try JSONSerialization.data(withJSONObject: config)
        return data.withUnsafeBytes { raw in
            fnViewerStart(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count)
        }
    }

    func sendCommand(_ session: UInt64, _ cmd: [String: Any]) throws -> Int32 {
        let data = try JSONSerialization.data(withJSONObject: cmd)
        return data.withUnsafeBytes { raw in
            fnViewerCommand(session, raw.bindMemory(to: UInt8.self).baseAddress!, raw.count)
        }
    }

    func pollEvents(_ session: UInt64) throws -> [[String: Any]] {
        let raw = takeString(fnViewerPollEvents(session, 64))
        return (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]]) ?? []
    }

    func popFrame(_ session: UInt64) -> (FrameMeta, Data)? {
        var metaWords = [UInt32](repeating: 0, count: 4)
        var buffer = [UInt8](repeating: 0, count: 512 * 1024)
        let length = metaWords.withUnsafeMutableBytes { metaRaw in
            buffer.withUnsafeMutableBufferPointer { ptr in
                fnViewerPopFrame(session, metaRaw.baseAddress!, ptr.baseAddress!, ptr.count)
            }
        }
        guard length > 0 else { return nil }
        let meta = FrameMeta(
            sequence: metaWords[0],
            codec: metaWords[1],
            isKeyframe: metaWords[2],
            isMediaFrame: metaWords[3]
        )
        return (meta, Data(buffer.prefix(length)))
    }

    func markDecoded(_ session: UInt64, sequence: UInt32) -> Bool {
        fnViewerDecoded(session, sequence)
    }

    func getCursorPng(_ session: UInt64) -> Data? {
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        let n = buffer.withUnsafeMutableBufferPointer { ptr in
            fnViewerCursorPng(session, ptr.baseAddress!, ptr.count)
        }
        guard n > 0 else { return nil }
        return Data(buffer.prefix(n))
    }

    func popAudioPcm(_ session: UInt64) -> [Float]? {
        var buffer = [Float](repeating: 0, count: 4096)
        let n = buffer.withUnsafeMutableBufferPointer { ptr in
            fnViewerPopAudioPcm(session, ptr.baseAddress!, ptr.count)
        }
        guard n > 0 else { return nil }
        return Array(buffer.prefix(n))
    }

    func stopViewer(_ session: UInt64) {
        fnViewerStop(session)
    }

    func relayProbeCert(_ endpoint: String) throws -> [String: Any] {
        let jsonStr = Data(endpoint.utf8).withUnsafeBytes { raw in
            takeString(fnRelayProbeCert(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count))
        }
        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] else {
            throw MobileCheckFailure("Invalid JSON from qd_mobile_relay_probe_cert: \(jsonStr)")
        }
        return obj
    }

    func relayInspect(_ req: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: req)
        let jsonStr = data.withUnsafeBytes { raw in
            takeString(fnRelayInspect(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count))
        }
        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] else {
            throw MobileCheckFailure("Invalid JSON from qd_mobile_relay_inspect: \(jsonStr)")
        }
        return obj
    }

    func tailnetCommand(_ cmd: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: cmd)
        let jsonStr = data.withUnsafeBytes { raw in
            takeString(fnTailnetCmd(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count))
        }
        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] else {
            throw MobileCheckFailure("Invalid JSON from qd_mobile_tailnet_command: \(jsonStr)")
        }
        return obj
    }

    func portMappingCommand(_ cmd: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: cmd)
        let jsonStr = data.withUnsafeBytes { raw in
            takeString(fnPortMappingCmd(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count))
        }
        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] else {
            throw MobileCheckFailure("Invalid JSON from qd_mobile_port_mapping_command: \(jsonStr)")
        }
        return obj
    }

    func verifyAndroidUpdate(_ req: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: req)
        let jsonStr = data.withUnsafeBytes { raw in
            takeString(fnVerifyAndroidUpdate(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count))
        }
        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] else {
            throw MobileCheckFailure("Invalid JSON from qd_mobile_verify_android_update: \(jsonStr)")
        }
        return obj
    }

    func verifyApkFile(_ req: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: req)
        let jsonStr = data.withUnsafeBytes { raw in
            takeString(fnVerifyApkFile(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count))
        }
        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] else {
            throw MobileCheckFailure("Invalid JSON from qd_mobile_verify_apk_file: \(jsonStr)")
        }
        return obj
    }

    func request(_ json: Data) async throws -> Data { try rawAccountRequest(json) }

    func rawAccountRequest(_ json: Data) throws -> Data {
        try json.withUnsafeBytes { raw in
            guard let bytes = raw.bindMemory(to: UInt8.self).baseAddress,
                  let response = fnAccountCmd(bytes, raw.count) else {
                throw MobileCheckFailure("Missing Android account bridge reply")
            }
            return Data(takeString(response).utf8)
        }
    }

    func hostStart(_ req: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: req)
        let jsonStr = data.withUnsafeBytes { raw in
            takeString(fnHostStart(raw.bindMemory(to: UInt8.self).baseAddress!, raw.count))
        }
        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] else {
            throw MobileCheckFailure("Invalid JSON from qd_mobile_host_start: \(jsonStr)")
        }
        return obj
    }

    func hostHasFrameCredit(_ handle: UInt64) -> Bool {
        fnHostHasFrameCredit(handle)
    }

    func hostSubmitH264(_ handle: UInt64, annexB: Data) -> Int32 {
        annexB.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return -2 }
            return fnHostSubmitH264(handle, ptr, annexB.count)
        }
    }

    func hostSubmitAudioPcmI16(_ handle: UInt64, pcmBytes: Data) -> Int32 {
        pcmBytes.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return -2 }
            return fnHostSubmitAudioPcmI16(handle, ptr, pcmBytes.count)
        }
    }

    func hostPollEvents(_ handle: UInt64) -> [[String: Any]] {
        let raw = takeString(fnHostPollEvents(handle))
        return (try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [[String: Any]]) ?? []
    }

    func hostCommand(_ handle: UInt64, _ cmd: [String: Any]) throws -> [String: Any] {
        let data = try JSONSerialization.data(withJSONObject: cmd)
        let jsonStr = data.withUnsafeBytes { raw in
            takeString(fnHostCommand(handle, raw.bindMemory(to: UInt8.self).baseAddress!, raw.count))
        }
        guard let obj = try JSONSerialization.jsonObject(with: Data(jsonStr.utf8)) as? [String: Any] else {
            throw MobileCheckFailure("Invalid JSON from qd_mobile_host_command: \(jsonStr)")
        }
        return obj
    }

    func hostStop(_ handle: UInt64) {
        fnHostStop(handle)
    }
}

/// Minimal single-shot/loopback HTTP server for testing `MobileUpdateManager` feed downloads.
private final class LocalHTTPFixtureServer: @unchecked Sendable {
    let port: UInt16
    let responseBody = SharedBox(Data())
    private let listenFD: Int32
    private let stopped = SharedBox(false)

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MobileCheckFailure("HTTP fixture socket() failed") }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(fd, 8) == 0 else {
            close(fd)
            throw MobileCheckFailure("HTTP fixture bind/listen failed")
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        DispatchQueue.global().async { [stopped = self.stopped, bodyBox = self.responseBody] in
            while !stopped.get() {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { break }
                var reqBuf = [UInt8](repeating: 0, count: 4096)
                _ = recv(client, &reqBuf, reqBuf.count, 0)
                let body = bodyBox.get()
                let header = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                var packet = Data(header.utf8)
                packet.append(body)
                packet.withUnsafeBytes { raw in
                    var off = 0
                    while off < packet.count {
                        let w = send(client, raw.baseAddress!.advanced(by: off), packet.count - off, 0)
                        if w <= 0 { break }
                        off += w
                    }
                }
                _ = shutdown(client, SHUT_WR)
                close(client)
            }
        }
    }

    func stop() {
        stopped.update { $0 = true }
        _ = shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
    }
}

/// Simple POSIX loopback TCP echo server supporting clean half-close (`SHUT_WR` -> EOF).
final class LocalTCPEchoServer: @unchecked Sendable {
    let port: UInt16
    private let listenFD: Int32
    private let stopped = SharedBox(false)

    init() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw MobileCheckFailure("socket() failed") }
        var yes: Int32 = 1
        _ = setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(fd, 16) == 0 else {
            close(fd)
            throw MobileCheckFailure("LocalTCPEchoServer bind/listen failed")
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        self.listenFD = fd
        self.port = UInt16(bigEndian: bound.sin_port)

        DispatchQueue.global().async { [stopped = self.stopped] in
            while !stopped.get() {
                let client = accept(fd, nil, nil)
                guard client >= 0 else { break }
                DispatchQueue.global().async {
                    var buf = [UInt8](repeating: 0, count: 16 * 1024)
                    while true {
                        let n = recv(client, &buf, buf.count, 0)
                        if n <= 0 { break }
                        var off = 0
                        while off < n {
                            let w = buf.withUnsafeBytes { raw in
                                send(client, raw.baseAddress!.advanced(by: off), n - off, 0)
                            }
                            if w <= 0 { break }
                            off += w
                        }
                    }
                    _ = shutdown(client, SHUT_WR)
                    close(client)
                }
            }
        }
    }

    func stop() {
        stopped.update { $0 = true }
        _ = shutdown(listenFD, SHUT_RDWR)
        close(listenFD)
    }
}

func tcpEchoRoundTrip(port: UInt16, payload: Data) throws -> Data {
    let fd = socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw MobileCheckFailure("client socket() failed") }
    defer { close(fd) }
    var tv = timeval(tv_sec: 8, tv_usec: 0)
    _ = setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
    _ = setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

    var addr = sockaddr_in()
    addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    addr.sin_family = sa_family_t(AF_INET)
    addr.sin_port = port.bigEndian
    addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
    let connRes = withUnsafePointer(to: &addr) {
        $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    guard connRes == 0 else {
        throw MobileCheckFailure("connect(127.0.0.1:\(port)) failed (\(errno))")
    }
    try payload.withUnsafeBytes { raw in
        var off = 0
        while off < payload.count {
            let w = send(fd, raw.baseAddress!.advanced(by: off), payload.count - off, 0)
            guard w > 0 else { throw MobileCheckFailure("send() failed (\(errno))") }
            off += w
        }
    }
    _ = shutdown(fd, SHUT_WR)

    var out = Data()
    var buf = [UInt8](repeating: 0, count: 16 * 1024)
    while true {
        let r = recv(fd, &buf, buf.count, 0)
        if r == 0 { break }
        guard r > 0 else { throw MobileCheckFailure("recv() failed (\(errno))") }
        out.append(contentsOf: buf.prefix(r))
    }
    return out
}

/// Spawns a temporary self-hosted `quietdesk-relay` process on `127.0.0.1:0` with a self-signed X.509 SAN certificate.
private final class LocalRelayNodeProcess {
    let endpoint: RelayEndpoint
    let accessKey: Data
    let accessKeyHex: String
    let ownerKey: Data
    let certificate: RelayNodeCertificate
    let wrongCertificate: RelayNodeCertificate
    private let rootDir: URL
    private let process: Process

    init(relayBinaryPath: String) throws {
        self.rootDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
            .appendingPathComponent("quietdesk-mobile-relay-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: rootDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])

        let opensslCandidates = [
            "/opt/homebrew/opt/openssl@3/bin/openssl",
            "/usr/local/opt/openssl@3/bin/openssl",
            "/usr/bin/openssl"
        ]
        let opensslBin = opensslCandidates.first { FileManager.default.isExecutableFile(atPath: $0) } ?? "/usr/bin/env"

        func runOpenSSL(_ args: [String]) throws {
            let p = Process()
            if opensslBin == "/usr/bin/env" {
                p.executableURL = URL(fileURLWithPath: "/usr/bin/env")
                p.arguments = ["openssl"] + args
            } else {
                p.executableURL = URL(fileURLWithPath: opensslBin)
                p.arguments = args
            }
            let errPipe = Pipe()
            p.standardOutput = Pipe()
            p.standardError = errPipe
            try p.run()
            p.waitUntilExit()
            guard p.terminationStatus == 0 else {
                let errText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                throw MobileCheckFailure("openssl failed (\(p.terminationStatus)): \(errText)")
            }
        }

        let certPEM = rootDir.appendingPathComponent("cert.pem")
        let keyPEM = rootDir.appendingPathComponent("key.pem")
        let certDER = rootDir.appendingPathComponent("cert.der")
        try runOpenSSL([
            "req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes", "-days", "30",
            "-subj", "/CN=QuietDesk mobile interop relay",
            "-addext", "subjectAltName=IP:127.0.0.1,IP:::1,DNS:localhost",
            "-addext", "basicConstraints=critical,CA:FALSE",
            "-addext", "keyUsage=critical,digitalSignature,keyEncipherment",
            "-addext", "extendedKeyUsage=serverAuth",
            "-keyout", keyPEM.path, "-out", certPEM.path
        ])
        try runOpenSSL(["x509", "-in", certPEM.path, "-outform", "DER", "-out", certDER.path])

        let wrongPEM = rootDir.appendingPathComponent("wrong.pem")
        let wrongKey = rootDir.appendingPathComponent("wrong.key")
        let wrongDER = rootDir.appendingPathComponent("wrong.der")
        try runOpenSSL([
            "req", "-x509", "-newkey", "rsa:2048", "-sha256", "-nodes", "-days", "30",
            "-subj", "/CN=QuietDesk mismatched relay",
            "-addext", "subjectAltName=IP:127.0.0.1,IP:::1,DNS:localhost",
            "-addext", "basicConstraints=critical,CA:FALSE",
            "-addext", "keyUsage=critical,digitalSignature,keyEncipherment",
            "-addext", "extendedKeyUsage=serverAuth",
            "-keyout", wrongKey.path, "-out", wrongPEM.path
        ])
        try runOpenSSL(["x509", "-in", wrongPEM.path, "-outform", "DER", "-out", wrongDER.path])

        self.certificate = try RelayNodeCertificate(data: Data(contentsOf: certDER))
        self.wrongCertificate = try RelayNodeCertificate(data: Data(contentsOf: wrongDER))

        let generatedAccess = try PairingKey.generate()
        let generatedOwner = try PairingKey.generate()
        self.accessKey = generatedAccess.data
        self.accessKeyHex = generatedAccess.data.map { String(format: "%02x", $0) }.joined()
        self.ownerKey = generatedOwner.data

        let accessFile = rootDir.appendingPathComponent("access.key")
        try Data((accessKeyHex + "\n").utf8).write(to: accessFile)
        _ = chmod(accessFile.path, 0o600)

        let stateFile = rootDir.appendingPathComponent("state.json")
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: relayBinaryPath)
        proc.arguments = [
            "-listen", "127.0.0.1:0",
            "-cert", certPEM.path,
            "-key", keyPEM.path,
            "-access-key-file", accessFile.path,
            "-state", stateFile.path,
            "-health", ""
        ]
        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe
        let lineBox = SharedBox<String?>(nil)
        outPipe.fileHandleForReading.readabilityHandler = { fh in
            let chunk = fh.availableData
            guard !chunk.isEmpty, let str = String(data: chunk, encoding: .utf8) else { return }
            for line in str.split(whereSeparator: \.isNewline) where line.contains("QuietDesk relay listening on") {
                lineBox.update { $0 = String(line) }
            }
        }
        try proc.run()
        self.process = proc

        do {
            try waitUntil("quietdesk-relay binds loopback TCP/UDP port", seconds: 8) {
                lineBox.get() != nil || !proc.isRunning
            }
            outPipe.fileHandleForReading.readabilityHandler = nil
            guard let line = lineBox.get(),
                  let addrPart = line.split(separator: " ").last else {
                let stderrText = String(data: errPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                throw MobileCheckFailure("quietdesk-relay exited early: \(stderrText)")
            }
            self.endpoint = try RelayEndpoint(address: String(addrPart))
        } catch {
            if proc.isRunning { proc.terminate() }
            try? FileManager.default.removeItem(at: rootDir)
            throw error
        }
    }

    func stop() {
        if process.isRunning {
            process.terminate()
            process.waitUntilExit()
        }
        try? FileManager.default.removeItem(at: rootDir)
    }
}

@MainActor
private func checkSceneRecovery() throws {
    let key = try PairingKey.generate()
    let packets = try encodeSyntheticFrames()
    let original = try SyntheticMacHost(key: key, packets: packets)
    defer { original.stop() }
    let viewer = MobileViewerSession(enableHardwareAudioOutput: false)
    defer { viewer.disconnect() }
    viewer.start(.init(displayTitle: "Synthetic Mac", host: "127.0.0.1", port: original.port, key: key, udpEnabled: false))
    try waitUntil("first viewer frame") { viewer.effectiveCanControl && viewer.decodedFrameCount > 0 }
    original.state.update { $0.holdPauseResult = true }
    viewer.setSceneBackgrounded(true)
    viewer.setSceneBackgrounded(false)
    try waitUntil("pending pause request") { !original.state.get().pauseRequests.isEmpty }
    guard let pause = original.state.get().pauseRequests.first, let peer = original.state.get().peer else {
        throw MobileCheckFailure("Missing held pause")
    }
    try require(!viewer.effectiveCanControl && viewer.isResuming, "Input enabled while pause is pending")
    peer.send(try Wire.json(.sessionPauseResult, SessionPauseResult(id: UUID(), paused: true)))
    peer.send(try Wire.json(.inputStatus, InputFeedback(message: "pause barrier", capsLocked: false)))
    try waitUntil("unmatched pause result processed") { viewer.lastInputFeedback == "pause barrier" }
    try require(!viewer.isPaused && original.state.get().pauseRequests.count == 1, "Stale result changed pause state or sent overlapping requests")
    original.state.update { $0.holdPauseResult = false }
    peer.send(try Wire.json(.sessionPauseResult, SessionPauseResult(id: pause.id, paused: true)))
    try waitUntil("resume and new frame after a rapid scene change") {
        original.state.get().pauseRequests.map(\.paused) == [true, false] && viewer.effectiveCanControl
    }
    viewer.setSceneBackgrounded(true)
    try waitUntil("confirmed background pause") { viewer.isPaused && original.state.get().paused }
    original.stop()
    try waitUntil("deferred background reconnect") { if case .reconnecting = viewer.phase { return true }; return false }
    let before = viewer.decodedFrameCount
    let replacement = try SyntheticMacHost(key: key, packets: packets, preferredPort: original.port, hostDeviceID: original.hostDeviceID)
    defer { replacement.stop() }
    replacement.state.update { $0.holdVideo = true; $0.advertisePause = false }
    viewer.setSceneBackgrounded(false)
    try waitUntil("replacement host handshake") { viewer.phase == .connected }
    try require(!viewer.isPaused && viewer.isResuming && !viewer.effectiveCanControl, "Reconnected viewer accepted input before a fresh frame")
    replacement.state.update { $0.holdVideo = false }
    try waitUntil("fresh frame restores control") { viewer.decodedFrameCount > before && viewer.effectiveCanControl }
    viewer.setSceneBackgrounded(true)
    try require(!viewer.effectiveCanControl, "Background viewer accepted input on a legacy host")
    viewer.setSceneBackgrounded(false)
    try require(viewer.effectiveCanControl && replacement.state.get().pauseRequests.isEmpty, "Legacy host required a pause acknowledgement")
    replacement.stop()
    try waitUntil("foreground disconnect") { if case .reconnecting = viewer.phase { return true }; return false }
    viewer.setSceneBackgrounded(true)
    let finalHost = try SyntheticMacHost(key: key, packets: packets, preferredPort: original.port, hostDeviceID: original.hostDeviceID)
    defer { finalHost.stop() }
    finalHost.state.update { $0.holdVideo = true }
    viewer.setSceneBackgrounded(false)
    try waitUntil("foreground retry handshake") { viewer.phase == .connected }
    try require(viewer.isResuming && !viewer.effectiveCanControl, "Foreground disconnect allowed input before a replacement frame")
    finalHost.state.update { $0.holdVideo = false }
    try waitUntil("late backgrounding also restores control") { viewer.effectiveCanControl && !viewer.isResuming }
    print("PASS iOS serializes scene requests, ignores stale responses and recovers after a paused disconnect")
}

@MainActor
private func checkMobileTyping() throws {
    let key = try PairingKey.generate()
    let packets = try encodeSyntheticFrames()
    let host = try SyntheticMacHost(key: key, packets: packets)
    defer { host.stop() }
    host.state.update { $0.holdTyping = true }
    let viewer = MobileViewerSession(enableHardwareAudioOutput: false)
    defer { viewer.disconnect() }
    viewer.start(.init(displayTitle: "Synthetic Mac", host: "127.0.0.1", port: host.port, key: key, udpEnabled: false))
    try waitUntil("typing connection") { viewer.effectiveCanControl && viewer.supportsTypeText }
    guard let peer = host.state.get().peer else { throw MobileCheckFailure("Missing typing peer") }
    func reply(_ id: UUID, _ count: Int, error: String? = nil) throws {
        peer.send(try Wire.json(.typeTextResult, TypeTextResult(id: id, typedCount: count, error: error)))
    }
    func barrier(_ name: String) throws {
        peer.send(try Wire.json(.inputStatus, InputFeedback(message: name, capsLocked: false)))
        try waitUntil(name) { viewer.lastInputFeedback == name }
    }
    let first = String(repeating: "甲", count: 100)
    let longText = String(repeating: "文", count: 513)
    viewer.sendCommittedText(first, composed: true)
    viewer.sendCommittedText("乙", composed: true)
    viewer.sendCommittedText(longText, submitReturn: true, composed: true)
    guard let backspace = MobileKeyMap.primaryQuickKeys.first(where: { $0.id == "bs" }),
          let enter = MobileKeyMap.primaryQuickKeys.first(where: { $0.id == "ret" }) else {
        throw MobileCheckFailure("Missing editing shortcuts")
    }
    viewer.tapQuickKey(backspace)
    viewer.tapKey(0x31)
    viewer.tapQuickKey(enter)
    viewer.stickyModifiers.shift = .oneShot
    try waitUntil("first pending text") { !host.state.get().typingRequests.isEmpty }
    let firstID = host.state.get().typingRequests[0]
    try reply(UUID(), 100)
    try barrier("stale typing result")
    try require(host.state.get().typingRequests.count == 1 && viewer.lastTypeTextResult == nil && host.state.get().receivedInputs.isEmpty,
                "IME overlapped a held request or accepted a stale result")
    host.state.update { $0.holdTyping = false }
    try reply(firstID, 100)
    try waitUntil("ordered IME and trailing editing keys") { host.state.get().receivedInputs.count >= 6 }
    let completed = host.state.get()
    try require(completed.receivedTypeTexts.map(\.text) == [first, "乙", String(longText.prefix(512)), "文"] &&
                completed.receivedTypeTexts.map(\.submitReturn) == [false, false, false, true] &&
                completed.receivedInputs.map(\.keyCode) == [0x33, 0x33, 0x31, 0x31, 0x24, 0x24] &&
                completed.receivedInputs.allSatisfy { $0.flags & MobileKeyMap.flagShift == 0 } && viewer.stickyModifiers.shift == .oneShot,
                "Unexpected IME chunk, order or modifier state for queued editing keys")
    viewer.tapKey(0x24)
    try waitUntil("modified editing key") { host.state.get().receivedInputs.count >= 8 }
    try require(host.state.get().receivedInputs.suffix(2).allSatisfy { $0.flags & MobileKeyMap.flagShift != 0 } &&
                !viewer.stickyModifiers.shift.isActive, "An idle Shift-Return lost its modifier")
    let emoji = String(repeating: "🙂", count: 512) + "e\u{301}"
    viewer.sendCommittedText(emoji, composed: true)
    try waitUntil("UTF-8 boundary and combining marks") { host.state.get().typingRequests.count == 6 && viewer.lastTypeTextResult?.id == host.state.get().typingRequests.last }
    let chunks = host.state.get().receivedTypeTexts.suffix(2)
    try require(chunks.map(\.text).joined() == emoji && chunks.first?.text.utf8.count == 2048, "Unicode chunk boundary changed the text")
    viewer.sendCommittedText(longText + "\u{0}", submitReturn: true, composed: true)
    try require(viewer.typingNotice != nil, "Invalid batch was not reported")
    host.state.update { $0.holdTyping = true }
    viewer.sendCommittedText("中断", composed: true)
    viewer.sendCommittedText("后续", composed: true)
    viewer.tapKey(0x24)
    try waitUntil("partial request") { host.state.get().typingRequests.count >= 7 }
    let partialID = host.state.get().typingRequests[6]
    try reply(partialID, 1, error: "Interrupted")
    try barrier("partial result")
    try require(viewer.lastTypeTextResult?.id == partialID && viewer.typingNotice?.contains("1/2") == true,
                "Partial result was not reported")
    viewer.sendCommittedText("取消", composed: true)
    viewer.sendCommittedText("未发送", composed: true)
    try waitUntil("cancel request") { host.state.get().typingRequests.count >= 8 }
    let cancelling = host.state.get().typingRequests[7]
    viewer.releaseAllInputs()
    try waitUntil("typing cancellation") { host.state.get().typingCancellations == [cancelling] }
    try reply(cancelling, 2)
    try barrier("late cancelled result")
    try require(host.state.get().receivedTypeTexts.suffix(2).map(\.text) == ["中断", "取消"] &&
                host.state.get().typingRequests.count == 8 && host.state.get().receivedInputs.count == 8,
                "Invalid, cancelled or partially typed batch leaked into a later request")
    viewer.disconnect()
    let legacy = try SyntheticMacHost(key: key, packets: packets)
    defer { legacy.stop() }
    legacy.state.update { $0.advertiseTyping = false }
    viewer.start(.init(displayTitle: "Legacy", host: "127.0.0.1", port: legacy.port, key: key, udpEnabled: false))
    try waitUntil("legacy typing connection") { viewer.effectiveCanControl && !viewer.supportsTypeText }
    viewer.sendCommittedText("a中", submitReturn: true, composed: true)
    try require(viewer.typingNotice != nil, "Unsupported legacy text was silently discarded")
    do {
        try viewer.sendSecurePassword("b中", submitReturn: true)
        throw MobileCheckFailure("Mixed input was accepted by the legacy secure field")
    } catch is DeskError {}
    viewer.sendCommittedText("a", composed: true)
    try waitUntil("legacy ASCII") { legacy.state.get().receivedInputs.count >= 2 }
    try require(legacy.state.get().receivedInputs.map(\.keyCode) == [0, 0] && legacy.state.get().typingRequests.isEmpty,
                "Legacy fallback submitted a partial mixed string or Return")
    print("PASS serial IME, Unicode limits, trailing Return, stale replies, cancellation, partial results and legacy ASCII")
}

@MainActor
private func checkFirstTypingPermission() throws {
    let fixture = MacToolsLoopback()
    fixture.holdOffer = true
    fixture.initialPermissions = [.view]
    let key = try PairingKey.generate()
    let host = try SyntheticMacHost(key: key, packets: encodeSyntheticFrames(), macTools: fixture)
    defer { host.stop(); fixture.extensions.end() }
    host.state.update { $0.holdTyping = true }
    let viewer = MobileViewerSession(enableHardwareAudioOutput: false)
    defer { viewer.disconnect() }
    viewer.start(.init(displayTitle: "Synthetic Mac", host: "127.0.0.1", port: host.port, key: key, udpEnabled: false))
    try waitUntil("held permission negotiation") { fixture.heldOffer != nil && viewer.phase == .connected && viewer.hasDecodedVideo }
    try require(!viewer.effectiveCanControl, "Input was enabled before the advertised negotiation completed")
    viewer.sendCommittedText("未授权", composed: true)
    guard let offer = fixture.heldOffer, let peer = host.state.get().peer else {
        throw MobileCheckFailure("Missing permission fixture state")
    }
    fixture.holdOffer = false
    try fixture.receive(offer, peer: peer)
    try waitUntil("first view-only permissions") { viewer.sessionTools.snapshot?.permissions == [.view] && !viewer.effectiveCanControl }
    fixture.tools.setPermissions([.view, .input])
    try waitUntil("granted typing permissions") { viewer.effectiveCanControl }
    viewer.sendCommittedText("甲", composed: true)
    viewer.sendCommittedText("乙", composed: true)
    try waitUntil("pending authorized text") { !host.state.get().typingRequests.isEmpty }
    guard let request = host.state.get().typingRequests.first else {
        throw MobileCheckFailure("Missing typing request")
    }
    fixture.tools.setPermissions([.view])
    try waitUntil("revoked typing permissions") { !viewer.effectiveCanControl }
    peer.send(try Wire.json(.typeTextResult, TypeTextResult(id: request, typedCount: 1)))
    peer.send(try Wire.json(.inputStatus, InputFeedback(message: "first permissions barrier", capsLocked: false)))
    try waitUntil("late text reply after first permissions") { viewer.lastInputFeedback == "first permissions barrier" }
    try waitUntil("permission change reached the host") {
        let state = host.state.get()
        return !state.typingCancellations.isEmpty || state.typingRequests.count > 1
    }
    let state = host.state.get()
    try require(state.typingCancellations == [request] && state.typingRequests == [request] && viewer.lastTypeTextResult == nil &&
                state.receivedTypeTexts.map(\.text) == ["甲"], "View-only permissions allowed a queued text commit")
    print("PASS iOS waits for advertised permissions and discards pending text and late replies on revocation")
}

@MainActor
private func checkAndroidRemoteApplication(_ dylibPath: String, requested: Bool = false, forced: Bool = false) throws {
    let only = requested || forced
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("qd-android-apps-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: root) }
    let android = try AndroidNativeDylib(path: dylibPath)
    let fixture = MacToolsLoopback()
    fixture.offersApplications = true
    let key = try PairingKey.generate()
    let host = try SyntheticMacHost(key: key, packets: encodeSyntheticFrames(), macTools: fixture, forceApplicationOnly: forced)
    defer { host.stop(); fixture.extensions.end() }
    let handle = try android.startViewer(config: [
        "host": "127.0.0.1", "port": Int(host.port), "code": key.code, "storageDir": root.path,
        "autoReconnect": true, "allowUdp": true, "collaboration": true, "remoteApplications": true, "applicationOnly": requested
    ])
    try require(handle != 0, "Missing Android application viewer")
    defer { android.stopViewer(handle) }
    var events: [[String: Any]] = []
    var frames = 0
    func poll() {
        events += (try? android.pollEvents(handle)) ?? []
        while let (frame, _) = android.popFrame(handle) {
            _ = android.markDecoded(handle, sequence: frame.sequence)
            frames += 1
        }
    }
    func event(_ kind: String) -> [String: Any]? {
        events.last { $0["event"] as? String == kind }
    }
    func send(_ command: [String: Any]) throws {
        try require(try android.sendCommand(handle, command) == 0, "Android command rejected")
    }
    func request(_ value: RemoteApplicationRequest) throws {
        try send(["op": "remoteApplication", "request": JSONSerialization.jsonObject(with: value.message().payload)])
    }
    func present(_ stream: MediaStreamID) throws {
        try send(["op": "canvasPresented", "width": 320, "height": 240,
                  "stream": ["sessionID": stream.sessionID.uuidString,
                             "transportEpoch": stream.transportEpoch, "codecEpoch": stream.codecEpoch] as [String: Any]])
    }
    func response(_ id: UUID) -> [String: Any]? {
        events.compactMap { $0["response"] as? [String: Any] }.last { ($0["id"] as? String)?.lowercased() == id.uuidString.lowercased() }
    }
    func transition(_ requestValue: RemoteApplicationRequest) throws {
        let previous = host.state.get().activeStreamID
        events.removeAll()
        try request(requestValue)
        try waitUntil("Android sees a new committed app stream and state") {
            poll()
            return response(requestValue.id)?["operation"] as? String == "state" && event("mediaCommitted") != nil
                && host.state.get().activeStreamID != previous
        }
        try present(previous ?? MediaStreamID(sessionID: UUID(), transportEpoch: 1, codecEpoch: 1))
        try send(["op": "typeText", "text": "stale", "submitReturn": false])
        guard let stream = host.state.get().activeStreamID else { throw MobileCheckFailure("Missing binding") }
        try present(stream)
        try waitUntil("Android receives presentation confirmation") {
            poll()
            return event("remoteApplicationReady") != nil
        }
        try require(!host.state.get().receivedTypeTexts.contains { $0.text == "stale" }, "Android input before presentation")
    }
    func list() throws {
        let query = RemoteApplicationRequest(.list)
        try request(query)
        try waitUntil("Android receives a catalog with two Mac windows") {
            poll()
            let app = (response(query.id)?["applications"] as? [[String: Any]])?.first
            return (app?["windows"] as? [[String: Any]])?.count == 2
        }
    }
    try waitUntil("Android negotiates application access") {
        poll()
        return event("collaborationCapabilities")?["remoteApplication"] as? Bool == true && event("sessionPermissions") != nil
            && (only || frames >= 4)
    }
    try require(event("connected")?["applicationOnly"] as? Bool == only && host.state.get().requestedApplicationOnly == requested,
                "Android used the wrong TLS role or discarded the host restriction")
    try require(event("connected")?["applicationInputActions"] as? Bool == true, "Android lost scoped keyboard support")
    if only {
        try send(["op": "inputAction", "action": "switchInputSource"])
        try send(["op": "typeText", "text": "early", "submitReturn": false])
        try send(["op": "androidKey", "keyCode": 31, "down": true, "repeat": false, "metaState": 0, "stickyFlags": 0])
        try send(["op": "pause", "paused": true])
        try send(["op": "selectDisplay", "displayId": 2])
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        poll()
        let before = host.state.get()
        try require(before.activeStreamID == nil && before.sequence == 0 && frames == 0 && before.receivedInputs.isEmpty
                    && before.receivedTypeTexts.isEmpty && before.pauseRequests.isEmpty && before.selectedDisplayID == 1,
                    "Android sent early input, selected a display or saw desktop video")
    }
    try list()
    let app = fixture.sampleApp
    try transition(.init(.select, applicationID: app.id, windowID: app.windows[0].id, activate: true))
    guard let scope = fixture.selectedApplication, scope.windowTitle == "Fixture A" else {
        throw MobileCheckFailure("Android selected wrong window")
    }
    try send(["op": "androidKey", "keyCode": 31, "down": true, "repeat": false, "metaState": 0, "stickyFlags": 0])
    try send(["op": "androidKey", "keyCode": 31, "down": false, "repeat": false, "metaState": 0, "stickyFlags": 0])
    try send(["op": "inputAction", "action": "switchInputSource"])
    try send(["op": "typeText", "text": "窗口测试", "submitReturn": false])
    try waitUntil("Android key and text carry the Mac window scope") {
        poll()
        let state = host.state.get()
        return state.receivedInputs.contains { $0.kind == .keyDown && $0.applicationEpoch == scope.epoch }
            && state.receivedInputs.contains { $0.kind == .switchInputSource && $0.applicationEpoch == scope.epoch }
            && event("inputStatus")?["message"] as? String == "ABC"
            && state.typingEpochs.last == scope.epoch
    }
    if only {
        let desktop = RemoteApplicationRequest(.desktop)
        try request(desktop)
        try waitUntil("Android rejects desktop locally") {
            poll()
            return response(desktop.id)?["operation"] as? String == "failure"
        }
        try require(fixture.desktopRequests == 0 && fixture.selectedApplication == scope, "Android left app-only mode")
    } else {
        try transition(.init(.desktop))
        try require(fixture.selectedApplication == nil, "Android failed to restore desktop")
    }
    try list()
    try transition(.init(.select, applicationID: app.id, activate: true))
    guard let next = fixture.selectedApplication, next.name == app.name, next.windowTitle == nil, next.epoch != scope.epoch else {
        throw MobileCheckFailure("Android failed app selection")
    }
    try send(["op": "inputAction", "action": "switchInputSource"])
    try waitUntil("Android switches input source using the new app scope") {
        poll()
        return host.state.get().receivedInputs.contains { $0.kind == .switchInputSource && $0.applicationEpoch == next.epoch }
    }
    host.state.get().peer?.close("Synthetic App Closed", retryable: true)
    try waitUntil("Scoped Android session ends without retry") {
        poll()
        return event("ended")?["retryable"] as? Bool == false
    }
    try require(event("reconnecting") == nil, "Android silently reconnected to the desktop")
    print("PASS Android JNI ↔ synthetic Mac TLS catalog, window, frame gate, key, text, app and disconnect (apps requested=\(requested) enforced=\(forced))")
}

@MainActor
private func checkMobileRemoteApplication(requested: Bool = false, forced: Bool = false, cancel: Bool = false) throws {
    let only = requested || forced
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("qd-app-fixture-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MobileDeviceStore(directory: root, secrets: InMemoryMobileSecretStore())
    let fixture = MacToolsLoopback()
    fixture.offersApplications = true
    let key = try PairingKey.generate()
    let host = try SyntheticMacHost(key: key, packets: encodeSyntheticFrames(), macTools: fixture, forceApplicationOnly: forced)
    defer { host.stop(); fixture.extensions.end() }
    let viewer = MobileViewerSession(store: store, enableHardwareAudioOutput: false)
    defer { viewer.disconnect() }
    let apps = viewer.remoteApplications
    viewer.start(.init(recordID: nil, displayTitle: "Synthetic apps", host: "127.0.0.1",
                       port: host.port, key: key, autoReconnect: true, applicationOnly: requested))
    try waitUntil("iOS negotiates application and session grants") {
        apps.available && (only || (viewer.effectiveCanControl && viewer.decodedFrameCount >= 4))
    }
    try require(host.state.get().requestedApplicationOnly == requested && apps.applicationOnly == only, "Wrong TLS role")
    if only {
        viewer.setSceneBackgrounded(true)
        viewer.setSceneBackgrounded(false)
        viewer.click(normX: 0.2, normY: 0.3)
        viewer.sendInputAction(.switchInputSource)
        RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        let before = host.state.get()
        try require(apps.needsSelection && viewer.requiresApplicationOnly && !viewer.effectiveCanControl
                    && !viewer.supportsDisplaySwitching && viewer.displays.isEmpty && !viewer.supportsClipboardSync
                    && viewer.decodedFrameCount == 0 && before.sequence == 0 && before.activeStreamID == nil
                    && before.receivedInputs.isEmpty && before.pauseRequests.isEmpty, "iOS picker exposed desktop or input")
        if cancel {
            apps.refresh()
            try waitUntil("iOS sees apps before cancelling") { !apps.applications.isEmpty }
            viewer.disconnect()
            try waitUntil("Cancelling the first picker releases the connection") { host.state.get().peer == nil }
            try require(!apps.available && !apps.scoped && host.state.get().sequence == 0, "Picker cancellation leaked media")
            print("PASS iOS cancelling app-only selection disconnects before any video")
            return
        }
    }
    func selectApplication(window: Bool) throws {
        apps.refresh()
        try waitUntil("iOS receives live Mac windows") { apps.applications == [fixture.sampleApp] }
        apps.select(fixture.sampleApp, window: window ? fixture.sampleApp.windows[1] : nil)
    }
    func verifyTransition(_ before: MediaStreamID?) throws {
        try require(!viewer.effectiveCanControl && apps.busy, "iOS allowed input during source switch")
        try waitUntil("iOS receives the scoped Mac acknowledgement") { apps.waitingForFrame }
        viewer.presentedCollaborationFrame(width: 320, height: 240, stream: before)
        try require(!viewer.effectiveCanControl, "iOS accepted a stale presented frame")
        try waitUntil("iOS renders the new H.264 stream and binds controls") {
            if let frame = viewer.mailbox.takeLatest(), let stream = frame.stream, stream != before {
                viewer.presentedCollaborationFrame(width: frame.width, height: frame.height, stream: stream)
            }
            return viewer.effectiveCanControl && !apps.busy
        }
    }

    let desktop = host.state.get().activeStreamID
    try selectApplication(window: true)
    try verifyTransition(desktop)
    guard let scope = apps.selection, let peer = host.state.get().peer else { throw MobileCheckFailure("Missing Mac selection") }
    try require(scope == fixture.selectedApplication && scope.windowTitle == "Fixture B", "Wrong selected window")
    viewer.click(normX: 0.25, normY: 0.75)
    try require(viewer.canSwitchInputSource, "Missing iOS input source action on focused window")
    viewer.sendInputAction(.switchInputSource)
    viewer.sendPhysicalKey(keyCode: 0, down: true)
    viewer.sendPhysicalKey(keyCode: 0, down: false)
    viewer.sendCommittedText("窗口测试", composed: true)
    try waitUntil("Mac host receives scoped iOS pointer, key and Chinese input") {
        let state = host.state.get()
        return state.receivedInputs.contains { $0.kind == .down && $0.applicationEpoch == scope.epoch }
            && state.receivedInputs.contains { $0.kind == .switchInputSource && $0.applicationEpoch == scope.epoch }
            && viewer.lastInputFeedback == "ABC"
            && state.receivedInputs.contains { $0.kind == .keyDown && $0.applicationEpoch == scope.epoch }
            && state.typingEpochs.last == scope.epoch
    }
    try require(!viewer.sendDesktopAction(.missionControl) && !viewer.supportsRelativeMouse, "Scoped desktop action")
    peer.send(try RemoteApplicationResponse.state(.init(epoch: scope.epoch, name: scope.name,
        windowTitle: scope.windowTitle, focused: false), id: nil).message())
    try waitUntil("iOS blocks input when the host changes focus") { !viewer.effectiveCanControl }
    try require(!viewer.canSwitchInputSource, "Unfocused iOS window offered input switching")
    let first = host.state.get().activeStreamID
    try selectApplication(window: false)
    try verifyTransition(first)
    guard let next = apps.selection, next.windowTitle == nil, next.epoch != scope.epoch else {
        throw MobileCheckFailure("Wrong app scope")
    }
    viewer.sendInputAction(.switchInputSource)
    try waitUntil("iOS switches input source using the new app scope") {
        host.state.get().receivedInputs.contains { $0.kind == .switchInputSource && $0.applicationEpoch == next.epoch }
    }
    let second = host.state.get().activeStreamID
    apps.desktop()
    if only {
        try require(!apps.busy && apps.scoped && !viewer.supportsDesktopAction(.missionControl)
                    && fixture.desktopRequests == 0, "Desktop action escaped iOS app-only mode")
    } else {
        try verifyTransition(second)
        try require(!apps.scoped && viewer.supportsDesktopAction(.missionControl), "Desktop permission not restored")
    }
    let last = host.state.get().activeStreamID
    try selectApplication(window: true)
    try verifyTransition(last)
    peer.close("Synthetic application closed", retryable: true)
    try waitUntil("iOS ends a scoped connection instead of reconnecting to desktop") {
        if case .ended = viewer.phase { return !apps.scoped && !apps.available }
        return false
    }
    print("PASS iOS ↔ synthetic Mac TLS catalog, window, app, input, focus, stream changes and disconnect (apps requested=\(requested) enforced=\(forced))")
}

@MainActor
private func checkMacToolsFromMobileViewer() throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent("qd-mac-tools-" + UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = MobileDeviceStore(directory: root, secrets: InMemoryMobileSecretStore())
    let fixture = MacToolsLoopback()
    let key = try PairingKey.generate()
    let host = try SyntheticMacHost(key: key, packets: encodeSyntheticFrames(), macTools: fixture)
    defer { host.stop(); fixture.extensions.end() }
    let viewer = MobileViewerSession(store: store)
    defer { viewer.disconnect() }
    viewer.start(.init(recordID: nil, displayTitle: "Synthetic Mac", host: "127.0.0.1",
                       port: host.port, key: key, autoReconnect: false))
    try waitUntil("real iOS viewer decodes the synthetic Mac stream and binds permissions") {
        viewer.phase == .connected && viewer.decodedFrameCount >= 4 && viewer.sessionTools.hasChat
    }
    try require(viewer.hasDecodedVideo && viewer.videoWidth == 320 && viewer.videoHeight == 240,
                "The first decoded frame did not expose the video format")
    var sizePublications = 0
    let observedWidth = viewer.$videoWidth.dropFirst().sink { _ in sizePublications += 1 }
    let observedHeight = viewer.$videoHeight.dropFirst().sink { _ in sizePublications += 1 }
    let baselineFrames = viewer.decodedFrameCount
    try withExtendedLifetime((observedWidth, observedHeight)) {
        try waitUntil("TLS loopback delivers more frames at the same size") {
            viewer.decodedFrameCount >= baselineFrames + 3
        }
        try require(sizePublications == 0, "Unchanged TLS frame size was published")
    }
    try viewer.sessionTools.setChatConsent(true)
    try fixture.tools.setChatConsent(true)
    try waitUntil("both tool models receive consent") {
        viewer.sessionTools.peerChatConsent && fixture.tools.peerChatConsent
    }
    try viewer.sessionTools.sendChat("from iOS viewer")
    try fixture.tools.sendChat("from Mac host")
    try viewer.sessionTools.requestSummary()
    try waitUntil("two-way chat and explicit host summary") {
        viewer.sessionTools.transcript.last?.text == "from Mac host"
            && fixture.tools.transcript.last?.text == "from iOS viewer"
            && viewer.sessionTools.summary == .available(.init(osVersion: "Synthetic Mac", logicalProcessors: 4))
    }
    try viewer.sessionTools.requestRecording(directory: root.appendingPathComponent("recordings"))
    try waitUntil("Mac host observes the viewer recording request") {
        if case .requested = fixture.tools.recordingNotice { return true }
        return false
    }
    guard case .requested(let ticket) = fixture.tools.recordingNotice else {
        throw MobileCheckFailure("Mac did not own the consent ticket")
    }
    try fixture.tools.decideRecording(ticket, allow: false)
    try waitUntil("host refusal reaches real iOS viewer") {
        viewer.sessionTools.recordingState == .stopped("远端拒绝录制")
    }
    try require(viewer.sessionTools.recordingURLs.isEmpty, "Refused iOS recording created a movie")
    try viewer.sessionTools.requestRecording()
    try waitUntil("second iOS recording request reaches Mac") {
        if case .requested = fixture.tools.recordingNotice { return true }
        return false
    }
    guard case .requested(let freshTicket) = fixture.tools.recordingNotice else {
        throw MobileCheckFailure("Missing fresh Mac recording ticket")
    }
    try fixture.tools.decideRecording(freshTicket, allow: true)
    try waitUntil("iOS records delivered synthetic video") {
        viewer.sessionTools.recordingState == .recording(.h264)
    }
    fixture.tools.setPermissions([.view])
    try waitUntil("iOS applies the Mac permission withdrawal") {
        !viewer.effectiveCanControl && viewer.sessionTools.transcript.isEmpty && viewer.sessionTools.summary == nil
            && !viewer.sessionTools.recordingState.canStop && !viewer.sessionTools.recordingURLs.isEmpty
    }
    print("PASS iOS MobileViewerSession → Mac host tools over TLS loopback with synthetic video")
}

@main
private struct MobileInteropChecks {
    static func main() throws {
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--remote-apps-only" {
            try MainActor.assumeIsolated {
                try checkMobileRemoteApplication()
                try checkMobileRemoteApplication(requested: true)
                try checkMobileRemoteApplication(forced: true)
                try checkMobileRemoteApplication(requested: true, cancel: true)
                try checkAndroidRemoteApplication(CommandLine.arguments[2])
                try checkAndroidRemoteApplication(CommandLine.arguments[2], requested: true)
                try checkAndroidRemoteApplication(CommandLine.arguments[2], forced: true)
            }
            return
        }
        if CommandLine.arguments.dropFirst().first == "--mac-tools-only" {
            try MainActor.assumeIsolated {
                try checkMobileRemoteApplication()
                try checkMacToolsFromMobileViewer()
                try checkSceneRecovery()
                try checkMobileTyping()
                try checkFirstTypingPermission()
            }
            return
        }
        if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--ios-account" {
            try runAccountMobileCheck(dylibPath: CommandLine.arguments[2])
            return
        }
        guard CommandLine.arguments.count >= 4 else {
            throw MobileCheckFailure("Usage: MobileInteropChecks <path-to-libquietdesk_mobile_jni.dylib> <path-to-quietdesk-relay> <path-to-libquietdesk_tailnet.dylib>")
        }
        let dylibPath = CommandLine.arguments[1]
        let relayBinPath = CommandLine.arguments[2]
        let tailnetDylibPath = CommandLine.arguments[3]
        if CommandLine.arguments.dropFirst(4).first == "--relay-sync" {
            try runMobileAccountInterop("synchronized mobile relay") {
                try await checkMobileRelaySync(rustLibrary: dylibPath, tailnetLibrary: tailnetDylibPath)
            }
            return
        }
        if CommandLine.arguments.dropFirst(4).first == "--android-id" {
            try runMobileAccountInterop("Android device ID connection", timeout: 110) {
                try await checkAndroidIDConnect(rustLibrary: dylibPath, tailnetLibrary: tailnetDylibPath,
                                                packets: encodeSyntheticFrames())
            }
            print("PASS Android device ID relay, desktop scope, lockout, confirmation and rotation")
            return
        }
        if ProcessInfo.processInfo.environment["QUIETDESK_MOBILE_ID_ONLY"] == "1" {
            do {
                try runMobileIDCheck(dylibPath: tailnetDylibPath)
            } catch {
                print("FAIL iOS ID: \(error)")
                exit(1)
            }
            return
        }
        if ProcessInfo.processInfo.environment["QUIETDESK_MOBILE_ACCOUNT_ONLY"] == "1" {
            try runAccountMobileCheck(dylibPath: tailnetDylibPath)
            try runMobileAccountInterop("Android account host") {
                try await checkAndroidAccountHost(rustLibrary: dylibPath, tailnetLibrary: tailnetDylibPath, packets: encodeSyntheticFrames())
            }
            try runMobileIDCheck(dylibPath: tailnetDylibPath)
            print("Mobile account interop checks: 3 passed, 0 failed")
            return
        }
        let packets = try encodeSyntheticFrames()
        let key = try PairingKey.generate()
        var passed = 0
        var failed = 0

        func checkCase(_ name: String, _ body: () throws -> Void) {
            do {
                try body()
                passed += 1
                print("PASS \(name)")
            } catch {
                failed += 1
                print("FAIL \(name): \(error)")
            }
        }

        checkCase("Public direct account routes accept public IP literals or domain names and a nonzero port") {
            for host in ["localhost", "127.0.0.1", "169.254.169.254", "100.64.0.1", "192.168.0.1",
                         "::1", "::ffff:127.0.0.1", "fe80::1%en0", "2001:db8::1",
                         "127.1", "0x7f.0.0.1", "nas", "nas.local", "router.lan", "-a.example.com", "a..example.com",
                         "example.com.", "exa mple.com", "例子.com", "host/path.com", "user@example.com"] {
                try require(AccountPublicDirectEndpoint(ip: host, port: 5908) == nil, "Unsafe public endpoint accepted: \(host)")
            }
            try require(AccountPublicDirectEndpoint(ip: "Home.Example-DDNS.net", port: 5908)?.ip == "home.example-ddns.net",
                        "A domain name was refused or kept its case")
            let literal = AccountPublicDirectEndpoint(ip: "93.184.216.34", port: 5908)!
            let resolved = DispatchSemaphore(value: 0)
            let box = ResolvedEndpointBox()
            Task.detached { box.literal = await literal.resolved(); box.unresolvable = await AccountPublicDirectEndpoint(ip: "missing.invalid", port: 5908)?.resolved(); resolved.signal() }
            resolved.wait()
            try require(box.literal == literal && box.unresolvable == nil, "Resolution changed a literal or accepted a name without a public address")
            try require(AccountPublicDirectEndpoint.Draft(ip: " desk.example.com ", port: "15908")
                        == .valid(AccountPublicDirectEndpoint(ip: "desk.example.com", port: 15908)!), "A domain draft was not accepted")
            try require(AccountPublicDirectEndpoint(ip: "93.184.216.34", port: 0) == nil, "Zero public port accepted")
            let data = Data(#"{"kind":"publicDirect","host":"2001:4860::1","port":15908}"#.utf8)
            let route = try JSONDecoder().decode(AccountRoutePlan.Route.self, from: data)
            try require(route.kind == .publicDirect && route.usesDirectSocket && route.port == 15908 &&
                route.host.flatMap { AccountPublicDirectEndpoint(ip: $0, port: route.port) } != nil,
                "A negotiated public route did not decode as a usable direct socket")
        }

        checkCase("iOS records keep approved credentials separate from the optional pairing code") {
            let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: directory) }
            let secrets = InMemoryMobileSecretStore()
            let store = MobileDeviceStore(directory: directory, secrets: secrets)
            let legacy = try store.upsert(address: "127.0.0.1", port: 5908, name: "检查设备", code: key.code)
            let saved = try store.upsert(id: legacy.id, address: legacy.address, port: legacy.port, name: legacy.name, code: " ")
            try require(saved.id == legacy.id && store.usesConnectionApproval(saved.id), "Empty code did not select the approval route")
            try require(secrets.loadPairingCode(for: saved.id) == nil, "The removed manual credential remained active")

            let grant = ApprovedConnectionCredential(id: UUID(), key: try PairingKey.generate())
            try store.saveApprovedConnection(grant, for: saved.id)
            let restored = MobileDeviceStore(directory: directory, secrets: secrets)
            try require(restored.usesConnectionApproval(saved.id), "Authorization preference was not restored")
            try require(restored.loadApprovedConnection(for: saved.id)?.id == grant.id, "Authorization credential was not retained")
            try require(restored.loadPairingCode(for: saved.id) == nil, "Approved credential appeared as a manual code")

            _ = try restored.upsert(id: saved.id, address: saved.address, port: saved.port, name: "新名称", code: "")
            try require(restored.loadApprovedConnection(for: saved.id)?.id == grant.id, "Renaming the device cleared its approval")
            _ = try restored.upsert(id: saved.id, address: saved.address, port: saved.port + 1, name: saved.name, code: "")
            try require(restored.loadApprovedConnection(for: saved.id) == nil, "An approved credential was retained for a changed destination")
            try restored.saveApprovedConnection(grant, for: saved.id)
            _ = try restored.upsert(id: saved.id, address: saved.address, port: saved.port + 1, name: saved.name, code: "", resetApproval: true)
            try require(restored.loadApprovedConnection(for: saved.id) == nil, "Explicit reauthorization did not clear the old grant")
            try restored.saveApprovedConnection(grant, for: saved.id)

            _ = try restored.upsert(id: saved.id, address: saved.address, port: saved.port, name: saved.name, code: key.code)
            try require(!restored.usesConnectionApproval(saved.id), "An explicitly supplied code did not replace approval mode")
            try require(restored.loadApprovedConnection(for: saved.id) == nil, "Replaced approval credential remained active")
        }

        checkCase("iOS MobileCoreProbeSession authenticates TLS-PSK, commits DTLS media and hardware-decodes frames") {
            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }

            let done = DispatchSemaphore(value: 0)
            let outcomeBox = SharedBox<Result<MobileCoreProbeSession.Outcome, Error>?>(nil)
            let session = MobileCoreProbeSession()
            session.connectAndVerify(host: "127.0.0.1", port: host.port, key: key, minimumDecodedFrames: 4) { result in
                outcomeBox.update { $0 = result }
                done.signal()
            }
            guard done.wait(timeout: .now() + 12) == .success, let result = outcomeBox.get() else {
                session.stop()
                throw MobileCheckFailure("iOS session timed out")
            }
            let outcome = try result.get()
            try require(outcome.hostName == "移动端互通检查主机", "Unexpected host name: \(outcome.hostName)")
            try require(outcome.committedStream != nil && outcome.decodedFrames >= 4, "iOS session did not commit and decode 4 frames")
            try require(host.state.get().failures.isEmpty, "Host recorded protocol failures: \(host.state.get().failures)")
        }

        checkCase("iOS MobileCoreProbeSession rejects a mismatched pairing code before session establishment") {
            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }
            let wrongKey = try PairingKey.generate()
            let done = DispatchSemaphore(value: 0)
            let outcomeBox = SharedBox<Result<MobileCoreProbeSession.Outcome, Error>?>(nil)
            let session = MobileCoreProbeSession()
            session.connectAndVerify(host: "127.0.0.1", port: host.port, key: wrongKey, handshakeTimeout: 3) { result in
                outcomeBox.update { $0 = result }
                done.signal()
            }
            guard done.wait(timeout: .now() + 10) == .success, let result = outcomeBox.get() else {
                session.stop()
                throw MobileCheckFailure("Wrong-key iOS attempt timed out")
            }
            if case .success = result {
                throw MobileCheckFailure("Wrong pairing key unexpectedly succeeded")
            }
        }

        checkCase("Android JNI and iOS switch Mac application and window scopes") {
            try MainActor.assumeIsolated {
                try checkMobileRemoteApplication()
                try checkAndroidRemoteApplication(dylibPath)
            }
        }

        checkCase("Android JNI core parses invitations, commits DTLS media, delivers Annex-B frames and pauses/resumes cleanly") {
            let android = try AndroidNativeDylib(path: dylibPath)
            let sampleInvite = try ConnectionInvitation(address: "tailscale:100.64.9.8", port: 5908, key: key)
            let parsed = try android.parseInvitation("  " + sampleInvite.text + "\n")
            try require(parsed["ok"] as? Bool == true && parsed["address"] as? String == "tailscale:100.64.9.8",
                        "Android JNI invitation parser failed")

            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }

            let handle = try android.startViewer(config: [
                "host": "127.0.0.1",
                "port": Int(host.port),
                "code": key.code,
                "longestEdge": 1280,
                "framesPerSecond": 30,
                "megabits": 8,
                "autoReconnect": false,
                "allowUdp": true,
                "deviceId": UUID().uuidString,
                "deviceName": "检查用 Android 手机"
            ])
            try require(handle > 0, "Android JNI viewerStart returned 0")
            defer { android.stopViewer(handle) }

            var sawConnected = false
            var sawMediaCommitted = false
            var decodedFrames = 0
            try waitUntil("Android JNI viewer commits media and receives 8 frames") {
                for ev in (try? android.pollEvents(handle)) ?? [] {
                    switch ev["event"] as? String {
                    case "connected":
                        if ev["name"] as? String == "移动端互通检查主机" { sawConnected = true }
                    case "mediaCommitted":
                        sawMediaCommitted = true
                    default:
                        break
                    }
                }
                while let (meta, annexB) = android.popFrame(handle) {
                    guard annexB.starts(with: [0, 0, 0, 1]) else { return false }
                    _ = android.markDecoded(handle, sequence: meta.sequence)
                    decodedFrames += 1
                }
                return sawConnected && sawMediaCommitted && decodedFrames >= 8
            }

            // Pause and resume round-trip.
            try require(try android.sendCommand(handle, ["op": "pause", "paused": true]) == 0, "Pause command failed")
            try waitUntil("host enters paused state") { host.state.get().paused }
            try require(try android.sendCommand(handle, ["op": "pause", "paused": false]) == 0, "Resume command failed")
            try waitUntil("host resumes from pause") { !host.state.get().paused }
            try require(host.state.get().failures.isEmpty, "Host recorded failures against Android JNI viewer: \(host.state.get().failures)")
        }

        checkCase("iOS MobileViewerSession + MobileDeviceStore + LatestMobileFrameMailbox handles pause, input release and auto-reconnect") {
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("quietdesk-mwp2-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let secrets = InMemoryMobileSecretStore()
            let store = MobileDeviceStore(directory: tmpDir, secrets: secrets)
            let hostDeviceID = UUID()
            var host: SyntheticMacHost? = try SyntheticMacHost(key: key, packets: packets, hostDeviceID: hostDeviceID)
            defer { host?.stop() }
            let boundPort = host!.port

            let saved = try store.upsert(address: "127.0.0.1", port: boundPort, name: "初始备注",
                                         customName: "QA Renamed", code: key.code)
            try require(store.loadPairingCode(for: saved.id) == key.code, "Secret store round-trip failed")

            let viewer = MainActor.assumeIsolated { MobileViewerSession(store: store) }
            defer { MainActor.assumeIsolated { viewer.disconnect() } }

            MainActor.assumeIsolated {
                viewer.start(MobileViewerSession.Target(
                    recordID: saved.id,
                    displayTitle: saved.displayName,
                    host: "127.0.0.1",
                    port: boundPort,
                    key: key,
                    autoReconnect: true
                ))
            }

            try waitUntil("MobileViewerSession connects, exchanges identity and populates LatestMobileFrameMailbox") {
                MainActor.assumeIsolated { viewer.phase == .connected && viewer.decodedFrameCount >= 4 }
                    && host?.state.get().receivedDeviceID == store.localIdentity.id
            }
            try require(MainActor.assumeIsolated { viewer.mailbox.takeLatest() != nil }, "Mailbox had no sample buffer")
            try require(store.records().first?.deviceID == hostDeviceID, "Confirmed host deviceID not persisted")

            // ScenePhase backgrounding releases input and pauses host capture; foregrounding resumes.
            MainActor.assumeIsolated { viewer.setSceneBackgrounded(true) }
            try waitUntil("host receives releaseInput and pause") {
                guard let s = host?.state.get() else { return false }
                return s.paused && s.releaseInputCount >= 1
            }
            MainActor.assumeIsolated { viewer.setSceneBackgrounded(false) }
            try waitUntil("host resumes after foregrounding") { host?.state.get().paused == false }

            // Drop host, confirm viewer enters .reconnecting, then restart host on the same port and verify recovery.
            host?.stop()
            host = nil
            try waitUntil("MobileViewerSession enters reconnecting state") {
                MainActor.assumeIsolated {
                    if case .reconnecting = viewer.phase { return true }
                    return false
                }
            }
            host = try SyntheticMacHost(key: key, packets: packets, preferredPort: boundPort, hostDeviceID: hostDeviceID)
            MainActor.assumeIsolated { viewer.retryNow() }
            let baselineFrames = MainActor.assumeIsolated { viewer.decodedFrameCount }
            try waitUntil("MobileViewerSession reconnects and decodes fresh frames") {
                MainActor.assumeIsolated { viewer.phase == .connected && viewer.decodedFrameCount >= baselineFrames + 3 }
            }
            let restored = MobileDeviceStore(directory: tmpDir, secrets: secrets).records().first
            try require(restored?.name == MainActor.assumeIsolated { viewer.hostName } && restored?.name != "QA Renamed" &&
                        restored?.customName == "QA Renamed" && restored?.displayName == "QA Renamed",
                        "Reconnecting with a different host name did not retain the saved device alias")
        }

        checkCase("Android JNI offline QR luminance decoder scans Swift-encoded ConnectionInvitation QR images and reconnects via retryNow") {
            let android = try AndroidNativeDylib(path: dylibPath)
            try require(android.normalizePairingCode("  " + key.code.lowercased() + " ") == key.code, "Pairing code normalization failed")
            try require(android.normalizePairingCode("not-a-valid-code").isEmpty, "Invalid pairing code was not rejected")

            let invite = try ConnectionInvitation(address: "192.168.50.12", port: 5908, key: key)
            guard let matrix = ConnectionQRCode.encodeMatrix(Data(invite.text.utf8)) else {
                throw MobileCheckFailure("ConnectionQRCode.encodeMatrix returned nil")
            }
            let scale = 6
            let quiet = 8
            let width = (matrix.size + quiet * 2) * scale + 7
            let height = (matrix.size + quiet * 2) * scale + 5
            let stride = width + 24
            var yPlane = [UInt8](repeating: 235, count: stride * height)
            for py in 0..<height {
                for px in 0..<width {
                    let mx = px / scale - quiet
                    let my = py / scale - quiet
                    let dark = mx >= 0 && my >= 0 && mx < matrix.size && my >= 0 && my < matrix.size && matrix.modules[my * matrix.size + mx]
                    yPlane[py * stride + px] = dark ? 22 : UInt8(205 + ((px + py) % 35))
                }
            }
            let decodedQR = try android.decodeQrLuminance(yPlane, width: width, height: height, rowStride: stride)
            try require(decodedQR["ok"] as? Bool == true && decodedQR["text"] as? String == invite.text,
                        "Android JNI decodeQrLuminance failed: \(decodedQR)")

            // Verify Android auto-reconnect + idle/retryNow control commands.
            var host: SyntheticMacHost? = try SyntheticMacHost(key: key, packets: packets)
            defer { host?.stop() }
            let boundPort = host!.port
            let handle = try android.startViewer(config: [
                "host": "127.0.0.1",
                "port": Int(boundPort),
                "code": key.code,
                "autoReconnect": true,
                "allowUdp": true
            ])
            defer { android.stopViewer(handle) }

            var initialConnected = false
            try waitUntil("Android viewer establishes initial connection") {
                for ev in (try? android.pollEvents(handle)) ?? [] where ev["event"] as? String == "connected" {
                    initialConnected = true
                }
                while let (meta, _) = android.popFrame(handle) { _ = android.markDecoded(handle, sequence: meta.sequence) }
                return initialConnected
            }

            host?.stop()
            host = nil
            var sawReconnecting = false
            try waitUntil("Android viewer reports reconnecting event") {
                for ev in (try? android.pollEvents(handle)) ?? [] where ev["event"] as? String == "reconnecting" {
                    sawReconnecting = true
                }
                return sawReconnecting
            }

            host = try SyntheticMacHost(key: key, packets: packets, preferredPort: boundPort)
            try require(try android.sendCommand(handle, ["op": "retryNow"]) == 0, "Android retryNow failed")
            var reconnected = false
            try waitUntil("Android viewer reconnects after retryNow") {
                for ev in (try? android.pollEvents(handle)) ?? [] where ev["event"] as? String == "connected" {
                    reconnected = true
                }
                while let (meta, _) = android.popFrame(handle) { _ = android.markDecoded(handle, sequence: meta.sequence) }
                return reconnected
            }
        }

        checkCase("iOS touch takeover suppresses a pinch and releases only a previously pressed button") {
            var gate = MobileTouchPointerGate()
            gate.beginSequence()
            try require(!gate.takeOver(), "Pure pinch emitted a release without a prior down")
            try require(!gate.allowsSingleFinger && !gate.beginButton(),
                        "Pending tap or drag could dispatch after the second finger landed")
            try require(!gate.endButton(), "Lifting a pinch emitted an unmatched up")
            try require(!gate.allowsSingleFinger, "Ending a pinch re-enabled its remaining finger")
            gate.beginSequence()
            try require(gate.allowsSingleFinger && gate.beginButton(), "New single-finger gesture stayed blocked")
            try require(gate.takeOver(), "Late pinch failed to release an already pressed button")
            try require(!gate.beginButton() && !gate.endButton(), "Late pinch could restart or release a drag twice")
            gate.rejectTwoFingerTap()
            try require(!gate.allowsTwoFingerTap, "Extra contact did not fence off a right click")
            gate.beginSequence()
            try require(gate.allowsTwoFingerTap && gate.beginButton() && gate.endButton(),
                        "New contact did not restore tap and drag")
        }

        checkCase("iOS touch tap history counts only nearby, quick repeat taps") {
            var history = MobileTouchTapHistory()
            try require(history.register(at: .zero, time: 1) == 1, "Initial tap was not single")
            try require(history.register(at: CGPoint(x: 5, y: 5), time: 1.2) == 2, "Deliberate double tap was lost")
            try require(history.register(at: CGPoint(x: 20, y: 5), time: 1.3) == 1, "Distant touch became a double click")
            try require(history.register(at: CGPoint(x: 20, y: 5), time: 1.6) == 1, "Slow touch became a double click")
            history.reset()
            try require(history.register(at: CGPoint(x: 20, y: 5), time: 1.7) == 1, "Reset did not clear click history")
        }

        checkCase("iOS MobileViewerSession + MobileInputMapper negotiates CursorShape, sticky shortcuts, relative mouse and Chinese typeTextV1") {
            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }

            let viewer = MainActor.assumeIsolated { MobileViewerSession() }
            defer { MainActor.assumeIsolated { viewer.disconnect() } }
            try require(MainActor.assumeIsolated { viewer.touchMode == .directTouch },
                        "A new viewer did not default to screen touch")

            try require(MobileKeyMap.macKeyCode(for: .keyC) == 0x08 && MobileKeyMap.macKeyCode(for: .F5) == 0x60,
                        "GCKeyCode mapping mismatch")

            MainActor.assumeIsolated {
                viewer.start(MobileViewerSession.Target(
                    displayTitle: "输入互通主机",
                    host: "127.0.0.1",
                    port: host.port,
                    key: key,
                    autoReconnect: false
                ))
            }

            try waitUntil("iOS viewer receives independent CursorImage and decodes video") {
                MainActor.assumeIsolated {
                    viewer.phase == .connected && viewer.decodedFrameCount >= 2 && viewer.cursorImage != nil
                }
            }

            // Trackpad motion, right-click, phased scroll, relative mouse delta, one-shot Cmd+C, and Chinese typeTextV1.
            MainActor.assumeIsolated {
                viewer.moveTrackpad(dxPoints: 24, dyPoints: -12, dtSeconds: 0.016, dragging: false)
                viewer.click(button: 1, clicks: 1)
                viewer.sendScroll(deltaX: 0, deltaY: -40, phase: .began)
                viewer.sendScroll(deltaX: 0, deltaY: -40, phase: .ended)
                viewer.sendRelativeMouseDelta(dx: 18, dy: 9, dragging: false)

                viewer.stickyModifiers.command.cycle() // .oneShot
                viewer.sendCommittedText("c")
                viewer.sendCommittedText("你好，远程桌面！")
            }

            try require(MainActor.assumeIsolated { !viewer.stickyModifiers.command.isActive },
                        "One-shot sticky Command modifier did not auto-clear after shortcut")

            try waitUntil("host receives pointer, scroll, relative mouse, Cmd+C and Chinese TypeTextRequest") {
                let s = host.state.get()
                let hasRightClick = s.receivedInputs.contains { $0.kind == .down && $0.button == 1 }
                let hasRelative = s.receivedInputs.contains { $0.relativeMouse == true && $0.pointerDeltaX == 18 }
                let hasCmdC = s.receivedInputs.contains { $0.kind == .keyDown && $0.keyCode == 0x08 && ($0.flags & (1 << 20)) != 0 }
                let hasChinese = s.receivedTypeTexts.contains { $0.text == "你好，远程桌面！" && !$0.submitReturn }
                return hasRightClick && hasRelative && hasCmdC && hasChinese
            }
            try waitUntil("viewer receives TypeTextResult confirmation") {
                MainActor.assumeIsolated { viewer.lastTypeTextResult?.typedCount == "你好，远程桌面！".count }
            }
            try require(host.state.get().failures.isEmpty, "Host recorded failures during iOS M-WP3 check: \(host.state.get().failures)")
        }

        checkCase("Android JNI delivers CursorShape PNG, maps physical Android keys + sticky modifiers, and executes typeTextV1") {
            let android = try AndroidNativeDylib(path: dylibPath)
            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }

            let handle = try android.startViewer(config: [
                "host": "127.0.0.1",
                "port": Int(host.port),
                "code": key.code,
                "autoReconnect": false,
                "allowUdp": true
            ])
            defer { android.stopViewer(handle) }

            var sawCursorWithImage = false
            var sawTypeTextCapability = false
            try waitUntil("Android JNI receives cursor image after media commit") {
                for ev in (try? android.pollEvents(handle)) ?? [] {
                    switch ev["event"] as? String {
                    case "connected":
                        sawTypeTextCapability = (ev["typeText"] as? Bool) == true
                    case "cursor":
                        if ev["hasImage"] as? Bool == true { sawCursorWithImage = true }
                    default:
                        break
                    }
                }
                while let (meta, _) = android.popFrame(handle) { _ = android.markDecoded(handle, sequence: meta.sequence) }
                return sawTypeTextCapability && sawCursorWithImage
            }

            guard let png = android.getCursorPng(handle), png.starts(with: [0x89, 0x50, 0x4E, 0x47]) else {
                throw MobileCheckFailure("Android qd_mobile_viewer_cursor_png did not return valid PNG")
            }

            // Send Android KEYCODE_C (31) with sticky Command flag ((1 << 20) | 0x08), switchInputSource, and Chinese typeText.
            let cmdFlag: UInt64 = (1 << 20) | 0x08
            try require(try android.sendCommand(handle, [
                "op": "androidKey", "keyCode": 31, "down": true, "repeat": false, "metaState": 0, "stickyFlags": cmdFlag
            ]) == 0, "androidKey down failed")
            try require(try android.sendCommand(handle, [
                "op": "androidKey", "keyCode": 31, "down": false, "repeat": false, "metaState": 0, "stickyFlags": cmdFlag
            ]) == 0, "androidKey up failed")
            try require(try android.sendCommand(handle, [
                "op": "inputAction", "action": "switchInputSource"
            ]) == 0, "inputAction failed")
            try require(try android.sendCommand(handle, [
                "op": "typeText", "text": "安卓中文键入测试", "submitReturn": true
            ]) == 0, "typeText command failed")

            var sawInputStatus = false
            var sawTypeResult = false
            try waitUntil("Android JNI completes Cmd+C, inputStatus echo, and typeTextResult") {
                for ev in (try? android.pollEvents(handle)) ?? [] {
                    if ev["event"] as? String == "inputStatus" && ev["message"] as? String == "ABC" {
                        sawInputStatus = true
                    }
                    if ev["event"] as? String == "typeTextResult" && ev["typedCount"] as? Int == 8 {
                        sawTypeResult = true
                    }
                }
                return sawInputStatus && sawTypeResult
            }
            let hostState = host.state.get()
            try require(hostState.receivedInputs.contains { $0.kind == .keyDown && $0.keyCode == 0x08 && ($0.flags & (1 << 20)) != 0 },
                        "Host did not receive Android Cmd+C")
            try require(hostState.receivedTypeTexts.contains { $0.text == "安卓中文键入测试" && $0.submitReturn },
                        "Host did not receive Android TypeTextRequest with submitReturn=true")
            try require(hostState.failures.isEmpty, "Host recorded failures during Android M-WP3 check: \(hostState.failures)")
        }

        checkCase("iOS MobileViewerSession M-WP4 decodes Opus audio, switches displays, applies effects/unlock and transfers clipboard/files") {
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("quietdesk-ios-mwp4-\(UUID().uuidString)", isDirectory: true)
            let srcDir = tmpDir.appendingPathComponent("src", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let sampleFile = srcDir.appendingPathComponent("report.txt")
            let sampleContent = Data("QuietDesk iOS M-WP4 file payload\n".utf8)
            try sampleContent.write(to: sampleFile)

            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }

            let viewer = MainActor.assumeIsolated {
                MobileViewerSession(enableHardwareAudioOutput: false, clipboardBaseDirectory: tmpDir.appendingPathComponent("viewer", isDirectory: true))
            }
            defer { MainActor.assumeIsolated { viewer.disconnect() } }

            MainActor.assumeIsolated {
                viewer.start(MobileViewerSession.Target(
                    displayTitle: "M-WP4 iOS 检查主机",
                    host: "127.0.0.1",
                    port: host.port,
                    key: key,
                    autoReconnect: false
                ))
            }

            try waitUntil("iOS viewer identifies the macOS host, negotiates Show Desktop and receives 2 displays") {
                MainActor.assumeIsolated {
                    viewer.phase == .connected && viewer.hostPlatform == "macos" && viewer.supportsShowDesktop
                        && viewer.supportsLockScreenAction && viewer.supportsRestartSystem && !viewer.supportsShutDownSystem
                        && viewer.displays.count == 2 && viewer.decodedFrameCount >= 2
                }
            }

            // 1. Opus 48kHz stereo audio decode
            MainActor.assumeIsolated { viewer.setRemoteAudioEnabled(true) }
            try waitUntil("iOS viewer decodes Opus stereo audio chunks") {
                MainActor.assumeIsolated { viewer.remoteAudioEnabled && viewer.decodedAudioChunks >= 5 }
            }

            // 2. Multi-display switch (1 -> 2, 640x480)
            MainActor.assumeIsolated { viewer.selectDisplay(2) }
            try waitUntil("iOS viewer switches to display 2 (640x480)") {
                MainActor.assumeIsolated { viewer.selectedDisplayID == 2 && viewer.videoWidth == 640 && viewer.videoHeight == 480 }
            }

            // 3. Session effects, remote screen unlock, and desktop Space action
            let desiredEffects = SessionEffectsState(muted: true, privacy: true, lockOnDisconnect: true, dimBuiltInDisplay: true)
            try MainActor.assumeIsolated {
                viewer.setSessionEffects(desiredEffects)
                try viewer.unlockRemoteScreen(password: "QuietDeskPass!")
                viewer.sendDesktopAction(.missionControl)
            }
            try waitUntil("iOS viewer confirms sessionEffects, unlock and desktopAction") {
                MainActor.assumeIsolated {
                    viewer.sessionEffects == desiredEffects && !viewer.remoteScreenLocked && viewer.lastUnlockResult?.outcome == .unlocked
                } && host.state.get().desktopActions.contains(.missionControl)
            }
            MainActor.assumeIsolated { _ = viewer.sendDesktopAction(.showDesktop) }
            try waitUntil("iOS viewer sends the negotiated Show Desktop action") {
                host.state.get().desktopActions.contains(.showDesktop)
            }
            MainActor.assumeIsolated {
                viewer.sendDesktopAction(.lockScreen)
                viewer.sendDesktopAction(.shutDownSystem)
                viewer.sendDesktopAction(.restartSystem)
            }
            try waitUntil("iOS system actions honor capability and deliver the restart error") {
                host.state.get().desktopActions.contains(.lockScreen)
                    && MainActor.assumeIsolated { viewer.lastDesktopActionError == "合成主机拒绝重启" }
            }
            try require(!host.state.get().desktopActions.contains(.shutDownSystem), "iOS sent unadvertised shutdown")

            // 4. On-demand clipboard pull from host
            host.stageClipboardText("来自主机按需剪贴板文本")
            try waitUntil("iOS viewer receives remoteClipboardManifest") {
                MainActor.assumeIsolated { viewer.remoteClipboardManifest?.kind == .text }
            }
            MainActor.assumeIsolated { viewer.pullRemoteClipboard() }
            try waitUntil("iOS viewer pulls on-demand clipboard text") {
                MainActor.assumeIsolated { viewer.lastReceivedClipboardText == "来自主机按需剪贴板文本" }
            }

            // 5. Explicit-approval file offer from host -> viewer saves file
            host.sendFiles([sampleFile])
            try waitUntil("iOS viewer receives incoming file offer") {
                MainActor.assumeIsolated { viewer.pendingFileOffer?.names == ["report.txt"] }
            }
            MainActor.assumeIsolated { viewer.respondToFileOffer(accept: true) }
            try waitUntil("iOS viewer saves approved file to ReceivedFiles") {
                MainActor.assumeIsolated { !viewer.savedFileURLs.isEmpty }
            }
            let savedURL = MainActor.assumeIsolated { viewer.savedFileURLs[0] }
            try require(try Data(contentsOf: savedURL) == sampleContent, "Saved iOS file content mismatch")
            try require(host.state.get().failures.isEmpty, "Host recorded failures during iOS M-WP4 check: \(host.state.get().failures)")
        }

        checkCase("Android JNI M-WP4 decodes 48kHz float PCM audio, switches displays, applies effects/unlock and transfers clipboard/files") {
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("quietdesk-android-mwp4-\(UUID().uuidString)", isDirectory: true)
            let srcDir = tmpDir.appendingPathComponent("src", isDirectory: true)
            let androidStorage = tmpDir.appendingPathComponent("android_storage", isDirectory: true)
            try FileManager.default.createDirectory(at: srcDir, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: androidStorage, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let sampleFile = srcDir.appendingPathComponent("android-note.txt")
            let sampleContent = Data("Android file transfer OK\n".utf8)
            try sampleContent.write(to: sampleFile)

            let android = try AndroidNativeDylib(path: dylibPath)
            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }

            let handle = try android.startViewer(config: [
                "host": "127.0.0.1",
                "port": Int(host.port),
                "code": key.code,
                "autoReconnect": false,
                "allowUdp": true,
                "storageDir": androidStorage.path
            ])
            defer { android.stopViewer(handle) }

            var sawDisplays = false
            var sawConnected = false
            try waitUntil("Android JNI negotiates the macOS desktop action and receives the initial display list") {
                for ev in (try? android.pollEvents(handle)) ?? [] {
                    if ev["event"] as? String == "connected",
                       ev["hostPlatform"] as? String == "macos",
                       ev["showDesktop"] as? Bool == true,
                       ev["lockScreenAction"] as? Bool == true,
                       ev["restartSystem"] as? Bool == true,
                       ev["shutDownSystem"] as? Bool == false {
                        sawConnected = true
                    }
                    if ev["event"] as? String == "displays",
                       let list = ev["displays"] as? [[String: Any]], list.count == 2 {
                        sawDisplays = true
                    }
                }
                while let (meta, _) = android.popFrame(handle) { _ = android.markDecoded(handle, sequence: meta.sequence) }
                return sawConnected && sawDisplays
            }

            // 1. Enable remote audio and pop decoded 48 kHz stereo Float32 PCM chunks
            try require(try android.sendCommand(handle, ["op": "remoteAudio", "enabled": true]) == 0, "Android remoteAudio enable failed")
            var pcmChunks = 0
            var sawNonZeroSample = false
            try waitUntil("Android JNI pops decoded 48kHz stereo PCM audio") {
                _ = try? android.pollEvents(handle)
                while let (meta, _) = android.popFrame(handle) { _ = android.markDecoded(handle, sequence: meta.sequence) }
                while let pcm = android.popAudioPcm(handle) {
                    if pcm.count == 1920 {
                        pcmChunks += 1
                        if pcm.contains(where: { abs($0) > 0.001 }) { sawNonZeroSample = true }
                    }
                }
                return pcmChunks >= 4 && sawNonZeroSample
            }

            // 2. Switch display -> 2, apply sessionEffects, unlockSession, and desktopAction
            try require(try android.sendCommand(handle, ["op": "selectDisplay", "displayId": 2]) == 0, "selectDisplay failed")
            try require(try android.sendCommand(handle, [
                "op": "sessionEffects",
                "muted": true,
                "privacy": true,
                "lockOnDisconnect": true,
                "dimBuiltInDisplay": true
            ]) == 0, "sessionEffects failed")
            try require(try android.sendCommand(handle, ["op": "unlockSession", "password": "AndroidUnlock!"]) == 0, "unlockSession failed")
            try require(try android.sendCommand(handle, ["op": "desktopAction", "action": "nextSpace"]) == 0, "desktopAction failed")
            try require(try android.sendCommand(handle, ["op": "desktopAction", "action": "showDesktop"]) == 0, "Show Desktop failed")
            let lockID = UUID().uuidString.lowercased()
            try require(try android.sendCommand(handle, ["op": "desktopAction", "action": "lockScreen", "requestId": lockID]) == 0, "Lock Screen failed")
            try require(try android.sendCommand(handle, ["op": "desktopAction", "action": "shutDownSystem"]) == 0, "Shutdown command failed")
            try require(try android.sendCommand(handle, ["op": "desktopAction", "action": "restartSystem"]) == 0, "Restart command failed")

            var displaySwitched = false
            var effectsConfirmed = false
            var unlockConfirmed = false
            var restartError = false
            var lockReply = false
            try waitUntil("Android JNI confirms display 2, sessionEffects and sessionUnlock") {
                for ev in (try? android.pollEvents(handle)) ?? [] {
                    switch ev["event"] as? String {
                    case "displays":
                        if (ev["selected"] as? Int) == 2 { displaySwitched = true }
                    case "sessionEffects":
                        if ev["muted"] as? Bool == true && ev["privacy"] as? Bool == true
                            && ev["lockOnDisconnect"] as? Bool == true && ev["dimBuiltInDisplay"] as? Bool == true {
                            effectsConfirmed = true
                        }
                    case "sessionUnlock":
                        if ev["outcome"] as? String == "unlocked" { unlockConfirmed = true }
                    case "desktopAction":
                        if ev["requestId"] as? String == lockID { lockReply = true }
                        if ev["error"] as? String == "合成主机拒绝重启" { restartError = true }
                    default:
                        break
                    }
                }
                let desktopActions = host.state.get().desktopActions
                return displaySwitched && effectsConfirmed && unlockConfirmed && restartError && lockReply
                    && desktopActions.contains(.nextSpace) && desktopActions.contains(.showDesktop) && desktopActions.contains(.lockScreen)
            }
            try require(!host.state.get().desktopActions.contains(.shutDownSystem), "Android sent unadvertised shutdown")

            // 3. On-demand clipboard pull
            host.stageClipboardText("Android 拉取剪贴板测试")
            var sawManifest = false
            try waitUntil("Android JNI receives clipboardManifest") {
                for ev in (try? android.pollEvents(handle)) ?? [] {
                    if ev["event"] as? String == "clipboardManifest" && ev["kind"] as? String == "text" {
                        sawManifest = true
                    }
                }
                return sawManifest
            }
            try require(try android.sendCommand(handle, ["op": "pullRemoteClipboard"]) == 0, "pullRemoteClipboard failed")
            var pulledText: String?
            try waitUntil("Android JNI receives pulled clipboardText") {
                for ev in (try? android.pollEvents(handle)) ?? [] where ev["event"] as? String == "clipboardText" {
                    pulledText = ev["text"] as? String
                }
                return pulledText == "Android 拉取剪贴板测试"
            }

            // 4. Explicit file offer approval & disk save
            host.sendFiles([sampleFile])
            var sawOffer = false
            try waitUntil("Android JNI receives fileOffer") {
                for ev in (try? android.pollEvents(handle)) ?? [] where ev["event"] as? String == "fileOffer" {
                    let names = ev["names"] as? [String]
                    if names == ["android-note.txt"] { sawOffer = true }
                }
                return sawOffer
            }
            try require(try android.sendCommand(handle, ["op": "respondFileOffer", "accept": true]) == 0, "respondFileOffer failed")
            var receivedPaths: [String] = []
            try waitUntil("Android JNI saves approved file and emits filesReceived") {
                for ev in (try? android.pollEvents(handle)) ?? [] where ev["event"] as? String == "filesReceived" {
                    if ev["success"] as? Bool == true, let p = ev["paths"] as? [String] {
                        receivedPaths = p
                    }
                }
                return !receivedPaths.isEmpty
            }
            try require(try Data(contentsOf: URL(fileURLWithPath: receivedPaths[0])) == sampleContent,
                        "Saved Android file content mismatch")
            try require(host.state.get().failures.isEmpty, "Host recorded failures during Android M-WP4 check: \(host.state.get().failures)")
        }

        let relayProcess = try LocalRelayNodeProcess(relayBinaryPath: relayBinPath)
        defer { relayProcess.stop() }

        checkCase("iOS MobileViewerSession + MobileRelayStore M-WP5 pins relay cert, rejects mismatched cert, falls back from unreachable direct IP, and upgrades QDP1 hole-punching") {
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("quietdesk-ios-mwp5-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }

            let onlineBox = SharedBox(false)
            let registration = try RelayHostRegistration(
                endpoint: relayProcess.endpoint,
                accessKey: relayProcess.accessKey,
                deviceID: host.hostDeviceID,
                ownerKey: relayProcess.ownerKey,
                localPort: host.port,
                trustedCertificate: relayProcess.certificate,
                peerAssist: .automatic
            )
            registration.onStatus = { status in
                if case .online = status { onlineBox.update { $0 = true } }
            }
            host.attachRelayRegistration(registration)
            registration.start()
            try waitUntil("RelayHostRegistration comes online on local quietdesk-relay") { onlineBox.get() }

            // 1. Probe relay leaf certificate & persist pinned node in MobileRelayStore
            let probedBox = SharedBox<Result<RelayNodeCertificate, Error>?>(nil)
            Task {
                do {
                    let cert = try await MobileRelayStore.probeCertificate(endpoint: relayProcess.endpoint)
                    probedBox.update { $0 = .success(cert) }
                } catch {
                    probedBox.update { $0 = .failure(error) }
                }
            }
            try waitUntil("MobileRelayStore.probeCertificate completes") { probedBox.get() != nil }
            let probedCert = try probedBox.get()!.get()
            try require(probedCert.fingerprint == relayProcess.certificate.fingerprint, "Probed certificate fingerprint mismatch")

            let relayStore = MobileRelayStore(directory: tmpDir, secrets: InMemoryMobileRelaySecretStore())
            try relayStore.upsert(
                endpoint: relayProcess.endpoint,
                customName: "本地测试中继",
                accessKeyHex: relayProcess.accessKeyHex,
                pinnedCertificate: probedCert,
                peerAssist: .automatic
            )

            // 2. Inspect node & confirm target host device is online with peerAssistV1
            let inspectBox = SharedBox<Result<(measurement: RelayNodeProbe.Measurement, info: RelayNodeInspector.Info), Error>?>(nil)
            let targetDev = host.hostDeviceID
            Task {
                do {
                    let res = try await relayStore.inspectNode(endpoint: relayProcess.endpoint, targetDeviceID: targetDev)
                    inspectBox.update { $0 = .success(res) }
                } catch {
                    inspectBox.update { $0 = .failure(error) }
                }
            }
            try waitUntil("MobileRelayStore.inspectNode completes") { inspectBox.get() != nil }
            let (_, nodeInfo) = try inspectBox.get()!.get()
            try require(nodeInfo.deviceOnline == true, "Relay inspect did not report deviceOnline == true")
            try require(nodeInfo.capabilities.contains("assist"), "Relay capabilities missing assist: \(nodeInfo.capabilities)")

            // 3. Mismatched pinned certificate must be rejected before establishing session
            let badViewer = MainActor.assumeIsolated { MobileViewerSession(enableHardwareAudioOutput: false) }
            defer { MainActor.assumeIsolated { badViewer.disconnect() } }
            let relayRoute = try RelayConnectionInfo(endpoint: relayProcess.endpoint, deviceID: host.hostDeviceID, strategy: .relay)
            MainActor.assumeIsolated {
                badViewer.start(MobileViewerSession.Target(
                    displayTitle: "证书不匹配测试",
                    host: "",
                    port: 5908,
                    key: key,
                    autoReconnect: false,
                    relay: relayRoute,
                    relayAccessKey: relayProcess.accessKey,
                    relayCertificate: relayProcess.wrongCertificate,
                    relayPeerAssist: .automatic
                ))
            }
            try waitUntil("Wrong-pinned-cert iOS viewer terminates with error") {
                MainActor.assumeIsolated {
                    if case .ended = badViewer.phase { return true }
                    return false
                }
            }
            MainActor.assumeIsolated { badViewer.disconnect() }

            // 4. Automatic strategy falls back from unreachable direct port (127.0.0.1:1) to Relay + QDP1 direct UDP upgrade
            let autoRoute = try RelayConnectionInfo(endpoint: relayProcess.endpoint, deviceID: host.hostDeviceID, strategy: .automatic)
            let viewer = MainActor.assumeIsolated { MobileViewerSession(enableHardwareAudioOutput: false) }
            defer { MainActor.assumeIsolated { viewer.disconnect() } }
            MainActor.assumeIsolated {
                viewer.start(MobileViewerSession.Target(
                    displayTitle: "自动降级与打洞主机",
                    host: "127.0.0.1",
                    port: 1,
                    key: key,
                    autoReconnect: false,
                    relay: autoRoute,
                    relayAccessKey: relayProcess.accessKey,
                    relayCertificate: probedCert,
                    relayPeerAssist: .automatic
                ))
            }
            try waitUntil("iOS viewer falls back to Relay, decodes frames, and upgrades QDP1 direct UDP path", seconds: 16) {
                MainActor.assumeIsolated {
                    guard case .direct = viewer.relayPeerPathState else { return false }
                    return viewer.phase == .connected
                        && viewer.usingRelayTransport
                        && viewer.decodedFrameCount >= 6
                }
            }
            try require(host.state.get().failures.isEmpty, "Host recorded failures during iOS M-WP5 check: \(host.state.get().failures)")
        }

        checkCase("Android JNI M-WP5 probes & pins relay cert, rejects mismatched cert, falls back via automatic strategy, and upgrades Rust QDP1 hole-punching against Swift host") {
            let android = try AndroidNativeDylib(path: dylibPath)
            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }

            let onlineBox = SharedBox(false)
            let registration = try RelayHostRegistration(
                endpoint: relayProcess.endpoint,
                accessKey: relayProcess.accessKey,
                deviceID: host.hostDeviceID,
                ownerKey: relayProcess.ownerKey,
                localPort: host.port,
                trustedCertificate: relayProcess.certificate,
                peerAssist: .automatic
            )
            registration.onStatus = { status in
                if case .online = status { onlineBox.update { $0 = true } }
            }
            host.attachRelayRegistration(registration)
            registration.start()
            try waitUntil("RelayHostRegistration comes online for Android M-WP5") { onlineBox.get() }

            // 1. Probe certificate via Rust JNI C ABI
            let probed = try android.relayProbeCert(relayProcess.endpoint.address)
            try require(probed["ok"] as? Bool == true, "Android relayProbeCert failed: \(probed)")
            try require(probed["fingerprint"] as? String == relayProcess.certificate.fingerprint,
                        "Android relayProbeCert fingerprint mismatch")
            guard let pinnedDerBase64 = probed["derBase64"] as? String, !pinnedDerBase64.isEmpty else {
                throw MobileCheckFailure("Android relayProbeCert missing derBase64")
            }

            // 2. Inspect relay node & verify online status + capabilities
            let inspected = try android.relayInspect([
                "endpoint": relayProcess.endpoint.address,
                "accessKey": relayProcess.accessKeyHex,
                "pinnedCert": pinnedDerBase64,
                "deviceId": host.hostDeviceID.uuidString
            ])
            try require(inspected["ok"] as? Bool == true && inspected["deviceOnline"] as? Bool == true,
                        "Android relayInspect failed: \(inspected)")
            let caps = (inspected["capabilities"] as? [String]) ?? []
            try require(caps.contains("assist"), "Android relayInspect missing assist: \(caps)")

            // 3. Reject mismatched pinned certificate
            let wrongDerBase64 = relayProcess.wrongCertificate.der.base64EncodedString()
            let badHandle = try android.startViewer(config: [
                "host": "",
                "port": 5908,
                "code": key.code,
                "autoReconnect": false,
                "allowUdp": true,
                "relayEndpoint": relayProcess.endpoint.address,
                "relayAccessKey": relayProcess.accessKeyHex,
                "relayDeviceId": host.hostDeviceID.uuidString,
                "relayStrategy": "relay",
                "relayPeerAssist": "automatic",
                "relayPinnedCert": wrongDerBase64
            ])
            try require(badHandle > 0, "Wrong-cert viewer failed to start")
            var badEnded = false
            var badConnected = false
            try waitUntil("Wrong-pinned-cert Android JNI viewer terminates without connecting") {
                for ev in (try? android.pollEvents(badHandle)) ?? [] {
                    if ev["event"] as? String == "connected" { badConnected = true }
                    if ev["event"] as? String == "ended" { badEnded = true }
                }
                return badEnded
            }
            android.stopViewer(badHandle)
            try require(!badConnected, "Android JNI viewer unexpectedly connected despite mismatched pinned certificate")

            // 4. Automatic strategy falls back from unreachable 127.0.0.1:1 to Relay + upgrades QDP1 hole-punching
            let handle = try android.startViewer(config: [
                "host": "127.0.0.1",
                "port": 1,
                "code": key.code,
                "autoReconnect": false,
                "allowUdp": true,
                "relayEndpoint": relayProcess.endpoint.address,
                "relayAccessKey": relayProcess.accessKeyHex,
                "relayDeviceId": host.hostDeviceID.uuidString,
                "relayStrategy": "automatic",
                "relayPeerAssist": "automatic",
                "relayPinnedCert": pinnedDerBase64
            ])
            try require(handle > 0, "Android automatic relay viewer failed to start")
            defer { android.stopViewer(handle) }

            var sawConnected = false
            var sawMediaCommitted = false
            var sawCommittedUDP = false
            var sawDirectPeerPath = false
            var decodedFrames = 0
            try waitUntil("Android JNI viewer falls back to Relay, commits DTLS, decodes frames, and upgrades QDP1 directSrflx", seconds: 16) {
                for ev in (try? android.pollEvents(handle)) ?? [] {
                    switch ev["event"] as? String {
                    case "connected":
                        sawConnected = true
                    case "mediaCommitted":
                        sawMediaCommitted = true
                    case "mediaPath":
                        if let entry = ev["observation"] as? [String: Any], entry["phase"] as? Int == 2 {
                            sawCommittedUDP = entry["path"] as? Int == 1 && (entry["connectionID"] as? Int ?? 0) > 0
                        }
                    case "relayPath":
                        if let st = ev["state"] as? String, st.hasPrefix("direct"),
                           let entry = ev["observation"] as? [String: Any], entry["reason"] as? Int == 11,
                           (entry["peerTrace"] as? Int ?? 0) > 0, ev["endpoint"] == nil {
                            sawDirectPeerPath = true
                        }
                    default:
                        break
                    }
                }
                while let (meta, annexB) = android.popFrame(handle) {
                    guard annexB.starts(with: [0, 0, 0, 1]) else { return false }
                    _ = android.markDecoded(handle, sequence: meta.sequence)
                    decodedFrames += 1
                }
                return sawConnected && sawMediaCommitted && sawCommittedUDP && sawDirectPeerPath && decodedFrames >= 8
            }

            // Also verify networkChanged command executes cleanly while QDP1 is active
            try require(try android.sendCommand(handle, ["op": "networkChanged"]) == 0, "Android networkChanged command failed")
            try require(host.state.get().failures.isEmpty, "Host recorded failures during Android M-WP5 check: \(host.state.get().failures)")
        }

        checkCase("iOS MobileTailnetManager + MobilePortMappingManager M-WP6 validates Headscale HTTPS, tunnels multi-chunk TCP + half-close over quietdesk-mapping/1, and enforces host target authorization") {
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("quietdesk-ios-mwp6-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            // 1. MobileTailnetManager loads Go c-shared dylib, enforces HTTPS for non-loopback Headscale, and starts/stops cleanly
            let tnManager = MobileTailnetManager(directory: tmpDir, hostname: "ios-check", dylibPath: tailnetDylibPath, allowTestEnv: true)
            defer { tnManager.stopAll() }
            try require(!tnManager.isAnyNodeRunning, "Disabled MobileTailnetManager should not be running")
            tnManager.setNodeEnabled(.custom, enabled: true, controlURL: "http://insecure.example.com")
            try waitUntil("MobileTailnetManager rejects non-HTTPS remote Headscale URL") {
                MainActor.assumeIsolated { tnManager.customSnapshot.state == "Error" }
            }
            tnManager.setNodeEnabled(.custom, enabled: false)

            // 2. PortMappingViewer round-trip + half-close + host target whitelist enforcement
            let echoServer = try LocalTCPEchoServer()
            defer { echoServer.stop() }

            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }
            let allowedTarget = try PortMappingTarget(host: "127.0.0.1", port: echoServer.port)
            host.allowedMappingTargets.update { $0 = [allowedTarget] }

            let devStore = MobileDeviceStore(directory: tmpDir, secrets: InMemoryMobileSecretStore())
            let savedRec = try devStore.upsert(address: "127.0.0.1", port: host.port, name: "端口映射主机", code: key.code)

            let mappingMgr = MainActor.assumeIsolated {
                MobilePortMappingManager(directory: tmpDir, deviceStore: devStore, tailnet: tnManager)
            }
            defer { MainActor.assumeIsolated { mappingMgr.stopAll() } }

            let rule = try MainActor.assumeIsolated {
                try mappingMgr.upsertRule(
                    title: "本地回显服务",
                    deviceRecordID: savedRec.id,
                    targetHost: "127.0.0.1",
                    targetPort: echoServer.port,
                    localPort: 0
                )
            }
            MainActor.assumeIsolated { mappingMgr.startRule(rule.id) }

            var boundLocalPort: UInt16 = 0
            try waitUntil("iOS MobilePortMappingManager enters .listening") {
                MainActor.assumeIsolated {
                    if case .listening(let p, _) = mappingMgr.states[rule.id], p > 0 {
                        boundLocalPort = p
                        return true
                    }
                    return false
                }
            }

            var payloadBytes = [UInt8](repeating: 0, count: 48 * 1024)
            for idx in payloadBytes.indices { payloadBytes[idx] = UInt8((idx * 7) & 0xFF) }
            let payload = Data(payloadBytes)
            let echoed = try tcpEchoRoundTrip(port: boundLocalPort, payload: payload)
            try require(echoed == payload, "iOS PortMappingViewer echoed \(echoed.count) bytes, expected \(payload.count)")

            // Unauthorized target port must be rejected with .failed("被控端未允许此目标")
            let deniedRule = try MainActor.assumeIsolated {
                try mappingMgr.upsertRule(
                    title: "未授权端口",
                    deviceRecordID: savedRec.id,
                    targetHost: "127.0.0.1",
                    targetPort: echoServer.port == 65000 ? 65001 : (echoServer.port + 1),
                    localPort: 0
                )
            }
            MainActor.assumeIsolated { mappingMgr.startRule(deniedRule.id) }
            try waitUntil("iOS MobilePortMappingManager reports denied target") {
                MainActor.assumeIsolated {
                    if case .failed(let msg) = mappingMgr.states[deniedRule.id] {
                        return msg.contains("未允许")
                    }
                    return false
                }
            }
        }

        checkCase("Android JNI M-WP6 binds libquietdesk_tailnet C ABI and tunnels Rust PortMappingViewer (direct + relayed) against Swift PortMappingHost") {
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("quietdesk-android-mwp6-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let android = try AndroidNativeDylib(path: dylibPath)
            defer {
                _ = try? android.portMappingCommand(["op": "stopAll"])
                _ = try? android.tailnetCommand(["op": "stopAll"])
            }

            // 1. Bind libquietdesk_tailnet into Rust JNI & verify URL validation + node lifecycle
            let loaded = try android.tailnetCommand(["op": "setLibraryPath", "path": tailnetDylibPath])
            try require(loaded["ok"] as? Bool == true, "Rust JNI failed to load libquietdesk_tailnet: \(loaded)")

            let badCtrl = try android.tailnetCommand([
                "op": "configure",
                "source": "custom",
                "enabled": true,
                "stateDir": tmpDir.path,
                "controlURL": "http://evil.example.com",
                "allowTestEnv": true
            ])
            try require(badCtrl["ok"] as? Bool == false, "Rust JNI accepted insecure non-loopback HTTP Headscale URL: \(badCtrl)")

            let goodCtrl = try android.tailnetCommand([
                "op": "configure",
                "source": "custom",
                "enabled": true,
                "stateDir": tmpDir.path,
                "controlURL": "http://127.0.0.1:1",
                "allowTestEnv": true
            ])
            try require(goodCtrl["ok"] as? Bool == true, "Rust JNI loopback test Headscale configure failed: \(goodCtrl)")
            let stoppedCtrl = try android.tailnetCommand(["op": "configure", "source": "custom", "enabled": false])
            try require(stoppedCtrl["ok"] as? Bool == true, "Rust JNI tailnet stop failed")

            // 2. Rust PortMappingViewer (`quietdesk-mapping/1` ALPN + `quietdesk-mapping-v1` HMAC PSK) -> Swift PortMappingHost
            let echoServer = try LocalTCPEchoServer()
            defer { echoServer.stop() }

            let host = try SyntheticMacHost(key: key, packets: packets)
            defer { host.stop() }
            let onlineBox = SharedBox(false)
            let registration = try RelayHostRegistration(
                endpoint: relayProcess.endpoint,
                accessKey: relayProcess.accessKey,
                deviceID: host.hostDeviceID,
                ownerKey: relayProcess.ownerKey,
                localPort: host.port,
                trustedCertificate: relayProcess.certificate,
                peerAssist: .off
            )
            registration.onStatus = { if case .online = $0 { onlineBox.update { $0 = true } } }
            host.attachRelayRegistration(registration)
            registration.start()
            try waitUntil("RelayHostRegistration online for Android M-WP6") { onlineBox.get() }

            // 2a. Direct Rust PortMappingViewer -> Swift PortMappingHost
            let directStart = try android.portMappingCommand([
                "op": "start",
                "id": "rule-direct",
                "host": "127.0.0.1",
                "port": Int(host.port),
                "code": key.code,
                "targetHost": "127.0.0.1",
                "targetPort": Int(echoServer.port),
                "localPort": 0,
                "deviceId": UUID().uuidString
            ])
            try require(directStart["ok"] as? Bool == true, "Android direct portMapping start failed: \(directStart)")

            var directBoundPort: UInt16 = 0
            try waitUntil("Android direct PortMappingViewer reaches listening state") {
                guard let res = try? android.portMappingCommand(["op": "status", "id": "rule-direct"]),
                      let m = res["mapping"] as? [String: Any],
                      m["state"] as? String == "listening",
                      let p = m["boundPort"] as? Int, p > 0 else { return false }
                directBoundPort = UInt16(p)
                return true
            }

            var payloadBytes = [UInt8](repeating: 0, count: 64 * 1024)
            for idx in payloadBytes.indices { payloadBytes[idx] = UInt8((idx * 13 + 3) & 0xFF) }
            let payload = Data(payloadBytes)
            let directEchoed = try tcpEchoRoundTrip(port: directBoundPort, payload: payload)
            try require(directEchoed == payload, "Android direct PortMappingViewer payload mismatch (\(directEchoed.count) vs \(payload.count))")

            // 2b. Relayed Rust PortMappingViewer -> quietdesk-relay -> Swift PortMappingHost
            let relayedStart = try android.portMappingCommand([
                "op": "start",
                "id": "rule-relay",
                "host": "",
                "port": 5908,
                "code": key.code,
                "targetHost": "127.0.0.1",
                "targetPort": Int(echoServer.port),
                "localPort": 0,
                "relayStrategy": "relay",
                "relayEndpoint": relayProcess.endpoint.address,
                "relayAccessKey": relayProcess.accessKeyHex,
                "relayDeviceId": host.hostDeviceID.uuidString,
                "relayPinnedCert": relayProcess.certificate.der.base64EncodedString()
            ])
            try require(relayedStart["ok"] as? Bool == true, "Android relayed portMapping start failed: \(relayedStart)")

            var relayedBoundPort: UInt16 = 0
            try waitUntil("Android relayed PortMappingViewer reaches listening state") {
                guard let res = try? android.portMappingCommand(["op": "status", "id": "rule-relay"]),
                      let m = res["mapping"] as? [String: Any],
                      m["state"] as? String == "listening",
                      let p = m["boundPort"] as? Int, p > 0 else { return false }
                relayedBoundPort = UInt16(p)
                return true
            }
            let relayedEchoed = try tcpEchoRoundTrip(port: relayedBoundPort, payload: Data("QuietDesk Relayed Port Mapping OK!".utf8))
            try require(String(data: relayedEchoed, encoding: .utf8) == "QuietDesk Relayed Port Mapping OK!",
                        "Android relayed PortMappingViewer echoed unexpected data")
        }

        checkCase("iOS MobileUpdateManager M-WP7 verifies domain-separated Ed25519 QuietDesk-ios-update.json, rejects tampered signatures, and skips non-manual checks during active sessions") {
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("quietdesk-ios-mwp7-\(UUID().uuidString)", isDirectory: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let httpServer = try LocalHTTPFixtureServer()
            defer { httpServer.stop() }

            let signingKey = Curve25519.Signing.PrivateKey()
            let pubKey = UpdatePublicKey(id: "mwp7-ios", key: signingKey.publicKey.rawRepresentation.base64EncodedString())
            let testBundleID = "local.quietdesk.mobile.checks"
            let feedURL = URL(string: "http://127.0.0.1:\(httpServer.port)/QuietDesk-ios-update.json")!

            let manifest = IOSUpdateManifest(
                bundleIdentifier: testBundleID,
                version: "0.8.0",
                build: 30,
                minimumSystemVersion: "17.0",
                publishedAt: "2026-11-29T06:00:00Z",
                revision: String(repeating: "1", count: 40),
                releaseNotesURL: URL(string: "https://github.com/nXiaoK/QuietDesk/releases/tag/v0.8.0")!,
                notes: "iOS 0.8.0 无签名 IPA 发布",
                ipa: UpdateArchive(
                    url: URL(string: "http://127.0.0.1:\(httpServer.port)/QuietDesk-0.8.0-iOS-unsigned.ipa")!,
                    size: 14_200_000,
                    sha256: String(repeating: "a", count: 64)
                )
            )
            let payload = try JSONEncoder().encode(manifest)
            let validSig = try signingKey.signature(for: IOSUpdateManifestVerifier.signingPrefix + payload)
            let validEnvelope = try JSONEncoder().encode(SignedUpdateEnvelope(
                keyID: "mwp7-ios",
                payload: payload.base64EncodedString(),
                signature: validSig.base64EncodedString()
            ))
            httpServer.responseBody.update { $0 = validEnvelope }

            let updater = MainActor.assumeIsolated {
                MobileUpdateManager(
                    directory: tmpDir,
                    bundleIdentifier: testBundleID,
                    currentVersion: "0.7.3",
                    currentBuild: 25,
                    systemVersion: "17.5",
                    feedURL: feedURL,
                    publicKeys: [pubKey],
                    allowLoopbackForTesting: true
                )
            }

            // Automatic check must NOT run while an active remote session is running
            let autoDone = SharedBox(false)
            Task {
                await updater.checkForUpdates(manual: false, isSessionActive: true)
                autoDone.update { $0 = true }
            }
            try waitUntil("iOS auto update check while session active", seconds: 5) { autoDone.get() }
            try require(MainActor.assumeIsolated { updater.status == .idle }, "Auto update check ran while remote session was active")

            // Manual check verifies Ed25519 signature and surfaces .available(manifest)
            let checkDone = SharedBox(false)
            Task {
                await updater.checkForUpdates(manual: true)
                checkDone.update { $0 = true }
            }
            try waitUntil("iOS manual update check", seconds: 8) { checkDone.get() }
            try require(MainActor.assumeIsolated { updater.status == .available(manifest) },
                        "iOS MobileUpdateManager did not report available manifest: \(MainActor.assumeIsolated { updater.status })")

            // Cross-OS replay (Android prefix) or tampered payload must fail verification
            let crossSig = try signingKey.signature(for: AndroidUpdateManifestVerifier.signingPrefix + payload)
            let crossEnvelope = try JSONEncoder().encode(SignedUpdateEnvelope(
                keyID: "mwp7-ios",
                payload: payload.base64EncodedString(),
                signature: crossSig.base64EncodedString()
            ))
            httpServer.responseBody.update { $0 = crossEnvelope }
            let badDone = SharedBox(false)
            Task {
                await updater.checkForUpdates(manual: true)
                badDone.update { $0 = true }
            }
            try waitUntil("iOS cross-OS domain-separation update check", seconds: 8) { badDone.get() }
            let failedCross = MainActor.assumeIsolated {
                if case .failed = updater.status { return true }
                return false
            }
            try require(failedCross, "iOS MobileUpdateManager accepted an Android-domain-prefixed signature!")
        }

        checkCase("Android JNI M-WP7 verifies Ed25519 QuietDesk-android-update.json, enforces ABI selection & cross-OS domain separation, and validates APK SHA-256 + PK header") {
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("quietdesk-android-mwp7-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let android = try AndroidNativeDylib(path: dylibPath)
            let signingKey = Curve25519.Signing.PrivateKey()
            let pubKeyBase64 = signingKey.publicKey.rawRepresentation.base64EncodedString()

            var fakeApkBytes = Data([0x50, 0x4B, 0x03, 0x04])
            fakeApkBytes.append(Data("QuietDesk-Android-0.8.0-signed-payload".utf8))
            let apkSha256 = SHA256.hash(data: fakeApkBytes).map { String(format: "%02x", $0) }.joined()
            let stagedApk = tmpDir.appendingPathComponent("QuietDesk-verified.apk")
            try fakeApkBytes.write(to: stagedApk)

            let testPkg = "local.quietdesk.mobile.checks"
            let manifest = AndroidUpdateManifest(
                packageName: testPkg,
                version: "0.8.0",
                build: 30,
                minimumSdkInt: 29,
                publishedAt: "2026-11-29T06:00:00Z",
                revision: String(repeating: "2", count: 40),
                releaseNotesURL: URL(string: "https://github.com/nXiaoK/QuietDesk/releases/tag/v0.8.0")!,
                notes: "Android 0.8.0 签名 APK",
                packages: [
                    "arm64-v8a": UpdateArchive(
                        url: URL(string: "http://127.0.0.1:9999/QuietDesk-0.8.0-Android-arm64-v8a.apk")!,
                        size: Int64(fakeApkBytes.count),
                        sha256: apkSha256
                    ),
                    "universal": UpdateArchive(
                        url: URL(string: "http://127.0.0.1:9999/QuietDesk-0.8.0-Android-universal.apk")!,
                        size: Int64(fakeApkBytes.count),
                        sha256: apkSha256
                    )
                ]
            )
            let payload = try JSONEncoder().encode(manifest)
            let validSig = try signingKey.signature(for: AndroidUpdateManifestVerifier.signingPrefix + payload)
            let envelopeData = try JSONEncoder().encode(SignedUpdateEnvelope(
                keyID: "mwp7-android",
                payload: payload.base64EncodedString(),
                signature: validSig.base64EncodedString()
            ))
            let envelopeStr = String(decoding: envelopeData, as: UTF8.self)

            let verified = try android.verifyAndroidUpdate([
                "envelopeJson": envelopeStr,
                "currentVersion": "0.7.3",
                "currentBuild": 25,
                "sdkInt": 35,
                "abi": "arm64-v8a",
                "packageName": testPkg,
                "allowLoopbackForTesting": true,
                "testPublicKeys": [["id": "mwp7-android", "key": pubKeyBase64]]
            ])
            try require(verified["ok"] as? Bool == true && verified["availability"] as? String == "available",
                        "Android JNI verifyAndroidUpdate failed: \(verified)")
            try require(verified["matchedAbi"] as? String == "arm64-v8a" && verified["sha256"] as? String == apkSha256,
                        "Android JNI verifyAndroidUpdate returned unexpected package metadata: \(verified)")

            // Production packageName must NEVER accept testPublicKeys or loopback HTTP URLs!
            let prodRejected = try android.verifyAndroidUpdate([
                "envelopeJson": envelopeStr,
                "currentVersion": "0.7.3",
                "currentBuild": 25,
                "sdkInt": 35,
                "abi": "arm64-v8a",
                "packageName": "local.quietdesk.mobile",
                "allowLoopbackForTesting": true,
                "testPublicKeys": [["id": "mwp7-android", "key": pubKeyBase64]]
            ])
            try require(prodRejected["ok"] as? Bool == false,
                        "Production Android packageName accepted injected test keys!")

            // Verify staged APK SHA-256 + PK\x03\x04 check, and reject 1-byte tampering
            let apkOk = try android.verifyApkFile([
                "filePath": stagedApk.path,
                "expectedSize": fakeApkBytes.count,
                "expectedSha256": apkSha256
            ])
            try require(apkOk["ok"] as? Bool == true, "Valid staged APK failed SHA-256 check: \(apkOk)")

            var tamperedBytes = fakeApkBytes
            tamperedBytes[tamperedBytes.count - 1] ^= 0xFF
            try tamperedBytes.write(to: stagedApk)
            let apkTampered = try android.verifyApkFile([
                "filePath": stagedApk.path,
                "expectedSize": fakeApkBytes.count,
                "expectedSha256": apkSha256
            ])
            try require(apkTampered["ok"] as? Bool == false, "Tampered APK passed SHA-256 check!")
        }

        checkCase("Android Host Mode M-WP8 registers on Relay, upgrades QDP1 hole-punching, streams H.264 + 48kHz Opus to iOS viewer, and gates gestures/typeText/actions") {
            let android = try AndroidNativeDylib(path: dylibPath)
            let tmpDir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
                .appendingPathComponent("quietdesk-mwp8-\(UUID().uuidString)", isDirectory: true)
            try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: tmpDir) }

            let hostDeviceUUID = UUID()
            let hostPairingKey = try PairingKey.generate()
            let certDerBase64 = relayProcess.certificate.der.base64EncodedString()

            let started = try android.hostStart([
                "deviceName": "Pixel 9 Pro 被控端",
                "deviceId": hostDeviceUUID.uuidString,
                "pairingCode": hostPairingKey.code,
                "port": 0,
                "allowEphemeralFallback": true,
                "screenWidth": 320,
                "screenHeight": 240,
                "allowControl": true,
                "audioEnabled": true,
                "clipboardEnabled": true,
                "storageDir": tmpDir.appendingPathComponent("host_clip", isDirectory: true).path,
                "relays": [[
                    "endpoint": relayProcess.endpoint.address,
                    "accessKeyBase64": relayProcess.accessKey.base64EncodedString(),
                    "pinnedCertDerBase64": certDerBase64,
                    "pinnedCertSha256Hex": relayProcess.certificate.fingerprint,
                    "peerAssist": "automatic"
                ]]
            ])
            try require(started["ok"] as? Bool == true, "Android hostStart failed: \(started)")
            guard let hostHandleNum = started["handle"] as? NSNumber else {
                throw MobileCheckFailure("Missing host handle: \(started)")
            }
            let hostHandle = hostHandleNum.uint64Value
            defer { android.hostStop(hostHandle) }

            let annexBFrames = try framesForAndroidHost(packets)

            // 20ms of 48kHz stereo signed 16-bit PCM (960 frames * 2 channels * 2 bytes = 3840 bytes)
            var pcmChunk = Data(capacity: 3840)
            for i in 0..<960 {
                let val = Int16(sin(Double(i) * 2.0 * .pi * 440.0 / 48_000.0) * 10_000.0)
                var le = val.littleEndian
                withUnsafeBytes(of: &le) { pcmChunk.append(contentsOf: $0) }
                withUnsafeBytes(of: &le) { pcmChunk.append(contentsOf: $0) }
            }

            let pumpEvents = SharedBox<[[String: Any]]>([])
            let stopPump = SharedBox(false)
            let pumpQueue = DispatchQueue(label: "mwp8.host.pump")
            let pumpTimer = DispatchSource.makeTimerSource(queue: pumpQueue)
            var frameCursor = 0
            var audioCaptureRequested = false
            var needIdrNext = true
            pumpTimer.schedule(deadline: .now(), repeating: .milliseconds(15))
            pumpTimer.setEventHandler {
                guard !stopPump.get() else { return }
                let evs = android.hostPollEvents(hostHandle)
                if !evs.isEmpty {
                    for ev in evs {
                        let t = ev["event"] as? String
                        if t == "encoderConfigure" || t == "requestKeyFrame" {
                            needIdrNext = true
                        } else if t == "audioCapture" {
                            audioCaptureRequested = (ev["enabled"] as? Bool) == true
                        }
                    }
                    pumpEvents.update { $0.append(contentsOf: evs) }
                }
                if needIdrNext || android.hostHasFrameCredit(hostHandle) {
                    let idx = needIdrNext ? 0 : (frameCursor % annexBFrames.count)
                    let res = android.hostSubmitH264(hostHandle, annexB: annexBFrames[idx])
                    if res == 1 {
                        needIdrNext = false
                        frameCursor += 1
                    }
                }
                if audioCaptureRequested {
                    _ = android.hostSubmitAudioPcmI16(hostHandle, pcmBytes: pcmChunk)
                }
            }
            pumpTimer.resume()
            defer {
                stopPump.update { $0 = true }
                pumpTimer.cancel()
            }

            try waitUntil("Android Host registers online on local quietdesk-relay") {
                pumpEvents.get().contains {
                    ($0["event"] as? String) == "relayStatus" && ($0["state"] as? String) == "online"
                }
            }

            // Connect iOS MobileViewerSession to Android Host over Self-Hosted Relay + QDP1 hole-punching
            let relayInfo = try RelayConnectionInfo(
                endpoint: relayProcess.endpoint,
                deviceID: hostDeviceUUID,
                strategy: .relay
            )
            let records = MobileDeviceStore(directory: tmpDir.appendingPathComponent("viewer-records"),
                                            secrets: InMemoryMobileSecretStore())
            let saved = try records.upsert(address: "127.0.0.1", port: 5908, name: "Android relay", code: hostPairingKey.code)
            let viewer = MainActor.assumeIsolated {
                MobileViewerSession(
                    store: records,
                    enableHardwareAudioOutput: false,
                    clipboardBaseDirectory: tmpDir.appendingPathComponent("ios_viewer", isDirectory: true)
                )
            }
            defer { MainActor.assumeIsolated { viewer.disconnect() } }

            MainActor.assumeIsolated {
                viewer.start(MobileViewerSession.Target(
                    recordID: saved.id,
                    displayTitle: "Pixel 9 Pro 被控端",
                    host: "",
                    port: 5908,
                    key: hostPairingKey,
                    autoReconnect: false,
                    relay: relayInfo,
                    relayAccessKey: relayProcess.accessKey,
                    relayCertificate: relayProcess.certificate,
                    relayPeerAssist: .automatic
                ))
            }

            try waitUntil("iOS viewer connects to Android Host via Relay, upgrades QDP1 direct UDP, and hardware-decodes H.264", seconds: 18) {
                MainActor.assumeIsolated {
                    guard case .direct = viewer.relayPeerPathState else { return false }
                    return viewer.phase == .connected
                        && viewer.canControl
                        && viewer.decodedFrameCount >= 4
                }
            }

            try require(records.records().first?.knownRelayDeviceID == hostDeviceUUID,
                        "Android Hello omitted or mismatched the manual relay registration")

            // Enable 48kHz Opus system audio from Android Host -> iOS Viewer
            MainActor.assumeIsolated { viewer.setRemoteAudioEnabled(true) }
            try waitUntil("iOS viewer decodes 48kHz Opus audio streamed from Android Host") {
                MainActor.assumeIsolated { viewer.remoteAudioEnabled && viewer.decodedAudioChunks >= 4 }
            }

            // Send tap, right-click long-press, scroll, Chinese typeTextV1, desktop MissionControl -> Recents, and lockOnDisconnect
            MainActor.assumeIsolated {
                viewer.click(button: 0, clicks: 1)
                viewer.click(button: 1, clicks: 1)
                viewer.sendScroll(deltaX: 0, deltaY: -48, phase: .began)
                viewer.sendScroll(deltaX: 0, deltaY: -48, phase: .ended)
                viewer.sendCommittedText("你好安卓无障碍输入")
                viewer.sendDesktopAction(.missionControl)
                viewer.setSessionEffects(SessionEffectsState(muted: false, privacy: false, lockOnDisconnect: true, dimBuiltInDisplay: false))
            }

            try waitUntil("Android Host receives touchUp, longPress, scroll, Chinese typeText, and recents globalAction") {
                let evs = pumpEvents.get()
                let hasTap = evs.contains { ($0["event"] as? String) == "injectGesture" && ($0["kind"] as? String) == "touchUp" }
                let hasLongPress = evs.contains { ($0["event"] as? String) == "injectGesture" && ($0["kind"] as? String) == "longPress" }
                let hasScroll = evs.contains { ($0["event"] as? String) == "injectGesture" && ($0["kind"] as? String) == "scroll" }
                let hasText = evs.contains { ($0["event"] as? String) == "typeText" && ($0["text"] as? String) == "你好安卓无障碍输入" }
                let hasRecents = evs.contains { ($0["event"] as? String) == "globalAction" && ($0["action"] as? String) == "recents" }
                return hasTap && hasLongPress && hasScroll && hasText && hasRecents
            }

            // Live control revocation on Android Host must notify viewer and gate further input
            let revokeResp = try android.hostCommand(hostHandle, ["cmd": "setAllowControl", "allowed": false])
            try require(revokeResp["ok"] as? Bool == true, "setAllowControl(false) failed: \(revokeResp)")
            try waitUntil("iOS viewer observes canControl == false after live revocation") {
                MainActor.assumeIsolated { !viewer.canControl }
            }

            // Re-enable control so lockOnDisconnect executes when viewer disconnects, then disconnect viewer
            _ = try android.hostCommand(hostHandle, ["cmd": "setAllowControl", "allowed": true])
            try waitUntil("iOS viewer observes canControl == true") {
                MainActor.assumeIsolated { viewer.canControl }
            }
            MainActor.assumeIsolated { viewer.disconnect() }
            try waitUntil("Android Host triggers lockScreen globalAction on viewer disconnect") {
                pumpEvents.get().contains {
                    ($0["event"] as? String) == "globalAction" && ($0["action"] as? String) == "lockScreen"
                }
            }
        }

        checkCase("iOS account link signs in through the real kernel, opens full scope, and reacts to removal") {
            try runAccountMobileCheck(dylibPath: tailnetDylibPath)
        }

        checkCase("Android account host streams without a pairing code, confirms access, and closes revoked sessions") {
            try runMobileAccountInterop("Android account host") {
                try await checkAndroidAccountHost(rustLibrary: dylibPath, tailnetLibrary: tailnetDylibPath, packets: packets)
            }
        }

        checkCase("iOS cross-account ID over a pinned ticket relay, authenticated failure and persistent reconnect") {
            try runMobileIDCheck(dylibPath: tailnetDylibPath)
        }

        checkCase("iOS and Android synchronize a real access-key relay without persisting account keys") {
            try runMobileAccountInterop("synchronized mobile relay") {
                try await checkMobileRelaySync(rustLibrary: dylibPath, tailnetLibrary: tailnetDylibPath)
            }
        }

        print("Mobile interop checks: \(passed) passed, \(failed) failed")
        if failed != 0 { exit(1) }
    }
}

final class MobileInteropAccountHelper: AccountKernelBridge, @unchecked Sendable {
    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    private let queue = DispatchQueue(label: "quietdesk.mobile.interop.account-host")
    private var buffer = Data()

    init(executable: String, directory: URL) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["--account", "--state-dir", directory.path]
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.waitUntilExit() }
    }

    func request(_ json: Data) async throws -> Data {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                do {
                    try input.fileHandleForWriting.write(contentsOf: json + Data([0x0a]))
                    while !buffer.contains(0x0a) {
                        let data = output.fileHandleForReading.availableData
                        guard !data.isEmpty else {
                            throw MobileCheckFailure("Account fixture helper stopped before replying")
                        }
                        buffer.append(data)
                    }
                    let end = buffer.firstIndex(of: 0x0a)!
                    let response = Data(buffer[..<end])
                    buffer.removeSubrange(...end)
                    continuation.resume(returning: response)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }
}

func mobileAccountFixtureLANAddress() throws -> String {
    var addresses: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&addresses) == 0, let addresses else {
        throw MobileCheckFailure("Cannot list the fixture machine's LAN addresses")
    }
    defer { freeifaddrs(addresses) }
    for item in sequence(first: addresses, next: { $0.pointee.ifa_next }) {
        guard let address = item.pointee.ifa_addr, Int32(address.pointee.sa_family) == AF_INET else { continue }
        var name = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        guard getnameinfo(address, socklen_t(address.pointee.sa_len), &name, socklen_t(name.count),
                          nil, 0, NI_NUMERICHOST) == 0 else { continue }
        let raw = name.withUnsafeBufferPointer { String(cString: $0.baseAddress!) }
        let octets = raw.split(separator: ".").compactMap { UInt8($0) }
        guard octets.count == 4 else { continue }
        if octets[0] == 10 || (octets[0] == 172 && (16...31).contains(octets[1]))
            || (octets[0] == 192 && octets[1] == 168) { return raw }
    }
    throw MobileCheckFailure("The isolated account transport fixture requires a private IPv4 interface")
}

private func runAccountMobileCheck(dylibPath: String) throws {
    try runMobileAccountInterop("real iOS account interop", timeout: 50) {
        try await checkMobileAccountFlow(dylibPath: dylibPath)
    }
}

private func runMobileAccountInterop(_ label: String, timeout: Double = 60,
                                     check: @escaping @MainActor () async throws -> Void) throws {
    let completion = SharedBox<Result<Void, Error>?>(nil)
    let task = Task { @MainActor in
        do {
            try await check()
            completion.update { $0 = .success(()) }
        } catch {
            completion.update { $0 = .failure(error) }
        }
    }
    defer { task.cancel() }
    try waitUntil(label, seconds: timeout) { completion.get() != nil }
    try completion.get()!.get()
}

@MainActor
private func checkMobileAccountFlow(dylibPath: String) async throws {
    let env = ProcessInfo.processInfo.environment
    guard let server = env["QUIETDESK_MOBILE_ACCOUNT_URL"],
          let fingerprint = env["QUIETDESK_MOBILE_ACCOUNT_FINGERPRINT"],
          let username = env["QUIETDESK_MOBILE_ACCOUNT_USERNAME"],
          let password = env["QUIETDESK_MOBILE_ACCOUNT_PASSWORD"],
          let executable = env["QUIETDESK_MOBILE_ACCOUNT_HOST_BIN"] else {
        throw MobileCheckFailure("Missing disposable account fixture")
    }
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ios-account-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let hostKernel = try MobileInteropAccountHelper(executable: executable, directory: directory.appendingPathComponent("host"))
    defer { hostKernel.stop() }

    struct Start: Encodable {
        struct Device: Encodable {
            let name = "Synthetic macOS account host"
            let platform = "macos"
            let model = "Fixture"
            let appVersion = "0.8.0"
            let osVersion = "14"
            let caps = ["host", "viewer", "qdax1", "scope-full1"]
            let nativeDeviceID: String
        }
        let storageKey: Data
        let defaultServer = ""
        let foreground = true
        let device: Device
    }
    struct Ack: Decodable {}
    struct Sharing: Encodable { let sharing = true; let port: UInt16; let udp = false; let lan: [String] }

    let nativeDeviceID = UUID()
    let _: Ack = try await hostKernel.call("account.start", params: Start(storageKey: try PairingKey.generate().data,
        device: .init(nativeDeviceID: nativeDeviceID.uuidString.lowercased())))
    let pin: MobileAccountManager.ServerProbe = try await hostKernel.call("account.server.set", params: ["url": server])
    try require(pin.needsPin && pin.fingerprint == fingerprint, "Synthetic account TLS did not ask for the actual fingerprint")
    let acceptedPin: MobileAccountManager.ServerProbe = try await hostKernel.call("account.server.set",
                                                                              params: ["url": server, "fingerprint": fingerprint])
    try require(!acceptedPin.needsPin, "Synthetic account TLS pin was not accepted")
    let _: Ack = try await hostKernel.call("account.login.password", params: ["username": username, "password": password])

    func hostState() async throws -> AccountStateSnapshot {
        let state: AccountStateSnapshot = try await hostKernel.call("account.state", params: AccountStateParameters())
        if let error = state.login.error { throw error }
        return state
    }

    let host = try await awaitAccountCondition("host account login") {
        let state = try await hostState()
        return state.phase == .loggedIn ? state : nil
    }

    let address = try mobileAccountFixtureLANAddress()
    let mac = try SyntheticMacHost(key: PairingKey.generate(), packets: encodeSyntheticFrames(),
                                   hostDeviceID: nativeDeviceID, localHost: NWEndpoint.Host(address), accountBridge: hostKernel)
    defer { mac.stop() }
    let _: Ack = try await hostKernel.call("account.host.set", params: Sharing(port: mac.port, lan: [address]))
    let link: MobileAccountManager.IssuedLink = try await hostKernel.call("account.enroll.createLink", params: ["unused": ""])
    guard let scanned = MobileEnrollmentLink(link.link), scanned.server.absoluteString == server,
          scanned.fingerprint == fingerprint else {
        throw MobileCheckFailure("Fixture did not issue a reviewable pinned login link")
    }
    let account = try MobileAccountManager(dylibPath: dylibPath, directory: directory.appendingPathComponent("viewer"),
                                            storageKey: PairingKey.generate().data)
    try await account.activate()
    try require(account.snapshot?.phase == .loggedOut, "A QR link was accepted before explicit login")
    let enrollmentStarted = ContinuousClock.now
    try await account.login(link: scanned.value)
    let viewerState: AccountStateSnapshot = try await awaitAccountCondition("iOS account link and live directory") {
        if let error = account.snapshot?.login.error { throw error }
        guard let state = account.snapshot, state.phase == .loggedIn,
              state.devices.contains(where: {
                  $0.uuid == host.device.uuid && $0.nativeDeviceID == nativeDeviceID && $0.status == .connectable
              }) else { return nil }
        return state
    }
    let enrollmentElapsed = enrollmentStarted.duration(to: .now)
    try require(enrollmentElapsed <= .seconds(30), "The iOS enrollment link missed the directory target")
    print("PASS iOS enrollment link reached the live directory in \(enrollmentElapsed)")

    if ProcessInfo.processInfo.environment["QUIETDESK_VERIFY_CONNECTION_REPORTS"] == "1" {
        guard let preference = AccountTelemetry(viewerState, kind: .connections), !preference.enabled else {
            throw MobileCheckFailure("Connection reporting must be supported and off by default")
        }
        try await preference.setEnabled(true, through: account)
        try await account.refresh()
        try require(AccountTelemetry(account.snapshot, kind: .connections)?.enabled == true &&
                    account.snapshot?.telemetryRevision == nil, "The two diagnostic preferences are not independent")
    }
    let store = MobileDeviceStore(directory: directory, secrets: InMemoryMobileSecretStore())
    let viewer = MobileViewerSession(store: store, enableHardwareAudioOutput: false, account: account)
    defer { viewer.disconnect() }
    let desktopTarget = MobileViewerSession.Target(displayTitle: host.device.name,
        host: try AccountAddress(nid: host.device.nid).canonicalAddress,
        port: 5908, key: nil, udpEnabled: false, autoReconnect: true, accountDeviceID: host.device.uuid)
    mac.advertisedDeviceID.update { $0 = viewerState.device.uuid }
    viewer.start(desktopTarget)
    try await awaitAccountCondition("an authenticated host advertising another device UUID is rejected") {
        if case .ended(let reason) = viewer.phase {
            try require(reason == "对端返回的设备身份无效", "The unexpected UUID was rejected for the wrong reason: \(reason)")
            return true
        }
        try require(viewer.phase != .connected, "Connected after the host advertised another device's UUID")
        return nil
    }
    viewer.disconnect()
    try await awaitAccountCondition("identity rejection closed the desktop") {
        mac.state.get().peer == nil ? true : nil
    }
    print("PASS iOS same-account desktop rejects a different device's UUID")
    mac.advertisedDeviceID.update { $0 = nil }
    viewer.start(desktopTarget)
    try await awaitAccountCondition("account desktop and H.264") {
        if case .ended(let reason) = viewer.phase { throw MobileCheckFailure(reason) }
        return viewer.phase == .connected && viewer.decodedFrameCount >= 3 ? true : nil
    }
    try require(viewer.accountLineLabel == "局域网直连" && mac.accountCredentials.get().values.contains(where: { $0.scope == .full }),
                "Account route or granted credential did not reach the desktop connection")
    print("PASS iOS same-account desktop accepts the registered native Mac UUID distinct from its account UUID")

    let originalFrames = viewer.decodedFrameCount
    mac.accountCredentials.update { $0.removeAll() }
    viewer.retryNow()
    try await awaitAccountCondition("rejected cached credential starts a fresh exchange") {
        if case .ended(let reason) = viewer.phase { throw MobileCheckFailure(reason) }
        return viewer.phase == .connected && viewer.decodedFrameCount > originalFrames && !mac.accountCredentials.get().isEmpty
            ? true : nil
    }

    let echo = try LocalTCPEchoServer()
    defer { echo.stop() }
    let target = try PortMappingTarget(host: "127.0.0.1", port: echo.port)
    mac.allowedMappingTargets.update { $0 = [target] }
    let maps = MobilePortMappingManager(directory: directory, deviceStore: store, account: account)
    defer { maps.stopAll() }
    let rule = try maps.upsertRule(deviceRecordID: host.device.uuid, targetHost: target.host, targetPort: target.port,
                                   localPort: 0, accountDeviceID: host.device.uuid)
    maps.startRule(rule.id)
    let localPort = try await awaitAccountCondition("full-scope port mapping") {
        if case .failed(let error) = maps.states[rule.id] { throw MobileCheckFailure(error) }
        if case .listening(let port, _) = maps.states[rule.id] { return port }
        return nil
    }
    let payload = Data("synthetic full-scope mapping".utf8)
    let echoed = try await Task.detached { try tcpEchoRoundTrip(port: localPort, payload: payload) }.value
    try require(echoed == payload, "The scoped port mapping did not forward the real test bytes")

    viewer.disconnect()
    try await awaitAccountCondition("directory desktop closed before explicit ID entry") {
        mac.state.get().peer == nil ? true : nil
    }
    let hostAddress = try AccountAddress(nid: host.device.nid)
    let fixturePIN = "052049"
    mac.unattendedPIN.update { $0 = fixturePIN }
    account.invalidateCredential(for: host.device.uuid)
    viewer.startID(.init(displayTitle: host.device.name, host: hostAddress.canonicalAddress, port: 5908,
                         key: nil, udpEnabled: false), address: hostAddress)
    try await awaitAccountCondition("same-account ID requests the host's unattended PIN") {
        if case .ended(let reason) = viewer.phase { throw MobileCheckFailure(reason) }
        return viewer.phase == .awaitingUnattendedPIN(incorrect: false) ? true : nil
    }
    viewer.submitUnattendedPIN("111111")
    try await awaitAccountCondition("wrong unattended PIN offers a retry") {
        if case .ended(let reason) = viewer.phase { throw MobileCheckFailure(reason) }
        return viewer.phase == .awaitingUnattendedPIN(incorrect: true) ? true : nil
    }
    viewer.submitUnattendedPIN(fixturePIN)
    try await awaitAccountCondition("correct unattended PIN opens the desktop") {
        if case .ended(let reason) = viewer.phase { throw MobileCheckFailure(reason) }
        return viewer.phase == .connected && viewer.decodedFrameCount >= 3 ? true : nil
    }
    try require(viewer.accountLineLabel == "局域网直连", "Same-account entry did not retain its normal route")
    print("PASS iOS same-account ID requests an unattended PIN, retries a wrong PIN and opens the desktop with the correct PIN")

    let _: Ack = try await hostKernel.call("account.devices.remove", params: ["uuid": viewerState.device.uuid.uuidString.lowercased()])
    let _: Bool = try await awaitAccountCondition("remote removal signs out and stops account routes") {
        guard let state = account.snapshot, state.phase == .loggedOut, state.account == nil,
              case .ended = viewer.phase, !maps.isActive(rule.id) else { return nil }
        try require(state.connectionReportRevision == nil, "Removed device retained permission to report")
        try require(state.device.uuid == viewerState.device.uuid && state.server.url == server,
                    "Device removal cleared locally retained identity or server settings")
        return true
    }
}

@MainActor @discardableResult
private func awaitAccountCondition<T>(_ label: String, check: () async throws -> T?) async throws -> T {
    let deadline = ContinuousClock.now + .seconds(12)
    while ContinuousClock.now < deadline {
        if let result = try await check() { return result }
        try await Task.sleep(for: .milliseconds(50))
    }
    throw MobileCheckFailure("Timed out waiting for \(label)")
}

final class MobileIDHostAdmission: @unchecked Sendable {
    private struct Grant {
        let uuid: UUID
        let accountID: UUID
        var offer: String?
    }

    private let bridge: any AccountKernelBridge
    private let grants = SharedBox<[UUID: Grant]>([:])
    let exchangeOffers = SharedBox<[String]>([])
    let confirmations = SharedBox(true)
    let sessions = SharedBox<[String]>([])

    init(bridge: any AccountKernelBridge) { self.bridge = bridge }

    func confirm(_ decision: AccountExchangeDecision) async -> Bool {
        guard let session = decision.session, decision.peer.accountID != nil else { return false }
        exchangeOffers.update { $0.append(session) }
        do { try await Task.sleep(for: .milliseconds(800)) }
        catch { return false }
        return confirmations.get()
    }

    func remember(_ id: UUID, decision: AccountExchangeDecision) {
        guard let accountID = decision.peer.accountID else { return }
        grants.update { $0[id] = Grant(uuid: decision.peer.uuid, accountID: accountID, offer: decision.session) }
    }

    func remove(_ id: UUID) {
        _ = grants.update { $0.removeValue(forKey: id) }
    }

    func begin(credentialID: UUID) async throws {
        guard let grant = grants.update({ grants -> Grant? in
            let value = grants[credentialID]
            grants[credentialID]?.offer = nil
            return value
        }) else { throw MobileCheckFailure("Missing persistent desktop grant") }
        let session: String
        if let offer = grant.offer { session = offer }
        else { session = try await AccountIDConnection.claimTrusted(uuid: grant.uuid, accountID: grant.accountID, through: bridge) }
        try await AccountIDConnection.begin(session, role: .host, route: .relay, through: bridge)
        sessions.update { $0.append(session) }
    }
}

private final class MobileIDFixture {
    struct Ready: Decodable {
        struct Accounts: Decodable { let host: String; let viewer: String; let lockout: String }
        struct Relay: Decodable { let node: String; let endpoint: String; let certSHA256: String }

        let type: String
        let origin: String
        let fingerprint: String
        let accounts: Accounts
        let relay: Relay
    }

    private let process = Process()
    private let input = Pipe()
    private let output = Pipe()
    let hostPassword = UUID().uuidString
    let viewerPassword = UUID().uuidString
    let lockoutPassword = UUID().uuidString

    init(executable: String) throws {
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-test.run=^TestNativeIDConnectFixture$", "-test.timeout=0"]
        var environment = ProcessInfo.processInfo.environment
        environment["QUIETDESK_IDCONNECT_FIXTURE"] = "1"
        process.environment = environment
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.standardError
        try process.run()
    }

    func ready() async throws -> Ready {
        let write = input.fileHandleForWriting
        let read = output.fileHandleForReading
        let passwords = ["hostPassword": hostPassword, "viewerPassword": viewerPassword, "lockoutPassword": lockoutPassword]
        return try await Task.detached {
            try write.write(contentsOf: JSONEncoder().encode(passwords) + Data([0x0a]))
            var buffer = Data()
            while !buffer.contains(0x0a) && buffer.count < 8192 {
                let chunk = read.availableData
                guard !chunk.isEmpty else { break }
                buffer.append(chunk)
            }
            guard let end = buffer.firstIndex(of: 0x0a),
                  let ready = try? JSONDecoder().decode(Ready.self, from: buffer[..<end]),
                  ready.type == "ready" else { throw MobileCheckFailure("Invalid readiness from disposable ID fixture") }
            return ready
        }.value
    }

    func stop() {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.waitUntilExit() }
    }
}

private func runMobileIDCheck(dylibPath: String) throws {
    try runMobileAccountInterop("real iOS ID connection", timeout: 90) {
        try await checkMobileIDFlow(dylibPath: dylibPath)
    }
}

@MainActor
private func checkMobileIDFlow(dylibPath: String) async throws {
    let env = ProcessInfo.processInfo.environment
    guard let fixturePath = env["QUIETDESK_MOBILE_ID_FIXTURE_BIN"],
          let hostPath = env["QUIETDESK_MOBILE_ACCOUNT_HOST_BIN"] else { throw MobileCheckFailure("Missing ID test executables") }
    let fixture = try MobileIDFixture(executable: fixturePath)
    defer { fixture.stop() }
    let ready = try await fixture.ready()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("ios-id-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let hostKernel = try MobileInteropAccountHelper(executable: hostPath, directory: directory.appendingPathComponent("host"))
    defer { hostKernel.stop() }

    struct Start: Encodable {
        struct Device: Encodable {
            let name = "Synthetic macOS ID host"
            let platform = "macos"
            let model = "Fixture"
            let appVersion = "0.8.0"
            let osVersion = "14"
            let caps = ["host", "viewer", "qdax1", "scope-full1"]
        }
        let storageKey: Data
        let defaultServer = ""
        let foreground = true
        let device = Device()
    }
    struct Ack: Decodable {}
    struct Sharing: Encodable { let sharing = true; let port: UInt16; let udp = true; let lan: [String] = [] }

    let _: Ack = try await hostKernel.call("account.start", params: Start(storageKey: try PairingKey.generate().data))
    let pin: MobileAccountManager.ServerProbe = try await hostKernel.call("account.server.set", params: ["url": ready.origin])
    try require(pin.needsPin && pin.fingerprint == ready.fingerprint, "ID fixture account TLS pin is not the actual leaf")
    let _: MobileAccountManager.ServerProbe = try await hostKernel.call("account.server.set",
        params: ["url": ready.origin, "fingerprint": ready.fingerprint])
    let _: Ack = try await hostKernel.call("account.login.password",
        params: ["username": ready.accounts.host, "password": fixture.hostPassword])

    func hostState() async throws -> AccountStateSnapshot {
        let state: AccountStateSnapshot = try await hostKernel.call("account.state", params: AccountStateParameters())
        if let error = state.login.error { throw error }
        return state
    }
    let host = try await awaitAccountCondition("ID host login") {
        let state = try await hostState()
        return state.phase == .loggedIn ? state : nil
    }
    let admission = MobileIDHostAdmission(bridge: hostKernel)
    let mac = try SyntheticMacHost(key: PairingKey.generate(), packets: encodeSyntheticFrames(),
                                   hostDeviceID: host.device.uuid, accountBridge: hostKernel, idAdmission: admission)
    defer { mac.stop() }
    let _: Ack = try await hostKernel.call("account.host.set", params: Sharing(port: mac.port))
    let settings = try await AccountIDConnection.set(.init(permission: .confirm, verify: .temp, rotate: .manual), through: hostKernel)
    try require(settings.available && !settings.code.isEmpty, "ID host did not enable temporary verification")

    let ticket = try await AccountIDConnection.hostTicket(through: hostKernel)
    try require(ticket.route.node == ready.relay.node && ticket.route.endpoint == ready.relay.endpoint &&
                ticket.route.certSHA256 == ready.relay.certSHA256, "ID host received an unexpected relay or pin")
    let registration = try AccountIDConnection.hostRegistration(for: ticket, localPort: mac.port, through: hostKernel)
    let registered = SharedBox<Result<Void, Error>?>(nil)
    registration.onStatus = { status in
        switch status {
        case .connecting: break
        case .online: registered.update { $0 = .success(()) }
        case .failed(let error): registered.update { $0 = .failure(error) }
        }
    }
    mac.attachRelayRegistration(registration)
    registration.start()
    let online = try await awaitAccountCondition("real ticket relay host registration") { registered.get() }
    try online.get()
    try await AccountIDConnection.hostStatus(node: ticket.route.node, online: true, through: hostKernel)

    func signIn(_ username: String, _ password: String, slot: String) async throws -> MobileAccountManager {
        let account = try MobileAccountManager(dylibPath: dylibPath, directory: directory.appendingPathComponent(slot),
                                               storageKey: PairingKey.generate().data)
        try await account.activate()
        let pin = try await account.configureServer(ready.origin)
        try require(pin.needsPin && pin.fingerprint == ready.fingerprint, "iOS kernel did not return the account leaf pin")
        _ = try await account.configureServer(ready.origin, fingerprint: ready.fingerprint)
        try await account.login(username: username, password: password)
        let _: Bool = try await awaitAccountCondition("distinct iOS account login") {
            if let error = account.snapshot?.login.error { throw error }
            return account.snapshot?.phase == .loggedIn ? true : nil
        }
        return account
    }
    let account = try await signIn(ready.accounts.viewer, fixture.viewerPassword, slot: "viewer")
    let lockout = try await signIn(ready.accounts.lockout, fixture.lockoutPassword, slot: "lockout")
    try require(account.snapshot?.account?.id != host.account?.id && account.snapshot?.account?.id != lockout.snapshot?.account?.id,
                "ID fixture accounts were not isolated")

    let normalized = try AccountAddress(nid: host.device.nid)
    let address = try AccountIDConnection.parseAddress(normalized.displayName.replacingOccurrences(of: " ", with: "- "))
    try require(address == normalized, "iOS ID normalization did not accept separators")
    let storePath = directory.appendingPathComponent("records")
    let secrets = InMemoryMobileSecretStore()
    let store = MobileDeviceStore(directory: storePath, secrets: secrets)
    func target(recordID: UUID? = nil) -> MobileViewerSession.Target {
        .init(recordID: recordID, displayTitle: "Synthetic ID host", host: address.canonicalAddress,
              port: 5908, key: nil, autoReconnect: false)
    }

    let first = MobileViewerSession(store: store, enableHardwareAudioOutput: false, account: account)
    defer { first.disconnect() }
    first.startID(target(), address: address, secret: settings.code)
    try await awaitAccountCondition("waiting for local confirmation") {
        if case .ended(let reason) = first.phase { throw MobileCheckFailure(reason) }
        return first.awaitingIDConfirmation ? true : nil
    }
    try await awaitAccountCondition("cross-account relay desktop and hardware-decoded video") {
        if case .ended(let reason) = first.phase { throw MobileCheckFailure(reason) }
        return first.phase == .connected && first.decodedFrameCount >= 3 ? true : nil
    }
    try require(first.accountLineLabel == "平台中继线路" && first.usingRelayTransport &&
                mac.accountCredentials.get().values.contains(where: { $0.scope == .desktop }),
                "ID desktop did not authenticate in desktop scope over the negotiated relay")
    try require(first.canSaveIDConnection && store.records().isEmpty, "ID record was saved before explicit action")
    try first.saveIDConnection()
    guard let record = store.records().first, let persistent = store.loadIDApproval(for: record.id),
          let session = admission.sessions.get().last else { throw MobileCheckFailure("The confirmed ID credential was not retained") }
    try require(record.address == address.canonicalAddress && record.deviceID == host.device.uuid &&
                secrets.loadPairingCode(for: record.id) == nil && secrets.loadApprovedConnection(for: record.id) == nil &&
                persistent.target.nid == address.nid,
                "Saved ID record leaked a code or could substitute a manual approval")
    try require((try? MediaSecureTransport.tlsParameters(key: persistent.credential.pairingKey,
                                                         roles: [.portMapping])) == nil,
                "The desktop-only saved credential enabled port mapping")
    first.disconnect()
    try await awaitAccountCondition("viewer closes first scoped offer") {
        let state = try await hostState()
        return state.endedSessions?.contains(session) == true && mac.state.get().peer == nil ? true : nil
    }
    print("PASS iOS ID relayed desktop, confirmation wait, and explicit qd record")

    let reloaded = MobileDeviceStore(directory: storePath, secrets: secrets)
    let resumed = MobileViewerSession(store: reloaded, enableHardwareAudioOutput: false, account: account)
    defer { resumed.disconnect() }
    resumed.startID(target(recordID: record.id), address: address)
    try await awaitAccountCondition("persistent QDPT reconnect over a new real offer") {
        if case .ended(let reason) = resumed.phase { throw MobileCheckFailure(reason) }
        return resumed.phase == .connected && resumed.decodedFrameCount >= 3 ? true : nil
    }
    try require(admission.exchangeOffers.get().count == 1 && admission.sessions.get().last != session &&
                mac.accountCredentials.get()[persistent.credential.id]?.scope == .desktop,
                "Persistent reconnect repeated the entry exchange or reused the old offer")
    resumed.disconnect()
    try await awaitAccountCondition("persistent route retired") { mac.state.get().peer == nil ? true : nil }
    print("PASS iOS saved qd record opens a new offer using the existing desktop credential")

    mac.accountCredentials.update { $0.removeAll() }
    resumed.startID(target(recordID: record.id), address: address)
    try await awaitAccountCondition("rejected saved credential returns to code entry") {
        if case .ended(let reason) = resumed.phase {
            try require(resumed.needsIDCode, "Persistent rejection did not request code entry: \(reason)")
            return true
        }
        return nil
    }
    try require(store.loadIDApproval(for: record.id)?.credential.id == persistent.credential.id,
                "A failed dial silently modified the saved credential")
    print("PASS iOS a rejected stored credential returns to explicit code entry")

    admission.confirmations.update { $0 = false }
    let denied = MobileViewerSession(enableHardwareAudioOutput: false, account: account)
    defer { denied.disconnect() }
    denied.startID(target(), address: address, secret: settings.code)
    let deniedText = try await awaitAccountCondition("ID host denial") {
        if case .ended(let reason) = denied.phase { return reason }
        return nil
    }
    try require(deniedText == "对方拒绝了连接。", "Authenticated denial was not shown: \(deniedText)")

    let previousOffer = admission.exchangeOffers.get().last
    denied.startID(target(), address: address, secret: settings.code)
    let cancelledOffer: String = try await awaitAccountCondition("cancellable ID confirmation") {
        if case .ended(let reason) = denied.phase { throw MobileCheckFailure(reason) }
        guard denied.awaitingIDConfirmation, let offer = admission.exchangeOffers.get().last, offer != previousOffer else { return nil }
        return offer
    }
    denied.disconnect()
    try require(denied.phase == .ended(reason: "已断开连接") && !denied.awaitingIDConfirmation, "Cancelled ID request stayed active")
    try await awaitAccountCondition("cancellation closes the real offer") {
        let state = try await hostState()
        return state.endedSessions?.contains(cancelledOffer) == true ? true : nil
    }
    print("PASS iOS confirmation can be denied by the host or cancelled by the viewer")

    let failures = MobileViewerSession(enableHardwareAudioOutput: false, account: lockout)
    defer { failures.disconnect() }
    for attempt in 1...6 {
        failures.startID(target(), address: address, secret: String(repeating: "X", count: 8))
        let text = try await awaitAccountCondition("authenticated ID failure \(attempt)") {
            if case .ended(let reason) = failures.phase { return reason }
            return nil
        }
        if attempt <= 5 {
            try require(text == "验证码不正确，请向对方确认后重试。" && failures.needsIDCode,
                        "Wrong code returned unexpected feedback: \(text)")
        } else {
            try require(text.hasPrefix("对方因多次验证失败已暂时锁定") || text.hasPrefix("对方已暂时锁定"),
                        "Lockout returned unexpected feedback: \(text)")
        }
    }
    let locked = try await hostState()
    try require((locked.idConnect?.lockedUntil ?? 0) > Int64(Date().timeIntervalSince1970), "Five host-verified failures did not lock the host")
    print("PASS iOS presents five authenticated wrong-code results and a real sixth-attempt lockout")
}

private final class ResolvedEndpointBox: @unchecked Sendable {
    var literal: AccountPublicDirectEndpoint?
    var unresolvable: AccountPublicDirectEndpoint?
}
