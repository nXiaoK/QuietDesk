import Foundation

public enum AccountPhase: String, Codable, Sendable {
    case loggedOut, loggingIn, loggedIn, suspended
}

public enum AccountLoginStage: String, Codable, Sendable {
    case idle, working, deviceCode, waitingApproval, failed, unknown

    public init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        self = Self(rawValue: try container.decode(String.self)) ?? .unknown
    }
}

public enum AccountDeviceStatus: String, Codable, Sendable {
    case connectable, notSharing, offline, needsUpgrade, viewerOnly

    public var title: String {
        switch self {
        case .connectable: "可连接"
        case .notSharing: "未开启共享"
        case .offline: "离线"
        case .needsUpgrade: "对端需升级"
        case .viewerOnly: "仅主控设备"
        }
    }

    public var connectionMessage: String {
        self == .needsUpgrade ? "对端需升级，可改用配对码连接。" : title
    }
}

public struct AccountServerFeatures: Codable, Equatable, Sendable {
    public let platformNetwork: Bool
    public let platformRelayList: Bool?
    public let platformRelay: Bool
    public let clientRouteSwitch: Bool?
    public let idConnect: Bool
    public let personalLines: Bool
    public let publicNodeSelection: Bool?
    public let reports: Bool?
    public let mailConfigured: Bool?
    public let temporaryAssist: Bool?
    public let addressBook: Bool?
    public let sessionNotes: Bool?
    public let wakeRelay: Bool?
    public let browserHost: Bool?
    public let publicDirect: Bool?
    public let clientIncidents: Bool?
    public let connectionReports: Bool?
    public let windowsBootCheck: Bool?

    public init(platformNetwork: Bool = false, platformRelay: Bool = false, idConnect: Bool = false,
                personalLines: Bool = false, publicNodeSelection: Bool? = nil, reports: Bool? = nil,
                mailConfigured: Bool? = nil, temporaryAssist: Bool? = nil, browserHost: Bool? = nil,
                addressBook: Bool? = nil, wakeRelay: Bool? = nil, sessionNotes: Bool? = nil, publicDirect: Bool? = nil,
                clientRouteSwitch: Bool? = nil, clientIncidents: Bool? = nil, windowsBootCheck: Bool? = nil,
                platformRelayList: Bool? = nil, connectionReports: Bool? = nil) {
        self.platformRelayList = platformRelayList
        self.platformNetwork = platformNetwork
        self.platformRelay = platformRelay
        self.clientRouteSwitch = clientRouteSwitch
        self.idConnect = idConnect
        self.personalLines = personalLines
        self.publicNodeSelection = publicNodeSelection
        self.reports = reports
        self.mailConfigured = mailConfigured
        self.temporaryAssist = temporaryAssist
        self.addressBook = addressBook
        self.sessionNotes = sessionNotes
        self.wakeRelay = wakeRelay
        self.browserHost = browserHost
        self.publicDirect = publicDirect
        self.clientIncidents = clientIncidents
        self.connectionReports = connectionReports
        self.windowsBootCheck = windowsBootCheck
    }
}

public struct AccountServerState: Codable, Equatable, Sendable {
    public let url: String
    public let name: String
    public let reachable: Bool
    public let pinned: Bool
    public let registration: String
    public let webURL: String
    public let features: AccountServerFeatures

    public var mailUnavailableMessage: String? {
        reachable && features.mailConfigured == false ? "邮件服务未配置，无法发送验证码或重置邮件。" : nil
    }

    public init(url: String = "", name: String = "", reachable: Bool = false, pinned: Bool = false,
                registration: String = "", webURL: String = "", features: AccountServerFeatures = .init()) {
        self.url = url
        self.name = name
        self.reachable = reachable
        self.pinned = pinned
        self.registration = registration
        self.webURL = webURL
        self.features = features
    }
}

public struct AccountLoginState: Codable, Equatable, Sendable {
    public let stage: AccountLoginStage
    public let userCode: String
    public let expiresAt: Int64
    public let error: AccountKernelError?
    public let message: String?
    public let webURL: String?

