import AppKit
import CommonCrypto
import CryptoKit
import Foundation
import QuietDeskCore
import Security

@MainActor
final class UnattendedPassword {
    struct Policy: Codable {
        let salt: Data
        let verifier: Data
        let expiresAt: Date?
        /// Older policies used `remembered` for both PIN verification and in-person approvals.
        /// Those devices prove the existing PIN once to enter this list.
        var verifiedPeers: [UUID]?

        func remembers(_ peer: UUID) -> Bool { verifiedPeers?.contains(peer) == true }

        func isCurrent(at now: Date = Date()) -> Bool {
            expiresAt.map { $0 > now } ?? true
        }
    }

    static let shared = UnattendedPassword()
    private var failures: [UUID: [Date]] = [:]
    private var allFailures: [Date] = []
    private let interval: TimeInterval = 300

    static func valid(_ pin: String) -> Bool {
        pin.utf8.count == 6 && pin.utf8.allSatisfy { (48...57).contains($0) }
    }

    /// Policies live in a file only this user can read, like the other host credentials. The login keychain
    /// asked for the user's password whenever the app's signature changed, which nobody can answer on an
    /// unattended Mac.
    private struct Document: Codable {
        var policies: [String: Policy] = [:]
        /// Owners whose password was removed here, so a copy left in the keychain is not brought back.
        var revoked: Set<String> = []
    }

    private let file: URL
    private let readsLegacyKeychain: Bool

    init(directory: URL = KeyStore.credentialsDirectory, readsLegacyKeychain: Bool = true) {
        file = directory.appendingPathComponent("unattended-password.json")
        self.readsLegacyKeychain = readsLegacyKeychain
    }

    func load(_ owner: AccountInstallationBinding) throws -> Policy? {
        let name = try account(owner)
        let document = try read()
        if let policy = document.policies[name] {
            guard policy.salt.count == 32, policy.verifier.count == 32 else { throw Self.storageError }
            return policy
        }
        guard readsLegacyKeychain, !document.revoked.contains(name), let policy = try legacyPolicy(owner) else { return nil }
        try? store(policy, for: owner)
        return policy
    }

    /// A password saved by an earlier version. Never asks the user. An item the keychain will not hand over
    /// silently is an error, not a missing password: connections are refused until the owner sets a new one.
    private func legacyPolicy(_ owner: AccountInstallationBinding) throws -> Policy? {
        var query = try key(owner)
        query[kSecReturnData as String] = true
        query[kSecMatchLimit as String] = kSecMatchLimitOne
        query[kSecUseAuthenticationUI as String] = kSecUseAuthenticationUIFail
        var result: CFTypeRef?
        var interactive: DarwinBoolean = true
        let restored = SecKeychainGetUserInteractionAllowed(&interactive) == errSecSuccess
        SecKeychainSetUserInteractionAllowed(false)
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if restored { SecKeychainSetUserInteractionAllowed(interactive.boolValue) }
        if status == errSecItemNotFound { return nil }
        guard status == errSecSuccess, let data = result as? Data,
              let policy = try? JSONDecoder().decode(Policy.self, from: data),
              policy.salt.count == 32, policy.verifier.count == 32 else { throw Self.storageError }
        return policy
    }

    private func read() throws -> Document {
        guard FileManager.default.fileExists(atPath: file.path) else { return Document() }
        do { return try JSONDecoder().decode(Document.self, from: Data(contentsOf: file)) }
        catch { throw Self.storageError }
    }

