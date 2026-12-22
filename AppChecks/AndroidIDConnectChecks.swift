import Foundation
import Network
import QuietDeskCore

private struct IDFixtureReady: Decodable {
    let type: String
    let origin: String
    let fingerprint: String
    let accounts: [String: String]
}

private final class AndroidIDFixture {
    let ready: IDFixtureReady
    private let process = Process()
    private let input = Pipe()
    private let passwords: [String: String]

    init() throws {
        guard let executable = ProcessInfo.processInfo.environment["QUIETDESK_MOBILE_ID_FIXTURE_BIN"] else {
            throw MobileCheckFailure("Missing the disposable Android ID service")
        }
        passwords = Dictionary(uniqueKeysWithValues: ["host", "viewer", "lockout"].map { role in
            (role, "synthetic-" + UUID().uuidString)
        })
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = ["-test.run=^TestNativeIDConnectFixture$", "-test.timeout=0"]
        var environment = ProcessInfo.processInfo.environment
        environment["QUIETDESK_IDCONNECT_FIXTURE"] = "1"
        process.environment = environment
        let output = Pipe()
        process.standardInput = input
        process.standardOutput = output
        process.standardError = FileHandle.nullDevice
        try process.run()
        do {
            let payload = Dictionary(uniqueKeysWithValues: passwords.map { ($0.key + "Password", $0.value) })
            try input.fileHandleForWriting.write(contentsOf: try JSONEncoder().encode(payload) + Data([0x0a]))
            var line = Data()
            while !line.contains(0x0a) && line.count < 32_768 {
                let chunk = output.fileHandleForReading.availableData
                guard !chunk.isEmpty else { throw MobileCheckFailure("The Android ID service exited before reporting readiness") }
                line.append(chunk)
            }
            ready = try JSONDecoder().decode(IDFixtureReady.self, from: Data(line.prefix(while: { $0 != 0x0a })))
            try require(ready.type == "ready", "Invalid Android ID service readiness message")
        } catch {
            try? input.fileHandleForWriting.close()
            if process.isRunning { process.terminate() }
            process.waitUntilExit()
            throw error
        }
    }

    deinit {
        try? input.fileHandleForWriting.close()
        if process.isRunning { process.waitUntilExit() }
    }

    func login(_ bridge: any AccountKernelBridge, role: String) async throws -> AccountStateSnapshot {
        guard let username = ready.accounts[role], let password = passwords[role] else {
            throw MobileCheckFailure("Missing synthetic ID fixture account")
        }
        let _: IDAcknowledgement = try await bridge.call("account.server.set", params: ["url": ready.origin, "fingerprint": ready.fingerprint])
        let _: IDAcknowledgement = try await bridge.call("account.login.password", params: ["username": username, "password": password])
        return try await pollAndroidAccountHost("synthetic ID login") {
            let state: AccountStateSnapshot = try await bridge.call("account.state", params: AccountStateParameters())
            if let error = state.login.error { throw error }
            return state.phase == .loggedIn ? state : nil
        }
    }
}

private struct IDAcknowledgement: Decodable {}
private struct IDPresence: Encodable {
    let sharing = true
    let port: UInt16
    var udp = false
    let lan: [String] = []
}
private struct IDStart: Encodable {
    struct Device: Encodable {
        let name: String
        let platform: String
        let model = "Synthetic"
        let appVersion = "0.8.0"
        let osVersion = "15"
        let caps: [String]
    }
    let stateDir: String
    let storageKey: Data
    let device: Device
    let foreground = true
    let defaultServer = ""
}

