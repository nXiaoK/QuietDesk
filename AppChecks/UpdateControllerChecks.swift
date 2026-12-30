import AppKit
import Combine
import Foundation
import CryptoKit
import QuietDeskCore

private struct UpdateControllerCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private func requireUpdate(_ condition: @autoclosure () throws -> Bool, _ message: String) throws {
    guard try condition() else { throw UpdateControllerCheckFailure(message) }
}

// Persist only inside the checks directory while exercising controller restarts.
private final class UpdateCheckDefaults: UserDefaults {
    private let file: URL
    private var values: [String: Any]
    private(set) var writeFailed = false
    init(file: URL) {
        self.file = file
        values = (try? Data(contentsOf: file)).flatMap {
            (try? PropertyListSerialization.propertyList(from: $0, format: nil)) as? [String: Any]
        } ?? [:]
        super.init(suiteName: "local.quietdesk.checks.updater.memory")!
    }
    override func object(forKey key: String) -> Any? { values[key] }
    override func string(forKey key: String) -> String? { values[key] as? String }
    override func set(_ value: Any?, forKey key: String) {
        values[key] = value
        do {
            try PropertyListSerialization.data(fromPropertyList: values, format: .binary, options: 0).write(to: file, options: .atomic)
        } catch { writeFailed = true }
    }
    override func set(_ value: Bool, forKey key: String) { set(value as Any, forKey: key) }
    override func removeObject(forKey defaultName: String) { set(nil, forKey: defaultName) }
}

private final class CheckGate: @unchecked Sendable {
    private let lock = NSLock()
    private var entered = false
    private var released = false
    private var waiters: [UUID: CheckedContinuation<Void, Error>] = [:]
    private var cancelledWaiterIDs: Set<UUID> = []

    var hasEntered: Bool { lock.withLock { entered } }

    func enter() {
        lock.withLock { entered = true }
    }

    func waitUntilEntered(timeout: Duration = .seconds(5), message: String) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + timeout
        while !hasEntered && clock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try requireUpdate(hasEntered, message)
    }

    func waitUntilReleased(ignoreCancellation: Bool) async throws {
        let id = UUID()
        if ignoreCancellation {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let alreadyReleased = lock.withLock {
                    guard !released else { return true }
                    waiters[id] = continuation
                    return false
                }
                if alreadyReleased { continuation.resume() }
            }
            return
        }

        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                let result: Result<Void, Error>? = lock.withLock {
                    if cancelledWaiterIDs.remove(id) != nil || Task.isCancelled {
                        return .failure(CancellationError())
                    }
                    if released { return .success(()) }
                    waiters[id] = continuation
                    return nil
                }
                if let result { continuation.resume(with: result) }
            }
        } onCancel: {
            let waiter = lock.withLock {
                let waiter = waiters.removeValue(forKey: id)
                if waiter == nil && !released { cancelledWaiterIDs.insert(id) }
                return waiter
            }
            waiter?.resume(throwing: CancellationError())
        }
    }

    func release() {
        let pending = lock.withLock {
            released = true
            let pending = waiters
            waiters.removeAll()
            cancelledWaiterIDs.removeAll()
            return pending
        }
        for waiter in pending.values { waiter.resume() }
    }
}

private actor RolloutProbe {
    let directory: URL
    let platform: String
    let key: UpdatePublicKey
    private var responses: [Data?]

    init(directory: URL, platform: String, key: UpdatePublicKey, responses: [Data?]) {
        self.directory = directory
        self.platform = platform
        self.key = key
        self.responses = responses
    }

    func select(_ channel: UpdateChannel) throws -> RolloutTarget? {
        guard !responses.isEmpty else { throw UpdateControllerCheckFailure("Unexpected policy request") }
        return try UpdateRollout.resolve(response: responses.removeFirst(), platform: platform, channel: channel,
                                         directory: directory, keys: [key], currentVersion: "0.7.0",
                                         currentBuild: 30, now: 150)
    }
}

private actor UpdateCheckFeed {
    enum Response: Sendable {
        case data(Data)
        case failure
        case gated(Data, CheckGate)
    }
    private var responses: [Response]
    private(set) var requests = 0
    private(set) var addresses: [URL] = []
    init(_ responses: [Response]) { self.responses = responses }
    func fetch(_ url: URL, _ version: String) async throws -> Data {
        requests += 1
        addresses.append(url)
        guard !responses.isEmpty else { throw URLError(.resourceUnavailable) }
        switch responses.removeFirst() {
        case .data(let data): return data
        case .failure: throw URLError(.notConnectedToInternet)
        case .gated(let data, let gate):
            gate.enter()
            try await gate.waitUntilReleased(ignoreCancellation: false)
            return data
        }
    }
}

private func requireRequests(_ feed: UpdateCheckFeed, _ expected: Int, _ message: String) async throws {
    let actual = await feed.requests
    try requireUpdate(actual == expected, message)
}

// No filesystem installation or application termination is performed by this fixture.
private final class UpdateCheckInstaller: UpdateInstalling, @unchecked Sendable {
    private let directory: URL
    private let progressCheckpoints: AsyncStream<Void>?
    private let lock = NSLock()
    private var verifying: (@Sendable () -> Void)?
    private var downloads = 0
    private var launches = 0
    private var discards = 0
    private var aborts = 0
    private var result: UpdateInstaller.InstallationResult?
    private typealias GateEntry = (gate: CheckGate, ignoreCancellation: Bool)
    private var downloadGates: [GateEntry] = []
    private var launchGates: [GateEntry] = []
    private var storedManualReason: String?
    private var storedIgnoresLaunchCancellation = false
    private var storedLaunchDelay: Duration = .milliseconds(150)
    var manualReason: String? {
        get { lock.withLock { storedManualReason } }
        set { lock.withLock { storedManualReason = newValue } }
    }
    var ignoresLaunchCancellation: Bool {
        get { lock.withLock { storedIgnoresLaunchCancellation } }
        set { lock.withLock { storedIgnoresLaunchCancellation = newValue } }
    }
    var launchDelay: Duration {
        get { lock.withLock { storedLaunchDelay } }
        set { lock.withLock { storedLaunchDelay = newValue } }
    }
    private var recordedOptions: UpdateInstaller.LaunchOptions?
    var downloadCount: Int { lock.withLock { downloads } }
    var launchCount: Int { lock.withLock { launches } }
    var discardCount: Int { lock.withLock { discards } }
    var abortCount: Int { lock.withLock { aborts } }
    var lastLaunchOptions: UpdateInstaller.LaunchOptions? { lock.withLock { recordedOptions } }

    init(directory: URL, result: UpdateInstaller.InstallationResult? = nil, progressCheckpoints: AsyncStream<Void>? = nil) {
        self.directory = directory; self.result = result
        self.progressCheckpoints = progressCheckpoints
    }
    func pauseNextDownload(ignoreCancellation: Bool = false) -> CheckGate {
        let gate = CheckGate()
        lock.withLock { downloadGates.append((gate, ignoreCancellation)) }
        return gate
    }

    func pauseNextLaunch(ignoreCancellation: Bool? = nil) -> CheckGate {
        let gate = CheckGate()
        lock.withLock { launchGates.append((gate, ignoreCancellation ?? storedIgnoresLaunchCancellation)) }
        return gate
    }

