import Foundation

public struct AccountIDConnectState: Codable, Equatable, Sendable {
    public enum Permission: String, Codable, CaseIterable, Sendable { case all, confirm, accountOnly, none }
    public enum Verify: String, Codable, CaseIterable, Sendable { case temp, fixed, both }
    public enum CodeStyle: String, Codable, CaseIterable, Sendable { case digits6, alnum6, alnum8 }
    public enum Rotate: String, Codable, CaseIterable, Sendable {
        case manual, afterSession, hourly, twelveHours = "12h", daily
    }

    public let available: Bool
    public let reason: String
    public let permission: Permission
    public let verify: Verify
    public let codeStyle: CodeStyle
    public let rotate: Rotate
    public let code: String
    public let codeIssuedAt: Int64
    public let hasPassword: Bool
    public let lockedUntil: Int64
    public let lockAfterSession: Bool
    public let listMode: AccountIDListMode?
    public let recentVisitors: [AccountIDVisit]?
    public let restrictions: [AccountIDRestriction]?
    public let minFixedPassword: Int?
    public let allowsFixedPassword: Bool?

    public func restriction(_ field: AccountIDRestriction.Field, _ value: String) -> AccountIDRestriction? {
        restrictions?.first { $0.field == field && $0.value == value }
    }
}

public struct AccountIDConnectPatch: Encodable, Sendable {
    public var permission: AccountIDConnectState.Permission?
    public var verify: AccountIDConnectState.Verify?
    public var codeStyle: AccountIDConnectState.CodeStyle?
    public var rotate: AccountIDConnectState.Rotate?
    public var lockAfterSession: Bool?

    public init(permission: AccountIDConnectState.Permission? = nil, verify: AccountIDConnectState.Verify? = nil,
                codeStyle: AccountIDConnectState.CodeStyle? = nil, rotate: AccountIDConnectState.Rotate? = nil,
                lockAfterSession: Bool? = nil) {
        self.permission = permission
        self.verify = verify
        self.codeStyle = codeStyle
        self.rotate = rotate
        self.lockAfterSession = lockAfterSession
    }
}

public struct AccountRelayRoute: Codable, Hashable, Sendable {
    public let node: String
    public let endpoint: String
    public let certSHA256: String?
    public let deviceID: UUID

    fileprivate func matches(_ candidate: Self) -> Bool {
        node == candidate.node && endpoint == candidate.endpoint && deviceID == candidate.deviceID
            && certSHA256?.lowercased() == candidate.certSHA256?.lowercased()
    }
}

public enum AccountIDConnection {
    public struct RelayNode: Decodable, Identifiable, Hashable, Sendable {
        private enum CodingKeys: String, CodingKey { case node = "id", name, region, exchange, billing, available, favorite, preferredRegion }
        public let billing: String?
        public let available: String?
        public let favorite: Bool?
        public let preferredRegion: Bool?
        public let node: String
        public let name: String
        public let region: String?
        public let exchange: Bool?
        public var id: String { exchange == true ? "exchange/" + node : node }
        public var automaticFallback: Bool {
            exchange == true ? (billing == "owned" || billing == "platform") : billing != "mutual"
        }
        public var title: String {
            let label = name.isEmpty ? QuietDeskText.text("中继") : name
            var values = [favorite == true ? "★ " + label : label]
            if let region, !region.isEmpty { values.append(region) }
            if preferredRegion == true { values.append(QuietDeskText.text("优先地区")) }
            switch billing {
            case "owned": values += [QuietDeskText.text("自有中继"), QuietDeskText.text("免费")]
            case "platform": values.append(QuietDeskText.text("平台日配额"))
            case "mutual":
                values.append(QuietDeskText.text("互助流量 1∶1"))
                if let available, let bytes = Int64(available), bytes >= 0 {
                    values.append(QuietDeskText.format("可用 %@", SessionLinkSummary.volume(bytes)))
                }
            default:
                if exchange != true, name != node { values.append(node) }
            }
            return values.joined(separator: " · ")
        }
    }

    private struct NodeRequest: Encodable {
        var uuid: String?
        var session: String?
        var node: String?
        var exchange: Bool?
    }

    public static func relayNodes(for uuid: UUID, session: String? = nil, through bridge: any AccountKernelBridge) async throws -> [RelayNode] {
        struct List: Decodable { let nodes: [RelayNode] }
        let response: List = try await bridge.call("relay.nodes", params: NodeRequest(uuid: uuid.uuidString.lowercased(), session: session, exchange: OutboundProxyRouting.required(.relay) ? nil : true))
        guard Set(response.nodes.map(\.id)).count == response.nodes.count else { throw invalidRoute }
        return response.nodes
    }

