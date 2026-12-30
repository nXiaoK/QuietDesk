import AppKit
import CoreGraphics
import Foundation
import Network
import QuietDeskCore
@testable import QuietDesk

private struct CheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

private final class EventLog: @unchecked Sendable {
    private let lock = NSLock()
    private var events: [CGEventType] = []
    private var scrollStarts = 0
    func noteScrollStart() { lock.withLock { scrollStarts += 1 } }
    func scrollStartCount() -> Int { lock.withLock { scrollStarts } }
    private var text = [String]()
    func committed() -> [String] { lock.withLock { text } }
    private var lastWindow: (Int64, CGPoint, Int64)?
    func post(_ event: CGEvent) {
        lock.withLock {
            events.append(event.type)
            if event.type == .keyDown {
                var units = [UniChar](repeating: 0, count: 32), length = 0
                event.keyboardGetUnicodeString(maxStringLength: units.count, actualStringLength: &length, unicodeString: &units)
                if length > 0 { text.append(String(decoding: units.prefix(length), as: UTF16.self)) }
            }
            lastWindow = (Int64(NSEvent(cgEvent: event)?.windowNumber ?? 0),
                          event.location, event.getIntegerValueField(.scrollWheelEventPointDeltaAxis1))
        }
    }
    func target() -> (Int64, CGPoint, Int64)? { lock.withLock { lastWindow } }
    func snapshot() -> [CGEventType] { lock.withLock { events } }
}

@MainActor
private final class ApplicationSourceProbe: InputSourceAccess {
    let english = KeyboardSource(id: "abc", name: "ABC", isChinese: false, isASCII: true)
    let chinese = KeyboardSource(id: "pinyin", name: "拼音", isChinese: true, isASCII: false)
    var selections: [KeyboardSource] = []
    var afterSelect: (() -> Void)?

    func enabledSources() throws -> [KeyboardSource] { [english, chinese] }
    func currentSource() -> KeyboardSource? { selections.last ?? english }
    func select(_ source: KeyboardSource) throws { selections.append(source); afterSelect?() }
    func prepareContextRefresh() -> InputSourceContextRefresh? { nil }
}

@main
private struct HostSessionLifecycleChecks {
    @MainActor
    static func main() async throws {
        try require(Bundle.main.bundleIdentifier == "local.quietdesk.checks.host-session", "Isolated check bundle is missing")
        try checkInputAndIdentity()
        try checkApplicationScope()
        try await checkApplicationInputSource()
        try await checkInputCandidates()
        try checkApplicationText()
        try checkPasteFocus()
        try await checkDirectPaste()
        try checkUnattendedWindows()
        try await checkApplicationOnly()
        try await checkRapidStopAndRetry()
        try await checkDisplayWindowTeardown()
    }

    @MainActor
    private static func checkApplicationOnly() async throws {
        let suite = "local.quietdesk.checks.host-session.\(UUID().uuidString)"
        guard let defaults = UserDefaults(suiteName: suite) else { throw CheckFailure("Fixture unavailable") }
        defer { defaults.removePersistentDomain(forName: suite) }
        let policy = MacApplicationSharing(defaults: defaults)
        try require(!policy.forceApplicationOnly, "App sharing changed the desktop default")
        try require(try policy.requiresApplicationSelection(requested: false, personal: true, eligible: true,
            unattended: false, unlocked: false) == false, "Legacy connection changed")
        defaults.set(true, forKey: "remoteApplicationOnly")
        let enforced = MacApplicationSharing(defaults: defaults)
        for requested in [false, true] {
            for unlocked in [false, true] {
                for eligible in [false, true] {
                    for unattended in [false, true] {
                        let result = try? enforced.requiresApplicationSelection(requested: requested, personal: true,
                            eligible: eligible, unattended: unattended, unlocked: unlocked)
                        try require(result == (unlocked && eligible && unattended ? true : nil),
                                    "Required app selection was bypassed or an unavailable connection was accepted")
                    }
                }
            }
        }
        let verified = try policy.requiresApplicationSelection(requested: true, personal: true, eligible: true,
            unattended: true, unlocked: true)
        try require(verified, "A verified unattended viewer was asked to register a window")
        let org = try? enforced.requiresApplicationSelection(requested: true, personal: false, eligible: true,
            unattended: true, unlocked: true)
        try require(org == nil, "An unsupported session fell back to desktop")
        defaults.set("openWindows", forKey: "remoteApplicationSharingMode")
        let manual = MacApplicationSharing(defaults: defaults)
        try require(try manual.requiresApplicationSelection(requested: false, personal: true, eligible: true,
            unattended: false, unlocked: true), "Explicitly enabled apps not available to an approved viewer")

        let connection = NWConnection(host: "127.0.0.1", port: 5908, using: .tcp)
        let host = HostSession(peer: Peer(connection: connection), key: try .generate(), applicationOnly: true)
        host.updateControl(accessibilityGranted: true, locallyAllowed: true)
        host.syncInput(ready: true, approvalBlocksInput: false)
        let apps = host.applications
        try require(apps.needsSelection && apps.scoped && !host.inputGate.snapshot().canInject,
                    "The picker granted desktop input")
        let rect = CGRect(x: 0, y: 0, width: 800, height: 480)
        let layout = MacApplicationLayout(pid: 7, windowID: 42, display: rect, bounds: rect)
        let scope = MacApplicationInput(layout: layout, active: { true }, deliver: { _ in })
        let target = MacApplicationSources.Target(owner: .current, name: "Fixture", windowID: 42, title: "Chat", approval: nil)
        apps.active = .init(target: target, input: scope, displayID: 1, focused: true)
        for focused in [true, false, true] {
            apps.active?.focused = focused
            host.syncInput(ready: true, approvalBlocksInput: false)
            try require(host.inputGate.snapshot().canInject == focused, "Host input did not follow the selected window's focus")
        }
        apps.active = nil
        host.syncInput(ready: true, approvalBlocksInput: false)
        try require(apps.accepts(.select) && apps.accepts(.list) && !apps.accepts(.desktop),
                    "A restricted viewer can return to desktop")
        for kind: MessageKind in [.desktopActionRequest, .sessionUnlockRequest, .clipboard, .clipboardSettings,
                                  .sessionEffectsRequest, .audioControl, .cursorControl, .qualityProbeControl] {
            try require(!apps.acceptsControl(kind), "Unrelated control enabled on an app-only connection")
        }
        try require(apps.allowedCapabilities == [.applicationOnly, .remoteApplication, .sessionPermissions, .qualityPreset, .directPaste, .applicationCandidates, .applicationText],
                    "Unexpected application-only tools")
        var expired = false
        apps.waitForSelection(timeout: .milliseconds(10)) { expired = true }
        try await Task.sleep(for: .milliseconds(60))
        try require(expired, "An idle picker kept a seat forever")
        expired = false
        let cancelled = MacApplicationSources(applicationOnly: true)
        cancelled.waitForSelection(timeout: .milliseconds(5)) { expired = true }
        cancelled.end()
        try await Task.sleep(for: .milliseconds(30))
        try require(!expired && !cancelled.accepts(.desktop), "A cancelled picker could affect a later connection")
        print("PASS required app selection, no fallback or pre-selection input, restricted tools and cancellation")
    }

