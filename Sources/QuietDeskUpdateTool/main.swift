import CryptoKit
import Darwin
import Foundation
import QuietDeskCore

private enum ToolError: Error, CustomStringConvertible {
    case invalid(String)
    var description: String { switch self { case .invalid(let message): return message } }
}

private struct AppMetadata {
    let bundleIdentifier: String
    let version: String
    let build: Int
    let minimumSystemVersion: String
    let revision: String
    let publicKeys: [UpdatePublicKey]
    let repository: String

    init(url: URL) throws {
        let data = try Data(contentsOf: url.appendingPathComponent("Contents/Info.plist"))
        guard let value = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any],
              let identifier = value["CFBundleIdentifier"] as? String,
              let version = value["CFBundleShortVersionString"] as? String,
              let buildString = value["CFBundleVersion"] as? String,
              let build = Int(buildString), build > 0, String(build) == buildString,
              let minimum = value["LSMinimumSystemVersion"] as? String,
              let rawKeys = value["QuietDeskUpdatePublicKeys"] as? [[String: Any]] else {
            throw ToolError.invalid("应用元数据或更新公钥表无效")
        }
        _ = try UpdateVersion(version)
        bundleIdentifier = identifier
        self.version = version
        self.build = build
        minimumSystemVersion = minimum
        revision = value["QuietDeskBuildRevision"] as? String ?? ""
        publicKeys = try JSONDecoder().decode([UpdatePublicKey].self, from: JSONSerialization.data(withJSONObject: rawKeys))
        if let feed = value["QuietDeskUpdateFeedURL"] as? String, let url = URL(string: feed), url.host == "github.com" {
            let parts = url.path.split(separator: "/")
            guard parts.count == 6, parts[2] == "releases", parts[3] == "latest", parts[4] == "download" else {
                throw ToolError.invalid("应用更新源无效")
            }
            repository = "\(parts[0])/\(parts[1])"
        } else {
            repository = "nXiaoK/QuietDesk"
        }
    }
}

private func arguments() throws -> (String, [String: String]) {
    let items = Array(CommandLine.arguments.dropFirst())
    guard let command = items.first else {
        throw ToolError.invalid("用法: QuietDeskUpdateTool generate-key|sign|verify|delta-base|create-delta|sign-windows|verify-windows|sign-ios|verify-ios|sign-android|verify-android|sign-linux|verify-linux|sign-policy|verify-policy|check-key [选项]")
    }
    let allowed: Set<String>
    switch command {
    case "generate-key": allowed = ["--out"]
    case "sign": allowed = ["--app", "--archive", "--tag", "--repository", "--notes-file", "--out", "--base-app", "--delta"]
    case "verify": allowed = ["--app", "--archive", "--manifest", "--delta"]
    case "delta-base": allowed = ["--app", "--manifest"]
    case "create-delta": allowed = ["--app", "--base-app", "--out", "--reconstructed"]
    case "sign-windows":
        allowed = [
            "--config", "--app-id", "--version", "--build", "--revision", "--tag", "--repository",
            "--x64-zip", "--x64-installer", "--arm64-zip", "--arm64-installer", "--require-installers",
            "--notes-file", "--out"
        ]
    case "verify-windows":
        allowed = [
            "--config", "--app-id", "--version", "--build", "--revision", "--repository",
            "--x64-zip", "--x64-installer", "--arm64-zip", "--arm64-installer", "--require-installers",
            "--manifest"
        ]
    case "sign-ios":
        allowed = [
            "--config", "--bundle-id", "--version", "--build", "--min-ios", "--revision", "--tag",
            "--repository", "--ipa", "--notes-file", "--out"
        ]
    case "verify-ios":
        allowed = [
            "--config", "--bundle-id", "--version", "--build", "--revision", "--repository",
            "--ipa", "--manifest"
        ]
    case "sign-android":
        allowed = [
            "--config", "--package", "--version", "--build", "--min-sdk", "--revision", "--tag",
            "--repository", "--arm64-apk", "--universal-apk", "--notes-file", "--out"
        ]
    case "verify-android":
        allowed = [
            "--config", "--package", "--version", "--build", "--revision", "--repository",
            "--arm64-apk", "--universal-apk", "--manifest"
        ]
    case "sign-linux": allowed = ["--config", "--version", "--build", "--amd64-deb", "--arm64-deb", "--out"]
    case "verify-linux": allowed = ["--config", "--version", "--build", "--amd64-deb", "--arm64-deb", "--manifest"]
    case "sign-policy": allowed = ["--config", "--policy", "--candidate-manifest", "--fallback-manifest", "--out"]
    case "verify-policy": allowed = ["--config", "--policy"]
    case "check-key": allowed = ["--config"]
    default: throw ToolError.invalid("未知子命令")
    }
    var options: [String: String] = [:]
    var index = 1
    while index < items.count {
        let name = items[index]
        guard allowed.contains(name), options[name] == nil, index + 1 < items.count, !items[index + 1].hasPrefix("--") else {
            throw ToolError.invalid("未知、重复或缺少值的选项")
        }
        options[name] = items[index + 1]
        index += 2
    }
    return (command, options)
}

private func required(_ name: String, in options: [String: String]) throws -> String {
    guard let value = options[name], !value.isEmpty else { throw ToolError.invalid("缺少 \(name)") }
    return value
}

