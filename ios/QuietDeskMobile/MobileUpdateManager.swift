import Combine
import Foundation
import QuietDeskCore
#if os(iOS)
import UIKit
#endif

/// Enforces `UpdateURLPolicy.allowsRedirect` during update manifest downloads.
private final class SafeUpdateRedirectDelegate: NSObject, URLSessionTaskDelegate {
    let bundleIdentifier: String
    let allowLoopback: Bool

    init(bundleIdentifier: String, allowLoopback: Bool) {
        self.bundleIdentifier = bundleIdentifier
        self.allowLoopback = allowLoopback
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        guard let nextURL = request.url,
              UpdateURLPolicy.allowsRedirect(
                  to: nextURL,
                  bundleIdentifier: bundleIdentifier,
                  allowLoopbackForTesting: allowLoopback
              ) else {
            completionHandler(nil)
            return
        }
        var stripped = request
        stripped.setValue(nil, forHTTPHeaderField: "Authorization")
        stripped.setValue(nil, forHTTPHeaderField: "Cookie")
        completionHandler(stripped)
    }
}

/// Ed25519-verified update checker for QuietDesk iOS/iPadOS (`QuietDesk-ios-update.json`).
@MainActor
public final class MobileUpdateManager: ObservableObject {
    public enum Status: Equatable, Sendable {
        case idle
        case checking
        case upToDate(checkedVersion: String)
        case available(IOSUpdateManifest)
        case requiresManualUpdate(releaseNotesURL: URL)
        case requiresNewerIOS(minimumVersion: String, releaseNotesURL: URL)
        case failed(String)
    }

    private struct PersistedState: Codable {
        var autoCheckEnabled: Bool = true
        var lastCheckAt: Date?
        var lastFailedAt: Date?
        var skippedVersion: String?
    }

    @Published public private(set) var status: Status = .idle
    @Published public var autoCheckEnabled: Bool {
        didSet {
            persisted.autoCheckEnabled = autoCheckEnabled
            saveState()
        }
    }

    public let bundleIdentifier: String
    public let currentVersion: String
    public let currentBuild: Int
    public let systemVersion: String
    public let feedURL: URL
    public let publicKeys: [UpdatePublicKey]
    public let repository: String
    private let allowLoopbackForTesting: Bool
    private let stateFileURL: URL
    private let launchedAt = Date()
    private var persisted: PersistedState

    public init(
        directory: URL? = nil,
        bundleIdentifier: String? = nil,
        currentVersion: String? = nil,
        currentBuild: Int? = nil,
        systemVersion: String? = nil,
        feedURL: URL? = nil,
        publicKeys: [UpdatePublicKey]? = nil,
        repository: String = "nXiaoK/QuietDesk",
        allowLoopbackForTesting: Bool = false
    ) {
        let baseDir = directory ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("QuietDeskMobile", isDirectory: true)
        try? FileManager.default.createDirectory(at: baseDir, withIntermediateDirectories: true)
        self.stateFileURL = baseDir.appendingPathComponent("update_state.json")
        if let raw = try? Data(contentsOf: stateFileURL),
           let decoded = try? JSONDecoder().decode(PersistedState.self, from: raw) {
            self.persisted = decoded
        } else {
            self.persisted = PersistedState()
        }
        self.autoCheckEnabled = self.persisted.autoCheckEnabled

        let info = Bundle.main.infoDictionary ?? [:]
        self.bundleIdentifier = bundleIdentifier
            ?? (info["CFBundleIdentifier"] as? String)
            ?? IOSUpdateManifest.productionBundleIdentifier
        self.currentVersion = currentVersion
            ?? (info["CFBundleShortVersionString"] as? String)
            ?? "0.7.3"
        self.currentBuild = currentBuild
            ?? (info["CFBundleVersion"] as? String).flatMap(Int.init)
            ?? 25
        #if os(iOS)
        self.systemVersion = systemVersion ?? UIDevice.current.systemVersion
        #else
        let os = ProcessInfo.processInfo.operatingSystemVersion
        self.systemVersion = systemVersion ?? "\(os.majorVersion).\(os.minorVersion).\(os.patchVersion)"
        #endif

        let defaultFeed = URL(string: "https://github.com/\(repository)/releases/latest/download/QuietDesk-ios-update.json")!
        if let feedURL {
            self.feedURL = feedURL
        } else if let str = info["QuietDeskUpdateFeedURL"] as? String, let parsed = URL(string: str) {
            self.feedURL = parsed
        } else {
            self.feedURL = defaultFeed
        }

        if let publicKeys {
            self.publicKeys = publicKeys
        } else if let rawKeys = info["QuietDeskUpdatePublicKeys"] as? [[String: Any]],
                  let jsonData = try? JSONSerialization.data(withJSONObject: rawKeys),
                  let decoded = try? JSONDecoder().decode([UpdatePublicKey].self, from: jsonData) {
            self.publicKeys = decoded
        } else {
            self.publicKeys = []
        }

        self.repository = repository
        self.allowLoopbackForTesting = allowLoopbackForTesting
    }

