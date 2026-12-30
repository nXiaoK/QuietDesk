import Foundation
import Darwin
import CryptoKit
import QuietDeskCore
import Security

private struct CredentialCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func require(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw CredentialCheckFailure(message) }
}

private func expectFailure(_ body: () throws -> Void) throws {
    do {
        try body()
    } catch is DeskError { return }
    throw CredentialCheckFailure("Unsafe or invalid storage was accepted")
}

private func testKey(_ digit: Character = "A") throws -> PairingKey {
    try PairingKey(code: String(repeating: String(digit), count: 64))
}

private func installationBinding(_ account: UUID, _ installation: UUID, server: String = "https://one.example") throws -> AccountInstallationBinding {
    let data = try JSONEncoder().encode(["account": account.uuidString, "installation": installation.uuidString, "serverURL": server])
    return try JSONDecoder().decode(AccountInstallationBinding.self, from: data)
}

private func permissions(_ url: URL) throws -> Int {
    (try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? NSNumber)?.intValue ?? -1
}

private final class RelaySecretsFixture: MobileRelaySecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private let rejected: Data
    private var items: [String: Data] = [:]

    init(rejected: Data) { self.rejected = rejected }

    var count: Int { lock.withLock { items.count } }

    func saveAccessKey(_ data: Data, for account: String) throws {
        guard data != rejected else { throw DeskError.invalid("Injected relay key write failure") }
        lock.withLock { items[account] = data }
    }

    func loadAccessKey(for account: String) -> Data? { lock.withLock { items[account] } }

    func deleteAccessKey(for account: String) { lock.withLock { items[account] = nil } }
}

private func launchWorker(_ arguments: [String]) throws -> Process {
    let process = Process()
    process.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
    process.arguments = arguments
    try process.run()
    return process
}