private func signingKey() throws -> Curve25519.Signing.PrivateKey {
    guard let value = ProcessInfo.processInfo.environment["QUIETDESK_UPDATE_SIGNING_KEY"],
          let data = Data(base64Encoded: value.trimmingCharacters(in: .whitespacesAndNewlines)), data.count == 32,
          let key = try? Curve25519.Signing.PrivateKey(rawRepresentation: data) else {
        throw ToolError.invalid("签名私钥缺失或无效；请设置 QUIETDESK_UPDATE_SIGNING_KEY 后重跑")
    }
    return key
}

private func matchedKey(_ key: Curve25519.Signing.PrivateKey, in keys: [UpdatePublicKey]) throws -> UpdatePublicKey {
    guard Set(keys.map(\.id)).count == keys.count,
          keys.allSatisfy({ item in
              item.id.range(of: #"^[A-Za-z0-9._-]{1,64}$"#, options: .regularExpression) != nil
                  && Data(base64Encoded: item.key)?.count == 32
          }) else { throw ToolError.invalid("更新公钥表无效") }
    let encoded = key.publicKey.rawRepresentation.base64EncodedString()
    guard let match = keys.first(where: { $0.key == encoded }) else { throw ToolError.invalid("签名私钥与内置公钥不匹配") }
    return match
}

private func archiveDigest(_ url: URL, maximum: Int64 = UpdateManifestVerifier.maximumArchiveBytes) throws -> (Int64, String) {
    let attributes = try FileManager.default.attributesOfItem(atPath: url.path)
    guard attributes[.type] as? FileAttributeType == .typeRegular,
          let count = attributes[.size] as? NSNumber, count.int64Value > 0,
          count.int64Value <= maximum else {
        throw ToolError.invalid("归档必须是非空普通文件，且不超过大小限制")
    }
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    var hasher = SHA256()
    var size: Int64 = 0
    while let data = try handle.read(upToCount: 65_536), !data.isEmpty {
        size += Int64(data.count)
        guard size <= maximum else { throw ToolError.invalid("归档超过大小限制") }
        hasher.update(data: data)
    }
    guard size == count.int64Value else { throw ToolError.invalid("读取期间归档大小发生变化") }
    return (size, hasher.finalize().map { String(format: "%02x", $0) }.joined())
}

private func generateKey(to path: String) throws {
    let url = URL(fileURLWithPath: path).standardizedFileURL
    let parent = url.deletingLastPathComponent().resolvingSymlinksInPath()
    guard FileManager.default.fileExists(atPath: parent.path) else { throw ToolError.invalid("私钥输出目录必须已存在") }
    var ancestor = parent
    while true {
        if FileManager.default.fileExists(atPath: ancestor.appendingPathComponent(".git").path) {
            throw ToolError.invalid("拒绝将私钥写入仓库目录；请指定仓库外路径")
        }
        let next = ancestor.deletingLastPathComponent()
        if next == ancestor { break }
        ancestor = next
    }
    let key = Curve25519.Signing.PrivateKey()
    let destination = parent.appendingPathComponent(url.lastPathComponent)
    let descriptor = Darwin.open(destination.path, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, S_IRUSR | S_IWUSR)
    guard descriptor >= 0 else { throw ToolError.invalid("无法创建私钥文件，文件可能已存在") }
    guard fchmod(descriptor, S_IRUSR | S_IWUSR) == 0 else {
        Darwin.close(descriptor)
        try? FileManager.default.removeItem(at: destination)
        throw ToolError.invalid("无法设置私钥文件权限")
    }
    let handle = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
    do {
        try handle.write(contentsOf: Data((key.rawRepresentation.base64EncodedString() + "\n").utf8))
        try handle.close()
    } catch {
        try? handle.close()
        try? FileManager.default.removeItem(at: destination)
        throw ToolError.invalid("无法保存私钥文件")
    }
    let formatter = DateFormatter()
    formatter.locale = Locale(identifier: "en_US_POSIX")
    formatter.timeZone = TimeZone(secondsFromGMT: 0)
    formatter.dateFormat = "yyyy-MM"
    let publicKey = UpdatePublicKey(id: formatter.string(from: Date()), key: key.publicKey.rawRepresentation.base64EncodedString())
    print(String(decoding: try JSONEncoder().encode(publicKey), as: UTF8.self))
}

private func sign(_ options: [String: String]) throws {
    let app = try AppMetadata(url: URL(fileURLWithPath: required("--app", in: options)))
    let archiveURL = URL(fileURLWithPath: try required("--archive", in: options))
    let tag = try required("--tag", in: options)
    let repository = try required("--repository", in: options)
    guard repository.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
          tag == "v" + app.version,
          archiveURL.lastPathComponent == "QuietDesk-\(app.version)-macOS-universal.zip" else {
        throw ToolError.invalid("仓库、版本标签或 Universal ZIP 文件名不一致")
    }
    let key = try signingKey()
    let trusted = try matchedKey(key, in: app.publicKeys)
    let (size, digest) = try archiveDigest(archiveURL)
    let downloadURL = URL(string: "https://github.com/\(repository)/releases/download/\(tag)/")!
    var delta: UpdateDelta?
    if options["--delta"] != nil || options["--base-app"] != nil {
        let base = try AppMetadata(url: URL(fileURLWithPath: required("--base-app", in: options)))
        let patch = URL(fileURLWithPath: try required("--delta", in: options))
        guard base.bundleIdentifier == app.bundleIdentifier,
              patch.lastPathComponent == "QuietDesk-\(app.version)-macOS-universal-from-\(base.version)-\(base.build).qdelta" else {
            throw ToolError.invalid("增量包文件名或基础应用标识不匹配")
        }
        let (bytes, sha256) = try archiveDigest(patch)
        let entry = UpdateDelta(fromVersion: base.version, fromBuild: base.build,
                                archive: UpdateArchive(url: downloadURL.appendingPathComponent(patch.lastPathComponent),
                                                       size: bytes, sha256: sha256))
        try entry.validate(targetVersion: app.version, targetBuild: app.build, fullArchiveSize: size,
                           bundleIdentifier: app.bundleIdentifier, repository: repository)
        delta = entry
    }
    let notes = try options["--notes-file"].map { path in
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(4_000)))
    }
    let manifest = UpdateManifest(bundleIdentifier: app.bundleIdentifier, version: app.version, build: app.build,
                                  minimumSystemVersion: app.minimumSystemVersion,
                                  publishedAt: ISO8601DateFormatter().string(from: Date()), revision: app.revision,
                                  releaseNotesURL: URL(string: "https://github.com/\(repository)/releases/tag/\(tag)")!, notes: notes,
                                  archive: UpdateArchive(url: downloadURL.appendingPathComponent(archiveURL.lastPathComponent),
                                                         size: size, sha256: digest), delta: delta)
    try manifest.validate(bundleIdentifier: app.bundleIdentifier, repository: repository)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = try encoder.encode(manifest)
    let signature = try key.signature(for: UpdateManifestVerifier.signingPrefix + payload)
    let envelope = SignedUpdateEnvelope(keyID: trusted.id, payload: payload.base64EncodedString(), signature: signature.base64EncodedString())
    let data = try encoder.encode(envelope)
    guard data.count <= UpdateManifestVerifier.maximumEnvelopeBytes else { throw ToolError.invalid("更新清单超过 64 KiB") }
    try data.write(to: URL(fileURLWithPath: required("--out", in: options)), options: .atomic)
    print("已签名更新清单")
}

