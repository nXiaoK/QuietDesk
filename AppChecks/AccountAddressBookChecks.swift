@testable import QuietDeskCore
import Foundation

private actor BookFixture: AccountKernelBridge {
    private var account: String
    private var server = "fixture-server"
    private var broken = false
    private var writes: [[String: Any]] = []
    private var pulls: [Int64] = []
    private var pausePull = false
    private var waitingPull: CheckedContinuation<Void, Never>?

    init(account: UUID) { self.account = account.uuidString.lowercased() }

    func changeServer(_ id: String) { server = id }
    func changeAccount(_ id: UUID) { account = id.uuidString.lowercased() }
    func setBroken(_ broken: Bool) { self.broken = broken }
    func mutationIDs() -> [String] { writes.compactMap { $0["mutationID"] as? String } }
    func cursors() -> [Int64] { pulls }
    func pauseNextPull() { pausePull = true }
    func isPaused() -> Bool { waitingPull != nil }
    func release() { waitingPull?.resume(); waitingPull = nil }

    func request(_ json: Data) async throws -> Data {
        let envelope = try JSONSerialization.jsonObject(with: json) as! [String: Any]
        let params = envelope["params"] as! [String: Any]
        let result: [String: Any]
        let scope = ["serverID": server, "accountID": account]
        switch envelope["op"] as! String {
        case "account.addressBook.scope":
            result = scope
        case "account.addressBook.pull":
            precondition(params["scope"] as? [String: String] == scope)
            let after = params["after"] as! Int64
            pulls.append(after)
            if pausePull {
                pausePull = false
                await withCheckedContinuation { waitingPull = $0 }
            }
            result = ["entries": [], "cursor": max(1, after), "more": false]
        case "account.addressBook.write":
            precondition(params["scope"] as? [String: String] == scope)
            writes.append(params)
            if broken { throw URLError(.notConnectedToInternet) }
            let ref = params["ref"] as! [String: String]
            if (params["baseVersion"] as! Int64) == 0 {
                result = ["conflict": ["current": ["ref": ref, "version": 2, "deleted": false,
                                                 "value": ["alias": "Server", "tags": ["server-tag"]]],
                                       "proposed": params]]
            } else {
                result = ["applied": ["ref": ref, "version": 3, "deleted": false, "value": params["value"]!]]
            }
        default:
            fatalError("Unexpected fixture operation")
        }
        return try JSONSerialization.data(withJSONObject: ["id": envelope["id"]!, "result": result])
    }
}