@main
private struct CredentialStoreChecks {
    @MainActor
    static func main() throws {
        if CommandLine.arguments.count > 2 {
            let store = LocalCredentialStore(directory: URL(fileURLWithPath: CommandLine.arguments[2], isDirectory: true))
            if CommandLine.arguments[1] == "--worker" {
                let worker = CommandLine.arguments[3]
                for index in 0..<20 {
                    try store.save(testKey(), account: "process.\(worker).\(index)")
                }
                return
            }
            if CommandLine.arguments[1] == "--write-failure" {
                var limit = rlimit()
                guard getrlimit(RLIMIT_FSIZE, &limit) == 0 else { exit(2) }
                limit.rlim_cur = 16
                guard setrlimit(RLIMIT_FSIZE, &limit) == 0 else { exit(2) }
                signal(SIGXFSZ, SIG_IGN)
                try expectFailure { try store.save(testKey("B")) }
                return
            }
        }

        var passed = 0, failed = 0
        run("unattended password validates six digits, uses a salted verifier, expires and locks out") { _ in
            let pin = String(format: "%06d", 42)
            let wrong = String(repeating: "9", count: 6)
            try require(UnattendedPassword.valid(pin) && !UnattendedPassword.valid("１２３４５６"), "Invalid digit validation")
            let salt = Data(repeating: 1, count: 32)
            let verifier = try UnattendedPassword.derive(pin, salt: salt)
            try require(try UnattendedPassword.derive(pin, salt: Data(repeating: 2, count: 32)) != verifier,
                        "Verifier did not depend on the salt")
            let start = Date()
            let expiry = start.addingTimeInterval(600)
            let policy = UnattendedPassword.Policy(salt: salt, verifier: verifier, expiresAt: expiry)
            let store = UnattendedPassword()
            let peer = UUID()
            try require(policy.isCurrent(at: start) && !policy.isCurrent(at: expiry), "Expiry boundary was not enforced")
            try require(try store.verify("", peer: peer, policy: policy, now: start) == "unattended_pin_required",
                        "Capability probe did not request the password")
            for _ in 0..<4 {
                try require(try store.verify(wrong, peer: peer, policy: policy, now: start) == "unattended_pin_invalid",
                            "Incorrect password was not rejected")
            }
            try require(try store.verify(wrong, peer: peer, policy: policy, now: start) == "unattended_pin_locked",
                        "Incorrect password did not lock the peer")
            try require(try store.verify(pin, peer: peer, policy: policy, now: start) == "unattended_pin_locked",
                        "Correct password bypassed the lock")
            try require(try store.verify(pin, peer: UUID(), policy: policy, now: start) == nil,
                        "Correct password from another peer was denied")
            let known = UUID()
            var remembering = policy
            remembering.verifiedPeers = [known]
            try require(try store.verify("", peer: known, policy: remembering, now: start) == nil,
                        "A device that already entered the password was asked again")
            try require(try store.verify("", peer: UUID(), policy: remembering, now: start) == "unattended_pin_required",
                        "A device that never entered the password was let in")
            try require(try store.verify("", peer: known, policy: policy, now: start) == "unattended_pin_required",
                        "A new password kept the devices remembered for the old one")
            try require(try store.verify("", peer: known, policy: remembering, now: expiry) == "denied",
                        "A remembered device outlived the password expiry")
            let oldData = try JSONSerialization.data(withJSONObject: [
                "salt": salt.base64EncodedString(), "verifier": verifier.base64EncodedString(),
                "remembered": [known.uuidString]
            ])
            let old = try JSONDecoder().decode(UnattendedPassword.Policy.self, from: oldData)
            try require(try store.verify("", peer: known, policy: old, now: start) == "unattended_pin_required",
                        "A legacy in-person approval substituted for the password")
            try require(try store.verify(pin, peer: known, policy: old, now: start) == nil,
                        "Upgrading discarded the owner's existing password")
            for _ in 0..<7 { _ = try store.verify(wrong, peer: UUID(), policy: policy, now: start) }
            try require(try store.verify("", peer: known, policy: remembering, now: start) == nil,
                        "Other devices' failures locked out a remembered device")
            try require(try store.verify(pin, peer: UUID(), policy: policy, now: start) == "unattended_pin_locked",
                        "Switching peer IDs bypassed the global lock")
            try require(try store.verify(pin, peer: peer, policy: policy, now: start.addingTimeInterval(300)) == nil,
                        "Lockout did not expire")
            try require(try store.verify(pin, peer: peer, policy: policy, now: expiry) == "denied",
                        "Expired policy still accepted the correct password")
        }
        run("unattended password is kept in a private file, survives restart and stays removed") { folder in
            let owner = try installationBinding(UUID(), UUID())
            let other = try installationBinding(UUID(), owner.installation)
            let pin = String(format: "%06d", 271828)
            let store = UnattendedPassword(directory: folder, readsLegacyKeychain: false)
            try require(try store.load(owner) == nil, "A password existed before one was set")
            do { try store.save("12345", expiresAt: nil, for: owner); throw CredentialCheckFailure("A five-digit password was saved") }
            catch let error as CredentialCheckFailure { throw error } catch {}
            try store.save(pin, expiresAt: nil, for: owner)
            let file = folder.appendingPathComponent("unattended-password.json")
            let mode = try FileManager.default.attributesOfItem(atPath: file.path)[.posixPermissions] as? NSNumber
            try require(mode?.intValue == 0o600, "The password file is readable by other users")
            try require(!String(decoding: try Data(contentsOf: file), as: UTF8.self).contains(pin), "The password was stored in the clear")
            let reopened = UnattendedPassword(directory: folder, readsLegacyKeychain: false)
            guard let policy = try reopened.load(owner) else { throw CredentialCheckFailure("The password did not survive a restart") }
            try require(try reopened.verify(pin, peer: UUID(), policy: policy) == nil, "The saved password was not accepted")
            try require(try reopened.load(other) == nil, "Another account saw this account's password")
            try reopened.remove(owner)
            try require(try UnattendedPassword(directory: folder, readsLegacyKeychain: false).load(owner) == nil,
                        "A removed password came back")
            try Data("{".utf8).write(to: file)
            do { _ = try reopened.load(owner); throw CredentialCheckFailure("A damaged password file was read as no password") }
            catch let error as CredentialCheckFailure { throw error } catch {}
        }
        run("account unlock passwords survive reconnect and belong to one target and login") { folder in
            let owner = try installationBinding(UUID(), UUID())
            let peer = UUID()
            let target = UnlockPasswordBinding.account(owner: owner, peer: peer)
            let store = LocalCredentialStore(directory: folder, filename: "session-secrets.json", holdsPairingCodes: false)
            let password = UUID().uuidString
            try target.save(password, in: store)
            let reopened = LocalCredentialStore(directory: folder, filename: "session-secrets.json", holdsPairingCodes: false)
            try require(try UnlockPasswordBinding.account(owner: owner, peer: peer).password(in: reopened) == password,
                        "A fresh connection to the account device lost its password")
            let otherOwners = [try installationBinding(owner.account, UUID()),
                               try installationBinding(UUID(), owner.installation),
                               try installationBinding(owner.account, owner.installation, server: "https://two.example")]
            for other in otherOwners {
                try require(try UnlockPasswordBinding.account(owner: other, peer: peer).password(in: reopened) == nil,
                            "A different server, viewer installation or account could read the unlock password")
            }
            try require(try UnlockPasswordBinding.account(owner: owner, peer: UUID()).password(in: reopened) == nil,
                        "Another account device could read the unlock password")
        }
        run("paired unlock credentials retain their legacy format and pairing-key binding") { folder in
            let store = LocalCredentialStore(directory: folder, filename: "session-secrets.json", holdsPairingCodes: false)
            let record = UUID(), key = try testKey()
            let password = UUID().uuidString
            let fingerprint = SHA256.hash(data: key.data).map { String(format: "%02x", $0) }.joined()
            let legacy = try JSONEncoder().encode(["key": fingerprint, "password": password])
            try store.saveSecret(String(decoding: legacy, as: UTF8.self), account: "unlock." + record.uuidString.lowercased())
            let paired = UnlockPasswordBinding.paired(record: record, key: key)
            try require(try paired.password(in: store) == password, "The existing paired unlock password no longer opens")
            try require(try UnlockPasswordBinding.paired(record: record, key: testKey("B")).password(in: store) == nil,
                        "Re-pairing a reused record disclosed the previous password")
        }
        run("unattended grants survive restart and are device-scoped, expiring and revocable") { folder in
            let device = UnattendedGrant.Device(server: "https://one.example", account: UUID(), peer: UUID())
            let other = UnattendedGrant.Device(server: "https://two.example", account: device.account, peer: device.peer)
            let expiry = Date().addingTimeInterval(60)
            let store = UnattendedGrantStore(directory: folder)
            let scope = UnattendedGrant.Folder(path: "/Users/fixture/shared", read: true, write: false)
            try store.save(device, folder: scope, terminalPort: 22, expiresAt: expiry)
            let reopened = UnattendedGrantStore(directory: folder)
            let grant = try reopened.load(device)
            try require(grant?.folder == scope && grant?.terminalPort == 22, "Grant was not persisted")
            try require(try reopened.load(other) == nil, "Grant crossed its server scope")
            try require(reopened.permits(grant!.id, for: device) && !reopened.permits(grant!.id, for: device, at: expiry),
                        "Grant did not expire")
            try reopened.save(device, folder: nil, terminalPort: nil, expiresAt: nil)
            try require(!reopened.permits(grant!.id, for: device), "Revocation left the active grant valid")
            try require(try UnattendedGrantStore(directory: folder).load(device)?.restrictFiles == true,
                        "A revoked scope returned to unrestricted file access")
        }
        run("mobile legacy absolute DNS key survives restart and rotates into the canonical slot") { folder in
            let endpoint = try RelayEndpoint(address: "relay.example:5909")
            let old = try testKey("A"), new = try testKey("B")
            let settings = folder.appendingPathComponent("relay_nodes.json")
            let secrets = RelaySecretsFixture(rejected: Data())
            let account = endpoint.credentialAccount(legacyAbsoluteDNS: true)
            let version = UUID()
            try secrets.saveAccessKey(old.data, for: account + "." + version.uuidString)
            let node: [String: Any] = ["endpoint": ["host": "relay.example.", "port": 5909],
                                       "peerAssist": "automatic", "customName": "Old relay"]
            try JSONSerialization.data(withJSONObject: ["nodes": [node], "keyVersions": [account: version.uuidString]]).write(to: settings)
            let store = MobileRelayStore(directory: folder, secrets: secrets)
            try require(store.loadAccessKeyData(for: endpoint) == old.data, "Old DNS key was lost")
            try store.setEnabled(false, reviewed: store.offlineRevision(endpoint)!)
            let reopened = MobileRelayStore(directory: folder, secrets: secrets)
            try reopened.setEnabled(true, reviewed: reopened.offlineRevision(endpoint)!)
            try require(reopened.loadAccessKeyData(for: endpoint) == old.data, "Metadata write broke old DNS slot")
            try reopened.upsert(endpoint: endpoint, accessKeyHex: new.code)
            try require(secrets.count == 1 && reopened.nodes().count == 1 &&
                        reopened.loadAccessKeyData(for: endpoint) == new.data, "Old DNS slot did not rotate")
        }

        run("mobile relay key and metadata commit together") { folder in
            struct LegacySettings: Encodable { let nodes: [MobileRelayNodeRecord] }

            let endpoint = try RelayEndpoint(address: "relay.example:5909")
            let old = try testKey("A"), new = try testKey("B"), rejected = try testKey("C")
            let settings = folder.appendingPathComponent("relay_nodes.json")
            let oldNode = MobileRelayNodeRecord(endpoint: endpoint, customName: "Old relay")
            let secrets = RelaySecretsFixture(rejected: rejected.data)
            try secrets.saveAccessKey(old.data, for: endpoint.credentialAccount)
            try JSONEncoder().encode(LegacySettings(nodes: [oldNode])).write(to: settings)
            let store = MobileRelayStore(directory: folder, secrets: secrets)
            try require(store.loadAccessKeyData(for: endpoint) == old.data, "Legacy relay key was not read")

            try expectFailure { _ = try store.upsert(endpoint: endpoint, customName: "Rejected", accessKeyHex: rejected.code) }
            try require(store.nodes() == [oldNode] && store.loadAccessKeyData(for: endpoint) == old.data,
                        "Failed Keychain write replaced the old configuration")

            let backup = folder.appendingPathComponent("relay_nodes.backup")
            try FileManager.default.moveItem(at: settings, to: backup)
            try FileManager.default.createDirectory(at: settings, withIntermediateDirectories: false)
            try require((try? store.upsert(endpoint: endpoint, customName: "Failed", accessKeyHex: new.code)) == nil,
                        "Settings failure was not reported")
            try require(secrets.count == 1 && store.nodes() == [oldNode] && store.loadAccessKeyData(for: endpoint) == old.data,
                        "Failed settings write left a staged key or replaced the old configuration")
            try require((try? store.remove(endpoint)) == nil && store.nodes() == [oldNode] && secrets.count == 1,
                        "Failed removal changed the existing configuration")
            try FileManager.default.removeItem(at: settings)
            try FileManager.default.moveItem(at: backup, to: settings)

            let replacement = try store.upsert(endpoint: endpoint, customName: "New relay", accessKeyHex: new.code)
            let reopened = MobileRelayStore(directory: folder, secrets: secrets)
            try require(reopened.nodes() == [replacement] && reopened.loadAccessKeyData(for: endpoint) == new.data,
                        "Reopened settings did not use the committed key")
            try require(secrets.count == 1 && secrets.loadAccessKey(for: endpoint.credentialAccount) == nil,
                        "Committed settings did not retire the old key")
            try reopened.remove(endpoint)
            try require(MobileRelayStore(directory: folder, secrets: secrets).nodes().isEmpty && secrets.count == 0,
                        "Successful removal retained the manual node or key")
        }

        func run(_ name: String, _ body: (URL) throws -> Void) {
            do {
                guard let resolved = realpath(FileManager.default.temporaryDirectory.path, nil) else {
                    throw CredentialCheckFailure("Cannot resolve the temporary fixture directory")
                }
                let temporaryDirectory = URL(fileURLWithPath: String(cString: resolved), isDirectory: true)
                free(resolved)
                let folder = temporaryDirectory.appendingPathComponent("quietdesk-credentials-" + UUID().uuidString,
                                                                        isDirectory: true)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false,
                                                        attributes: [.posixPermissions: 0o700])
                defer { try? FileManager.default.removeItem(at: folder) }
                try body(folder)
                passed += 1; print("PASS \(name)")
            } catch {
                failed += 1; print("FAIL \(name): \(error)")
            }
        }