private func authenticatedManifest(_ url: URL, trustedBy app: AppMetadata) throws -> UpdateManifest {
    let handle = try FileHandle(forReadingFrom: url)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: UpdateManifestVerifier.maximumEnvelopeBytes + 1) ?? Data()
    let result = try UpdateManifestVerifier.verify(data, publicKeys: app.publicKeys, bundleIdentifier: app.bundleIdentifier, repository: app.repository)
    guard case .supported(let manifest) = result else { throw ToolError.invalid("更新清单版本不受支持") }
    return manifest
}

private func deltaBase(_ options: [String: String]) throws {
    let target = try AppMetadata(url: URL(fileURLWithPath: required("--app", in: options)))
    let manifest = try authenticatedManifest(URL(fileURLWithPath: required("--manifest", in: options)), trustedBy: target)
    let expectedURL = "https://github.com/\(target.repository)/releases/download/v\(manifest.version)/QuietDesk-\(manifest.version)-macOS-universal.zip"
    guard try UpdateVersion(manifest.version) < UpdateVersion(target.version),
          manifest.build < target.build, manifest.archive.url.absoluteString == expectedURL else {
        throw ToolError.invalid("基础清单的版本、构建号或下载地址不适用")
    }
    print(String(decoding: try JSONEncoder().encode(manifest), as: UTF8.self))
}

private func createDelta(_ options: [String: String]) throws {
    let base = URL(fileURLWithPath: try required("--base-app", in: options))
    let target = URL(fileURLWithPath: try required("--app", in: options))
    let patch = URL(fileURLWithPath: try required("--out", in: options))
    let reconstructed = URL(fileURLWithPath: try required("--reconstructed", in: options))
    try MacUpdateDelta.create(from: base, to: target, patch: patch)
    try MacUpdateDelta.apply(patch: patch, baseApp: base, targetApp: reconstructed)
}

private func verify(_ options: [String: String]) throws {
    let app = try AppMetadata(url: URL(fileURLWithPath: required("--app", in: options)))
    let manifest = try authenticatedManifest(URL(fileURLWithPath: required("--manifest", in: options)), trustedBy: app)
    guard manifest.version == app.version, manifest.build == app.build,
          manifest.minimumSystemVersion == app.minimumSystemVersion, manifest.revision == app.revision else {
        throw ToolError.invalid("清单与应用元数据不一致")
    }
    let archive = try archiveDigest(URL(fileURLWithPath: required("--archive", in: options)))
    guard archive.0 == manifest.archive.size, archive.1 == manifest.archive.sha256 else { throw ToolError.invalid("归档大小或 SHA-256 不匹配") }
    if let delta = manifest.delta {
        try delta.validate(targetVersion: app.version, targetBuild: app.build, fullArchiveSize: archive.0,
                           bundleIdentifier: app.bundleIdentifier, repository: app.repository)
        let patch = URL(fileURLWithPath: try required("--delta", in: options))
        let (size, digest) = try archiveDigest(patch)
        guard patch.lastPathComponent == delta.archive.url.lastPathComponent, size == delta.archive.size,
              digest == delta.archive.sha256 else { throw ToolError.invalid("增量包与清单不匹配") }
    } else if options["--delta"] != nil {
        throw ToolError.invalid("清单缺少指定的增量包")
    }
    print("更新签名、应用元数据与归档校验通过")
}

private struct FeedConfig: Decodable {
    let feedURL: String?
    let publicKeys: [UpdatePublicKey]

    var repository: String? {
        guard let feed = feedURL, let url = URL(string: feed), url.host == "github.com" else { return nil }
        let parts = url.path.split(separator: "/")
        guard parts.count == 6, parts[2] == "releases", parts[3] == "latest", parts[4] == "download" else { return nil }
        return "\(parts[0])/\(parts[1])"
    }
}

