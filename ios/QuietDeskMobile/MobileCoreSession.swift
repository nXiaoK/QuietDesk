import CoreVideo
import Foundation
import Network
import QuietDeskCore

/// Portable viewer core bridge shared by the iOS/iPadOS client and macOS interoperability checks.
public final class MobileCoreProbeSession: @unchecked Sendable {
    public struct Outcome: Equatable, Sendable {
        public let hostName: String
        public let negotiatedSettings: StreamSettings
        public let committedStream: MediaStreamID?
        public let mediaPathState: String?
        public let decodedFrames: Int
    }

    private var controlPeer: Peer?
    private var mediaSession: MediaSession?
    private let decoder = VideoDecoder()
    private let lock = NSLock()
    private var stopped = false

    public init() {}

    public func connectAndVerify(
        host: String,
        port: UInt16,
        key: PairingKey,
        preferred: StreamSettings = .automaticLocalDefault,
        udpEnabled: Bool = true,
        handshakeTimeout: TimeInterval = 10,
        minimumDecodedFrames: Int = 2,
        completion: @escaping @Sendable (Result<Outcome, Error>) -> Void
    ) {
        do {
            guard let nwPort = NWEndpoint.Port(rawValue: port) else {
                throw DeskError.invalid("端口无效")
            }
            let tlsParams = try MediaSecureTransport.tlsParameters(key: key, roles: [.control])
            let connection = NWConnection(host: NWEndpoint.Host(host), port: nwPort, using: tlsParams)
            let peer = Peer(connection: connection, handshakeTimeout: handshakeTimeout)
            lock.withLock { controlPeer = peer }

            var finished = false
            var remoteName = ""
            var negotiated = preferred
            var committedStream: MediaStreamID?
            var latestState: String?
            var decodedCount = 0

            func finish(_ result: Result<Outcome, Error>) {
                let shouldDeliver: Bool = lock.withLock {
                    guard !finished else { return false }
                    finished = true
                    return true
                }
                guard shouldDeliver else { return }
                stop()
                completion(result)
            }

            peer.onClose = { reason in
                finish(.failure(DeskError.invalid(reason)))
            }

            peer.onMessage = { [weak self] message in
                guard let self else { return }
                if self.lock.withLock({ self.stopped || finished }) { return }
                if self.lock.withLock({ self.mediaSession })?.receive(message) == true { return }
                do {
                    switch message.kind {
                    case .hello:
                        let hello = try Wire.readJSON(Hello.self, message.payload)
                        remoteName = hello.name
                        if hello.liveSettings == true {
                            let req = StreamSettingsRequest(id: UUID(), settings: preferred)
                            peer.send(try Wire.json(.streamSettingsRequest, req))
                        }
                        if hello.mediaTransportV1 == true {
                            let media = try MediaSession.viewer(
                                control: peer,
                                key: key,
                                host: host,
                                port: port,
                                settings: preferred,
                                udpEnabled: udpEnabled
                            )
                            media.onState = { state in
                                latestState = state
                            }
                            media.onCommitStream = { streamID, _ in
                                committedStream = streamID
                            }
                            media.onVideo = { [weak self] frame, ack in
                                guard let self else { ack(false); return }
                                self.decoder.decode(frame.packet) { result in
                                    peer.queue.async {
                                        switch result {
                                        case .success:
                                            ack(true)
                                            decodedCount += 1
                                            if decodedCount >= minimumDecodedFrames && committedStream != nil {
                                                finish(.success(Outcome(
                                                    hostName: remoteName,
                                                    negotiatedSettings: negotiated,
                                                    committedStream: committedStream,
                                                    mediaPathState: latestState,
                                                    decodedFrames: decodedCount
                                                )))
                                            }
                                        case .failure:
                                            ack(false)
                                        }
                                    }
                                }
                            }
                            self.lock.withLock { self.mediaSession = media }
                            media.start()
                        }
                    case .streamSettingsResult:
                        let res = try Wire.readJSON(StreamSettingsResult.self, message.payload)
                        negotiated = res.state.settings
                    case .video:
                        let packet = try VideoPacket.decode(message.payload)
                        self.decoder.decode(packet) { result in
                            peer.queue.async {
                                if case .success = result {
                                    var ack = Data()
                                    ack.put(packet.sequence)
                                    peer.send(Message(.acknowledgement, ack))
                                    decodedCount += 1
                                    if self.lock.withLock({ self.mediaSession == nil }) && decodedCount >= minimumDecodedFrames {
                                        finish(.success(Outcome(
                                            hostName: remoteName,
                                            negotiatedSettings: negotiated,
                                            committedStream: nil,
                                            mediaPathState: nil,
                                            decodedFrames: decodedCount
                                        )))
                                    }
                                }
                            }
                        }
                    default:
                        break
                    }
                } catch {
                    finish(.failure(error))
                }
            }

            peer.start()
        } catch {
            completion(.failure(error))
        }
    }

    public func stop() {
        let (peer, media): (Peer?, MediaSession?) = lock.withLock {
            guard !stopped else { return (nil, nil) }
            stopped = true
            let currentPeer = controlPeer
            let currentMedia = mediaSession
            controlPeer = nil
            mediaSession = nil
            return (currentPeer, currentMedia)
        }
        media?.stop()
        peer?.close("会话已结束")
        decoder.stop()
    }
}