        run("Bundle-specific data folders preserve production paths") { _ in
            try require(AppDataLocation.folderName(bundleIdentifier: nil) == "QuietDesk", "Unbundled path changed")
            try require(AppDataLocation.folderName(bundleIdentifier: "local.quietdesk.app") == "QuietDesk", "Production path changed")
            try require(AppDataLocation.folderName(bundleIdentifier: "") == "QuietDesk", "Empty bundle path changed")
            try require(AppDataLocation.folderName(bundleIdentifier: "local.quietdesk.preview") == "QuietDesk-local.quietdesk.preview", "Preview is not isolated")
            try require(AppDataLocation.folderName(bundleIdentifier: "preview/a b") == "QuietDesk-preview_a_b", "Unsafe path characters survived")
        }

        run("Empty storage and absent removal preserve unrelated files") { folder in
            let marker = folder.appendingPathComponent("existing-metadata.json")
            let original = Data("unchanged metadata".utf8)
            try original.write(to: marker)
            let directory = folder.appendingPathComponent("Credentials", isDirectory: true)
            let store = LocalCredentialStore(directory: directory)
            try require(try store.load() == nil, "New storage invented a host key")
            try store.remove()
            try require(!FileManager.default.fileExists(atPath: directory.appendingPathComponent("pairing-codes.json").path),
                        "Absent removal created a credential document")
            try require(try Data(contentsOf: marker) == original, "Unrelated metadata changed")
        }

