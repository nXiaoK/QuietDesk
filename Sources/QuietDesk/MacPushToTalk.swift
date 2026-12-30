import AVFoundation
import Combine
import QuietDeskCore
import AppKit
import SwiftUI

@MainActor
final class MacPushToTalk: ObservableObject {
    @Published private(set) var transmitting = false
    @Published private(set) var error: String?

    @Published private(set) var devices: [AVCaptureDevice] = []
    @Published var deviceID: String? {
        didSet { if deviceID != oldValue { release() } }
    }
    typealias CapturedPacket = ([Data], TimeInterval, @escaping () -> Void) -> Void
    typealias SendRealtime = (Message, @escaping () -> Bool, @escaping (Bool) -> Void) -> Void
    typealias StartCapture = (AVCaptureDevice?, @escaping CapturedPacket) throws -> () -> Void

    private let makePlaybackBackend: ((DispatchQueue) throws -> AudioPlayoutBackend)?
    private lazy var playback = ViewerAudioPlayer(makeBackend: playbackFactory,
                                                   requireExactPacketDuration: true) { [weak self] error in
        Task { @MainActor in self?.error = error }
    }

    private var playbackFactory: ((DispatchQueue) throws -> AudioPlayoutBackend)? {
        if let makePlaybackBackend { return makePlaybackBackend }
        guard retireOnOutputChange else { return nil }
        return { [weak self] queue in
            try AVAudioEnginePlayoutBackend(queue: queue, onRouteChange: { [weak self] in
                Task { @MainActor in
                    guard let self, self.send != nil else { return }
                    self.release()
                    self.onAudioLoss?()
                }
            })
        }
    }
    private let recordPermission: () -> AVAudioApplication.recordPermission
    private let startCapture: StartCapture
    private let useSystemDevices: Bool
    private let retireOnOutputChange: Bool

    init(makePlaybackBackend: ((DispatchQueue) throws -> AudioPlayoutBackend)? = nil,
         recordPermission: @escaping () -> AVAudioApplication.recordPermission = { AVAudioApplication.shared.recordPermission },
         startCapture: @escaping StartCapture = { device, deliver in
             guard let device else { throw DeskError.invalid("没有可用的麦克风") }
             let capture = try MacMicrophoneCapture(device: device, deliver: deliver)
             return { capture.stop() }
         }, useSystemDevices: Bool = true, retireOnOutputChange: Bool = false) {
        self.makePlaybackBackend = makePlaybackBackend
        self.recordPermission = recordPermission
        self.startCapture = startCapture
        self.useSystemDevices = useSystemDevices
        self.retireOnOutputChange = retireOnOutputChange
    }

    private var stopCapture: (() -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var press: UUID?
    private var sendEpoch: TalkSendEpoch?
    private var sendRealtime: SendRealtime?
    private var onAudioLoss: (() -> Void)?
    private var epoch: UInt32 = 0
    private var sequence: UInt64 = 0
    private var inFlightFrame: UUID?
    private var pendingAudio: [(data: Data, sampledAt: TimeInterval)] = []
    private var sendTimer: Timer?
    private var lastStart: TimeInterval?
    private var lastSample: TimeInterval?
    private var revision: (() -> UInt64?)?
    private var send: ((Message, ((Bool) -> Void)?) -> Void)?
    private var talkRevision: UInt64?
    private var receiveTimer: Timer?
    private var receiveEpoch: UInt32?
    @Published private(set) var receiving = false

    func connect(revision: @escaping () -> UInt64?, send: @escaping (Message, ((Bool) -> Void)?) -> Void,
                 sendRealtime: SendRealtime? = nil, onAudioLoss: @escaping () -> Void) {
        self.revision = revision
        self.send = send
        self.sendRealtime = sendRealtime
        self.onAudioLoss = onAudioLoss
        let center = NotificationCenter.default
        refreshDevices()
        observers = [
            AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification,
            AVCaptureSession.runtimeErrorNotification, AVCaptureSession.wasInterruptedNotification,
            NSApplication.didResignActiveNotification, NSWindow.didResignKeyNotification
        ].map { name in
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                MainActor.assumeIsolated {
                    guard let self else { return }
                    if name == AVCaptureDevice.wasConnectedNotification || name == AVCaptureDevice.wasDisconnectedNotification {
                        guard (note.object as? AVCaptureDevice)?.hasMediaType(.audio) == true else { return }
                        self.refreshDevices()
                    }
                    self.release()
                    onAudioLoss()
                }
            }
        }
    }

