#if os(iOS)
import AVFoundation
import Combine
import QuietDeskCore
import UIKit

@MainActor
final class MobilePushToTalk: ObservableObject {
    @Published private(set) var transmitting = false
    @Published private(set) var error: String?
    @Published var listening = false

    typealias CapturedPacket = ([Data], TimeInterval, @escaping () -> Void) -> Void
    typealias StartCapture = (@escaping CapturedPacket) throws -> () -> Void
    private let playback: MobileAudioPlayer
    private let recordPermission: () -> AVAudioApplication.recordPermission
    private let startCapture: StartCapture

    init(enableHardwareOutput: Bool = true,
         recordPermission: @escaping () -> AVAudioApplication.recordPermission = { AVAudioApplication.shared.recordPermission },
         startCapture: @escaping StartCapture = { deliver in
             let capture = try MobileMicrophoneCapture(deliver: deliver)
             return { capture.stop() }
         }) {
        playback = MobileAudioPlayer(enableHardwareOutput: enableHardwareOutput)
        self.recordPermission = recordPermission
        self.startCapture = startCapture
    }

    var decodedChunks: Int { playback.decodedChunks }
    private var stopCapture: (() -> Void)?
    private var observers: [NSObjectProtocol] = []
    private var press: UUID?
    private var epoch: UInt32 = 0
    private var sequence: UInt64 = 0
    private var inFlightFrame: UUID?
    private var pendingAudio: [(data: Data, sampledAt: TimeInterval)] = []
    private var sendTimer: Timer?
    private var lastStart: TimeInterval?
    private var revision: (() -> UInt64?)?
    private var send: ((Message, ((Bool) -> Void)?) -> Void)?
    private var talkRevision: UInt64?
    private var receiveTimer: Timer?
    private var receiveEpoch: UInt32?

    func connect(revision: @escaping () -> UInt64?, send: @escaping (Message, ((Bool) -> Void)?) -> Void,
                 onAudioLoss: @escaping () -> Void) {
        self.revision = revision
        self.send = send
        let center = NotificationCenter.default
        observers = [
            AVAudioSession.interruptionNotification,
            AVAudioSession.routeChangeNotification,
            AVAudioSession.mediaServicesWereLostNotification,
            AVAudioSession.mediaServicesWereResetNotification
        ].map { name in
            center.addObserver(forName: name, object: AVAudioSession.sharedInstance(), queue: .main) { [weak self] note in
                if name == AVAudioSession.routeChangeNotification,
                   note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt ==
                    AVAudioSession.RouteChangeReason.categoryChange.rawValue { return }
                if name == AVAudioSession.interruptionNotification,
                   note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt ==
                    AVAudioSession.InterruptionType.ended.rawValue { return }
                MainActor.assumeIsolated {
                    self?.release()
                    onAudioLoss()
                }
            }
        }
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
        let now = CACurrentMediaTime()
        guard let revision = revision?(), epoch < UInt32.max,
              lastStart.map({ now - $0 >= 0.051 }) ?? true else { press = nil; return }
        do {
            stopCapture = try startCapture { [weak self] packets, latestSample, consumed in
                Task { @MainActor in
                    defer { consumed() }
                    self?.enqueue(packets, latestSample: latestSample, token: token)
                }
            }
            epoch += 1
            sequence = 0
            talkRevision = revision
            lastStart = now
            sendControl(.start, revision: revision)
            transmitting = true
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
        guard sendTimer == nil else { return }
        let timer = Timer(timeInterval: 0.020, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.sendNextFrame(token: token) }
        }
        RunLoop.main.add(timer, forMode: .common)
        sendTimer = timer
        sendNextFrame(token: token)
    }