        run("Host and remote codes persist independently across store instances") { folder in
            let store = LocalCredentialStore(directory: folder)
            try store.save(testKey())
            try store.save(testKey("B"), account: "remote.device")
            try store.save(testKey("C"), account: "../literal-account")
            let reopened = LocalCredentialStore(directory: folder)
            try require(try reopened.load()?.code == testKey().code, "Host code did not persist")
            try require(try reopened.load(account: "remote.device")?.code == testKey("B").code,
                        "Remote code did not persist")
            try require(try reopened.load(account: "../literal-account")?.code == testKey("C").code,
                        "Account name was interpreted as a filesystem path")
            try reopened.remove(account: "remote.device")
            try require(try store.load(account: "remote.device") == nil, "Removal retained the remote code")
            try require(try store.load()?.code == testKey().code, "Remote removal lost the host code")
            try store.remove()
            try require(try reopened.load(account: "../literal-account") != nil, "Host removal lost another code")
        }

        run("Saves and removals clean only stale regular pairing temp files") { folder in
            let store = LocalCredentialStore(directory: folder)
            try store.save(testKey())
            for removing in [false, true] {
                let stale = folder.appendingPathComponent(".pairing-" + UUID().uuidString + ".tmp")
                let similar = folder.appendingPathComponent(".pairing-00000000-0000-0000-0000-00000000000G.tmp")
                let link = folder.appendingPathComponent(".pairing-" + UUID().uuidString + ".tmp")
                let directory = folder.appendingPathComponent(".pairing-" + UUID().uuidString + ".tmp")
                let target = folder.appendingPathComponent("target-" + UUID().uuidString)
                let original = Data("preserved fixture".utf8)
                try original.write(to: stale)
                try original.write(to: similar)
                try original.write(to: target)
                try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                if removing { try store.remove() } else { try store.save(testKey()) }
                try require(!FileManager.default.fileExists(atPath: stale.path), "Stale pairing temp file survived")
                try require(try Data(contentsOf: similar) == original, "A similar non-UUID filename was removed")
                try require(try FileManager.default.destinationOfSymbolicLink(atPath: link.path) == target.path,
                            "A pairing temp symlink was removed")
                try require(try Data(contentsOf: target) == original, "A pairing temp symlink target was changed")
                try require(FileManager.default.fileExists(atPath: directory.path), "A pairing temp directory was removed")
            }
        }

