import Foundation
import CryptoKit

public enum UpdateChannel: String, Codable, Sendable { case stable, beta }

public struct RolloutTarget: Equatable, Sendable {
    public let version: String
    public let build: Int
    public let manifestSHA256: String
    public let manifestURL: URL

    public init(version: String, build: Int, manifestSHA256: String, manifestURL: URL) {
        self.version = version
        self.build = build
        self.manifestSHA256 = manifestSHA256
        self.manifestURL = manifestURL
    }

    public func validate(_ data: Data) throws {
        guard data.count <= UpdateManifestVerifier.maximumEnvelopeBytes,
              UpdateRollout.digest(data) == manifestSHA256 else {
            throw UpdateManifestError.invalidField("manifestSHA256")
        }
    }
}

public struct RolloutPolicy: Codable, Sendable {
    public struct Release: Codable, Sendable {
        public let version: String
        public let build: Int
        public let manifestSHA256: String

        fileprivate func validate() throws {
            try RolloutPolicy.validateVersion(version)
            guard (1...Int(Int32.max)).contains(build),
                  manifestSHA256.utf8.count == 64,
                  manifestSHA256.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) else {
                throw UpdateManifestError.invalidField("release")
            }
        }
    }

    public static let signingPrefix = Data("QuietDesk-rollout-policy-v1\n".utf8)
    public static let platforms = ["macos", "windows", "android", "ios", "linux"]
    public let schema: Int
    public let platform: String
    public let channel: UpdateChannel
    public let sequence: Int64
    public let issuedAt: Int64
    public let expiresAt: Int64
    public let paused: Bool
    public let blocked: [String]
    public let percent: Int
    public let candidate: Release
    public let fallback: Release?

    private static func validateVersion(_ version: String) throws {
        _ = try UpdateVersion(version)
        guard version.split(separator: ".").allSatisfy({ Int32($0) != nil }) else {
            throw UpdateManifestError.invalidField("version")
        }
    }

    public func validate() throws {
        guard schema == 1, Self.platforms.contains(platform), (1...9_007_199_254_740_991).contains(sequence),
              issuedAt >= 0, expiresAt > issuedAt, expiresAt - issuedAt <= 31 * 86_400,
              (0...100).contains(percent), blocked.count <= 64 else {
            throw UpdateManifestError.invalidField("policy")
        }
        try blocked.forEach(Self.validateVersion)
        try candidate.validate()
        if let fallback {
            try fallback.validate()
            guard try UpdateVersion(fallback.version) < UpdateVersion(candidate.version),
                  fallback.build < candidate.build else { throw UpdateManifestError.invalidField("fallback") }
        }
    }

    public func requireActive(at now: Int64) throws {
        guard issuedAt <= now, now < expiresAt else { throw UpdateManifestError.invalidField("expiresAt") }
    }

    public static func bucket(seed: Data) throws -> Int {
        guard seed.count == 32 else { throw UpdateManifestError.invalidField("seed") }
        let hash = SHA256.hash(data: Data("QuietDesk-rollout-bucket-v1\n".utf8) + seed)
        return Int(hash.prefix(4).reduce(UInt32(0)) { ($0 << 8) | UInt32($1) } % 100)
    }

    public func select(seed: Data, currentVersion: String, currentBuild: Int, now: Int64) throws -> RolloutTarget? {
        try validate()
        try requireActive(at: now)
        guard !paused else { return nil }
        let included = try Self.bucket(seed: seed) < percent && !blocked.contains(candidate.version)
        guard let release = included ? candidate : fallback, !blocked.contains(release.version),
              try UpdateVersion(currentVersion) < UpdateVersion(release.version),
              currentBuild >= 0, currentBuild < release.build else { return nil }
        let name = platform == "macos" ? "QuietDesk-update.json" : "QuietDesk-\(platform)-update.json"
        let path = "https://github.com/nXiaoK/QuietDesk/releases/download/v\(release.version)/\(name)"
        guard let url = URL(string: path) else { throw UpdateManifestError.unsafeURL }
        return RolloutTarget(version: release.version, build: release.build,
                             manifestSHA256: release.manifestSHA256, manifestURL: url)
    }
}

private final class RolloutRedirectGuard: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public enum UpdateRollout {
    private static let lock = NSLock()
    private static let maximum = UpdateManifestVerifier.maximumEnvelopeBytes