    public static func switchRelay(for uuid: UUID, node: String, session: String? = nil, through bridge: any AccountKernelBridge) async throws -> AccountRoutePlan {
        let shared = node.hasPrefix("exchange/")
        if shared && OutboundProxyRouting.required(.relay) { throw invalidRoute }
        let actual = shared ? String(node.dropFirst("exchange/".count)) : node
        let request = NodeRequest(uuid: uuid.uuidString.lowercased(), session: session, node: actual, exchange: shared ? true : nil)
        let plan: AccountRoutePlan = try await bridge.call("relay.switch", params: request)
        guard plan.mode == (session == nil ? .account : .code), plan.target.uuid == uuid, plan.session == session,
              plan.nextStage == nil,
              plan.routes.count == 1, let route = plan.routes.first, route.kind == .relay,
              route.relay?.deviceID == uuid, route.relay?.node == actual, route.selectedNode == actual,
              shared == (route.exchange != nil || route.owned != nil),
              route.exchange == nil || route.exchange?.session == session else { throw invalidRoute }
        return plan
    }

    private struct OwnedRegistration: Encodable {
        let ref: AccountOwnedRelayRef
        let relayEpoch: UInt64
        let online: Bool?
    }

    public static func ownedHostTicket(_ ref: AccountOwnedRelayRef, epoch: UInt64,
                                       through bridge: any AccountKernelBridge) async throws -> HostTicket {
        let ticket: HostTicket = try await bridge.call("relay.ownedHostTicket",
            params: OwnedRegistration(ref: ref, relayEpoch: epoch, online: nil))
        guard ticket.route.node == ref.node, ticket.route.certSHA256 != nil else { throw invalidRoute }
        return ticket
    }

    public static func ownedHostStatus(_ ref: AccountOwnedRelayRef, epoch: UInt64, online: Bool,
                                       through bridge: any AccountKernelBridge) async throws {
        let _: OK = try await bridge.call("relay.ownedHostStatus",
            params: OwnedRegistration(ref: ref, relayEpoch: epoch, online: online))
    }

    public static func extraHostTicket(node: String, through bridge: any AccountKernelBridge) async throws -> HostTicket {
        let ticket: HostTicket = try await bridge.call("relay.extraHostTicket", params: NodeRequest(node: node))
        guard ticket.route.node == node else { throw invalidRoute }
        return ticket
    }

    public enum Role: String, Encodable, Sendable { case viewer, host }
    public enum Route: String, Encodable, Sendable { case relay }
    public enum Result: String, Encodable, Sendable {
        case ok, badSecret = "bad_secret", denied, locked, failed, timeout
    }

    public struct HostTicket: Decodable, Sendable {
        public let route: AccountRelayRoute
        public let ownerKey: Data
        fileprivate struct Candidate: Decodable, Sendable { let node: String, endpoint: String }
        fileprivate let alternative: Candidate?

        private enum CodingKeys: String, CodingKey { case ownerKey, alternative }

        public init(from decoder: any Decoder) throws {
            route = try AccountRelayRoute(from: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            ownerKey = try fields.decode(Data.self, forKey: .ownerKey)
            alternative = try fields.decodeIfPresent(Candidate.self, forKey: .alternative)
            guard ownerKey.count == 32 else { throw invalidRoute }
        }
    }

    public static func parseAddress(_ input: String) throws -> AccountAddress {
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let address = AccountAddress.hasPrefix(text) ? text : AccountAddress.prefix + text
        guard let parsed = try AccountAddress.parsed(address) else { throw invalidRoute }
        return parsed
    }

    public static func routes(for address: AccountAddress, through bridge: any AccountKernelBridge,
                              staged: Bool = false, publicDirect: Bool = false, exchange: Bool = false) async throws -> AccountRoutePlan {
        // Capture the offer even if the caller cancels, so its grants can be released.
        let opening = Task.detached {
            try await bridge.call("account.routes", params: Target(nid: address.nid, stage: staged ? .preferred : nil,
                                                                  publicDirect: publicDirect ? true : nil,
                                                              exchange: exchange && !OutboundProxyRouting.required(.relay) ? true : nil), as: AccountRoutePlan.self)
        }
        let plan = try await opening.value
        if Task.isCancelled || plan.target.nid != address.nid {
            if let session = plan.session { try? await end(session, result: .failed, through: bridge) }
            try Task.checkCancellation()
            throw invalidRoute
        }
        return plan
    }

    public static func routes(for uuid: UUID, through bridge: any AccountKernelBridge,
                              stage: AccountRoutePlan.Stage? = nil, publicDirect: Bool = false, exchange: Bool = false,
                              tool: AccountTrafficIntent? = nil) async throws -> AccountRoutePlan {
        try await bridge.call("account.routes", params: Target(uuid: uuid.uuidString.lowercased(), stage: stage,
                                                              publicDirect: publicDirect ? true : nil,
                                                              exchange: exchange && !OutboundProxyRouting.required(.relay) ? true : nil, tool: tool))
    }

