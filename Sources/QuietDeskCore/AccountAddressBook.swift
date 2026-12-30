import Combine
import Foundation

public struct AccountDeviceReference: Codable, Hashable, Identifiable, Sendable {
    public enum Kind: String, Codable, Sendable { case personal, group }
    public let kind: Kind
    public let id: String
    public init(_ kind: Kind, _ uuid: UUID) {
        self.kind = kind
        self.id = uuid.uuidString.lowercased()
    }
}

public struct AccountBookValue: Codable, Equatable, Sendable {
    public var name: String?
    public var alias: String?
    public var groupID: String?
    public var tags: [String]?
    public var pinned: Bool?

    func merging(current: Self?, base: Self?) -> Self {
        func pick<T: Equatable>(_ mine: T?, _ theirs: T?, _ original: T?) -> T? {
            mine == original ? theirs : mine
        }
        return .init(name: pick(name, current?.name, base?.name),
                     alias: pick(alias ?? "", current?.alias, base?.alias ?? ""),
                     groupID: pick(groupID ?? "", current?.groupID, base?.groupID ?? ""),
                     tags: pick(tags ?? [], current?.tags, base?.tags ?? []),
                     pinned: pick(pinned ?? false, current?.pinned, base?.pinned ?? false))
    }
}

public struct AccountBookEntry: Codable, Equatable, Sendable {
    public let ref: AccountDeviceReference
    public let version: Int64
    public let deleted: Bool
    public let value: AccountBookValue
}

public struct AccountDirectoryMembership: Equatable, Sendable {
    let server: String
    let account: UUID
    let device: UUID

    public init?(_ snapshot: AccountStateSnapshot?) {
        guard let snapshot, snapshot.phase == .loggedIn,
              let account = snapshot.account else { return nil }
        self.server = snapshot.server.url
        self.account = account.id
        self.device = snapshot.device.uuid
    }
}

@MainActor
public final class AccountAddressBook: ObservableObject {
    struct Scope: Codable, Equatable {
        let serverID: String
        let accountID: String
        // Old drafts were keyed by IDs chosen by the former service. Keep them on
        // disk, but never replay them under an official account with matching IDs.
        var storageKey: String { "account.official.addressBook.\(serverID).\(accountID)" }
    }

    struct Write: Codable {
        let scope: Scope
        let mutationID: String
        let ref: AccountDeviceReference
        let baseVersion: Int64
        let delete: Bool
        let value: AccountBookValue?
    }

    struct Conflict: Codable {
        let current: AccountBookEntry
    }

    struct Draft: Codable {
        let write: Write
        let base: AccountBookValue?
        var conflict: Conflict?
    }

    private struct Cache: Codable {
        var cursor: Int64 = 0
        var entries: [AccountDeviceReference: AccountBookEntry] = [:]
        var drafts: [AccountDeviceReference: Draft] = [:]

        mutating func apply(_ entry: AccountBookEntry) {
            if entry.version >= (entries[entry.ref]?.version ?? 0) { entries[entry.ref] = entry }
        }
    }

    private struct Pull: Encodable { let scope: Scope; let after: Int64 }
    private struct Page: Decodable {
        let entries: [AccountBookEntry]?
        let cursor: Int64
        let more: Bool
        let reset: Bool?
    }
    private struct Receipt: Decodable { let applied: AccountBookEntry?; let conflict: Conflict? }

    private let defaults: UserDefaults
    private var bridge: (any AccountKernelBridge)?
    private var membership: AccountDirectoryMembership?
    private var worker: Task<Void, Never>?
    private var syncAgain = false
    private var lastAttempt = Date.distantPast
    private var online = false
    @Published public private(set) var generation = UUID()
    @Published private var scope: Scope?
    @Published private var cache = Cache()
    @Published public private(set) var issue: String?

    public init(defaults: UserDefaults = .standard) { self.defaults = defaults }
    deinit { worker?.cancel() }

    public var available: Bool { scope != nil }
    public var pendingCount: Int { cache.drafts.count }

    public func reconcile(_ snapshot: AccountStateSnapshot?, through bridge: any AccountKernelBridge) {
        let next = AccountDirectoryMembership(snapshot)
        if membership != next { invalidate() }
        membership = next
        self.bridge = bridge
        let wasOnline = online
        online = snapshot?.server.reachable == true && snapshot?.phase == .loggedIn
        guard next != nil, snapshot?.server.features.addressBook == true else {
            if scope != nil { invalidate() }
            return
        }
        if scope == nil || (!wasOnline && online) || (online && Date().timeIntervalSince(lastAttempt) >= 15) {
            sync()
        }
    }

