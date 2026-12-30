import Foundation
import CryptoKit
@testable import QuietDeskCore

func runUpdateRolloutChecks() {
    run("Rollout cohorts stay nested at 5%, 25% and 100%") {
        for (byte, expected) in [(UInt8(0), 50), (1, 12), (6, 0)] {
            try check(try RolloutPolicy.bucket(seed: Data(repeating: byte, count: 32)) == expected, "Bucket changed")
        }
        var cohorts = [Set<Int>]()
        for percent in [5, 25, 100] {
            let cohort = try Set((0..<10_000).filter { number in
                var seed = Data(repeating: 0, count: 30)
                seed.append(UInt8(number / 256))
                seed.append(UInt8(number % 256))
                return try RolloutPolicy.bucket(seed: seed) < percent
            })
            try check(cohorts.last?.isSubset(of: cohort) ?? true, "Previously included seed excluded")
            try check(abs(cohort.count - 100 * percent) < 200, "Unexpected distribution")
            print("Rollout \(percent)%: \(cohort.count) / 10000 synthetic seeds")
            cohorts.append(cohort)
        }
        try check(cohorts.last?.count == 10_000, "Full rollout did not include everyone")
    }
    run("Rollout enforces trusted cache, channel, expiry, pause, block and recovery") {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let key = Curve25519.Signing.PrivateKey()
        let keys = [UpdatePublicKey(id: "fixture", key: key.publicKey.rawRepresentation.base64EncodedString())]
        let manifest = Data("synthetic".utf8)
        func policy(_ n: Int, _ overrides: [String: Any] = [:]) throws -> Data {
            let digest = UpdateRollout.digest(manifest)
            let object: [String: Any] = [
                "schema": 1, "sequence": n, "platform": "macos", "channel": "stable", "paused": false,
                "issuedAt": 100, "expiresAt": 300, "percent": 5, "blocked": [],
                "candidate": ["version": "0.8.6", "build": 274, "manifestSHA256": digest],
                "fallback": ["version": "0.8.5", "build": 273, "manifestSHA256": digest]
            ]
            let payload = try JSONSerialization.data(withJSONObject: object.merging(overrides) { _, v in v }, options: .sortedKeys)
            let signature = try key.signature(for: RolloutPolicy.signingPrefix + payload)
            return try JSONEncoder().encode(SignedUpdateEnvelope(keyID: "fixture", payload: payload.base64EncodedString(),
                                                                   signature: signature.base64EncodedString()))
        }
        func checkFor(_ data: Data?, at now: Int64 = 150, version: String = "0.8.4", build: Int = 272,
                      channel: UpdateChannel = .stable) throws -> RolloutTarget? {
            try UpdateRollout.resolve(response: data, platform: "macos", channel: channel, directory: root, keys: keys,
                                      currentVersion: version, currentBuild: build, now: now)
        }
        let seed = Data(repeating: 1, count: 32)
        try seed.write(to: root.appendingPathComponent("rollout.seed"))
        for data in try [Data("invalid".utf8), policy(1, ["channel": "beta"]), policy(1, ["platform": "ios"]),
                         policy(1, ["percent": 101]), policy(1, ["issuedAt": 180]), policy(1, ["expiresAt": 150]),
                         policy(1, ["sequence": 0]), policy(1, ["expiresAt": 9_000_000])] {
            try rejects("Invalid response created a policy") { _ = try checkFor(data) }
        }
        try check(try checkFor(policy(1))?.version == "0.8.5", "Unselected device lost its stable fallback")
        let next = try policy(2, ["percent": 25])
        guard let selected = try checkFor(next) else { throw CheckFailure("25% must include bucket 12") }
        try check(selected.manifestURL.absoluteString == "https://github.com/nXiaoK/QuietDesk/releases/download/v0.8.6/QuietDesk-update.json",
                  "Not an immutable release URL")
        try selected.validate(manifest)
        try rejects("Changed envelope accepted") { try selected.validate(manifest + Data([0])) }
        try check(try checkFor(nil) == selected, "Temporary outage discarded a valid policy")
        try rejects("Stable cache entered beta") { _ = try checkFor(next, channel: .beta) }
        try check(try checkFor(policy(3, ["percent": 100])) == selected, "Wrong full release")
        try check(try checkFor(policy(4, ["paused": true])) == nil, "Paused rollout offered an update")
        try check(try checkFor(next) == nil, "Older policy reversed pause")
        try check(try checkFor(Data()) == nil, "Bad signature bypassed pause")
        try rejects("Sequence was reused") { _ = try checkFor(policy(4)) }
        try check(try checkFor(policy(5, ["percent": 100, "blocked": ["0.8.6"]]))?.version == "0.8.5", "Block ignored")
        try check(try checkFor(nil, version: "0.8.6", build: 274) == nil, "Fallback would downgrade")
        try check(try checkFor(nil, version: "0.8.4", build: 275) == nil, "Build number was allowed to decrease")
        try check(try checkFor(policy(6, ["blocked": ["0.8.5", "0.8.6"]])) == nil, "Blocked fallback offered")
        try rejects("Expired policy survived outage") { _ = try checkFor(nil, at: 300) }
        try rejects("Expired watermark rolled back") { _ = try checkFor(policy(1, ["expiresAt": 500]), at: 300) }
        let fixed: [String: Any] = ["version": "0.8.7", "build": 275, "manifestSHA256": UpdateRollout.digest(manifest)]
        let recovery = try policy(7, ["issuedAt": 300, "expiresAt": 500, "percent": 100, "candidate": fixed])
        try check(try checkFor(recovery, at: 301, version: "0.8.6", build: 274)?.version == "0.8.7", "Recovery failed")
        try check(try Data(contentsOf: root.appendingPathComponent("rollout.seed")) == seed, "Seed changed")
    }
}
