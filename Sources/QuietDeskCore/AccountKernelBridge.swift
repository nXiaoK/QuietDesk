import Foundation
import Network

/// Sends one complete kernel JSON request and receives the response with the same identifier.
public protocol AccountKernelBridge: Sendable {
    func request(_ json: Data) async throws -> Data
}

public struct AccountKernelError: Codable, Equatable, LocalizedError, Sendable {
    public let code: String
    public let message: String

    public init(code: String, message: String) {
        self.code = code
        self.message = message
    }

    public var errorDescription: String? { message }
}

extension AccountKernelBridge {
    public func call<Parameters: Encodable, Response: Decodable>(
        _ operation: String, params: Parameters, as responseType: Response.Type = Response.self
    ) async throws -> Response {
        let id = AccountRequestIDs.shared.next()
        let request = AccountKernelRequest(id: id, op: operation, params: params)
        let json = try await self.request(JSONEncoder().encode(request))
        let response = try JSONDecoder().decode(AccountKernelResponse<Response>.self, from: json)
        guard response.id == id else { throw DeskError.invalid("账号内核响应编号不匹配") }
        if let error = response.error, response.result == nil { throw error }
        guard let result = response.result, response.error == nil else {
            throw DeskError.invalid("账号内核响应无效")
        }
        return result
    }
}

private struct AccountKernelRequest<Parameters: Encodable>: Encodable {
    let id: UInt64
    let op: String
    let params: Parameters
}

private struct AccountKernelResponse<Response: Decodable>: Decodable {
    let id: UInt64
    let result: Response?
    let error: AccountKernelError?
}

private final class AccountRequestIDs: @unchecked Sendable {
    static let shared = AccountRequestIDs()
    private let lock = NSLock()
    private var value: UInt64 = 0

    func next() -> UInt64 {
        lock.withLock {
            value = value % UInt64(Int64.max) + 1
            return value
        }
    }
}

public enum AccountExchangeMode: String, Codable, Sendable {
    case account, code
}

public struct AccountDeviceIdentity: Codable, Equatable, Sendable {
    public let uuid: UUID
    public let nid: Int
    public let name: String
    public let platform: String

    public init(uuid: UUID, nid: Int, name: String, platform: String) {
        self.uuid = uuid
        self.nid = nid
        self.name = name
        self.platform = platform
    }
}

public struct AccountRouteTarget: Codable, Equatable, Sendable {
    public let uuid: UUID?
    public let nid: Int
    public let name: String
    public let platform: String

    public var identity: AccountDeviceIdentity? {
        uuid.map { AccountDeviceIdentity(uuid: $0, nid: nid, name: name, platform: platform) }
    }

    private enum CodingKeys: String, CodingKey { case uuid, nid, name, platform }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if let value = try fields.decodeIfPresent(String.self, forKey: .uuid), !value.isEmpty {
            guard let id = UUID(uuidString: value) else { throw DeskError.invalid("账号线路目标无效") }
            uuid = id
        } else {
            uuid = nil
        }
        nid = try fields.decode(Int.self, forKey: .nid)
        name = try fields.decode(String.self, forKey: .name)
        platform = try fields.decode(String.self, forKey: .platform)
    }
}

public enum AccountConnectionPath: Sendable, Equatable {
    /// `direct` is a LAN or public port reached without help; `p2p` is a path opened by hole punching.
    case direct, relay, p2p

    public var title: String {
        switch self {
        case .direct: return QuietDeskText.text("直连")
        case .relay: return QuietDeskText.text("中转")
        case .p2p: return "P2P"
        }
    }

    public func summary(video: AccountConnectionPath?) -> String {
        guard let video, video != self else { return title }
        return QuietDeskText.format("控制：%@ · 视频：%@", title, video.title)
    }
}

public struct AccountPublicDirectEndpoint: Encodable, Equatable, Sendable {
    public let ip: String
    public let port: UInt16

    public enum Draft: Equatable, Sendable {
        case missingIP, invalidIP, missingPort, invalidPort, valid(AccountPublicDirectEndpoint)

        public init(ip: String, port: String) {
            let address = ip.trimmingCharacters(in: .whitespacesAndNewlines)
            let port = port.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !address.isEmpty else { self = .missingIP; return }
            guard AccountPublicDirectEndpoint(ip: address, port: 1) != nil else { self = .invalidIP; return }
            guard !port.isEmpty else { self = .missingPort; return }
            guard port.utf8.allSatisfy({ (48...57).contains($0) }), let number = UInt16(port),
                  let endpoint = AccountPublicDirectEndpoint(ip: address, port: number) else { self = .invalidPort; return }
            self = .valid(endpoint)
        }
    }