    public static func begin(_ session: String, role: Role, route: Route, through bridge: any AccountKernelBridge) async throws {
        let _: OK = try await bridge.call("session.begin", params: Begin(session: session, role: role, route: route))
    }

    public static func end(_ session: String, result: Result, seconds: Int64 = 0, through bridge: any AccountKernelBridge) async throws {
        let _: OK = try await bridge.call("session.end", params: End(session: session, result: result, seconds: seconds))
    }

    public static func claimTrusted(uuid: UUID, accountID: UUID, through bridge: any AccountKernelBridge) async throws -> String {
        let claim: Session = try await bridge.call("session.claimTrusted", params: Claim(
            uuid: uuid.uuidString.lowercased(), accountID: accountID.uuidString.lowercased()))
        return claim.session
    }

    public static func set(_ patch: AccountIDConnectPatch, through bridge: any AccountKernelBridge) async throws -> AccountIDConnectState {
        try await bridge.call("idconnect.set", params: patch)
    }

    public static func savePassword(_ password: String, through bridge: any AccountKernelBridge) async throws {
        let _: OK = try await bridge.call("idconnect.setPassword", params: Password(password: password))
    }

    public static func refreshCode(through bridge: any AccountKernelBridge) async throws -> String {
        let reply: Code = try await bridge.call("idconnect.refreshCode", params: Empty())
        return reply.code
    }

    public static func hostTicket(through bridge: any AccountKernelBridge) async throws -> HostTicket {
        let primary: HostTicket = try await bridge.call("relay.hostTicket", params: Empty())
        guard let candidate = primary.alternative, !OutboundProxyRouting.required(.relay),
              let first = try? RelayEndpoint(address: primary.route.endpoint),
              let second = try? RelayEndpoint(address: candidate.endpoint), first != second else { return primary }
        // No credentials on the probes. Keep the server's choice on small or inconsistent gains.
        let samples = await RelayNodeProbe.measure([first, second], attempts: 2, timeout: 0.2)
        try Task.checkCancellation()
        guard let baseline = samples[first], let other = samples[second],
              RelayNodeProbe.prefersAlternative(to: baseline, alternative: other) else { return primary }
        struct Choice: Encodable { let current, preferred: String }
        do {
            let choice = Choice(current: primary.route.node, preferred: candidate.node)
            let selected: HostTicket = try await bridge.call("relay.preferHost", params: choice)
            guard selected.route.node == candidate.node, selected.route.endpoint == candidate.endpoint,
                  selected.route.deviceID == primary.route.deviceID, selected.ownerKey == primary.ownerKey else { throw invalidRoute }
            return selected
        } catch let error as AccountKernelError where error.code == "not_found" || error.code == "network" {
            try Task.checkCancellation()
            return primary
        }
    }

    public static func hostRegistration(for ticket: HostTicket, localPort: UInt16, through bridge: any AccountKernelBridge,
                                        peerAssist: RelayPeerAssistMode = .off, additional: Bool = false,
                                        owned: AccountOwnedRelayRef? = nil, relayEpoch: UInt64 = 0) throws -> RelayHostRegistration {
        let route = ticket.route
        return try RelayHostRegistration(endpoint: RelayEndpoint(address: route.endpoint),
            credential: .ticket {
                let reply: RelayTicket
                if let owned {
                    reply = try await bridge.call("relay.ownedHostTicket",
                        params: OwnedRegistration(ref: owned, relayEpoch: relayEpoch, online: nil))
                } else if additional {
                    reply = try await bridge.call("relay.extraHostTicket", params: NodeRequest(node: route.node))
                } else {
                    reply = try await bridge.call("relay.hostTicket", params: Empty())
                }
                guard route.matches(reply.route), reply.ownerKey == ticket.ownerKey else { throw invalidRoute }
                return reply.ticket
            }, deviceID: route.deviceID, ownerKey: ticket.ownerKey, localPort: localPort,
            leafPin: RelayLeafPin(sha256: route.certSHA256), peerAssist: peerAssist)
    }

    public static func hostStatus(node: String, online: Bool, through bridge: any AccountKernelBridge,
                                  switchable: Bool = false, additional: Bool = false, relayEpoch: UInt64? = nil,
                                  exchange: Bool = false, idSwitch: Bool = false) async throws {
        let _: OK = try await bridge.call(additional ? "relay.extraHostStatus" : "relay.hostStatus",
                                           params: Registration(node: node, online: online, switchable: switchable ? true : nil, relayEpoch: relayEpoch,
                                                                exchange: exchange && !OutboundProxyRouting.required(.relay) ? true : nil,
                                                                idSwitch: idSwitch && online && switchable && !additional ? true : nil))
    }