private func parseRequireInstallers(_ options: [String: String]) throws -> Bool {
    guard let raw = options["--require-installers"] else { return true }
    switch raw {
    case "true": return true
    case "false": return false
    default: throw ToolError.invalid("--require-installers 必须为 true 或 false")
    }
}

private func buildWindowsArchive(path: String, expectedName: String, repository: String, tag: String) throws -> UpdateArchive {
    let url = URL(fileURLWithPath: path)
    guard url.lastPathComponent == expectedName else {
        throw ToolError.invalid("Windows 归档文件名不匹配，期望 \(expectedName)，实际为 \(url.lastPathComponent)")
    }
    let (size, digest) = try archiveDigest(url)
    let downloadURL = URL(string: "https://github.com/\(repository)/releases/download/\(tag)/\(expectedName)")!
    return UpdateArchive(url: downloadURL, size: size, sha256: digest)
}

private func signWindows(_ options: [String: String]) throws {
    let configURL = URL(fileURLWithPath: options["--config"] ?? "Resources/update-feed.json")
    let config = try JSONDecoder().decode(FeedConfig.self, from: Data(contentsOf: configURL))
    let appId = options["--app-id"] ?? WindowsUpdateManifest.productionAppID
    let version = try required("--version", in: options)
    _ = try UpdateVersion(version)
    let buildString = try required("--build", in: options)
    guard let build = Int(buildString), build > 0, String(build) == buildString else {
        throw ToolError.invalid("构建号无效")
    }
    let revision = options["--revision"] ?? ""
    let tag = try required("--tag", in: options)
    let repository = try required("--repository", in: options)
    guard repository.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
          tag == "v" + version else {
        throw ToolError.invalid("仓库或版本标签不一致")
    }
    if let configuredRepo = config.repository, configuredRepo != repository {
        throw ToolError.invalid("仓库与更新源配置不一致")
    }
    let requireInstallers = try parseRequireInstallers(options)
    if requireInstallers && (options["--x64-installer"] == nil || options["--arm64-installer"] == nil) {
        throw ToolError.invalid("缺少 Windows Setup 安装包参数（--x64-installer / --arm64-installer）")
    }
    let key = try signingKey()
    let trusted = try matchedKey(key, in: config.publicKeys)
    let x64Portable = try buildWindowsArchive(
        path: required("--x64-zip", in: options),
        expectedName: "QuietDesk-\(version)-Windows-x64.zip",
        repository: repository,
        tag: tag
    )
    let x64Installer = try options["--x64-installer"].map {
        try buildWindowsArchive(
            path: $0,
            expectedName: "QuietDesk-\(version)-Windows-x64-Setup.exe",
            repository: repository,
            tag: tag
        )
    }
    let arm64Portable = try buildWindowsArchive(
        path: required("--arm64-zip", in: options),
        expectedName: "QuietDesk-\(version)-Windows-arm64.zip",
        repository: repository,
        tag: tag
    )
    let arm64Installer = try options["--arm64-installer"].map {
        try buildWindowsArchive(
            path: $0,
            expectedName: "QuietDesk-\(version)-Windows-arm64-Setup.exe",
            repository: repository,
            tag: tag
        )
    }
    let notes = try options["--notes-file"].map { path in
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(4_000)))
    }
    let manifest = WindowsUpdateManifest(
        appId: appId,
        version: version,
        build: build,
        publishedAt: ISO8601DateFormatter().string(from: Date()),
        revision: revision,
        releaseNotesURL: URL(string: "https://github.com/\(repository)/releases/tag/\(tag)")!,
        notes: notes,
        packages: [
            "x64": WindowsArchPackages(portable: x64Portable, installer: x64Installer),
            "arm64": WindowsArchPackages(portable: arm64Portable, installer: arm64Installer)
        ]
    )
    try manifest.validate(appId: appId, repository: repository)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = try encoder.encode(manifest)
    let signature = try key.signature(for: WindowsUpdateManifestVerifier.signingPrefix + payload)
    let envelope = SignedUpdateEnvelope(keyID: trusted.id, payload: payload.base64EncodedString(), signature: signature.base64EncodedString())
    let data = try encoder.encode(envelope)
    guard data.count <= UpdateManifestVerifier.maximumEnvelopeBytes else { throw ToolError.invalid("Windows 更新清单超过 64 KiB") }
    try data.write(to: URL(fileURLWithPath: required("--out", in: options)), options: .atomic)
    print("已签名 Windows 更新清单")
}