    public init(stage: AccountLoginStage = .idle, userCode: String = "", expiresAt: Int64 = 0,
                error: AccountKernelError? = nil, message: String? = nil, webURL: String? = nil) {
        self.stage = stage
        self.userCode = userCode
        self.expiresAt = expiresAt
        self.error = error
        self.message = message
        self.webURL = webURL
    }
}

public struct AccountProfileState: Codable, Equatable, Sendable {
    public let id: UUID
    public let username: String
    public let displayName: String

    public init(id: UUID, username: String, displayName: String) {
        self.id = id
        self.username = username
        self.displayName = displayName
    }
}

public struct AccountLocalDeviceState: Codable, Equatable, Sendable {
    public let uuid: UUID
    public let nid: Int
    public let name: String
    public let certExp: Int64

    public init(uuid: UUID, nid: Int = 0, name: String, certExp: Int64 = 0) {
        self.uuid = uuid
        self.nid = nid
        self.name = name
        self.certExp = certExp
    }
}

public struct AccountLineState: Codable, Equatable, Identifiable, Sendable {
    public enum Phase: String, Codable, Sendable {
        case disabled, starting, needsLogin, needsApproval, running, unavailable, error
    }

    public let id: String
    public let kind: String
    public let name: String
    public let nodeID: String?
    public let enrollment: String
    public let enabled: Bool
    public let state: Phase
    public let ip: String
    public let authURL: String
    public let message: String
    public let peers: Int
    public let latencyMs: Int?
    public let controlURL: String?
    public let credentialExpiresAt: Int64?

    public init(id: String, kind: String, name: String, nodeID: String? = nil, enrollment: String, enabled: Bool,
                state: Phase, ip: String = "", authURL: String = "", message: String = "", peers: Int = 0,
                latencyMs: Int? = nil, controlURL: String? = nil, credentialExpiresAt: Int64? = nil) {
        self.id = id
        self.kind = kind
        self.name = name
        self.nodeID = nodeID
        self.enrollment = enrollment
        self.enabled = enabled
        self.state = state
        self.ip = ip
        self.authURL = authURL
        self.message = message
        self.peers = peers
        self.latencyMs = latencyMs
        self.controlURL = controlURL
        self.credentialExpiresAt = credentialExpiresAt
    }
}

public struct AccountPublicNetworkState: Codable, Equatable, Sendable {
    public let mode: String
    public let fixedNodeID: String?
    public let override: Bool
    public let serverMode: String
    public let serverFixedNodeID: String?
    public let allowClientOverride: Bool

    public init(mode: String = "auto", fixedNodeID: String? = nil, override: Bool = false,
                serverMode: String = "auto", serverFixedNodeID: String? = nil, allowClientOverride: Bool = true) {
        self.mode = mode
        self.fixedNodeID = fixedNodeID
        self.override = override
        self.serverMode = serverMode
        self.serverFixedNodeID = serverFixedNodeID
        self.allowClientOverride = allowClientOverride
    }
}

public struct AccountPeerState: Codable, Equatable, Identifiable, Sendable {
    public let uuid: UUID
    public struct ManagedMachine: Codable, Equatable, Sendable {
        public let id: UUID
        public let onlineRole: String?
        public let lastSeen: Int64?
        public let onlineUntil: Int64?
        public let version: Int64?

        public init(id: UUID, onlineRole: String?, lastSeen: Int64? = nil, onlineUntil: Int64? = nil, version: Int64? = nil) {
            self.id = id
            self.onlineRole = onlineRole
            self.lastSeen = lastSeen
            self.onlineUntil = onlineUntil
            self.version = version
        }
    }

    /// Signed agent presence is independent of the user desktop and can never authorize a session.
    public func windowsServiceExpiry(at now: Date) -> Date? {
        guard !isSelf, platform.lowercased() == "windows", let machine = managedMachine,
              machine.id != UUID(uuidString: "00000000-0000-0000-0000-000000000000"),
              machine.onlineRole == "agent", let seen = machine.lastSeen, let end = machine.onlineUntil,
              seen > 0, seen < end, end - seen <= 90,
              Double(seen) <= now.timeIntervalSince1970, now.timeIntervalSince1970 < Double(end) else { return nil }
        return Date(timeIntervalSince1970: Double(end))
    }