    private func refreshDevices() {
        guard useSystemDevices else { return }
        devices = AVCaptureDevice.DiscoverySession(deviceTypes: [.microphone, .external],
                                                    mediaType: .audio, position: .unspecified).devices
        if let deviceID, !devices.contains(where: { $0.uniqueID == deviceID }) { self.deviceID = nil }
    }

    func hold() {
        guard press == nil, revision?() != nil else { return }
        let token = UUID()
        press = token
        error = nil
        switch recordPermission() {
        case .granted: start(token)
        case .undetermined:
            // Returning from the permission prompt requires a fresh press.
            press = nil
            AVAudioApplication.requestRecordPermission { [weak self] allowed in
                Task { @MainActor in
                    guard self?.send != nil else { return }
                    self?.error = allowed ? "麦克风已授权，请重新按住说话。" : "请在系统设置中允许使用麦克风。"
                }
            }
        default:
            press = nil
            error = "请在系统设置中允许使用麦克风。"
        }
    }

    private func start(_ token: UUID) {
        let now = SessionClock.uptime
        guard let revision = revision?(), epoch < UInt32.max,
              lastStart.map({ now - $0 >= 0.051 }) ?? true else { press = nil; return }
        do {
            let device = deviceID.flatMap { id in devices.first { $0.uniqueID == id } }
                ?? (useSystemDevices ? AVCaptureDevice.default(for: .audio) : nil)
            stopCapture = try startCapture(device) { [weak self] packets, latestSample, consumed in
                Task { @MainActor in
                    defer { consumed() }
                    self?.enqueue(packets, latestSample: latestSample, token: token)
                }
            }
            epoch += 1
            sequence = 0
            talkRevision = revision
            sendEpoch = TalkSendEpoch()
            lastStart = now
            sendControl(.start, revision: revision)
            transmitting = true
            lastSample = now
            let timer = Timer(timeInterval: 0.020, repeats: true) { [weak self] _ in
                MainActor.assumeIsolated { self?.sendNextFrame(token: token) }
            }
            RunLoop.main.add(timer, forMode: .common)
            sendTimer = timer
        } catch {
            release()
            self.error = "麦克风启动失败：\(error.localizedDescription)"
        }
    }

    private func enqueue(_ packets: [Data], latestSample: TimeInterval, token: UUID) {
        guard press == token, talkRevision != nil else { return }
        for (index, packet) in packets.enumerated() {
            let timestamp = latestSample - Double(packets.count - 1 - index) * 0.020
            pendingAudio.append((packet, timestamp))
        }
        if pendingAudio.count > 5 { pendingAudio.removeFirst(pendingAudio.count - 5) }
        lastSample = latestSample
    }