private func verifyWindows(_ options: [String: String]) throws {
    let configURL = URL(fileURLWithPath: options["--config"] ?? "Resources/update-feed.json")
    let config = try JSONDecoder().decode(FeedConfig.self, from: Data(contentsOf: configURL))
    let appId = options["--app-id"] ?? WindowsUpdateManifest.productionAppID
    let version = try required("--version", in: options)
    let buildString = try required("--build", in: options)
    guard let build = Int(buildString), build > 0, String(build) == buildString else {
        throw ToolError.invalid("构建号无效")
    }
    let expectedRevision = options["--revision"]
    let repository = options["--repository"] ?? config.repository ?? "nXiaoK/QuietDesk"
    let requireInstallers = try parseRequireInstallers(options)
    let manifestURL = URL(fileURLWithPath: try required("--manifest", in: options))
    let handle = try FileHandle(forReadingFrom: manifestURL)
    defer { try? handle.close() }
    let data = try handle.read(upToCount: UpdateManifestVerifier.maximumEnvelopeBytes + 1) ?? Data()
    let result = try WindowsUpdateManifestVerifier.verify(data, publicKeys: config.publicKeys, appId: appId, repository: repository)
    guard case .supported(let manifest) = result,
          manifest.version == version,
          manifest.build == build,
          expectedRevision == nil || manifest.revision == expectedRevision,
          let x64 = manifest.packages["x64"],
          let arm64 = manifest.packages["arm64"] else {
        throw ToolError.invalid("Windows 清单与期望版本、构建号或架构表不一致")
    }
    let x64Zip = try archiveDigest(URL(fileURLWithPath: required("--x64-zip", in: options)))
    let arm64Zip = try archiveDigest(URL(fileURLWithPath: required("--arm64-zip", in: options)))
    guard x64Zip.0 == x64.portable.size, x64Zip.1 == x64.portable.sha256,
          arm64Zip.0 == arm64.portable.size, arm64Zip.1 == arm64.portable.sha256 else {
        throw ToolError.invalid("Windows 便携包大小或 SHA-256 不匹配")
    }
    if requireInstallers && (x64.installer == nil || arm64.installer == nil || options["--x64-installer"] == nil || options["--arm64-installer"] == nil) {
        throw ToolError.invalid("Windows 清单或校验参数缺少 Setup 安装包")
    }
    if let x64InstallerPath = options["--x64-installer"] {
        guard let recorded = x64.installer else { throw ToolError.invalid("Windows 清单缺少 x64 安装包记录") }
        let actual = try archiveDigest(URL(fileURLWithPath: x64InstallerPath))
        guard actual.0 == recorded.size, actual.1 == recorded.sha256 else {
            throw ToolError.invalid("Windows x64 安装包大小或 SHA-256 不匹配")
        }
    }
    if let arm64InstallerPath = options["--arm64-installer"] {
        guard let recorded = arm64.installer else { throw ToolError.invalid("Windows 清单缺少 arm64 安装包记录") }
        let actual = try archiveDigest(URL(fileURLWithPath: arm64InstallerPath))
        guard actual.0 == recorded.size, actual.1 == recorded.sha256 else {
            throw ToolError.invalid("Windows arm64 安装包大小或 SHA-256 不匹配")
        }
    }
    print("Windows 更新签名、版本元数据与全部安装包校验通过")
}

private func signIOS(_ options: [String: String]) throws {
    let configURL = URL(fileURLWithPath: options["--config"] ?? "Resources/update-feed.json")
    let config = try JSONDecoder().decode(FeedConfig.self, from: Data(contentsOf: configURL))
    let bundleID = options["--bundle-id"] ?? IOSUpdateManifest.productionBundleIdentifier
    let version = try required("--version", in: options)
    _ = try UpdateVersion(version)
    let buildString = try required("--build", in: options)
    guard let build = Int(buildString), build > 0, String(build) == buildString else {
        throw ToolError.invalid("构建号无效")
    }
    let minIOS = options["--min-ios"] ?? "17.0"
    let revision = options["--revision"] ?? ""
    let tag = try required("--tag", in: options)
    let repository = try required("--repository", in: options)
    guard repository.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
          tag == "v" + version else {
        throw ToolError.invalid("仓库或版本标签不一致")
    }
    let ipaArchive = try buildWindowsArchive(
        path: required("--ipa", in: options),
        expectedName: "QuietDesk-\(version)-iOS-unsigned.ipa",
        repository: repository,
        tag: tag
    )
    let key = try signingKey()
    let trusted = try matchedKey(key, in: config.publicKeys)
    let notes = try options["--notes-file"].map { path in
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(4_000)))
    }
    let manifest = IOSUpdateManifest(
        bundleIdentifier: bundleID,
        version: version,
        build: build,
        minimumSystemVersion: minIOS,
        publishedAt: ISO8601DateFormatter().string(from: Date()),
        revision: revision,
        releaseNotesURL: URL(string: "https://github.com/\(repository)/releases/tag/\(tag)")!,
        notes: notes,
        ipa: ipaArchive
    )
    try manifest.validate(bundleIdentifier: bundleID, repository: repository)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = try encoder.encode(manifest)
    let signature = try key.signature(for: IOSUpdateManifestVerifier.signingPrefix + payload)
    let envelope = SignedUpdateEnvelope(keyID: trusted.id, payload: payload.base64EncodedString(), signature: signature.base64EncodedString())
    let data = try encoder.encode(envelope)
    guard data.count <= UpdateManifestVerifier.maximumEnvelopeBytes else { throw ToolError.invalid("iOS 更新清单超过 64 KiB") }
    try data.write(to: URL(fileURLWithPath: required("--out", in: options)), options: .atomic)
    print("已签名 iOS 更新清单")
}

private func verifyIOS(_ options: [String: String]) throws {
    let configURL = URL(fileURLWithPath: options["--config"] ?? "Resources/update-feed.json")
    let config = try JSONDecoder().decode(FeedConfig.self, from: Data(contentsOf: configURL))
    let bundleID = options["--bundle-id"] ?? IOSUpdateManifest.productionBundleIdentifier
    let version = try required("--version", in: options)
    let buildString = try required("--build", in: options)
    guard let build = Int(buildString), build > 0 else { throw ToolError.invalid("构建号无效") }
    let repository = options["--repository"] ?? config.repository ?? "nXiaoK/QuietDesk"
    let data = try Data(contentsOf: URL(fileURLWithPath: try required("--manifest", in: options)))
    let result = try IOSUpdateManifestVerifier.verify(data, publicKeys: config.publicKeys, bundleIdentifier: bundleID, repository: repository)
    guard case .supported(let manifest) = result, manifest.version == version, manifest.build == build else {
        throw ToolError.invalid("iOS 清单与期望版本或构建号不一致")
    }
    let ipa = try archiveDigest(URL(fileURLWithPath: required("--ipa", in: options)))
    guard ipa.0 == manifest.ipa.size, ipa.1 == manifest.ipa.sha256 else {
        throw ToolError.invalid("iOS IPA 大小或 SHA-256 不匹配")
    }
    print("iOS 更新签名与无签名 IPA 校验通过")
}