    public func invalidate() {
        worker?.cancel()
        worker = nil
        membership = nil
        bridge = nil
        scope = nil
        cache = Cache()
        issue = nil
        generation = UUID()
        syncAgain = false
        lastAttempt = .distantPast
        online = false
    }

    public func value(_ ref: AccountDeviceReference) -> AccountBookValue? {
        let entry = cache.entries[ref]
        return entry?.deleted == false ? entry?.value : nil
    }

    public func title(_ peer: AccountPeerState) -> String {
        let alias = value(peer.bookReference)?.alias ?? ""
        return alias.isEmpty ? peer.name : alias
    }

    public func details(_ peer: AccountPeerState) -> String? {
        func labels(_ ref: AccountDeviceReference) -> [String] {
            let value = value(ref)
            let group = groups.first { $0.ref.id == value?.groupID }?.value.name
            var labels = [group].compactMap { $0 }.filter { !$0.isEmpty } + (value?.tags ?? [])
            if cache.drafts[ref]?.conflict != nil { labels.append("待处理冲突") }
            else if cache.drafts[ref] != nil { labels.append("待同步") }
            return labels
        }
        let details = labels(peer.bookReference)
        return details.isEmpty ? nil : details.joined(separator: " · ")
    }

    /// Keep the visible detail anchored when its peer goes offline. Never restore a removed or local device.
    public func sidebarPeers(_ peers: [AccountPeerState], retaining selection: UUID? = nil) -> [AccountPeerState] {
        ordered(peers.filter { !$0.isSelf && ($0.online || $0.status == .connectable || $0.id == selection) })
    }

    public func ordered(_ peers: [AccountPeerState]) -> [AccountPeerState] {
        var pinned: [AccountPeerState] = []
        var others: [AccountPeerState] = []
        for peer in peers where peer.representedBy == nil {
            if value(peer.bookReference)?.pinned == true {
                pinned.append(peer)
            } else {
                others.append(peer)
            }
        }
        let ordered = pinned + others
        return ordered.filter { $0.online || $0.status == .connectable }
             + ordered.filter { !$0.online && $0.status != .connectable }
    }

    package var groups: [AccountBookEntry] {
        cache.entries.values.filter { $0.ref.kind == .group && !$0.deleted }
            .sorted { ($0.value.name ?? "").localizedStandardCompare($1.value.name ?? "") == .orderedAscending }
    }

    package func missingDevices(_ peers: [AccountPeerState]) -> [AccountDeviceReference] {
        let known = Set(peers.map(\.bookReference))
        let stored = Set(cache.entries.values.filter { !$0.deleted }.map(\.ref)).union(cache.drafts.keys)
        return stored.subtracting(known).filter { $0.kind != .group }.sorted { $0.id < $1.id }
    }

    package var pendingGroups: [AccountDeviceReference] {
        cache.drafts.keys.filter { $0.kind == .group && cache.entries[$0]?.deleted != false }
            .sorted { $0.id < $1.id }
    }

    func draft(_ ref: AccountDeviceReference) -> Draft? { cache.drafts[ref] }

    /// Keep offline writes and conflict resolution in the same cache as the
    /// mobile editor. The desktop view never needs the bridge or storage key.
    package func editVersion(_ ref: AccountDeviceReference) -> (version: Int64, pending: Bool, conflict: Bool) {
        let draft = draft(ref)
        return (draft?.conflict?.current.version ?? entry(ref)?.version ?? 0, draft != nil, draft?.conflict != nil)
    }

    package func edit(_ ref: AccountDeviceReference, version: Int64, generation: UUID,
                      name: String, groupID: String?, tagList: [String], pinned: Bool, action: String) throws {
        guard self.generation == generation, available, editVersion(ref).version == version else {
            throw DeskError.invalid("地址簿已变化，请重新打开。")
        }
        if let draft = draft(ref) {
            if action == "discard" { discardDraft(ref, generation: generation); return }
            guard let current = draft.conflict?.current, ["merge", "overwrite"].contains(action) else {
                throw DeskError.invalid("请先处理同步中的草稿。")
            }
            let base = current.deleted ? nil : current.value
            let mine = draft.write.value
            let value = action == "merge" ? mine?.merging(current: base, base: draft.base) : mine
            stage(ref, value: value, baseVersion: version, base: base, generation: generation)
            return
        }
        let base = entry(ref).flatMap { $0.deleted ? nil : $0.value }
        guard action == "save" || action == "remove" else { throw DeskError.invalid("地址簿操作无效") }
        let alias = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let tags = tagList.map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let group = ref.kind == .group
        guard action == "remove" || ((!group || !alias.isEmpty) && tags.count <= 16 && Set(tags).count == tags.count &&
            (tags + [alias]).allSatisfy({ $0.unicodeScalars.count <= 64 && $0.rangeOfCharacter(from: .controlCharacters) == nil })) else {
            throw DeskError.invalid("请检查名称与标签。每项最多 64 个字符，标签最多 16 个且不能重复。")
        }
        let value = AccountBookValue(name: group ? alias : nil, alias: group ? nil : alias,
                                     groupID: group ? nil : groupID, tags: group ? nil : tags,
                                     pinned: group ? nil : pinned)
        stage(ref, value: action == "remove" ? nil : value, baseVersion: version, base: base, generation: generation)
    }