    func consumeResult() -> UpdateInstaller.InstallationResult? {
        lock.withLock { defer { result = nil }; return result }
    }
    func downloadAndStage(expectation: UpdateInstaller.Expectation,
                          progress: @escaping @Sendable (Int64, Int64?) -> Void,
                          onVerifying: @escaping @Sendable () -> Void,
                          onFallbackToFull: @escaping @Sendable () async throws -> Void) async throws -> UpdateInstaller.PreparedUpdate {
        lock.withLock { downloads += 1; verifying = onVerifying }
        var checkpoints = progressCheckpoints?.makeAsyncIterator()
        if let delta = expectation.delta {
            progress(delta.archive.size, delta.archive.size)
            onVerifying()
            try await onFallbackToFull()
        }
        progress(8, nil)
        let entry = lock.withLock { downloadGates.isEmpty ? nil : downloadGates.removeFirst() }
        if let entry {
            entry.gate.enter()
            try await entry.gate.waitUntilReleased(ignoreCancellation: entry.ignoreCancellation)
            try Task.checkCancellation()
        } else if checkpoints != nil {
            guard await checkpoints?.next() != nil else { throw CancellationError() }
        } else {
            try await Task.sleep(for: .milliseconds(150))
        }
        progress(16, 16)
        if checkpoints != nil {
            guard await checkpoints?.next() != nil else { throw CancellationError() }
        }
        onVerifying()
        try await Task.sleep(for: .milliseconds(50))
        return .init(applicationURL: directory.appendingPathComponent("QuietDesk.app"),
                     stagingDirectory: directory, expectation: expectation, manualInstallationReason: manualReason)
    }
    func emitLateVerification() { lock.withLock { verifying }?() }
    func installationAvailability() -> String? { manualReason }
    func launchInstaller(for prepared: UpdateInstaller.PreparedUpdate) async throws {
        try await launchInstaller(for: prepared, options: .init())
    }
    func launchInstaller(for prepared: UpdateInstaller.PreparedUpdate, options: UpdateInstaller.LaunchOptions) async throws {
        let entry = lock.withLock {
            launches += 1
            recordedOptions = options
            return launchGates.isEmpty ? nil : launchGates.removeFirst()
        }
        if let entry {
            entry.gate.enter()
            try await entry.gate.waitUntilReleased(ignoreCancellation: entry.ignoreCancellation)
        } else if ignoresLaunchCancellation {
            await Task.detached { try? await Task.sleep(for: .milliseconds(150)) }.value
        } else { try await Task.sleep(for: launchDelay) }
    }
    func abortPendingInstallation() { lock.withLock { aborts += 1 } }
    func discard(_ prepared: UpdateInstaller.PreparedUpdate) { lock.withLock { discards += 1 } }
    func cancel() {}
}

@main
@MainActor
private struct UpdateControllerChecks {
    static func main() async {
        _ = NSApplication.shared
        NSApp.setActivationPolicy(.accessory)
        let root = URL(fileURLWithPath: ProcessInfo.processInfo.environment["QUIETDESK_UPDATE_CONTROLLER_CHECK_ROOT"] ?? "work/update-controller-checks", isDirectory: true)
        var passed = 0, failed = 0
        func run(_ name: String, _ body: (URL) async throws -> Void) async {
            let directory = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
                defer { try? FileManager.default.removeItem(at: directory) }
                try await body(directory)
                passed += 1; print("PASS \(name)")
            } catch { failed += 1; print("FAIL \(name): \(error)") }
        }

        await run("Updater checks run with an independent bundle and isolated local data") { _ in
            try requireUpdate(Bundle.main.bundleIdentifier == "local.quietdesk.checks.updater", "Checks did not use their independent bundle identifier")
            let library = FileManager.default.urls(for: .libraryDirectory, in: .userDomainMask)[0]
            try requireUpdate(library.path.hasPrefix(root.path + "/home/"), "Checks did not isolate Foundation data paths")
        }

        await run("Rollout pause and invalid policy do not request latest or offer an old package") { directory in
            let data = try signedManifest()
            let fixture = try Fixture(directory: directory, responses: [.data(data)])
            let policy = rollout(directory, [Data("invalid".utf8), try policyData(data),
                                              try policyData(data, sequence: 2, paused: true)])
            let controller = fixture.controller(rollout: policy)
            defer { controller.shutdown() }
            controller.check(manual: false)
            try await settled(controller)
            try requireUpdate(controller.state == .failed && controller.manifest == nil, "Invalid policy was accepted")
            controller.check(manual: true, presentWindow: false)
            try await settled(controller)
            try requireUpdate(controller.channel == .stable && controller.manifest?.version == "0.8.0", "Stable offer missing")
            controller.check(manual: false)
            try await settled(controller)
            try requireUpdate(controller.manifest == nil && controller.state == .upToDate, "Pause retained a stale offer")
            let addresses = await fixture.feed.addresses
            try requireUpdate(addresses.map(\.absoluteString) == ["https://github.com/nXiaoK/QuietDesk/releases/download/v0.8.0/QuietDesk-update.json"],
                              "A paused or untrusted policy used an unversioned feed")
        }

        await run("Rollout requires the signed target digest, package path, build and manifest signature") { directory in
            let valid = try signedManifest()
            let broken = [try signedManifest(build: 35), try signedManifest(archiveName: "other.zip"),
                          try signedManifest(key: Curve25519.Signing.PrivateKey()), valid + Data([0x20])]
            for (i, data) in broken.enumerated() {
                let fixture = try Fixture(directory: directory, responses: [.data(data)])
                let selection = try policyData(i == broken.count - 1 ? valid : data, sequence: i + 1)
                let controller = fixture.controller(rollout: rollout(directory, [selection]))
                controller.check(manual: false)
                try await settled(controller)
                try requireUpdate(controller.state == .failed && controller.manifest == nil, "Accepted mismatch \(i)")
                controller.shutdown()
            }
        }

        await run("A newer pause stops downloads and revokes a staged update before installation") { directory in
            let data = try signedManifest()
            let fixture = try Fixture(directory: directory, responses: [.data(data), .data(data)])
            let installer = UpdateCheckInstaller(directory: directory)
            let policy = rollout(directory, [try policyData(data), try policyData(data, sequence: 2, paused: true),
                                              try policyData(data, sequence: 3), nil, try policyData(data, sequence: 4, paused: true)])
            let controller = fixture.controller(installer: installer, rollout: policy)
            defer { controller.shutdown() }
            controller.check(manual: false)
            try await settled(controller)
            controller.download()
            try await settled(controller)
            try requireUpdate(controller.manifest == nil && installer.downloadCount == 0, "Downloaded a paused version")
            controller.check(manual: false)
            try await settled(controller)
            controller.download()
            try await settled(controller)
            try requireUpdate(controller.state == .ready, "Trusted cached policy was not reused")
            controller.install()
            try await settled(controller)
            try requireUpdate(installer.discardCount == 1 && installer.launchCount == 0 && controller.manifest == nil,
                              "Staged application escaped a later pause")
        }

        await run("Rollout revocation blocks background installation and fallback to a full download") { directory in
            let url = URL(string: "https://github.com/nXiaoK/QuietDesk/releases/download/v0.8.0/QuietDesk-0.8.0-macOS-universal-from-0.7.0-30.qdelta")!
            let delta = UpdateDelta(fromVersion: "0.7.0", fromBuild: 30,
                                    archive: .init(url: url, size: 8, sha256: String(repeating: "a", count: 64)))
            for (i, patch) in [nil, delta].enumerated() {
                let data = try signedManifest(delta: patch)
                let runDirectory = directory.appendingPathComponent(String(i))
                try FileManager.default.createDirectory(at: runDirectory, withIntermediateDirectories: true)
                let fixture = try Fixture(directory: runDirectory, responses: [.data(data)])
                let installer = UpdateCheckInstaller(directory: directory)
                let policy = rollout(runDirectory, [try policyData(data), nil, try policyData(data, sequence: 2, paused: true)])
                let controller = fixture.controller(installer: installer, rollout: policy)
                controller.setAutomaticInstall(true, checkImmediatelyIfIdle: false)
                controller.tick(now: fixture.now)
                try await settled(controller)
                try requireUpdate(installer.launchCount == 0 && installer.downloadCount == 1 && controller.manifest == nil
                                  && installer.discardCount == (patch == nil ? 1 : 0), "Auto install or fallback ignored pause")
                controller.shutdown()
            }
        }

