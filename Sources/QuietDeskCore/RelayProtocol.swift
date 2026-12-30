import Foundation
import CryptoKit
import Network

public struct RelayEndpoint: Codable, Equatable, Hashable, Sendable {
    public let host: String
    public let port: UInt16

    public init(address: String) throws {
        let text = address.trimmingCharacters(in: .whitespacesAndNewlines)
        let url = text.contains("://") ? text : "tls://" + text
        guard !url.contains("%"), !url.hasSuffix(":"), let parts = URLComponents(string: url),
              parts.scheme == "tls", parts.user == nil, parts.password == nil,
              parts.query == nil, parts.fragment == nil, parts.path.isEmpty, var host = parts.host,
              !host.isEmpty, (1...65_535).contains(parts.port ?? 443),
              parts.port != nil || !url.dropFirst(6).contains(":") || url.hasSuffix("]") else {
            throw DeskError.invalid("中继地址应为 tls://IP或域名:端口，不包含路径、账户或密码")
        }
        if !host.contains(":") {
            if host.hasSuffix(".") { host.removeLast() }
            guard !host.isEmpty, !host.hasPrefix("."), !host.hasSuffix("."), !host.contains("..") else {
                throw RelayServiceError.invalid
            }
        }
        let endpoint = try TrafficEndpoint(address: host, port: UInt16(parts.port ?? 443))
        guard !endpoint.address.contains(where: { "/@?#\\%".contains($0) }) else { throw RelayServiceError.invalid }
        self.host = endpoint.address; port = endpoint.port
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        let host = try values.decode(String.self, forKey: .host)
        let port = try values.decode(UInt16.self, forKey: .port)
        try self.init(address: "tls://\(host.contains(":") ? "[\(host)]" : host):\(port)")
    }

    public var address: String { "tls://\(host.contains(":") ? "[\(host)]" : host):\(port)" }
    public var credentialAccount: String { credentialAccount(legacyAbsoluteDNS: false) }

    // Old releases hashed the final DNS dot into both the key and certificate slot.
    // Only an existing local record can select that slot, never a newly typed address.
    public func credentialAccount(legacyAbsoluteDNS: Bool) -> String {
        let saved = legacyAbsoluteDNS && !host.contains(":") ? "tls://\(host).:\(port)" : address
        return "relay." + SHA256.hash(data: Data(saved.utf8)).map { String(format: "%02x", $0) }.joined()
    }
}

public enum RelayNodeNaming {
    public static let maximumNameLength = 40
    public static let maximumNodeDigests = 32

    public static func sanitize(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let clean = raw.components(separatedBy: .controlCharacters).joined(separator: " ")
        let normalized = clean.split(whereSeparator: \.isWhitespace).joined(separator: " ")
        let name = String(normalized.prefix(maximumNameLength)).trimmingCharacters(in: .whitespaces)
        return name.isEmpty ? nil : name
    }

    public static func shortTitle(for endpoint: RelayEndpoint, names: [String: String]) -> String {
        sanitize(names[endpoint.address]) ?? socketAddress(endpoint)
    }

    public static func fullTitle(for endpoint: RelayEndpoint, names: [String: String]) -> String {
        guard let name = sanitize(names[endpoint.address]) else { return endpoint.address }
        return "\(name)（\(socketAddress(endpoint))）"
    }