    public static func openRelay(_ route: AccountRoutePlan.Route, session: String?, through bridge: any AccountKernelBridge,
                                 peerAssist: RelayPeerAssistMode = .off, traffic: AccountTrafficGrant? = nil) async throws -> (bridge: RelayViewerBridge, port: UInt16) {
        guard (route.traffic == nil) == (traffic == nil), route.kind == .relay, route.exchange == nil, let entry = route.relay else { throw invalidRoute }
        if let node = route.selectedNode, node != entry.node { throw invalidRoute }
        let credentials = TicketTarget(uuid: session == nil ? entry.deviceID.uuidString.lowercased() : nil,
                                       session: session, node: route.selectedNode, owned: route.owned, traffic: traffic)
        // Older account servers omit the node hint on same-account tickets.
        // The bridge can still discover UDP from authenticated node metadata.
        // ID offers carry their own permission and retain the TCP-only legacy default.
        let allowDatagramProbe = route.udp ?? (session == nil)
        let relay = try RelayViewerBridge(endpoint: RelayEndpoint(address: entry.endpoint),
            credential: .viewerTicket { operation in
                var params = credentials
                if let attempt = route.relayAttempt, [.info, .mux, .connect].contains(operation) {
                    params.relayAttempt = attempt
                    params.purpose = operation.rawValue
                }
                let reply: RelayTicket = try await bridge.call("relay.viewerTicket", params: params)
                guard entry.matches(reply.route) else { throw invalidRoute }
                return reply.ticket
            }, deviceID: entry.deviceID, udpEnabled: allowDatagramProbe,
            leafPin: RelayLeafPin(sha256: entry.certSHA256), peerAssist: peerAssist, muxHint: route.muxHint)
        do {
            let port: UInt16 = try await CallbackOperation.run { finish in
                relay.onReady = { finish(.success($0)) }
                relay.onClose = { finish(.failure($0)) }
                relay.start()
            }
            try Task.checkCancellation()
            return (relay, port)
        } catch {
            relay.stop()
            throw error
        }
    }

    public static func message(for rejection: AccountExchangeRejection) -> String {
        switch rejection.reason {
        case "bad_secret": "验证码不正确，请向对方确认后重试。"
        case "locked":
            if let delay = rejection.retryAfter, delay > 0 {
                "对方因多次验证失败已暂时锁定，请在 \(1 + (delay - 1) / 60) 分钟后重试。"
            } else {
                "对方已暂时锁定，稍后再试。"
            }
        case "denied": "对方拒绝了连接。"
        case "no_session": "连接已过期，请重新发起。"
        case "not_allowed": "对方未允许此类连接。"
        case "unsupported": "对端版本过低。"
        case "untrusted": "本机登录状态异常，请重新登录。"
        default: rejection.message ?? "对方暂时无法处理。"
        }
    }

    private static var invalidRoute: AccountKernelError {
        AccountKernelError(code: "no_route", message: "账号服务返回的线路不可用")
    }

    private struct Empty: Encodable {}
    private struct OK: Decodable { let ok: Bool }
    private struct Target: Encodable {
        var uuid: String?
        var nid: Int?
        var stage: AccountRoutePlan.Stage?
        var publicDirect: Bool?
        var exchange: Bool?
        var tool: AccountTrafficIntent?
        let ticketRelay = true
    }
    private struct TicketTarget: Encodable {
        let uuid: String?
        let session: String?
        var node: String?
        var owned: AccountRoutePlan.OwnedRelay?
        var traffic: AccountTrafficGrant?
        var relayAttempt: String?
        var purpose: String?
    }
    private struct Begin: Encodable { let session: String; let role: Role; let route: Route }
    private struct End: Encodable { let session: String; let result: Result; let seconds: Int64 }
    private struct Claim: Encodable { let uuid: String; let accountID: String }
    private struct Session: Decodable { let session: String }
    private struct Password: Encodable { let password: String }
    private struct Code: Decodable { let code: String }
    private struct Registration: Encodable { let node: String; let online: Bool; let switchable: Bool?; let relayEpoch: UInt64?; let exchange: Bool?; let idSwitch: Bool? }
    private struct RelayTicket: Decodable {
        let route: AccountRelayRoute
        let ticket: String
        let ownerKey: Data?

        private enum CodingKeys: String, CodingKey { case ticket, exp, ownerKey }

        init(from decoder: any Decoder) throws {
            route = try AccountRelayRoute(from: decoder)
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            ticket = try fields.decode(String.self, forKey: .ticket)
            ownerKey = try fields.decodeIfPresent(Data.self, forKey: .ownerKey)
            guard !ticket.isEmpty, try fields.decode(Int64.self, forKey: .exp) > 0 else { throw invalidRoute }
        }
    }
}
