import Combine
import Foundation
import Network
import QuietDeskCore

@main
struct MobileAccountChecks {
    static func main() async {
        do { try await run() }
        catch { print("FAIL: \(error)"); exit(1) }
    }

    private static func run() async throws {
        let root = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true).resolvingSymlinksInPath()
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try await checkAccountFileRequest()
        try await checkDownloads(in: root)
        try checkAccountAliases(in: root)
    }

    @MainActor
    private static func checkAccountFileRequest() async throws {
        final class Feed {
            @Published var snapshot: AccountStateSnapshot?
        }
        let local = AccountLocalDeviceState(uuid: UUID(), name: "Viewer")
        let account = AccountProfileState(id: UUID(), username: "viewer", displayName: "Viewer")
        let peer = AccountPeerState(uuid: UUID(), nid: 123456789, name: "Desk", platform: "macos",
                                    online: true, status: .connectable)
        let original = AccountStateSnapshot(rev: 1, phase: .loggedIn, account: account, device: local,
                                            devices: [peer], revokedAt: [peer.uuid.uuidString: 7])
        let revoked = AccountStateSnapshot(rev: 2, phase: .loggedIn, account: account, device: local,
                                           devices: [peer], revokedAt: [peer.uuid.uuidString: 8])
        let removed = AccountStateSnapshot(rev: 2, phase: .loggedIn, account: account, device: local)
        let replaced = AccountStateSnapshot(rev: 2, phase: .loggedIn, account: account,
                                            device: .init(uuid: UUID(), name: "Other"), devices: [peer])
        let feed = Feed()
        for updated in [revoked, removed, replaced, nil] {
            feed.snapshot = original
            guard let request = MobileAccountFileRequest(snapshot: original, deviceID: peer.uuid) else {
                throw DeskError.invalid("Missing file request")
            }
            try request.validate(original)
            var rejectedBeforeAssignment = false
            let subscription = feed.$snapshot.dropFirst().sink { published in
                do { try request.validate(published) }
                catch {
                    rejectedBeforeAssignment = feed.snapshot == original
                    request.close()
                }
            }
            feed.snapshot = updated
            subscription.cancel()
            try require(rejectedBeforeAssignment, "The file request read stale state during snapshot publication")
            do {
                try request.validate(original)
                throw DeskError.invalid("Closed file request accepted a late result")
            } catch is CancellationError {}
        }
        guard let opening = MobileAccountFileRequest(snapshot: original, deviceID: peer.uuid) else {
            throw DeskError.invalid("Missing opening request")
        }
        let cancelled = Task { @MainActor in try opening.validate(original) }
        cancelled.cancel()
        do {
            try await cancelled.value
            throw DeskError.invalid("Cancelled file request opened a route")
        } catch is CancellationError {}
        print("PASS published account snapshot, removed and revoked devices, stale results and cancelled file requests")
    }

    private static func checkAccountAliases(in root: URL) throws {
        let secrets = InMemoryMobileSecretStore()
        let store = MobileDeviceStore(directory: root, secrets: secrets)
        let local = AccountLocalDeviceState(uuid: UUID(), name: "Viewer")
        let account = AccountProfileState(id: UUID(), username: "viewer", displayName: "Viewer")
        let peer = AccountPeerState(uuid: UUID(), nid: 123456789, name: "Desk", platform: "macos",
                                    online: true, status: .connectable)
        let snapshot = AccountStateSnapshot(rev: 1, phase: .loggedIn, account: account, device: local, devices: [peer])
        guard let membership = MobileAccountMembership(snapshot),
              let address = try AccountAddress.parsed("QD:987-654-321") else { throw DeskError.invalid("Invalid fixture") }
        let target = AccountDeviceIdentity(uuid: UUID(), nid: address.nid, name: "Other", platform: "macos")
        let approval = MobileIDApproval(membership: membership, target: target,
                                        credential: .init(id: UUID(), key: try PairingKey.generate()))
        let record = try store.upsert(address: address.canonicalAddress, port: 5908, name: target.name, code: "",
                                      tcpOnly: true, videoSettings: .highest, deviceID: target.uuid,
                                      idApproval: approval, replaceIDApproval: true)
        var expected = record
        expected.customName = "Alias"
        let edited = try store.renameAccountRecordIfUnchanged(recordID: record.id, address: address, deviceID: target.uuid,
                                                               customName: " Alias ", snapshot: snapshot)
        try require(edited == expected, "Cross-account rename changed connection metadata")
        let saved = MobileDeviceStore(directory: root, secrets: secrets)
        try require(saved.records() == [expected] && saved.isTCPOnly(record.id), "Rename did not preserve the saved record")
        try require(saved.loadIDApproval(for: record.id)?.credential.id == approval.credential.id,
                    "Rename replaced the saved ID approval")

        let ownAddress = try AccountAddress(nid: peer.nid)
        let redirected = try saved.renameAccountRecordIfUnchanged(recordID: record.id, address: ownAddress,
                                                                   deviceID: target.uuid, customName: "Other", snapshot: snapshot)
        try require(redirected == nil, "A different ID skipped the directory check")
        func rejectEdit(_ state: AccountStateSnapshot, deviceID: UUID) throws {
            do {
                _ = try saved.renameAccountRecordIfUnchanged(recordID: record.id, address: address, deviceID: deviceID,
                                                              customName: "Invalid", snapshot: state)
            } catch DeskError.invalid { return }
            throw DeskError.invalid("An unavailable account or stale record was accepted")
        }
        for phase in [AccountPhase.loggedOut, .suspended] {
            try rejectEdit(.init(rev: 2, phase: phase, device: local), deviceID: target.uuid)
        }
        try rejectEdit(snapshot, deviceID: UUID())
        let conflict = AccountPeerState(uuid: UUID(), nid: address.nid, name: "Replacement", platform: "macos",
                                        online: true, status: .connectable)
        try rejectEdit(.init(rev: 2, phase: .loggedIn, account: account, device: local, devices: [conflict]), deviceID: target.uuid)
        try require(saved.records() == [expected] && saved.loadIDApproval(for: record.id)?.credential.id == approval.credential.id,
                    "Rejected edit changed the original record or its approval")
        let own = try saved.upsert(address: ownAddress.canonicalAddress, port: 5908, name: peer.name, customName: "Old",
                                   code: "", deviceID: peer.uuid)
        let cleared = try saved.renameAccountRecordIfUnchanged(recordID: own.id, address: ownAddress, deviceID: peer.uuid,
                                                               customName: "  ", snapshot: snapshot)
        try require(cleared?.customName == nil && cleared?.displayName == peer.name, "Same-account alias could not be cleared")
        print("PASS same-account and cross-account ID aliases preserve metadata and approval; changed targets and stale edits do not take the alias path")
    }

    private static func checkDownloads(in root: URL) async throws {
        let local = root.appendingPathComponent("local", isDirectory: true)
        let remote = root.appendingPathComponent("remote", isDirectory: true)
        for directory in [local, remote] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let payload = Data(repeating: 37, count: 3 * 1024 * 1024)
        let source = remote.appendingPathComponent("file.bin")
        try payload.write(to: source)
        let entry = FileBrowserEntry(name: source.lastPathComponent, path: source.path, kind: .file,
                                     size: UInt64(payload.count), typeLabel: "File")
        let traffic = PortMappingTraffic()
        let host = FileTransferHost(scope: .directoryOnly(remote), hostName: "Synthetic host", traffic: traffic)
        let key = try PairingKey.generate()
        let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: [.fileTransfer])
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        let listener = try NWListener(using: parameters)
        defer { listener.cancel(); host.stop() }
        listener.newConnectionHandler = { connection in
            let peer = Peer(connection: connection)
            peer.onReady = { host.accept(peer) }
            peer.start()
        }
        let port = try start(listener)
        func openClient() async throws -> FileTransferClient {
            let client = try FileTransferClient(host: "127.0.0.1", port: port, key: key, clientName: "Synthetic viewer",
                                                localScope: .directoryOnly(local))
            _ = try await client.connect()
            return client
        }

        let complete = try await openClient()
        let result = try await complete.downloadForMobileAccount(id: UUID(), entry: entry, directory: local.path) { _ in }
        await complete.close()
        let final = URL(fileURLWithPath: result.finalPath)
        try require(try Data(contentsOf: final) == payload, "Completed mobile download changed the file")
        traffic.setDesktopActive(true)
        enum Interruption { case desktop, cancel, dismiss, disconnect }
        var preserved: [String] = []
        for action in [Interruption.desktop, .cancel, .dismiss, .dismiss, .disconnect] {
            let client = try await openClient()
            let id = UUID()
            let partial = local.appendingPathComponent(".\(entry.name).\(id.uuidString.lowercased()).qdpart")
            let transfer = Task {
                if action == .desktop {
                    return try await client.download(id: id, sourcePath: entry.path, destinationDirectory: local.path,
                                                     relativePath: entry.name, expectedSize: entry.size, expectedModifiedAt: nil)
                }
                return try await client.downloadForMobileAccount(id: id, entry: entry, directory: local.path) { _ in }
            }
            try await waitUntil("No bytes received before \(action)") {
                let attributes = try? FileManager.default.attributesOfItem(atPath: partial.path)
                return (attributes?[.size] as? NSNumber)?.intValue ?? 0 > 0
            }
            switch action {
            case .desktop: await client.close()
            case .cancel: try await client.stopTransfer(id: id, deletePartial: true)
            case .dismiss: transfer.cancel(); await client.close()
            case .disconnect: host.stop()
            }
            do {
                _ = try await transfer.value
                throw DeskError.invalid("Interrupted download succeeded during \(action)")
            } catch FileTransferClientError.stopped where action == .cancel {
            } catch FileTransferClientError.disconnected where action != .cancel {
            }
            await client.close()
            if action == .desktop { preserved = [partial.lastPathComponent, final.lastPathComponent].sorted() }
            try require(try FileManager.default.contentsOfDirectory(atPath: local.path).sorted() == preserved,
                        "\(action) left an orphaned file or removed a different transfer")
            try require(try Data(contentsOf: final) == payload, "\(action) changed the completed download")
        }
        print("PASS mobile account download cancellation, repeated dismissal and disconnect preserve completed files and desktop partials")
    }

    private static func start(_ listener: NWListener) throws -> UInt16 {
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: DispatchQueue(label: "checks.mobile.account.files"))
        guard ready.wait(timeout: .now() + 8) == .success, let port = listener.port?.rawValue, port != 0 else {
            throw DeskError.invalid("File listener did not start")
        }
        return port
    }

    private static func waitUntil(_ failure: String, _ condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now.advanced(by: .seconds(8))
        while !condition() {
            guard ContinuousClock.now < deadline else { throw DeskError.invalid(failure) }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    private static func require(_ condition: @autoclosure () throws -> Bool, _ reason: String) throws {
        guard try condition() else { throw DeskError.invalid(reason) }
    }
}