private func signAndroid(_ options: [String: String]) throws {
    let configURL = URL(fileURLWithPath: options["--config"] ?? "Resources/update-feed.json")
    let config = try JSONDecoder().decode(FeedConfig.self, from: Data(contentsOf: configURL))
    let pkg = options["--package"] ?? AndroidUpdateManifest.productionPackageName
    let version = try required("--version", in: options)
    _ = try UpdateVersion(version)
    let buildString = try required("--build", in: options)
    guard let build = Int(buildString), build > 0, String(build) == buildString else {
        throw ToolError.invalid("构建号无效")
    }
    let minimum = options["--min-sdk"] ?? "29"
    guard let minSdk = Int(minimum), String(minSdk) == minimum else {
        throw ToolError.invalid("--min-sdk 无效")
    }
    let revision = options["--revision"] ?? ""
    let tag = try required("--tag", in: options)
    let repository = try required("--repository", in: options)
    guard repository.range(of: #"^[A-Za-z0-9_.-]+/[A-Za-z0-9_.-]+$"#, options: .regularExpression) != nil,
          tag == "v" + version else {
        throw ToolError.invalid("仓库或版本标签不一致")
    }
    let arm64APK = try buildWindowsArchive(
        path: required("--arm64-apk", in: options),
        expectedName: "QuietDesk-\(version)-Android-arm64-v8a.apk",
        repository: repository,
        tag: tag
    )
    let universalAPK = try buildWindowsArchive(
        path: required("--universal-apk", in: options),
        expectedName: "QuietDesk-\(version)-Android-universal.apk",
        repository: repository,
        tag: tag
    )
    let key = try signingKey()
    let trusted = try matchedKey(key, in: config.publicKeys)
    let notes = try options["--notes-file"].map { path in
        let text = try String(contentsOfFile: path, encoding: .utf8)
        return String(String.UnicodeScalarView(text.unicodeScalars.prefix(4_000)))
    }
    let manifest = AndroidUpdateManifest(
        packageName: pkg,
        version: version,
        build: build,
        minimumSdkInt: minSdk,
        publishedAt: ISO8601DateFormatter().string(from: Date()),
        revision: revision,
        releaseNotesURL: URL(string: "https://github.com/\(repository)/releases/tag/\(tag)")!,
        notes: notes,
        packages: [
            "arm64-v8a": arm64APK,
            "universal": universalAPK
        ]
    )
    try manifest.validate(packageName: pkg, repository: repository)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys]
    let payload = try encoder.encode(manifest)
    let signature = try key.signature(for: AndroidUpdateManifestVerifier.signingPrefix + payload)
    let envelope = SignedUpdateEnvelope(keyID: trusted.id, payload: payload.base64EncodedString(), signature: signature.base64EncodedString())
    let data = try encoder.encode(envelope)
    guard data.count <= UpdateManifestVerifier.maximumEnvelopeBytes else { throw ToolError.invalid("Android 更新清单超过 64 KiB") }
    try data.write(to: URL(fileURLWithPath: required("--out", in: options)), options: .atomic)
    print("已签名 Android 更新清单")
}

private func verifyAndroid(_ options: [String: String]) throws {
    let configURL = URL(fileURLWithPath: options["--config"] ?? "Resources/update-feed.json")
    let config = try JSONDecoder().decode(FeedConfig.self, from: Data(contentsOf: configURL))
    let pkg = options["--package"] ?? AndroidUpdateManifest.productionPackageName
    let version = try required("--version", in: options)
    let buildString = try required("--build", in: options)
    guard let build = Int(buildString), build > 0 else { throw ToolError.invalid("构建号无效") }
    let repository = options["--repository"] ?? config.repository ?? "nXiaoK/QuietDesk"
    let data = try Data(contentsOf: URL(fileURLWithPath: try required("--manifest", in: options)))
    let result = try AndroidUpdateManifestVerifier.verify(data, publicKeys: config.publicKeys, packageName: pkg, repository: repository)
    guard case .supported(let manifest) = result,
          manifest.version == version, manifest.build == build,
          let arm64 = manifest.packages["arm64-v8a"],
          let universal = manifest.packages["universal"] else {
        throw ToolError.invalid("Android 清单与期望版本或架构记录不一致")
    }
    let arm64File = try archiveDigest(URL(fileURLWithPath: required("--arm64-apk", in: options)))
    let uniFile = try archiveDigest(URL(fileURLWithPath: required("--universal-apk", in: options)))
    guard arm64File.0 == arm64.size, arm64File.1 == arm64.sha256,
          uniFile.0 == universal.size, uniFile.1 == universal.sha256 else {
        throw ToolError.invalid("Android APK 大小或 SHA-256 不匹配")
    }
    print("Android 更新签名与 APK 校验通过")
}

