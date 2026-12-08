import AppKit
import Darwin
import Foundation
import Network
import QuietDeskCore

private struct HostCheckFailure: LocalizedError {
    let errorDescription: String?
    init(_ description: String) { errorDescription = description }
}

private func requireHost(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw HostCheckFailure(message) }
}

private struct HostCheckEmpty: Encodable {}
private struct HostCheckAcknowledgement: Decodable {}
private struct HostCheckSettings: Encodable {
    let accountDirect: Bool?
    let confirmAccountDirect: Bool?
}

@MainActor
private final class HostCheckListener {
    enum Confirmation { case deny, allow, wait }

    let access = AccountHostAccess()
    var credentials: AccountCredentialTable { access.credentials }
    let listener: NWListener
    let oldPairing: PairingKey
    let formerApproval: AccountSessionCredential
    private let approvals: ApprovedConnectionStore
    var confirmation: Confirmation = .deny
    var confirmationCount = 0
    var unattended: (owner: AccountInstallationBinding, password: UnattendedPassword)?
    var requiresPreviewConfirmation = false
    var capturePreview: () throws -> Data = { throw HostCheckFailure("Unexpected preview capture") }
    private(set) var organizationPolicy: OrganizationSessionPolicy?
    private(set) var authenticatedRoles: Set<MediaChannelRole> = []
    private let bridge: any AccountKernelBridge
    private var retained: [UUID: Peer] = [:]

    init(bridge: any AccountKernelBridge, directory: URL) throws {
        self.bridge = bridge
        let credentials = access.credentials
        let approvals = ApprovedConnectionStore(directory: directory)
        self.approvals = approvals
        let approvalID = UUID()
        let key = try approvals.approve(id: approvalID, name: "Historical synthetic pair")
        formerApproval = try AccountSessionCredential(id: approvalID, key: key.data, scope: .desktop, exp: 0, persistent: true)
        oldPairing = try PairingKey.generate()
        let parameters = try ConnectionApproval.serverParameters(legacyKey: oldPairing) {
            credentials.key(for: $0) ?? (try? approvals.credential(for: $0))
        }
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> NWEndpoint.Port {
        listener.newConnectionHandler = { [weak self] connection in
            Task { @MainActor in self?.accept(connection) }
        }
        return try await CallbackOperation.run { ready in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready:
                    if let port = listener.port { ready(.success(port)) }
                    else { ready(.failure(HostCheckFailure("Listening port unavailable"))) }
                case .failed(let error): ready(.failure(error))
                case .cancelled: ready(.failure(CancellationError()))
                default: break
                }
            }
            listener.start(queue: DispatchQueue(label: "quietdesk.wp13.synthetic-host"))
        }
    }

    func resetRoles() { authenticatedRoles.removeAll() }

    func stop() {
        listener.cancel()
        credentials.removeAll(reason: "Fixture stopped")
        for peer in retained.values { peer.close() }
        retained.removeAll()
    }

    private func accept(_ connection: NWConnection) {
        let peer = Peer(connection: connection, handshakeTimeout: 6, heartbeatInterval: 1)
        let id = UUID()
        let credentials = self.credentials
        let managed = access.managed
        let approvals = self.approvals
        retained[id] = peer
        peer.onUnsecuredReady = { [weak self, weak peer] connection in
            Task { @MainActor in
                guard let self, let peer else { connection.cancel(); return }
                defer { peer.close() }
                let exchange = self.access.beginExchange()
                do {
                    let first = try await AccountHostExchange.firstUnsecuredByte(on: connection)
                    let host = AccountHostExchange(credentials: credentials, owner: self.unattended?.owner,
                                                   unattendedPassword: self.unattended?.password, isOnConsole: { true })
                    if first == AccountExchange.previewPrefix.first {
                        try await host.servePreview(on: connection, firstByte: first, bridge: self.bridge,
                            requiresConfirmation: { self.requiresPreviewConfirmation }, authorize: { self.access.permits($0, for: exchange) },
                            capture: { try self.capturePreview() })
                        return
                    }
                    guard first == AccountExchange.prefix.first else { return }
                    _ = try await host.serve(on: connection, firstByte: first, bridge: self.bridge,
                        authorize: { self.access.permits($0, for: exchange) },
                        confirm: { decision in
                            self.organizationPolicy = decision.policy
                            self.confirmationCount += 1
                            switch self.confirmation {
                            case .allow: return .allow
                            case .deny: return .deny
                            case .wait:
                                try? await Task.sleep(for: .seconds(75))
                                return .deny
                            }
                        })
                } catch {
                    peer.close("Fixture host exchange failed")
                }
            }
        }
        peer.onReady = { [weak self, weak peer] in
            guard let peer, let role = MediaSecureTransport.negotiatedRole(on: connection),
                  AccountHostChannelIdentity.authenticate(connection, peer: peer, connectionID: id,
                                                         credentials: credentials, managed: managed, approved: approvals) != nil else { peer?.close("Fixture credential unavailable"); return }
            Task { @MainActor in _ = self?.authenticatedRoles.insert(role) }
        }
        peer.onClose = { [weak self] _ in
            Task { @MainActor in _ = self?.retained.removeValue(forKey: id) }
        }
        peer.start()
    }
}