    static func digest(_ bytes: Data) -> String {
        SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    private struct Verified {
        let policy: RolloutPolicy
        let payload: Data

        init(_ data: Data, platform: String, channel: UpdateChannel, keys: [UpdatePublicKey]) throws {
            payload = try SignedUpdateEnvelope.authenticate(data, publicKeys: keys, prefix: RolloutPolicy.signingPrefix)
            policy = try JSONDecoder().decode(RolloutPolicy.self, from: payload)
            try policy.validate()
            guard policy.platform == platform, policy.channel == channel else {
                throw UpdateManifestError.invalidField("platform/channel")
            }
        }
    }

    // Store the signed envelope itself as the sequence watermark. Verify it again
    // even after expiry, so an older but still live document cannot replace it.
    public static func resolve(response: Data?, platform: String, channel: UpdateChannel, directory: URL,
                               keys: [UpdatePublicKey], currentVersion: String, currentBuild: Int,
                               now: Int64) throws -> RolloutTarget? {
        guard RolloutPolicy.platforms.contains(platform) else { throw UpdateManifestError.invalidField("platform") }
        lock.lock()
        defer { lock.unlock() }
        let fm = FileManager.default
        try fm.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let file = directory.appendingPathComponent("\(platform)-\(channel.rawValue).json")
        let seedFile = directory.appendingPathComponent("rollout.seed")
        func read(_ path: URL, limit: Int) throws -> Data? {
            guard fm.fileExists(atPath: path.path) else { return nil }
            let fields = try fm.attributesOfItem(atPath: path.path)
            guard fields[.type] as? FileAttributeType == .typeRegular,
                  let size = fields[.size] as? NSNumber, size.intValue <= limit else {
                throw UpdateManifestError.invalidField("cache")
            }
            return try Data(contentsOf: path)
        }
        let cached = try read(file, limit: maximum).map {
            try Verified($0, platform: platform, channel: channel, keys: keys)
        }
        var active = cached
        if let response,
           let incoming = try? Verified(response, platform: platform, channel: channel, keys: keys),
           incoming.policy.issuedAt <= now, now < incoming.policy.expiresAt {
            if let cached, incoming.policy.sequence == cached.policy.sequence, incoming.payload != cached.payload {
                throw UpdateManifestError.invalidField("sequence")
            }
            if incoming.policy.sequence > (cached?.policy.sequence ?? 0) {
                try response.write(to: file, options: .atomic)
                active = incoming
            }
        }
        guard let active else { throw UpdateManifestError.invalidField("policy") }
        try active.policy.requireActive(at: now)
        let seed: Data
        if let existing = try read(seedFile, limit: 32) {
            seed = existing
        } else {
            var rng = SystemRandomNumberGenerator()
            seed = Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &rng) })
            try seed.write(to: seedFile, options: .withoutOverwriting)
        }
        return try active.policy.select(seed: seed, currentVersion: currentVersion, currentBuild: currentBuild, now: now)
    }

    private static func fetch(_ url: URL) async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config, delegate: RolloutRedirectGuard(), delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(from: url)
        guard let http = response as? HTTPURLResponse, http.statusCode == 200, http.url == url,
              http.expectedContentLength <= maximum else { throw UpdateManifestError.unsafeURL }
        var data = Data()
        for try await byte in bytes {
            guard data.count < maximum else { throw UpdateManifestError.envelopeTooLarge }
            data.append(byte)
        }
        return data
    }

    public static func check(platform: String, channel: UpdateChannel, directory: URL, keys: [UpdatePublicKey],
                             currentVersion: String, currentBuild: Int) async throws -> RolloutTarget? {
        guard !keys.isEmpty, RolloutPolicy.platforms.contains(platform),
              let url = URL(string: "https://desk.xiaok.eu.org/api/v1/updates/\(channel.rawValue)/\(platform).json")
        else { throw UpdateManifestError.unsafeURL }
        let data = try? await fetch(url)
        try Task.checkCancellation()
        return try resolve(response: data, platform: platform, channel: channel, directory: directory,
                           keys: keys, currentVersion: currentVersion, currentBuild: currentBuild,
                           now: Int64(Date().timeIntervalSince1970))
    }
}
