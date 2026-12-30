import AppKit
@testable import QuietDesk
@testable import QuietDeskCore

private actor OfflineAccount: AccountKernelBridge {
    func request(_ json: Data) async throws -> Data { throw URLError(.notConnectedToInternet) }
}

/// Synthetic helper. Never starts a child process, reads saved credentials or opens a URL.
private actor AccountProbe: AccountKernelBridge {
    private struct Request: Decodable {
        let id: UInt64
        let op: String
        let params: [String: String]?
        private enum CodingKeys: String, CodingKey { case id, op, params }
        init(from decoder: Decoder) throws {
            let values = try decoder.container(keyedBy: CodingKeys.self)
            id = try values.decode(UInt64.self, forKey: .id)
            op = try values.decode(String.self, forKey: .op)
            params = try? values.decode([String: String].self, forKey: .params)
        }
    }
    private struct Reply: Encodable {
        let id: UInt64
        let result: AccountStateSnapshot
    }
    private let snapshot: AccountStateSnapshot
    private(set) var observedProbe = false

    init(_ snapshot: AccountStateSnapshot) { self.snapshot = snapshot }

    func request(_ json: Data) async throws -> Data {
        let request = try JSONDecoder().decode(Request.self, from: json)
        switch request.op {
        case "account.state":
            return try JSONEncoder().encode(Reply(id: request.id, result: snapshot))
        case "account.server.set":
            precondition(request.params == ["url": OfficialAccount.origin])
            observedProbe = true
            return Data(#"{"id":\#(request.id),"result":{"needsPin":false}}"#.utf8)
        default: preconditionFailure("Unexpected account operation")
        }
    }
}

@main
struct WorkspaceDomainChecks {
    @MainActor private static func checkPrivateRelays(root: String) async throws {
        let home = URL(fileURLWithPath: root).resolvingSymlinksInPath().path
        guard KeyStore.credentialsDirectory.resolvingSymlinksInPath().path.hasPrefix(home + "/"),
              AppDataLocation.folderName() == "QuietDesk-local.quietdesk.checks.domain" else {
            throw DeskError.invalid("Relay fixture must use a private home")
        }
        let defaults = UserDefaults.standard
        let keys = ["relayNodes", "disabledRelayNodes", "relayAddress", "relayNodeNames", "relayEnabled",
                    "relayNodeChoice", "relayDeviceID"]
        let previous = keys.map { ($0, defaults.object(forKey: $0)) }
        defer { for (key, old) in previous { defaults.set(old, forKey: key) } }

        let endpoint = try RelayEndpoint(address: "tls://127.0.0.1:1")
        let address = endpoint.address
        let local = try PairingKey.generate(), cloud = try PairingKey.generate()
        let node = AccountRelayConfig(id: "rc_" + String(repeating: "A", count: 22), name: "Cloud",
            address: address, accessKey: cloud.code.replacingOccurrences(of: "-", with: ""),
            certSHA256: String(repeating: "b", count: 64))
        let snapshot = AccountStateSnapshot(rev: 4, phase: .loggedIn, server: .init(url: OfficialAccount.origin),
            account: .init(id: UUID(), username: "fixture", displayName: "Synthetic account"),
            device: .init(uuid: UUID(), name: "Synthetic Mac"), relayConfigs: [node])
        let scope = RelayAccountScope(snapshot)!.reference(to: node.id)
        let signed = AccountModel(bridge: OfflineAccount(), remembersConfiguration: false, snapshot: snapshot)
        let services = DeskServices(account: signed)
        // Screen-wall models skip permission checks and account startup. Exercise the
        // real settings, persistence and route code with a synthetic directory only.
        let viewer = DeskModel(mode: .viewer, services: services, screenWallViewer: true)
        let host = DeskModel(mode: .host, services: services, screenWallViewer: true)
        services.register(viewer)
        services.register(host)
        viewer.applyAccountRelayConfiguration(snapshot)
        host.applyAccountRelayConfiguration(snapshot)
        let panel = WorkspacePanels()
        panel.open("relay")
        let cloudID = panel.relayState(viewer).nodes[0].id
        func step(_ action: RPC.RelayStep, _ id: String? = nil) throws {
            try panel.editRelay(.changeRelay(.init(action: action, id: id)), viewer)
        }
        do { try step(.toggle, cloudID); preconditionFailure("Changed a synchronized node") }
        catch let error as RPC.Failure { precondition(error.code == "stale") }
        try step(.add)
        try panel.editRelay(.setRelayAddress(.init(name: "Local", address: address)), viewer)
        try panel.editRelay(.storeRelay(.init(access: local.code)), viewer)
        try step(.save)
        let view = panel.relayState(viewer)
        precondition(view.nodes.count == 2 && !view.nodes[0].synced && view.nodes[1].synced)
        let id = view.nodes[0].id
        precondition(id != cloudID && id == panel.relayRowID(address, viewer))
        precondition(view.nodes[0].connect && !view.nodes[1].connect && view.nodes[1].issue != nil)
        precondition(host.registrationNodes.isEmpty && viewer.canDialRelay && !viewer.relayEnabled)
        let localRoute = try viewer.relayRoutes(deviceID: UUID(), strategy: .relay, preferred: nil)
        precondition(localRoute.count == 1 && localRoute[0].credentials.accessKey == local.data)
        precondition(localRoute[0].credentials.accountRelayID == nil && localRoute[0].credentials.leafPin == nil)
        let scoped = try viewer.relayCredentials(for: endpoint, requiring: scope)
        precondition(scoped?.accessKey == cloud.data && scoped?.leafPin != nil)
        let display = try JSONEncoder().encode(view)
        let visible = String(decoding: display, as: UTF8.self) + String(describing: defaults.dictionaryRepresentation())
        precondition(!visible.contains(local.code) && !visible.contains(node.accessKey))
        let backup = AccountRelayConfig(id: "rc_" + String(repeating: "B", count: 22), name: "Cloud backup",
            address: "tls://127.0.0.1:2", accessKey: node.accessKey, certSHA256: node.certSHA256)
        viewer.applyAccountRelayConfiguration(.init(rev: 5, phase: .loggedIn, server: snapshot.server,
            account: snapshot.account, device: snapshot.device, relayConfigs: [node, backup]))
        viewer.relayNodeChoice = backup.address
        let savedLocal = try viewer.relayRoutes(deviceID: UUID(), strategy: .relay, preferred: endpoint)
        precondition(savedLocal.count == 1 && savedLocal[0].credentials.accessKey == local.data)
        viewer.relayNodeChoice = address
        let savedCloud = try viewer.relayRoutes(deviceID: UUID(), strategy: .relay, preferred: endpoint, requiring: scope)
        precondition(savedCloud.count == 2 && savedCloud.allSatisfy { $0.credentials.accountRelayID != nil })
        viewer.relayNodeChoice = ""
        viewer.applyAccountRelayConfiguration(snapshot)
        print("PASS signed-in local and synced same-address credentials, pins, row IDs and viewer-only use")
        print("PASS saved routes do not inherit another source from the launcher or mix automatic retries")
        let routes = try viewer.relayRoutes(deviceID: UUID(), strategy: .automatic, preferred: endpoint)
        var pending = DeskModel.Target(address: "127.0.0.1", port: 5908, key: local,
            trafficEndpoint: try TrafficEndpoint(address: "127.0.0.1", port: 5908),
            relay: routes[0].info, relayAccessKey: local.data, relayRoutes: routes,
            relayRouteRevision: services.manualRelayRouteRevision)
        precondition(viewer.currentAlternateRelayCredentials(for: pending)?.accessKey == local.data)
        pending.relayAccessKey = cloud.data
        precondition(viewer.currentAlternateRelayCredentials(for: pending) == nil)
        pending.relayAccessKey = local.data

        try step(.measure)
        for _ in 0..<800 where viewer.relayProbing { try await Task.sleep(for: .milliseconds(10)) }
        let failed = panel.relayState(viewer).nodes[0]
        precondition(!viewer.relayProbing && failed.issue != nil && failed.version == nil)
        try step(.edit, id)
        try panel.editRelay(.setRelayAddress(.init(name: "Renamed", address: address)), viewer)
        try panel.editRelay(.storeRelay(.init(access: "")), viewer)
        try panel.editRelay(.relayRegistration(.init(enabled: true)), viewer)
        try step(.save)
        precondition(host.registrationNodes == [address] && host.relayNodeDisplayName(address) == "Renamed")
        await Task.yield()
        precondition(viewer.currentAlternateRelayCredentials(for: pending) == nil)
        pending.relayRouteRevision = services.manualRelayRouteRevision
        precondition(viewer.currentAlternateRelayCredentials(for: pending)?.accessKey == local.data)
        try step(.toggle, id)
        try step(.save)
        let restarted = DeskModel(mode: .viewer, services: services, screenWallViewer: true)
        precondition(restarted.manualRelayNodes == [address] && restarted.disabledManualRelayNodes == [address])
        precondition(!restarted.canDialRelay && host.registrationNodes.isEmpty && !viewer.canDialRelay)
        precondition((try? viewer.relayCredentials(for: endpoint)) == nil)
        precondition((try? viewer.relayRoutes(deviceID: UUID(), strategy: .relay, preferred: endpoint)) == nil)
        print("PASS loopback outage, editing, opt-in host registration selection and per-node disable across restart")

        try step(.toggle, id)
        try step(.save)
        let revision = services.manualRelayRouteRevision
        viewer.applyAccountRelayConfiguration(nil)
        precondition(services.manualRelayRouteRevision == revision)
        precondition((try? viewer.relayCredentials(for: endpoint, requiring: scope)) == nil)
        precondition((try? viewer.relayCredentials(for: endpoint))?.accessKey == local.data)
        viewer.applyAccountRelayConfiguration(snapshot)
        try step(.remove, id)
        try step(.save)
        precondition(viewer.manualRelayNodes.isEmpty && viewer.accountRelayNodes == [node])
        pending.relayRouteRevision = services.manualRelayRouteRevision
        precondition(viewer.currentAlternateRelayCredentials(for: pending) == nil)
        print("PASS pending UDP fallback rejects stale revisions, changed credentials and same-address source replacement")
        precondition((try? viewer.relayCredentials(for: endpoint, requiring: nil)) == nil)
        precondition((try? viewer.relayCredentials(for: endpoint))?.accountRelayID == scope)
        precondition((try? viewer.relayRoutes(deviceID: UUID(), strategy: .relay, preferred: endpoint)) == nil)
        let offline = DeskServices(account: AccountModel(bridge: OfflineAccount(), remembersConfiguration: false))
        let localViewer = DeskModel(mode: .viewer, services: offline, screenWallViewer: true)
        precondition(localViewer.relayNodes.isEmpty)
        precondition((try? localViewer.saveRelayNode(address: address, accessCode: "", certificate: nil)) == nil)
        _ = try localViewer.saveRelayNode(address: address, accessCode: local.code, certificate: nil)
        try localViewer.saveRelayConfiguration(enabled: false, nodes: [address], deviceID: viewer.relayDeviceID)
        precondition(localViewer.canDialRelay && localViewer.registrationNodes.isEmpty)
        print("PASS account revocation, manual deletion, no stale credential reuse and signed-out local configuration")
    }

    @MainActor static func main() async throws {
        guard Bundle.main.bundleIdentifier == "local.quietdesk.checks.domain",
              let root = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"] else {
            fatalError("Use the isolated domain check bundle")
        }
        _ = NSApplication.shared
        let account = AccountModel(bridge: OfflineAccount(), remembersConfiguration: false)
        let services = DeskServices(account: account)
        // Skip desktop capture, permission monitoring, automatic connections and host startup.
        let viewer = DeskModel(mode: .viewer, services: services, screenWallViewer: true)
        precondition(viewer.manualRelayNodes.isEmpty && viewer.relayDeviceID.isEmpty)
        let panels = WorkspacePanels()
        let code = "23456789ABCDEFGH"
        for entered in ["2345-6789-abcd efgh", code, CameraAssistance.codePrefix + code] {
            precondition(TemporaryAssistanceViewer.normalizedInvitation(entered) == code)
        }
        precondition(TemporaryAssistanceViewer.normalizedInvitation("2345-0000-IOAB-1234") == nil)
        let offlineAssist = TemporaryAssistanceViewer(account: account)
        let initial = offlineAssist.state(panels)
        precondition(!initial.available && !initial.invitation && initial.qr == nil && initial.current == nil)
        do {
            try offlineAssist.apply(.assistAction(.init(step: .create)), panels)
            preconditionFailure("Offline account created an invite")
        } catch let error as RPC.Failure { precondition(error.code == "stale") }
        print("PASS assistance code normalization and offline membership rejection")
        let normalized = try panels.enrollmentCode("abCD-EFgh")
        precondition(normalized == "ABCDEFGH")
        let initialLogin = panels.accountLogin(account)
        precondition(initialLogin.configured && initialLogin.url == OfficialAccount.origin)
        for raw in [#"{"kind":"setAccountServer","data":{"url":"https://example.invalid"}}"#,
                    #"{"kind":"accountAction","data":{"step":"clearServer"}}"#,
                    #"{"kind":"accountAction","data":{"step":"trust"}}"#] {
            precondition((try? JSONDecoder().decode(RPC.Operation.self, from: Data(raw.utf8))) == nil)
        }
        let invalidLink = "quietdesk://enroll?s=aHR0cHM6Ly9leGFtcGxlLmludmFsaWQ&t=" + String(repeating: "A", count: 43)
        do {
            try panels.changeLogin(.signInLink(.init(link: invalidLink)), account)
            preconditionFailure("Cross-origin login link")
        } catch let failure as RPC.Failure { precondition(failure.field == "link") }
        account.login(link: invalidLink)
        precondition(!account.active && account.actionError != nil)
        let device = AccountLocalDeviceState(uuid: UUID(), name: "Synthetic Mac")
        for invalid in [AccountServerState(url: "https://example.invalid"), .init(url: OfficialAccount.origin, pinned: true),
                        .init(url: OfficialAccount.origin, webURL: "https://example.invalid")] {
            let state = AccountStateSnapshot(rev: 1, phase: .loggedIn, server: invalid,
                account: .init(id: UUID(), username: "fixture", displayName: "Synthetic"), device: device)
            let stale = AccountModel(bridge: AccountProbe(state), remembersConfiguration: false, snapshot: state)
            precondition(stale.snapshot == nil)
            await stale.refresh()
            precondition(stale.snapshot == nil && stale.transportError != nil && !stale.isLoggedIn)
        }
        let official = AccountServerState(url: OfficialAccount.origin, reachable: true,
                                          registration: "open", webURL: OfficialAccount.origin)
        let probe = AccountProbe(.init(rev: 2, phase: .loggedOut, server: official, device: device))
        var pages = [String]()
        let login = AccountModel(bridge: probe, remembersConfiguration: false, openAccountURL: {
            pages.append($0.absoluteString)
            return true
        })
        try panels.changeLogin(.accountAction(.init(step: .probe)), login)
        for _ in 0..<100 where login.busy { try await Task.sleep(for: .milliseconds(10)) }
        let sent = await probe.observedProbe
        precondition(sent && !login.busy && login.snapshot?.server == official)
        try panels.changeLogin(.accountAction(.init(step: .register)), login)
        try panels.changeLogin(.accountAction(.init(step: .forgot)), login)
        precondition(pages == [OfficialAccount.origin + "/register", OfficialAccount.origin + "/forgot"])
        login.stop()
        do { try panels.checkCredentials(.init(username: "preview", password: "", totp: "")); preconditionFailure("Missing password") }
        catch let error as RPC.Failure { precondition(error.field == "password") }
        let signIn = try JSONEncoder().encode(panels.accountLogin(account))
        let signInJSON = String(decoding: signIn, as: UTF8.self)
        precondition(!signInJSON.contains("password") && !signInJSON.contains("totp"))
        print("PASS account login scope, enrollment code and server verification without credential writes")
        let fixture = URL(fileURLWithPath: root).appendingPathComponent(UUID().uuidString)
        let profile = fixture.appendingPathComponent("synthetic-profile")
        let files = FileManager.default
        try files.createDirectory(at: profile.appendingPathComponent("Account"), withIntermediateDirectories: true)
        let saved = Data("isolated sample data".utf8)
        try saved.write(to: profile.appendingPathComponent("Account/kernel.state.previous-origin-test"))
        try saved.write(to: profile.appendingPathComponent("Account/kernel.state"))
        try saved.write(to: profile.appendingPathComponent("synthetic-storage"))
        try LoginWindowHost.retireProfile(at: profile)
        let archives = try files.contentsOfDirectory(at: fixture, includingPropertiesForKeys: nil)
        precondition(archives.count == 1 && !files.fileExists(atPath: profile.path))
        let archive = archives[0]
        precondition(!files.fileExists(atPath: archive.appendingPathComponent("Account/kernel.state").path))
        precondition(files.contents(atPath: archive.appendingPathComponent("Account/kernel.state.previous-origin-test").path) == saved)
        precondition(files.contents(atPath: archive.appendingPathComponent("synthetic-storage").path) == saved)
        try files.createDirectory(at: profile.appendingPathComponent("Account"), withIntermediateDirectories: true)
        try saved.write(to: profile.appendingPathComponent("Account/kernel.state.corrupt-test"))
        try LoginWindowHost.retireProfile(at: profile)
        let retired = try files.contentsOfDirectory(at: fixture, includingPropertiesForKeys: nil)
        precondition(retired.count == 2 && !files.fileExists(atPath: profile.path))
        precondition(retired.contains {
            files.contents(atPath: $0.appendingPathComponent("Account/kernel.state.corrupt-test").path) == saved
        })
        print("PASS synthetic login-window profile preserves isolated files with or without active sign-in")
        panels.open("benchmark")
        let target = ConnectionRecord(address: "192.0.2.12", port: 5908, name: "Synthetic plan")
        panels.benchmark = RouteQualityBenchmarkRunner(model: viewer, record: target)
        let plan = panels.benchmarkState(viewer, [target])
        precondition(!plan.running && plan.kind == .session && plan.routes.count == 2 && plan.duration == 30)
        func configure(_ action: RPC.BenchmarkRequest) throws {
            try panels.changeBenchmark(.benchmarkAction(action), viewer) { _, _ in preconditionFailure("Unexpected connection") }
        }
        try configure(.init(step: .duration, value: 15))
        let routeID = plan.routes[0].id
        try configure(.init(step: .select, id: routeID, selected: false))
        try configure(.init(step: .select, id: routeID, selected: false))
        let selected = panels.benchmarkState(viewer, [target])
        precondition(selected.duration == 15 && selected.routes.filter(\.selected).count == 1)
        for invalid in [RPC.BenchmarkRequest(step: .duration, value: 1), .init(step: .start), .init(step: .deleteRun, id: "stale")] {
            do {
                try configure(invalid)
                preconditionFailure("Invalid plan was accepted")
            } catch is RPC.Failure {}
        }
        panels.dismiss()
        precondition(panels.benchmark == nil)
        print("PASS scoped benchmark plan, idempotent selection and stale target without opening any peer")
        var mapping = RPC.MappingForm(device: "local", name: "", local: "1234", host: "127.0.0.1", port: "", session: true, editing: false)
        let rule = try panels.makeMappingRule(mapping, id: UUID(), record: UUID(), host: nil)
        precondition(rule.localPort == 1234 && rule.target.port == 1234 && rule.scope == .session && rule.routeMode == .automatic)
        for (key, value) in [("local", "0"), ("port", "65536"), ("host", "198.51.100.1"), ("name", "a\nb")] {
            var bad = mapping
            switch key {
            case "local": bad.local = value
            case "port": bad.port = value
            case "host": bad.host = value
            default: bad.name = value
            }
            do {
                _ = try panels.makeMappingRule(bad, id: UUID(), record: UUID(), host: nil)
                preconditionFailure("Invalid mapping")
            } catch let failure as RPC.Failure { precondition(failure.field == key) }
        }
        mapping.route = UUID().uuidString
        let pinned = try panels.makeMappingRule(mapping, id: UUID(), record: UUID(), host: nil)
        precondition(pinned.routeMode == .pinned)
        print("PASS mapping scope, route and target validation without activating ports")
        let proxyState = panels.proxyState()
        precondition(proxyState.profiles.map(\.profile.scope) == [.account, .relay, .direct])
        let sample = RPC.ProxyProfile(scope: .account, enabled: true, kind: .socks5, host: "localhost", port: "8888", authentication: true)
        let proxyInput = RPC.ProxyWrite(profile: sample, username: "test", password: "fixture")
        let draft = try panels.validatedProxy(proxyInput)
        precondition(draft.authentication && draft.kind == .socks5 && draft.username == "test")
        do {
            _ = try panels.validatedProxy(.init(profile: sample, username: ":", password: "fixture"))
            preconditionFailure("Accepted invalid username")
        } catch let failure as RPC.Failure {
            precondition(failure.field == "account-username")
        }
        let projection = try JSONEncoder().encode(panels.proxyState())
        precondition(!String(decoding: projection, as: UTF8.self).contains("password"))
        print("PASS proxy field validation and projection without reading saved credentials")
        panels.open("relay")
        let list = panels.relayState(viewer)
        precondition(list.nodes.isEmpty && !list.canMeasure && list.editable && list.localId != nil)
        let originalScope = panels.token
        func rejected(_ operation: RPC.Operation, field: String? = nil) throws {
            do {
                try panels.editRelay(operation, viewer)
                preconditionFailure("Invalid operation was accepted")
            } catch let failure as RPC.Failure {
                precondition(failure.field == field)
            }
        }
        try rejected(.changeRelay(.init(action: .measure)))
        try rejected(.changeRelay(.init(action: .edit, id: "missing")))
        try panels.editRelay(.relayRegistration(.init(enabled: true)), viewer)
        try rejected(.changeRelay(.init(action: .save)), field: "nodes")
        try panels.editRelay(.changeRelay(.init(action: .add)), viewer)
        let editor = panels.relayState(viewer)
        precondition(originalScope != panels.token && editor.editor?.adding == true)
        try rejected(.relayRegistration(.init(enabled: false)))
        try rejected(.setRelayAddress(.init(name: "", address: "https://invalid")), field: "address")
        try panels.editRelay(.setRelayAddress(.init(name: "Synthetic", address: "tls://relay.invalid:443")), viewer)
        let trust = panels.relayState(viewer)
        precondition(trust.editor?.endpoint == "tls://relay.invalid:443" && trust.editor?.candidate == nil)
        try rejected(.changeRelay(.init(action: .acceptCertificate, id: "untrusted")))
        try rejected(.storeRelay(.init(access: "wrong")), field: "access")
        let data = try JSONEncoder().encode(trust)
        precondition(!String(decoding: data, as: UTF8.self).contains("wrong"))
        try data.write(to: URL(fileURLWithPath: root).appendingPathComponent("relay.json"))
        try panels.editRelay(.changeRelay(.init(action: .returnToAddress)), viewer)
        precondition(panels.relayState(viewer).editor?.address == "tls://relay.invalid:443")
        try panels.editRelay(.changeRelay(.init(action: .cancelEdit)), viewer)
        let restored = panels.relayState(viewer)
        precondition(restored.enabled && restored.changed && restored.editor == nil)
        panels.dismiss()
        precondition(panels.relay == nil && panels.page == nil && !viewer.relayEnabled && viewer.manualRelayNodes.isEmpty)
        print("PASS typed relay stages, TLS binding, field errors, stale actions, cancellation and redaction")
        precondition(!NSApp.windows.contains { $0.isVisible })
        print("PASS Swift relays render as data without a native window (isolated offline model)")
        try await checkPrivateRelays(root: root)

        let placeholder = "one-time-test-value"
        let example = "printf 'x' '\(placeholder)' | quietdesk-relay enroll --token-stdin"
        let deploy = WorkspaceDeployment(node: "relay", command: example, docker: example, systemd: example, expiresAt: 1)
        let redacted = try JSONEncoder().encode(deploy.preview())
        precondition(!String(decoding: redacted, as: UTF8.self).contains(placeholder))
        panels.open("lines")
        let offline = panels.trafficState(account)
        precondition(!offline.connected && offline.options.isEmpty && offline.hub == nil)
        panels.traffic.deployment = deploy
        panels.hideCodes()
        precondition(panels.traffic.deployment == nil)
        panels.dismiss()
        print("PASS traffic offline, deployment secrets redacted and removed on blur")

        var browser = FileTransferBrowserState()
        let rows = (0..<10_000).map { FileBrowserEntry(name: "file-\($0)", path: "/hidden/\($0)", kind: .file, typeLabel: "File") }
        let listing = FileDirectoryListing(path: "/hidden", displayName: "test", parentPath: nil,
                                           isVirtualRoot: false, entries: rows, truncated: false)
        browser.listing = listing
        let query = RPC.FileRead(side: .local, directory: browser.generation, offset: 9728)
        let last = try browser.block(query)
        let bytes = try JSONEncoder().encode(last)
        precondition(last.rows.count == 272 && last.rows.last?.name == "file-9999" && !String(decoding: bytes, as: UTF8.self).contains("/hidden"))
        let all = try browser.selectedPaths(String(repeating: "f", count: 2500), directory: browser.generation)
        precondition(all.count == rows.count && all.contains("/hidden/9999"))
        browser.listing = listing
        precondition((try? browser.block(query)) == nil)
        precondition((try? browser.selectedPaths(String(repeating: "f", count: 2500), directory: query.directory)) == nil)
        precondition((try? browser.selectedPaths(String(repeating: "0", count: 2500), directory: browser.generation)) == nil)
        print("PASS bounded 10000-row reads, scoped selection and stale/empty rejection")

        var transfer = FileTransferTaskItem(direction: .upload, name: "movie", isDirectory: false,
                                            sourcePath: "/private/movie", destinationDirectory: "/incoming",
                                            destinationPath: "/incoming/movie", totalBytes: 9_007_199_254_740_993)
        transfer.state = .transferring
        transfer.transferredBytes = 4096
        let job = panels.fileTask(transfer)
        precondition(job.steps == [.pause, .cancel] && job.source == nil && job.total == "9007199254740993")
        transfer.state = .interrupted
        let review = panels.fileTask(transfer)
        precondition(review.steps == [.recover, .cancel] && review.source == "/private/movie" && review.destination == "/incoming")
        print("PASS file actions reflect current task state and scopes")
        let recorder = ConnectionDiagnosticRecorder(startedAt: Date(timeIntervalSince1970: 0), now: 0,
                                                    route: .init(control: .direct, media: .directUDP))
        for i in 1...40 {
            let now = Double(i)
            if i == 22 { recorder.changeRoute(.init(control: .direct, media: .directTCP), at: now - 1) }
            recorder.recordTraffic(bytes: 23_500, frames: 50 + i % 10, seconds: 1, at: now)
            recorder.recordRoundTrip(milliseconds: Double(10 + i % 4), at: now - 0.5)
            recorder.recordUDPRoundTrip(milliseconds: 6, at: now - 0.5)
            recorder.recordLoss(settled: 100, lost: i % 2, at: now - 0.5)
        }
        let report = recorder.finish(remoteName: "Synthetic", reason: "Offline test", at: 40)
        panels.open("history")
        panels.reportID = report.id
        services.connectionReportHistory.update(reports: [report], error: nil)
        let history = panels.diagnostics(viewer)
        let samples = history.detail?.timeline
        precondition(samples?.count == 40 && samples?.first?.loss == 1 && samples?.last?.loss == nil)
        precondition(samples?.first?.udp == 6 && samples?.last?.udp == nil && samples?.last?.fps == 50)
        precondition(history.detail?.id == report.id.uuidString && history.detail?.segments.count == report.routes.count)
        do {
            try panels.changeDiagnostics(.diagnostic(.init(step: .exportJson, id: "stale")), viewer)
            preconditionFailure("Exported a stale report")
        } catch let failure as RPC.Failure { precondition(failure.code == "stale") }
        try JSONEncoder().encode(history).write(to: URL(fileURLWithPath: root).appendingPathComponent("report.json"))
        try panels.changeDiagnostics(.diagnostic(.init(step: .list)), viewer)
        let index = panels.diagnostics(viewer)
        precondition(index.reports.map(\.id) == [report.id.uuidString] && index.detail == nil)
        try panels.changeDiagnostics(.diagnostic(.init(step: .preview)), viewer)
        let preview = panels.diagnostics(viewer)
        let json = preview.preview
        precondition(json != nil && json?.contains("Synthetic") == false && json.map { Data($0.utf8) } == panels.anonymousReport)
        panels.dismiss()
        precondition(panels.reportID == nil && panels.anonymousReport == nil)
        print("PASS report timeline, UDP to TCP, missing values and isolated anonymous snapshot")
    }
}