    public let managedMachine: ManagedMachine?
    public let nativeDeviceID: UUID?
    /// Presentation only. Explicit connections and credentials always use the original UUID.
    public let representedBy: UUID?
    public let windowsUnattended: Bool?
    public let nid: Int
    public let name: String
    public let platform: String
    public let model: String
    public let appVersion: String
    public let isSelf: Bool
    public let online: Bool
    public let lastSeen: Int64
    public let status: AccountDeviceStatus
    public let relayNode: String?
    public let relaySwitchable: Bool?
    /// The device advertises `dial-back1`: asked over an authenticated route, it dials this viewer's public endpoint.
    public let dialBack: Bool?

    public var id: UUID { uuid }

    private enum CodingKeys: String, CodingKey {
        case uuid, nativeDeviceID, managedMachine, nid, name, platform, model, appVersion, online, lastSeen, status
        case representedBy, windowsUnattended
        case relaySwitchable, dialBack, relayNode
        case isSelf = "self"
    }

    public init(uuid: UUID, nid: Int, name: String, platform: String, model: String = "",
                appVersion: String = "", isSelf: Bool = false, online: Bool, lastSeen: Int64 = 0,
                status: AccountDeviceStatus, nativeDeviceID: UUID? = nil, managedMachine: ManagedMachine? = nil,
                relaySwitchable: Bool? = nil, dialBack: Bool? = nil, relayNode: String? = nil,
                representedBy: UUID? = nil, windowsUnattended: Bool? = nil) {
        self.representedBy = representedBy
        self.windowsUnattended = windowsUnattended
        self.relayNode = relayNode
        self.uuid = uuid
        self.nativeDeviceID = nativeDeviceID
        self.managedMachine = managedMachine
        self.nid = nid
        self.name = name
        self.platform = platform
        self.model = model
        self.appVersion = appVersion
        self.isSelf = isSelf
        self.online = online
        self.lastSeen = lastSeen
        self.status = status
        self.relaySwitchable = relaySwitchable
        self.dialBack = dialBack
    }

    public var bookReference: AccountDeviceReference { .init(.personal, uuid) }

    public func matchesSavedDeviceID(_ value: UUID?) -> Bool {
        guard let value else { return false }
        return value == uuid || value == nativeDeviceID
    }
}

public struct AccountSettingsState: Codable, Equatable, Sendable {
    public let accountDirect: Bool
    public let confirmAccountDirect: Bool

    public init(accountDirect: Bool = true, confirmAccountDirect: Bool = false) {
        self.accountDirect = accountDirect
        self.confirmAccountDirect = confirmAccountDirect
    }
}

public struct AccountNoticeState: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let type: String
    public let text: String
    public let at: Int64
    public let line: String?

    public init(id: String, type: String, text: String, at: Int64, line: String? = nil) {
        self.id = id
        self.type = type
        self.text = text
        self.at = at
        self.line = line
    }
}

public struct AccountPlatformRelayState: Codable, Equatable, Identifiable, Sendable {
    public let id: String
    public let name: String
    public let region: String?
    public let state: String
    public let enabled: Bool
    public let registered: Bool?

    public init(id: String, name: String, region: String? = nil, state: String, enabled: Bool, registered: Bool? = nil) {
        self.id = id
        self.name = name
        self.region = region
        self.state = state
        self.enabled = enabled
        self.registered = registered
    }
}

public struct AccountStateSnapshot: Codable, Equatable, Sendable {
    /// Keep a selected computer in view as sharing changes between Windows hosts.
    public func connectionListPeer(for selection: UUID?) -> AccountPeerState? {
        guard let selection, let peer = devices.first(where: { $0.id == selection && !$0.isSelf }) else { return nil }
        guard let id = peer.representedBy else { return peer }
        return devices.first { $0.id == id && !$0.isSelf && $0.representedBy == nil }
    }