        await run("Switching channels cancels an outstanding check, persists opt-in and excludes beta deltas") { directory in
            let url = URL(string: "https://github.com/nXiaoK/QuietDesk/releases/download/v0.8.0/QuietDesk-0.8.0-macOS-universal-from-0.7.0-30.qdelta")!
            let delta = UpdateDelta(fromVersion: "0.7.0", fromBuild: 30,
                                    archive: .init(url: url, size: 8, sha256: String(repeating: "a", count: 64)))
            let data = try signedManifest(delta: delta)
            let gate = CheckGate()
            defer { gate.release() }
            let fixture = try Fixture(directory: directory, responses: [.gated(data, gate), .data(data)])
            let policy = rollout(directory, [try policyData(data), try policyData(data, channel: .beta)])
            let controller = fixture.controller(rollout: policy)
            defer { controller.shutdown() }
            controller.check(manual: false)
            try await gate.waitUntilEntered(message: "Missing in-flight stable request")
            controller.setChannel(.beta)
            controller.check(manual: false)
            try await settled(controller)
            guard let offer = controller.manifest else { throw UpdateControllerCheckFailure("Missing beta offer") }
            try requireUpdate(controller.downloadSize(for: offer) == offer.archive.size, "Beta used a stable delta")
            let restored = fixture.controller(defaults: UpdateCheckDefaults(file: directory.appendingPathComponent("defaults.plist")),
                                               rollout: policy)
            try requireUpdate(restored.channel == .beta, "Lost beta opt-in after restart")
            restored.setChannel(.stable)
            try requireUpdate(restored.manifest == nil && restored.channel == .stable, "Stable retained beta state")
            restored.shutdown()
        }

        await run("iOS persists voluntary beta entry and rechecks the exact IPA before opening it") { directory in
            let ipa = URL(string: "https://github.com/nXiaoK/QuietDesk/releases/download/v0.8.0/QuietDesk-0.8.0-iOS-unsigned.ipa")!
            let data = try signedIOSManifest(ipa)
            try Data(#"{"autoCheckEnabled":false,"skippedVersion":"0.8.0"}"#.utf8)
                .write(to: directory.appendingPathComponent("update_state.json"))
            let feed = UpdateCheckFeed([.data(data), .data(data)])
            let policy = rollout(directory, [try policyData(data, platform: "ios", channel: .beta), nil,
                                              try policyData(data, platform: "ios", channel: .beta, sequence: 2, paused: true)],
                                 platform: "ios")
            let first = mobile(directory, policy, feed)
            try requireUpdate(first.channel == .stable && !first.autoCheckEnabled, "Old iOS preferences were not preserved")
            first.setChannel(.beta)
            let manager = mobile(directory, policy, feed)
            try requireUpdate(manager.channel == .beta, "iOS did not restore explicit beta opt-in")
            await manager.checkForUpdates(manual: false)
            let allowed = await manager.confirmLink(ipa)
            let revoked = await manager.confirmLink(ipa)
            try requireUpdate(allowed && !revoked, "iOS failed to recheck the IPA")
            let urls = await feed.addresses
            try requireUpdate(urls.count == 2 && urls.allSatisfy { $0.absoluteString == "https://github.com/nXiaoK/QuietDesk/releases/download/v0.8.0/QuietDesk-ios-update.json" },
                              "iOS requested a different feed or ignored a pause")
            manager.setChannel(.stable)
            try requireUpdate(mobile(directory, policy, feed).channel == .stable, "iOS failed to leave the beta")
        }

        await run("iOS cancels stale feed responses and rejects a signed but mismatched IPA path") { directory in
            let wrong = try signedIOSManifest(URL(string: "https://github.com/nXiaoK/QuietDesk/releases/download/v0.8.0/other.ipa")!)
            let gate = CheckGate()
            defer { gate.release() }
            let feed = UpdateCheckFeed([.gated(wrong, gate), .data(wrong)])
            let policy = rollout(directory, [try policyData(wrong, platform: "ios"),
                                              try policyData(wrong, platform: "ios", channel: .beta)], platform: "ios")
            let manager = mobile(directory, policy, feed)
            let old = Task { await manager.checkForUpdates(manual: false) }
            try await gate.waitUntilEntered(message: "No iOS stable request")
            manager.setChannel(.beta)
            await old.value
            try requireUpdate(manager.status == .idle, "Cancelled iOS request changed state")
            await manager.checkForUpdates(manual: true)
            guard case .failed = manager.status else { throw UpdateControllerCheckFailure("Signed wrong IPA was accepted") }
        }

        await run("Unasked update consent sends no automatic requests and manual checks preserve it") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            let controller = fixture.controller()
            defer { controller.shutdown(); controller.later() }
            controller.tick(now: fixture.now)
            await drain()
            try await requireRequests(fixture.feed, 0, "Unasked preference performed an automatic request")
            try requireUpdate(controller.autoCheckPreference == nil, "Unasked preference became an implicit choice")
            controller.check(manual: true, now: fixture.now)
            controller.later()
            try await settled(controller)
            try requireUpdate(controller.manifest?.version == "0.8.0", "Manual request could not find a version")
            try requireUpdate(controller.autoCheckPreference == nil && fixture.defaults.object(forKey: "autoCheckUpdates") == nil, "Manual request changed consent")
        }