    @MainActor
    private static func checkUnattendedWindows() throws {
        typealias Scope = MacApplicationSharing.Scope
        for mode in [MacApplicationSharing.Mode.off, .registered, .openWindows] {
            let regular = Scope(mode: mode, unattended: false)
            let verified = Scope(mode: mode, unattended: true)
            try require(regular.available == (mode != .off) && regular.openWindows == (mode == .openWindows),
                        "An ordinary connection inherited an unattended grant")
            try require(verified.openWindows && verified.registered == (mode == .registered),
                        "Unattended access must cover open windows without adding launch rights")
        }
        let credentials = AccountCredentialTable()
        defer { credentials.removeAll(reason: "Fixture cleanup") }
        func grant(unattended: Bool, sameAccount: Bool = true, mode: String = "account") throws -> UUID {
            let input: [String: Any] = [
                "action": "approve", "scope": "full", "mode": mode, "exp": Int64(Date().timeIntervalSince1970) + 120,
                "expiresInMs": 120_000, "peer": ["uuid": UUID().uuidString, "nid": 210_000_000, "name": "Fixture",
                    "platform": "ios", "account": "Synthetic", "sameAccount": sameAccount] as [String: Any]
            ]
            let decision = try JSONDecoder().decode(AccountExchangeDecision.self, from: JSONSerialization.data(withJSONObject: input))
            guard let grant = try credentials.register(decision, startedAt: .now, unattended: unattended) else {
                throw DeskError.invalid("Could not create window fixture")
            }
            return grant.credential.id
        }
        let verified = try grant(unattended: true)
        let approved = try grant(unattended: false)
        let other = try grant(unattended: true, sameAccount: false)
        try require(credentials.permitsUnattendedWindows(verified) && !credentials.permitsUnattendedWindows(approved)
                    && !credentials.permitsUnattendedWindows(other),
                    "Window catalog access was not limited to this verified same-account grant")
        credentials.removeUnattended()
        try require(!credentials.permitsUnattendedWindows(verified) && credentials.isCurrent(approved),
                    "Revocation leaked a window grant or affected a manual connection")
        print("PASS unattended open windows, registered launch restriction, per-session identity and revocation")
    }

    @MainActor
    private static func checkApplicationText() throws {
        let doc = MacApplicationWindow(id: 19, pid: 11, bounds: .init(x: 0, y: 0, width: 600, height: 400), layer: 0)
        let layout = MacApplicationLayout.resolve(pid: doc.pid, windowID: doc.id, display: doc.bounds, windows: [doc])!
        let events = EventLog()
        let scope = MacApplicationInput(layout: layout, active: { true }, visible: { [doc] }, deliver: { events.post($0) })
        let gate = HostInputGate()
        let permissions = SessionPermissionGate(binding: .init(actorID: "viewer", targetID: "host"), permissions: [.view, .input])
        gate.update {
            $0.sessionReady = true
            $0.canInject = true
            $0.permissions = permissions
            $0.application = scope
            $0.injector = InputInjector(concurrentBounds: doc.bounds, isTrusted: { true }, postEvent: { events.post($0) },
                                        capsLockState: { false }, pointerLocation: { nil })
        }
        let ticket = gate.authorizeInput(applicationEpoch: scope.epoch)
        var text = RemoteInput(kind: .keyDown)
        text.applicationText = "选字完成"
        text.applicationEpoch = scope.epoch
        let packet = try Wire.json(.input, text)
        let read = try Wire.readJSON(RemoteInput.self, packet.payload)
        try read.validate()
        try require(read.applicationText == text.applicationText, "Ordered keyboard packet lost committed text")
        for value in ["", "a\n", String(repeating: "码", count: 21)] {
            var bad = read
            bad.applicationText = value
            try require((try? bad.validate()) == nil, "Invalid committed text")
        }
        var bad = read
        bad.applicationEpoch = nil
        try require((try? bad.validate()) == nil, "Desktop accepted IME commit")
        bad = read
        bad.kind = .drag
        try require((try? bad.validate()) == nil, "Pointer event accepted IME commit")
        bad = read
        bad.flags = CGEventFlags.maskCommand.rawValue
        try require((try? bad.validate()) == nil, "Commit accepted a keyboard shortcut")
        func send(_ input: RemoteInput, datagram: Bool = false) throws {
            _ = try gate.receiveImmediate(.init(input: input, fromDatagram: datagram, permission: ticket))
        }
        try send(read)
        gate.update { $0.allowsApplicationText = true }
        try send(read, datagram: true)
        text.applicationEpoch = UUID()
        try send(text)
        try require(events.snapshot().isEmpty, "Unnegotiated, datagram or stale IME commit reached the host")
        try send(read)
        try require(events.snapshot() == [.keyDown, .keyUp] && events.committed() == ["选字完成"],
                    "Scoped Unicode input was not delivered exactly once")
        permissions.replace(.view)
        try send(read)
        try require(events.snapshot().count == 2, "Revoked window received committed text")
        print("PASS single-window ordered Unicode commit, exact content, negotiated scope and permission withdrawal")
    }