    public func allowsRelaySwitch(toDevice uuid: UUID) -> Bool {
        phase == .loggedIn && server.features.platformRelay && server.features.clientRouteSwitch == true &&
            devices.contains { $0.uuid == uuid && !$0.isSelf && $0.status == .connectable && $0.relaySwitchable == true }
    }

    public let rev: UInt64
    public let directoryEpoch: UInt64?
    public let telemetryRevision: String?
    public let connectionReportRevision: String?
    public let phase: AccountPhase
    public let server: AccountServerState
    public let login: AccountLoginState
    public let account: AccountProfileState?
    public let device: AccountLocalDeviceState
    public let lines: [AccountLineState]
    public let publicNetwork: AccountPublicNetworkState?
    public let devices: [AccountPeerState]
    public let settings: AccountSettingsState
    public let revoked: [UUID]
    public let notices: [AccountNoticeState]
    public let idConnect: AccountIDConnectState?
    public let endedSessions: [String]?
    public let relayConfigs: [AccountRelayConfig]?
    public let relayEpoch: UInt64?
    public let platformRelays: [AccountPlatformRelayState]?
    public let relayRequests: [String]?
    private let revokedAt: [String: Int64]?

    public init(rev: UInt64, phase: AccountPhase, server: AccountServerState = .init(),
                login: AccountLoginState = .init(), account: AccountProfileState? = nil,
                device: AccountLocalDeviceState, lines: [AccountLineState] = [],
                publicNetwork: AccountPublicNetworkState? = nil, devices: [AccountPeerState] = [],
                settings: AccountSettingsState = .init(), revoked: [UUID] = [], notices: [AccountNoticeState] = [],
                revokedAt: [String: Int64]? = nil, idConnect: AccountIDConnectState? = nil,
                endedSessions: [String]? = nil, relayConfigs: [AccountRelayConfig]? = nil, directoryEpoch: UInt64? = nil,
                relayRequests: [String]? = nil, telemetryRevision: String? = nil, relayEpoch: UInt64? = nil,
                platformRelays: [AccountPlatformRelayState]? = nil, connectionReportRevision: String? = nil) {
        self.platformRelays = platformRelays
        self.rev = rev
        self.directoryEpoch = directoryEpoch
        self.telemetryRevision = telemetryRevision
        self.connectionReportRevision = connectionReportRevision
        self.phase = phase
        self.server = server
        self.login = login
        self.account = account
        self.device = device
        self.lines = lines
        self.publicNetwork = publicNetwork
        self.devices = devices
        self.settings = settings
        self.revoked = revoked
        self.notices = notices
        self.revokedAt = revokedAt
        self.idConnect = idConnect
        self.endedSessions = endedSessions
        self.relayConfigs = relayConfigs
        self.relayEpoch = relayEpoch
        self.relayRequests = relayRequests
    }

    public var revocationCutoffs: [UUID: Int64] {
        if let revokedAt {
            return revokedAt.reduce(into: [:]) { result, entry in
                if let uuid = UUID(uuidString: entry.key) { result[uuid] = entry.value }
            }
        }
        return revoked.reduce(into: [:]) { $0[$1] = 1 }
    }

    public func revocations(newerThan previous: [UUID: Int64]) -> Set<UUID> {
        Set(revocationCutoffs.compactMap { $0.value > (previous[$0.key] ?? 0) ? $0.key : nil })
    }
}

public struct AccountStateParameters: Encodable, Sendable {
    public let since: UInt64?

    public init(since: UInt64? = nil) {
        self.since = since
    }
}

public enum AccountStateUpdate: Decodable, Equatable, Sendable {
    case changed(AccountStateSnapshot)
    case unchanged(rev: UInt64)

    private enum CodingKeys: String, CodingKey { case rev, unchanged }

    public init(from decoder: any Decoder) throws {
        let header = try decoder.container(keyedBy: CodingKeys.self)
        if try header.decodeIfPresent(Bool.self, forKey: .unchanged) == true {
            self = try .unchanged(rev: header.decode(UInt64.self, forKey: .rev))
        } else {
            self = try .changed(AccountStateSnapshot(from: decoder))
        }
    }
}