    public static func endpointDigest(_ endpoint: RelayEndpoint) -> String {
        SHA256.hash(data: Data(("QuietDesk-relay-node-v1:" + endpoint.address).utf8))
            .prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    public static func isEndpointDigest(_ text: String) -> Bool {
        text.utf8.count == 32 && text.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    public static func capabilityLabel(_ capabilities: Set<String>) -> String {
        let labels = [("tcp", "TCP"), ("udp", "UDP"), ("assist", "打洞辅助"), ("dualProbe", "双端口打洞")]
            .compactMap { capabilities.contains($0.0) ? $0.1 : nil }
        return labels.isEmpty ? "能力未确认" : labels.joined(separator: " · ")
    }

    private static func socketAddress(_ endpoint: RelayEndpoint) -> String {
        String(endpoint.address.dropFirst("tls://".count))
    }
}

public enum RelayNodeVersionStatus: Equatable, Sendable {
    case unknown
    case upToDate(version: String)
    case updatable(version: String, currentAppVersion: String)
    case legacyUnversioned

    public var badgeText: String {
        switch self {
        case .unknown: return "—"
        case .upToDate(let version):
            return (try? UpdateVersion(version)) == nil ? version : "v\(version) · 最新"
        case .updatable(let version, _): return "v\(version) · 可升级"
        case .legacyUnversioned: return "旧版节点 · 建议升级"
        }
    }

    public static func evaluate(serverVersion: String?, currentAppVersion: String) -> Self {
        guard let version = serverVersion?.trimmingCharacters(in: .whitespacesAndNewlines), !version.isEmpty else {
            return .legacyUnversioned
        }
        if let node = try? UpdateVersion(version), let app = try? UpdateVersion(currentAppVersion), node < app {
            return .updatable(version: version, currentAppVersion: currentAppVersion)
        }
        return .upToDate(version: version)
    }
}

public enum RelayPeerNodeMatch: Equatable, Sendable {
    case onlineShared
    case configuredOffline
    case notConfiguredOnHost
    case configuredUnverified
    case configuredLegacy
    case unknownLegacy
    case unreachable(String)

    public static func evaluate(deviceOnline: Bool?, isConfigured: Bool, versionStatus: RelayNodeVersionStatus,
                                failure: String? = nil) -> Self {
        if let deviceOnline {
            return deviceOnline ? .onlineShared : isConfigured ? .configuredOffline : .notConfiguredOnHost
        }
        if let failure { return .unreachable(failure) }
        if !isConfigured { return .unknownLegacy }
        return versionStatus == .legacyUnversioned ? .configuredLegacy : .configuredUnverified
    }

    public var badgeText: String {
        switch self {
        case .onlineShared: return "双端共有 · 在线"
        case .configuredOffline: return "双端已配 · 离线"
        case .notConfiguredOnHost: return "被控未添加或未共享"
        case .configuredUnverified: return "双端已配 · 在线状态待检测"
        case .configuredLegacy: return "双端已配 · 旧版节点"
        case .unknownLegacy: return "待连接验证"
        case .unreachable: return "无法检测"
        }
    }
}

public struct RelaySwitchableNodeOption: Identifiable, Equatable, Sendable {
    public var id: String { endpoint.address }
    public let endpoint: RelayEndpoint
    public let customName: String?
    public let latencyLabel: String?
    public let versionStatus: RelayNodeVersionStatus
    public let capabilities: Set<String>
    public let peerMatch: RelayPeerNodeMatch

    public init(endpoint: RelayEndpoint, customName: String?, latencyLabel: String?, versionStatus: RelayNodeVersionStatus,
                capabilities: Set<String>, peerMatch: RelayPeerNodeMatch) {
        self.endpoint = endpoint
        self.customName = RelayNodeNaming.sanitize(customName)
        self.latencyLabel = latencyLabel
        self.versionStatus = versionStatus
        self.capabilities = capabilities
        self.peerMatch = peerMatch
    }
}

public enum RelayConnectionStrategy: String, Codable, CaseIterable, Sendable {
    case direct, automatic, relay
    public var title: String {
        switch self { case .direct: return "仅直连"; case .automatic: return "自动（直连优先）"; case .relay: return "仅中继" }
    }
}

public struct RelayConnectionInfo: Codable, Equatable, Sendable {
    public let endpoint: RelayEndpoint
    public let deviceID: UUID
    public let strategy: RelayConnectionStrategy
    public init(endpoint: RelayEndpoint, deviceID: UUID, strategy: RelayConnectionStrategy = .relay) throws {
        guard strategy != .direct else { throw RelayServiceError.invalid }
        self.endpoint = endpoint; self.deviceID = deviceID; self.strategy = strategy
    }
    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(endpoint: values.decode(RelayEndpoint.self, forKey: .endpoint), deviceID: values.decode(UUID.self, forKey: .deviceID),
                      strategy: values.decode(RelayConnectionStrategy.self, forKey: .strategy))
    }
}

public enum RelayServiceError: String, Codable, Error, LocalizedError, Sendable {
    case unauthorized, offline, busy, capacity, timeout, expired, storage, unsupported
    case ownerMismatch = "owner_mismatch"
    case invalid = "protocol"

    public var errorDescription: String? {
        switch self {
        case .unauthorized: return "中继接入凭据不正确；它与 Mac 配对码是两组不同凭据"
        case .offline: return "目标设备未连接此中继，或共享尚未开启"
        case .busy: return "设备标识已由另一个共享实例使用，请先停止原实例"
        case .ownerMismatch: return "中继上的设备标识不属于本机登记凭据，拒绝接管"
        case .capacity: return "中继资源暂时不足"
        case .timeout: return "中继未在期限内接通目标设备"
        case .expired: return "中继会话绑定已失效，请重新连接"
        case .storage: return "中继无法保存设备登记，请检查服务端存储"
        case .unsupported: return "中继协议版本或操作不受支持"
        case .invalid: return "中继返回了无效的协议数据"
        }
    }