    /// A concrete resolved dial target for a public direct endpoint.
    public struct ResolvedTarget: Equatable, Hashable, Sendable {
        public let host: String
        public let port: UInt16
        public let isFakeIP: Bool

        public init(host: String, port: UInt16, isFakeIP: Bool = false) {
            self.host = host
            self.port = port
            self.isFakeIP = isFakeIP
        }
    }

    public static let maximumResolvedTargets = 4

    /// Filters, validates, and interleaves candidate addresses returned by DNS for a public direct endpoint.
    /// Genuine public IPv4/IPv6 addresses (including NAT64 64:ff9b::/96 wrapping a public IPv4) are preferred
    /// and interleaved IPv4-first so dual-stack domains fall back cleanly across address families.
    /// RFC 2544 Fake-IP addresses (198.18.0.0/15, used by local TUN proxies such as Clash/Surge) are accepted
    /// only as a fallback for validated public domains when no genuine public address was returned.
    public static func selectResolvedTargets(from rawAddresses: [String], port: UInt16, allowFakeIP: Bool) -> [ResolvedTarget] {
        guard port > 0 else { return [] }
        var ipv4: [ResolvedTarget] = []
        var ipv6: [ResolvedTarget] = []
        var fakeIPv4: [ResolvedTarget] = []
        var seen: Set<String> = []
        for raw in rawAddresses {
            if let address = AccountPublicDirectEndpoint(ip: raw, port: port), Self.domain(address.ip) == nil {
                guard seen.insert(address.ip).inserted else { continue }
                if address.ip.contains(":") {
                    ipv6.append(ResolvedTarget(host: address.ip, port: port))
                } else {
                    ipv4.append(ResolvedTarget(host: address.ip, port: port))
                }
            } else if let nat64 = Self.nat64PublicIPv6(raw, port: port) {
                guard seen.insert(nat64).inserted else { continue }
                ipv6.append(ResolvedTarget(host: nat64, port: port))
            } else if allowFakeIP, let fake = Self.fakeIPv4(raw) {
                guard seen.insert(fake).inserted else { continue }
                fakeIPv4.append(ResolvedTarget(host: fake, port: port, isFakeIP: true))
            }
        }
        if !ipv4.isEmpty || !ipv6.isEmpty {
            var ordered: [ResolvedTarget] = []
            let count = max(ipv4.count, ipv6.count)
            for index in 0..<count {
                if index < ipv4.count { ordered.append(ipv4[index]) }
                if index < ipv6.count { ordered.append(ipv6[index]) }
                if ordered.count >= Self.maximumResolvedTargets { break }
            }
            return Array(ordered.prefix(Self.maximumResolvedTargets))
        }
        return Array(fakeIPv4.prefix(2))
    }

    private static func fakeIPv4(_ raw: String) -> String? {
        guard !raw.contains("%"), let address = IPv4Address(raw) else { return nil }
        let bytes = Array(address.rawValue)
        guard bytes[0] == 198, bytes[1] == 18 || bytes[1] == 19 else { return nil }
        return address.debugDescription
    }

    /// Accepts RFC 6052 Well-Known Prefix `64:ff9b::/96` synthesized by DNS64/NAT64 networks only when
    /// the embedded IPv4 address in the low 32 bits is itself a valid public IPv4 address.
    private static func nat64PublicIPv6(_ raw: String, port: UInt16) -> String? {
        guard !raw.contains("%"), let address = IPv6Address(raw) else { return nil }
        let bytes = Array(address.rawValue)
        guard bytes.count == 16,
              bytes[0] == 0x00, bytes[1] == 0x64, bytes[2] == 0xff, bytes[3] == 0x9b,
              bytes[4] == 0, bytes[5] == 0, bytes[6] == 0, bytes[7] == 0,
              bytes[8] == 0, bytes[9] == 0, bytes[10] == 0, bytes[11] == 0,
              let embedded = IPv4Address(Data(bytes[12..<16])),
              AccountPublicDirectEndpoint(ip: embedded.debugDescription, port: port) != nil else { return nil }
        return address.debugDescription
    }