    private func sendNextFrame(token: UUID) {
        guard press == token, let activeRevision = talkRevision else { return }
        guard revision?() == activeRevision, recordPermission() == .granted else {
            release()
            return
        }
        let now = SessionClock.uptime
        if let lastSample, now - lastSample > 1.5 {
            release()
            error = "麦克风未返回音频，请检查设备后重新按住说话。"
            return
        }
        guard inFlightFrame == nil else { return }
        pendingAudio.removeAll { now - $0.sampledAt > 0.100 }
        guard !pendingAudio.isEmpty, sequence < UInt64.max else { return }
        let sample = pendingAudio.removeFirst()
        guard let packet = try? RemoteAudioPacket(epoch: epoch, sequence: sequence + 1, opusPayload: sample.data),
              let message = try? CollaborationPacket.talkFrame(revision: activeRevision, packet).message() else { return }
        sequence += 1
        let packetID = UUID()
        inFlightFrame = packetID
        let completion: (Bool) -> Void = { [weak self] success in
            Task { @MainActor in
                guard let self, self.inFlightFrame == packetID else { return }
                self.inFlightFrame = nil
                if !success, self.press == token { self.release() }
            }
        }
        if let sendRealtime, let sendEpoch {
            sendRealtime(message, { sendEpoch.isLive && SessionClock.uptime - sample.sampledAt <= 0.100 }, completion)
        } else {
            send?(message, completion)
        }
    }

    func release() {
        press = nil
        sendEpoch?.retire()
        sendEpoch = nil
        sendTimer?.invalidate()
        sendTimer = nil
        pendingAudio.removeAll()
        lastSample = nil
        stopCapture?()
        stopCapture = nil
        if let talkRevision {
            sendControl(.stop, revision: talkRevision)
            self.talkRevision = nil
        }
        transmitting = false
    }

    func synchronize() {
        if let talkRevision, revision?() != talkRevision { release() }
    }

    private func sendControl(_ action: CollaborationTalkControl.Action, revision: UInt64) {
        if let message = try? CollaborationPacket.talkControl(.init(revision: revision, epoch: epoch, action: action)).message() {
            send?(message, nil)
        }
    }

    func receive(_ effect: CollaborationEffect, expire: @escaping () -> Void) {
        switch effect {
        case .startTalk(let epoch):
            stopPlayback()
            playback.start(epoch: epoch, magicCookie: nil, paused: false)
            receiveEpoch = epoch
            receiving = true
            let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated { expire() }
            }
            RunLoop.main.add(timer, forMode: .common)
            receiveTimer = timer
        case .play(let packet):
            if receiveEpoch == packet.epoch && Self.hasTalkDuration(packet.opusPayload) { playback.receive(packet) }
        case .stopTalk:
            stopPlayback()
        default: break
        }
    }

    // RFC 6716 §3.1: the TOC determines packet duration before AudioToolbox decodes it.
    private static func hasTalkDuration(_ payload: Data) -> Bool {
        guard let toc = payload.first else { return false }
        let config = Int(toc >> 3)
        let frames: Int
        switch toc & 3 {
        case 0: frames = 1
        case 1, 2: frames = 2
        default: frames = payload.dropFirst().first.map { Int($0 & 63) } ?? 0
        }
        let frameSamples = switch config {
        case 0..<12: [480, 960, 1920, 2880][config % 4]
        case 12..<16: [480, 960][config % 2]
        default: [120, 240, 480, 960][config % 4]
        }
        return frames * frameSamples == RemoteAudioControl.framesPerPacket
    }

    private func stopPlayback() {
        receiveTimer?.invalidate()
        receiveTimer = nil
        if receiveEpoch != nil { playback.stop() }
        receiveEpoch = nil
        receiving = false
    }

    func disconnect() {
        release()
        stopPlayback()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        send = nil
        sendRealtime = nil
        onAudioLoss = nil
        revision = nil
        epoch = 0
        lastStart = nil
        inFlightFrame = nil
        error = nil
    }
}

private final class TalkSendEpoch {
    private let lock = NSLock()
    private var live = true

    var isLive: Bool { lock.withLock { live } }
    func retire() { lock.withLock { live = false } }
}