@MainActor
func checkAndroidIDConnect(rustLibrary: String, tailnetLibrary: String, packets: [VideoPacket]) async throws {
    let fixture = try AndroidIDFixture()
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent("quietdesk-android-id-" + UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    guard let helper = ProcessInfo.processInfo.environment["QUIETDESK_MOBILE_ACCOUNT_HOST_BIN"] else {
        throw MobileCheckFailure("Missing the isolated macOS account helper")
    }
    let android = try AndroidNativeDylib(path: rustLibrary)
    let loaded = try android.tailnetCommand(["op": "setLibraryPath", "path": tailnetLibrary])
    try require(loaded["ok"] as? Bool == true, "Android could not load the Go account library")

    func begin(_ bridge: any AccountKernelBridge, name: String, platform: String, caps: [String]) async throws {
        let _: IDAcknowledgement = try await bridge.call("account.start", params: IDStart(
            stateDir: directory.appendingPathComponent(name).path, storageKey: PairingKey.generate().data,
            device: .init(name: name, platform: platform, caps: caps)))
    }
    func closeAndroidAccount() {
        _ = try? android.rawAccountRequest(Data(#"{"id":1,"op":"account.stop","params":{}}"#.utf8))
    }
    func waitForNode(_ bridge: any AccountKernelBridge, uuid: UUID) async throws -> AccountRelayRoute {
        try await pollAndroidAccountHost("registered device appears in account relay presence") {
            try? await bridge.call("relay.viewerTicket", params: ["uuid": uuid.uuidString.lowercased()])
        }
    }
    func hostSettings(_ bridge: any AccountKernelBridge) async throws -> AccountIDConnectState {
        try await pollAndroidAccountHost("ID sharing settings") {
            let state: AccountStateSnapshot = try await bridge.call("account.state", params: AccountStateParameters())
            return state.idConnect.flatMap { $0.available && !$0.code.isEmpty ? $0 : nil }
        }
    }

    try await androidViewsSwift()
    try await swiftViewsAndroid()

    func androidViewsSwift() async throws {
        let host = try MobileInteropAccountHelper(executable: helper, directory: directory.appendingPathComponent("swift-host"))
        defer { host.stop() }
        try await begin(host, name: "Synthetic Swift host", platform: "macos", caps: ["host", "viewer", "qdax1"])
        let swiftState = try await fixture.login(host, role: "host")
        let admission = MobileIDHostAdmission(bridge: host)
        let synthetic = try SyntheticMacHost(key: PairingKey.generate(), packets: packets,
                                            hostDeviceID: swiftState.device.uuid, accountBridge: host, idAdmission: admission)
        defer { synthetic.stop() }
        let _: IDAcknowledgement = try await host.call("account.host.set", params: IDPresence(port: synthetic.port, udp: true))
        _ = try await AccountIDConnection.set(.init(permission: .confirm), through: host)
        let code = try await hostSettings(host).code
        let ticket = try await AccountIDConnection.hostTicket(through: host)
        let registration = try AccountIDConnection.hostRegistration(for: ticket, localPort: synthetic.port, through: host,
                                                                    peerAssist: .automatic)
        synthetic.attachRelayRegistration(registration)
        let registered = SharedBox(false)
        registration.onStatus = { status in
            if case .online = status { registered.update { $0 = true } }
        }
        registration.start()
        let _: Bool = try await pollAndroidAccountHost("Swift host registered on TLS relay") { registered.get() ? true : nil }
        try await AccountIDConnection.hostStatus(node: ticket.route.node, online: true, through: host)
        _ = try await waitForNode(host, uuid: swiftState.device.uuid)

        try await begin(android, name: "Synthetic Android viewer", platform: "android", caps: ["viewer", "qdax1"])
        defer { closeAndroidAccount() }
        _ = try await fixture.login(android, role: "viewer")
        let nid = swiftState.device.nid
        let viewer = try android.startViewer(config: ["host": "qd:\(nid)", "accountSecret": code, "allowUdp": false, "autoReconnect": false])
        try require(viewer != 0, "Android ID viewer could not start")
        defer { android.stopViewer(viewer) }
        var route = false
        var reliableVideo = false
        var frames = 0
        var saved: [String: Any]?
        let _: Bool = try await pollAndroidAccountHost("Android receives Swift H.264 over the real ticket relay", timeout: .seconds(16)) {
            for event in try android.pollEvents(viewer) {
                switch event["event"] as? String {
                case "accountRoute":
                    route = event["label"] as? String == "平台中继" && event["scope"] as? String == "desktop"
                        && event["controlRoute"] as? String == "relay"
                case "mediaPath":
                    if let entry = event["observation"] as? [String: Any], entry["phase"] as? Int == 2 {
                        reliableVideo = [2, 3].contains(entry["path"] as? Int ?? 0) && (entry["connectionID"] as? Int ?? 0) > 0
                    }
                case "accountApprovalSaved":
                    saved = event
                case "ended": throw MobileCheckFailure("Android ID viewer ended: \(event["reason"] ?? "")")
                default: break
                }
            }
            while let (meta, _) = android.popFrame(viewer) {
                frames += 1
                _ = android.markDecoded(viewer, sequence: meta.sequence)
            }
            return route && reliableVideo && frames >= 4 ? true : nil
        }
        let mapping = try android.portMappingCommand([
            "op": "start", "id": "android-id-scope", "host": "qd:\(nid)", "port": 5908,
            "targetHost": "127.0.0.1", "targetPort": 12345, "localPort": 0
        ])
        try require(mapping["ok"] as? Bool == false && (mapping["error"] as? String)?.contains("不支持端口映射") == true,
                    "Android desktop-only ID session was offered port mapping")
        _ = try android.sendCommand(viewer, ["op": "disconnect"])
        let _: Bool = try await pollAndroidAccountHost("Android viewer session releases the host offer") {
            let state: AccountStateSnapshot = try await host.call("account.state", params: AccountStateParameters())
            return state.endedSessions?.isEmpty == false ? true : nil
        }
        let _: Bool = try await pollAndroidAccountHost("first Swift control channel closed") {
            synthetic.state.get().peer == nil ? true : nil
        }
        guard let saved, (saved["peer"] as? String).flatMap(UUID.init(uuidString:)) == swiftState.device.uuid else {
            throw MobileCheckFailure("Android did not deliver the explicitly persistent desktop grant")
        }
        let trusted = try android.startViewer(config: ["host": "qd:\(nid)", "accountApproved": saved, "allowUdp": true, "autoReconnect": false])
        try require(trusted != 0, "Android saved desktop viewer could not start")
        defer { android.stopViewer(trusted) }
        var trustedRoute = false
        var direct = false
        var udp = false
        var pictures = 0
        let _: Bool = try await pollAndroidAccountHost("Android opens a fresh offer and receives UDP video with account peer observations", timeout: .seconds(16)) {
            let events = try android.pollEvents(trusted)
            if events.contains(where: { $0["event"] as? String == "ended" }) {
                throw MobileCheckFailure("Saved Android desktop credential could not reopen the route")
            }
            try require(!events.contains(where: { $0["event"] as? String == "accountWaiting" }),
                        "Saved Android desktop credential attempted another code exchange")
            trustedRoute = trustedRoute || events.contains { $0["event"] as? String == "accountRoute" }
            for event in events {
                guard let entry = event["observation"] as? [String: Any] else { continue }
                if event["event"] as? String == "mediaPath", entry["phase"] as? Int == 2 {
                    udp = entry["path"] as? Int == 1
                } else if event["event"] as? String == "relayPath" {
                    direct = entry["reason"] as? Int == 11 && (entry["peerTrace"] as? Int ?? 0) > 0
                }
            }
            while let (meta, _) = android.popFrame(trusted) {
                if udp && direct { pictures += 1 }
                _ = android.markDecoded(trusted, sequence: meta.sequence)
            }
            return trustedRoute && admission.sessions.get().count == 2 && direct && udp && pictures >= 4 ? true : nil
        }
        let sessions = admission.sessions.get()
        try require(sessions[0] != sessions[1] && admission.exchangeOffers.get().count == 1,
                    "Android did not consume a fresh trusted offer on the Swift host")
        _ = try android.sendCommand(trusted, ["op": "disconnect"])
        print("PASS Android delivered Swift H.264 over reliable relay, denied port mapping, and committed UDP and peer assist on a fresh offer")
    }

    func swiftViewsAndroid() async throws {
        try await begin(android, name: "Synthetic Android host", platform: "android", caps: ["host", "viewer", "qdax1"])
        defer { closeAndroidAccount() }
        let host = try await fixture.login(android, role: "host")
        let started = try android.hostStart([
            "deviceName": "Synthetic Android host", "deviceId": host.device.uuid.uuidString,
            "accountSharing": true, "pairingCode": "", "port": 0, "screenWidth": 320, "screenHeight": 240,
            "allowControl": false, "audioEnabled": false, "clipboardEnabled": false,
            "storageDir": directory.appendingPathComponent("host-files").path,
        ])
        guard started["ok"] as? Bool == true, let handle = (started["handle"] as? NSNumber)?.uint64Value,
              let port = (started["localPort"] as? NSNumber)?.uint16Value,
              let hostPort = NWEndpoint.Port(rawValue: port) else {
            throw MobileCheckFailure("Failed to start the synthetic Android ID host")
        }
        defer { android.hostStop(handle) }
        let _: IDAcknowledgement = try await android.call("account.host.set", params: IDPresence(port: port))
        _ = try await AccountIDConnection.set(.init(permission: .confirm, rotate: .afterSession), through: android)
        let before = try await hostSettings(android).code
        let registered = try await waitForNode(android, uuid: host.device.uuid)

        let viewer = try MobileAccountManager(dylibPath: tailnetLibrary, directory: directory.appendingPathComponent("swift-viewer"),
                                              storageKey: PairingKey.generate().data)
        try await viewer.activate()
        let viewerState = try await fixture.login(viewer, role: "viewer")
        guard let viewerAccount = viewerState.account?.id else {
            throw MobileCheckFailure("Signed-in Android ID fixture viewer lacks account identity")
        }
        let target = try AccountIDConnection.parseAddress(String(host.device.nid))

        func attempt(_ bridge: any AccountKernelBridge, secret: String, decision: Bool? = nil) async throws
                -> (AccountExchangeResult, RelayViewerBridge, UInt16, String) {
            let plan = try await AccountIDConnection.routes(for: target, through: bridge)
            guard plan.mode == .code, let sid = plan.session, let route = plan.routes.first, route.kind == .relay else {
                throw MobileCheckFailure("Android host did not offer the platform relay")
            }
            let opened = try await AccountIDConnection.openRelay(route, session: sid, through: bridge)
            guard let port = NWEndpoint.Port(rawValue: opened.port) else { throw MobileCheckFailure("Invalid relay fixture port") }
            let task = Task {
                try await exchangeWithAndroidHost(bridge, target: .code(nid: target.nid, secret: secret, session: sid),
                                                   endpoint: .hostPort(host: "127.0.0.1", port: port))
            }
            defer { task.cancel() }
            if let decision {
                let panel: [String: Any] = try await pollAndroidAccountHost("Android ID approval panel") {
                    android.hostPollEvents(handle).first { $0["event"] as? String == "accountApproval" }
                }
                try require(panel["mode"] as? String == "code" && !(panel["account"] as? String ?? "").isEmpty,
                            "Android did not show the certified ID viewer and account")
                let visitor = panel["visitor"] as? [String: Any]
                try require((visitor?["accountID"] as? String).flatMap(UUID.init(uuidString:)) == viewerAccount
                            && (visitor?["deviceID"] as? NSNumber)?.intValue == viewerState.device.nid
                            && visitor?["session"] as? String == sid,
                            "Android did not expose the certified visitor bound to this ID offer")
                guard let id = panel["id"] as? String else { throw MobileCheckFailure("Invalid Android ID confirmation") }
                let reply = try android.hostCommand(handle, ["cmd": "decideAccountViewer", "id": id, "allow": decision])
                try require(reply["ok"] as? Bool == true, "Android declined the live synthetic confirmation action")
            }
            return (try await task.value, opened.bridge, opened.port, sid)
        }

        let (denied, deniedBridge, _, _) = try await attempt(viewer, secret: before, decision: false)
        deniedBridge.stop()
        guard case .rejected(let denial) = denied, denial.reason == "denied" else {
            throw MobileCheckFailure("Android ID local denial was not delivered")
        }

        let (accepted, bridge, localPort, sid) = try await attempt(viewer, secret: before, decision: true)
        defer { bridge.stop() }
        guard case .approved(let credential, let device) = accepted, device.uuid == host.device.uuid,
              credential.scope == .desktop, !credential.persistent else {
            throw MobileCheckFailure("Android did not issue a temporary desktop credential after confirmation")
        }
        let records = MobileDeviceStore(directory: directory.appendingPathComponent("id-records"), secrets: InMemoryMobileSecretStore())
        let saved = try records.upsert(address: "127.0.0.1", port: localPort, name: "Android ID host", code: credential.pairingKey.code)
        let session = MobileViewerSession(store: records, enableHardwareAudioOutput: false, clipboardBaseDirectory: directory.appendingPathComponent("id-clipboard"))
        defer { session.disconnect() }
        session.start(.init(recordID: saved.id, displayTitle: "Android ID host", host: "127.0.0.1", port: localPort, key: credential.pairingKey,
                            udpEnabled: false, autoReconnect: false, handshakeTimeout: 6))
        try await AccountIDConnection.begin(sid, role: .viewer, route: .relay, through: viewer)
        var noteEvent: [String: Any]?
        try await receiveAndroidHostVideo(session, android: android, handle: handle, frames: try framesForAndroidHost(packets)) { events in
            noteEvent = events.first { $0["event"] as? String == "sessionNoteConsent" } ?? noteEvent
        }
        try require(records.records().first?.knownRelayDeviceID == registered.deviceID,
                    "Android ID Hello did not identify the registered platform relay target")
        guard let noteParams = noteEvent?["scope"] as? [String: Any],
              noteParams["session"] as? String == sid,
              (noteParams["account"] as? String).flatMap(UUID.init(uuidString:)) == host.account?.id,
              (noteParams["directoryEpoch"] as? NSNumber)?.uint64Value == host.directoryEpoch,
              let hostNotes = AccountSessionNotes(host), let viewerNotes = AccountSessionNotes(viewerState) else {
            throw MobileCheckFailure("Android note consent was not bound to the verified session and login")
        }
        _ = try await hostNotes.call(android, action: .allow, session: sid)
        // Offer the standalone roles with the issued key and ID so the host enforces the scope.
        let standaloneOffer = try AccountSessionCredential(id: credential.id, key: credential.key, scope: .full,
                                                           exp: credential.exp, persistent: credential.persistent)
        let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: hostPort)
        for role in [MediaChannelRole.fileTransfer, .portMapping] {
            try await rejectAndroidHostKey(standaloneOffer.pairingKey, endpoint: endpoint, role: role,
                                           reason: "Android desktop credential authenticated the \(role) channel")
        }
        session.disconnect()
        try await AccountIDConnection.end(sid, result: .ok, through: viewer)
        let eligible = try await viewerNotes.call(viewer, action: .list)
        try require(eligible.contains { $0.id == sid && $0.state == "allowed" && !$0.incoming },
                    "Completed Android host session did not appear in the viewer's eligible notes")
        let text = "Synthetic Android after-session note"
        _ = try await viewerNotes.call(viewer, action: .send, session: sid, body: text)
        _ = try await viewerNotes.call(viewer, action: .send, session: sid, body: text)
        let inbox = try await hostNotes.call(android, action: .list)
        try require(inbox.contains { $0.id == sid && $0.incoming && $0.state == "pending" && $0.body == nil },
                    "Android inbox disclosed a note before manual open")
        let opened = try await hostNotes.call(android, action: .open, session: sid)
        try require(opened.count == 1 && opened[0].body == text && opened[0].state == "delivered",
                    "Opening the Android note did not return the synthetic message")
        print("PASS signed Android JNI note authorization, delivery, retry and manual open")
        let changed: String = try await pollAndroidAccountHost("afterSession rotates the Android temporary code") {
            let state: AccountStateSnapshot = try await android.call("account.state", params: AccountStateParameters())
            return state.idConnect.flatMap { $0.code != before && !$0.code.isEmpty ? $0.code : nil }
        }
        print("PASS Android host denied and approved verified ID requests, streamed desktop video, rejected standalone roles, and rotated the code")

        let lockout = try MobileAccountManager(dylibPath: tailnetLibrary, directory: directory.appendingPathComponent("lockout"),
                                               storageKey: PairingKey.generate().data)
        try await lockout.activate()
        _ = try await fixture.login(lockout, role: "lockout")
        // Both fixtures enter from the relay's loopback address.
        try await Task.sleep(for: .seconds(10))
        for _ in 0..<5 {
            let (result, relay, _, _) = try await attempt(lockout, secret: "wrong-synthetic-code")
            relay.stop()
            guard case .rejected(let rejection) = result, rejection.reason == "bad_secret" else {
                throw MobileCheckFailure("Android host did not reject an incorrect code")
            }
            // Native ingress allows three attempts per ten seconds for one relay source.
            try await Task.sleep(for: .milliseconds(3600))
        }
        let locked = try await hostSettings(android)
        try require(locked.code != changed && locked.lockedUntil > 0, "Android did not rotate on detection of five failures")
        let (result, relay, _, _) = try await attempt(lockout, secret: locked.code)
        relay.stop()
        guard case .rejected(let rejection) = result, rejection.reason == "locked",
              (1...300).contains(rejection.retryAfter ?? 0) else {
            throw MobileCheckFailure("Android host did not enforce the code lock with a retry interval")
        }
        print("PASS Android rejects five incorrect ID codes and returns the real lockout duration")
    }
}