    public var retryable: Bool {
        switch self { case .offline, .busy, .capacity, .timeout, .expired: return true; default: return false }
    }
}

// An address hint for an assisted direct UDP path. It only ever receives small authenticated probes
// until the peer answers with the session-derived key; it is never a routing instruction for the node.
public struct RelayCandidate: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case host, srflx, prflx }
    public static let maximumLocal = 4
    public static let maximumPeer = 8
    public let kind: Kind
    public let address: String
    public let port: UInt16

    public init(kind: Kind, address: String, port: UInt16) {
        self.kind = kind; self.address = address; self.port = port
    }

    /// Canonical IP literal, or nil for hostnames, scoped, unspecified, multicast, broadcast and link-local
    /// addresses. Loopback is accepted only where the caller says it is meaningful (a loopback node).
    public static func canonicalAddress(_ text: String, allowLoopback: Bool) -> String? {
        guard !text.contains("%"), !text.contains("/") else { return nil }
        if let v4 = IPv4Address(text) {
            guard v4 != .any, v4 != .broadcast, !v4.isMulticast, !v4.isLinkLocal, allowLoopback || !v4.isLoopback else { return nil }
            return RelayPeerAddress.text(v4: v4.rawValue)
        }
        guard let v6 = IPv6Address(text), v6.interface == nil else { return nil }
        if v6.isIPv4Mapped, let v4 = v6.asIPv4 { return canonicalAddress(RelayPeerAddress.text(v4: v4.rawValue), allowLoopback: allowLoopback) }
        guard v6 != .any, !v6.isMulticast, !v6.isLinkLocal, allowLoopback || !v6.isLoopback else { return nil }
        return RelayPeerAddress.text(v6: v6.rawValue)
    }

    var wireValid: Bool { kind != .prflx && port > 0 && Self.canonicalAddress(address, allowLoopback: kind == .srflx) == address }
}

public enum RelayAccessCredential: Sendable {
    case accessKey(Data)
    case ticket(@Sendable () async throws -> String)
    case viewerTicket(@Sendable (RelayMessage.Operation) async throws -> String)

    var usesTicket: Bool {
        if case .accessKey = self { return false }
        return true
    }

    func validateConfiguration() throws {
        if case .accessKey(let key) = self, key.count != 32 { throw RelayServiceError.invalid }
    }

    /// Call only on successful, authenticated responses that carry node metadata.
    func validateCapabilities(_ reply: RelayMessage) throws {
        if usesTicket && reply.capabilities?.contains("ticket") != true {
            throw RelayTransportError.ticketUnsupported
        }
    }
}

public enum RelayTicketRateLimit {
    private struct Claims: Decodable {
        let v: Int
        let kbps: Int64
    }

