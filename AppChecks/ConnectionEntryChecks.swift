import Foundation
import Security
import QuietDeskCore
@testable import QuietDesk

private struct EntryCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private struct HandoffBridge: AccountKernelBridge {
    let viewer: UUID
    func request(_ json: Data) async throws -> Data {
        guard let body = try JSONSerialization.jsonObject(with: json) as? [String: Any],
              let id = body["id"], body["op"] as? String == "session.handoff",
              let params = body["params"] as? [String: String], params["session"] == "live",
              params["uuid"] == viewer.uuidString.lowercased() else { throw CancellationError() }
        return try JSONSerialization.data(withJSONObject: ["id": id, "result": ["ok": true, "node": "rb"] as [String: Any]])
    }
}

@main
private struct ConnectionEntryChecks {
    @MainActor static func main() throws {
        if CommandLine.arguments.dropFirst().elementsEqual(["--workspace"]) {
            try FileHandle.standardOutput.write(contentsOf: Data("{\"event\":\"ready\"}\n".utf8))
            _ = readLine()
            return
        }
        var passed = 0, failed = 0
        func require(_ value: @autoclosure () -> Bool, _ message: String) throws {
            guard value() else { throw EntryCheckFailure(message) }
        }
        func run(_ name: String, _ body: () throws -> Void) {
            do { try body(); passed += 1; print("PASS \(name)") }
            catch { failed += 1; print("FAIL \(name): \(error)") }
        }
        print("Connection entry checks use synthetic records and pure presentation only; no app model, network, credentials, system clipboard or defaults access.")
        run("The workspace waits for startup sheets and does not undo minimized login") {
            var launch = DesktopWorkspace.InitialWindow()
            try require(!launch.present(ready: false, visible: true, minimized: false, blocked: false), "Opened before ready")
            try require(!launch.present(ready: true, visible: true, minimized: false, blocked: true), "Hid a pending native prompt")
            try require(launch.present(ready: true, visible: true, minimized: false, blocked: false), "Did not retry after prompt")
            try require(!launch.present(ready: true, visible: true, minimized: false, blocked: false), "Steals focus on subsequent activation")
            var login = DesktopWorkspace.InitialWindow()
            try require(!login.present(ready: true, visible: true, minimized: true, blocked: false) && !login.pending, "Foregrounded a login launch")
        }
        run("First-launch signing guidance is optional, per certificate and suppressed in the background") {
            let pin = SigningCertificate.fingerprint
            let check = SigningCertificateGuide.shouldCheck
            try require(check(true, false, false, nil), "First foreground run missed")
            try require(!check(true, true, false, nil), "Background login or update interrupted")
            try require(!check(true, false, true, nil), "Guide repeated in the same launch")
            try require(!check(true, false, false, pin), "Skip was ignored")
            try require(check(true, false, false, "previous"), "A different certificate inherited the decision")
            try require(check(false, true, true, pin), "Manual reopening disabled")
            try require(SigningCertificate.inspect().status == .notApplicable, "Non-production process may edit trust")
            for status in [SigningCertificate.Status.notApplicable, .unavailable, .denied, .trusted, .needsReview] {
                try require(SigningCertificateGuide.shouldPresent(status, automatic: true) == (status == .needsReview),
                            "Unexpected automatic trust prompt")
                try require(SigningCertificateGuide.shouldPresent(status, automatic: false), "Manual status missing")
                try require(SigningCertificate.Inspection(status).makePanelTrust() == nil, "Opened without a certificate")
            }
        }
        run("Only an untrusted anchor permits a signing certificate review") {
            for error in [errSecNotTrusted, errSecCreateChainFailed] {
                try require(SigningCertificate.failure(.recoverableTrustFailure, errorCode: Int(error)) == .needsReview,
                            "Missing review for a valid self-signed certificate")
            }
            for error in [errSecCertificateExpired, errSecCertificateNotValidYet, errSecCertificateRevoked, errSecParam] {
                try require(SigningCertificate.failure(.recoverableTrustFailure, errorCode: Int(error)) == .unavailable,
                            "Unexpected trust action for an invalid certificate")
            }
            try require(SigningCertificate.failure(.deny, errorCode: Int(errSecNotTrusted)) == .denied, "Explicit denial ignored")
            try require(SigningCertificate.failure(.fatalTrustFailure, errorCode: Int(errSecNotTrusted)) == .unavailable, "Fatal error ignored")
            try require(SigningCertificate.failure(.recoverableTrustFailure, errorCode: nil) == .unavailable, "Missing error ignored")
        }
        run("ID handoff is bound to the controller, credential, session and selected relay") {
            let device = UUID()
            let data = try JSONSerialization.data(withJSONObject: ["uuid": device.uuidString, "name": "Desktop",
                "nid": 123456789, "platform": "macos", "account": "", "sameAccount": false] as [String: Any])
            let peer = try JSONDecoder().decode(AccountExchangeDecision.Peer.self, from: data)
            let credential = UUID()
            let active = AccountHostSession(credentialID: credential, peer: peer, route: .relay, startedAt: Date(), session: "live")
            let handoffs = IDRelayHandoffs()
            let bridge = HandoffBridge(viewer: device)
            var done = false, passed = false, retired = 0
            handoffs.hold(active, through: bridge) { retired += 1 }
            Task { @MainActor in
                defer { done = true }
                func allowed(_ uuid: UUID, _ session: String, _ node: String) async -> Bool {
                    (try? await handoffs.resume(credential: credential, peer: uuid, session: session, node: node)) != nil
                }
                guard !(await allowed(UUID(), "live", "rb")), !(await allowed(device, "other", "rb")),
                      !(await allowed(device, "live", "ra")), await allowed(device, "live", "rb"),
                      !(await allowed(device, "live", "rb")), retired == 0 else { return }
                handoffs.hold(active, through: bridge) { retired += 1 }
                handoffs.invalidate { _ in false }
                passed = !(await allowed(device, "live", "rb")) && retired == 1
            }
            let deadline = Date().addingTimeInterval(3)
            while !done && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            try require(done && passed, "ID switch replay, cancellation or binding failure")
        }
        run("Clipboard relay review follows the billed control route and exact threshold") {
            let hub = ClipboardCharge.Snapshot(preferences: .init(threshold: "500"), available: "1000",
                                               platformDaily: "1024", platformRemaining: "200")
            let direct = SessionLinkSummary(path: .owned, rtt: nil)
            let relay = SessionLinkSummary(path: .mutual, punched: true, rtt: nil)
            try require(ClipboardCharge(link: direct, bytes: .max, inventory: nil, snapshot: hub) == nil, "Billed an owned node")
            try require(ClipboardCharge(link: relay, bytes: 500, inventory: nil, snapshot: hub)?.needsReview == false, "Equal to threshold")
            try require(ClipboardCharge(link: relay, bytes: 501, inventory: nil, snapshot: hub)?.needsReview == true, "UDP path lost billing")
            try require(ClipboardCharge(link: relay, bytes: .max, inventory: nil, snapshot: nil)?.needsReview == true, "Stale threshold")
            let offer = ClipboardFileOffer(id: UUID(), names: ["Test"], count: 1, bytes: 501, createdUptime: 100)
            try require(!SessionFileDecision.validate(offer, current: offer, accepting: true, now: 190), "Late confirmation")
            try require(SessionFileDecision.validate(offer, current: offer, accepting: false, now: 190), "Cannot cancel after expiry")
        }
        func sample(_ online: Bool, notice: Bool) -> WorkspaceSnapshot {
            .init(language: "zh", version: "test", build: 1, computer: "test", account: nil, signedIn: false,
                  devices: [.init(id: "one", name: "device", endpoint: "test", platform: nil, source: "account",
                                  online: online, favorite: false, connectable: online, files: online, keywords: [])],
                  sessions: [], sharing: .init(active: false, working: false, port: 5908, addresses: [], capture: false,
                                               control: false, viewers: []),
                  preferences: [], pages: [], busy: false, notice: notice ? .init(id: "1", source: "sharing", text: "test") : nil,
                  document: nil)
        }
        run("Workspace pushes changed rows and explicitly clears a dismissed notice") {
            var feed = WorkspaceFeed()
            let initial = sample(false, notice: true)
            try require(feed.baseline(initial).revision == 1 && feed.advance(initial) == nil, "Resent unchanged state")
            guard let delta = feed.advance(sample(true, notice: false)), delta.revision == 2,
                  let payload = try JSONSerialization.jsonObject(with: JSONEncoder().encode(delta)) as? [String: Any],
                  let changes = payload["changes"] as? [[String: Any]], changes.count == 2,
                  let rows = changes[0]["devices"] as? [String: Any], rows["order"] == nil,
                  let upserts = rows["upsert"] as? [[String: Any]], upserts.first?["online"] as? Bool == true,
                  changes[1]["notice"] != nil else { throw EntryCheckFailure("Wrong update shape") }
        }
        run("Workspace preserves spending prompt changes across file queue and wall tile updates") {
            let files = RPC.FileCenter(targets: [], sessions: [], approvals: [], history: [], historyCount: 0,
                                       historyOffset: 0, queue: .init(count: 0, offset: 0, tasks: []), actions: [], busy: false)
            let wall = RPC.WallState(limit: 1, edge: 320, fps: 1, focused: true, devices: [], tiles: [])
            for content in [RPC.Content.files(files), .wall(wall)] {
                var state = sample(true, notice: false)
                state.document = .init(scope: "test", content: content)
                var feed = WorkspaceFeed()
                _ = feed.baseline(state)
                var quote = RPC.SpendingPrompt(id: "test", platform: false, available: "200", daily: "0",
                                               remaining: "0", threshold: "100", estimate: "150", second: false)
                func expectDocument(_ prompt: RPC.SpendingPrompt?) throws {
                    state.document?.spending = prompt
                    guard let update = feed.advance(state), update.changes.count == 1,
                          case .document(let value)? = update.changes.first, value == state.document else {
                        throw EntryCheckFailure("Spending prompt lost in a partial update")
                    }
                }
                try expectDocument(quote)
                quote.second = true
                try expectDocument(quote)
                try expectDocument(nil)
            }
        }
        run("Typed shortcut operations preserve modifiers, clear explicitly and reject plain letters") {
            let json = #"{"kind":"command","scope":"C6848212-A8C7-403F-8340-A034C6F18688","operation":{"kind":"assignShortcut","data":{"id":"openFileTransfer","chord":{"key":17,"ctrl":true,"meta":true,"alt":false,"shift":false}}}}"#
            let input = try JSONDecoder().decode(WorkspaceRequest.Action.self, from: Data(json.utf8))
            guard input.valid, case .assignShortcut(let draft) = input.operation,
                  let key = draft.chord?.native else { throw EntryCheckFailure("Typed shortcut not decoded") }
            try require(draft.id == "openFileTransfer" && key.keyCode == 17 && key.modifiers == KeyboardShortcutCombo.controlMask | KeyboardShortcutCombo.commandMask, "Wrong key")
            try require(RPC.Chord(key) == draft.chord, "Lost modifiers")
            try require(RPC.Chord(key: 17, ctrl: false, alt: false, shift: false, meta: false).native == nil, "Letter captured")
            let clear = try JSONDecoder().decode(RPC.Operation.self, from: Data(#"{"kind":"assignShortcut","data":{"id":"openFileTransfer","chord":null}}"#.utf8))
            try require(clear == .assignShortcut(.init(id: "openFileTransfer")), "Clear was not explicit")
        }
        run("Device history is local, bounded and backwards compatible") {
            var record = ConnectionRecord(address: "test.local", port: 5908, name: "test", lastConnected: .distantPast)
            let old = try JSONEncoder().encode(record)
            try require(!String(decoding: old, as: UTF8.self).contains("previousConnections"), "Empty history changed old records")
            record = try JSONDecoder().decode(ConnectionRecord.self, from: old)
            for n in 1...20 { record.markConnected(Date(timeIntervalSince1970: Double(n))) }
            let copy = try JSONDecoder().decode(ConnectionRecord.self, from: JSONEncoder().encode(record))
            try require(copy.previousConnections.count == 7 && copy.previousConnections.first?.timeIntervalSince1970 == 19 &&
                        copy.previousConnections.last?.timeIntervalSince1970 == 13, "History did not preserve the last seven visits")
        }
        run("Host settings reject mismatched PINs and unsupported quality values without applying settings") {
            let ui = WorkspacePanels()
            let valid = RPC.AccessChange(key: "test", step: .save, pin: "012345", confirm: "012345")
            let pin = try ui.checkedPIN(valid)
            try require(pin == "012345", "Leading zero discarded")
            for value in ["12x456", "１２３４５６", "01234"] {
                var invalid = valid
                invalid.pin = value
                do { _ = try ui.checkedPIN(invalid); throw EntryCheckFailure("Accepted invalid PIN") }
                catch let e as RPC.Failure { try require(e.field == "pin", "Missing PIN field error") }
            }
            var mismatch = valid
            mismatch.confirm = "654321"
            do { _ = try ui.checkedPIN(mismatch); throw EntryCheckFailure("Accepted mismatched PINs") }
            catch let e as RPC.Failure { try require(e.field == "confirm", "Missing confirmation error") }
            let automatic = try ui.checkedQuality(.init(preset: "automatic"))
            try require(automatic == nil, "Automatic quality was not preserved")
            var quality = RPC.QualityPrefs(preset: "custom", edge: StreamSettings.longestEdges[0],
                                           fps: StreamSettings.frameRates[0], bitrate: StreamSettings.bitRates[0])
            let result = try ui.checkedQuality(quality)
            try require(result?.framesPerSecond == quality.fps, "Custom frame rate lost")
            quality.fps = 700
            do { _ = try ui.checkedQuality(quality); throw EntryCheckFailure("Accepted invalid frame rate") }
            catch let e as RPC.Failure { try require(e.field == "fps", "Missing FPS error") }
        }
        run("Moving saved devices accepts only distinct saved row IDs") {
            let source = "s:" + UUID().uuidString
            for (target, allowed) in [("s:" + UUID().uuidString, true), ("a:" + UUID().uuidString, false), (source, false), ("1", false)] {
                let data = try JSONSerialization.data(withJSONObject: ["kind": "moveSaved", "id": source, "target": target, "after": true])
                let action = try JSONDecoder().decode(WorkspaceRequest.Action.self, from: data)
                try require(action.valid == allowed, "Incorrect saved move validation")
            }
        }
        run("Live gesture frames stay separate from form commands") {
            var frames = WorkspaceFrameReader()
            let events = #"{"event":"gesture","gesture":{"kind":"draw","token":"session-a","x":50,"y":800,"start":true}}"#
            var received: WorkspaceRequest.Gesture?
            try frames.consume(Data((events + "\n").utf8)) { received = $0.gesture }
            try require(received?.x == 50 && received?.y == 800 && received?.start == true && received?.token == "session-a",
                        "Gesture frame was not attributed to its live session")
            for json in [#"{"event":"gesture"}"#, #"{"event":"ready","gesture":{"kind":"press","token":"x"}}"#,
                         #"{"event":"gesture","gesture":{"kind":"draw","x":-1,"y":0,"token":"x"}}"#] {
                var bad = WorkspaceFrameReader()
                do {
                    try bad.consume(Data((json + "\n").utf8)) { _ in }
                    throw EntryCheckFailure("Accepted a malformed live gesture")
                } catch let failure as EntryCheckFailure { throw failure } catch {}
            }
        }
        run("A short IPC request is delivered while its writer waits for a reply") {
            guard let executable = Bundle.main.executableURL else { throw EntryCheckFailure("Missing test executable") }
            var ready = false
            let pipe = try DesktopWorkspacePipe(executable: executable, receive: { ready = $0.event == .ready }, disconnected: {})
            defer { pipe.shutdown() }
            let deadline = Date().addingTimeInterval(5)
            while !ready && Date() < deadline { RunLoop.main.run(until: Date().addingTimeInterval(0.01)) }
            try require(ready, "A short frame stalled before EOF")
        }
        run("Desktop IPC handles split UTF-8 and coalesced lifecycle frames") {
            var reader = WorkspaceFrameReader()
            var requests: [WorkspaceRequest] = []
            let direct = #"{"id":14,"action":{"kind":"command","scope":"10101010-0000-4444-bbbb-123456789abc","operation":{"kind":"dial","data":{"kind":"address","target":"书桌.local","port":5908,"secret":"","viewOnly":true,"applicationOnly":false,"remember":true,"mode":"desktop","path":"direct"}}}}"#
            let bytes = Data((direct + "\n" + #"{"event":"focus"}"# + "\n").utf8)
            let split = bytes.firstIndex(of: 0xe4)! + 1
            try reader.consume(bytes.prefix(split)) { requests.append($0) }
            try require(requests.isEmpty, "A partial line was delivered")
            try reader.consume(bytes.suffix(from: split)) { requests.append($0) }
            guard case .dial(let dial) = requests.first?.action?.operation else { throw EntryCheckFailure("Lost typed dial action") }
            try require(requests.count == 2 && requests[0].id == 14 && requests[0].action?.valid == true &&
                        dial.target == "书桌.local" && requests[1].event == .focus, "Request routing changed")
        }
        run("Desktop IPC rejects mixed frames, invalid endpoints and unbounded input") {
            for invalid in [#"{"event":"quit","id":1,"action":{"kind":"refresh"}}"# + "\n",
                            #"{"id":1,"action":{"kind":"launch"}}"# + "\n", String(repeating: "x", count: 8193)] {
                var reader = WorkspaceFrameReader()
                var rejected = false
                do { try reader.consume(Data(invalid.utf8)) { _ in } } catch { rejected = true }
                try require(rejected, "Malformed desktop request accepted")
            }
            let invalid = #"{"id":1,"action":{"kind":"command","scope":"10101010-0000-4444-bbbb-123456789abc","operation":{"kind":"dial","data":{"kind":"address","target":"x","port":0,"secret":"","viewOnly":true,"applicationOnly":false,"remember":true,"mode":"desktop","path":"direct"}}}}"#
            let request = try JSONDecoder().decode(WorkspaceRequest.self, from: Data(invalid.utf8))
            try require(request.action?.valid == false, "Zero port was accepted")
        }
        run("Workspace accepts only scoped domain commands with declared actions") {
            let command = #"{"kind":"command","scope":"10101010-0000-4444-bbbb-123456789abc","operation":{"kind":"wallAction","data":{"step":"pause"}}}"#
            let decoder = JSONDecoder()
            let valid = try decoder.decode(WorkspaceRequest.Action.self, from: Data(command.utf8))
            try require(valid.valid, "Typed request rejected")
            let invalid = command.replacingOccurrences(of: "10101010-0000-4444-bbbb-123456789abc", with: "invalid")
            let expired = try decoder.decode(WorkspaceRequest.Action.self, from: Data(invalid.utf8))
            try require(!expired.valid, "Invalid scope accepted")
            for rejected in [command.replacingOccurrences(of: "pause", with: "approve"),
                             #"{"kind":"submit","token":"id","command":"save","values":{}}"#] {
                let value = try? decoder.decode(WorkspaceRequest.Action.self, from: Data(rejected.utf8))
                try require(value == nil, "Undeclared operation accepted")
            }
        }
        let date = Date(timeIntervalSince1970: 1_700_000_000)
        let records = (0..<8).map { index in
            ConnectionRecord(address: "mac-\(index).example.invalid", port: UInt16(5908 + index), name: "书桌 \(index)",
                             lastConnected: date.addingTimeInterval(Double(-index)), videoSettings: index == 3 ? .highest : nil)
        }
        let route = try RelayConnectionInfo(endpoint: RelayEndpoint(address: "tls://relay.example.invalid:7443"),
                                             deviceID: UUID(uuidString: "AAAA1111-2222-3333-4444-555566667777")!, strategy: .automatic)
        let relayed = ConnectionRecord(address: "192.0.2.10", port: 5908, name: "工作 Mac", lastConnected: date, relay: route)
        let code = String(repeating: "A", count: 64)
        func field(relay: Bool = false, strategy: RelayConnectionStrategy = .direct, address: String = "mac.example.invalid",
                   port: String = "5908", deviceID: String = "", code: String = String(repeating: "A", count: 64)) -> ConnectionEntryPresentation.Field? {
            ConnectionEntryPresentation.firstIncompleteField(relayEnabled: relay, strategy: strategy, address: address,
                                                               port: port, deviceID: deviceID, code: code)
        }

        run("The device header only claims control for a connected session and keeps reconnect distinct") {
            func status(connected: Bool = false, reconnecting: Bool = false, working: Bool = false, live: String? = nil) -> String {
                let session = ActiveRemoteSessionSummary(
                    id: UUID(), target: .init(recordID: records[0].id), title: records[0].name, endpointLabel: "",
                    statusLabel: "synthetic metrics", connected: connected, reconnecting: reconnecting, working: working
                )
                return ConnectionEntryPresentation.status(session: session, liveTitle: live)
            }
            try require(ConnectionEntryPresentation.status(session: nil, liveTitle: "控制中") == "未连接", "Missing session showed stale control")
            try require(status(working: true, live: "控制中") == "正在连接", "A pending session claimed control")
            try require(status(reconnecting: true, working: true) == "正在重连", "Reconnect lost priority")
            try require(status(connected: true, live: "仅观看") == "仅观看", "Viewer state was lost")
            try require(status(connected: true) == "已连接" && status() == "未连接", "A saved device invented an online state")
        }
        run("Canonical account addresses bypass legacy port, relay and pairing fields") {
            try require(field(relay: true, strategy: .relay, address: "QD:123-456-789", port: "", code: "") == nil,
                        "The account address required legacy fields")
            try require(field(address: "qd:123", port: "", code: "") == .address, "Malformed account address was accepted")
        }
        func matching(_ records: [ConnectionRecord], query: String, relayNodeNames: [String: String] = [:]) -> [ConnectionRecord] {
            let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
            return records.filter { record in
                term.isEmpty || ConnectionEntryPresentation.searchTerms(record, relayNodeNames: relayNodeNames)
                    .contains(where: { $0.localizedStandardContains(term) })
            }
        }
        run("Workspace search can reach all records and does not serialize embedded credentials") {
            try require(matching(records, query: "mac-7").map(\.id) == [records[7].id], "Search omitted later devices")
            let unsafe = ConnectionRecord(address: "scheme://user:secret@test.invalid", port: 5908, name: "Fixture")
            try require(matching([unsafe], query: "secret").isEmpty, "URL data reached workspace search")
        }
        run("Search is whitespace-tolerant, case-insensitive and supports names and ports") {
            try require(matching(records, query: "  MAC-5  ").map(\.id) == [records[5].id], "Address search failed")
            try require(matching(records, query: "书桌 4").map(\.id) == [records[4].id], "Name search failed")
            try require(matching(records, query: "5915").map(\.id) == [records[7].id], "Port search failed")
        }
        run("Empty and unmatched searches neither remove nor invent saved records") {
            try require(matching(records, query: " \n ") == records, "Whitespace filtered records")
            try require(matching(records, query: "not-saved").isEmpty, "No-match fabricated a record")
        }
        run("Relay records are searchable by full device identity, node host and node port") {
            for query in [route.deviceID.uuidString.lowercased(), "relay.example.invalid", "7443", "192.0.2.10"] {
                try require(matching([relayed], query: query) == [relayed], "Relay metadata search failed: \(query)")
            }
        }
        run("Filtering preserves duplicate endpoint records and their saved quality") {
            let duplicate = ConnectionRecord(address: records[3].address, port: records[3].port, name: "Other", lastConnected: date)
            let values = matching([records[3], duplicate], query: records[3].address)
            try require(values.map(\.id) == [records[3].id, duplicate.id] && values[0].videoSettings == .highest,
                        "Filtering coalesced identities or changed quality")
        }
        run("Endpoint labels bracket IPv6 and retain relay nodes as saved rather than actual-path claims") {
            let ipv6 = ConnectionRecord(address: "2001:db8::5", port: 5908, name: "IPv6")
            try require(ConnectionEntryPresentation.endpoint(ipv6) == "[2001:db8::5]:5908", "Ambiguous IPv6 endpoint")
            try require(ConnectionEntryPresentation.endpoint(relayed) == route.endpoint.address
                        && ConnectionEntryPresentation.route(relayed) == "自动（直连优先）", "Saved relay route mislabeled")
        }
        run("Relay aliases appear in endpoint labels and search only when supplied") {
            let names = [route.endpoint.address: "上海阿里云"]
            let direct = ConnectionRecord(address: "mac.example.invalid", port: 5908, name: "直连 Mac")
            var shared = direct
            shared.hostRelayNodeDigests = [RelayNodeNaming.endpointDigest(route.endpoint)]
            try require(ConnectionEntryPresentation.endpoint(relayed, relayNodeNames: names) == "上海阿里云（relay.example.invalid:7443）",
                        "Alias did not retain the node address")
            try require(matching([relayed, direct], query: "阿里云").isEmpty,
                        "Alias matched without a name mapping")
            try require(matching([relayed, shared], query: "阿里云", relayNodeNames: names) == [relayed, shared],
                        "Alias search missed the saved route or a shared node")
        }
        run("Unnamed saved records have a useful title without modifying the stored name") {
            let direct = ConnectionRecord(address: "example.invalid", port: 5908, name: "  ")
            let relay = ConnectionRecord(address: "", port: 5908, name: "", relay: route)
            try require(ConnectionEntryPresentation.title(direct) == direct.address && direct.name == "  ", "Name was changed")
            try require(ConnectionEntryPresentation.title(relay) == "已保存的 Mac", "Empty relay name had no title")
        }
        run("A saved custom name survives a reported name refresh and remains searchable") {
            var record = try JSONDecoder().decode(ConnectionRecord.self, from: JSONEncoder().encode(relayed))
            try require(record.customName == nil, "Legacy records unexpectedly acquired a custom name")
            record.customName = "办公室远控"
            record.name = "工作 Mac Studio"
            let restored = try JSONDecoder().decode(ConnectionRecord.self, from: JSONEncoder().encode(record))
            try require(restored == record && ConnectionEntryPresentation.title(restored) == "办公室远控",
                        "Persisting the custom name changed connection metadata or lost the visible title")
            try require(matching([restored], query: "办公室") == [restored]
                        && matching([restored], query: "Mac Studio") == [restored],
                        "The custom name hid the reported name from search")

            record.customName = " \n "
            let recovered = try JSONDecoder().decode(ConnectionRecord.self, from: JSONEncoder().encode(record))
            try require(recovered.customName == nil && ConnectionEntryPresentation.title(recovered) == record.name,
                        "A blank stored custom name hid the reported name")
        }
        run("Direct-entry focus identifies missing or invalid host before port and code") {
            for address in ["", "  ", "tls://example.invalid", "example.invalid/path"] {
                try require(field(address: address) == .address, "Invalid host did not focus address")
            }
            for port in ["0", "65536", "abc", " 5908"] {
                try require(field(port: port) == .port, "Invalid port did not focus port")
            }
        }
        run("Pairing-code focus reuses the actual decoder without loading or generating credentials") {
            try require(field(code: "") == .code && field(code: "bad") == .code, "Missing/malformed code not focused")
            try require(field(code: code) == nil && field(code: String(repeating: "a-", count: 64)) == nil, "Valid code was rejected")
        }
        run("Automatic mode requires a valid device ID but permits an absent direct hint and ignored port") {
            try require(field(relay: true, strategy: .automatic, deviceID: "bad") == .deviceID, "Device ID not focused")
            try require(field(relay: true, strategy: .automatic, address: "", port: "bad", deviceID: route.deviceID.uuidString) == nil,
                        "Automatic mode required an optional direct hint")
            try require(field(relay: true, strategy: .automatic, address: "example.invalid", port: "bad", deviceID: route.deviceID.uuidString) == .port,
                        "Present direct hint bypassed port guidance")
        }
        run("Relay-only focus ignores hidden direct fields while disabled relay preserves direct rules") {
            try require(field(relay: true, strategy: .relay, address: "bad/path", port: "bad", deviceID: route.deviceID.uuidString) == nil,
                        "Relay-only mode focused hidden direct fields")
            try require(field(relay: false, strategy: .relay, address: "") == .address, "Disabled relay bypassed direct requirements")
        }
        run("Host menu events cannot request retired native windows") {
            for event in ["settings", "files"] {
                let frame = Data("{\"event\":\"\(event)\"}".utf8)
                try require((try? JSONDecoder().decode(WorkspaceRequest.self, from: frame)) == nil, "Retired window event accepted")
            }
        }
        run("Saved quality labels reflect stored metadata without mutating records") {
            let studio = ConnectionRecord(address: "10.0.0.2", port: 5908, name: "家里 Mac Studio",
                                          videoSettings: .highest, chromaSubsampling: .yuv444)
            let laptop = ConnectionRecord(address: "10.0.0.3", port: 5908, name: "公司 MacBook Pro")
            try require(ConnectionEntryPresentation.savedQualityLabel(studio).contains("4:4:4"), "Missing 4:4:4 saved quality badge")
            try require(ConnectionEntryPresentation.savedQualityLabel(laptop) == "画质：自动适配上限", "Default quality label mismatch")
        }
        run("Saved records with Wake-on-LAN MAC or direct deviceID are searchable without mutating metadata") {
            let directID = UUID(uuidString: "CCCC1111-2222-3333-4444-555566667777")!
            let wol = try WakeOnLANConfiguration(macAddress: MACAddress(parsing: "A4:83:E7:44:55:66"))
            let desktop = ConnectionRecord(address: "10.0.0.9", port: 5908, name: "书房台式机",
                                           deviceID: directID, wakeOnLAN: wol)
            try require(matching([desktop, records[0]], query: "a4:83:e7").map(\.id) == [desktop.id],
                        "Wake-on-LAN MAC search failed")
            try require(matching([desktop, records[0]], query: "cccc1111").map(\.id) == [desktop.id],
                        "Direct deviceID search failed")
        }
        run("Omnibox validates invitations and binds pairing errors to the secret, not the host") {
            let invitation = try ConnectionInvitation(address: "2001:db8::42", port: 5959, key: PairingKey.generate())
            let desk = WorkspacePanels()
            var dial = RPC.Dial(kind: .invitation, target: invitation.text, port: 5908, secret: "", viewOnly: true,
                                applicationOnly: false, remember: false, mode: .desktop, path: .direct)
            let draft = try desk.connectionDraft(dial, relayEnabled: false)
            try require(draft.startViewOnly && draft.address == invitation.address && draft.port == "5959" &&
                        draft.code == invitation.code, "Invitation changed")
            dial.target = "quietdesk://bad"
            do { _ = try desk.connectionDraft(dial, relayEnabled: false); throw EntryCheckFailure("Accepted malformed URI") }
            catch let e as RPC.Failure { try require(e.field == "target", "Incorrect field for malformed URI") }
            dial.kind = .address
            dial.target = "desk.local"
            do { _ = try desk.connectionDraft(dial, relayEnabled: false); throw EntryCheckFailure("Missing pairing accepted") }
            catch let e as RPC.Failure { try require(e.field == "secret", "Incorrect field for missing secret") }
        }
        run("A pasted invitation fills address, port and code from either field, and other input stays as typed") {
            let key = try PairingKey.generate()
            let invitation = try ConnectionInvitation(address: "192.168.1.10", port: 6001, key: key)
            var draft = ConnectionEntryDraft()
            draft.address = "old.example"; draft.deviceID = "kept"; draft.recordID = records[0].id
            draft.startViewOnly = true
            guard let filled = ConnectionEntryPresentation.adopting("  " + invitation.text + "\n", into: draft, relayEnabled: false) else {
                throw EntryCheckFailure("A pasted invitation was not recognised")
            }
            try require(filled.address == "192.168.1.10" && filled.port == "6001" && filled.code == key.code
                        && filled.deviceID == "kept" && filled.recordID == records[0].id && filled.strategy == .direct
                        && filled.startViewOnly,
                        "The invitation did not fill address, port and code alone")
            try require(ConnectionEntryPresentation.firstIncompleteField(relayEnabled: false, strategy: filled.strategy, address: filled.address,
                                                                         port: filled.port, deviceID: filled.deviceID, code: filled.code) == nil,
                        "A filled draft still had an incomplete field")
            // A relay-only draft has no address field; automatic keeps the relay and gains the direct address.
            draft.strategy = .relay
            try require(ConnectionEntryPresentation.adopting(invitation.text, into: draft, relayEnabled: true)?.strategy == .direct,
                        "A relay-only draft kept hiding the pasted address")
            draft.strategy = .automatic
            try require(ConnectionEntryPresentation.adopting(invitation.text, into: draft, relayEnabled: true)?.strategy == .automatic,
                        "An automatic draft lost its relay")
            for text in ["192.168.1.10", key.code, "quietdesk://192.168.1.10:6001", "studio.local", ""] {
                try require(ConnectionEntryPresentation.adopting(text, into: draft, relayEnabled: false) == nil,
                            "Ordinary input was replaced: \(text.prefix(24))")
            }
        }
        print("\(passed) passed, \(failed) failed")
        if failed != 0 { exit(1) }
    }
}