private struct LinuxManifest: Codable, Equatable {
    static let prefix = Data("QuietDesk-linux-update-v1\n".utf8)
    let schema: Int
    let version: String
    let build: Int
    let packages: [String: UpdateArchive]
}

private func writeSigned<T: Encodable>(_ object: T, prefix: Data, keys: [UpdatePublicKey], output: String) throws {
    let key = try signingKey()
    let trusted = try matchedKey(key, in: keys)
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    let payload = try encoder.encode(object)
    let signature = try key.signature(for: prefix + payload)
    let bytes = try encoder.encode(SignedUpdateEnvelope(keyID: trusted.id, payload: payload.base64EncodedString(),
                                                         signature: signature.base64EncodedString()))
    // Check the final Base64 envelope, not just the unsigned JSON.
    guard bytes.count <= UpdateManifestVerifier.maximumEnvelopeBytes else { throw UpdateManifestError.envelopeTooLarge }
    guard try SignedUpdateEnvelope.authenticate(bytes, publicKeys: keys, prefix: prefix) == payload else {
        throw ToolError.invalid("签名复验失败")
    }
    try bytes.write(to: URL(fileURLWithPath: output), options: .atomic)
}

private func feedKeys(_ options: [String: String]) throws -> [UpdatePublicKey] {
    let url = URL(fileURLWithPath: options["--config"] ?? "Resources/update-feed.json")
    return try JSONDecoder().decode(FeedConfig.self, from: Data(contentsOf: url)).publicKeys
}

private func linuxManifest(_ options: [String: String], sign: Bool) throws {
    let version = try required("--version", in: options)
    _ = try UpdateVersion(version)
    let number = try required("--build", in: options)
    guard let build = Int32(number), build > 0, String(build) == number else { throw ToolError.invalid("构建号无效") }
    var packages = [String: UpdateArchive]()
    for arch in ["amd64", "arm64"] {
        let name = "quietdesk-client_\(version)-\(build)_\(arch).deb"
        let file = URL(fileURLWithPath: try required("--\(arch)-deb", in: options))
        let path = "https://github.com/nXiaoK/QuietDesk/releases/download/v\(version)/\(name)"
        guard file.lastPathComponent == name, let url = URL(string: path) else { throw ToolError.invalid("DEB 名称错误") }
        let (size, hash) = try archiveDigest(file, maximum: 512 * 1_024 * 1_024)
        packages[arch] = UpdateArchive(url: url, size: size, sha256: hash)
    }
    let value = LinuxManifest(schema: 1, version: version, build: Int(build), packages: packages)
    let keys = try feedKeys(options)
    if sign {
        try writeSigned(value, prefix: LinuxManifest.prefix, keys: keys, output: required("--out", in: options))
    } else {
        let bytes = try Data(contentsOf: URL(fileURLWithPath: required("--manifest", in: options)))
        let raw = try SignedUpdateEnvelope.authenticate(bytes, publicKeys: keys, prefix: LinuxManifest.prefix)
        guard try JSONDecoder().decode(LinuxManifest.self, from: raw) == value else {
            throw ToolError.invalid("Linux 清单与 DEB 不一致")
        }
    }
}

// Reject unknown fields or a malformed optional patch that a tolerant client
// decoder would otherwise silently drop. Compare JSON values, not key order.
private func decodeExact<T: Codable>(_ type: T.Type, from data: Data) throws -> T {
    let value = try JSONDecoder().decode(type, from: data)
    guard let original = try JSONSerialization.jsonObject(with: data) as? NSDictionary,
          let decoded = try JSONSerialization.jsonObject(with: JSONEncoder().encode(value)) as? NSDictionary,
          original == decoded else { throw UpdateManifestError.invalidPayload }
    return value
}