    public static func parseKbps(_ ticket: String) -> Int? {
        guard ticket.utf8.count <= RelayMessage.maximumTicketBytes,
              !ticket.contains(where: { $0 == "\r" || $0 == "\n" }),
              ticket.hasPrefix("QDT1.") else { return nil }
        let parts = ticket.dropFirst(5).split(separator: ".", maxSplits: 2, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[1].utf8.count == 86,
              let payload = decodeBase64URL(parts[0]),
              payload.first == UInt8(ascii: "{"),
              let claims = try? JSONDecoder().decode(Claims.self, from: payload),
              claims.v == 1, claims.kbps > 0 else { return nil }
        return Int(min(Int64(Int.max), claims.kbps))
    }

    /// Round down at the wire precision. Split before multiplying so a
    /// syntactically valid, extremely large claim cannot overflow.
    public static func videoBudgetKbps(forTicketKbps kbps: Int) -> Int {
        guard kbps > 0 else { return 0 }
        return (kbps / 100) * 78 + (kbps % 100) * 78 / 100
    }

    /// Zero means no whole-megabit rung fits. Use the negotiated kbps
    /// budget, or explicitly identify a legacy host's minimum.
    public static func safeVideoMegabits(forTicketKbps kbps: Int,
                                         ladder: [Int] = StreamSettings.adaptiveBitRates) -> Int {
        let sorted = ladder.filter { $0 > 0 }.sorted()
        guard kbps > 0 else { return sorted.last ?? 1 }
        let usable = videoBudgetKbps(forTicketKbps: kbps) / 1000
        return sorted.last(where: { $0 <= usable }) ?? 0
    }

    /// Apply the same headroom and ladder to the first request and renewed tickets.
    /// The caller forwards the fractional limit only after negotiating subMegabitVideoV1.
    public static func videoBudget(forTicketKbps kbps: Int?, ladder: [Int]) -> (rung: Int, fractional: Int?)? {
        guard let kbps, kbps > 0 else { return nil }
        let rung = safeVideoMegabits(forTicketKbps: kbps, ladder: ladder)
        let usable = videoBudgetKbps(forTicketKbps: kbps)
        return (max(1, rung), usable < 1000 ? max(1, usable) : nil)
    }

    private static func decodeBase64URL(_ slice: Substring) -> Data? {
        let remainder = slice.utf8.count % 4
        guard !slice.isEmpty, remainder != 1 else { return nil }
        var standard = String()
        standard.reserveCapacity(slice.utf8.count + (remainder == 0 ? 0 : 4 - remainder))
        for byte in slice.utf8 {
            switch byte {
            case 48...57, 65...90, 97...122: standard.append(Character(UnicodeScalar(byte)))
            case 45: standard.append("+")
            case 95: standard.append("/")
            default: return nil
            }
        }
        if remainder > 0 { standard.append(String(repeating: "=", count: 4 - remainder)) }
        return Data(base64Encoded: standard)
    }
}

public struct RelayMessage: Codable, Sendable {
    public enum Operation: String, Codable, Sendable {
        case register, registered, connect, accept, ready, datagram, datagramReady
        case incoming, incomingDatagram, datagramClosed, ping, pong, error
        case info, nodeInfo
        // Only sent after both endpoints negotiated `assist`; older peers never see them.
        case assist, peerCandidates
        // Only sent to nodes advertising `mux1`.
        case mux, muxReady
    }
    public static let maximumBytes = 8_192
    public static let maximumTicketBytes = 1_024
    public var version = 1
    public let op: Operation
    public var accessKey: Data?
    public var ticket: String?
    public var deviceID: String?
    public var ownerKey: Data?
    public var registration: String?
    public var circuitID: String?
    public var datagramID: Data?
    public var datagramKey: Data?
    public var udpPort: Int?
    public var probeUDPPort: Int?
    public var error: RelayServiceError?
    public var assist: Bool?
    public var candidates: [RelayCandidate]?
    public var serverVersion: String?
    public var capabilities: [String]?
    public var deviceOnline: Bool?
    /// Multiplexed sessions: the node issues both; the client returns both to resume.
    public var session: String?
    public var resume: Data?
    /// A viewer's hint on `connect`, passed to the host with `incoming`: the circuit carries bulk traffic.
    public var bulk: Bool?

    public init(_ op: Operation, accessKey: Data? = nil, ticket: String? = nil, deviceID: UUID? = nil, ownerKey: Data? = nil,
                registration: String? = nil, circuitID: String? = nil, datagramID: Data? = nil,
                datagramKey: Data? = nil, udpPort: Int? = nil, probeUDPPort: Int? = nil, assist: Bool? = nil,
                candidates: [RelayCandidate]? = nil, serverVersion: String? = nil,
                capabilities: [String]? = nil, deviceOnline: Bool? = nil) {
        self.op = op; self.accessKey = accessKey; self.ticket = ticket; self.deviceID = deviceID?.uuidString.lowercased()
        self.ownerKey = ownerKey; self.registration = registration; self.circuitID = circuitID
        self.datagramID = datagramID; self.datagramKey = datagramKey; self.udpPort = udpPort
        self.probeUDPPort = probeUDPPort
        self.assist = assist; self.candidates = candidates
        self.serverVersion = serverVersion; self.capabilities = capabilities; self.deviceOnline = deviceOnline
    }

    /// A service behind NAT can advertise its private listener ports. Use their offset on the configured public endpoint.
    public func probePort(relativeTo endpoint: RelayEndpoint) -> UInt16? {
        guard let udpPort, let probeUDPPort, (1...65_535).contains(udpPort), (1...65_535).contains(probeUDPPort),
              udpPort != probeUDPPort else { return nil }
        let port = Int(endpoint.port) + (probeUDPPort - udpPort)
        return (1...65_535).contains(port) ? UInt16(port) : nil
    }

