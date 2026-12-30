import AVFoundation
import Foundation
import QuietDeskCore

/// Low-latency 48 kHz stereo Opus audio player backed by `OpusAudioDecoder`,
/// `RemoteAudioJitterBuffer`, `AudioLossConcealer`, and `AVAudioEngine` (`AVAudioPlayerNode`).
public final class MobileAudioPlayer: @unchecked Sendable {
    private let queue = DispatchQueue(label: "quietdesk.mobile.audio", qos: .userInteractive)
    private let enableHardwareOutput: Bool

    private var decoder: OpusAudioDecoder?
    private var jitter = RemoteAudioJitterBuffer(prebufferPackets: 2, maxTotalBufferedPackets: 5)
    private var concealer = AudioLossConcealer()
    private var activeEpoch: UInt32 = 0
    private var inFlightBuffers: Int = 0
    private var decodedChunkCounter: Int = 0
    private var running = false

    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var pcmFormat: AVAudioFormat?
    #if os(iOS)
    private var holdsAudioSession = false
    #endif
    private var observers: [NSObjectProtocol] = []

    public init(enableHardwareOutput: Bool = true) {
        self.enableHardwareOutput = enableHardwareOutput
    }

    deinit {
        stop()
    }

    public var decodedChunks: Int {
        queue.sync { decodedChunkCounter }
    }

    public func start(epoch: UInt32, magicCookie: Data?) throws {
        try queue.sync {
            stopLocked()
            let opus = try OpusAudioDecoder(magicCookie: magicCookie)
            decoder = opus
            activeEpoch = epoch
            jitter.reset(epoch: epoch)
            concealer.reset()
            inFlightBuffers = 0

            if enableHardwareOutput {
                do { try configureAudioSessionAndEngineLocked() } catch {
                    stopLocked()
                    throw error
                }
            }
            running = true
        }
    }

    public func push(_ packet: RemoteAudioPacket) {
        queue.async { [weak self] in
            guard let self, self.running, packet.epoch == self.activeEpoch else { return }
            self.jitter.push(packet, inFlightPlayoutBuffers: self.inFlightBuffers)
            self.drainReadyStepsLocked()
        }
    }

    public func stop() {
        queue.sync {
            stopLocked()
        }
    }

    private func drainReadyStepsLocked() {
        guard running, let decoder else { return }
        let steps = jitter.popReadySteps(inFlightPlayoutBuffers: inFlightBuffers, maxInFlightBuffers: 3)
        for step in steps {
            let interleaved: [Float]
            switch step {
            case .packet(let pkt):
                guard let raw = try? decoder.decode(pkt.opusPayload), !raw.isEmpty else { continue }
                interleaved = concealer.observeDecoded(raw)
            case .conceal(let count):
                var acc: [Float] = []
                for _ in 0..<max(1, count) {
                    acc.append(contentsOf: concealer.synthesizeConcealment())
                }
                interleaved = acc
            }
            decodedChunkCounter += 1
            if enableHardwareOutput {
                scheduleInterleavedStereoLocked(interleaved)
            }
        }
    }