        run("Storage is explicitly plaintext JSON with private directory, document and lock permissions") { folder in
            let directory = folder.appendingPathComponent("Credentials", isDirectory: true)
            let store = LocalCredentialStore(directory: directory)
            try store.save(testKey())
            let file = directory.appendingPathComponent("pairing-codes.json")
            let data = try Data(contentsOf: file)
            let json = try JSONSerialization.jsonObject(with: data) as? [String: Any]
            try require(json?["version"] as? Int == 1, "Document version is missing")
            try require((json?["codes"] as? [String: String])?["host"] == testKey().code,
                        "Storage format does not match the stated plaintext format")
            try require(try permissions(directory) == 0o700, "Credential directory is not 0700")
            try require(try permissions(file) == 0o600, "Credential document is not 0600")
            try require(try permissions(directory.appendingPathComponent(".lock")) == 0o600,
                        "Credential lock is not 0600")
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: directory.path)
            try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
            _ = try store.load()
            try require(try permissions(directory) == 0o700 && permissions(file) == 0o600,
                        "Existing storage permissions were not tightened")
        }

        run("Damaged JSON and invalid account values reject reads, saves and removals without replacement") { folder in
            let store = LocalCredentialStore(directory: folder)
            let file = folder.appendingPathComponent("pairing-codes.json")
            for invalid in [Data("broken JSON".utf8), Data("{\"version\":1,\"codes\":{\"other\":\"invalid\"}}".utf8)] {
                try invalid.write(to: file)
                try expectFailure { _ = try store.load() }
                try expectFailure { try store.save(testKey()) }
                try expectFailure { try store.remove(account: "other") }
                try require(try Data(contentsOf: file) == invalid, "Damaged storage was replaced")
            }
        }

        run("Unknown versions reject mutations and retain their exact original data") { folder in
            let file = folder.appendingPathComponent("pairing-codes.json")
            let data = try JSONSerialization.data(withJSONObject: ["version": 99, "codes": ["host": testKey().code]])
            try data.write(to: file)
            let store = LocalCredentialStore(directory: folder)
            try expectFailure { _ = try store.load() }
            try expectFailure { try store.save(testKey("B")) }
            try expectFailure { try store.remove() }
            try require(try Data(contentsOf: file) == data, "Unknown-version data was overwritten")
        }

        run("Credential and lock symlinks cannot read or modify their external targets") { folder in
            for name in ["pairing-codes.json", ".lock"] {
                let directory = folder.appendingPathComponent(name + "-store", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                let target = folder.appendingPathComponent(name + "-target")
                let original = Data("external target".utf8)
                try original.write(to: target)
                try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent(name), withDestinationURL: target)
                let store = LocalCredentialStore(directory: directory)
                try expectFailure { _ = try store.load() }
                try expectFailure { try store.save(testKey()) }
                try expectFailure { try store.remove() }
                try require(try Data(contentsOf: target) == original, "Symlink target changed")
            }
        }

        run("Symlink directory components and non-directory storage paths are rejected") { folder in
            let target = folder.appendingPathComponent("target", isDirectory: true)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let link = folder.appendingPathComponent("link", isDirectory: true)
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)
            for directory in [link, link.appendingPathComponent("nested", isDirectory: true)] {
                try expectFailure { try LocalCredentialStore(directory: directory).save(testKey()) }
            }
            try require(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty,
                        "Directory symlink was followed")
            let occupied = folder.appendingPathComponent("file")
            try Data("original".utf8).write(to: occupied)
            try expectFailure { try LocalCredentialStore(directory: occupied).save(testKey()) }
        }

        run("Non-regular documents and locks fail promptly without blocking") { folder in
            for name in ["pairing-codes.json", ".lock"] {
                for kind in ["directory", "fifo"] {
                    let directory = folder.appendingPathComponent(name + "-" + kind, isDirectory: true)
                    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                    let item = directory.appendingPathComponent(name)
                    if kind == "directory" {
                        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
                    } else {
                        try require(mkfifo(item.path, mode_t(0o600)) == 0, "Could not create FIFO fixture")
                    }
                    let store = LocalCredentialStore(directory: directory)
                    try expectFailure { _ = try store.load() }
                    try expectFailure { try store.save(testKey()) }
                }
            }
        }

        run("Hard-linked documents and locks are rejected without changing external files") { folder in
            for name in ["pairing-codes.json", ".lock"] {
                let directory = folder.appendingPathComponent(name + "-store", isDirectory: true)
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                let target = folder.appendingPathComponent(name + "-target")
                let original = Data("external hard link".utf8)
                try original.write(to: target)
                try FileManager.default.linkItem(at: target, to: directory.appendingPathComponent(name))
                try expectFailure { try LocalCredentialStore(directory: directory).save(testKey()) }
                try require(try Data(contentsOf: target) == original, "Hard-linked external file changed")
            }
        }

        run("Concurrent instances preserve all accounts") { folder in
            let failures = NSMutableArray()
            let lock = NSLock()
            DispatchQueue.concurrentPerform(iterations: 80) { index in
                do { try LocalCredentialStore(directory: folder).save(testKey(), account: "thread.\(index)") }
                catch { lock.lock(); failures.add(error); lock.unlock() }
            }
            try require(failures.count == 0, "A concurrent save failed: \(failures)")
            let store = LocalCredentialStore(directory: folder)
            for index in 0..<80 {
                try require(try store.load(account: "thread.\(index)")?.code == testKey().code,
                            "A concurrent instance lost another account")
            }
        }

        run("Concurrent processes preserve all accounts through atomic replacements") { folder in
            var processes: [Process] = []
            for worker in 0..<8 {
                processes.append(try launchWorker(["--worker", folder.path, String(worker)]))
            }
            for process in processes { process.waitUntilExit() }
            for process in processes {
                try require(process.terminationReason == .exit && process.terminationStatus == 0,
                            "A concurrent worker failed")
            }
            let store = LocalCredentialStore(directory: folder)
            for worker in 0..<8 {
                for index in 0..<20 {
                    try require(try store.load(account: "process.\(worker).\(index)")?.code == testKey().code,
                                "A concurrent process lost another account")
                }
            }
        }

        run("Partial write failure preserves the previous value and removes temporary files") { folder in
            let store = LocalCredentialStore(directory: folder)
            try store.save(testKey())
            let file = folder.appendingPathComponent("pairing-codes.json")
            let original = try Data(contentsOf: file)
            let process = try launchWorker(["--write-failure", folder.path])
            process.waitUntilExit()
            try require(process.terminationReason == .exit && process.terminationStatus == 0,
                        "Controlled write failure did not report failure")
            try require(try Data(contentsOf: file) == original && store.load()?.code == testKey().code,
                        "A failed save damaged the previous value")
            let files = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            try require(Set(files) == Set(["pairing-codes.json", ".lock"]), "A failed save leaked a temporary file")
        }

        run("Re-entering a code retains the selected duplicate record's identity and quality") { _ in
            let first = ConnectionRecord(address: "device.local", port: 5900, name: "First")
            let selected = ConnectionRecord(address: "device.local", port: 5900, name: "Selected",
                                            videoSettings: .highest)
            let records = [first, selected]
            let matched = ConnectionStore.matching(records, address: "DEVICE.local", port: 5900,
                                                   preferredID: selected.id)
            try require(matched?.id == selected.id && matched?.videoSettings == .highest,
                        "Re-entry selected a different duplicate or discarded its quality")
            try require(ConnectionStore.matching(records, address: "device.local", port: 5900)?.id == first.id,
                        "Matching without selection changed the previous first-match behavior")
        }

        run("Changing the selected route cannot reuse that record's identity") { _ in
            let old = ConnectionRecord(address: "old.local", port: 5900, name: "Old")
            let other = ConnectionRecord(address: "new.local", port: 5900, name: "Other")
            try require(ConnectionStore.matching([old], address: "new.local", port: 5900,
                                                  preferredID: old.id) == nil,
                        "An address change reused the old record")
            try require(ConnectionStore.matching([old], address: "old.local", port: 5901,
                                                  preferredID: old.id) == nil,
                        "A port change reused the old record")
            try require(ConnectionStore.matching([old, other], address: "new.local", port: 5900,
                                                  preferredID: old.id)?.id == other.id,
                        "A stale selection prevented matching the actual new route")
        }

        run("Legacy connection metadata retains identity without quality or secret fields") { _ in
            let id = UUID()
            let data = try JSONSerialization.data(withJSONObject: [["id": id.uuidString, "address": "legacy.local",
                "port": 5900, "name": "Legacy", "lastConnected": 0]])
            let records = try JSONDecoder().decode([ConnectionRecord].self, from: data)
            try require(records.count == 1 && records[0].id == id && records[0].videoSettings == nil,
                        "Legacy metadata without quality no longer decodes")
            let encoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(records)) as? [[String: Any]]
            try require(encoded?.first.map { Set($0.keys) } == Set(["id", "address", "port", "name", "lastConnected"]),
                        "Connection metadata gained secret or unexpected fields")
        }

        run("Mobile records keep the previous credentials until the new metadata commits") { folder in
            let directory = folder.appendingPathComponent("devices"), moved = folder.appendingPathComponent("backup")
            let file = directory.appendingPathComponent("devices.json")
            let id = UUID(), identity = UUID()
            let original = try JSONSerialization.data(withJSONObject: [
                "viewerDeviceID": identity.uuidString, "tcpOnlyRecordIDs": [id.uuidString],
                "records": [["id": id.uuidString, "address": "legacy.local", "port": 5900, "name": "Legacy", "lastConnected": 0]]
            ])
            let fm = FileManager.default
            try fm.createDirectory(at: directory, withIntermediateDirectories: true)
            try original.write(to: file)
            let secrets = InMemoryMobileSecretStore()
            let old = try testKey(), replacement = try testKey("B")
            try secrets.savePairingCode(old.code, for: id)
            let store = MobileDeviceStore(directory: directory, secrets: secrets)
            try require(store.localIdentity.id == identity && store.isTCPOnly(id) && store.loadPairingCode(for: id) == old.code,
                        "The legacy metadata or credential did not load")

            func blockWrites(_ body: () throws -> Void) throws {
                try fm.moveItem(at: directory, to: moved)
                try Data().write(to: directory)
                defer {
                    try? fm.removeItem(at: directory)
                    try? fm.moveItem(at: moved, to: directory)
                }
                try body()
            }
            func expectWriteFailure(_ body: () throws -> Void) throws {
                do { try body() } catch is CocoaError { return }
                throw CredentialCheckFailure("A write to a blocked path succeeded")
            }
            try blockWrites {
                try expectWriteFailure { try store.upsert(id: id, address: "other.local", port: 5901, name: "Other", code: replacement.code) }
                try expectWriteFailure { try store.remove(id) }
            }
            try require(try Data(contentsOf: file) == original && store.records().first?.name == "Legacy" &&
                        store.loadPairingCode(for: id) == old.code, "Failed writes changed the record or its pairing code")
            _ = try store.upsert(id: id, address: "legacy.local", port: 5900, name: "Renamed", code: replacement.code)
            let reopened = MobileDeviceStore(directory: directory, secrets: secrets)
            try require(reopened.localIdentity.id == identity && reopened.records().first?.name == "Renamed" &&
                        reopened.loadPairingCode(for: id) == replacement.code && secrets.loadPairingCode(for: id) == nil,
                        "Restart did not resolve the new code or the old code was not retired")
            _ = try reopened.upsert(id: id, address: "legacy.local", port: 5900, name: "", code: "")
            let grant = ApprovedConnectionCredential(id: UUID(), key: old)
            try reopened.saveApprovedConnection(grant, for: id)
            try blockWrites {
                try expectWriteFailure { try reopened.upsert(id: id, address: "other.local", port: 5901, name: "", code: "") }
                try expectWriteFailure { try reopened.upsert(id: id, address: "legacy.local", port: 5900, name: "", code: replacement.code) }
            }
            let restored = MobileDeviceStore(directory: directory, secrets: secrets)
            try require(restored.records().first?.address == "legacy.local" && restored.loadApprovedConnection(for: id)?.id == grant.id &&
                        restored.loadPairingCode(for: id) == nil, "Failed writes retired the valid approval or activated a new code")
        }

        run("Mobile records preserve corrupted metadata and keep a first-launch identity across restarts") { folder in
            let directory = folder.appendingPathComponent("devices")
            let secrets = InMemoryMobileSecretStore()
            let first = MobileDeviceStore(directory: directory, secrets: secrets)
            let restarted = MobileDeviceStore(directory: directory, secrets: secrets)
            try require(first.loadError == nil && restarted.loadError == nil && first.localIdentity.id == restarted.localIdentity.id,
                        "A first-launch identity did not survive reopening the store")
            let file = directory.appendingPathComponent("devices.json")
            let invalid = Data("{bad".utf8)
            try invalid.write(to: file)
            let blocked = MobileDeviceStore(directory: directory, secrets: secrets)
            guard let error = blocked.loadError, error is DecodingError else { throw CredentialCheckFailure("Corruption was not reported") }
            do {
                try blocked.upsert(address: "legacy.local", port: 5900, name: "New", code: testKey().code)
                throw CredentialCheckFailure("A damaged store accepted a write")
            } catch is DecodingError {}
            try require(try Data(contentsOf: file) == invalid, "Reading or attempting to update a damaged store overwrote it")
        }

        run("Session secrets live in their own private file and leave the pairing-code file readable by older versions") { folder in
            let codes = LocalCredentialStore(directory: folder)
            let secrets = LocalCredentialStore(directory: folder, filename: "session-secrets.json", holdsPairingCodes: false)
            try codes.save(testKey())
            try secrets.saveSecret("pass word £1", account: "unlock.device")
            try require(try secrets.loadSecret(account: "unlock.device") == "pass word £1", "Secret did not persist")
            let pairing = try JSONSerialization.jsonObject(with: Data(contentsOf: folder.appendingPathComponent("pairing-codes.json"))) as? [String: Any]
            try require((pairing?["codes"] as? [String: String]) == ["host": testKey().code], "A secret reached the pairing-code file")
            try require(try permissions(folder.appendingPathComponent("session-secrets.json")) == 0o600, "Secret file is not private")
            try require(try codes.load()?.code == testKey().code, "Pairing code changed beside the secret")
            try expectFailure { try secrets.saveSecret("", account: "unlock.empty") }
            try expectFailure { try secrets.saveSecret(String(repeating: "x", count: LocalCredentialStore.maximumSecretLength + 1), account: "unlock.long") }
            try secrets.remove(account: "unlock.device")
            try require(try secrets.loadSecret(account: "unlock.device") == nil, "Secret removal kept the value")
            try require(try codes.load()?.code == testKey().code, "Secret removal touched the pairing code")
        }

        run("Host approves distinct device credentials, persists them, and revokes just the selected device") { folder in
            let pairingCodes = LocalCredentialStore(directory: folder)
            try pairingCodes.save(testKey())
            let firstID = UUID(), secondID = UUID()
            let store = ApprovedConnectionStore(directory: folder)
            try require(try store.credential(for: firstID) == nil, "A device was trusted before approval")
            let firstKey = try store.approve(id: firstID, name: "Phone")
            let secondKey = try store.approve(id: secondID, name: "Tablet")
            try require(firstKey.data != secondKey.data && firstKey.code != testKey().code, "A device reused another credential")

            let reopened = ApprovedConnectionStore(directory: folder)
            try require(try reopened.credential(for: firstID)?.data == firstKey.data, "Device trust did not persist")
            try require(Set(try reopened.devices().map(\.id)) == [firstID, secondID], "The approved device list lost a device")
            try require(try permissions(folder.appendingPathComponent("approved-connections.json")) == 0o600, "Device credentials are not private")
            try reopened.revoke(id: firstID)
            try require(try store.credential(for: firstID) == nil, "Another store reader retained revoked trust")
            try require(try store.credential(for: secondID)?.data == secondKey.data, "Revocation affected another device")
            try require(try pairingCodes.load()?.code == testKey().code, "Approval or revocation changed the manually shared code")
        }

        run("Mobile account storage only creates missing keys and reads the winner of a duplicate add") { _ in
            let stored = Data(repeating: 1, count: 32)
            var reads = 0, adds = 0
            let loaded = try MobileAccountStorageKey.loadOrCreate(read: {
                reads += 1
                return reads == 1 ? (errSecItemNotFound, nil) : (errSecSuccess, stored)
            }, add: { _ in
                adds += 1
                return errSecDuplicateItem
            })
            try require(reads == 2 && adds == 1 && loaded == stored, "A concurrent creator's key was not used")
            var created: Data?
            let generated = try MobileAccountStorageKey.loadOrCreate(read: { (errSecItemNotFound, nil) }, add: {
                created = $0
                return errSecSuccess
            })
            try require(created == generated && generated.count == 32, "The newly stored key was not used")
        }

        run("Mobile account storage never replaces a key on failed reads or malformed data") { _ in
            var adds = 0
            for status in [errSecInteractionNotAllowed, errSecNotAvailable, errSecAuthFailed, errSecSuccess] {
                try expectFailure {
                    _ = try MobileAccountStorageKey.loadOrCreate(read: { (status, Data(count: 31)) }, add: { _ in
                        adds += 1
                        return errSecSuccess
                    })
                }
            }
            try require(adds == 0, "A failed key read attempted to add a new key")
        }

        print("\(passed) credential and re-entry checks passed, \(failed) failed")
        if failed != 0 { exit(1) }
    }
}