    private func sendNextFrame(token: UUID) {
        guard press == token, let activeRevision = talkRevision else { return }
        guard revision?() == activeRevision, recordPermission() == .granted else {
            release()
            return
        }
        guard inFlightFrame == nil else { return }
        let now = CACurrentMediaTime()
        pendingAudio.removeAll { now - $0.sampledAt > 0.100 }
        guard !pendingAudio.isEmpty, sequence < UInt64.max else { return }
        let sample = pendingAudio.removeFirst()
        guard let packet = try? RemoteAudioPacket(epoch: epoch, sequence: sequence + 1, opusPayload: sample.data),
              let message = try? CollaborationPacket.talkFrame(revision: activeRevision, packet).message() else { return }
        sequence += 1
        let packetID = UUID()
        inFlightFrame = packetID
        send?(message) { [weak self] success in
            Task { @MainActor in
                guard let self, self.inFlightFrame == packetID else { return }
                self.inFlightFrame = nil
                if !success, self.press == token { self.release() }
            }
        }
    }

    func release() {
        press = nil
        sendTimer?.invalidate()
        sendTimer = nil
        pendingAudio.removeAll()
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
            do {
                try playback.start(epoch: epoch, magicCookie: nil)
                receiveEpoch = epoch
            } catch {
                self.error = "无法播放远端语音：\(error.localizedDescription)"
            }
            let timer = Timer(timeInterval: 0.05, repeats: true) { _ in
                MainActor.assumeIsolated { expire() }
            }
            RunLoop.main.add(timer, forMode: .common)
            receiveTimer = timer
        case .play(let packet):
            if receiveEpoch == packet.epoch && Self.hasTalkDuration(packet.opusPayload) { playback.push(packet) }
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
    }

    func disconnect() {
        release()
        stopPlayback()
        for observer in observers { NotificationCenter.default.removeObserver(observer) }
        observers.removeAll()
        listening = false
        send = nil
        revision = nil
        epoch = 0
        lastStart = nil
        inFlightFrame = nil
        error = nil
    }
}

private final class MobileMicrophoneCapture {
    private let engine = AVAudioEngine()
    private var running = false
    private let lock = NSLock()
    private var pending = false

    init(deliver: @escaping MobilePushToTalk.CapturedPacket) throws {
        try MobileSharedAudioSession.beginCapture()
        do {
            let input = engine.inputNode
            let source = input.outputFormat(forBus: 0)
            guard source.sampleRate > 0, source.channelCount > 0,
                  let target = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000,
                                             channels: 2, interleaved: false),
                  let converter = AVAudioConverter(from: source, to: target) else {
                throw DeskError.invalid("麦克风格式不可用")
            }
            let encoder = try OpusAudioEncoder(bitRate: 48_000)
            input.installTap(onBus: 0, bufferSize: 960, format: source) { [weak self] buffer, time in
                guard let self, time.isHostTimeValid else { return }
                let timestamp = AVAudioTime.seconds(forHostTime: time.hostTime)
                    + Double(buffer.frameLength) / source.sampleRate - 0.020
                // The callback owns the converter and encoder for the lifetime of this tap.
                let capacity = AVAudioFrameCount(ceil(Double(buffer.frameLength) * 48_000 / source.sampleRate)) + 32
                guard let output = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
                var supplied = false
                let status = converter.convert(to: output, error: nil) { _, state in
                    state.pointee = supplied ? .noDataNow : .haveData
                    if supplied { return nil }
                    supplied = true
                    return buffer
                }
                guard status != .error, let stereo = output.floatChannelData else { return }
                var samples: [Float] = []
                samples.reserveCapacity(Int(output.frameLength) * 2)
                for index in 0..<Int(output.frameLength) {
                    samples.append(stereo[0][index])
                    samples.append(stereo[1][index])
                }
                guard let packets = try? encoder.encode(interleavedStereoSamples: samples), !packets.isEmpty,
                      self.lock.withLock({ () -> Bool in
                          if self.pending { return false }
                          self.pending = true
                          return true
                      }) else { return }
                deliver(Array(packets.suffix(5)), timestamp) { [weak self] in
                    guard let self else { return }
                    self.lock.withLock { self.pending = false }
                }
            }
            do { try engine.start() } catch { input.removeTap(onBus: 0); throw error }
            running = true
        } catch {
            MobileSharedAudioSession.endCapture()
            throw error
        }
    }

    deinit { stop() }

    func stop() {
        guard running else { return }
        running = false
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        MobileSharedAudioSession.endCapture()
    }
}
#endif