    /// Resolves all dialable targets for this public direct endpoint within `timeout`.
    /// Literals return immediately without DNS; domains return interleaved public IPv4/IPv6 targets
    /// (or local TUN Fake-IP targets if no public IP was returned).
    public func resolvedTargets(timeout: Duration = .seconds(3)) async -> [ResolvedTarget] {
        guard let domain = Self.domain(ip) else {
            return [ResolvedTarget(host: ip, port: port, isFakeIP: false)]
        }
        let port = port
        let allowFakeIP = !domain.hasSuffix(".invalid")
        let rawAddresses = await Self.lookupHostAddresses(domain, timeout: timeout)
        return Self.selectResolvedTargets(from: rawAddresses, port: port, allowFakeIP: allowFakeIP)
    }

    private static func lookupHostAddresses(_ name: String, timeout: Duration) async -> [String] {
        final class OnceBox: @unchecked Sendable {
            private let lock = NSLock()
            private var continuation: CheckedContinuation<[String], Never>?
            private var finished = false
            private var pending: [String]?

            func attach(_ continuation: CheckedContinuation<[String], Never>) {
                lock.lock()
                if let pending {
                    self.pending = nil
                    lock.unlock()
                    continuation.resume(returning: pending)
                } else {
                    self.continuation = continuation
                    lock.unlock()
                }
            }

            func finish(_ addresses: [String]) {
                lock.lock()
                guard !finished else { lock.unlock(); return }
                finished = true
                let continuation = self.continuation
                self.continuation = nil
                if continuation == nil { self.pending = addresses }
                lock.unlock()
                continuation?.resume(returning: addresses)
            }
        }
        let box = OnceBox()
        let timer = Task {
            try? await Task.sleep(for: timeout)
            box.finish([])
        }
        Task.detached(priority: .userInitiated) {
            var hints = addrinfo()
            hints.ai_socktype = SOCK_STREAM
            var list: UnsafeMutablePointer<addrinfo>?
            guard getaddrinfo(name, nil, &hints, &list) == 0 else {
                box.finish([])
                return
            }
            defer { freeaddrinfo(list) }
            var results: [String] = []
            var entry = list
            while let info = entry {
                var text = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(info.pointee.ai_addr, info.pointee.ai_addrlen, &text, socklen_t(text.count), nil, 0, NI_NUMERICHOST) == 0 {
                    results.append(String(cString: text))
                }
                entry = info.pointee.ai_next
            }
            box.finish(results)
        }
        let addresses = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                box.attach(continuation)
            }
        } onCancel: {
            box.finish([])
        }
        timer.cancel()
        return addresses
    }

    /// The endpoint to dial: a literal as is, a name as the first public address it resolves to.
    /// A name that resolves only to private or reserved addresses is refused, as a literal would be.
    public func resolved() async -> AccountPublicDirectEndpoint? {
        guard Self.domain(ip) != nil else { return self }
        for target in await resolvedTargets() where !target.isFakeIP {
            if let address = AccountPublicDirectEndpoint(ip: target.host, port: target.port), Self.domain(address.ip) == nil {
                return address
            }
        }
        return nil
    }

    /// A fully qualified ASCII name, resolved by the viewer when it connects; names that only resolve locally are refused.
    static func domain(_ raw: String) -> String? {
        let host = raw.lowercased()
        let labels = host.split(separator: ".", omittingEmptySubsequences: false)
        guard (4...253).contains(host.utf8.count), labels.count >= 2, let last = labels.last,
              !["local", "localhost", "internal", "lan", "home"].contains(String(last)),
              !last.utf8.allSatisfy({ (48...57).contains($0) }),
              labels.allSatisfy({ label in
                  (1...63).contains(label.utf8.count) && label.utf8.first != 45 && label.utf8.last != 45
                      && label.utf8.allSatisfy { (97...122).contains($0) || (48...57).contains($0) || $0 == 45 }
              }) else { return nil }
        return host
    }

    public init?(ip: String, port: UInt16) {
        guard port > 0, !ip.contains("%") else { return nil }
        if let address = IPv4Address(ip) {
            let bytes = Array(address.rawValue)
            let (a, b, c) = (bytes[0], bytes[1], bytes[2])
            guard a != 0, a != 10, a != 127, a < 224,
                  !(a == 100 && (64...127).contains(b)),
                  !(a == 169 && b == 254), !(a == 172 && (16...31).contains(b)),
                  !(a == 192 && (b == 168 || (b == 0 && [0, 2].contains(c)) || (b == 88 && c == 99))),
                  !(a == 198 && (b == 18 || b == 19 || (b == 51 && c == 100))),
                  !(a == 203 && b == 0 && c == 113) else { return nil }
            self.ip = address.debugDescription
        } else if let address = IPv6Address(ip) {
            let bytes = Array(address.rawValue)
            guard bytes[0] & 0xe0 == 0x20,
                  !(bytes[0] == 0x20 && (bytes[1] == 0x02 ||
                    (bytes[1] == 0x01 && (bytes[2] < 2 || (bytes[2] == 0x0d && bytes[3] == 0xb8))))),
                  !(bytes[0] == 0x3f && bytes[1] == 0xff && bytes[2] < 0x10) else { return nil }
            self.ip = address.debugDescription
        } else if let name = Self.domain(ip) {
            self.ip = name
        } else { return nil }
        self.port = port
    }
}