    public func validate() throws {
        func token(_ value: String?) -> Bool {
            value.map { $0.utf8.count == 64 && $0.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) } } ?? false
        }
        guard version == 1, accessKey.map({ $0.count == 32 }) ?? true, ownerKey.map({ $0.count == 32 }) ?? true,
              ticket.map({ (1...Self.maximumTicketBytes).contains($0.utf8.count) }) ?? true,
              deviceID.map({ UUID(uuidString: $0) != nil }) ?? true,
              registration == nil || token(registration), circuitID == nil || token(circuitID),
              session == nil || token(session), resume.map({ $0.count == 32 }) ?? true,
              datagramID.map({ $0.count == 16 }) ?? true, datagramKey.map({ $0.count == 32 }) ?? true,
              udpPort.map({ (1...65_535).contains($0) }) ?? true,
              probeUDPPort.map({ (1...65_535).contains($0) }) ?? true,
              candidates.map({ $0.count <= RelayCandidate.maximumPeer && $0.allSatisfy(\.wireValid) }) ?? true,
              serverVersion.map({ (1...64).contains($0.utf8.count) && $0.rangeOfCharacter(from: .controlCharacters) == nil }) ?? true,
              capabilities.map({ $0.count <= 16 && $0.allSatisfy(Self.validCapability) }) ?? true else { throw RelayServiceError.invalid }
        let authenticated = accessKey != nil || ticket != nil
        switch op {
        case .register: guard authenticated, deviceID != nil, ownerKey != nil else { throw RelayServiceError.invalid }
        case .connect, .datagram: guard authenticated, deviceID != nil else { throw RelayServiceError.invalid }
        case .accept: guard authenticated, deviceID != nil, registration != nil, circuitID != nil else { throw RelayServiceError.invalid }
        case .registered: guard registration != nil else { throw RelayServiceError.invalid }
        case .incoming: guard circuitID != nil else { throw RelayServiceError.invalid }
        case .incomingDatagram, .datagramReady:
            guard datagramID != nil, datagramKey != nil, udpPort != nil else { throw RelayServiceError.invalid }
        case .datagramClosed: guard datagramID != nil else { throw RelayServiceError.invalid }
        case .error: guard error != nil else { throw RelayServiceError.invalid }
        case .assist:
            guard datagramID != nil, (candidates ?? []).count <= RelayCandidate.maximumLocal,
                  (candidates ?? []).allSatisfy({ $0.kind == .host }) else { throw RelayServiceError.invalid }
        case .peerCandidates: guard datagramID != nil, candidates != nil else { throw RelayServiceError.invalid }
        case .info: guard authenticated else { throw RelayServiceError.invalid }
        case .mux: guard authenticated || (session != nil && resume != nil) else { throw RelayServiceError.invalid }
        case .muxReady: break
        case .nodeInfo, .ready, .ping, .pong: break
        }
    }

    private static func validCapability(_ value: String) -> Bool {
        (1...32).contains(value.utf8.count) && value.utf8.allSatisfy {
            (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 || $0 == 95
        }
    }

    public func framed() throws -> Data {
        try validate()
        let body = try JSONEncoder().encode(self)
        guard !body.isEmpty, body.count <= Self.maximumBytes else { throw RelayServiceError.invalid }
        var data = Data(); data.put(UInt32(body.count)); data.append(body); return data
    }

    public static func decode(_ body: Data) throws -> RelayMessage {
        guard !body.isEmpty, body.count <= maximumBytes else { throw RelayServiceError.invalid }
        let message = try JSONDecoder().decode(Self.self, from: body)
        try message.validate(); return message
    }
}

public struct RelayReplayWindow: Sendable {
    public static let size: UInt64 = 2_048
    private static let wordCount = Int(size / 64)
    private var highest: UInt64 = 0
    private var words = [UInt64](repeating: 0, count: wordCount)

    public init() {}

    public mutating func accept(_ sequence: UInt64) -> Bool {
        guard sequence > 0 else { return false }
        if sequence > highest {
            let distance = sequence - highest
            if distance >= Self.size {
                for i in 1..<Self.wordCount { words[i] = 0 }
                words[0] = 1
            } else {
                let wordShift = Int(distance / 64)
                let bitShift = distance % 64
                for i in stride(from: Self.wordCount - 1, through: 0, by: -1) {
                    if i < wordShift {
                        words[i] = 0
                        continue
                    }
                    var value = words[i - wordShift] << bitShift
                    if bitShift > 0, i > wordShift {
                        value |= words[i - wordShift - 1] >> (64 - bitShift)
                    }
                    words[i] = value
                }
                words[0] |= 1
            }
            highest = sequence
            return true
        }
        let distance = highest - sequence
        guard distance < Self.size else { return false }
        let wordIndex = Int(distance / 64)
        let mask = UInt64(1) << (distance % 64)
        guard words[wordIndex] & mask == 0 else { return false }
        words[wordIndex] |= mask
        return true
    }
}

