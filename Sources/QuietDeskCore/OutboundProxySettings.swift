import Foundation
import Security

public enum OutboundProxySettings {
    public typealias Scope = OutboundProxyRouting.Scope

    public struct Profile: Codable {
        public let kind: OutboundProxy.Kind
        public let host: String
        public let port: UInt16
        public let credential: String?
    }

    /// Only the reference's presence is reflected in the form. Changing scopes
    /// creates a fresh draft and never loads saved credentials into the UI.
    public struct Draft {
        public var enabled: Bool
        public var kind: OutboundProxy.Kind
        public var host: String
        public var port: String
        public var authentication: Bool
        public var username = ""
        public var password = ""

        public init(profile: Profile? = nil) {
            enabled = profile != nil
            kind = profile?.kind ?? .connect
            host = profile?.host ?? ""
            port = profile.map { String($0.port) } ?? ""
            authentication = profile?.credential != nil
        }

        package func validated() throws -> OutboundProxy? {
            guard enabled else { return nil }
            guard let number = UInt16(port), !authentication || (!username.isEmpty && !password.isEmpty) else {
                throw OutboundProxy.Failure.configuration
            }
            return try OutboundProxy(kind: kind, host: host, port: number,
                                     username: authentication ? username : "", password: authentication ? password : "")
        }

        public mutating func save(_ scope: Scope) throws {
            try OutboundProxySettings.save(scope, proxy: validated())
            username = ""
            password = ""
        }
    }

    private struct Credential: Codable {
        let username: String
        let password: String
    }

    private static func preference(_ scope: Scope) -> String { "outboundProxy." + scope.rawValue }

    public static func profile(_ scope: Scope) throws -> Profile? {
        guard let data = UserDefaults.standard.object(forKey: preference(scope)) else { return nil }
        guard let data = data as? Data, let profile = try? JSONDecoder().decode(Profile.self, from: data) else {
            throw OutboundProxy.Failure.configuration
        }
        return profile
    }

    private static func query(_ reference: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "QuietDesk") + ".outboundProxy",
         kSecAttrAccount as String: reference]
    }

    private static func load(_ scope: Scope) throws -> OutboundProxy? {
        guard let profile = try profile(scope) else { return nil }
        var credential = Credential(username: "", password: "")
        if let reference = profile.credential {
            var lookup = query(reference)
            lookup[kSecReturnData as String] = true
            lookup[kSecMatchLimit as String] = kSecMatchLimitOne
            var result: CFTypeRef?
            guard SecItemCopyMatching(lookup as CFDictionary, &result) == errSecSuccess,
                  let data = result as? Data,
                  let stored = try? JSONDecoder().decode(Credential.self, from: data) else {
                throw OutboundProxy.Failure.configuration
            }
            credential = stored
        }
        return try OutboundProxy(kind: profile.kind, host: profile.host, port: profile.port,
                                 username: credential.username, password: credential.password)
    }

    public static func install() {
        let profiles = Dictionary(uniqueKeysWithValues: Scope.allCases.map { scope in
            (scope, Result { try load(scope) })
        })
        OutboundProxyRouting.configure { scope in try profiles[scope]?.get() }
    }

    public static func save(_ scope: Scope, proxy: OutboundProxy?) throws {
        let previous = (try? profile(scope))?.credential
        if let proxy {
            let reference = proxy.username.isEmpty ? nil : UUID().uuidString
            let updated = Profile(kind: proxy.kind, host: proxy.host, port: proxy.port, credential: reference)
            let data = try JSONEncoder().encode(updated)
            if let reference {
                var attributes = query(reference)
                #if os(iOS)
                attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
                #endif
                attributes[kSecValueData as String] = try JSONEncoder().encode(Credential(username: proxy.username, password: proxy.password))
                guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else {
                    throw OutboundProxy.Failure.configuration
                }
            }
            UserDefaults.standard.set(data, forKey: preference(scope))
        } else {
            UserDefaults.standard.removeObject(forKey: preference(scope))
        }
        if let previous { SecItemDelete(query(previous) as CFDictionary) }
    }
}