public struct AccountRoutePlan: Codable, Equatable, Sendable {
    public struct OwnedRelay: Codable, Hashable, Sendable {
        public let generation: Int64
        public let boot: String
    }
    public enum Stage: String, Codable, Sendable { case preferred, relay, platform, exchange }

    public let mode: AccountExchangeMode
    public let session: String?
    public let target: AccountRouteTarget
    public let routes: [Route]
    public let nextStage: Stage?
    public let idSwitch: Bool?

    public struct Route: Codable, Hashable, Sendable {
        public enum Kind: String, Codable, Sendable { case lan, publicDirect, relay }
        public let kind: Kind
        public let host: String?
        public let port: UInt16
        public let relay: AccountRelayRoute?
        public let traffic: AccountTrafficQuote?
        public let owned: OwnedRelay?
        public let exchange: AccountExchangeHint?
        // Ephemeral kernel handle. Never encode it into a saved plan.
        let relayAttempt: String?
        let selectedNode: String?
        let muxHint: Bool
        public let udp: Bool?

        public var usesDirectSocket: Bool { kind == .lan || kind == .publicDirect }

        public var relayChoiceID: String? {
            guard let node = relay?.node else { return nil }
            return exchange == nil && owned == nil ? node : "exchange/" + node
        }

        /// Describes a dial-back link locally. The account service never sends or receives it; sessions over
        /// it are public direct connections that the host opened towards this endpoint.
        public static func reverseDirect(host: String, port: UInt16) -> Route {
            Route(kind: .publicDirect, host: host, port: port)
        }

        private init(kind: Kind, host: String, port: UInt16) {
            self.kind = kind; self.host = host; self.port = port
            relay = nil; traffic = nil; owned = nil; exchange = nil; relayAttempt = nil; selectedNode = nil; muxHint = false; udp = nil
        }

        // Per-attempt authorization and hints do not change the reconnect destination.
        public static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.kind == rhs.kind && lhs.host == rhs.host &&
                lhs.port == rhs.port && lhs.relay == rhs.relay && lhs.owned == rhs.owned && lhs.udp == rhs.udp && lhs.exchange?.platform == rhs.exchange?.platform
        }

        public func hash(into hasher: inout Hasher) {
            hasher.combine(kind); hasher.combine(host)
            hasher.combine(port); hasher.combine(relay); hasher.combine(owned); hasher.combine(udp); hasher.combine(exchange?.platform)
        }

        private enum CodingKeys: String, CodingKey { case kind, host, port, udp, relayAttempt, mux1, selectedNode, exchange, owned, traffic }

        public init(from decoder: any Decoder) throws {
            let fields = try decoder.container(keyedBy: CodingKeys.self)
            kind = try fields.decode(Kind.self, forKey: .kind)
            host = try fields.decodeIfPresent(String.self, forKey: .host)
            udp = try fields.decodeIfPresent(Bool.self, forKey: .udp)
            relayAttempt = try fields.decodeIfPresent(String.self, forKey: .relayAttempt)
            selectedNode = try fields.decodeIfPresent(String.self, forKey: .selectedNode)
            muxHint = try fields.decodeIfPresent(Bool.self, forKey: .mux1) == true
            exchange = try fields.decodeIfPresent(AccountExchangeHint.self, forKey: .exchange)
            traffic = try fields.decodeIfPresent(AccountTrafficQuote.self, forKey: .traffic)
            owned = try fields.decodeIfPresent(OwnedRelay.self, forKey: .owned)
            if let owned {
                guard kind == .relay, selectedNode != nil, exchange == nil, owned.generation > 0, owned.boot.utf8.count == 22 else {
                    throw DeskError.invalid(QuietDeskText.text("自有节点线路计划无效"))
                }
            }
            guard exchange == nil || (kind == .relay && exchange?.valid == true && relayAttempt != nil) else {
                throw DeskError.invalid(QuietDeskText.text("共享线路计划无效"))
            }
            if kind == .relay {
                port = 0
                relay = try AccountRelayRoute(from: decoder)
            } else {
                port = try fields.decode(UInt16.self, forKey: .port)
                relay = nil
            }
        }

