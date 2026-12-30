import AppKit
import MachO.dyld.utils
import QuietDeskCore
import Security

struct ApprovedApplication: Codable, Sendable {
    let url: URL
    let bundleID: String
    private let slices: [Architecture: Data]

    private struct Architecture: Codable, Hashable, Sendable {
        let cpu: Int
        let subtype: cpu_subtype_t
    }

    private static let verificationQueue = DispatchQueue(label: "com.quietdesk.assist.app-identity", qos: .userInitiated)

    init(at candidate: URL) async throws {
        let ownBundleID = Bundle.main.bundleIdentifier
        guard candidate.isFileURL, let identity = try await Self.verify({
            let url = candidate.resolvingSymlinksInPath().standardizedFileURL
            return Self.readIdentity(at: url, excluding: ownBundleID)
        }) else {
            throw DeskError.invalid("请选择本机磁盘上签名有效、可显示普通窗口的 App")
        }
        self = identity
    }

    func validateRegistration() async throws {
        guard try await Self.verify({ matchesRegisteredPackage() }) else {
            throw DeskError.invalid("登记的 App 已移动、移除或变更，请重新登记")
        }
    }

    @MainActor
    func launch(ifAuthorized: () -> Bool = { true }) async throws -> NSRunningApplication {
        try await validateRegistration()
        try Task.checkCancellation()
        guard ifAuthorized() else { throw DeskError.invalid("当前不允许打开登记的 App") }

        let configuration = NSWorkspace.OpenConfiguration()
        configuration.allowsRunningApplicationSubstitution = false
        let app = try await NSWorkspace.shared.openApplication(at: url, configuration: configuration)
        try await validateRunning(app)
        return app
    }

    @MainActor
    func validateRunning(_ app: NSRunningApplication) async throws {
        try Task.checkCancellation()
        let pid = app.processIdentifier
        let cpu = app.executableArchitecture
        let hashes = slices.compactMap { $0.key.cpu == cpu ? $0.value : nil }
        guard !app.isTerminated, pid > 0, app.bundleIdentifier == bundleID,
              app.bundleURL?.resolvingSymlinksInPath().standardizedFileURL.path == url.path, !hashes.isEmpty,
              try await Self.verify({
                  matchesRegisteredPackage() && Self.matchesRunningCode(pid: pid, hashes: hashes)
              }),
              !app.isTerminated, app == NSRunningApplication(processIdentifier: pid) else {
            throw DeskError.invalid("打开的 App 已退出或身份和登记记录不一致，协助已结束")
        }
    }

    func matchesWindowOwner(bundleID: String?, pid: pid_t?, applicationPID: pid_t) -> Bool {
        bundleID == self.bundleID && pid == applicationPID
    }

    private init(url: URL, bundleID: String, slices: [Architecture: Data]) {
        self.url = url
        self.bundleID = bundleID
        self.slices = slices
    }

    private func matchesRegisteredPackage() -> Bool {
        guard let current = Self.readIdentity(at: url, excluding: nil) else { return false }
        return current.bundleID == bundleID && current.slices == slices
    }

    private static func readIdentity(at url: URL, excluding ownBundleID: String?) -> ApprovedApplication? {
        guard url.pathExtension.lowercased() == "app",
              url.resolvingSymlinksInPath().path == url.path,
              let properties = try? url.resourceValues(forKeys: [.volumeIsLocalKey, .isPackageKey]),
              properties.volumeIsLocal == true, properties.isPackage == true else { return nil }

        var package: SecStaticCode?
        let flags = SecCSFlags(rawValue: kSecCSCheckAllArchitectures | kSecCSCheckNestedCode | kSecCSStrictValidate)
        guard SecStaticCodeCreateWithPath(url as CFURL, [], &package) == errSecSuccess,
              let package, SecStaticCodeCheckValidity(package, flags, nil) == errSecSuccess,
              let info = signingInformation(for: package),
              let plist = info[kSecCodeInfoPList as String] as? [String: Any],
              let bundleID = plist["CFBundleIdentifier"] as? String, !bundleID.isEmpty, bundleID != ownBundleID,
              plist["CFBundlePackageType"] as? String == "APPL",
              plist["LSBackgroundOnly"] as? Bool != true, plist["LSUIElement"] as? Bool != true,
              let executable = info[kSecCodeInfoMainExecutable as String] as? URL,
              let slices = signedSlices(at: url, executable: executable) else { return nil }
        return ApprovedApplication(url: url, bundleID: bundleID, slices: slices)
    }

    private static func signedSlices(at url: URL, executable: URL) -> [Architecture: Data]? {
        var slices = [Architecture: Data]()
        var sliceFailed = false
        let status = macho_for_each_slice(executable.path) { header, offset, _, stop in
            let architecture = Architecture(cpu: Int(header.pointee.cputype), subtype: header.pointee.cpusubtype)
            var slice: SecStaticCode?
            // Select the exact slice, including variants that share a CPU type.
            let attributes = [kSecCodeAttributeUniversalFileOffset as String: NSNumber(value: offset)]
            guard slices[architecture] == nil,
                  SecStaticCodeCreateWithPathAndAttributes(url as CFURL, [], attributes as CFDictionary,
                                                           &slice) == errSecSuccess,
                  let slice, let hash = signingInformation(for: slice)?[kSecCodeInfoUnique as String] as? Data else {
                sliceFailed = true
                stop.pointee = true
                return
            }
            slices[architecture] = hash
        }
        guard status == 0, !sliceFailed, !slices.isEmpty else { return nil }
        return slices
    }

    private static func signingInformation(for code: SecStaticCode) -> [String: Any]? {
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(code, [], &info) == errSecSuccess else { return nil }
        return info as? [String: Any]
    }

    private static func matchesRunningCode(pid: pid_t, hashes: [Data]) -> Bool {
        let expression = Set(hashes).map { hash in
            let hex = hash.map { String(format: "%02x", $0) }.joined()
            return "cdhash H\"\(hex)\""
        }.joined(separator: " or ")
        var code: SecCode?
        var requirement: SecRequirement?
        guard SecCodeCopyGuestWithAttributes(nil, [kSecGuestAttributePid as String: pid] as CFDictionary,
                                             [], &code) == errSecSuccess,
              let code,
              SecRequirementCreateWithString(expression as CFString, [], &requirement) == errSecSuccess,
              let requirement else { return false }
        return SecCodeCheckValidity(code, [], requirement) == errSecSuccess
    }

    private static func verify<Result: Sendable>(_ operation: @escaping @Sendable () -> Result) async throws -> Result {
        try Task.checkCancellation()
        let result = await withCheckedContinuation { continuation in
            verificationQueue.async {
                continuation.resume(returning: operation())
            }
        }
        try Task.checkCancellation()
        return result
    }
}
