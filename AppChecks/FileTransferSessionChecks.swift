import AppKit
import CryptoKit
import Foundation
import Network
@testable import QuietDeskCore

@main
struct FileTransferSessionChecks {
    @MainActor
    static func main() async {
        do {
            if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--review-history" {
                let manager = FileTransferManager(historyURL: URL(fileURLWithPath: CommandLine.arguments[2]))
                try require(manager.sessions.isEmpty && manager.history.contains(where: { entry in
                    entry.tasks.contains { $0.state == .interrupted && $0.transferredBytes == 0 }
                }), "A relaunched process did not expose the interrupted checkpoint")
            } else if CommandLine.arguments.count == 5, CommandLine.arguments[1] == "--crash-writer" {
                try await runCrashWriter()
            } else { try await run() }
        }
        catch {
            FileHandle.standardError.write(Data("FAIL \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    @MainActor
    static func run() async throws {
        try checkDateColumn()
        try await checkBrowserSelection()
        let fixture = URL(fileURLWithPath: CommandLine.arguments[1]).resolvingSymlinksInPath()
        try await checkUnattendedAccess(fixture)
        try await checkPasswordAuthorizedAccess(fixture)
        let local = fixture.appendingPathComponent("local")
        let remote = fixture.appendingPathComponent("remote")
        let documents = local.appendingPathComponent("Documents")
        let folder = documents.appendingPathComponent("Folder")
        let large = folder.appendingPathComponent("large")
        for path in [folder.appendingPathComponent("empty"), remote] {
            try FileManager.default.createDirectory(at: path, withIntermediateDirectories: true)
        }
        let payload = Data(repeating: 0xa7, count: 3 * 1024 * 1024)
        try Data("header".utf8).write(to: folder.appendingPathComponent("a.txt"))
        try payload.write(to: large)
        try Data([1]).write(to: documents.appendingPathComponent("Other"))

        try require(FileTransferHostIngress.permits(enabled: true, desktopSharing: false, standalone: true),
                    "Standalone file hosting incorrectly requires desktop")
        try require(FileTransferHostIngress.permits(enabled: true, desktopSharing: true, standalone: false),
                    "Desktop host lost file transfer support")
        try require(!FileTransferHostIngress.permits(enabled: true, desktopSharing: false, standalone: false) &&
                    !FileTransferHostIngress.permits(enabled: false, desktopSharing: true, standalone: true),
                    "Host gating ignored service settings")

        let traffic = PortMappingTraffic()
        traffic.setDesktopActive(true)
        let key = try PairingKey.generate()
        let ingress = FileTransferHostIngress()
        let host = FileTransferHost(scope: .directoryOnly(remote), hostName: "远程测试机", traffic: traffic)
        ingress.replace(with: host)
        let listening = NotificationFlag()
        let accepted = NotificationFlag()
        let listener = try makeListener(key, ingress: ingress, ready: listening, accepted: accepted)
        try await until("File listener was not ready") { listening.value }
        guard let listeningPort = listener.port, listeningPort != .any else { throw DeskError.invalid("No upstream port") }
        defer { listener.cancel(); ingress.replace(with: nil) }

        let proxy = try RelayOpaqueProxy(target: listeningPort.rawValue)
        let ready = NotificationFlag()
        proxy.onReady = { ready.set() }
        proxy.start()
        defer { proxy.stop() }
        try await until("Opaque relay fixture was not ready") { ready.value }
        guard let port = proxy.port else { throw DeskError.invalid("No relay fixture port") }

        var routeAttempts: [String] = []
        let target = FileTransferTarget(identities: ["fixture"], title: "回退测试") {
            [
                .init(label: "直连") { _, failed in
                    routeAttempts.append("direct")
                    failed("直连不可达")
                    return {}
                },
                .init(label: "中继 · Loopback") { opened, _ in
                    routeAttempts.append("relay")
                    opened("127.0.0.1", port, key)
                    return {}
                }
            ]
        }
        let session = FileTransferWindowSession(target: target, deviceID: UUID(), traffic: traffic,
                                                localScope: .directoryOnly(local), initialLocalPath: documents.path)
        defer { session.shutdown() }
        session.open()
        do {
            try await until("File browser did not connect through relay fallback") {
                session.connection.ready && session.remote.quickLocations.count == 1 &&
                    session.remote.listing != nil && session.local.path == documents.path
            }
        } catch {
            throw DeskError.invalid("Relay fixture state: \(session.connection), routes: \(routeAttempts), listener accepted: \(accepted.value), local: \(session.local.path) / \(session.local.error ?? "-"), remote: \(session.remote.error ?? "-")")
        }
        try require(routeAttempts == ["direct", "relay"], "Route candidates did not fall back in order")
        try require(session.remote.path.isEmpty && session.remote.listing?.isVirtualRoot == true, "Remote did not start at computer root")
        session.navigate(.remote, to: remote.path)
        try await until("Remote listing did not navigate into directory") { session.remote.path == remote.path }
        try require(session.remote.canGoBack && session.remote.canGoUp, "Remote navigation history was not populated")
        session.saveMapping()
        try require(session.mappedRemotePath == remote.path, "Mapping did not capture the authorized remote directory")
        session.navigate(.remote, to: local.path)
        try await until("Out-of-scope remote path was not rejected") { session.remote.error != nil }
        session.saveMapping()
        try require(session.mappedRemotePath == remote.path, "A rejected directory replaced the mapping")
        session.refresh(.remote)
        try await until("Remote scoped directory did not refresh") { session.remote.error == nil && !session.remote.busy }
        session.selectAll(.local, selected: true)
        try require(session.canSend(.local), "Selected local items cannot be queued")
        session.enqueue(from: .local)
        try await until("Transfer did not begin") { session.tasks.first?.transferredBytes ?? 0 > 6 }
        session.pauseAll()
        try await until("Pause all did not pause both active and queued tasks") {
            session.tasks.count == 2 && session.tasks.allSatisfy { $0.state == .paused }
        }
        let committed = remote.appendingPathComponent("Folder/a.txt")
        try require(FileManager.default.fileExists(atPath: committed.path), "First nested file was not committed")
        let remoteFolder = remote.appendingPathComponent("Folder")
        let partial = try FileManager.default.contentsOfDirectory(atPath: remoteFolder.path).first { $0.hasSuffix(".qdpart") }
        try require(partial != nil, "Pause did not retain the current nested partial")
        session.startAll()
        traffic.setDesktopActive(false)
        try await until("Resumed folder and queued file did not complete") { session.tasks.allSatisfy { $0.state == .completed } }
        try require(try Data(contentsOf: remoteFolder.appendingPathComponent("large")) == payload, "Resumed folder has invalid bytes")
        try require(FileManager.default.fileExists(atPath: remoteFolder.appendingPathComponent("empty").path),
                    "Empty subdirectory was lost")
        try require(!FileManager.default.fileExists(atPath: remoteFolder.appendingPathComponent("a (2).txt").path),
                    "Resuming a folder retransferred a completed file")
        session.clearFinished()
        try require(session.tasks.isEmpty, "Clearing finished tasks left completed rows")

        traffic.setDesktopActive(true)
        try await until("Destination pane did not refresh after transfer") { session.remote.entries.contains { $0.name == "Folder" } }
        let selected = session.remote.entries.first { $0.name == "Folder" }!
        session.enqueue(from: .remote, entry: selected)
        try await until("Download did not start before cancel") { session.tasks.first?.transferredBytes ?? 0 > 6 }
        session.cancelAll()
        try await until("Cancel all did not complete cleanup") { session.tasks.first?.state == .cancelled }
        let localNames = try FileManager.default.contentsOfDirectory(atPath: folder.path)
        try require(!localNames.contains { $0.hasSuffix(".qdpart") }, "Cancel left a local partial")
        session.clearFinished()
        try require(session.tasks.isEmpty, "Clear finished did not remove cancelled work")

        try await checkDrops(session, local: local, documents: documents, remote: remote)

        ingress.replace(with: nil)
        try await until("Disabling file hosting did not close admitted sessions") { !session.connection.ready }
        ingress.replace(with: FileTransferHost(scope: .directoryOnly(remote), hostName: "恢复后", traffic: traffic))
        try await until("Transient disconnect did not reconnect through standby routes", seconds: 12) {
            if case .connected(let host, _) = session.connection { return host.hostName == "恢复后" }
            return false
        }
        try require(routeAttempts.count >= 4, "Reconnect bypassed the route resolver")
        let manager = FileTransferManager()
        let id = manager.open(.init(identities: ["machine", "first-record"], title: "First", routes: { [] }),
                              deviceID: nil, traffic: traffic)
        let alias = manager.open(.init(identities: ["machine", "second-record"], title: "Alias", routes: { [] }),
                                 deviceID: nil, traffic: traffic)
        try require(id == alias && manager.sessions.count == 1 && manager.hasWindowsOrTasks,
                    "Opening another record for the same machine created another window")
        manager.dismiss(id)
        try require(!manager.hasWindowsOrTasks, "Closing an idle transfer window kept it active")
        let mappingHistory = local.appendingPathComponent("mapping-history.json")
        let mappingManager = FileTransferManager(historyURL: mappingHistory)
        defer { mappingManager.shutdown() }
        var mappedTarget = target
        mappedTarget.recoveryIdentity = "mapped-fixture"
        mappedTarget.recoveryOwner = "test-account-a"
        let mappingID = mappingManager.open(mappedTarget, deviceID: nil, traffic: traffic, folder: documents)
        guard let mappingSession = mappingManager.session(mappingID) else { throw DeskError.invalid("Missing mapping session") }
        try await until("Mapping session did not load the remote root") {
            mappingSession.connection.ready && mappingSession.remote.listing?.isVirtualRoot == true &&
                !mappingSession.remote.busy
        }
        mappingSession.navigate(.remote, to: remote.path)
        try await until("Mapping path did not open") { mappingSession.remote.path == remote.path && !mappingSession.remote.busy }
        mappingSession.saveMapping()
        try await mappingManager.flushHistory()
        let relaunchedMappings = FileTransferManager(historyURL: mappingHistory)
        try require(relaunchedMappings.mapping(for: mappedTarget, folder: documents) == remote.path, "Mapping was lost across launch")
        var unrelated = mappedTarget
        unrelated.recoveryOwner = "test-account-b"
        try require(relaunchedMappings.mapping(for: unrelated, folder: documents) == nil, "Mapping leaked across accounts")
        mappingSession.clearMapping()
        try await mappingManager.flushHistory()
        try require(FileTransferManager(historyURL: mappingHistory).mapping(for: mappedTarget, folder: documents) == nil,
                    "Removed mapping reappeared across launch")
        print("PASS file-transfer queue, scoped mapping, gated file-only host, opaque relay fallback and reconnect")
        try await checkDistribution(key: key, port: port, ingress: ingress, local: local, remote: remote, traffic: traffic)
    }

    private static func checkDateColumn() throws {
        let date = Calendar(identifier: .gregorian).date(from: DateComponents(year: 2026, month: 12, day: 4, hour: 12))!
        for (identifier, expected) in [("zh-Hans", "2026/12/04"), ("en-US", "12/04/2026"), ("en-GB", "04/12/2026")] {
            let locale = Locale(identifier: identifier)
            try require(fileTransferDate(date.timeIntervalSince1970, locale: locale) == expected,
                        "The date column is not compact or does not respect \(identifier) date order")
            try require(fileTransferDate(nil, locale: locale) == "--", "An unknown date should remain a dash")
        }
        print("PASS Compact file transfer dates follow the pane locale and preserve missing dates")
    }

    @MainActor
    private static func checkDrops(_ session: FileTransferWindowSession, local: URL, documents: URL, remote: URL) async throws {
        let finderFolder = local.appendingPathComponent("Finder Folder")
        let finderFile = local.appendingPathComponent("Finder File.txt")
        let marker = Data("Finder drop".utf8)
        try FileManager.default.createDirectory(at: finderFolder.appendingPathComponent("empty"), withIntermediateDirectories: true)
        try marker.write(to: finderFolder.appendingPathComponent("marker"))
        try marker.write(to: finderFile)
        let urls = [finderFile, finderFolder]
        await session.dropFinderFiles(urls, into: .local, at: documents.path)
        try require(try Data(contentsOf: documents.appendingPathComponent("Finder File.txt")) == marker,
                    "Finder file was not copied into the local directory")
        try require(FileManager.default.fileExists(atPath: documents.appendingPathComponent("Finder Folder/empty").path),
                    "Finder folder did not retain an empty subdirectory")
        try require(session.tasks.isEmpty, "Local Finder copy enqueued a remote transfer")
        await session.dropFinderFiles(urls, into: .remote, at: remote.path)
        try await until("Finder upload did not complete") {
            session.tasks.count == 2 && session.tasks.allSatisfy { $0.state == .completed }
        }
        try require(try Data(contentsOf: remote.appendingPathComponent("Finder Folder/marker")) == marker,
                    "Remote Finder folder upload contained incorrect bytes")
        try require(try Data(contentsOf: remote.appendingPathComponent("Finder File.txt")) == marker,
                    "Remote Finder file upload contained incorrect bytes")
        session.clearFinished()

        try await until("Drop destination was not refreshed") {
            !session.remote.busy && session.remote.entries.contains { $0.name == "Finder File.txt" }
        }
        let entry = session.remote.entries.first { $0.name == "Finder File.txt" }!
        let download = session.makeRowDrag(.remote, entry: entry)!
        try require(!session.dropRows(download, into: .remote, at: remote.path), "Same-pane row drop was accepted")
        try require(!session.dropRows(download, into: .local, at: local.path), "Stale destination accepted a row drop")
        let foreign = FileTransferRowDrag(session: UUID(), pane: .remote, directory: remote.path, paths: [entry.path])
        try require(!session.dropRows(foreign, into: .local, at: documents.path), "Foreign session row drop was accepted")
        let downloadToken = try await rowToken(session.rowDragProvider(.remote, entry: entry))
        try require(!String(decoding: downloadToken, as: UTF8.self).contains(entry.path), "The drag token exposed a source path")
        try require(!session.dropRowToken(Data("unknown".utf8), into: .local, at: documents.path), "Unknown drag token was accepted")
        try require(session.dropRowToken(downloadToken, into: .local, at: documents.path), "Remote row drop was rejected")
        try require(!session.dropRowToken(downloadToken, into: .local, at: documents.path), "Reused drag token was accepted")
        try await until("Row drop download did not complete") { session.tasks.first?.state == .completed }
        try require(try Data(contentsOf: documents.appendingPathComponent("Finder File (2).txt")) == marker,
                    "Row drop download did not preserve the existing file")
        session.clearFinished()

        try await until("Local pane did not finish refreshing") { !session.local.busy }
        let uploadEntries = session.local.entries.filter { ["Finder Folder", "Finder File.txt"].contains($0.name) }
        try require(uploadEntries.count == 2, "Local upload selection is missing rows")
        session.select(.local, path: uploadEntries[0].path)
        session.toggle(.local, path: uploadEntries[1].path)
        let uploadToken = try await rowToken(session.rowDragProvider(.local, entry: uploadEntries[0]))
        try require(session.dropRowToken(uploadToken, into: .remote, at: remote.path), "Local row drop was rejected")
        try await until("Multi-row drop upload did not complete") {
            session.tasks.count == 2 && session.tasks.allSatisfy { $0.state == .completed }
        }
        session.clearFinished()
        print("PASS Finder file and folder drops, scoped destinations, and multi-row uploads and downloads")
    }

    @MainActor
    private static func rowToken(_ provider: NSItemProvider) async throws -> Data {
        let type = FileTransferRowDrag.typeIdentifier
        try require(provider.hasItemConformingToTypeIdentifier(type), "Provider did not advertise the internal row type")
        let data: Data? = await withCheckedContinuation { continuation in
            provider.loadDataRepresentation(forTypeIdentifier: type) { data, _ in
                continuation.resume(returning: data)
            }
        }
        try require(data != nil, "Internal row type did not provide a drop token")
        guard let data else { return Data() }
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        let item = NSPasteboardItem()
        let rowType = NSPasteboard.PasteboardType(type)
        try require(item.setData(data, forType: rowType) && pasteboard.writeObjects([item]),
                    "Could not write the row token to the pasteboard")
        try require(pasteboard.availableType(from: [.fileURL, rowType]) == rowType,
                    "AppKit drag pasteboard did not advertise the row type")
        try require(pasteboard.availableType(from: [.fileURL, .string]) == nil,
                    "Internal row drag advertised a Finder URL or plain text")
        let bytes = pasteboard.data(forType: rowType)
        try require(bytes == data, "AppKit drag pasteboard did not round-trip the row token")
        return bytes ?? Data()
    }

    @MainActor
    private static func checkBrowserSelection() async throws {
        let entries = (0..<10_000).reversed().map { index in
            FileBrowserEntry(name: "Item \(index)", path: "/fixture/\(index)", kind: .file, typeLabel: "File")
        }
        let listing = FileDirectoryListing(path: "/fixture", displayName: "fixture", parentPath: "/",
                                           isVirtualRoot: false, entries: entries, truncated: false)
        let clock = ContinuousClock()
        var state = FileTransferBrowserState()
        let baselineStart = clock.now
        let baseline = FileTransferBrowserState.Rows(entries, sort: .name, ascending: true)
        let baselineElapsed = baselineStart.duration(to: clock.now)
        let rows = await Task.detached { FileTransferBrowserState.Rows(entries, sort: .name, ascending: true) }.value
        try require(rows.ordered == baseline.ordered, "Background row preparation changed order")
        let applyStart = clock.now
        state.apply(listing, rows: rows)
        let applyElapsed = applyStart.duration(to: clock.now)
        let clickStart = clock.now
        state.select("/fixture/0", extending: false, toggling: false)
        try require(state.hasSelectedTransferableEntry, "Click did not enable transfer")
        let clickElapsed = clickStart.duration(to: clock.now)
        state.select("/fixture/2", extending: true, toggling: false)
        try require(state.selectedPaths == ["/fixture/0", "/fixture/1", "/fixture/2"], "Shift did not select the displayed range")
        state.select("/fixture/1", extending: false, toggling: true)
        try require(state.selectedPaths == ["/fixture/0", "/fixture/2"], "Command did not toggle one path")
        state.apply(listing, rows: rows)
        try require(state.selectedPaths == ["/fixture/0", "/fixture/2"], "Refresh lost existing selections")
        state.select("/fixture/5", extending: false, toggling: false)
        try require(state.selectedPaths == ["/fixture/5"], "Plain click did not replace the selection")
        print("PASS file browser selection (10000 rows): main-thread row preparation \(baselineElapsed); applying prepared rows \(applyElapsed); single selection and Send validation \(clickElapsed)")
    }

    @MainActor
    static func checkDistribution(key: PairingKey, port: UInt16, ingress: FileTransferHostIngress,
                                  local: URL, remote: URL, traffic: PortMappingTraffic) async throws {
        let historyURL = local.appendingPathComponent("history.json")
        let manager = FileTransferManager(historyURL: historyURL)
        try require(manager.history.isEmpty && manager.historyError == nil, "Missing history did not upgrade as empty")
        defer { manager.shutdown() }
        let approvals = ApprovalFixture()
        let host = FileTransferHost(scope: .directoryOnly(remote), traffic: traffic,
                                    approveDistribution: { request, reply in approvals.record(request, reply) },
                                    onDistributionApproved: { id, path in approvals.recordGrant(id, path) })
        ingress.replace(with: host)
        let source = local.appendingPathComponent("distribution.bin")
        traffic.setDesktopActive(false)
        let payload = Data(repeating: 0x4d, count: 64 * 1024)
        let digest = SHA256.hash(data: payload)
        try payload.write(to: source)

        let destinations = try (0..<10).map { index in
            let folder = remote.appendingPathComponent("distribution-\(index)", isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
            return folder
        }
        let browserLink = destinations[0].appendingPathComponent("escape")
        try FileManager.default.createSymbolicLink(at: browserLink, withDestinationURL: destinations[1])

        var lastOnline = false
        var connections = Array(repeating: 0, count: destinations.count)
        let devices = destinations.indices.map { index in
            FileTransferTarget(identities: ["device-\(index)"], title: "Fixture \(index)",
                               recoveryIdentity: "device-\(index)", recoveryOwner: "test-account-a") {
                connections[index] += 1
                guard index != destinations.count - 1 || lastOnline else {
                    throw DeskError.invalid("Fixture offline")
                }
                return [.init(label: "Loopback") { opened, _ in
                    opened("127.0.0.1", port, key)
                    return {}
                }]
            }
        }
        let ids = manager.distribute([source], in: local, to: devices, deviceID: nil, traffic: traffic)
        let jobs = ids.compactMap(manager.session)
        try require(jobs.count == 10, "A target was dropped from the queue")
        try await until("Nine targets did not wait for approval") { approvals.count == 9 }
        try require(jobs.dropLast().allSatisfy { $0.connection == .awaitingApproval }, "Target bypassed its own approval")
        try require(destinations.allSatisfy {
            !FileManager.default.fileExists(atPath: $0.appendingPathComponent(source.lastPathComponent).path)
        }, "A file was published before approval")
        for (folder, approval) in zip(destinations, approvals.take()) { approval.reply(folder.path) }
        try await until("The nine online targets did not complete", seconds: 25) {
            jobs.dropLast().allSatisfy { $0.tasks.first?.state == .completed }
        }
        guard let offline = jobs.last, case .failed(let reason) = offline.tasks.first?.state else {
            throw DeskError.invalid("The offline target did not retain a retryable failed row")
        }
        try require(reason == "Fixture offline", "Offline target lost its own failure")
        lastOnline = true
        offline.startAll()
        try await until("Offline target did not request its own approval") { approvals.count == 1 }
        approvals.take().first?.reply(destinations[9].path)
        try await until("The retried target did not complete") { offline.tasks.first?.state == .completed }
        try require(connections == Array(repeating: 1, count: 9) + [2], "Retry contacted a successful target")
        for folder in destinations {
            let bytes = try Data(contentsOf: folder.appendingPathComponent(source.lastPathComponent))
            try require(SHA256.hash(data: bytes) == digest, "A distribution destination had a different SHA-256")
        }

        let restricted = try FileTransferClient(host: "127.0.0.1", port: port, key: key,
                                                localScope: .directoryOnly(local), distribution: true)
        _ = try await restricted.connect()
        let approved = Task { try await restricted.requestDistribution(destination: destinations[0].path, itemCount: 1) }
        try await until("Mapped authorization request was not shown") { approvals.count == 1 }
        guard let request = approvals.take().first else { throw DeskError.invalid("Approval missing") }
        try require(request.request.destination == destinations[0].path, "Mapped path not shown to receiver")
        request.reply(destinations[0].path)
        let approvedPath = try await approved.value
        try require(approvedPath == destinations[0].path, "Mapping was not honored")
        try await until("The host did not report its installed folder grant") {
            approvals.grants[request.request.id] == approvedPath
        }
        try await reject("Approved distribution could write to a sibling root") {
            _ = try await restricted.upload(id: UUID(), sourcePath: source.path, destinationDirectory: destinations[1].path,
                                            relativePath: "escape-sibling", expectedSize: UInt64(payload.count), expectedModifiedAt: nil)
        }
        try await reject("Approved distribution followed a symlink") {
            _ = try await restricted.upload(id: UUID(), sourcePath: source.path, destinationDirectory: destinations[0].path,
                                            relativePath: "escape/escape-link", expectedSize: UInt64(payload.count), expectedModifiedAt: nil)
        }
        try await reject("Upload-only approval allowed browsing") { _ = try await restricted.listDirectory(destinations[0].path) }
        await restricted.close()

        let resumedFolder = destinations[9]
        let resumeSource = local.appendingPathComponent("interrupted.bin")
        let largePayload = Data(repeating: 0x37, count: 3 * 1024 * 1024)
        try largePayload.write(to: resumeSource)
        let timestamp = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: resumeSource.path)
        traffic.setDesktopActive(true)
        let jobID = manager.distribute([resumeSource], in: local, to: [devices[9]], deviceID: nil, traffic: traffic)[0]
        guard let resumeJob = manager.session(jobID) else { throw DeskError.invalid("Missing resumable job") }
        try await until("Interrupted job did not request approval") { approvals.count == 1 }
        guard let firstApproval = approvals.take().first else { throw DeskError.invalid("First approval missing") }
        firstApproval.reply(resumedFolder.path)
        try await until("No progress before revocation") { (resumeJob.tasks.first?.transferredBytes ?? 0) > 0 }
        host.revokeDistribution(firstApproval.request.id)
        try await until("Revocation did not stop the target") {
            if case .failed = resumeJob.tasks.first?.state { return true }
            return false
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: resumedFolder.path)
        try require(names.contains { $0.hasSuffix(".qdpart") } && !names.contains(resumeSource.lastPathComponent),
                    "Revocation failed to retain only the partial")
        try await manager.flushHistory()
        let progressJSON = try String(contentsOf: historyURL, encoding: .utf8)
        let manifests = historyURL.appendingPathExtension("manifests")
        try require(progressJSON.contains("\"manifestID\"") && !progressJSON.contains("\"hashes\"") &&
                    !progressJSON.contains("\"entries\""), "Progress still embeds the verified manifest")
        let sidecars = try FileManager.default.contentsOfDirectory(at: manifests, includingPropertiesForKeys: nil)
        try require(!sidecars.isEmpty, "No verified manifest was persisted with the progress reference")
        let launch = Process()
        launch.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        launch.arguments = ["--review-history", historyURL.path]
        try launch.run()
        launch.waitUntilExit()
        try require(launch.terminationStatus == 0, "Separate process could not review interrupted history")
        manager.shutdown()
        let relaunched = FileTransferManager(historyURL: historyURL)
        defer { relaunched.shutdown() }
        guard let record = relaunched.history.first(where: { $0.id == jobID }),
              let task = record.tasks.first else { throw DeskError.invalid("Interrupted record disappeared") }
        var wrongAccount = devices[9]
        wrongAccount.recoveryOwner = "test-account-b"
        try require(relaunched.restore(record, target: wrongAccount, deviceID: nil, traffic: traffic) == nil,
                    "Different account reused the interrupted record")
        try require(relaunched.restore(record, target: devices[0], deviceID: nil, traffic: traffic) == nil,
                    "Different device reused the interrupted record")
        guard let restoredID = relaunched.restore(record, target: devices[9], deviceID: nil, traffic: traffic),
              let restored = relaunched.session(restoredID) else { throw DeskError.invalid("Review could not open the interrupted record") }
        try require(restored.tasks.first?.state == .interrupted && approvals.count == 0,
                    "Review started a new authorization or reused the previous one")
        try Data(repeating: 0x71, count: largePayload.count).write(to: resumeSource)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: resumeSource.path)
        restored.resumeInterrupted(task.id)
        try await until("Changed bytes with preserved metadata were accepted") {
            restored.recoveryError?.contains("校验值") == true
        }
        try require(approvals.count == 0, "Changed content triggered a new grant")
        try largePayload.write(to: resumeSource)
        try FileManager.default.setAttributes([.modificationDate: timestamp], ofItemAtPath: resumeSource.path)
        restored.resumeInterrupted(task.id)
        try await until("Retry reused a revoked approval") { approvals.count == 1 }
        approvals.take().first?.reply(nil)
        try await until("Denial did not leave a separate review entry") {
            restored.tasks.first?.state == .interrupted && restored.recoveryError?.contains("拒绝") == true
        }
        restored.resumeInterrupted(task.id)
        try await until("Reapproval after denial did not arrive") { approvals.count == 1 }
        approvals.take().first?.reply(resumedFolder.path)
        traffic.setDesktopActive(false)
        try await until("Approved retry did not complete") { restored.tasks.first?.state == .completed }
        let resumed = try Data(contentsOf: resumedFolder.appendingPathComponent(resumeSource.lastPathComponent))
        try require(SHA256.hash(data: resumed) == SHA256.hash(data: largePayload), "Interrupted distribution changed the SHA-256")
        print("PASS ten-target distribution, isolated retry, path/approval boundaries, revocation and resumed SHA-256")
        try await checkCrash(key: key, port: port, approvals: approvals, local: local, remote: remote, payload: largePayload)
    }

    @MainActor
    static func runCrashWriter() async throws {
        let arguments = CommandLine.arguments
        guard let port = UInt16(arguments[4]),
              let code = ProcessInfo.processInfo.environment["QUIETDESK_SYNTHETIC_FILE_KEY"] else {
            throw DeskError.invalid("Crash writer fixture is incomplete")
        }
        let key = try PairingKey(code: code)
        let folder = URL(fileURLWithPath: arguments[2], isDirectory: true)
        let manager = FileTransferManager(historyURL: URL(fileURLWithPath: arguments[3]))
        let traffic = PortMappingTraffic()
        traffic.setDesktopActive(true)
        _ = manager.distribute([folder.appendingPathComponent("crash.bin")], in: folder,
            to: [crashTarget(port: port, key: key)], deviceID: nil, traffic: traffic)
        try await Task.sleep(for: .seconds(30))
        throw DeskError.invalid("Fixture did not interrupt the writer")
    }

    static func crashTarget(port: UInt16, key: PairingKey) -> FileTransferTarget {
        .init(identities: ["crash-device"], title: "Synthetic crash device",
              recoveryIdentity: "crash-device", recoveryOwner: "test-account-a") {
            [.init(label: "Loopback") { opened, _ in opened("127.0.0.1", port, key); return {} }]
        }
    }

    @MainActor
    private static func checkCrash(key: PairingKey, port: UInt16, approvals: ApprovalFixture,
                           local: URL, remote: URL, payload: Data) async throws {
        let destination = remote.appendingPathComponent("crash-recovery", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let history = local.appendingPathComponent("crash-history.json")
        let source = local.appendingPathComponent("crash.bin")
        try payload.write(to: source)
        let writer = Process()
        writer.executableURL = URL(fileURLWithPath: CommandLine.arguments[0])
        writer.arguments = ["--crash-writer", local.path, history.path, String(port)]
        writer.environment = ProcessInfo.processInfo.environment.merging(["QUIETDESK_SYNTHETIC_FILE_KEY": key.code]) { _, new in new }
        try writer.run()
        defer { if writer.isRunning { kill(writer.processIdentifier, SIGKILL) } }
        try await until("Crash writer did not request approval") { approvals.count == 1 }
        approvals.take().first?.reply(destination.path)
        try await until("Crash writer did not leave a partially received file") {
            let paths = (try? FileManager.default.contentsOfDirectory(at: destination, includingPropertiesForKeys: [.fileSizeKey])) ?? []
            return paths.contains { url in
                guard url.pathExtension == "qdpart", let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize else { return false }
                return size > 0 && size < payload.count
            }
        }
        kill(writer.processIdentifier, SIGKILL)
        writer.waitUntilExit()
        try require(writer.terminationStatus == SIGKILL, "Writer was not killed during transfer")
        let manager = FileTransferManager(historyURL: history)
        defer { manager.shutdown() }
        guard let entry = manager.history.first, let task = entry.tasks.first, task.state == .interrupted,
              let id = manager.restore(entry, target: crashTarget(port: port, key: key), deviceID: nil, traffic: PortMappingTraffic()),
              let session = manager.session(id) else { throw DeskError.invalid("Missing disk checkpoint after killed writer") }
        try require(approvals.count == 0, "A killed writer's task started without an explicit action")
        session.resumeInterrupted(task.id)
        try await until("Crash recovery did not request a fresh grant") { approvals.count == 1 }
        approvals.take().first?.reply(destination.path)
        try await until("Crash recovery did not complete") { session.tasks.first?.state == .completed }
        let received = try Data(contentsOf: destination.appendingPathComponent(source.lastPathComponent))
        try require(SHA256.hash(data: received) == SHA256.hash(data: payload), "Crash recovery published incorrect bytes")
        print("PASS cross-process SIGKILL, fresh grant and restored SHA-256")
    }

    static func reject(_ reason: String, _ operation: () async throws -> Void) async throws {
        do { try await operation() }
        catch { return }
        throw DeskError.invalid(reason)
    }

    @MainActor
    private static func checkUnattendedAccess(_ fixture: URL) async throws {
        let scoped = fixture.appendingPathComponent("granted")
        try FileManager.default.createDirectory(at: scoped, withIntermediateDirectories: true)
        let key = try PairingKey.generate()
        let ingress = FileTransferHostIngress()
        let disconnected = NotificationFlag()
        let revoked = NotificationFlag()
        let prompted = NotificationFlag()
        let host = FileTransferHost(scope: .directoryOnly(fixture), approveDistribution: { _, respond in
            prompted.set()
            respond(nil)
        })
        ingress.replace(with: host)
        let ready = NotificationFlag()
        let listener = try makeListener(key, ingress: ingress, ready: ready, accepted: NotificationFlag()) {
            .granted(directory: scoped.path, read: false, write: true, valid: { !revoked.value })
        }
        defer { listener.cancel(); ingress.replace(with: nil) }
        try await until("Unattended file listener did not start") { ready.value }
        let port = listener.port!.rawValue
        let client = try FileTransferClient(host: "127.0.0.1", port: port, key: key, distribution: true,
                                            onDisconnect: { _ in disconnected.set() })
        _ = try await client.connect()
        let destination = try await client.requestDistribution(destination: nil, itemCount: 1)
        try require(destination == scoped.path && !prompted.value, "Write grant did not auto-approve in its directory")
        try await client.ensureDirectory(parentPath: scoped.path, name: "created")
        do {
            try await client.ensureDirectory(parentPath: fixture.path, name: "outside")
            throw DeskError.invalid("write escaped its grant")
        } catch {
            try require(!FileManager.default.fileExists(atPath: fixture.appendingPathComponent("outside").path),
                        "Write escaped its grant")
        }
        let browser = try FileTransferClient(host: "127.0.0.1", port: port, key: key)
        _ = try await browser.connect()
        let roots = try await browser.listDirectory("")
        try require(roots.entries.map(\.path) == [scoped.path], "Browser exposed directories outside its grant")
        let destinationListing = try await browser.listDirectory(scoped.path)
        try require(destinationListing.path == scoped.path && destinationListing.entries.isEmpty,
                    "Write-only grant should allow selecting the upload destination without listing its contents")
        var readTree = false
        do { _ = try await browser.statTree(scoped.path); readTree = true } catch {}
        try require(!readTree, "Write-only grant allowed reading the folder tree")
        let rootsAfterDenial = try await browser.listDirectory("")
        try require(rootsAfterDenial.entries == roots.entries, "Read denial closed the write-only browser")
        revoked.set()
        ingress.host?.refreshUnattendedAccess()
        try await until("Revocation did not disconnect the unattended file session") { disconnected.value }
        print("PASS Scoped unattended file write, read denial, and revocation")
    }

    private static func checkPasswordAuthorizedAccess(_ fixture: URL) async throws {
        let key = try PairingKey.generate()
        let ingress = FileTransferHostIngress()
        let revoked = NotificationFlag()
        let disconnected = NotificationFlag()
        ingress.replace(with: FileTransferHost(scope: .directoryOnly(fixture)))
        let ready = NotificationFlag()
        let listener = try makeListener(key, ingress: ingress, ready: ready, accepted: NotificationFlag()) {
            .session(valid: { !revoked.value })
        }
        defer { listener.cancel(); ingress.replace(with: nil) }
        try await until("Password-authorized file listener did not start") { ready.value }
        let port = listener.port!.rawValue
        let browser = try FileTransferClient(host: "127.0.0.1", port: port, key: key, onDisconnect: { _ in disconnected.set() })
        let distribution = try FileTransferClient(host: "127.0.0.1", port: port, key: key, distribution: true)
        _ = try await browser.connect()
        _ = try await distribution.connect()
        let destination = try await distribution.requestDistribution(destination: nil, itemCount: 1)
        try require(destination == fixture.path, "Password-authorized distribution required additional approval or changed the root")
        try await distribution.ensureDirectory(parentPath: destination, name: "password-authorized")
        let listing = try await browser.listDirectory(fixture.path)
        try require(listing.entries.contains { $0.name == "password-authorized" }, "The same authorization did not allow file reads")
        revoked.set()
        ingress.host?.refreshUnattendedAccess()
        try await until("Revocation did not disconnect the password-authorized file session") { disconnected.value }
        print("PASS Password-authorized standalone file read, write, distribution and revocation")
    }

    static func makeListener(_ key: PairingKey, ingress: FileTransferHostIngress, ready: NotificationFlag,
                             accepted: NotificationFlag,
                             unattendedAccess: @escaping @Sendable () -> FileTransferHost.UnattendedAccess = { .unconfigured }) throws -> NWListener {
        let parameters = try ConnectionApproval.serverParameters(legacyKey: key, lookup: { _ in nil })
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.set() } }
        listener.newConnectionHandler = { connection in
            accepted.set()
            let peer = Peer(connection: connection, handshakeTimeout: 5, heartbeatInterval: 1)
            peer.onReady = {
                if let host = ingress.host { host.accept(peer, unattendedAccess: unattendedAccess) }
                else { peer.close("独立文件传输未开启") }
            }
            peer.onClose = { [peer] _ in peer.onReady = nil }
            peer.start()
        }
        listener.start(queue: DispatchQueue(label: "checks.files.app-listener"))
        return listener
    }

    @MainActor
    static func until(_ reason: String, seconds: TimeInterval = 15, _ condition: () -> Bool) async throws {
        let deadline = SessionClock.uptime + seconds
        while !condition() {
            try require(SessionClock.uptime < deadline, reason)
            try await Task.sleep(for: .milliseconds(20))
        }
    }

    static func require(_ condition: @autoclosure () throws -> Bool, _ reason: String) throws {
        guard try condition() else { throw DeskError.invalid(reason) }
    }
}

final class NotificationFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var ready = false
    var value: Bool { lock.withLock { ready } }
    func set() { lock.withLock { ready = true } }
}

private final class ApprovalFixture: @unchecked Sendable {
    struct Pending {
        let request: FileDistributionRequest
        let reply: @Sendable (String?) -> Void
    }

    private let lock = NSLock()
    private var pending: [Pending] = []
    private var grantedPaths: [UUID: String] = [:]

    var grants: [UUID: String] { lock.withLock { grantedPaths } }
    var count: Int { lock.withLock { pending.count } }

    func record(_ request: FileDistributionRequest, _ reply: @escaping @Sendable (String?) -> Void) {
        lock.withLock { pending.append(.init(request: request, reply: reply)) }
    }

    func recordGrant(_ id: UUID, _ path: String) { lock.withLock { grantedPaths[id] = path } }

    func take() -> [Pending] {
        lock.withLock {
            let result = pending
            pending.removeAll()
            return result
        }
    }
}