        await run("First consent queues behind other prompts and withdraws without choosing when a host connects") { directory in
            let fixture = try Fixture(directory: directory, responses: [])
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 250),
                                  styleMask: [.titled], backing: .buffered, defer: false)
            window.title = "合成更新询问检查"
            window.orderFront(nil)
            var context = UpdateSessionContext(mainWindowVisible: true, applicationActive: true, hasOtherPrompt: true)
            let controller = fixture.controller(context: { context }, window: window)
            defer { controller.shutdown(); controller.later(); window.orderOut(nil) }
            controller.tick(now: fixture.now)
            await drain()
            try requireUpdate(window.attachedSheet == nil, "Consent overlapped an existing prompt")
            context.hasOtherPrompt = false
            controller.tick(now: fixture.now)
            await drain()
            try requireUpdate(window.attachedSheet != nil, "Consent did not resume after another prompt closed")
            context.hasHostConnection = true
            controller.tick(now: fixture.now)
            await drain()
            try requireUpdate(window.attachedSheet == nil && controller.autoCheckPreference == nil,
                              "Consent remained in a host session or dismissal saved a choice")
            context.hasHostConnection = false
            controller.tick(now: fixture.now)
            await drain()
            guard let sheet = window.attachedSheet else { throw UpdateControllerCheckFailure("Consent was not requeued") }
            window.endSheet(sheet, returnCode: .alertSecondButtonReturn)
            await drain()
            try requireUpdate(controller.autoCheckPreference == false, "Explicit consent choice was not persisted")
            try await requireRequests(fixture.feed, 0, "Consent dismissal performed a network request")
        }

        await run("Automatic checks respect a skipped version and manual checks still offer it") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest()), .data(try signedManifest())])
            fixture.defaults.set(true, forKey: "autoCheckUpdates")
            fixture.defaults.set("0.8.0", forKey: "skippedUpdateVersion")
            let controller = fixture.controller()
            defer { controller.shutdown(); controller.later() }
            controller.tick(now: fixture.now)
            try await settled(controller)
            try requireUpdate(controller.manifest == nil, "Skipped version was offered automatically")
            controller.check(manual: true)
            controller.later()
            try await settled(controller)
            try requireUpdate(controller.manifest?.version == "0.8.0", "Manual check hid the skipped version")
            try requireUpdate(fixture.defaults.string(forKey: "skippedUpdateVersion") == "0.8.0", "Checking silently changed the skip")
            controller.skip()
            try requireUpdate(controller.manifest == nil && controller.state == .idle, "Skip did not dismiss the version")
        }

        await run("Checking, dismissing, failure and cancellation never manufacture or change a skip") { directory in
            let cancelCheckGate = CheckGate()
            defer { cancelCheckGate.release() }
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest()), .failure, .gated(try signedManifest(), cancelCheckGate)])
            fixture.defaults.set("0.7.1", forKey: "skippedUpdateVersion")
            let controller = fixture.controller()
            defer { controller.shutdown(); controller.later() }
            controller.check(manual: false)
            try await settled(controller)
            controller.later()
            try requireUpdate(fixture.defaults.string(forKey: "skippedUpdateVersion") == "0.7.1", "Later changed skipped version")
            controller.check(manual: false)
            try await settled(controller)
            try requireUpdate(controller.state == .failed, "Network failure was not reported")
            try requireUpdate(fixture.defaults.string(forKey: "skippedUpdateVersion") == "0.7.1", "Failure changed skipped version")
            controller.check(manual: false)
            try await cancelCheckGate.waitUntilEntered(message: "Check did not reach the feed before cancellation")
            controller.cancel()
            try await settled(controller)
            try requireUpdate(!controller.busy && fixture.defaults.string(forKey: "skippedUpdateVersion") == "0.7.1", "Cancellation changed skip or retained operation")
        }

        await run("One update check runs at a time and a cancelled check cannot overwrite its replacement") { directory in
            let firstCheckGate = CheckGate()
            defer { firstCheckGate.release() }
            let fixture = try Fixture(directory: directory, responses: [.gated(try signedManifest(), firstCheckGate), .data(try signedManifest(version: "0.8.1", build: 32))])
            let controller = fixture.controller()
            defer { controller.shutdown(); controller.later() }
            for _ in 0..<10 { controller.check(manual: false) }
            try await firstCheckGate.waitUntilEntered(message: "First check did not reach the feed")
            try await requireRequests(fixture.feed, 1, "Concurrent triggers started multiple requests")
            controller.cancel()
            try await settled(controller)
            controller.check(manual: false)
            try await settled(controller)
            await drain()
            try await requireRequests(fixture.feed, 2, "Replacement request did not start")
            try requireUpdate(controller.manifest?.version == "0.8.1" && controller.state == .available, "Cancelled result changed newer request")
        }

        await run("Progress uses received bytes, unknown lengths remain unknown and late callbacks preserve ready state") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            let (checkpoints, proceed) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
            let installer = UpdateCheckInstaller(directory: directory, progressCheckpoints: checkpoints)
            let controller = fixture.controller(installer: installer)
            defer { controller.shutdown(); controller.later(); proceed.finish() }
            controller.check(manual: false)
            try await settled(controller)
            controller.download()
            try await expectDownloadProgress(controller, received: 8, total: nil,
                                             message: "Unknown response length was estimated or real bytes were lost")
            proceed.yield(())
            try await expectDownloadProgress(controller, received: 16, total: 16,
                                             message: "The final download progress did not report both real byte counts")
            proceed.yield(())
            try await settled(controller)
            try requireUpdate(controller.state == .ready && controller.receivedBytes == 16 && controller.totalBytes == 16,
                              "Verified download did not become ready with its byte count")
            installer.emitLateVerification()
            await drain()
            try requireUpdate(controller.state == .ready, "Late callback regressed ready state")
            controller.cancel()
            try requireUpdate(controller.state == .available && installer.discardCount == 1, "Cancelling ready update retained staging")
            try requireUpdate(fixture.defaults.string(forKey: "skippedUpdateVersion") == nil, "Cancelling ready update skipped it")
        }

        await run("Matching delta advertises its size and failed reconstruction resets the UI to full download") { directory in
            let patch = UpdateArchive(url: URL(string: "https://github.com/nXiaoK/QuietDesk/releases/download/v0.8.0/patch.qdelta")!,
                                      size: 4, sha256: String(repeating: "b", count: 64))
            let delta = UpdateDelta(fromVersion: "0.7.0", fromBuild: 30, archive: patch)
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest(delta: delta))])
            let (checkpoints, proceed) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingNewest(2))
            let installer = UpdateCheckInstaller(directory: directory, progressCheckpoints: checkpoints)
            let controller = fixture.controller(installer: installer)
            defer { controller.shutdown(); controller.later(); proceed.finish() }
            controller.check(manual: false)
            try await settled(controller)
            guard let manifest = controller.manifest else { throw UpdateControllerCheckFailure("Missing signed update") }
            try requireUpdate(controller.downloadSize(for: manifest) == 4, "The full size was shown for a matching patch")
            controller.download()
            try await expectDownloadProgress(controller, received: 8, total: nil, message: "Full download progress did not resume")
            try requireUpdate(controller.downloadSize(for: manifest) == 16 && controller.message.contains("完整更新"),
                              "Fallback retained the delta size or status")
            proceed.yield(()); proceed.yield(())
            try await settled(controller)
            try requireUpdate(controller.state == .ready && controller.downloadSize(for: manifest) == 16, "Full fallback lost ready state")
        }

        await run("Cancellation keeps the task exclusive until cleanup and allows a fresh download afterwards") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            let installer = UpdateCheckInstaller(directory: directory)
            let controller = fixture.controller(installer: installer)
            defer { controller.shutdown(); controller.later() }
            controller.check(manual: false)
            try await settled(controller)
            let downloadGate = installer.pauseNextDownload(ignoreCancellation: true)
            defer { downloadGate.release() }
            controller.download()
            try await downloadGate.waitUntilEntered(message: "Download did not start before cancellation")
            controller.cancel()
            controller.download()
            try requireUpdate(installer.downloadCount == 1, "Replacement started before cancellation cleanup")
            downloadGate.release()
            try await settled(controller)
            controller.download()
            try await settled(controller)
            try requireUpdate(installer.downloadCount == 2 && controller.state == .ready, "Download did not recover after cancellation")
        }

        await run("Connected hosts may download but cannot launch or hand off installation") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            let installer = UpdateCheckInstaller(directory: directory)
            var context = UpdateSessionContext(hasHostConnection: true)
            var terminations = 0
            let controller = fixture.controller(context: { context }, installer: installer, terminate: { terminations += 1 })
            defer { controller.shutdown(); controller.later() }
            controller.check(manual: false)
            try await settled(controller)
            controller.download()
            try await settled(controller)
            controller.install()
            try requireUpdate(installer.launchCount == 0 && controller.state == .ready, "Connected host started installer")
            context.hasHostConnection = false
            let hostArrivalGate = installer.pauseNextLaunch(ignoreCancellation: true)
            defer { hostArrivalGate.release() }
            controller.install()
            try await hostArrivalGate.waitUntilEntered(message: "Installer did not begin readiness before host arrival")
            context.hasHostConnection = true
            hostArrivalGate.release()
            try await settled(controller)
            try requireUpdate(installer.launchCount == 1 && installer.abortCount > 0 && terminations == 0 && controller.state == .ready,
                              "Host connection arriving during readiness caused an application exit")
            context.hasHostConnection = false
            let cancelGate = installer.pauseNextLaunch(ignoreCancellation: true)
            defer { cancelGate.release() }
            controller.install()
            try await cancelGate.waitUntilEntered(message: "Installer did not begin readiness before cancellation")
            controller.cancel()
            cancelGate.release()
            try await settled(controller)
            try requireUpdate(installer.launchCount == 2 && terminations == 0 && controller.state == .available,
                              "Cancelled installer still handed off or did not start")
        }

        await run("A prepared incoming host session checks once and presents only on the shared-screen path") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            fixture.defaults.set(true, forKey: "autoCheckUpdates")
            fixture.defaults.set(fixture.now, forKey: "lastUpdateCheck")
            var context = UpdateSessionContext()
            let changes = PassthroughSubject<Void, Never>()
            let controller = UpdateController(info: fixture.info, defaults: fixture.defaults,
                launchedAt: fixture.now, clock: { fixture.now }, sessionContext: { context },
                contextChanges: changes.eraseToAnyPublisher(),
                loadFeed: { [feed = fixture.feed] url, version in try await feed.fetch(url, version) })
            defer { controller.shutdown(); controller.later() }
            var screenRequests = 0
            controller.preferredHostScreen = { screenRequests += 1; return NSScreen.main }

            context.hasHostConnection = true
            context.isSharing = true
            context.isHostConnectionPreparing = true
            context.hostConnectionID = UUID()
            changes.send()
            await drain()
            try await requireRequests(fixture.feed, 0, "A host in capability negotiation triggered a check")

            context.isHostConnectionPreparing = false
            context.isHostQualityProbeSession = true
            changes.send()
            controller.tick(now: fixture.now)
            await drain()
            try await requireRequests(fixture.feed, 0, "The quality probe triggered an update request")
            try requireUpdate(screenRequests == 0 && visibleUpdatePanel() == nil, "The quality probe showed an update panel")

            context.hostConnectionID = UUID()
            context.isHostQualityProbeSession = false
            changes.send()
            await drain()
            try await settled(controller)
            try await requireRequests(fixture.feed, 1, "An incoming host session did not trigger exactly one independent check")
            let panel = visibleUpdatePanel()
            try requireUpdate(controller.manifest?.version == "0.8.0" && screenRequests == 1 && panel != nil,
                              "An available update was not shown for the remote controller")
            try requireUpdate(panel?.collectionBehavior == [.moveToActiveSpace, .fullScreenAuxiliary],
                              "The remote update panel did not follow the active Space")
            try requireUpdate(!controller.showBanner && controller.installBlocked, "The host offer changed default banner or install policy")
            for _ in 0..<4 { changes.send(); controller.tick(now: fixture.now) }
            await drain()
            try await requireRequests(fixture.feed, 1, "The same session triggered more than one request")
            try requireUpdate(screenRequests == 1, "The same session presented its window twice")

            context.hasHostConnection = false
            context.hostConnectionID = nil
            changes.send()
            await drain()
            try requireUpdate(visibleUpdatePanel() == nil, "A remote-only offer outlived its session")
        }

        await run("Host reconnect checks have a 60-second cooldown and silently handle failure or a current version") { directory in
            let fixture = try Fixture(directory: directory, responses: [.failure, .data(try signedManifest(version: "0.7.0", build: 30))])
            fixture.defaults.set(true, forKey: "autoCheckUpdates")
            var context = UpdateSessionContext(hasHostConnection: true, hostConnectionID: UUID())
            let controller = fixture.controller(context: { context })
            defer { controller.shutdown(); controller.later() }
            controller.tick(now: fixture.now)
            try await settled(controller)
            try requireUpdate(controller.state == .failed && visibleUpdatePanel() == nil,
                              "A failed host check opened the update panel")
            context.hostConnectionID = UUID()
            controller.tick(now: fixture.now.addingTimeInterval(59))
            try await requireRequests(fixture.feed, 1, "A new session bypassed the host check cooldown")
            context.hostConnectionID = UUID()
            controller.tick(now: fixture.now.addingTimeInterval(60))
            try await settled(controller)
            try await requireRequests(fixture.feed, 2, "A session after the cooldown did not check")
            try requireUpdate(controller.state == .upToDate && visibleUpdatePanel() == nil,
                              "An up-to-date host check opened the update panel")
        }

        await run("A cached update is shown immediately to a new host session, respecting the original check preference") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            var context = UpdateSessionContext()
            let controller = fixture.controller(context: { context })
            defer { controller.shutdown(); controller.later() }
            controller.check(manual: false)
            try await settled(controller)
            context.hasHostConnection = true
            context.hostConnectionID = UUID()
            controller.tick(now: fixture.now)
            try requireUpdate(visibleUpdatePanel() == nil, "A cached update bypassed automatic-check consent")
            controller.setAutomaticChecks(true)
            controller.tick(now: fixture.now)
            try requireUpdate(visibleUpdatePanel() != nil, "The new host session did not get its cached update")
            try await requireRequests(fixture.feed, 1, "Showing the cached version unnecessarily checked again")
        }

        await run("Explicit host restart waits for installer readiness and host teardown before a single normal quit") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            let installer = UpdateCheckInstaller(directory: directory)
            let context = UpdateSessionContext(hasHostConnection: true, isSharing: true,
                                               isHostDesktopSharing: true, autoStartSharing: true, hostConnectionID: UUID())
            var events: [String] = []
            var optionsAtPreparation: UpdateInstaller.LaunchOptions?
            let controller = fixture.controller(context: { context }, installer: installer, terminate: { events.append("quit") })
            defer { controller.shutdown(); controller.later() }
            controller.onPrepareHostUpdateRestart = { version in
                optionsAtPreparation = installer.lastLaunchOptions
                events.append("prepare " + version)
                await drain()
                events.append("prepared")
            }
            controller.check(manual: false)
            try await settled(controller)
            controller.download()
            try await settled(controller)
            controller.install()
            try requireUpdate(controller.installBlocked && !controller.showBanner && installer.launchCount == 0,
                              "The regular install path bypassed the connected-host gate")

            controller.installDisconnectingHost(now: fixture.now)
            let deadline = Date().addingTimeInterval(5)
            while events.last != "quit" && Date() < deadline { await drain() }
            try requireUpdate(events == ["prepare 0.8.0", "prepared", "quit"], "Quit did not wait for the host's restart preparation")
            try requireUpdate(installer.launchCount == 1 && optionsAtPreparation?.automatic == false
                && optionsAtPreparation?.resumeHostSharing == true,
                "Host restart did not preserve sharing when launch-at-startup sharing was enabled")
            controller.shutdown()
            try requireUpdate(installer.abortCount == 0 && installer.discardCount == 0,
                              "Host restart cleanup cancelled a successful installer handoff")
        }

        await run("Explicit download and host restart stages once and then uses the connected-host exception") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            let installer = UpdateCheckInstaller(directory: directory)
            let context = UpdateSessionContext(hasHostConnection: true, hostConnectionID: UUID())
            var notice: String?
            var terminations = 0
            let controller = fixture.controller(context: { context }, installer: installer, terminate: { terminations += 1 })
            defer { controller.shutdown(); controller.later() }
            controller.onPrepareHostUpdateRestart = { notice = $0 }
            controller.check(manual: false)
            try await settled(controller)
            controller.downloadAndInstallDisconnectingHost()
            let deadline = Date().addingTimeInterval(5)
            while terminations == 0 && Date() < deadline { await drain() }
            try requireUpdate(installer.downloadCount == 1 && installer.launchCount == 1 && terminations == 1 && notice == "0.8.0"
                && installer.lastLaunchOptions?.resumeHostSharing == true,
                "The verified download did not continue into an explicit sharing-restoring restart")
        }

        await run("A replacement remote host must confirm again before either download or helper handoff can disconnect it") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            let installer = UpdateCheckInstaller(directory: directory)
            var context = UpdateSessionContext(hasHostConnection: true, hostConnectionID: UUID())
            var preparations = 0
            var terminations = 0
            let controller = fixture.controller(context: { context }, installer: installer, terminate: { terminations += 1 })
            defer { controller.shutdown(); controller.later() }
            controller.onPrepareHostUpdateRestart = { _ in preparations += 1 }

            controller.check(manual: false)
            try await settled(controller)
            controller.downloadAndInstallDisconnectingHost()
            context.hostConnectionID = UUID()
            try await settled(controller)
            try requireUpdate(controller.state == .ready && installer.downloadCount == 1 && installer.launchCount == 0,
                              "A newly connected host inherited restart confirmation during download")

            let replacementGate = installer.pauseNextLaunch()
            defer { replacementGate.release() }
            controller.installDisconnectingHost()
            try await replacementGate.waitUntilEntered(message: "Installer did not begin readiness before host replacement")
            context.hostConnectionID = UUID()
            replacementGate.release()
            try await settled(controller)
            try requireUpdate(controller.state == .ready && installer.launchCount == 1
                && installer.abortCount == 1 && preparations == 0 && terminations == 0,
                "A new host arriving during helper readiness was disconnected without confirmation")

            controller.installDisconnectingHost()
            context.hasHostConnection = false
            context.hostConnectionID = nil
            let quitDeadline = Date().addingTimeInterval(5)
            while terminations == 0 && Date() < quitDeadline { await drain() }
            try requireUpdate(terminations == 1 && preparations == 1 && installer.launchCount == 2,
                              "Disconnecting a confirmed session without a replacement blocked the update")
        }

        await run("A ready installer handoff requests a single normal application termination and preserves staging") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            let installer = UpdateCheckInstaller(directory: directory)
            installer.launchDelay = .milliseconds(400)
            var terminations = 0
            let controller = fixture.controller(installer: installer, terminate: { terminations += 1 })
            defer { controller.shutdown() }
            controller.check(manual: false)
            try await settled(controller)
            controller.download()
            try await settled(controller)
            controller.install()
            let deadline = Date().addingTimeInterval(5)
            while terminations == 0 && Date() < deadline { await drain() }
            try requireUpdate(terminations == 1, "Installer handoff did not request application termination")
            controller.install()
            controller.shutdown()
            try requireUpdate(terminations == 1 && installer.launchCount == 1 && installer.discardCount == 0 && installer.abortCount == 0,
                              "Handoff was duplicated or shutdown removed files needed by the installer")
        }

        await run("Manual installation and newer system requirements do not start the installer") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest()),
                .data(try signedManifest(minimumSystemVersion: "999.0"))])
            let installer = UpdateCheckInstaller(directory: directory)
            installer.manualReason = "合成的只读磁盘。"
            let controller = fixture.controller(installer: installer)
            defer { controller.shutdown(); controller.later() }
            controller.check(manual: false)
            try await settled(controller)
            controller.download()
            try await settled(controller)
            controller.install()
            try requireUpdate(controller.needsManualInstall && installer.launchCount == 0, "Manual-only staged update started installation")
            controller.cancel()
            controller.check(manual: false)
            try await settled(controller)
            controller.download()
            try requireUpdate(controller.requiredSystemVersion == "999.0" && !controller.needsManualInstall && installer.downloadCount == 1,
                              "Unsupported macOS offered an installable download")
        }

        await run("Installation results restore a one-time notice without cancellation side effects") { directory in
            let fixture = try Fixture(directory: directory, responses: [])
            let installer = UpdateCheckInstaller(directory: directory, result: .init(version: "0.8.0", build: 31,
                succeeded: true, message: "已更新到 0.8.0。", restartObserved: true))
            let controller = fixture.controller(installer: installer)
            controller.start()
            try requireUpdate(controller.completionNotice == "已更新到 0.8.0。" && controller.state == .upToDate,
                              "Startup did not consume the installer result")
            controller.shutdown()
            try requireUpdate(controller.message == "已更新到 0.8.0。" && controller.state == .upToDate,
                              "Idle shutdown manufactured an update cancellation")
            let restarted = fixture.controller(installer: installer)
            restarted.start()
            try requireUpdate(restarted.completionNotice == nil, "Installer result was presented twice")
            restarted.shutdown()
        }

        await run("Daily update check time persists across controller and defaults instances") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest()), .data(try signedManifest())])
            fixture.defaults.set(true, forKey: "autoCheckUpdates")
            let first = fixture.controller()
            first.tick(now: fixture.now)
            try await settled(first)
            first.shutdown()
            try requireUpdate(!fixture.defaults.writeFailed, "Preferences could not persist")
            let restartedDefaults = UpdateCheckDefaults(file: directory.appendingPathComponent("defaults.plist"))
            let second = fixture.controller(defaults: restartedDefaults)
            defer { second.shutdown(); second.later() }
            second.tick(now: fixture.now.addingTimeInterval(86_399))
            await drain()
            try await requireRequests(fixture.feed, 1, "Restart bypassed the daily limit")
            second.tick(now: fixture.now.addingTimeInterval(86_400))
            try await settled(second)
            try await requireRequests(fixture.feed, 2, "Daily boundary did not re-enable check")
        }

        await run("Automatic update banners wait through control, fullscreen and shared sessions") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            var context = UpdateSessionContext()
            let controller = fixture.controller(context: { context })
            defer { controller.shutdown(); controller.later() }
            controller.check(manual: false)
            try await settled(controller)
            try requireUpdate(controller.showBanner, "Available update had no banner in idle context")
            context.isControlling = true
            try requireUpdate(!controller.showBanner, "Controlling session showed automatic banner")
            context.isControlling = false; context.isFullScreen = true
            try requireUpdate(!controller.showBanner, "Fullscreen session showed automatic banner")
            context.isFullScreen = false; context.isSharing = true; context.hasHostConnection = true
            try requireUpdate(!controller.showBanner && controller.installBlocked, "Connected host offered banner or installation")
            context.isSharing = false; context.hasHostConnection = false; context.hasActiveConnection = true
            try requireUpdate(!controller.showBanner, "Active connection showed automatic banner")
            context.hasActiveConnection = false
            try requireUpdate(controller.showBanner && !controller.installBlocked, "Banner or installation did not recover after session")
            controller.dismissBanner()
            try requireUpdate(!controller.showBanner && controller.menuTitle.contains("0.8.0"), "Dismissing banner hid the menu update")
        }

        await run("Unchanged session context bursts do not re-emit UpdateController objectWillChange") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            var context = UpdateSessionContext()
            let changes = PassthroughSubject<Void, Never>()
            let controller = UpdateController(info: fixture.info, defaults: fixture.defaults,
                launchedAt: fixture.now.addingTimeInterval(-120), sessionContext: { context },
                contextChanges: changes.eraseToAnyPublisher(),
                loadFeed: { [feed = fixture.feed] url, version in try await feed.fetch(url, version) })
            defer { controller.shutdown(); controller.later() }
            controller.check(manual: false)
            try await settled(controller)
            await drain()
            var notifications = 0
            let cancellable = controller.objectWillChange.sink { notifications += 1 }
            defer { cancellable.cancel() }
            for _ in 0..<20 { changes.send() }
            await drain()
            try requireUpdate(notifications == 0, "Unrelated model ticks triggered \(notifications) UpdateController invalidations")
            context.isControlling = true
            changes.send()
            await drain()
            try requireUpdate(notifications == 1 && !controller.showBanner, "Entering control did not emit exactly one UpdateController invalidation")
            for _ in 0..<10 { changes.send() }
            await drain()
            try requireUpdate(notifications == 1, "Repeated ticks during control re-emitted UpdateController invalidations")
            context.isControlling = false
            changes.send()
            await drain()
            try requireUpdate(notifications == 2 && controller.showBanner, "Exiting control did not restore banner with one invalidation")
        }

        await run("Feed network and authentication failures are reported without changing preferences") { directory in
            let key = signingKey
            var bad = try signedManifest()
            bad[bad.count / 2] ^= 1
            let fixture = try Fixture(directory: directory, responses: [.failure, .data(bad), .data(try signedManifest(key: Curve25519.Signing.PrivateKey()))])
            let controller = fixture.controller()
            defer { controller.shutdown(); controller.later() }
            for _ in 0..<3 {
                controller.check(manual: false)
                try await settled(controller)
                try requireUpdate(controller.state == .failed && !controller.message.isEmpty, "Feed failure was hidden")
                try requireUpdate(controller.manifest == nil && controller.autoCheckPreference == nil, "Failure changed manifest or consent")
            }
            try requireUpdate(key.publicKey.rawRepresentation.count == 32, "Fixture signing key changed")
        }

        await run("Authenticated future schemas offer a safe manual update instead of installation") { directory in
            let payload = try JSONSerialization.data(withJSONObject: ["schema": 2,
                "releaseNotesURL": "https://github.com/nXiaoK/QuietDesk/releases/latest"])
            let fixture = try Fixture(directory: directory, responses: [.data(try signedPayload(payload))])
            let controller = fixture.controller()
            defer { controller.shutdown(); controller.later() }
            controller.check(manual: false)
            try await settled(controller)
            try requireUpdate(controller.state == .available && controller.needsManualInstall, "Future schema did not offer manual update")
            try requireUpdate(controller.manifest == nil && controller.manualReleaseURL?.host == "github.com", "Future schema was treated as installable")
        }

        await run("Empty keys, production loopback and unsafe feed credentials disable the updater") { directory in
            let fixture = try Fixture(directory: directory, responses: [])
            var empty = fixture.info; empty["QuietDeskUpdatePublicKeys"] = []
            var production = fixture.info; production["CFBundleIdentifier"] = "local.quietdesk.app"
            production["QuietDeskUpdateFeedURL"] = "http://127.0.0.1:1234/QuietDesk-update.json"
            var credentials = fixture.info
            credentials["QuietDeskUpdateFeedURL"] = "https://user:secret@github.com/nXiaoK/QuietDesk/releases/latest/download/QuietDesk-update.json"
            for info in [empty, production, credentials] {
                let controller = fixture.controller(info: info)
                controller.tick(now: fixture.now)
                controller.check(manual: false)
                try requireUpdate(!controller.enabled && !controller.busy, "Unsafe or unconfigured feed was enabled")
                controller.shutdown()
            }
            try await requireRequests(fixture.feed, 0, "Disabled updater made a request")
        }

        await run("Production feed loading validates responses, size bounds, redirects, cookies and timeout") { directory in
            guard let base = ProcessInfo.processInfo.environment["QUIETDESK_UPDATE_CONTROLLER_CHECK_FEED"],
                  let endpoint = URL(string: base) else { throw UpdateControllerCheckFailure("Missing loopback fixture") }
            let fixture = try Fixture(directory: directory, responses: [])
            let document = root.appendingPathComponent("http-root/feed.json")
            try signedManifest().write(to: document, options: .atomic)
            @MainActor func controller(_ path: String) -> UpdateController {
                var info = fixture.info
                info["QuietDeskUpdateFeedURL"] = endpoint.appendingPathComponent(path).absoluteString
                return UpdateController(info: info, defaults: fixture.defaults,
                    launchedAt: fixture.now.addingTimeInterval(-120))
            }
            for path in ["valid", "cookies"] {
                let update = controller(path)
                update.check(manual: false)
                try await settled(update)
                try requireUpdate(update.state == .available && update.manifest?.version == "0.8.0", "Production loader rejected valid response or sent cookies")
                update.shutdown()
            }
            for path in ["missing", "oversized-header", "oversized-stream", "redirect"] {
                let update = controller(path)
                let started = Date()
                update.check(manual: false)
                try await settled(update)
                try requireUpdate(update.state == .failed && update.manifest == nil, "Production loader accepted " + path)
                if path == "missing" { try requireUpdate(update.message.contains("暂无更新信息"), "404 lost its explicit result") }
                if path == "redirect" { try requireUpdate(Date().timeIntervalSince(started) < 3, "Insecure redirect was followed") }
                update.shutdown()
            }
            let slow = controller("slow")
            let started = Date()
            slow.check(manual: false)
            try await settled(slow, timeout: 20)
            let duration = Date().timeIntervalSince(started)
            try requireUpdate(slow.state == .failed && duration >= 13 && duration < 20, "Production loader did not enforce its 15-second timeout")
            slow.shutdown()
        }

        await run("Automatic update toggle couples check preference, installs when idle or waiting to share, and restores host state") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            let installer = UpdateCheckInstaller(directory: directory)
            var terminations = 0
            let context = UpdateSessionContext(
                mainWindowVisible: false,
                applicationActive: false,
                isSharing: true,
                isHostDesktopSharing: true,
                isMappingHosting: true,
                autoStartSharing: false
            )
            let controller = fixture.controller(context: { context }, installer: installer, terminate: { terminations += 1 })
            defer { controller.shutdown() }
            try requireUpdate(!controller.autoInstallPreference, "Automatic install defaulted to enabled without user consent")
            controller.setAutomaticInstall(true, checkImmediatelyIfIdle: false)
            try requireUpdate(controller.autoInstallPreference && controller.autoCheckPreference == true,
                              "Enabling automatic install did not enable automatic checks")
            controller.tick(now: fixture.now)
            let deadline = Date().addingTimeInterval(5)
            while terminations == 0 && Date() < deadline { await drain() }
            try requireUpdate(installer.downloadCount == 1 && installer.launchCount == 1 && terminations == 1,
                              "Idle host waiting for connections did not automatically download and install update")
            let options = installer.lastLaunchOptions
            try requireUpdate(options?.automatic == true && options?.openInBackground == true
                              && options?.minimizeWindowOnLaunch == true
                              && options?.resumeHostSharing == true && options?.resumeMappingHosting == true,
                              "Automatic install did not record background reopen and sharing recovery options")

            var restoredOptions: UpdateInstaller.LaunchOptions?
            let postUpdateInstaller = UpdateCheckInstaller(directory: directory, result: .init(
                version: "0.8.0", build: 31, succeeded: true, message: "已自动更新到 0.8.0",
                restartObserved: true, launchOptions: options
            ))
            let restarted = fixture.controller(installer: postUpdateInstaller)
            restarted.onRestoreLaunchOptions = { restoredOptions = $0 }
            restarted.start()
            restarted.shutdown()
            try requireUpdate(restoredOptions == options, "Post-update startup did not restore pre-update sharing options")
            restarted.setAutomaticChecks(false)
            try requireUpdate(!restarted.autoInstallPreference && restarted.autoCheckPreference == false,
                              "Disabling automatic checks left automatic installation enabled")
        }

        await run("Automatic update defers during viewer or host remote control and installs after cooldown") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            fixture.defaults.set(true, forKey: "autoCheckUpdates")
            fixture.defaults.set(true, forKey: "autoInstallUpdates")
            let installer = UpdateCheckInstaller(directory: directory)
            var context = UpdateSessionContext(isControlling: true, hasActiveConnection: true)
            var terminations = 0
            let controller = fixture.controller(context: { context }, installer: installer, terminate: { terminations += 1 })
            defer { controller.shutdown() }

            controller.tick(now: fixture.now)
            try await settled(controller)
            try requireUpdate(controller.manifest?.version == "0.8.0" && controller.state == .available,
                              "Automatic check did not record available update during remote control")
            try requireUpdate(installer.downloadCount == 0 && installer.launchCount == 0 && terminations == 0,
                              "Automatic update downloaded or installed while viewer was controlling another Mac")
            try requireUpdate(controller.autoInstallDeferredBySession, "Remote control deferral state was not exposed")

            // Switch to incoming host control: still blocked.
            context.isControlling = false
            context.hasHostConnection = true
            controller.tick(now: fixture.now.addingTimeInterval(5))
            await drain()
            try requireUpdate(installer.downloadCount == 0 && installer.launchCount == 0 && terminations == 0,
                              "Automatic update started while this Mac was being remotely controlled")

            // Disconnect at t = +10s; within 10s reconnect grace window (t = +15s), still deferred.
            let endedAt = fixture.now.addingTimeInterval(10)
            context.hasHostConnection = false
            context.hasActiveConnection = false
            controller.tick(now: endedAt)
            controller.tick(now: endedAt.addingTimeInterval(5))
            await drain()
            try requireUpdate(installer.downloadCount == 0 && terminations == 0,
                              "Automatic update interrupted the post-session reconnect grace period")

            // Brief reconnect at t = +16s, then final disconnect at t = +20s resets grace period.
            context.hasHostConnection = true
            controller.tick(now: fixture.now.addingTimeInterval(16))
            let finalEnd = fixture.now.addingTimeInterval(20)
            context.hasHostConnection = false
            controller.tick(now: finalEnd)
            controller.tick(now: finalEnd.addingTimeInterval(9))
            await drain()
            try requireUpdate(installer.downloadCount == 0 && terminations == 0,
                              "Reconnect did not reset post-session grace period")

            // At finalEnd + 10s, session is stably idle -> automatic download + verify + install!
            controller.tick(now: finalEnd.addingTimeInterval(10))
            let deadline = Date().addingTimeInterval(5)
            while terminations == 0 && Date() < deadline { await drain() }
            try requireUpdate(installer.downloadCount == 1 && installer.launchCount == 1 && terminations == 1,
                              "Automatic update did not proceed once remote control ended and cooldown elapsed")
        }

        await run("Viewer or host session arriving during automatic installer readiness aborts exit and resumes later") { directory in
            let fixture = try Fixture(directory: directory, responses: [.data(try signedManifest())])
            fixture.defaults.set(true, forKey: "autoCheckUpdates")
            fixture.defaults.set(true, forKey: "autoInstallUpdates")
            let installer = UpdateCheckInstaller(directory: directory)
            var currentNow = fixture.now
            var context = UpdateSessionContext()
            var terminations = 0
            let controller = UpdateController(
                info: fixture.info, defaults: fixture.defaults,
                launchedAt: fixture.now.addingTimeInterval(-120),
                clock: { currentNow },
                sessionContext: { context },
                installer: installer,
                terminateApplication: { terminations += 1 },
                loadFeed: { [feed = fixture.feed] url, version in try await feed.fetch(url, version) }
            )
            defer { controller.shutdown() }

            let readinessGate = installer.pauseNextLaunch(ignoreCancellation: true)
            defer { readinessGate.release() }
            controller.tick(now: currentNow)
            try await readinessGate.waitUntilEntered(message: "Automatic installer did not begin readiness")
            try requireUpdate(controller.state == .installing, "Automatic installer was not in the installing state")
            context.isControlling = true
            readinessGate.release()
            try await settled(controller)
            try requireUpdate(installer.launchCount == 1 && installer.abortCount > 0 && terminations == 0 && controller.state == .ready,
                              "Viewer remote session starting during readiness still terminated the app")

            currentNow = fixture.now.addingTimeInterval(20)
            controller.tick(now: currentNow)
            context.isControlling = false
            currentNow = fixture.now.addingTimeInterval(21)
            controller.tick(now: currentNow)
            currentNow = fixture.now.addingTimeInterval(31)
            controller.tick(now: currentNow)
            let deadline = Date().addingTimeInterval(5)
            while terminations == 0 && Date() < deadline { await drain() }
            try requireUpdate(installer.downloadCount == 1 && installer.launchCount == 2 && terminations == 1,
                              "Staged update did not resume automatic installation without re-downloading")
        }

        print("\(passed) passed, \(failed) failed (synthetic update state only)")
        exit(failed == 0 ? 0 : 1)
    }

    private static let signingKey = Curve25519.Signing.PrivateKey()
    private static let identifier = "local.quietdesk.checks.updater"

    @MainActor
    private struct Fixture {
        let defaults: UpdateCheckDefaults
        let feed: UpdateCheckFeed
        let now = Date(timeIntervalSince1970: 1_790_000_000)
        let info: [String: Any]
        init(directory: URL, responses: [UpdateCheckFeed.Response]) throws {
            defaults = UpdateCheckDefaults(file: directory.appendingPathComponent("defaults.plist"))
            feed = UpdateCheckFeed(responses)
            info = ["CFBundleIdentifier": identifier, "CFBundleShortVersionString": "0.7.0", "CFBundleVersion": "30",
                "QuietDeskUpdateFeedURL": "http://127.0.0.1:1234/QuietDesk-update.json",
                "QuietDeskUpdatePublicKeys": [["id": "checks", "key": signingKey.publicKey.rawRepresentation.base64EncodedString()]]]
        }
        func controller(defaults otherDefaults: UserDefaults? = nil, info otherInfo: [String: Any]? = nil,
                        context: @escaping () -> UpdateSessionContext = { .init() },
                        installer: any UpdateInstalling = UpdateInstaller(), terminate: @escaping () -> Void = {},
                        window: NSWindow? = nil, rollout: RolloutProbe? = nil) -> UpdateController {
            var metadata = otherInfo ?? info
            if rollout != nil {
                metadata["QuietDeskUpdateFeedURL"] = "https://github.com/nXiaoK/QuietDesk/releases/latest/download/QuietDesk-update.json"
            }
            return UpdateController(info: metadata, defaults: otherDefaults ?? defaults,
                launchedAt: now.addingTimeInterval(-120), sessionContext: context, mainWindow: { window },
                installer: installer, terminateApplication: terminate,
                resolveTarget: { channel in
                    guard let rollout else { throw UpdateControllerCheckFailure("Unexpected policy fetch") }
                    return try await rollout.select(channel)
                },
                loadFeed: { [feed] url, version in try await feed.fetch(url, version) })
        }
    }

    private static func rollout(_ directory: URL, _ responses: [Data?], platform: String = "macos") -> RolloutProbe {
        RolloutProbe(directory: directory, platform: platform, key: .init(
            id: "checks", key: signingKey.publicKey.rawRepresentation.base64EncodedString()), responses: responses)
    }

    private static func mobile(_ directory: URL, _ policy: RolloutProbe, _ feed: UpdateCheckFeed) -> MobileUpdateManager {
        MobileUpdateManager(directory: directory, bundleIdentifier: identifier, currentVersion: "0.7.0",
                            currentBuild: 30, systemVersion: "17.0", publicKeys: [policy.key],
                            resolveTarget: { try await policy.select($0) },
                            loadFeed: { try await feed.fetch($0, "0.7.0") })
    }

    private static func policyData(_ manifest: Data, platform: String = "macos", channel: UpdateChannel = .stable,
                                   sequence: Int = 1, paused: Bool = false) throws -> Data {
        let body: [String: Any] = [
            "schema": 1, "platform": platform, "channel": channel.rawValue, "sequence": sequence,
            "issuedAt": 100, "expiresAt": 200, "percent": 100, "paused": paused, "blocked": [String](),
            "candidate": ["version": "0.8.0", "build": 31,
                          "manifestSHA256": SHA256.hash(data: manifest).map { String(format: "%02x", $0) }.joined()]
        ]
        return try signedPayload(JSONSerialization.data(withJSONObject: body), prefix: RolloutPolicy.signingPrefix)
    }

    private static func signedIOSManifest(_ url: URL) throws -> Data {
        let manifest = IOSUpdateManifest(bundleIdentifier: identifier, version: "0.8.0", build: 31,
            publishedAt: "2026-10-19T08:00:00Z", revision: "",
            releaseNotesURL: URL(string: "https://github.com/nXiaoK/QuietDesk/releases/tag/v0.8.0")!,
            ipa: UpdateArchive(url: url, size: 16, sha256: String(repeating: "a", count: 64)))
        return try signedPayload(JSONEncoder().encode(manifest), prefix: IOSUpdateManifestVerifier.signingPrefix)
    }

    private static func signedManifest(version: String = "0.8.0", build: Int = 31,
                                       minimumSystemVersion: String = "14.0",
                                       delta: UpdateDelta? = nil,
                                       archiveName: String? = nil,
                                       key: Curve25519.Signing.PrivateKey? = nil) throws -> Data {
        let file = archiveName ?? "QuietDesk-\(version)-macOS-universal.zip"
        let manifest = UpdateManifest(bundleIdentifier: identifier, version: version, build: build,
            minimumSystemVersion: minimumSystemVersion, publishedAt: "2026-10-19T08:00:00Z", revision: "",
            releaseNotesURL: URL(string: "https://github.com/nXiaoK/QuietDesk/releases/tag/v\(version)")!, notes: "合成状态，仅用于更新器检查。",
            archive: UpdateArchive(url: URL(string: "https://github.com/nXiaoK/QuietDesk/releases/download/v\(version)/\(file)")!,
                                   size: 16, sha256: String(repeating: "a", count: 64)), delta: delta)
        return try signedPayload(JSONEncoder().encode(manifest), key: key)
    }
    private static func signedPayload(_ payload: Data, prefix: Data = UpdateManifestVerifier.signingPrefix, key: Curve25519.Signing.PrivateKey? = nil) throws -> Data {
        let signing = key ?? signingKey
        return try JSONEncoder().encode(SignedUpdateEnvelope(keyID: "checks", payload: payload.base64EncodedString(),
            signature: signing.signature(for: prefix + payload).base64EncodedString()))
    }
    private static func drain() async { try? await Task.sleep(for: .milliseconds(30)) }

    private static func visibleUpdatePanel() -> NSWindow? {
        NSApp.windows.first { $0.title == "QuietDesk 更新" && $0.isVisible }
    }

    private static func expectDownloadProgress(_ controller: UpdateController, received: Int64, total: Int64?,
                                               message: String) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(5)
        while controller.state == .downloading && controller.receivedBytes != received && clock.now < deadline {
            await drain()
        }
        try requireUpdate(controller.state == .downloading && controller.receivedBytes == received && controller.totalBytes == total, message)
    }

    private static func settled(_ controller: UpdateController, timeout: TimeInterval = 5) async throws {
        let clock = ContinuousClock()
        let deadline = clock.now + .seconds(timeout)
        while controller.busy && clock.now < deadline { await drain() }
        try requireUpdate(!controller.busy, "Update task did not settle (state: \(controller.state))")
    }
}