private func verifyTarget(_ target: RolloutPolicy.Release, platform: String, data: Data, keys: [UpdatePublicKey]) throws {
    guard data.count <= UpdateManifestVerifier.maximumEnvelopeBytes,
          SHA256.hash(data: data).map({ String(format: "%02x", $0) }).joined() == target.manifestSHA256 else {
        throw ToolError.invalid("策略与签名清单不一致")
    }
    func verified<T: Codable>(_ type: T.Type, prefix: Data) throws -> T {
        let body = try SignedUpdateEnvelope.authenticate(data, publicKeys: keys, prefix: prefix)
        return try decodeExact(type, from: body)
    }
    let origin = "https://github.com/nXiaoK/QuietDesk/releases"
    let directory = "\(origin)/download/v\(target.version)/"
    func identity(_ version: String, _ build: Int, _ notes: URL) throws {
        guard version == target.version, build == target.build,
              notes.absoluteString == "\(origin)/tag/v\(version)" else { throw UpdateManifestError.invalidPayload }
    }
    func check(_ archive: UpdateArchive, _ suffix: String) throws {
        guard archive.url.absoluteString == "\(directory)QuietDesk-\(target.version)-\(suffix)" else {
            throw UpdateManifestError.unsafeURL
        }
    }

    switch platform {
    case "macos":
        let m = try verified(UpdateManifest.self, prefix: UpdateManifestVerifier.signingPrefix)
        try m.validate(bundleIdentifier: UpdateURLPolicy.productionBundleIdentifier)
        try identity(m.version, m.build, m.releaseNotesURL)
        try check(m.archive, "macOS-universal.zip")
        if let d = m.delta {
            try d.validate(targetVersion: m.version, targetBuild: m.build, fullArchiveSize: m.archive.size,
                           bundleIdentifier: UpdateURLPolicy.productionBundleIdentifier)
            guard d.fromVersion.split(separator: ".").allSatisfy({ Int32($0) != nil }) else {
                throw UpdateManifestError.invalidField("delta.fromVersion")
            }
            try check(d.archive, "macOS-universal-from-\(d.fromVersion)-\(d.fromBuild).qdelta")
        }
    case "windows":
        let m = try verified(WindowsUpdateManifest.self, prefix: WindowsUpdateManifestVerifier.signingPrefix)
        try m.validate()
        try identity(m.version, m.build, m.releaseNotesURL)
        guard Set(m.packages.keys) == ["x64", "arm64"] else { throw UpdateManifestError.invalidField("packages") }
        for (arch, package) in m.packages {
            try check(package.portable, "Windows-\(arch).zip")
            if let setup = package.installer { try check(setup, "Windows-\(arch)-Setup.exe") }
        }
    case "ios":
        let m = try verified(IOSUpdateManifest.self, prefix: IOSUpdateManifestVerifier.signingPrefix)
        try m.validate()
        try identity(m.version, m.build, m.releaseNotesURL)
        try check(m.ipa, "iOS-unsigned.ipa")
    case "android":
        let m = try verified(AndroidUpdateManifest.self, prefix: AndroidUpdateManifestVerifier.signingPrefix)
        try m.validate()
        try identity(m.version, m.build, m.releaseNotesURL)
        guard Set(m.packages.keys) == ["arm64-v8a", "universal"] else { throw UpdateManifestError.invalidField("packages") }
        for (abi, package) in m.packages { try check(package, "Android-\(abi).apk") }
    case "linux":
        let m = try verified(LinuxManifest.self, prefix: LinuxManifest.prefix)
        guard m.schema == 1, m.version == target.version, m.build == target.build,
              Set(m.packages.keys) == ["amd64", "arm64"] else { throw UpdateManifestError.invalidPayload }
        for (arch, package) in m.packages {
            guard package.url.absoluteString == "\(directory)quietdesk-client_\(m.version)-\(m.build)_\(arch).deb",
                  (1...512 * 1_024 * 1_024).contains(package.size),
                  package.sha256.range(of: #"^[0-9a-f]{64}\z"#, options: .regularExpression) != nil else {
                throw UpdateManifestError.invalidField("packages")
            }
        }
    default:
        throw UpdateManifestError.invalidField("platform")
    }
}

private func rollout(_ options: [String: String], sign: Bool) throws {
    let keys = try feedKeys(options)
    let bytes = try Data(contentsOf: URL(fileURLWithPath: required("--policy", in: options)))
    guard bytes.count <= UpdateManifestVerifier.maximumEnvelopeBytes else { throw UpdateManifestError.envelopeTooLarge }
    let raw = sign ? bytes : try SignedUpdateEnvelope.authenticate(bytes, publicKeys: keys, prefix: RolloutPolicy.signingPrefix)
    let policy = try decodeExact(RolloutPolicy.self, from: raw)
    try policy.validate()
    try policy.requireActive(at: Int64(Date().timeIntervalSince1970))
    if !sign {
        print(String(decoding: raw, as: UTF8.self))
        return
    }
    // Never authorize an unverified or cross-platform manifest, even for the fallback.
    func match(_ target: RolloutPolicy.Release, option: String) throws {
        let data = try Data(contentsOf: URL(fileURLWithPath: required(option, in: options)))
        try verifyTarget(target, platform: policy.platform, data: data, keys: keys)
    }
    try match(policy.candidate, option: "--candidate-manifest")
    if let fallback = policy.fallback {
        try match(fallback, option: "--fallback-manifest")
    } else if options["--fallback-manifest"] != nil {
        throw ToolError.invalid("未声明备用版本")
    }
    try writeSigned(policy, prefix: RolloutPolicy.signingPrefix, keys: keys, output: required("--out", in: options))
}

private func checkKey(_ options: [String: String]) -> Int32 {
    do {
        struct Configuration: Decodable { let publicKeys: [UpdatePublicKey] }
        let url = URL(fileURLWithPath: try required("--config", in: options))
        let config = try JSONDecoder().decode(Configuration.self, from: Data(contentsOf: url))
        guard !config.publicKeys.isEmpty else { print("缺失"); return 1 }
        guard let value = ProcessInfo.processInfo.environment["QUIETDESK_UPDATE_SIGNING_KEY"], !value.isEmpty else { print("缺失"); return 1 }
        _ = try matchedKey(signingKey(), in: config.publicKeys)
        print("匹配")
        return 0
    } catch {
        print("不匹配")
        return 1
    }
}

do {
    let (command, options) = try arguments()
    switch command {
    case "generate-key": try generateKey(to: required("--out", in: options))
    case "sign": try sign(options)
    case "verify": try verify(options)
    case "delta-base": try deltaBase(options)
    case "create-delta": try createDelta(options)
    case "sign-windows": try signWindows(options)
    case "verify-windows": try verifyWindows(options)
    case "sign-ios": try signIOS(options)
    case "verify-ios": try verifyIOS(options)
    case "sign-android": try signAndroid(options)
    case "verify-android": try verifyAndroid(options)
    case "sign-linux": try linuxManifest(options, sign: true)
    case "verify-linux": try linuxManifest(options, sign: false)
    case "sign-policy": try rollout(options, sign: true)
    case "verify-policy": try rollout(options, sign: false)
    case "check-key": exit(checkKey(options))
    default: break
    }
} catch {
    FileHandle.standardError.write(Data("更新工具失败: \(error)\n".utf8))
    exit(1)
}