@main
struct AccountAddressBookChecks {
    @MainActor
    static func main() async throws {
        let account = UUID()
        let other = UUID()
        let device = UUID()
        let fixture = BookFixture(account: account)
        let name = "QuietDesk.RWP25.\(UUID())"
        let defaults = UserDefaults(suiteName: name)!
        defer { defaults.removePersistentDomain(forName: name) }
        let first = AccountPeerState(uuid: UUID(), nid: 1, name: "Workshop", platform: "macos", online: false, status: .offline,
                                     nativeDeviceID: UUID())
        let second = AccountPeerState(uuid: UUID(), nid: 2, name: "Workshop", platform: "macos", online: false, status: .offline)
        precondition(first.matchesSavedDeviceID(first.nativeDeviceID) && !second.matchesSavedDeviceID(first.nativeDeviceID))
        let ref = first.bookReference
        func snapshot(_ id: UUID, reachable: Bool, server: String = "fixture") -> AccountStateSnapshot {
            .init(rev: 1, phase: .loggedIn,
                  server: .init(url: "https://\(server).invalid", reachable: reachable, features: .init(addressBook: true)),
                  account: .init(id: id, username: "fixture", displayName: "Fixture"),
                  device: .init(uuid: device, name: "Fixture"))
        }

        let book = AccountAddressBook(defaults: defaults)
        book.reconcile(snapshot(account, reachable: false), through: fixture)
        try await until { book.available }
        let oldGeneration = book.generation
        book.stage(ref, value: .init(alias: "Local draft"), baseVersion: 0, base: nil, generation: oldGeneration)
        precondition(book.pendingCount == 1)
        book.invalidate()

        // Seed an earlier installation with the same issuer and account IDs and
        // a real offline draft. It must stay isolated across login and restart.
        let scope = AccountAddressBook.Scope(serverID: "fixture-server", accountID: account.uuidString.lowercased())
        let legacyKey = "account.addressBook.\(scope.serverID).\(scope.accountID)"
        let saved = defaults.data(forKey: scope.storageKey)!
        let migrationSuite = name + ".migration"
        let legacy = UserDefaults(suiteName: migrationSuite)!
        defer { legacy.removePersistentDomain(forName: migrationSuite) }
        legacy.set(saved, forKey: legacyKey)
        let migratedFixture = BookFixture(account: account)
        for _ in 0..<2 {
            let migrated = AccountAddressBook(defaults: legacy)
            migrated.reconcile(snapshot(account, reachable: true), through: migratedFixture)
            try await until { migrated.available }
            precondition(migrated.pendingCount == 0 && migrated.title(first) == "Workshop")
            migrated.reconcile(nil, through: migratedFixture)
        }
        let migratedWrites = await migratedFixture.mutationIDs()
        precondition(migratedWrites.isEmpty && legacy.data(forKey: legacyKey) == saved)
        print("PASS isolated earlier address book survives login and restart without draft replay")
        await fixture.changeAccount(other)
        book.reconcile(snapshot(other, reachable: false), through: fixture)
        try await until { book.available }
        precondition(book.pendingCount == 0 && book.title(first) == "Workshop")
        book.stage(ref, value: .init(alias: "Stale editor"), baseVersion: 0, base: nil, generation: oldGeneration)
        precondition(book.pendingCount == 0)
        await fixture.changeAccount(account)
        await fixture.changeServer("other-fixture-server")
        book.reconcile(snapshot(account, reachable: false, server: "other-fixture"), through: fixture)
        try await until { book.available }
        precondition(book.pendingCount == 0 && book.title(first) == "Workshop")
        await fixture.changeServer("fixture-server")
        let restored = AccountAddressBook(defaults: defaults)
        restored.reconcile(snapshot(account, reachable: false), through: fixture)
        try await until { restored.available }
        precondition(restored.pendingCount == 1)

        await fixture.setBroken(true)
        restored.reconcile(snapshot(account, reachable: true), through: fixture)
        try await until { restored.issue != nil }
        await fixture.setBroken(false)
        restored.sync()
        try await until { restored.draft(ref)?.conflict != nil }
        let retryIDs = await fixture.mutationIDs()
        precondition(retryIDs.count == 2 && retryIDs[0] == retryIDs[1])
        let draft = restored.draft(ref)!
        let server = draft.conflict!.current
        let merged = draft.write.value!.merging(current: server.value, base: draft.base)
        precondition(merged.alias == "Local draft" && merged.tags == ["server-tag"])
        restored.stage(ref, value: merged, baseVersion: server.version, base: server.value, generation: restored.generation)
        try await until { restored.pendingCount == 0 }
        precondition(restored.title(first) == "Local draft" && restored.title(second) == "Workshop")
        restored.stage(ref, value: .init(alias: "Local draft", tags: ["server-tag"], pinned: true), baseVersion: 3, base: merged,
                       generation: restored.generation)
        try await until { restored.pendingCount == 0 }
        precondition(restored.ordered([second, first]).map(\.uuid) == [first.uuid, second.uuid])
        let live = AccountPeerState(uuid: UUID(), nid: 3, name: "Workshop", platform: "macos", online: true, status: .notSharing)
        let connectable = AccountPeerState(uuid: UUID(), nid: 4, name: "Workshop", platform: "macos", online: true, status: .connectable)
        precondition(restored.ordered([second, live, first, connectable]).map(\.uuid) ==
                     [live.uuid, connectable.uuid, first.uuid, second.uuid])
        let routeReady = AccountPeerState(uuid: UUID(), nid: 5, name: "Workshop", platform: "macos",
                                          online: false, status: .connectable)
        let local = AccountPeerState(uuid: UUID(), nid: 6, name: "Workshop", platform: "macos",
                                      isSelf: true, online: true, status: .connectable)
        precondition(restored.sidebarPeers([local, second, live, first, routeReady, connectable]).map(\.uuid) ==
                     [live.uuid, routeReady.uuid, connectable.uuid])
        precondition(restored.sidebarPeers([local, second, first]).isEmpty)
        precondition(restored.sidebarPeers([local, second, first, live], retaining: first.id) == [live, first])
        precondition(restored.sidebarPeers([local, second], retaining: first.id).isEmpty)
        precondition(restored.sidebarPeers([local, second], retaining: local.id).isEmpty)
        precondition(restored.sidebarPeers([connectable], retaining: connectable.id) == [connectable])
        try checkWindowsCompanions(restored)
        restored.sync()
        try await until { await fixture.cursors().count >= 5 }
        let cursors = await fixture.cursors()
        precondition(cursors.last == 1, "A write receipt must leave the pull cursor unchanged")

        await fixture.pauseNextPull()
        // The prior pull can still be returning as its cursor becomes observable.
        try await until {
            restored.sync()
            return await fixture.isPaused()
        }
        restored.invalidate()
        await fixture.changeAccount(other)
        restored.reconcile(snapshot(other, reachable: false), through: fixture)
        try await until { restored.available }
        await fixture.release()
        precondition(restored.title(first) == "Workshop" && restored.pendingCount == 0)
        print("Address book: UUID matching, offline scope/restart, stale editor/result, mutation replay, merge and pull cursor passed")
    }

