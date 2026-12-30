import Foundation
import Network

public struct OutboundProxy: Codable, Sendable {
    public enum Kind: String, Codable, CaseIterable, Sendable {
        case connect, socks5
        public var title: String { self == .connect ? "HTTP CONNECT" : "SOCKS5" }
    }

    public let kind: Kind
    public let host: String
    public let port: UInt16
    public let username: String
    public let password: String

    enum CodingKeys: String, CodingKey {
        case kind = "protocol"
        case host, port, username, password
    }

    public init(kind: Kind, host: String, port: UInt16, username: String = "", password: String = "") throws {
        let host = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard port > 0, Self.validHost(host),
              username.isEmpty == password.isEmpty, username.utf8.count <= 255, password.utf8.count <= 255,
              !username.contains(":"), !username.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains),
              !password.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw Failure.configuration
        }
        self.kind = kind
        self.host = host
        self.port = port
        self.username = username
        self.password = password
    }

    public enum Failure: LocalizedError {
        case configuration, invalidTarget, connection, authentication, authentication407

        public init(transportError: NWError) {
            switch transportError {
            case .posix(.EAUTH): self = .authentication
            case .posix(.ENEEDAUTH): self = .authentication407
            default: self = .connection
            }
        }

        public var retryable: Bool { self == .connection }

        public var errorDescription: String? {
            switch self {
            case .configuration: return "代理设置或钥匙串凭据不可用，请检查地址、端口、用户名和密码。"
            case .invalidTarget: return "代理目标无效，请使用有效的域名或不带接口标识的 IP 地址。"
            case .authentication: return "SOCKS5 代理认证失败，请检查用户名、密码和代理允许的认证方式。"
            case .authentication407: return "HTTP CONNECT 代理要求认证（407），请检查代理用户名和密码。"
            case .connection: return "代理隧道连接失败。请检查代理地址、端口、认证、代理端 DNS 和目标访问规则。"
            }
        }
    }

    private static func validHost(_ host: String) -> Bool {
        if IPv4Address(host) != nil || IPv6Address(host) != nil { return !host.contains("%") }
        let name = host.hasSuffix(".") ? host.dropLast() : Substring(host)
        return !name.isEmpty && name.utf8.count <= 253 && name.split(separator: ".", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && $0.count <= 63 && $0.first != "-" && $0.last != "-" &&
                $0.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0) || (97...122).contains($0) || $0 == 45 }
        }
    }

    public func endpoint(for target: String, port: NWEndpoint.Port, using parameters: NWParameters) throws -> NWEndpoint {
        let name = target.hasPrefix("[") && target.hasSuffix("]") ? String(target.dropFirst().dropLast()) : target
        guard Self.validHost(name), port != .any else { throw Failure.invalidTarget }
        let target = NWEndpoint.Host(name)
        let options = OutboundProxyFramer.options(proxy: self, host: target, name: name, port: port.rawValue)
        parameters.defaultProtocolStack.applicationProtocols.append(options)
        let context = NWParameters.PrivacyContext(description: "QuietDesk outbound proxy")
        context.disableLogging()
        parameters.setPrivacyContext(context)
        return .hostPort(host: NWEndpoint.Host(host), port: NWEndpoint.Port(rawValue: self.port)!)
    }

}

public enum OutboundProxyRouting {
    public enum Scope: String, CaseIterable, Sendable {
        case account, relay, direct
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var resolver: @Sendable (Scope) throws -> OutboundProxy? = { _ in nil }

    public static func configure(_ resolve: @escaping @Sendable (Scope) throws -> OutboundProxy?) {
        lock.withLock { resolver = resolve }
    }

    public static func proxy(_ scope: Scope) throws -> OutboundProxy? {
        let resolve = lock.withLock { resolver }
        return try resolve(scope)
    }

    public static func allowsFallback(from scope: Scope, to alternate: Scope?) -> Bool {
        !required(scope) || alternate.map { required($0) } == true
    }

    public static func required(_ scope: Scope) -> Bool {
        do { return try proxy(scope) != nil }
        catch { return true }
    }
}
