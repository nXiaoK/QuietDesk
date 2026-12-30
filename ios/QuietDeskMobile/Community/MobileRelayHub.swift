import Foundation
import QuietDeskCore

/// Same installation and login generation as the embedded account kernel.
struct MobileHubScope: Encodable, Equatable, Hashable, Sendable {
    let server, account, device: String
    let directoryEpoch: UInt64

    init?(_ state: AccountStateSnapshot?) {
        guard let member = MobileAccountMembership(state), !member.server.isEmpty, let epoch = state?.directoryEpoch else { return nil }
        server = member.server
        account = member.accountID.uuidString.lowercased()
        device = member.installationID.uuidString.lowercased()
        directoryEpoch = epoch
    }
}

struct MobileRelayHub: Decodable, Equatable, Sendable {
    struct Preferences: Decodable, Equatable, Sendable {
        let revision: Int64
        let region: String
        let ownOnly: Bool
        let threshold: MobileTrafficAmount
    }

    struct Relay: Decodable, Equatable, Identifiable, Sendable {
        enum State: String, Decodable, Sendable { case personal = "private", pending, ready, blocked, paused, offline }
        let id, name, region, carrier: String
        let registered, canProbe, checking, udp, shared, verified: Bool
        let checked, concurrent, revision: Int64
        let rttUs: Int64?
        let load: Int?
        let kbps, monthly, committed: MobileTrafficAmount
        let startMinute, endMinute: Int
        let state: State
    }

    /// Public nodes contain neither addresses nor ownership fields.
    struct PublicRelay: Decodable, Equatable, Identifiable, Sendable {
        let id, nickname, region, carrier: String
        let favorite, udp: Bool
        let rttUs: Int64?
        let load, uptime7, uptime30: Int?
    }

    struct Contributor: Decodable, Equatable, Sendable {
        let alias: String
        let bytes: MobileTrafficAmount
    }

    let updated: Int64
    let available, held, earned, spent, platformDaily, platformRemaining: MobileTrafficAmount
    let platformReported, enabled, consume, canConsume, canRegister, canShare: Bool
    let consumptionRevision: Int64
    let qualityFirst: Bool?
    let priorityRevision: Int64?
    let preferences: Preferences
    let mine: [Relay]
    let plaza: [PublicRelay]
    let leaders: [Contributor]

    var regions: [String] { Set(plaza.map(\.region).filter { !$0.isEmpty }).sorted() }
    var quota: String {
        if !platformReported { return QuietDeskText.text("暂未上报") }
        if platformDaily.bytes == 0 { return QuietDeskText.text("不限额") }
        return platformRemaining.text + " / " + platformDaily.text
    }

    func filtered(region: String, favorites: Bool) -> [PublicRelay] {
        plaza.filter { (region.isEmpty || $0.region == region) && (!favorites || $0.favorite) }
    }

    var valid: Bool {
        func label(_ text: String) -> Bool {
            text.utf8.count <= 160 && !text.unicodeScalars.contains {
                CharacterSet.controlCharacters.contains($0) || (0x2028...0x202e).contains($0.value) || (0x2066...0x2069).contains($0.value)
            }
        }
        func bounded<T: Comparable>(_ value: T?, _ range: ClosedRange<T>) -> Bool {
            value.map(range.contains) ?? true
        }
        guard updated > 0, updated < 253_402_300_800, platformRemaining.bytes <= platformDaily.bytes,
              consumptionRevision >= 0, (qualityFirst == nil) == (priorityRevision == nil), (priorityRevision ?? 0) >= 0,
              preferences.revision >= 0, label(preferences.region),
              (1...MobileTrafficAmount.maximum).contains(preferences.threshold.bytes),
              mine.count <= 8, plaza.count <= 256, leaders.count <= 10 else { return false }
        var ids = Set<String>()
        func unique(_ id: String) -> Bool {
            (2...16).contains(id.utf8.count) && id.first == "r" &&
            id.utf8.allSatisfy { (48...57).contains($0) || (97...122).contains($0) } && ids.insert(id).inserted
        }
        for relay in mine {
            guard unique(relay.id), !relay.name.isEmpty, [relay.name, relay.region, relay.carrier].allSatisfy(label),
                  bounded(relay.load, 0...1000), bounded(relay.rttUs, 1...15_000_000),
                  relay.checked >= 0, relay.concurrent >= 0, relay.revision >= 0,
                  (0..<1440).contains(relay.startMinute), (0..<1440).contains(relay.endMinute),
                  relay.registered || !relay.canProbe && !relay.shared else { return false }
        }
        for relay in plaza {
            guard unique(relay.id), !relay.nickname.isEmpty, [relay.nickname, relay.region, relay.carrier].allSatisfy(label),
                  bounded(relay.rttUs, 1...15_000_000),
                  [relay.load, relay.uptime7, relay.uptime30].allSatisfy({ bounded($0, 0...1000) }) else { return false }
        }
        return leaders.allSatisfy {
            $0.bytes.bytes > 0 && $0.alias.utf8.count == 10 && $0.alias.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
        }
    }
}