private final class MacMicrophoneCapture: NSObject, AVCaptureAudioDataOutputSampleBufferDelegate {
    private let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "quietdesk.microphone", qos: .userInteractive)
    private let encoder: OpusAudioEncoder
    private let deliver: MacPushToTalk.CapturedPacket
    private let lock = NSLock()
    private var active = true
    private var pending = false

    init(device: AVCaptureDevice, deliver: @escaping MacPushToTalk.CapturedPacket) throws {
        self.deliver = deliver
        encoder = try OpusAudioEncoder(bitRate: 48_000)
        super.init()

        let input = try AVCaptureDeviceInput(device: device)
        let output = AVCaptureAudioDataOutput()
        output.audioSettings = [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVLinearPCMIsFloatKey: false,
            AVLinearPCMBitDepthKey: 16,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2
        ]
        guard session.canAddInput(input), session.canAddOutput(output) else {
            throw DeskError.invalid("麦克风格式不可用")
        }
        session.addInput(input)
        session.addOutput(output)
        output.setSampleBufferDelegate(self, queue: queue)
        queue.async { [self] in
            if lock.withLock({ active }) { session.startRunning() }
        }
    }

    func stop() {
        lock.withLock { active = false }
        queue.async { [self] in session.stopRunning() }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer,
                       from connection: AVCaptureConnection) {
        guard let clock = session.synchronizationClock else { return }
        let hostClock = CMClockGetHostTimeClock()
        let timestamp = CMSyncConvertTime(CMSampleBufferGetPresentationTimeStamp(sampleBuffer), from: clock, to: hostClock)
        let duration = CMSampleBufferGetDuration(sampleBuffer)
        let end = timestamp.seconds + (duration.isNumeric ? duration.seconds : 0)
        let now = CMClockGetTime(hostClock).seconds
        guard end.isFinite, now - end <= 0.100, lock.withLock({ active && !pending }),
              let samples = try? RemoteAudioSampleExtractor.extractInterleavedStereo48k(sampleBuffer),
              let packets = try? encoder.encode(interleavedStereoSamples: samples), !packets.isEmpty else { return }
        lock.withLock { pending = true }
        deliver(Array(packets.suffix(5)), SessionClock.uptime - max(0, now - end)) { [weak self] in
            guard let self else { return }
            self.lock.withLock { self.pending = false }
        }
    }
}

struct MacTalkControls: View {
    @ObservedObject var collaboration: MacCollaboration

    var body: some View {
        if collaboration.canOfferTalkSend || collaboration.canOfferTalkReceive {
            MacTalkConsentControls(collaboration: collaboration, voice: collaboration.voice)
        }
    }
}

private struct MacTalkConsentControls: View {
    @ObservedObject var collaboration: MacCollaboration
    @ObservedObject var voice: MacPushToTalk
    @GestureState private var held = false

    var body: some View {
        if collaboration.canOfferTalkReceive {
            Toggle("接收对方语音", isOn: $collaboration.listenConsent)
            if voice.receiving { Text("正在接收语音").foregroundStyle(.secondary) }
        }
        if collaboration.canOfferTalkSend {
            Toggle("允许本次会话使用麦克风", isOn: $collaboration.speakConsent)
            if collaboration.speakConsent {
                Picker("麦克风", selection: $voice.deviceID) {
                    Text("系统默认").tag(String?.none)
                    ForEach(voice.devices, id: \.uniqueID) { device in
                        Text(device.localizedName).tag(Optional(device.uniqueID))
                    }
                }
                Text(voice.transmitting ? "正在发送语音" : "按住说话")
                    .padding(8)
                    .background(.regularMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    .accessibilityAddTraits(.isButton)
                    .disabled(!collaboration.canSpeak)
                    .gesture(DragGesture(minimumDistance: 0).updating($held) { _, state, _ in state = true })
                    .onChange(of: held) { _, value in
                        if value { voice.hold() } else { voice.release() }
                    }
                    .onDisappear { voice.release() }
                if !collaboration.canSpeak { Text("等待本次会话的通话权限").foregroundStyle(.secondary) }
            }
            if let error = voice.error { Text(error).foregroundStyle(.secondary) }
        }
    }
}
