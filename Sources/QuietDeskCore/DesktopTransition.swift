import Foundation

/// One owner on the authenticated connection's serial executor. A change in
/// permission or display invalidates deferred work from the previous picture.
/// This does not advertise the capability, admit a viewer or open a desktop.
public final class DesktopTransitionViewer {
    public struct Stamp: Equatable, Sendable {
        public let sessionID: UUID
        public let surfaceEpoch: UInt64
        public let revision: UInt64
    }

    public enum Change: Equatable, Sendable {
        case present(MediaFrameHeader)
        case clear
    }

    /// Pass this object through the presenter. A late callback may only
    /// complete its own request, even if the visible pixels happen to match.
    public struct Request: Equatable, Sendable {
        public let stamp: Stamp
        public let change: Change
        fileprivate let challenge: UUID

        fileprivate init(_ message: Message) throws {
            let invalid = DeskError.invalid("桌面切换确认无效")
            guard message.kind == .desktopTransition,
                  message.payload.count == 49 || message.payload.count == 81 else { throw invalid }
            var reader = ByteReader(message.payload)
            let operation: UInt8 = try reader.take()
            guard let session = ConnectionApproval.uuid(try reader.bytes(16)) else { throw invalid }
            stamp = Stamp(sessionID: session, surfaceEpoch: try reader.take(), revision: try reader.take())
            guard (1...2).contains(stamp.surfaceEpoch), stamp.revision > 0,
                  let nonce = ConnectionApproval.uuid(try reader.bytes(16)) else { throw invalid }
            challenge = nonce
            switch operation {
            case 1:
                guard let media = ConnectionApproval.uuid(try reader.bytes(16)) else { throw invalid }
                let stream = MediaStreamID(sessionID: media, transportEpoch: try reader.take(), codecEpoch: try reader.take())
                let frameID: UInt64 = try reader.take()
                guard stream.transportEpoch > 0, stream.codecEpoch > 0, frameID == 1 else { throw invalid }
                change = .present(MediaFrameHeader(stream: stream, frameID: frameID, isIDR: true))
            case 3:
                change = .clear
            default:
                throw invalid
            }
            guard reader.remaining == 0 else { throw invalid }
        }

        fileprivate func receipt() -> Message {
            var payload = Data([change == .clear ? 4 : 2])
            payload.append(ConnectionApproval.uuidBytes(stamp.sessionID))
            payload.put(stamp.surfaceEpoch)
            payload.put(stamp.revision)
            payload.append(ConnectionApproval.uuidBytes(challenge))
            if case let .present(header) = change {
                payload.append(ConnectionApproval.uuidBytes(header.stream.sessionID))
                payload.put(header.stream.transportEpoch)
                payload.put(header.stream.codecEpoch)
                payload.put(header.frameID)
            }
            return Message(.desktopTransition, payload)
        }
    }

    public enum Phase: Equatable, Sendable {
        case awaitingSnapshot, awaitingSource(UInt64), viewOnly(Stamp)
        case committed(Stamp, MediaFrameHeader), confirm(Request), awaitingInput(Stamp)
        case interactive(Stamp), clearing(Stamp), ended
    }

    private let capabilities: SessionCapabilities
    private let sessionID: UUID
    private let expires: ContinuousClock.Instant
    private let waitLimit: Duration
    private var mirror = SessionPermissionMirror()
    private var current = Phase.awaitingSnapshot
    private var stream: MediaStreamID?
    private var until: ContinuousClock.Instant

    public init?(capabilities: SessionCapabilities, sessionID: UUID, expires: ContinuousClock.Instant, waitLimit: Duration) {
        let now = ContinuousClock.now
        guard capabilities.isViewer, capabilities.negotiated.isSuperset(of: [.sessionPermissions, .desktopTransitionV1]),
              ConnectionApproval.uuidBytes(sessionID).contains(where: { $0 != 0 }),
              expires > now, waitLimit > .zero else { return nil }
        self.capabilities = capabilities
        self.sessionID = sessionID
        self.expires = expires
        self.waitLimit = waitLimit
        until = now + min(now.duration(to: expires), waitLimit)
    }

    public var deadline: ContinuousClock.Instant? { current == .ended ? nil : until }

    public var phase: Phase {
        if ContinuousClock.now >= until { stop() }
        return current
    }

    public func stop() {
        stream = nil
        current = .ended
    }

    public func allowsInput(_ stamp: Stamp, stream: MediaStreamID) -> Bool {
        phase == .interactive(stamp) && self.stream == stream
    }

    /// Call after the local media transaction has committed the opening IDR.
    public func committed(_ stamp: Stamp, header: MediaFrameHeader) -> Bool {
        let next = header.stream
        guard phase == .viewOnly(stamp), header.isIDR, header.frameID == 1,
              ConnectionApproval.uuidBytes(next.sessionID).contains(where: { $0 != 0 }),
              next.transportEpoch > 0, next.codecEpoch > 0 else { return false }
        if let stream {
            guard stream.sessionID == next.sessionID, stream.transportEpoch < next.transportEpoch,
                  stream.codecEpoch < next.codecEpoch else { return false }
        }
        stream = next
        current = .committed(stamp, header)
        return true
    }

    /// The owner must discard the old display and pending input on clearing,
    /// termination, timeout or error, including when the peer disconnects.
    public func receive(_ message: Message) throws -> Phase {
        do {
            try advance(message)
            return phase
        } catch {
            stop()
            throw error
        }
    }

    private func advance(_ message: Message) throws {
        let initial = phase
        let invalid = DeskError.invalid("桌面切换顺序或权限无效")
        guard initial != .ended else { throw invalid }
        if message.kind == .desktopTransition {
            let work = try Request(message)
            switch work.change {
            case .present(let frame):
                guard initial == .committed(work.stamp, frame) else { throw invalid }
            case .clear:
                guard initial == .clearing(work.stamp) else { throw invalid }
            }
            current = .confirm(work)
            return
        }
        let previous = mirror.snapshot?.revision ?? 0
        try mirror.receive(message, using: capabilities)
        guard phase == initial, let snapshot = mirror.snapshot, snapshot.sessionID == sessionID,
              previous < UInt64.max, snapshot.revision == previous + 1 else { throw invalid }
        func stamp(_ epoch: UInt64) -> Stamp {
            Stamp(sessionID: sessionID, surfaceEpoch: epoch, revision: snapshot.revision)
        }
        let grants = snapshot.permissions
        switch initial {
        case .awaitingSnapshot where grants.isEmpty:
            current = .awaitingSource(1)
        case .awaitingSource(let epoch) where grants == .view:
            current = .viewOnly(stamp(epoch))
        case .awaitingInput(let prior) where grants == [.view, .input]:
            until = expires
            current = .interactive(stamp(prior.surfaceEpoch))
        case .interactive(let prior) where prior.surfaceEpoch == 1 && grants.isEmpty:
            let now = ContinuousClock.now
            until = now + min(now.duration(to: expires), waitLimit)
            current = .clearing(stamp(1))
        default:
            guard grants.isEmpty else { throw invalid }
            stop()
        }
    }

    /// A successful local paint or clear is required. Receiving an encoded
    /// frame or sending a decode acknowledgement is insufficient.
    public func completed(_ request: Request, observed: Change) -> Message? {
        guard phase == .confirm(request), request.change == observed else { return nil }
        switch observed {
        case .present: current = .awaitingInput(request.stamp)
        case .clear: current = .awaitingSource(2)
        }
        return request.receipt()
    }
}