private final class HostCheckChannel: @unchecked Sendable {
    private let peer: Peer
    private let lock = NSLock()
    private var ended = false

    init(_ key: PairingKey, endpoint: NWEndpoint, role: MediaChannelRole) throws {
        let parameters = try MediaSecureTransport.tlsParameters(key: key, roles: [role])
        peer = Peer(connection: NWConnection(to: endpoint, using: parameters), handshakeTimeout: 6, heartbeatInterval: 1)
    }

    func open() async throws -> Bool {
        try await CallbackOperation.run { resolve in
            peer.onReady = { resolve(.success(true)) }
            peer.onClose = { [weak self] _ in
                guard let self else { return }
                self.lock.withLock { self.ended = true }
                resolve(.success(false))
            }
            peer.start()
        }
    }

    var isClosed: Bool { lock.withLock { ended } }
    func close() { peer.close() }
}

@main
struct AccountHostChecks {
    @MainActor
    static func main() async {
        do { try await run() }
        catch {
            print("FAIL macOS account host: \(error.localizedDescription)")
            exit(1)
        }
    }

    @MainActor
    private static func run() async throws {
        let args = CommandLine.arguments
        guard args.count == 6, let password = readLine(), let otherPassword = readLine() else {
            throw HostCheckFailure("Usage: AccountHostChecks <helper> <temp dir> <origin> <username> <other username>")
        }
        let executable = URL(fileURLWithPath: args[1])
        let directory = URL(fileURLWithPath: args[2], isDirectory: true)
        let origin = args[3]
        let wrapper = directory.appendingPathComponent("synthetic-host-helper")
        let pids = directory.appendingPathComponent("synthetic-host-pids")
        try FileManager.default.createSymbolicLink(at: directory.appendingPathComponent("synthetic-real-helper"),
                                                  withDestinationURL: executable)
        try #"""
        #!/bin/bash
        printf '%s\n' "$$" >> "${0%/*}/synthetic-host-pids"
        exec "${0%/*}/synthetic-real-helper" "$@"
        """#.write(to: wrapper, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: wrapper.path)
        func fixture(_ name: String, host: Bool) throws -> AccountKernelProcess {
            let key = try PairingKey.generate().data
            return AccountKernelProcess(executable: host ? wrapper : executable, stateDirectory: directory.appendingPathComponent(name),
                                        restartInterval: .milliseconds(100), testLoopback: origin.hasPrefix("http://")) {
                AccountKernelStart(storageKey: key, device: .init(name: name, platform: "macos", model: "Synthetic",
                    appVersion: "0.8.0", osVersion: "14", caps: host ? ["host", "viewer", "qdax1", "scope-full1", "org-grant1", "org-policy1"] : ["viewer", "qdax1"]),
                    defaultServer: "", foreground: true)
            }
        }
        let host = try fixture("Account Host", host: true)
        let viewer = try fixture("Account Viewer", host: false)
        let outsider = try fixture("Second Account", host: false)
        do {
            let hostState = try await logIn(host, username: args[4], password: password, origin: origin)
            let outsiderState = try await logIn(outsider, username: args[5], password: otherPassword, origin: origin)
            let listener = try HostCheckListener(bridge: host, directory: directory.appendingPathComponent("historical-approvals"))
            listener.access.apply(try await state(host))
            defer { listener.stop() }
            let port = try await listener.start()
            let endpoint = NWEndpoint.hostPort(host: "127.0.0.1", port: port)
            try await host.setHost(AccountHostPublication(sharing: true, port: port.rawValue, udp: false, lan: []))
            if ProcessInfo.processInfo.environment["QUIETDESK_ORGANIZATION_NATIVE"] == "1" {
                try await checkOrganization(root: directory, listener: listener, endpoint: endpoint,
                                            host: hostState, viewer: outsiderState, bridge: outsider)
                await host.stop()
                await viewer.stop()
                await outsider.stop()
                return
            }
            let viewerState = try await logIn(viewer, username: args[4], password: password, origin: origin)
            let formerlyAllowed = try [
                HostCheckChannel(listener.oldPairing, endpoint: endpoint, role: .control),
                HostCheckChannel(listener.oldPairing, endpoint: endpoint, role: .fileTransfer),
                HostCheckChannel(listener.oldPairing, endpoint: endpoint, role: .portMapping),
                HostCheckChannel(listener.formerApproval.pairingKey, endpoint: endpoint, role: .control),
            ]
            let oldCredential = try credential(from: await Self.exchange(
                with: viewer, target: .account(hostState.device.uuid), endpoint: endpoint))
            let oldSaved = try HostCheckChannel(oldCredential.pairingKey, endpoint: endpoint, role: .control)
            for channel in formerlyAllowed + [oldSaved] {
                let opened = try await channel.open()
                try requireHost(opened, "Historical channel was rejected by the permissive host")
            }
            let admitted = ContinuousClock.now + .seconds(2)
            while !listener.authenticatedRoles.contains(.portMapping) && ContinuousClock.now < admitted {
                try await Task.sleep(for: .milliseconds(20))
            }
            listener.access.managed.update(.organization)
            try await closed(formerlyAllowed + [oldSaved], label: "Strict policy closes old desktop, file and mapping channels")
            for role in [MediaChannelRole.control, .fileTransfer, .portMapping] {
                let historical = try HostCheckChannel(listener.oldPairing, endpoint: endpoint, role: role)
                _ = try await historical.open()
                try await closed([historical], label: "Historical pairing was admitted while strict")
            }
            for key in [oldCredential.pairingKey, listener.formerApproval.pairingKey] {
                let cached = try HostCheckChannel(key, endpoint: endpoint, role: .control)
                _ = try await cached.open()
                try await closed([cached], label: "An existing saved credential was admitted while strict")
            }
            listener.access.managed.update(.personal)
            listener.resetRoles()
            print("PASS managed host closes historical desktop, file and mapping channels")
            let legacy = try HostCheckChannel(PairingKey.generate(), endpoint: endpoint, role: .control)
            try await assertReject(legacy)

            func exchange(_ kernel: AccountKernelProcess = viewer) async throws -> AccountExchangeResult {
                try await Self.exchange(with: kernel, target: .account(hostState.device.uuid), endpoint: endpoint)
            }
            let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 48, pixelsHigh: 32,
                bitsPerSample: 8, samplesPerPixel: 3, hasAlpha: false, isPlanar: false, colorSpaceName: .deviceRGB,
                bytesPerRow: 0, bitsPerPixel: 0)!
            let thumbnail = bitmap.representation(using: .jpeg, properties: [:])!
            var captures = 0
            listener.capturePreview = { captures += 1; return thumbnail }
            func preview(_ kernel: AccountKernelProcess = viewer) async throws -> Data {
                try await Self.withConnection(to: endpoint) { connection in
                    try await AccountExchange.requestPreview(connection: connection, bridge: kernel, device: hostState.device.uuid)
                }
            }
            guard let owner = AccountInstallationBinding(snapshot: hostState) else { throw HostCheckFailure("Missing fixture account") }
            let passwords = UnattendedPassword(directory: directory, readsLegacyKeychain: false)
            listener.unattended = (owner, passwords)
            let direct = try await preview()
            try requireHost(direct == thumbnail && captures == 1 && listener.confirmationCount == 0,
                            "Silent same-account direct access did not return one frame")
            let initial = try credential(from: await exchange())
            let channels = try MediaChannelRole.allCases.map { try HostCheckChannel(initial.pairingKey, endpoint: endpoint, role: $0) }
            defer { channels.forEach { $0.close() } }
            for channel in channels {
                let opened = try await channel.open()
                try requireHost(opened, "A full-scope account channel failed TLS")
            }
            let roleDeadline = ContinuousClock.now + .seconds(4)
            let expectedRoles = Set(MediaChannelRole.allCases)
            while listener.authenticatedRoles != expectedRoles && ContinuousClock.now < roleDeadline {
                try await Task.sleep(for: .milliseconds(25))
            }
            try requireHost(listener.authenticatedRoles == expectedRoles && !channels.contains(where: \.isClosed),
                            "A full-scope channel was not attributed to its open host credential")
            try requireHost(listener.confirmationCount == 0, "Automatic access requested on-device confirmation")
            try await update(host, direct: false, confirm: nil)
            listener.access.apply(try await state(host))
            try await closed(channels, label: "Direct disable closes all open channels")
            try reject(try await exchange(), reason: "not_allowed")
            try await assertReject(try HostCheckChannel(initial.pairingKey, endpoint: endpoint, role: .control))
            print("PASS code-free account host, all five ALPNs, direct disable and legacy rejection")

            let pin = String(format: "%06d", Int.random(in: 0...999_999))
            try passwords.save(pin, expiresAt: nil, for: owner)
            try await update(host, direct: true, confirm: false)
            listener.access.apply(try await state(host))
            listener.confirmation = .allow
            _ = try credential(from: await exchange())
            try requireHost(listener.confirmationCount == 1, "Legacy viewer lost one-time in-person approval")
            func pinExchange(_ pin: String) async throws -> AccountExchangeResult {
                try await Self.exchange(with: viewer, target: .account(hostState.device.uuid), endpoint: endpoint, unattendedPIN: pin)
            }
            try await update(host, direct: true, confirm: true)
            listener.access.apply(try await state(host))
            listener.confirmation = .deny
            listener.requiresPreviewConfirmation = true
            let unverified = try? await preview()
            try requireHost(unverified == nil && captures == 1 && listener.confirmationCount == 1,
                            "Selecting an unverified peer captured a frame or asked for host approval")
            try reject(try await pinExchange(""), reason: "unattended_pin_required")
            let wrong = pin == "000000" ? "000001" : "000000"
            try reject(try await pinExchange(wrong), reason: "unattended_pin_invalid")
            _ = try credential(from: await pinExchange(pin))
            _ = try credential(from: await pinExchange(""))
            let verified = try await preview()
            let foreign = try? await preview(outsider)
            try requireHost(verified == thumbnail && foreign == nil && captures == 2,
                            "The verified viewer did not get exactly one frame or another account could obtain it")
            try requireHost(listener.confirmationCount == 1, "An unattended attempt requested on-device approval")
            try reject(try await exchange(), reason: "denied")
            try requireHost(listener.confirmationCount == 2, "A legacy request reused unattended password verification")
            listener.capturePreview = { try passwords.remove(owner); captures += 1; return thumbnail }
            let revoked = try? await preview()
            try requireHost(revoked == nil && captures == 3 && listener.confirmationCount == 2,
                            "The preview released a frame after its local unattended grant was revoked")
            print("PASS one-shot preview, same-account PIN authorization, no prompt and in-flight revocation")
            listener.unattended = nil
            print("PASS same-account PIN, remembered reconnection and one-time legacy approval")

            try reject(try await exchange(), reason: "denied")
            listener.confirmation = .wait
            let started = ContinuousClock.now
            try reject(try await exchange(), reason: "denied")
            try requireHost(started.duration(to: ContinuousClock.now) >= .seconds(59), "Confirmation expired too early")
            listener.confirmation = .allow
            let allowed = try credential(from: await exchange())
            try requireHost(listener.confirmationCount == 5, "Confirmation did not cover allow, deny and timeout")
            do {
                _ = try await exchange(outsider)
                throw HostCheckFailure("A different account accepted the host certificate")
            } catch let failure as AccountExchangeFailure {
                try requireHost(failure.stage == .invalidHostReply, "Different account was not rejected during host identity proof")
            }
            print("PASS confirmed, denied and timed-out requests, and different account rejection")

            let expiring = try HostCheckChannel(allowed.pairingKey, endpoint: endpoint, role: .control)
            let opened = try await expiring.open()
            try requireHost(opened, "Confirmed credentials did not open control")
            listener.credentials.removeExpired(at: ContinuousClock.now + .seconds(12 * 60 * 60))
            try await closed([expiring], label: "Expiry closes an existing TLS channel")
            try await assertReject(try HostCheckChannel(allowed.pairingKey, endpoint: endpoint, role: .control))

            try await restartHost(host, pids: pids)
            let fresh = try credential(from: await exchange())
            let revoking = try HostCheckChannel(fresh.pairingKey, endpoint: endpoint, role: .control)
            let live = try await revoking.open()
            try requireHost(live, "Fresh credential did not open control")
            let _: HostCheckAcknowledgement = try await host.call("account.devices.remove",
                params: ["uuid": viewerState.device.uuid.uuidString.lowercased()])
            let startedRevocation = ContinuousClock.now
            repeat {
                let changes = listener.access.apply(try await state(host))
                if changes.removedDevices.contains(viewerState.device.uuid) { break }
                guard ContinuousClock.now < startedRevocation + .seconds(10) else {
                    throw HostCheckFailure("Kernel did not report the removed viewer")
                }
                try await Task.sleep(for: .milliseconds(30))
            } while true
            try await closed([revoking], label: "Device revocation closes live TLS",
                             before: startedRevocation + .seconds(10))
            try await assertReject(try HostCheckChannel(fresh.pairingKey, endpoint: endpoint, role: .control))
            print("PASS expiry, sharing replay after helper restart and real service revocation")
        } catch {
            await host.stop()
            await viewer.stop()
            await outsider.stop()
            throw error
        }
        await host.stop()
        await viewer.stop()
        await outsider.stop()
    }

    private static func logIn(_ bridge: AccountKernelProcess, username: String, password: String, origin: String) async throws -> AccountStateSnapshot {
        let _: HostCheckAcknowledgement = try await bridge.call("account.server.set", params: ["url": origin])
        let _: HostCheckAcknowledgement = try await bridge.call("account.login.password", params: ["username": username, "password": password])
        let deadline = ContinuousClock.now + .seconds(12)
        repeat {
            let current = try await state(bridge)
            if let error = current.login.error { throw error }
            if current.phase == .loggedIn { return current }
            try await Task.sleep(for: .milliseconds(40))
        } while ContinuousClock.now < deadline
        throw HostCheckFailure("Disposable user did not finish account login")
    }

    private static func restartHost(_ bridge: AccountKernelProcess, pids: URL) async throws {
        let previous = try String(contentsOf: pids, encoding: .utf8).split(separator: "\n").last
        guard let previous, let pid = Int32(previous), pid > 1, kill(pid, SIGKILL) == 0 else {
            throw HostCheckFailure("Could not terminate the isolated account helper")
        }
        let deadline = ContinuousClock.now + .seconds(8)
        repeat {
            if let current = try? await state(bridge), current.phase == .loggedIn,
               let last = try? String(contentsOf: pids, encoding: .utf8).split(separator: "\n").last,
               last != previous { return }
            try await Task.sleep(for: .milliseconds(50))
        } while ContinuousClock.now < deadline
        throw HostCheckFailure("Disposable host helper did not restart")
    }

    private static func state(_ bridge: AccountKernelProcess) async throws -> AccountStateSnapshot {
        try await bridge.call("account.state", params: AccountStateParameters())
    }

    private static func update(_ bridge: AccountKernelProcess, direct: Bool?, confirm: Bool?) async throws {
        let _: AccountSettingsState = try await bridge.call("account.settings.set",
            params: HostCheckSettings(accountDirect: direct, confirmAccountDirect: confirm))
    }

    private static func exchange(with bridge: AccountKernelProcess, target: AccountExchangeTarget, endpoint: NWEndpoint,
                                 unattendedPIN: String? = nil) async throws -> AccountExchangeResult {
        try await withConnection(to: endpoint) { connection in
            try await AccountExchange.request(connection: connection, bridge: bridge, target: target, unattendedPIN: unattendedPIN)
        }
    }

    private static func withConnection<T>(to endpoint: NWEndpoint, _ run: (NWConnection) async throws -> T) async throws -> T {
        let connection = NWConnection(to: endpoint, using: .tcp)
        defer { connection.cancel() }
        let _: Void = try await CallbackOperation.run { ready in
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: ready(.success(()))
                case .failed(let error): ready(.failure(error))
                case .cancelled: ready(.failure(CancellationError()))
                default: break
                }
            }
            let queue = DispatchQueue(label: "quietdesk.wp13.synthetic-viewer")
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 4) { ready(.failure(HostCheckFailure("Host fixture TCP did not connect"))) }
        }
        connection.stateUpdateHandler = nil
        return try await run(connection)
    }

    @MainActor
    private static func checkOrganization(root: URL, listener: HostCheckListener, endpoint: NWEndpoint,
                                          host: AccountStateSnapshot, viewer: AccountStateSnapshot,
                                          bridge: AccountKernelProcess) async throws {
        struct Target: Decodable {
            let organizationId: UUID
            let machineId: UUID
        }
        func waitFile(_ name: String) async throws -> Data {
            let path = root.appendingPathComponent(name)
            let deadline = ContinuousClock.now + .seconds(15)
            repeat {
                if let data = try? Data(contentsOf: path) { return data }
                try await Task.sleep(for: .milliseconds(20))
            } while ContinuousClock.now < deadline
            throw HostCheckFailure("Missing organization fixture signal \(name)")
        }
        func signal(_ name: String) throws {
            try Data().write(to: root.appendingPathComponent(name), options: .atomic)
        }
        let devices = try [host, viewer].map { state in
            guard let account = state.account else { throw HostCheckFailure("Missing synthetic account") }
            return ["account": account.id.uuidString.lowercased(), "device": state.device.uuid.uuidString.lowercased()]
        }
        try JSONEncoder().encode(devices).write(to: root.appendingPathComponent("devices.json"), options: .atomic)
        let target = try await JSONDecoder().decode(Target.self, from: waitFile("target.json"))
        struct DirectoryQuery: Encodable {
            let view = "team-devices"
            let organizationId: String
            let directoryEpoch: UInt64
        }
        struct DirectoryPage: Decodable {
            struct Entry: Decodable {
                let id: UUID
                let ownerName: String
                let desktopAccess: String
            }
            let entries: [Entry]
        }
        guard let epoch = viewer.directoryEpoch else { throw HostCheckFailure("Missing viewer directory epoch") }
        do {
            let _: DirectoryPage = try await bridge.call("account.organization.list", params: DirectoryQuery(
                organizationId: target.organizationId.uuidString.lowercased(), directoryEpoch: 0))
            throw HostCheckFailure("A restored login epoch escaped into the current team directory")
        } catch let error as AccountKernelError where error.code == "not_logged_in" {}
        let page: DirectoryPage = try await bridge.call("account.organization.list", params: DirectoryQuery(
            organizationId: target.organizationId.uuidString.lowercased(), directoryEpoch: epoch))
        try requireHost(page.entries.contains { $0.id == target.machineId && !$0.ownerName.isEmpty && $0.desktopAccess == "available" },
                        "Organization target missing from viewer directory")
        let exchangeTarget = AccountExchangeTarget.organization(id: target.organizationId, machine: target.machineId,
                                                                 audience: host.device.uuid, directoryEpoch: epoch)
        listener.confirmation = .deny
        try reject(try await exchange(with: bridge, target: exchangeTarget, endpoint: endpoint), reason: "denied")
        print("PASS mandatory organization policy preserves onsite refusal")
        listener.confirmation = .allow
        func connect() async throws -> (AccountSessionCredential, HostCheckChannel) {
            let result = try await exchange(with: bridge, target: exchangeTarget, endpoint: endpoint)
            guard case .approved(let grant, _) = result, grant.scope == .desktop, !grant.persistent else {
                throw HostCheckFailure("Native organization credential unavailable")
            }
            let channel = try HostCheckChannel(grant.pairingKey, endpoint: endpoint, role: .control)
            let opened = try await channel.open()
            try requireHost(opened, "Organization credential did not open the native control channel")
            return (grant, channel)
        }
        let (grant, control) = try await connect()
        defer { control.close() }
        func waitForRoles(_ roles: Set<MediaChannelRole>) async throws {
            let deadline = ContinuousClock.now + .seconds(2)
            while !listener.authenticatedRoles.isSuperset(of: roles) && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(20))
            }
            try requireHost(listener.authenticatedRoles.isSuperset(of: roles), "Native host did not attach required channels: \(roles)")
        }
        // The client can finish its TLS handshake before the host registers the control channel.
        // A product viewer receives its session handshake before it opens the video channel.
        try await waitForRoles([.control])
        let media = try HostCheckChannel(grant.pairingKey, endpoint: endpoint, role: .video)
        defer { media.close() }
        let mediaOpened = try await media.open()
        try requireHost(mediaOpened, "Organization credential did not open the native media channel")
        try await waitForRoles([.control, .video])
        try signal("online")
        let revocation = try await waitFile("revoked")
        guard let timestamp = Int64(String(decoding: revocation, as: UTF8.self)) else {
            throw HostCheckFailure("Invalid fixture timestamp")
        }
        try await closed([control, media], label: "Online revoke must close control and video")
        let elapsed = Int64(Date().timeIntervalSince1970 * 1000) - timestamp
        try requireHost((0...4_000).contains(elapsed), "Online revoke exceeded the test budget")
        try await assertReject(try HostCheckChannel(grant.pairingKey, endpoint: endpoint, role: .control))
        print("PASS organization grant: native control and video closed \(elapsed) ms after revocation commit")
        try signal("closed-online")
        let (policyGrant, policyControl) = try await connect()
        defer { policyControl.close() }
        let policyMedia = try HostCheckChannel(policyGrant.pairingKey, endpoint: endpoint, role: .video)
        defer { policyMedia.close() }
        let policyMediaOpened = try await policyMedia.open()
        try requireHost(policyMediaOpened, "Video channel failed before policy tightening")
        try requireHost(listener.organizationPolicy?.requireWatermark == true &&
                        listener.organizationPolicy?.denyControl == false, "Initial policy did not reach native host")
        try signal("policy-online")
        let update = try await waitFile("policy-updated")
        guard let policyTime = Int64(String(decoding: update, as: UTF8.self)) else {
            throw HostCheckFailure("Invalid policy update timestamp")
        }
        try await closed([policyControl, policyMedia], label: "Policy tightening must close control and video")
        let policyDelay = Int64(Date().timeIntervalSince1970 * 1000) - policyTime
        try requireHost((0...4_000).contains(policyDelay), "Online policy tightening exceeded the test budget")
        print("PASS organization policy: native control and video closed \(policyDelay) ms after policy commit")
        try signal("policy-closed")
        _ = try await waitFile("short-lease")
        let offlineStart = ContinuousClock.now
        let (shortGrant, offlineControl) = try await connect()
        try requireHost(listener.organizationPolicy?.denyControl == true, "Tightened policy did not reach the next native session")
        defer { offlineControl.close() }
        try signal("going-offline")
        _ = try await waitFile("offline")
        let downAt = ContinuousClock.now
        try await Task.sleep(for: .seconds(3))
        try requireHost(!offlineControl.isClosed, "Network outage closed the established session before lease expiry")
        try await closed([offlineControl], label: "Offline lease expiry must close control",
                         before: offlineStart + .seconds(10))
        let offlineDuration = downAt.duration(to: ContinuousClock.now)
        try requireHost(offlineDuration <= .seconds(8), "Offline close exceeded the fixture lease")
        try await assertReject(try HostCheckChannel(shortGrant.pairingKey, endpoint: endpoint, role: .control))
        print("PASS organization grant: disconnected control closed after \(offlineDuration) offline")
    }

    private static func credential(from result: AccountExchangeResult) throws -> AccountSessionCredential {
        guard case .approved(let credential, _) = result, credential.scope == .full else {
            throw HostCheckFailure("Real kernel did not sign a full native account credential")
        }
        return credential
    }

    private static func reject(_ result: AccountExchangeResult, reason: String) throws {
        guard case .rejected(let refusal) = result, refusal.reason == reason else {
            throw HostCheckFailure("Account exchange did not report \(reason)")
        }
    }

    private static func assertReject(_ channel: HostCheckChannel) async throws {
        defer { channel.close() }
        let accepted = try await channel.open()
        try requireHost(!accepted, "A missing or retired credential opened TLS")
    }

    private static func closed(_ channels: [HostCheckChannel], label: String,
                               before deadline: ContinuousClock.Instant = ContinuousClock.now + .seconds(10)) async throws {
        while !channels.allSatisfy(\.isClosed) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(30))
        }
        try requireHost(channels.allSatisfy(\.isClosed), label)
    }
}