    private func write(_ document: Document) throws {
        do {
            let manager = FileManager.default
            try manager.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true,
                                        attributes: [.posixPermissions: 0o700])
            let temporary = file.deletingLastPathComponent().appendingPathComponent(".unattended-password-\(UUID().uuidString)")
            guard manager.createFile(atPath: temporary.path, contents: try JSONEncoder().encode(document),
                                     attributes: [.posixPermissions: 0o600]) else { throw Self.storageError }
            guard rename(temporary.path, file.path) == 0 else {
                try? manager.removeItem(at: temporary)
                throw Self.storageError
            }
        } catch { throw Self.storageError }
    }

    func save(_ pin: String, expiresAt: Date?, for owner: AccountInstallationBinding) throws {
        guard Self.valid(pin), expiresAt.map({ $0 > Date() }) ?? true else {
            throw DeskError.invalid(QuietDeskText.text("请输入六位安全密码和有效的到期时间"))
        }
        var salt = Data(count: 32)
        guard salt.withUnsafeMutableBytes({ SecRandomCopyBytes(kSecRandomDefault, $0.count, $0.baseAddress!) }) == errSecSuccess else {
            throw Self.storageError
        }
        try store(Policy(salt: salt, verifier: try Self.derive(pin, salt: salt), expiresAt: expiresAt), for: owner)
    }

    /// Lets `peer` reconnect without the password for as long as this password stays set.
    func remember(_ peer: UUID, policy: Policy, for owner: AccountInstallationBinding) throws {
        guard var stored = try load(owner), stored.salt == policy.salt, stored.verifier == policy.verifier,
              !stored.remembers(peer) else { return }
        stored.verifiedPeers = Array(((stored.verifiedPeers ?? []) + [peer]).suffix(Self.rememberedLimit))
        try store(stored, for: owner)
    }

    static let rememberedLimit = 64

    private func store(_ policy: Policy, for owner: AccountInstallationBinding) throws {
        let name = try account(owner)
        var document = try read()
        document.policies[name] = policy
        document.revoked.remove(name)
        try write(document)
    }

    func remove(_ owner: AccountInstallationBinding) throws {
        let name = try account(owner)
        var document = try read()
        document.policies[name] = nil
        document.revoked.insert(name)
        try write(document)
    }

    func verify(_ pin: String, peer: UUID, policy: Policy, now: Date = Date()) throws -> String? {
        guard policy.isCurrent(at: now) else { return "denied" }
        let cutoff = now.addingTimeInterval(-interval)
        allFailures.removeAll { $0 <= cutoff }
        failures = failures.compactMapValues { attempts in
            let recent = attempts.filter { $0 > cutoff }
            return recent.isEmpty ? nil : recent
        }
        if (failures[peer]?.count ?? 0) >= 5 { return "unattended_pin_locked" }
        // A device that already proved the password is not guessing, so other devices' failures do not lock it out.
        if pin.isEmpty, policy.remembers(peer) { return nil }
        if allFailures.count >= 12 { return "unattended_pin_locked" }
        if pin.isEmpty { return "unattended_pin_required" }
        if Self.valid(pin), try Self.matches(pin, policy: policy) { return nil }
        allFailures.append(now)
        failures[peer, default: []].append(now)
        return allFailures.count >= 12 || failures[peer, default: []].count >= 5 ? "unattended_pin_locked" : "unattended_pin_invalid"
    }

    private static func matches(_ pin: String, policy: Policy) throws -> Bool {
        let candidate = try derive(pin, salt: policy.salt)
        let key = SymmetricKey(data: policy.verifier)
        let message = Data("QuietDesk unattended password v1".utf8)
        let proof = HMAC<SHA256>.authenticationCode(for: message, using: SymmetricKey(data: candidate))
        return HMAC<SHA256>.isValidAuthenticationCode(proof, authenticating: message, using: key)
    }

    static func derive(_ pin: String, salt: Data) throws -> Data {
        var output = Data(count: 32)
        let status = output.withUnsafeMutableBytes { out in
            salt.withUnsafeBytes { salt in
                pin.withCString {
                    CCKeyDerivationPBKDF(CCPBKDFAlgorithm(kCCPBKDF2), $0, pin.utf8.count,
                                         salt.bindMemory(to: UInt8.self).baseAddress, salt.count,
                                         CCPseudoRandomAlgorithm(kCCPRFHmacAlgSHA256), 600_000,
                                         out.bindMemory(to: UInt8.self).baseAddress, out.count)
                }
            }
        }
        guard status == kCCSuccess else { throw storageError }
        return output
    }

    private func account(_ owner: AccountInstallationBinding) throws -> String {
        Data(SHA256.hash(data: try JSONEncoder.sorted.encode(owner))).base64EncodedString()
    }

    private func key(_ owner: AccountInstallationBinding) throws -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: (Bundle.main.bundleIdentifier ?? "QuietDesk") + ".unattended-v1",
         kSecAttrAccount as String: try account(owner)]
    }

    private static var storageError: DeskError { .invalid(QuietDeskText.text("无法读写无人值守密码设置")) }
}

private extension JSONEncoder {
    static var sorted: JSONEncoder {
        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        return encoder
    }
}

@MainActor
enum UnattendedPasswordPrompt {
    static func request(device: String, incorrect: Bool) async -> String? {
        var title = incorrect ? "无人值守安全密码不正确" : "输入无人值守安全密码"
        while !Task.isCancelled {
            guard let pin = await request(device: device, title: title) else { return nil }
            if UnattendedPassword.valid(pin) { return pin }
            title = "请输入六位安全密码"
        }
        return nil
    }

    static func showLockout(device: String) async {
        let alert = NSAlert()
        alert.messageText = QuietDeskText.text("无人值守尝试过多，请稍后再试")
        alert.informativeText = device
        _ = await present(alert)
    }

    private static func request(device: String, title: String) async -> String? {
        let alert = NSAlert()
        alert.messageText = QuietDeskText.text(title)
        alert.informativeText = device
        alert.addButton(withTitle: QuietDeskText.text("连接"))
        alert.addButton(withTitle: QuietDeskText.text("取消"))
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 230, height: 24))
        field.placeholderString = QuietDeskText.text("六位安全密码")
        field.setAccessibilityLabel(field.placeholderString)
        alert.accessoryView = field
        alert.window.initialFirstResponder = field
        let response = await present(alert)
        let pin = field.stringValue
        field.stringValue = ""
        guard !Task.isCancelled, response == .alertFirstButtonReturn else { return nil }
        return pin
    }

    private static func present(_ alert: NSAlert) async -> NSApplication.ModalResponse {
        guard !Task.isCancelled else { return .cancel }
        if let window = NSApp.keyWindow, window.attachedSheet == nil {
            return await withTaskCancellationHandler {
                await alert.beginSheetModal(for: window)
            } onCancel: {
                Task { @MainActor in
                    if alert.window.sheetParent === window { window.endSheet(alert.window, returnCode: .cancel) }
                }
            }
        } else {
            return alert.runModal()
        }
    }
}