    private func configureAudioSessionAndEngineLocked() throws {
        #if os(iOS)
        let audioSession = AVAudioSession.sharedInstance()
        try MobileSharedAudioSession.beginPlayback()
        holdsAudioSession = true

        let routeObs = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification,
            object: audioSession,
            queue: nil
        ) { [weak self] _ in
            self?.queue.async {
                self?.restartEngineIfNeededLocked()
            }
        }
        let interruptObs = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: audioSession,
            queue: nil
        ) { [weak self] note in
            let typeVal = note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            if typeVal == AVAudioSession.InterruptionType.ended.rawValue {
                self?.queue.async {
                    try? AVAudioSession.sharedInstance().setActive(true)
                    self?.restartEngineIfNeededLocked()
                }
            }
        }
        observers.append(contentsOf: [routeObs, interruptObs])
        #endif

        guard let format = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: Double(RemoteAudioControl.sampleRate),
            channels: AVAudioChannelCount(RemoteAudioControl.channels),
            interleaved: false
        ) else {
            throw DeskError.invalid("无法初始化 48 kHz 立体声播放格式")
        }
        let eng = AVAudioEngine()
        let node = AVAudioPlayerNode()
        eng.attach(node)
        eng.connect(node, to: eng.mainMixerNode, format: format)
        try eng.start()
        node.play()

        self.pcmFormat = format
        self.engine = eng
        self.playerNode = node
    }

    private func restartEngineIfNeededLocked() {
        guard running, enableHardwareOutput, let engine, let playerNode else { return }
        if !engine.isRunning {
            try? engine.start()
        }
        if !playerNode.isPlaying {
            playerNode.play()
        }
    }

    private func scheduleInterleavedStereoLocked(_ interleaved: [Float]) {
        guard let format = pcmFormat, let playerNode, let engine else { return }
        if !engine.isRunning {
            try? engine.start()
            playerNode.play()
        }
        let channels = RemoteAudioControl.channels
        let frameCount = interleaved.count / channels
        guard frameCount > 0,
              let pcmBuffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frameCount)),
              let floatChannelData = pcmBuffer.floatChannelData else {
            return
        }
        pcmBuffer.frameLength = AVAudioFrameCount(frameCount)
        let left = floatChannelData[0]
        let right = floatChannelData[1]
        for frame in 0..<frameCount {
            left[frame] = interleaved[frame * 2]
            right[frame] = interleaved[frame * 2 + 1]
        }

        inFlightBuffers += 1
        playerNode.scheduleBuffer(pcmBuffer, completionCallbackType: .dataConsumed) { [weak self] _ in
            self?.queue.async {
                guard let self else { return }
                self.inFlightBuffers = max(0, self.inFlightBuffers - 1)
                self.drainReadyStepsLocked()
            }
        }
    }

    private func stopLocked() {
        running = false
        for obs in observers {
            NotificationCenter.default.removeObserver(obs)
        }
        observers.removeAll()
        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        engine = nil
        pcmFormat = nil
        decoder = nil
        inFlightBuffers = 0
        #if os(iOS)
        if holdsAudioSession {
            holdsAudioSession = false
            MobileSharedAudioSession.endPlayback()
        }
        #endif
    }
}

#if os(iOS)
// AVAudioSession is process-wide. The system-audio and voice players keep separate engines.
enum MobileSharedAudioSession {
    private static let lock = NSLock()
    private static var playbackCount = 0
    private static var capturing = false

    static func beginPlayback() throws {
        try lock.withLock {
            if playbackCount == 0 && !capturing { try activatePlayback() }
            playbackCount += 1
        }
    }

    static func endPlayback() {
        lock.withLock {
            playbackCount -= 1
            if playbackCount == 0 && !capturing { deactivate() }
        }
    }

    static func beginCapture() throws {
        try lock.withLock {
            let session = AVAudioSession.sharedInstance()
            do {
                try session.setCategory(.playAndRecord, mode: .voiceChat, options: [.allowBluetoothHFP, .defaultToSpeaker, .mixWithOthers])
                try? session.setPreferredIOBufferDuration(0.01)
                try session.setActive(true)
                capturing = true
            } catch {
                restorePlayback()
                throw error
            }
        }
    }

    static func endCapture() {
        lock.withLock {
            capturing = false
            restorePlayback()
        }
    }

    private static func restorePlayback() {
        if playbackCount > 0 { try? activatePlayback() } else { deactivate() }
    }

    private static func activatePlayback() throws {
        let session = AVAudioSession.sharedInstance()
        try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
        try? session.setPreferredSampleRate(Double(RemoteAudioControl.sampleRate))
        try? session.setPreferredIOBufferDuration(0.01)
        try session.setActive(true)
    }

    private static func deactivate() {
        try? AVAudioSession.sharedInstance().setActive(false, options: [.notifyOthersOnDeactivation])
    }
}
#endif