    func stage(_ ref: AccountDeviceReference, value: AccountBookValue?, baseVersion: Int64,
               base: AccountBookValue?, generation: UUID) {
        guard self.generation == generation, let scope else { return }
        let write = Write(scope: scope, mutationID: UUID().uuidString.lowercased(), ref: ref,
                          baseVersion: baseVersion, delete: value == nil, value: value)
        cache.drafts[ref] = Draft(write: write, base: base)
        persist(scope)
        if worker == nil { sync() } else { syncAgain = true }
    }

    func entry(_ ref: AccountDeviceReference) -> AccountBookEntry? { cache.entries[ref] }

    func discardDraft(_ ref: AccountDeviceReference, generation: UUID) {
        guard self.generation == generation, let scope, cache.drafts[ref] != nil else { return }
        cache.drafts.removeValue(forKey: ref)
        persist(scope)
    }

    public func sync() {
        guard worker == nil, let bridge, let membership else { return }
        lastAttempt = Date()
        let generation = generation
        worker = Task { [weak self] in
            guard let self else { return }
            defer {
                if self.generation == generation {
                    self.worker = nil
                    if self.syncAgain {
                        self.syncAgain = false
                        self.sync()
                    }
                }
            }
            do {
                let found: Scope = try await bridge.call("account.addressBook.scope", params: [String: String]())
                try Task.checkCancellation()
                guard self.generation == generation,
                      found.accountID == membership.account.uuidString.lowercased() else { return }
                if self.scope != found {
                    self.cache = self.defaults.data(forKey: found.storageKey)
                        .flatMap { try? JSONDecoder().decode(Cache.self, from: $0) } ?? Cache()
                    self.scope = found
                }
                guard self.online else { return }
                try await self.exchange(through: bridge, scope: found, generation: generation)
            } catch is CancellationError {
                return
            } catch {
                if self.generation == generation { self.issue = error.localizedDescription }
            }
        }
    }

    private func exchange(through bridge: any AccountKernelBridge, scope: Scope, generation: UUID) async throws {
        var more: Bool
        repeat {
            let page: Page = try await bridge.call("account.addressBook.pull", params: Pull(scope: scope, after: cache.cursor))
            try Task.checkCancellation()
            guard self.generation == generation else { return }
            if page.reset == true {
                cache.entries.removeAll()
            } else if page.more && page.cursor <= cache.cursor {
                throw DeskError.invalid("地址簿同步游标无效")
            }
            for entry in page.entries ?? [] { cache.apply(entry) }
            cache.cursor = page.cursor
            persist(scope)
            more = page.more
        } while more

        issue = nil
        let drafts = cache.drafts.values.filter { $0.conflict == nil }
        for draft in drafts {
            try Task.checkCancellation()
            let ref = draft.write.ref
            guard cache.drafts[ref]?.write.mutationID == draft.write.mutationID else { continue }
            do {
                let receipt: Receipt = try await bridge.call("account.addressBook.write", params: draft.write)
                try Task.checkCancellation()
                guard self.generation == generation else { return }
                guard cache.drafts[ref]?.write.mutationID == draft.write.mutationID else { continue }
                if let applied = receipt.applied, applied.ref == ref {
                    cache.apply(applied)
                    cache.drafts.removeValue(forKey: ref)
                } else if let conflict = receipt.conflict, conflict.current.ref == ref {
                    cache.apply(conflict.current)
                    cache.drafts[ref]?.conflict = conflict
                } else {
                    throw DeskError.invalid("地址簿回执无效")
                }
                persist(scope)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                guard self.generation == generation else { return }
                issue = error.localizedDescription
            }
        }
    }

    private func persist(_ scope: Scope) {
        if let data = try? JSONEncoder().encode(cache) { defaults.set(data, forKey: scope.storageKey) }
    }
}