    @MainActor
    private static func checkWindowsCompanions(_ book: AccountAddressBook) throws {
        let desktopID = UUID(), serviceID = UUID()
        let local = AccountLocalDeviceState(uuid: UUID(), name: "Viewer")
        let desktop = AccountPeerState(uuid: desktopID, nid: 101, name: "XIAOK", platform: "windows",
                                       online: true, status: .notSharing, representedBy: serviceID)
        let service = AccountPeerState(uuid: serviceID, nid: 102, name: "XIAOK", platform: "windows",
                                       online: true, status: .connectable, windowsUnattended: true)
        let other = AccountPeerState(uuid: UUID(), nid: 103, name: "XIAOK", platform: "windows",
                                     online: true, status: .notSharing)
        let devices = [desktop, other, service]
        let decoded = try JSONDecoder().decode([AccountPeerState].self, from: JSONEncoder().encode(devices))
        let snapshot = AccountStateSnapshot(rev: 1, phase: .loggedIn, device: local, devices: decoded)
        precondition(snapshot.devices == devices)
        precondition(book.ordered(decoded) == [other, service])
        precondition(book.sidebarPeers(decoded, retaining: desktopID) == [other, service])
        precondition(snapshot.connectionListPeer(for: desktopID) == service)
        precondition(snapshot.connectionListPeer(for: other.id) == other)
        precondition(!service.matchesSavedDeviceID(desktopID))
        let sharing = AccountPeerState(uuid: desktopID, nid: 101, name: "XIAOK", platform: "windows",
                                       online: true, status: .connectable)
        let standby = AccountPeerState(uuid: serviceID, nid: 102, name: "XIAOK", platform: "windows",
                                       online: true, status: .connectable, representedBy: desktopID, windowsUnattended: true)
        let resumed = AccountStateSnapshot(rev: 2, phase: .loggedIn, device: local, devices: [standby, sharing])
        precondition(book.sidebarPeers(resumed.devices, retaining: serviceID) == [sharing])
        precondition(resumed.connectionListPeer(for: serviceID) == sharing)
        precondition(resumed.connectionListPeer(for: other.id) == nil)
        precondition(book.sidebarPeers([sharing, service]) == [sharing, service])
    }

    @MainActor
    private static func until(_ condition: () async -> Bool) async throws {
        let clock = ContinuousClock()
        let end = clock.now + .seconds(5)
        while !(await condition()) {
            precondition(clock.now < end, "Fixture timed out")
            try await Task.sleep(for: .milliseconds(10))
        }
    }
}