public struct RelayDatagram: Sendable {
    public static let maximumPayloadBytes = 1_152
    public static let overhead = 64
    /// The `udp2` form: marker and flags, lease ID, 48-bit sequence, payload and a 16-byte tag.
    public static let shortOverhead = 39
    public static func isShort(_ data: Data) -> Bool { data.count >= shortOverhead && data[data.startIndex] & 0xfc == 0xa0 }
    public let side: UInt8
    public let downstream: Bool
    public let sequence: UInt64
    public let id: Data
    public let payload: Data
    public let short: Bool

    public init(side: UInt8, downstream: Bool = false, sequence: UInt64, id: Data, payload: Data, short: Bool = false) throws {
        guard side <= 1, sequence > 0, id.count == 16, payload.count <= Self.maximumPayloadBytes,
              !short || sequence < 1 << 48 else { throw RelayServiceError.invalid }
        self.side = side; self.downstream = downstream; self.sequence = sequence; self.id = id; self.payload = payload
        self.short = short
    }

    public func encode(key: Data) throws -> Data {
        guard key.count == 32 else { throw RelayServiceError.invalid }
        if short {
            var data = Data(capacity: Self.shortOverhead + payload.count)
            data.append(0xa0 | side << 1 | (downstream ? 1 : 0))
            data.append(id); data.put(UInt16(sequence >> 32)); data.put(UInt32(truncatingIfNeeded: sequence)); data.append(payload)
            data.append(contentsOf: HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)).prefix(16))
            return data
        }
        var data = Data(capacity: Self.overhead + payload.count)
        data.append(contentsOf: "QDR1".utf8)
        data.append(side); data.append(downstream ? 1 : 0); data.put(sequence); data.append(id)
        data.put(UInt16(payload.count)); data.append(payload)
        data.append(contentsOf: HMAC<SHA256>.authenticationCode(for: data, using: SymmetricKey(data: key)))
        return data
    }

    public static func decode(_ data: Data, key: Data) throws -> RelayDatagram {
        if isShort(data) {
            guard key.count == 32, data.count <= shortOverhead + maximumPayloadBytes else { throw RelayServiceError.invalid }
            let tagStart = data.endIndex - 16
            let authenticated = data[data.startIndex..<tagStart]
            let tag = HMAC<SHA256>.authenticationCode(for: authenticated, using: SymmetricKey(data: key))
            var difference: UInt8 = 0
            for (left, right) in zip(tag.prefix(16), data[tagStart...]) { difference |= left ^ right }
            guard difference == 0 else { throw RelayServiceError.invalid }
            var reader = ByteReader(authenticated)
            let flags: UInt8 = try reader.take(), id = try reader.bytes(16)
            let high: UInt16 = try reader.take(), low: UInt32 = try reader.take()
            return try Self(side: flags >> 1 & 1, downstream: flags & 1 == 1, sequence: UInt64(high) << 32 | UInt64(low), id: id,
                            payload: reader.bytes(reader.remaining), short: true)
        }
        guard key.count == 32, data.count >= overhead, data.count <= overhead + maximumPayloadBytes else { throw RelayServiceError.invalid }
        let tagStart = data.endIndex - 32
        let authenticated = data[data.startIndex..<tagStart]
        guard HMAC<SHA256>.isValidAuthenticationCode(data[tagStart...], authenticating: authenticated, using: SymmetricKey(data: key)) else {
            throw RelayServiceError.invalid
        }
        var reader = ByteReader(authenticated)
        guard try reader.bytes(4) == Data("QDR1".utf8) else { throw RelayServiceError.invalid }
        let side: UInt8 = try reader.take(), direction: UInt8 = try reader.take(), sequence: UInt64 = try reader.take()
        let id = try reader.bytes(16), length: UInt16 = try reader.take()
        guard direction <= 1, Int(length) == reader.remaining else { throw RelayServiceError.invalid }
        return try Self(side: side, downstream: direction == 1, sequence: sequence, id: id, payload: reader.bytes(Int(length)))
    }
}