    public func maybePerformAutomaticCheck(isSessionActive: Bool) {
        guard !isSessionActive else { return }
        let now = Date()
        guard UpdateCheckPolicy.shouldAutomaticallyCheck(
            updaterEnabled: !publicKeys.isEmpty,
            autoCheckPreference: autoCheckEnabled,
            now: now,
            launchedAt: launchedAt,
            lastCheck: persisted.lastCheckAt,
            lastFailedCheck: persisted.lastFailedAt
        ) else {
            return
        }
        Task {
            await checkForUpdates(manual: false, isSessionActive: isSessionActive)
        }
    }

    public func skipVersion(_ version: String) {
        persisted.skippedVersion = version
        saveState()
        if case .available(let m) = status, m.version == version {
            status = .idle
        }
    }

    public func checkForUpdates(manual: Bool, isSessionActive: Bool = false) async {
        if !manual && isSessionActive {
            return
        }
        guard !publicKeys.isEmpty else {
            status = .failed("未配置更新签名公钥")
            return
        }
        do {
            try UpdateURLPolicy.validateIOSFeedURL(
                feedURL,
                bundleIdentifier: bundleIdentifier,
                allowLoopbackForTesting: allowLoopbackForTesting
            )
        } catch {
            status = .failed(error.localizedDescription)
            return
        }

        status = .checking
        do {
            let data = try await fetchFeedBytes()
            let verified = try IOSUpdateManifestVerifier.verify(
                data,
                publicKeys: publicKeys,
                bundleIdentifier: bundleIdentifier,
                allowLoopbackForTesting: allowLoopbackForTesting,
                repository: repository
            )
            persisted.lastCheckAt = Date()
            persisted.lastFailedAt = nil
            saveState()

            switch verified {
            case .requiresManualUpdate(_, let notesURL):
                status = .requiresManualUpdate(releaseNotesURL: notesURL)
            case .supported(let manifest):
                let availability = try manifest.assess(
                    currentVersion: currentVersion,
                    currentBuild: currentBuild,
                    systemVersion: systemVersion
                )
                switch availability {
                case .upToDate:
                    status = .upToDate(checkedVersion: currentVersion)
                case .inconsistentBuild:
                    status = .failed("更新清单构建号低于当前已安装构建")
                case .requiresNewerSystem(let minVer):
                    status = .requiresNewerIOS(minimumVersion: minVer, releaseNotesURL: manifest.releaseNotesURL)
                case .available:
                    if UpdateCheckPolicy.shouldOffer(
                        version: manifest.version,
                        skippedVersion: persisted.skippedVersion,
                        manual: manual
                    ) {
                        status = .available(manifest)
                    } else {
                        status = .upToDate(checkedVersion: currentVersion)
                    }
                }
            }
        } catch {
            persisted.lastFailedAt = Date()
            saveState()
            status = .failed(error.localizedDescription)
        }
    }

    private func fetchFeedBytes() async throws -> Data {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 12
        config.timeoutIntervalForResource = 20
        config.httpCookieAcceptPolicy = .never
        config.httpShouldSetCookies = false
        let delegate = SafeUpdateRedirectDelegate(
            bundleIdentifier: bundleIdentifier,
            allowLoopback: allowLoopbackForTesting
        )
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        defer { session.finishTasksAndInvalidate() }

        let (data, response) = try await session.data(from: feedURL)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            throw DeskError.invalid("获取更新清单失败（HTTP 状态异常）")
        }
        guard data.count <= UpdateManifestVerifier.maximumEnvelopeBytes else {
            throw UpdateManifestError.envelopeTooLarge
        }
        return data
    }

    private func saveState() {
        guard let encoded = try? JSONEncoder().encode(persisted) else { return }
        #if os(iOS)
        try? encoded.write(to: stateFileURL, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        #else
        try? encoded.write(to: stateFileURL, options: [.atomic])
        #endif
    }
}
