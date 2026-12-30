import Foundation

extension MediaSession {
    // Owned by the media queue. The full route, including both epochs, binds
    // every subsequent control message to its original prepare.
    package struct Transaction {
        package enum Stage { case preparing, ready, producing, decoded, committed }
        static let fastRequestInterval: TimeInterval = 0.05
        private static let maximumFastRequests = 20

        package init(id: UUID, stream: MediaStreamID, path: Path, started: TimeInterval) {
            self.id = id
            self.stream = stream
            self.path = path
            self.started = started
        }

        let id: UUID
        let stream: MediaStreamID
        let path: Path
        let started: TimeInterval
        package var stage: Stage = .preparing
        var cause: MediaSwitchCause?
        var packet: VideoPacket?
        var diagnostic: PerformanceDiagnostics.Token?
        package var frameSubmitted = false
        var receivedFullFragment = false
        var localNetwork = false
        var awaitingUDPVerification = false
        // A recovery on the path already in use: the host produces the keyframe without waiting for the
        // viewer's ready, and each side commits once the viewer decoded it.
        package var fast = false
        // Viewer, fast only: the host's ready arrived, so every control message sent before it has too.
        package var hostReady = false
        // Host, fast on UDP only: the keyframe waits for the pong of a ping sent after this transaction
        // began. That ping crossed the path behind everything the old stream had sent, so its answer shows
        // the path is up and its queue no longer holds the old stream's datagrams.
        package var livenessFrom: TimeInterval?
        var awaitingLiveness: Bool { livenessFrom != nil }
        // Viewer, fast only: when the datagram copy of the prepare last left, and how often.
        private var requestSentAt: TimeInterval = 0
        private var requestSends = 0
        // Viewer, fast only: the keyframe arrived before the host's ready. Control messages the host sent
        // while preparing this stream (its cursor binding) precede that ready, so decoding waits for it.
        var heldFrame: MediaFrame?


        package func matches(id: UUID, stream: MediaStreamID, path: Path) -> Bool {
            self.id == id && self.stream == stream && self.path == path
        }

        // The fast exchange has no viewer Ready or DecodedReady. A delayed
        // normal step must never bypass the fresh-pong gate or commit twice.
        package var acceptsViewerReady: Bool { !fast && stage == .ready }
        package var acceptsDecodedReady: Bool {
            !fast && frameSubmitted && (stage == .producing || stage == .decoded)
        }

        package mutating func beginFastFrame(lastAnsweredAt: TimeInterval) -> Bool {
            guard fast, stage == .ready else { return false }
            if let livenessFrom, lastAnsweredAt < livenessFrom { return false }
            livenessFrom = nil
            stage = .producing
            return true
        }

        package mutating func sentRequest(at uptime: TimeInterval) {
            requestSentAt = uptime
            requestSends += 1
        }

        package func shouldRepeat(at uptime: TimeInterval, pendingFrames: Int?) -> Bool {
            fast && path == .udp && !hostReady && stage == .ready && pendingFrames == 0
                && requestSends > 0 && requestSends < Self.maximumFastRequests && uptime - requestSentAt >= Self.fastRequestInterval
        }

        func control(_ operation: MediaControl.Operation, mediaFailure: Bool? = nil) -> MediaControl {
            MediaControl(operation, sessionID: stream.sessionID, transactionID: id,
                         transportEpoch: stream.transportEpoch, codecEpoch: stream.codecEpoch, path: path.rawValue,
                         mediaFailure: mediaFailure, fast: operation == .prepare && fast ? true : nil,
                         switchCause: operation == .prepare ? cause?.diagnosticCode : nil)
        }
    }
}
