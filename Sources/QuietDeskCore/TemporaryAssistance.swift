import CryptoKit
import Foundation

/// Account service operations shared by native temporary-assistance clients.
public enum TemporaryAssistance {
    public struct Request: Codable, Sendable {
        public let action: String
        public let invite: String?
        public let code: String?

        public let decision: String?

        public init(_ action: String, invite: String? = nil, code: String? = nil, decision: String? = nil) {
            self.action = action
            self.invite = invite
            self.code = code
            self.decision = decision
        }
    }

    public struct Status: Decodable, Sendable {
        public let invite: String
        public let state: String
        public let reason: String?
        public let technician: String?
        public let pollAfter: Int?
        public let lease: Int?
        public let handoff: Route?
        fileprivate let consumption: Consumption?

        public var pollInterval: Duration { .seconds(min(10, max(1, pollAfter ?? 2))) }

        public func deadline(since sent: ContinuousClock.Instant) throws -> ContinuousClock.Instant {
            guard let lease, (1...10).contains(lease) else { throw DeskError.invalid("临时协助授权已过期") }
            return sent.advanced(by: .seconds(lease))
        }

        public var endingMessage: String {
            switch reason {
            case "host_denied": "求助者拒绝了邀请"
            case "participant_revoked": "邀请已撤回"
            case "participant_ended": "协助已结束"
            case "technician_unavailable": "技术员已离线"
            case "service_disabled": "临时协助服务已关闭"
            default: "协助已过期"
            }
        }
    }

    fileprivate struct Consumption: Decodable, Sendable {
        let session: UUID
        let name: String?
        let usage: AccountExchangeRelay.Status
    }

    /// Bound to a single approved handoff. Polls update counters, never
    /// switch a free route to paid or display data from a previous invite.
    public struct Link: Sendable {
        private let invite: String
        private let session: UUID
        private let usesTunnel: Bool
        private var path: SessionLinkSummary.Path
        private var name: String?
        private var usage: AccountExchangeRelay.Usage?

        public init?(_ handoff: Status) {
            guard let route = handoff.handoff, handoff.state == "approved", !handoff.invite.isEmpty,
                  route.localPort != 0, route.owned != true || route.localPort == nil else { return nil }
            invite = handoff.invite
            session = route.session
            usesTunnel = route.localPort != nil
            path = route.owned == true ? .owned : usesTunnel ? .unclassifiedRelay : .platform
            renew(handoff)
        }

        public mutating func renew(_ status: Status) {
            guard usesTunnel, status.invite == invite,
                  status.state == "approved" || status.state == "connected",
                  let meter = status.consumption, meter.session == session,
                  let platform = meter.usage.platform,
                  path == .unclassifiedRelay || (path == .platform) == platform,
                  let next = meter.usage.usage(platform: platform),
                  next.used >= (usage?.used ?? 0) else { return }
            path = platform ? .platform : .mutual
            name = meter.name
            usage = next
        }

        public func summary(rtt: Double?) -> SessionLinkSummary {
            SessionLinkSummary(path: path, node: name, rtt: rtt, usage: usage)
        }
    }

    public struct Route: Decodable, Sendable {
        public let owned: Bool?
        public let session: UUID
        public let localPort: UInt16?
        private let relay: Ticket
        private let password: String

        struct Ticket: Decodable, Sendable {
            let endpoint: String
            let certSHA256: String?
            let deviceID: UUID
            let ticket: String
        }

        public func hostTransport(port: UInt16) throws -> RelayHostRegistration {
            guard relay.deviceID == session else { throw DeskError.invalid("临时协助目标不匹配") }
            let ticket = relay.ticket
            let owner = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
            return try RelayHostRegistration(endpoint: RelayEndpoint(address: relay.endpoint),
                credential: .ticket { ticket }, deviceID: session, ownerKey: owner, localPort: port,
                leafPin: RelayLeafPin(sha256: relay.certSHA256))
        }

        public func transportKey() throws -> PairingKey {
            try TemporaryAssistance.transportKey(session: session, password: password)
        }

        public func viewerTransport() throws -> (RelayViewerBridge, PairingKey) {
            guard relay.deviceID == session else { throw DeskError.invalid("临时协助目标不匹配") }
            let key = try transportKey()
            let ticket = relay.ticket
            let forwarder = try RelayViewerBridge(endpoint: RelayEndpoint(address: relay.endpoint),
                credential: .ticket { ticket }, deviceID: session, udpEnabled: false,
                leafPin: RelayLeafPin(sha256: relay.certSHA256))
            return (forwarder, key)
        }
    }

    public struct ViewerAdmission {
        private let session: UUID
        private let local: Set<SessionCapability>
        private var capabilities = SessionCapabilities.viewer(hostAdvertised: false)
        private var mirror = SessionPermissionMirror()
        public private(set) var receivedHello = false

        public init(session: UUID, extensions: Set<SessionCapability> = []) {
            self.session = session
            self.local = extensions.union([.sessionPermissions])
        }

        public var negotiated: Set<SessionCapability> { capabilities.negotiated }
        public var collaborationAccess: CollaborationAccess { .init(capabilities) }
        public var snapshot: SessionPermissionSnapshot? { mirror.snapshot }

        public var permissions: SessionPermission { mirror.snapshot?.permissions ?? [] }

        public mutating func acceptHello(_ message: Message) throws -> (Hello, Message) {
            guard !receivedHello else { throw DeskError.invalid("重复的临时协助握手") }
            let hello = try Wire.readJSON(Hello.self, message.payload)
            try hello.validate()
            capabilities = .viewer(hostAdvertised: hello.capabilityNegotiationV1 == true, local: local)
            guard let offer = capabilities.initialOffer() else { throw DeskError.invalid("求助端不支持临时协助授权") }
            receivedHello = true
            return (hello, offer)
        }

        public mutating func acceptCapabilities(_ message: Message) throws {
            try capabilities.receive(message.payload)
        }

        public mutating func acceptPermissions(_ message: Message) throws {
            try mirror.receive(message, using: capabilities)
            guard let snapshot = mirror.snapshot, snapshot.sessionID == session,
                  snapshot.permissions.contains(.view) else { throw DeskError.invalid("临时协助观看权限已结束") }
        }
    }

    public static func transportKey(session: UUID, password: String) throws -> PairingKey {
        let encoded = password.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        guard let secret = Data(base64Encoded: encoded + "="), secret.count == 32 else {
            throw DeskError.invalid("临时协助连接凭据无效")
        }
        var identifier = session.uuid
        var context = Data("QuietDesk temporary assistance v1\0".utf8)
        withUnsafeBytes(of: &identifier) { context.append(contentsOf: $0) }
        let digest = HMAC<SHA256>.authenticationCode(for: context, using: SymmetricKey(data: secret))
        return PairingKey(data: Data(digest))
    }

    public static func newInvitation(through bridge: any AccountKernelBridge) async throws -> Request {
        try await bridge.call("assist.invitation.new", params: Empty())
    }

    public static func request(_ request: Request, through bridge: any AccountKernelBridge) async throws -> Status {
        do {
            return try await bridge.call("assist.device.request", params: request)
        } catch let error as AccountKernelError where error.code == "not_found" {
            throw DeskError.invalid("协助码已失效或已被领取，请获取新码")
        }
    }

    private struct Empty: Encodable {}
}