        public func encode(to encoder: any Encoder) throws {
            var fields = encoder.container(keyedBy: CodingKeys.self)
            try fields.encode(kind, forKey: .kind)
            try fields.encodeIfPresent(host, forKey: .host)
            try fields.encodeIfPresent(udp, forKey: .udp)
            if let relay { try relay.encode(to: encoder) }
            else { try fields.encode(port, forKey: .port) }
        }
    }
}

public struct AccountSessionCredential: Codable, Equatable, Sendable {
    public let id: UUID
    public let key: Data
    public let scope: ConnectionCredentialScope
    public let exp: Int64
    public let persistent: Bool

    public var pairingKey: PairingKey {
        PairingKey(data: key, approvedConnectionID: id, scope: scope)
    }

    public init(id: UUID, key: Data, scope: ConnectionCredentialScope, exp: Int64, persistent: Bool) throws {
        guard id != UUID(uuid: (0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0)), key.count == 32,
              exp > 0 || (exp == 0 && persistent) else {
            throw DeskError.invalid("账号会话凭据无效")
        }
        self.id = id
        self.key = key
        self.scope = scope
        self.exp = exp
        self.persistent = persistent
    }

    private enum CodingKeys: String, CodingKey { case id, key, scope, exp, persistent }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(id: fields.decode(UUID.self, forKey: .id), key: fields.decode(Data.self, forKey: .key),
                      scope: fields.decode(ConnectionCredentialScope.self, forKey: .scope),
                      exp: fields.decode(Int64.self, forKey: .exp), persistent: fields.decode(Bool.self, forKey: .persistent))
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        try fields.encode(id.uuidString.lowercased(), forKey: .id)
        try fields.encode(key, forKey: .key)
        try fields.encode(scope, forKey: .scope)
        try fields.encode(exp, forKey: .exp)
        try fields.encode(persistent, forKey: .persistent)
    }
}

public struct AccountExchangeDecision: Codable, Equatable, Sendable {
    public enum Action: String, Codable, Sendable { case approve, confirm }

    public struct Peer: Codable, Equatable, Sendable {
        public let uuid: UUID
        public let nid: Int
        public let name: String
        public let platform: String
        public let account: String
        public let accountID: UUID?
        public let sameAccount: Bool
    }

    public enum Mode: String, Codable, Sendable {
        case account, code
    }

    public let mode: Mode
    public let action: Action
    public let scope: ConnectionCredentialScope
    public let exp: Int64
    public let expiresInMs: Int64?
    public let session: String?
    public let peer: Peer
    public let unattendedPIN: String?
}

public struct AccountExchangeRejection: Codable, Equatable, Sendable {
    public let reason: String
    public let message: String?
    public let retryAfter: Int?

    public init(reason: String, message: String? = nil, retryAfter: Int? = nil) {
        self.reason = reason
        self.message = message
        self.retryAfter = retryAfter
    }
}

public enum AccountExchangeResult: Codable, Equatable, Sendable {
    case approved(AccountSessionCredential, AccountDeviceIdentity)
    case rejected(AccountExchangeRejection)

    private enum CodingKeys: String, CodingKey { case ok, cred, host }

    public init(from decoder: any Decoder) throws {
        let fields = try decoder.container(keyedBy: CodingKeys.self)
        if try fields.decode(Bool.self, forKey: .ok) {
            self = try .approved(fields.decode(AccountSessionCredential.self, forKey: .cred),
                                 fields.decode(AccountDeviceIdentity.self, forKey: .host))
        } else {
            self = try .rejected(AccountExchangeRejection(from: decoder))
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var fields = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .approved(let credential, let host):
            try fields.encode(true, forKey: .ok)
            try fields.encode(credential, forKey: .cred)
            try fields.encode(host, forKey: .host)
        case .rejected(let rejection):
            try fields.encode(false, forKey: .ok)
            try rejection.encode(to: encoder)
        }
    }
}