    @MainActor
    private static func checkInputCandidates() async throws {
        typealias Candidates = MacApplicationCandidates
        let provider = Candidates.Provider(bundleID: "com.apple.inputmethod.SCIM", sourceID: "fixture")
        let executable = URL(fileURLWithPath: "/System/Library/Input Methods/SCIM.app/Contents/PlugIns/SCIM_Extension.appex/Contents/MacOS/SCIM_Extension")
        try require(provider.owns(bundle: provider.bundleID, executable: executable)
                    && !provider.owns(bundle: "unrelated", executable: executable)
                    && !provider.owns(bundle: provider.bundleID, executable: URL(fileURLWithPath: "/tmp/SCIM.app/Contents/MacOS/SCIM")),
                    "Candidate provider did not require both a matching input source and an input method path")
        let doc = MacApplicationWindow(id: 21, pid: 7, bounds: .init(x: 0, y: 100, width: 640, height: 360), layer: 0)
        let layout = MacApplicationLayout.resolve(pid: 7, windowID: doc.id, display: doc.bounds, windows: [doc])!
        let rect = CGRect(x: 24, y: 180, width: 300, height: 60)
        let panel = MacApplicationWindow(id: 22, pid: 8, bounds: rect, layer: 24)
        let sibling = MacApplicationWindow(id: 23, pid: 8, bounds: rect, layer: 25)
        let other = MacApplicationWindow(id: 24, pid: 9, bounds: rect, layer: 24)
        let normal = MacApplicationWindow(id: 25, pid: 8, bounds: rect, layer: 0)
        let far = MacApplicationWindow(id: 26, pid: 8, bounds: rect.offsetBy(dx: 1024, dy: 0), layer: 24)
        func candidate(_ windows: [MacApplicationWindow]) -> MacApplicationWindow? {
            Candidates.panel(in: windows, layout: layout, belongsToProvider: { $0 == panel.pid })
        }
        try require(candidate([doc, other, panel]) == panel && candidate([panel, sibling]) == nil
                    && candidate([doc, normal, other, far]) == nil, "Ambiguous, ordinary, distant or unrelated candidate panel")

        func jpeg(width: Int) throws -> Data {
            guard let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: width, pixelsHigh: 60, bitsPerSample: 8,
                                                samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                                                bytesPerRow: 0, bitsPerPixel: 0),
                  let bytes = bitmap.bitmapData else { throw CheckFailure("Missing synthetic surface") }
            memset(bytes, 128, bitmap.bytesPerRow * bitmap.pixelsHigh)
            guard let data = bitmap.representation(using: .jpeg, properties: [:]) else { throw CheckFailure("Missing panel JPEG") }
            return data
        }
        let epoch = UUID()
        let image = try jpeg(width: 300)
        let frame = Candidates.message(epoch: epoch, jpeg: image)
        let clear = Candidates.message(epoch: epoch, jpeg: nil)
        let wide = Candidates.message(epoch: epoch, jpeg: try jpeg(width: 1801))
        try require(frame.kind == .applicationCandidates && Candidates.decode(frame.payload, for: epoch)?.width == 300
                    && Candidates.decode(frame.payload, for: UUID()) == nil && Candidates.decode(wide.payload, for: epoch) == nil
                    && Candidates.decode(clear.payload, for: epoch) == nil
                    && Candidates.decode(clear.payload + Data(repeating: 0, count: 8), for: epoch) == nil
                    && Candidates.decode(frame.payload + Data(count: Candidates.maximumBytes), for: epoch) == nil,
                    "Candidate decoder accepted stale, oversized, invalid or cleared image")
        let input = MacApplicationInput(epoch: epoch, layout: layout, active: { true },
                                        visible: { [panel, doc] }, deliver: { _ in })
        var received = [Message](), granted = true, captured = 0, revokeDuringCapture = false
        let candidates = Candidates(currentProvider: { provider }, owns: { $0 == provider && $1 == panel.pid },
                                    screenshot: { window, source in
            guard window == panel, source == provider else { throw CheckFailure("Unexpected capture target") }
            captured += 1
            if revokeDuringCapture { granted = false }
            return image
        })
        defer { candidates.stop() }
        func key() {
            candidates.key(input, allowed: { granted }, send: { received.append($0) })
        }
        for _ in 0..<5 { key() }
        for _ in 0..<100 where received.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try require(received.count == 1 && received.first?.payload == frame.payload && captured == 1,
                    "Rapid scoped typing did not send one current candidate image")
        revokeDuringCapture = true
        key()
        for _ in 0..<100 where received.count < 2 { try await Task.sleep(for: .milliseconds(10)) }
        try require(captured == 2 && received.count == 2 && received.last?.payload == clear.payload,
                    "Revocation during capture leaked an image or left stale candidates")
        let legacy = AppleSessionExtensions(), host = AppleSessionExtensions()
        defer { legacy.end(); host.end() }
        host.registerOutbound(.applicationCandidates)
        for peer in [legacy, host] {
            peer.registerOutbound(.applicationOnly)
            peer.registerOutbound(.remoteApplication)
            peer.registerOutbound(.sessionPermissions)
        }
        host.beginHost(advertised: true, limitingTo: SessionCapabilities.applicationOnlySet)
        let offer = legacy.beginViewer(hostAdvertised: true)!
        _ = try host.receive(offer, reply: { _ in })
        try require(host.capabilities?.supportsApplicationOnly == true
                    && host.capabilities?.negotiated.contains(.applicationCandidates) == false,
                    "Older app-only client required or negotiated a candidate channel")
        print("PASS synthetic IME panel owner, geometry, burst, epoch, image limits, in-flight revocation and legacy negotiation")
    }

    @MainActor
    private static func checkPasteFocus() throws {
        let doc = MacApplicationWindow(id: 31, pid: 11, bounds: .init(x: 0, y: 0, width: 700, height: 500), layer: 0)
        let layout = MacApplicationLayout.resolve(pid: doc.pid, windowID: doc.id, display: doc.bounds, windows: [doc])!
        let closed = MacApplicationInput(layout: layout, active: { true }, visible: { [] }, deliver: { _ in })
        let selected = MacApplicationInput(layout: layout, active: { true }, visible: { [doc] }, deliver: { _ in })
        func focus(_ finder: Bool, _ application: MacApplicationInput?, _ windows: [MacApplicationWindow]) -> MacDirectPaste.Focus? {
            MacDirectPaste.focus(pid: doc.pid, finder: finder, application: application, windows: { windows })
        }
        try require(focus(true, nil, []) == .finderDesktop && focus(false, nil, []) == nil
                    && focus(true, nil, [doc]) == .window(doc.id) && focus(true, selected, []) == .window(doc.id)
                    && focus(true, closed, []) == nil && focus(true, closed, [doc]) == nil,
                    "Desktop paste requires Finder, full desktop and no ordinary focused document")
        print("PASS Finder desktop, document and closed scoped target stay distinct during file paste")
    }

    @MainActor
    private static func checkDirectPaste() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("window-paste-\(UUID())")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = NSPasteboard.withUniqueName(), target = NSPasteboard.withUniqueName()
        defer { source.releaseGlobally(); target.releaseGlobally() }
        let sender = SystemClipboardPasteboard(pasteboard: source)
        let receiver = SystemClipboardPasteboard(pasteboard: target)
        let url = root.appendingPathComponent("测试文档.bin")
        let content = Data(repeating: 17, count: 640_123)
        try content.write(to: url)
        let viewer = MacDirectPaste(host: false, storage: root, board: { sender })
        let host = MacDirectPaste(host: true, storage: root, board: { receiver })
        let incoming = AppleSessionExtensions(), outgoing = AppleSessionExtensions()
        defer { outgoing.end(); incoming.end() }
        var epoch: UUID?, available = true, rejectCommit = false
        var posts = [CGEventType](), errors = [String]()
        var lastCommit: Message?
        let record: (Message, AppleSessionExtensions) -> Void = { message, session in
            do {
                guard try session.receive(message, reply: { _ in }) else { throw CheckFailure("Paste frame not routed") }
            } catch { errors.append(String(describing: error)) }
        }
        host.register(in: incoming, destination: { token in
            guard token.epoch == epoch, available else { return nil }
            return .init(isCurrent: { token.epoch == epoch && available }, paste: {
                MacDirectPaste.postPaste(to: 987) { event, pid in
                    if pid != 987 || event.getIntegerValueField(.keyboardEventKeycode) != 9
                        || (event.type == .keyDown && !event.flags.contains(.maskCommand)) { errors.append("Wrong key or target") }
                    posts.append(event.type)
                }
            })
        }) { record($0, outgoing) }
        viewer.register(in: outgoing) { message in
            if let (_, action) = try? MacDirectPaste.Action.decode(message.payload, host: true), case .commit = action {
                lastCommit = message
                if rejectCommit { epoch = UUID() }
            }
            record(message, incoming)
        }
        try require(!viewer.paste(epoch: nil, allowed: { _ in true }), "Legacy session sent the new paste")
        for pair in [incoming, outgoing] {
            pair.registerOutbound(.remoteApplication)
            pair.registerOutbound(.sessionPermissions)
            pair.registerOutbound(.applicationOnly)
        }
        incoming.beginHost(advertised: true, limitingTo: SessionCapabilities.applicationOnlySet)
        let offer = outgoing.beginViewer(hostAdvertised: true)!
        _ = try incoming.receive(offer, reply: { record($0, outgoing) })
        try require(host.supported && viewer.supported, "Restricted paste was not negotiated")
        func settle() async throws {
            for _ in 0..<600 where viewer.busy || host.busy { try await Task.sleep(for: .milliseconds(10)) }
            try require(!viewer.busy && !host.busy && errors.isEmpty, "Paste failed or stalled: \(errors)")
        }
        for scope in [nil, UUID(), UUID()] as [UUID?] {
            epoch = scope
            source.clearContents()
            try require(source.writeObjects([url as NSURL]), "Failed to stage test file")
            posts = []
            try require(viewer.paste(epoch: scope, allowed: { $0 }), "File gesture not handled")
            try await settle()
            try require(posts == [.keyDown, .keyUp], "One paste did not produce exactly one Command-V")
            guard let delivered = receiver.fileURLs?.first else { throw CheckFailure("Missing file URLs") }
            try require(delivered != url && delivered.lastPathComponent == url.lastPathComponent
                        && (try Data(contentsOf: delivered)) == content, "Receiver did not have complete local files before paste")
            if let lastCommit { record(lastCommit, incoming) }
            try require(posts.count == 2, "Duplicate commit pasted again")
        }
        source.clearContents()
        source.setString("候选词与文字", forType: .string)
        posts = []
        try require(viewer.paste(epoch: epoch, allowed: { !$0 }), "Scoped text not handled")
        try await settle()
        try require(receiver.text == "候选词与文字" && posts.count == 2, "Scoped text missing")
        let change = receiver.changeCount
        posts = []
        rejectCommit = true
        _ = viewer.paste(epoch: epoch, allowed: { _ in true })
        try await settle()
        available = false
        _ = viewer.paste(epoch: epoch, allowed: { _ in true })
        try await settle()
        try require(posts.isEmpty && change == receiver.changeCount, "Stale or revoked paste changed the pasteboard")
        viewer.copiedRemotely()
        try require(!viewer.paste(epoch: epoch, allowed: { _ in true }), "Remote copy was replaced with old local data")
        let token = MacDirectPaste.Token(serial: 1, epoch: epoch, files: true)
        for kind in [MessageKind.input, .clipboardPull, .clipboardManifest, .clipboardReceipt] {
            let bad = MacDirectPaste.Action.transfer(Message(kind, Data([0]))).encode(token)
            try require((try? MacDirectPaste.Action.decode(bad.payload, host: true)) == nil, "Unexpected tunneled message")
        }
        print("PASS single Command-V, materialized multiple chunks, desktop and scoped epochs, focus loss and no readback")
    }

    @MainActor
    private static func checkApplicationInputSource() async throws {
        let window = MacApplicationWindow(id: 5, pid: 7, bounds: CGRect(x: 0, y: 0, width: 600, height: 400), layer: 0)
        let layout = MacApplicationLayout.resolve(pid: 7, windowID: window.id, display: window.bounds, windows: [window])!
        let host = HostSession(applicationOnly: true)
        let gate = host.inputGate
        let permissions = SessionPermissionGate(binding: .init(actorID: "viewer", targetID: "host"), permissions: [.view, .input])
        let events = EventLog()
        let scope = MacApplicationInput(layout: layout, active: { true }, visible: { [window] }, deliver: { events.post($0) })
        let target = MacApplicationSources.Target(owner: .current, name: "Fixture", windowID: window.id, title: "Doc", approval: nil)
        host.applications.active = .init(target: target, input: scope, displayID: 1, focused: true)
        let probe = ApplicationSourceProbe()
        let sources = InputSources(access: probe) { await Task.yield() }
        gate.update {
            $0.sessionReady = true
            $0.canInject = true
            $0.permissions = permissions
            $0.application = scope
            $0.injector = InputInjector(concurrentBounds: window.bounds, isTrusted: { true }, postEvent: { events.post($0) },
                                        inputSources: sources, capsLockState: { false }, pointerLocation: { nil })
        }
        let permission = gate.authorizeInput(applicationEpoch: scope.epoch)
        var input = RemoteInput(kind: .switchInputSource)
        func send(allowed: Bool = true) async throws -> InputFeedback? {
            try await host.switchInputSource(input, permission: permission, applicationAllowed: { allowed })
        }
        try require(try await send() == nil, "Desktop action leaked into a window")
        input.applicationEpoch = UUID()
        try require(try await send() == nil, "Stale window changed source")
        input.applicationEpoch = scope.epoch
        try require(try await send(allowed: false) == nil, "Revoked window grant changed source")
        host.applications.active?.focused = false
        try require(try await send() == nil, "Background window changed source")
        host.applications.active?.focused = true
        host.applications.awaitingBinding = true
        try require(try await send() == nil && probe.selections.isEmpty, "Unbound window changed source")
        host.applications.awaitingBinding = false
        var guarded = false
        probe.afterSelect = { guarded = gate.snapshot().switchingApplicationInputSource }
        try require(try await send()?.message.contains("拼音") == true, "Window could not select Pinyin")
        try require(guarded && !gate.snapshot().switchingApplicationInputSource, "Incorrect input focus guard lifetime")
        try require(try await send()?.message.contains("ABC") == true, "Window could not return to ABC")
        probe.afterSelect = { permissions.replace(.view) }
        try require(try await send() == nil, "Confirmed input switch after control was revoked")
        try require(try await send() == nil && probe.selections == [probe.chinese, probe.english, probe.chinese]
                    && !gate.snapshot().switchingApplicationInputSource && events.snapshot().isEmpty,
                    "A revoked grant selected another source or injected a global shortcut")
        var notified = [UUID]()
        gate.update { $0.onApplicationKey = { notified.append($0) } }
        permissions.replace([.view, .input])
        let grant = gate.authorizeInput(applicationEpoch: scope.epoch)
        var key = RemoteInput(kind: .keyDown)
        key.keyCode = 0
        func type() throws {
            _ = try gate.receiveImmediate(.init(input: key, fromDatagram: false, permission: grant))
        }
        try type()
        key.applicationEpoch = UUID()
        try type()
        key.applicationEpoch = scope.epoch
        key.flags = CGEventFlags.maskCommand.rawValue
        try type()
        key.flags = 0
        try type()
        key.kind = .keyUp
        try type()
        permissions.replace(.view)
        key.kind = .keyDown
        try type()
        for _ in 0..<100 where notified.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        try require(notified == [scope.epoch], "Only active scoped typing can request a candidate panel")
        print("PASS scoped input source selection, stale window, focus, pending binding and mid-switch revocation")
    }

    @MainActor
    private static func checkApplicationScope() throws {
        let screen = CGRect(x: -1800, y: -100, width: 1800, height: 1100)
        let a = MacApplicationWindow(id: 5, pid: 7, bounds: .init(x: -1700, y: 100, width: 600, height: 400), layer: 0)
        let b = MacApplicationWindow(id: 6, pid: 7, bounds: .init(x: -800, y: 350, width: 900, height: 450), layer: 0)
        let cover = MacApplicationWindow(id: 9, pid: 99, bounds: a.bounds, layer: 0)
        typealias AX = MacApplicationWindowAccess
        var restoration = AX.Restoration()
        try require(!restoration.settled(b.bounds, at: 0)
                    && !restoration.settled(b.bounds, at: 0.32)
                    && !restoration.settled(a.bounds, at: 0.4)
                    && !restoration.settled(nil, at: 0.5)
                    && !restoration.settled(a.bounds, at: 0.9)
                    && restoration.settled(a.bounds, at: 1.4),
                    "Do not capture intermediate or disappearing frames during restoration")
        let doc = AX.Identity(title: "Doc", bounds: a.bounds)
        let other = AX.Identity(title: "Other", bounds: a.bounds)
        let mini = AX.State(identity: doc, minimized: true, canUnminimize: true)
        let fixed = AX.State(identity: doc, minimized: true, canUnminimize: false)
        let open = AX.State(identity: doc, minimized: false, canUnminimize: false)
        let sibling = AX.State(identity: other, minimized: false, canUnminimize: false)
        try require(AX.restorationIndex(for: doc, candidates: [doc, other], windows: [sibling, mini], hidden: false) == 1
                    && AX.restorationIndex(for: doc, candidates: [doc], windows: [open], hidden: true) == 0,
                    "Restore target did not match the unique minimized or hidden window")
        try require(AX.restorationIndex(for: doc, candidates: [doc], windows: [open], hidden: false) == nil
                    && AX.restorationIndex(for: doc, candidates: [doc], windows: [fixed], hidden: true) == nil
                    && AX.restorationIndex(for: doc, candidates: [doc], windows: [mini, mini], hidden: false) == nil
                    && AX.restorationIndex(for: doc, candidates: [doc, doc], windows: [mini], hidden: false) == nil
                    && AX.restorationIndex(for: doc, candidates: [other], windows: [mini], hidden: false) == nil,
                    "Ambiguous, inaccessible or stale restore target")
        try require(AX.raiseIndex(bounds: a.bounds, title: "Doc", windows: [sibling, open]) == 1
                    && AX.raiseIndex(bounds: a.bounds, title: "Doc", windows: [open, open]) == nil,
                    "Raising overlapping documents must require a unique match")
        let group = MacApplicationLayout.resolve(pid: 7, windowID: nil, display: screen, windows: [a, b, cover])!
        let single = MacApplicationLayout.resolve(pid: 7, windowID: 5, display: screen, windows: [a, b])!
        var geometry = MacApplicationSources.CaptureGeometry()
        let border = MacApplicationLayout(pid: a.pid, windowID: a.id, display: screen, bounds: a.bounds.insetBy(dx: -1, dy: -1))
        try require(!geometry.ready(border, captureFrame: border.bounds)
                    && !geometry.ready(single, captureFrame: a.bounds)
                    && !geometry.ready(single, captureFrame: border.bounds)
                    && !geometry.ready(single, captureFrame: a.bounds)
                    && geometry.ready(single, captureFrame: a.bounds),
                    "An activating browser bound input to an animation frame or mismatched video")
        try require(!geometry.ready(nil, captureFrame: .zero)
                    && !geometry.ready(single, captureFrame: a.bounds)
                    && !geometry.ready(group, captureFrame: b.bounds)
                    && geometry.ready(group, captureFrame: a.bounds),
                    "A missing window or a switch to the application crop reused stale geometry")
        try require(group.crop == CGRect(x: 100, y: 200, width: 1700, height: 700), "Incorrect display-local union or clipping")
        try require(single.bounds == a.bounds && single.crop == nil, "Window scope accidentally bound to a display crop")
        try require(MacApplicationLayout.resolve(pid: 7, windowID: 5, display: screen, windows: [b, cover]) == nil,
                    "A sibling or foreign window replaced a closed target")
        var tap = RemoteInput(kind: .down)
        tap.x = 0.4; tap.y = 0.2
        try require(!group.permits(tap, windows: [a, b, cover]), "A blank area between windows accepted a click")
        try require(!single.permits(tap, windows: [cover, a, b]), "An obscured window accepted a click")
        try require(single.permits(tap, windows: [cover, a, b], hitTest: { _ in a.id }), "Click-through overlay blocked a verified window")
        try require(!single.permits(tap, windows: [a, cover], hitTest: { _ in cover.id }), "AppKit hit a foreign window")
        try require(!single.permits(tap, windows: [a], hitTest: { _ in nil }), "Missing hit fell back to a window rectangle")
        try require(!single.permits(.init(kind: .keyDown), windows: [b, a]), "A sibling received focused keyboard input")
        try require(single.permits(.init(kind: .switchInputSource), windows: [a])
                    && !single.permits(.init(kind: .switchInputSource), windows: [b, a]),
                    "Input source selection did not follow keyboard focus")
        let controls = MacApplicationWindow(id: 10, pid: 7, bounds: CGRect(x: -1694, y: 106, width: 66, height: 20), layer: 0)
        let outside = MacApplicationWindow(id: 11, pid: 7, bounds: CGRect(x: -450, y: 0, width: 66, height: 20), layer: 0)
        try require(single.keyboardWindow(in: [controls, a], confirmFocus: { $0 == [controls.bounds] }) == a
                    && single.keyboardWindow(in: [controls, a], confirmFocus: nil) == nil
                    && single.keyboardWindow(in: [controls, a], confirmFocus: { _ in false }) == nil
                    && single.keyboardWindow(in: [controls, b, a], confirmFocus: { _ in true }) == nil
                    && single.keyboardWindow(in: [outside, a], confirmFocus: { _ in true }) == nil,
                    "An overlay needs a real focused document, without skipping a sibling")
        let panel = MacApplicationWindow(id: 12, pid: 7, bounds: a.bounds.insetBy(dx: 60, dy: 48), layer: 0)
        let coincident = MacApplicationWindow(id: 13, pid: 7, bounds: a.bounds, layer: 0)
        let dialog = AX.State(identity: .init(title: "Dialog", bounds: panel.bounds), minimized: false, canUnminimize: false)
        let trafficLights = AX.State(identity: .init(title: "", bounds: controls.bounds), minimized: false, canUnminimize: false)
        for title in ["Chat A", "Chat B", "New tab - Browser", ""] {
            let focused = AX.State(identity: .init(title: title, bounds: a.bounds), minimized: false, canUnminimize: false)
            try require(single.keyboardWindow(in: [panel, controls, a], confirmFocus: { overlays in
                AX.focusIndex(bounds: a.bounds, overlays: overlays, windows: [focused]) == 0
            }) == a, "A title change or decoration invalidated the focused document")
            try require(single.keyboardWindow(in: [controls, a], confirmFocus: { overlays in
                AX.focusIndex(bounds: a.bounds, overlays: overlays, windows: [trafficLights, focused]) == 1
            }) == a, "Window capture exposed title-bar controls as a second AX window")
            try require(AX.focusIndex(bounds: a.bounds, overlays: [panel.bounds], windows: [focused, dialog]) == nil
                        && AX.focusIndex(bounds: a.bounds, overlays: [controls.bounds], windows: [focused, sibling]) == nil
                        && single.keyboardWindow(in: [controls, a, coincident], confirmFocus: { _ in true }) == nil,
                        "A sibling or a real dialog bypassed window isolation")
        }
        try require(!single.permits(tap, windows: [panel, a], hitTest: { _ in panel.id }),
                    "Keyboard focus allowed a pointer event through an overlay")
        try require(!single.permits(tap, windows: [controls, a], hitTest: { _ in controls.id }),
                    "A title-bar decoration received a click meant for the document")
        let menu = MacApplicationWindow(id: 14, pid: 7, bounds: panel.bounds, layer: 101)
        let foreignMenu = MacApplicationWindow(id: 15, pid: 9, bounds: panel.bounds, layer: 101)
        let hanging = MacApplicationWindow(id: 16, pid: 7, bounds: a.bounds.offsetBy(dx: 40, dy: a.bounds.height - 30), layer: 0)
        let suggestions = AX.State(identity: .init(title: "", bounds: panel.bounds), minimized: false, canUnminimize: false,
                                   auxiliary: true)
        let document = AX.State(identity: .init(title: "", bounds: a.bounds), minimized: false, canUnminimize: false)
        func destination(_ windows: [MacApplicationWindow], hit: MacApplicationWindow, ax: [AX.State]) -> MacApplicationWindow? {
            single.destination(for: tap, windows: windows, hitTest: { _ in hit.id }, confirmFocus: { overlays in
                AX.focusIndex(bounds: a.bounds, overlays: overlays, windows: ax) == 0
            })
        }
        try require(destination([menu, a], hit: menu, ax: [document]) == menu
                    && destination([panel, a], hit: panel, ax: [document, suggestions]) == panel,
                    "A menu or suggestion list of the selected window refused the pointer")
        try require(destination([foreignMenu, a], hit: foreignMenu, ax: [document]) == nil
                    && destination([a, menu], hit: menu, ax: [document]) == nil
                    && destination([panel, a], hit: panel, ax: [document, dialog]) == nil
                    && destination([coincident, a], hit: coincident, ax: [document]) == nil,
                    "A foreign menu, a covered pop-up or a real document took the pointer")
        try require(single.keyboardWindow(in: [panel, a], confirmFocus: { overlays in
            AX.focusIndex(bounds: a.bounds, overlays: overlays, windows: [document, suggestions]) == 0
        }) == a && single.keyboardWindow(in: [hanging, a], confirmFocus: { $0 == [hanging.bounds] }) == a,
                    "A suggestion list paused typing in the selected window")
        try require(AX.isAuxiliary(subrole: "AXUnknown") && !AX.isAuxiliary(subrole: nil)
                    && !AX.isAuxiliary(subrole: kAXStandardWindowSubrole) && !AX.isAuxiliary(subrole: kAXDialogSubrole),
                    "A document or dialog was read as a pop-up")
        let changed = MacApplicationWindow(id: a.id, pid: a.pid, bounds: a.bounds.offsetBy(dx: 1, dy: 0), layer: a.layer)
        try require(!single.permits(tap, windows: [changed]), "A stale frame mapped to a moved window")
        try require(!group.permits(tap, windows: [a]), "A stale group retained input after a sibling closed")
        let noOverlay = ["X": Double.infinity, "Y": Double.infinity, "Width": 0, "Height": 0]
        try require(!ScreenStreamer.hasPresenterOverlay(nil) && !ScreenStreamer.hasPresenterOverlay(CGRect.zero)
                    && !ScreenStreamer.hasPresenterOverlay(noOverlay), "Null presenter metadata blocked an ordinary frame")
        try require(ScreenStreamer.hasPresenterOverlay(a.bounds.dictionaryRepresentation)
                    && ScreenStreamer.hasPresenterOverlay(["Width": 0]) && ScreenStreamer.hasPresenterOverlay("unknown"),
                    "A presenter or malformed overlay could cross the selected window")
        let groupConfig = ScreenStreamer.configuration(width: 1000, height: 800, settings: .init(),
                                                        framing: .application(group.crop!))
        let windowConfig = ScreenStreamer.configuration(width: 800, height: 600, settings: .init(), framing: .window)
        try require(groupConfig.sourceRect == group.crop && windowConfig.ignoreGlobalClipSingleWindow &&
                    windowConfig.ignoreShadowsSingleWindow && windowConfig.scalesToFit, "Capture geometry changed")
        let events = EventLog()
        let scope = MacApplicationInput(layout: single, active: { true }, visible: { [a] }, deliver: { events.post($0) })
        tap.applicationEpoch = scope.epoch
        try require(scope.accepts(tap) && scope.acceptsKeyboard(), "Current selection refused valid input")
        let background = MacApplicationInput(epoch: scope.epoch, layout: single, active: { false },
                                             visible: { [a] }, deliver: { events.post($0) })
        try require(!background.accepts(tap) && !background.acceptsKeyboard(), "Inactive app accepted input")
        let gate = HostInputGate()
        let permissions = SessionPermissionGate(binding: .init(actorID: "viewer", targetID: "host"), permissions: [.view, .input])
        gate.update {
            $0.sessionReady = true
            $0.canInject = true
            $0.permissions = permissions
            $0.application = scope
            $0.injector = InputInjector(concurrentBounds: a.bounds, isTrusted: { true }, postEvent: { events.post($0) },
                                        capsLockState: { false }, pointerLocation: { nil })
        }
        let permission = gate.authorizeInput(applicationEpoch: scope.epoch)
        try require(permission != nil && gate.authorizeInput() == nil, "Unscoped desktop input was authorized")
        let stale = HostImmediateInputQueue.Item(input: tap, fromDatagram: true, permission: permission)
        _ = try gate.receiveImmediate(stale)
        try require(events.snapshot() == [.leftMouseDown], "Valid mobile tap lost")
        guard let (target, point, _) = events.target() else { throw CheckFailure("No pointer delivery") }
        try require(target == Int64(a.id) && abs(point.x - 239.6) < 0.001 && abs(point.y - 79.8) < 0.001,
                    "Routed mouse event lost its window number or window-local Quartz position")
        gate.update { $0.application = nil }
        _ = try gate.receiveImmediate(stale)
        try require(events.snapshot() == [.leftMouseDown], "An old datagram survived return to the desktop")
        gate.update { $0.application = scope }
        permissions.replace(.view)
        _ = try gate.receiveImmediate(stale)
        try require(events.snapshot() == [.leftMouseDown], "Revoked input ticket survived")
        gate.snapshot().injector?.releaseAll()
        permissions.replace([.view, .input])
        var wheel = RemoteInput(kind: .scroll)
        wheel.x = 0.2; wheel.y = 0.75; wheel.deltaY = -23; wheel.applicationEpoch = scope.epoch
        let current = gate.authorizeInput(applicationEpoch: scope.epoch)
        gate.update { $0.onScrollBegan = { events.noteScrollStart() } }
        var begin = wheel
        begin.scrollPhase = .began
        begin.deltaY = 0
        _ = try gate.receiveImmediate(.init(input: begin, fromDatagram: false, permission: permission))
        try require(events.scrollStartCount() == 0, "Revoked scroll reached capture")
        _ = try gate.receiveImmediate(.init(input: begin, fromDatagram: false, permission: current))
        _ = try gate.receiveImmediate(.init(input: wheel, fromDatagram: false, permission: current))
        try require(events.scrollStartCount() == 1, "Scroll onset was missed or repeated on ordinary wheel input")
        try require(events.snapshot().last == .scrollWheel && events.target()?.0 == Int64(a.id)
                    && events.target()?.2 == -23, "Window routing changed the scroll target or distance: \(String(describing: events.target()))")
        let queue = HostImmediateInputQueue()
        var oldMove = RemoteInput(kind: .move)
        oldMove.applicationEpoch = UUID()
        _ = queue.enqueue(oldMove, permission: permission) {}
        oldMove.applicationEpoch = scope.epoch
        _ = queue.enqueue(oldMove, permission: permission) {}
        try require(queue.drainItems().items.count == 2, "Pointer moves coalesced across source changes")
        var typed = try TypeTextRequest(text: "合成文字")
        typed.applicationEpoch = scope.epoch
        let decoded = try Wire.readJSON(TypeTextRequest.self, JSONEncoder().encode(typed))
        try require(decoded.applicationEpoch == scope.epoch, "Scoped typing lost its source")
        let fallback = MacApplicationSources.label("\n\u{202e}", fallback: "窗口")
        let bounded = MacApplicationSources.label(String(repeating: "💻", count: 300), fallback: "窗口")
        try require(fallback == "窗口" && bounded.utf8.count == 256, "Catalog title normalization failed")
        let sources = MacApplicationSources()
        try require(sources.effectiveMain10PQ(requested: true), "Desktop HDR was suppressed")
        try require(!sources.beginCapture(desktop: false, currentMain10PQ: true)
                    && !sources.beginCapture(desktop: false, currentMain10PQ: false)
                    && !sources.effectiveMain10PQ(requested: true), "Scoped capture negotiated HDR")
        try require(sources.beginCapture(desktop: true, currentMain10PQ: false), "A resize lost desktop HDR")
        _ = sources.beginCapture(desktop: false, currentMain10PQ: true)
        sources.appliedSettings(requestedMain10PQ: false)
        try require(!sources.beginCapture(desktop: true, currentMain10PQ: false), "Restored a revoked HDR preference")
        _ = sources.beginCapture(desktop: false, currentMain10PQ: false)
        sources.appliedSettings(requestedMain10PQ: true)
        try require(sources.beginCapture(desktop: true, currentMain10PQ: false), "Lost a new desktop HDR preference")
        sources.end()
        let sharing = MacApplicationSharing()
        try require(sharing.mode == .off && sharing.registrations.isEmpty, "Fresh installation published a catalog")
        print("PASS synthetic application/window bounds, focus, occlusion, stale input, typing, permission withdrawal and defaults")
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw CheckFailure(message) }
    }

    @MainActor
    private static func makeSession(key: PairingKey) -> HostSession {
        let connection = NWConnection(host: "127.0.0.1", port: 5908, using: .tcp)
        return HostSession(peer: Peer(connection: connection), key: key)
    }

    @MainActor
    private static func checkInputAndIdentity() throws {
        let key = try PairingKey.generate()
        let credentialKey = try AccountSessionCredential(id: UUID(), key: key.data, scope: .desktop,
                                                         exp: 0, persistent: true).pairingKey
        let host = makeSession(key: credentialKey)
        let tools = MacHostSessionTools(binding: .init(actorID: "fixture-viewer", targetID: "fixture-host"))
        host.tools = tools
        tools.register(in: host.extensions) { _ in }
        let pending = HostInputGate()
        let events = EventLog()
        host.injector = InputInjector(concurrentBounds: CGRect(x: 0, y: 0, width: 100, height: 100),
                                      isTrusted: { true }, postEvent: { events.post($0) },
                                      capsLockState: { false }, pointerLocation: { nil })
        func keyDown() -> HostImmediateInputQueue.Item {
            let input = RemoteInput(kind: .keyDown)
            return .init(input: input, fromDatagram: false,
                         permission: host.inputGate.authorizeInput())
        }
        host.updateControl(accessibilityGranted: false, locallyAllowed: true)
        host.syncInput(ready: true, approvalBlocksInput: false)
        _ = try host.inputGate.receiveImmediate(keyDown())
        try require(events.snapshot().isEmpty, "Local consent alone enabled input")

        let wrongKey = try PairingKey.generate()
        try require(host.acceptsAuxiliary(key: credentialKey) && !host.acceptsAuxiliary(key: key)
                    && !host.acceptsAuxiliary(key: wrongKey) && host.authenticatedCredentialID == credentialKey.approvedConnectionID,
                    "Auxiliary session accepted a different authenticated key")
        host.controlStatusSubscribed = true
        tools.setPermissions([.view, .input])
        host.updateControl(accessibilityGranted: true, locallyAllowed: true)
        host.syncInput(ready: true, approvalBlocksInput: false)
        _ = try pending.receiveImmediate(keyDown())
        try require(events.snapshot().isEmpty, "A candidate reached the current controller's injector")
        _ = try host.inputGate.receiveImmediate(keyDown())

        let queued = keyDown()
        tools.setPermissions([.view])
        host.updateControl(accessibilityGranted: false, locallyAllowed: true)
        host.syncInput(ready: true, approvalBlocksInput: false)
        host.suspendInput()
        _ = try host.inputGate.receiveImmediate(keyDown())
        try require(events.snapshot() == [.keyDown, .keyUp] && host.controlStatusSubscribed,
                    "Permission withdrawal failed to release input or retain the subscription")
        tools.setPermissions([.view, .input])
        host.updateControl(accessibilityGranted: true, locallyAllowed: true)
        host.syncInput(ready: true, approvalBlocksInput: false)
        _ = try host.inputGate.receiveImmediate(queued)
        try require(events.snapshot() == [.keyDown, .keyUp], "Input queued before revoke survived regrant")
        host.end(lockAfterSession: false)
        host.syncInput(ready: true, approvalBlocksInput: false)
        try require(host.inputGate.snapshot().closed && !host.acceptsAuxiliary(key: credentialKey),
                    "A late callback reopened a closed session")
        print("PASS candidate isolation, authenticated auxiliary binding, permission withdrawal and input release")
    }

    @MainActor
    private static func checkRapidStopAndRetry() async throws {
        let key = try PairingKey.generate()
        var oldCleanup: Task<Void, Never>?
        for _ in 0..<2 {
            let old = makeSession(key: key)
            let streamer = ScreenStreamer()
            old.streamer = streamer
            old.prepareCapture(after: nil, and: oldCleanup) { session in
                _ = await session.awaitInitialSettings(grace: .seconds(30))
            }
            if oldCleanup == nil {
                let deadline = ContinuousClock.now + .seconds(2)
                while !old.isAwaitingInitialSettings, ContinuousClock.now < deadline { await Task.yield() }
                try require(old.isAwaitingInitialSettings, "Capture startup never reached the wait")
            }
            old.end(lockAfterSession: false)
            let cleanup = old.captureCleanup
            old.end(lockAfterSession: false)
            old.resolveInitialSettings(nil)
            try require(cleanup != nil && old.peer == nil && old.inputGate.snapshot().closed,
                        "Stopping startup did not detach capture cleanup and close input")
            oldCleanup = cleanup
        }

        let completed = makeSession(key: key)
        completed.prepareCapture(after: nil, and: oldCleanup) { _ in }
        await completed.captureTask?.value
        try require(completed.captureTask == nil, "A finished capture attempt retained its startup task")
        completed.end(lockAfterSession: false)

        let next = makeSession(key: key)
        var reachedStartup = false
        next.prepareCapture(after: nil, and: oldCleanup) { _ in reachedStartup = true }
        await next.captureTask?.value
        try require(reachedStartup && next.acceptsAuxiliary(key: key) && !next.controlStatusSubscribed,
                    "A retry inherited the previous attempt's state")
        next.end(lockAfterSession: false)
        print("PASS rapid capture stop, startup task cleanup and retry")
    }
    @MainActor
    private static func checkDisplayWindowTeardown() async throws {
        let key = try PairingKey.generate()
        let closing = makeSession(key: key)
        let staying = makeSession(key: key)
        let first = DisplaySnapshot(id: 1, pixelWidth: 100, pixelHeight: 100, bounds: CGRect(x: 0, y: 0, width: 100, height: 100))
        let second = DisplaySnapshot(id: 2, pixelWidth: 200, pixelHeight: 100, bounds: CGRect(x: 100, y: 0, width: 200, height: 100))
        for (host, captured) in [(closing, first), (staying, second)] {
            let tools = MacHostSessionTools(binding: .init(actorID: "fixture-\(captured.id)", targetID: "fixture-host"))
            tools.setPermissions([.view, .input])
            host.tools = tools
            host.capturedDisplay = captured
            host.keepsDisplay = true
            host.updateControl(accessibilityGranted: true, locallyAllowed: true)
            host.syncInput(ready: true, approvalBlocksInput: false)
        }
        try require(DisplaySelection.requiresRestart(captured: first, available: [second])
                    && !DisplaySelection.requiresRestart(captured: second, available: [second]),
                    "The synthetic display removal affected both windows")

        let (updates, send) = AsyncStream<DisplaySnapshot>.makeStream()
        var oldUpdateApplied = false
        let (started, signalStart) = AsyncStream<Void>.makeStream()
        let update = Task {
            signalStart.yield()
            signalStart.finish()
            for await _ in updates {
                guard !Task.isCancelled else { return }
                oldUpdateApplied = true
            }
        }
        closing.displayTask = update
        for await _ in started { break }
        let revoked = closing.inputGate.authorizeInput()
        closing.tools?.setPermissions([.view])
        closing.updateControl(accessibilityGranted: false, locallyAllowed: true)
        closing.syncInput(ready: true, approvalBlocksInput: false)
        closing.end(lockAfterSession: false)
        send.yield(second)
        send.finish()
        await update.value

        try require(update.isCancelled && !oldUpdateApplied && closing.inputGate.snapshot().closed
                    && revoked != nil && closing.inputGate.authorizeInput() == nil,
                    "Closing the first window left its display work or revoked input active")
        try require(staying.peer != nil && staying.capturedDisplay == second && staying.inputGate.authorizeInput() != nil,
                    "Closing or revoking one window changed the other session")
        staying.end(lockAfterSession: false)
        print("PASS synthetic display removal, per-window cancellation and permission isolation")
    }

}
