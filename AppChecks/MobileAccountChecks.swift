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
        try checkOfficialLogin()
        try checkLocalRelay(in: root.appendingPathComponent("relays"))
        try await checkRelaySwitch()
        try checkDesktopRelayAssist()
        try checkRelayQuality()
        try checkRelayVideo()
        try await checkAccountFileRequest()
        try checkHistory()
        try await checkDownloads(in: root)
        try checkAccountAliases(in: root)
    }

    private static func checkOfficialLogin() throws {
        let origin = "https://desk.xiaok.eu.org"
        let token = String(repeating: "A", count: 43)
        func link(_ server: String) -> String {
            let base = Data(server.utf8).base64EncodedString().replacingOccurrences(of: "/", with: "_")
                .replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "=", with: "")
            return "quietdesk://enroll?s=\(base)&t=\(token)"
        }
        for valid in [origin, origin + ":443", origin.uppercased()] {
            try require(MobileEnrollmentLink(link(valid))?.server.absoluteString == origin, "Official login QR was rejected")
        }
        for invalid in ["http://desk.xiaok.eu.org", origin + ".invalid", origin + ":444", origin + "@elsewhere.invalid",
                        origin + "/login", origin + "?next=elsewhere", origin + "#fragment", "https://127.0.0.1"] {
            try require(MobileEnrollmentLink(link(invalid)) == nil, "Enrollment link changed service")
        }
        let localFixture = link("https://127.0.0.1:14001") + "&f=" + String(repeating: "a", count: 64)
        try require(MobileEnrollmentLink(localFixture) == nil, "Fixture overrides leaked into the normal client")
        for extra in ["&f=" + String(repeating: "a", count: 64), "&t=" + token, "&s=QQ", "&more=1", "#", "="] {
            try require(MobileEnrollmentLink(link(origin) + extra) == nil, "Unexpected enrollment parameter accepted")
        }
        let member = AccountProfileState(id: UUID(), username: "test", displayName: "Test")
        let device = AccountLocalDeviceState(uuid: UUID(), name: "Synthetic")
        let state = AccountStateSnapshot(rev: 1, phase: .loggedIn, server: .init(url: origin), account: member,
                                         device: device, directoryEpoch: 1)
        guard let scope = MobileHubScope(state) else { throw DeskError.invalid("Missing account scope") }
        let path = "/link/" + token + "#nodes"
        let other = origin + ".invalid"
        try require(scope.webDestination(origin + path, base: origin, section: .nodes) != nil &&
                    scope.webDestination(other + path, base: other, section: .nodes) == nil &&
                    scope.webDestination(origin + path, base: origin, section: .billing) == nil,
                    "One-time management link accepted the wrong origin or destination")
        print("PASS iOS official origin, enrollment QR and scoped management links")
    }

    private static func checkLocalRelay(in root: URL) throws {
        let memory = InMemoryMobileRelaySecretStore()
        var store = MobileRelayStore(directory: root, secrets: memory)
        let endpoint = try RelayEndpoint(address: "tls://node.example.invalid:443")
        let local = try PairingKey.generate(), remote = try PairingKey.generate()
        let profile = AccountProfileState(id: UUID(), username: "test", displayName: "Test")
        let state = AccountStateSnapshot(rev: 1, phase: .loggedIn, server: .init(url: OfficialAccount.origin),
                                         account: profile, device: .init(uuid: UUID(), name: "Synthetic"))
        let config = AccountRelayConfig(id: "rc_" + String(repeating: "B", count: 22), name: "Synced",
                                        address: endpoint.address, accessKey: remote.data.map { String(format: "%02x", $0) }.joined(),
                                        certSHA256: String(repeating: "a", count: 64))
        guard let scope = RelayAccountScope(state) else { throw DeskError.invalid("Missing synthetic account") }
        let bound = scope.reference(to: config.id)
        let first = try store.upsert(endpoint: endpoint, customName: "Local", accessKeyHex: local.code)
        guard let revision = store.offlineRevision(endpoint),
              let raw = MobileRelayCode.export(revision, from: store), let qr = MobileRelayCode(raw) else {
            throw DeskError.invalid("Local relay QR export")
        }
        store.replaceAccountNodes([config], scope: scope)
        try require(store.nodes().count == 2 && Set(store.nodes().map(\.id)).count == 2 &&
                    store.node(for: endpoint, requiring: nil) == first, "One relay shadowed another")
        try require(try store.credentials(for: endpoint)?.accessKey == local.data &&
                    store.credentials(for: endpoint, requiring: bound)?.accessKey == remote.data &&
                    store.credentials(for: endpoint, requiring: bound)?.leafPin != nil &&
                    store.credentials(for: endpoint)?.leafPin == nil, "Relay secrets were mixed")
        try store.setEnabled(false, reviewed: revision)
        try require(try store.credentials(for: endpoint) == nil && store.credentials(for: endpoint, requiring: bound) != nil,
                    "Disabling a manual node changed the synced node")
        try require(MobileRelayCode.export(revision, from: store) == nil, "Stale QR export")
        store = MobileRelayStore(directory: root, secrets: memory)
        try require(store.nodes().count == 1 && !store.nodes()[0].isEnabled, "Disabled state lost after restart")
        _ = try store.upsert(endpoint: endpoint, customName: "Renamed", accessKeyHex: local.code)
        guard let edited = store.offlineRevision(endpoint), edited.node?.isEnabled == false else {
            throw DeskError.invalid("Editing enabled a disabled node")
        }
        try store.setEnabled(true, reviewed: edited)
        try require(try store.credentials(for: endpoint)?.accessKey == local.data, "Re-enable lost credentials")
        try store.remove(endpoint)
        store.replaceAccountNodes([config], scope: scope)
        guard let empty = store.offlineRevision(endpoint), empty.node == nil else { throw DeskError.invalid("Missing local slot") }
        try require(try store.credentials(for: endpoint) == nil && store.loadAccessKeyHex(for: endpoint) == nil,
                    "Manual route fell back to synced access key")
        try qr.save(in: store, reviewed: empty, certificate: nil)
        store.replaceAccountNodes([], scope: nil)
        try require(try store.credentials(for: endpoint)?.accessKey == local.data, "Logout removed manual relay")
        do {
            _ = try store.credentials(for: endpoint, requiring: bound)
            throw DeskError.invalid("Retired account route fell back to local credentials")
        } catch DeskError.invalid(let message) where message.contains("来自账号") {}
        let persisted = try String(contentsOf: root.appendingPathComponent("relay_nodes.json"), encoding: .utf8)
        try require(!persisted.contains(config.accessKey) && !persisted.contains(bound) &&
                    !persisted.contains(local.code), "Relay secrets reached the settings file")
        print("PASS iOS local relay QR, collision, pin isolation, disable/edit/restart, delete and sign-out")
    }

    private static func checkDesktopRelayAssist() throws {
        for scope: OutboundProxyRouting.Scope? in [nil, .relay, .direct] {
            let desktop = MobileAccountRoute.DesktopSelection(reason: .accountPlan, proxyScope: scope,
                                                              refreshCredential: nil, record: { _ in })
            for mode in RelayPeerAssistMode.allCases {
                for allowed: Bool? in [nil, true, false] {
                    for enabled in [false, true] {
                        let expected = scope == nil && enabled && allowed != false ? mode : .off
                        try require(desktop.relayAssist(mode, viewerUDP: enabled, routeUDP: allowed) == expected,
                                    "Platform desktop assist ignored the proxy, viewer, node or peer-assist policy")
                    }
                }
            }
        }
        print("PASS same-account desktop relay assist respects TCP-only, proxy, node and legacy plans")
    }

    private static func checkRelayVideo() throws {
        let states: [RelayPeerPathState] = [.relay, .checking, .direct(.host), .direct(.srflx), .direct(.prflx), .relayFaster, .unreachable]
        for peer in states {
            let tcp = MobileRelayVideo(path: .committed(.tcp, relayedUDP: false), peer: peer)
            let shared = MobileRelayVideo(path: .committed(.shared, relayedUDP: false), peer: peer)
            let trial = MobileRelayVideo(path: .trialUDP(relayed: true), peer: peer)
            try require(tcp.media == .relayTCP && !tcp.punched && tcp.label == "中继 TCP 视频" &&
                        shared.media == .relayCompatibleTCP && !shared.punched && shared.label == "中继 TCP 兼容模式" &&
                        trial.media == .udpTrial && !trial.punched && !trial.label.contains("直连"),
                        "An outer peer event promoted a reliable stream or an uncommitted trial")
            let udp = MobileRelayVideo(path: .committed(.udp, relayedUDP: true), peer: peer)
            try require(udp.punched == peer.isDirect && udp.label.hasPrefix("打洞直连") == peer.isDirect,
                        "Committed UDP label disagrees with current peer selection")
        }
        let udp = MediaSession.DiagnosticVideoPath.committed(.udp, relayedUDP: true)
        try require(MobileRelayVideo(path: udp, peer: .direct(.host)).label == "打洞直连 · P2P UDP" &&
                    MobileRelayVideo(path: udp, peer: .direct(.host), privateLAN: true).label == "打洞直连 · 局域网",
                    "Interface type alone mislabeled a public address as LAN")
        print("PASS mobile committed TCP, compatibility, UDP trials, peer nomination and return to relay")
    }

    private static func checkRelayQuality() throws {
        var hello = Hello(name: "test", width: 1920, height: 1080, settings: .automaticDefault, canControl: true,
                          mediaTransportV1: true, adaptiveVideoV1: true, automaticDefaultQualityV1: true)
        for relay in [false, true] {
            for proxy in [false, true] {
                let initial = MobileRelayQuality.preference(hello: hello, saved: nil, localPeer: true, relay: relay, proxy: proxy)
                try require(initial == (relay || proxy ? .automaticDefault : .automaticLocalDefault),
                            "Loopback bridge was treated as a LAN desktop")
            }
        }
        let preferred = StreamSettings.automaticLocalDefault
        let legacy = Hello(name: "test", width: 1920, height: 1080, settings: .automaticDefault, canControl: true)
        for (offer, relay) in [(hello, false), (legacy, true)] {
            try require(try MobileRelayQuality(hello: offer, preferred: preferred, relay: relay, ticketKbps: 400, now: 0) == nil,
                        "Legacy or direct session opted into relay adaptation")
        }
        for negotiated in [false, true] {
            hello.subMegabitVideoV1 = negotiated
            let quality = try MobileRelayQuality(hello: hello, preferred: preferred, relay: true, ticketKbps: 1_000, now: 0)
            let start = quality?.policy.startingSettings(maximumMegabits: 30)
            try require(start?.videoKbps == (negotiated ? 780 : 1_000), "Unnegotiated or incorrect fractional rate")
        }
        guard var quality = try MobileRelayQuality(hello: hello, preferred: preferred, relay: true,
                                                   ticketKbps: 8_000, now: 0) else { throw DeskError.invalid("no policy") }
        try require(quality.policy.upperBound.megabits == 6 && quality.policy.preferred == preferred, "Initial ticket ignored")
        _ = quality.updateRoute(committedUDP: false, direct: true, ticketKbps: 8_000, now: 1)
        try require(!quality.bypassesRelay && quality.policy.routeBitrateLimit == 6, "Probe exempted TCP from the ticket")
        _ = quality.updateRoute(committedUDP: true, direct: true, ticketKbps: 8_000, now: 2)
        try require(quality.bypassesRelay && quality.policy.routeBitrateLimit == nil, "Committed direct video stayed capped")
        let state = VideoStreamState(settings: hello.settings, width: 1920, height: 1080)
        var tuning = try VideoTuningSession(applied: state, supportsInPlaceBitrate: true)
        guard let reduced = quality.policy.reduceLoad(for: .network, severe: true, now: 4),
              quality.apply(reduced, to: &tuning, now: 4), let first = tuning.nextRequest() else {
            throw DeskError.invalid("Missing mobile reduction")
        }
        try require(first.settings.videoKbps < state.settings.videoKbps && first.inPlaceBitrateV1 == true, "No reduction")
        _ = try quality.policy.chooseManually(preferred, now: 5)
        try tuning.choose(preferred)
        _ = quality.updateRoute(committedUDP: true, direct: false, ticketKbps: 4_000, now: 6)
        try require(try !quality.policy.constrainNextRequest(&tuning) && tuning.pending?.id == first.id,
                    "A ticket renewal replaced the running request")
        let reply = StreamSettingsResult(id: first.id, state: VideoStreamState(settings: reduced, width: 1920, height: 1080))
        try require(try tuning.receive(reply), "Lost in-flight response")
        quality.policy.receiveSettingsResult(reply, for: first.settings, now: 7)
        try quality.policy.constrainNextRequest(&tuning)
        guard let second = tuning.nextRequest() else { throw DeskError.invalid("Missing manual follow-up") }
        try require(second.settings.megabits == 3 && quality.policy.preferred == preferred, "Renewed ticket or manual choice lost")
        _ = tuning.setViewAllowed(false)
        quality.policy.rejectPending(now: 8)
        try require(!quality.apply(preferred, to: &tuning, now: 9) && tuning.nextRequest() == nil, "Tuned while view was denied")
        print("PASS relay quality distinguishes LAN, ticket, P2P and TCP, serializes user choices and respects permissions")
    }

    private static func checkHistory() throws {
        var log = MobileTransferHistory()
        let first = UUID(), second = UUID()
        log.begin(id: first, name: "photo", sending: true)
        try require(log.active?.total == nil, "unknown size reported as zero")
        log.progress(id: first, bytes: 3, total: 5)
        log.stop(id: first, reason: "cancelled")
        log.finish(id: first, bytes: 5)
        try require(log.active == nil && log.items.first?.category == .incomplete, "late update revived cancellation")
        log.begin(id: second, name: "file", sending: false, total: 0)
        log.finish(id: second, bytes: 0)
        try require(log.active?.id == second, "arrival without a local save counted as receipt")
        let saved = URL(fileURLWithPath: "/synthetic/example")
        log.finish(id: second, bytes: 0, saved: saved)
        try require(log.items.first?.local == saved && log.items.first?.category == .received, "saved zero-byte file missing")
        let third = UUID()
        log.begin(id: third, name: "movie", sending: true)
        log.finish(id: third, bytes: 200)
        log.stop(id: third, reason: "directory refresh failed")
        try require(log.items.first?.category == .sent, "listing failure overwrote a committed upload")
        print("PASS mobile file task boundaries, cancellation, local save and commit before directory refresh")
    }

    private static func checkRelaySwitch() async throws {
        let device = UUID()
        func allowed(policy: Bool?, supported: Bool?, phase: AccountPhase = .loggedIn) -> Bool {
            let features = AccountServerFeatures(platformRelay: true, clientRouteSwitch: policy)
            let peer = AccountPeerState(uuid: device, nid: 123456789, name: "Desk", platform: "macos",
                                        online: true, status: .connectable, relaySwitchable: supported)
            return AccountStateSnapshot(rev: 1, phase: phase, server: .init(features: features),
                                        device: .init(uuid: UUID(), name: "Viewer"), devices: [peer])
                .allowsRelaySwitch(toDevice: device)
        }
        try require(allowed(policy: true, supported: true) && !allowed(policy: nil, supported: true) &&
                    !allowed(policy: false, supported: true) && !allowed(policy: true, supported: nil) &&
                    !allowed(policy: true, supported: true, phase: .suspended), "Unexpected platform relay switch access")
        struct Bridge: AccountKernelBridge {
            let device: UUID
            let issued: String

            func request(_ json: Data) async throws -> Data {
                let id = device.uuidString.lowercased()
                guard let call = try JSONSerialization.jsonObject(with: json) as? [String: Any],
                      let requestID = call["id"], call["op"] as? String == "relay.switch",
                      call["params"] as? [String: String] == ["uuid": id, "node": "rb"] else {
                    throw DeskError.invalid("Unexpected relay request")
                }
                let route = ["kind": "relay", "node": issued, "selectedNode": issued,
                             "deviceID": id, "endpoint": "tls://relay.invalid:7443"]
                let result: [String: Any] = ["mode": "account", "routes": [route],
                    "target": ["uuid": id, "nid": 123456789, "name": "Desk", "platform": "macos"]]
                return try JSONSerialization.data(withJSONObject: ["id": requestID, "result": result])
            }
        }
        let plan = try await AccountIDConnection.switchRelay(for: device, node: "rb", through: Bridge(device: device, issued: "rb"))
        try require(plan.routes.first?.relay?.node == "rb", "Selected relay was lost")
        let other = try? await AccountIDConnection.switchRelay(for: device, node: "rb", through: Bridge(device: device, issued: "ra"))
        try require(other == nil, "Accepted a relay other than the requested node")
        print("PASS mobile relay switch requires policy, host support and exact node")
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
