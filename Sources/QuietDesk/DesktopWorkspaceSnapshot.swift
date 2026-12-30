import Foundation
import QuietDeskCore

/// A positive list of display fields. Never add a Codable connection, login
/// response, invitation or Keychain value directly to this projection.
struct WorkspaceReply: Encodable {
    let id: UInt64
    let state: WorkspaceSnapshot?
    let update: WorkspaceUpdate?
    let error: RPC.Failure?
    var rows: RPC.FileBlock?
}

struct WorkspaceSnapshot: Encodable {
    struct Notice: Encodable, Equatable { let id, source, text: String }
    struct Device: Encodable, Equatable {
        let id, name, endpoint: String
        let platform: String?
        let source: String
        let online: Bool?
        let favorite, connectable, files: Bool
        let keywords: [String]
    }
    struct Session: Encodable, Equatable {
        let id, title, status: String
    }
    struct Sharing: Encodable, Equatable {
        let active, working: Bool
        let port: UInt16?
        let addresses: [String]
        let capture, control: Bool
        let viewers: [String]
    }
    struct Setting: Encodable, Equatable {
        let key: String
        let value: Bool
        var effective: Bool?
    }

    var revision: UInt64 = 0
    let platform = "mac"
    let language, version: String
    let build: Int
    let computer: String
    let account: String?
    let signedIn: Bool
    let devices: [Device]
    let sessions: [Session]
    let sharing: Sharing
    let preferences: [Setting]
    let pages: [String]
    let busy: Bool
    let notice: Notice?
    var document: RPC.Document?
}

extension DesktopWorkspace {
    func savedID(_ record: ConnectionRecord) -> String { "s:" + record.id.uuidString }

    // Scope actions to the account and the exact representative shown to the
    // user. A paired Windows service must never silently replace a desktop.
    func peerID(_ peer: AccountPeerState, _ state: AccountStateSnapshot) -> String {
        "a:\(state.account?.id.uuidString ?? ""):\(state.device.uuid.uuidString):\(peer.id.uuidString)"
    }

    func devices(_ models: DeskModels, account: AccountStateSnapshot?) -> [WorkspaceSnapshot.Device] {
        var result: [WorkspaceSnapshot.Device] = []
        var known = Set<UUID>()
        if let account {
            let book = models.services.account.addressBook
            let peers = account.devices.filter { !$0.isSelf }
            for peer in peers {
                known.insert(peer.uuid)
                if let id = peer.nativeDeviceID ?? models.services.nativeID(forAccountPeer: peer.uuid) { known.insert(id) }
            }
            for peer in book.ordered(peers) where peer.representedBy == nil {
                let enabled = account.phase == .loggedIn && peer.status == .connectable
                let pinned = book.value(peer.bookReference)?.pinned == true
                let personalTags = book.value(peer.bookReference)?.tags ?? []
                let terms = [peer.name, peer.model, String(peer.nid)] + personalTags
                result.append(.init(id: peerID(peer, account), name: book.title(peer), endpoint: "ID \(peer.nid)",
                                    platform: peer.platform, source: "account", online: peer.online || peer.status == .connectable,
                                    favorite: pinned, connectable: enabled, files: enabled, keywords: terms))
            }
        }
        for record in models.arrangedConnections {
            if let id = record.deviceID, known.contains(id) { continue }
            let endpoint: String
            if let relay = record.relay {
                endpoint = QuietDeskText.text("中继") + " · " + relay.deviceID.uuidString.prefix(8)
            } else if record.address.contains("://") || record.address.contains("@") {
                endpoint = QuietDeskText.text("已保存")
            } else {
                let address = record.address
                endpoint = address.contains(":") ? "[\(address)]:\(record.port)" : "\(address):\(record.port)"
            }
            result.append(.init(id: savedID(record), name: record.displayName, endpoint: endpoint,
                                platform: nil, source: "saved", online: nil, favorite: record.favorite == true,
                                connectable: true, files: true, keywords: ConnectionEntryPresentation.searchTerms(record, relayNodeNames: models.viewer.relayNodeNames)))
        }
        return result
    }

    func snapshot(_ models: DeskModels, _ updates: UpdateController) -> WorkspaceSnapshot {
        let account = models.services.account
        let state = account.isLoggedIn ? account.snapshot : nil
        let viewer = models.viewer
        let host = models.host
        var pages = ["devices", "newConnection", "byId", "sharing", "relay", "mappings",
                     "benchmark", "account", "files", "settings", "history", "proxy", "permissions", "quality"]
        if state?.phase == .loggedIn {
            pages += ["access", "wall"]
            if state?.server.features.temporaryAssist == true { pages.append("assistance") }
            if state?.idConnect != nil { pages.append("identity") }
        }
        pages.append("lines")
        if updates.enabled { pages.append("updates") }
        return WorkspaceSnapshot(
            language: Bundle.main.preferredLocalizations.first ?? "zh-Hans", version: updates.currentVersion,
            build: updates.currentBuild, computer: Host.current().localizedName ?? "Mac",
            account: state?.account?.displayName, signedIn: account.isLoggedIn,
            devices: devices(models, account: state),
            sessions: models.activeSessionSummaries.map {
                .init(id: $0.id.uuidString, title: $0.title, status: $0.statusLabel)
            },
            sharing: .init(active: host.active, working: host.working, port: host.activeHostListenerPort ?? UInt16(host.hostPort),
                           addresses: ConnectionInvitation.localAddresses(), capture: host.localScreenRecording, control: host.localAccessibility,
                           viewers: host.inboundSessionRows.map { $0.name + " · " + $0.status(english: panels.english) }),
            preferences: [
                .init(key: "autoReconnect", value: viewer.autoReconnect),
                .init(key: "defaultViewOnly", value: viewer.viewerViewOnlyLock),
                .init(key: "networkHud", value: UserDefaults.standard.object(forKey: "sessionFloatingStatusHUD") as? Bool ?? true),
                .init(key: "clipboard", value: viewer.clipboardEnabled),
                .init(key: "systemShortcuts", value: viewer.sendSystemShortcutsToRemote),
                .init(key: "capsLock", value: viewer.capsLockEnabled, effective: viewer.capsLockRunning),
                .init(key: "mediaTcpOnly", value: viewer.mediaTCPOnly),
                .init(key: "diagnostics", value: viewer.connectionDiagnosticsEnabled),
            ],
            pages: pages,
            busy: viewer.isRunningRouteBenchmark || viewer.active || viewer.working || models.mainWindow?.attachedSheet != nil,
            notice: currentNotice(models, updates), document: panels.document(models, updates)
        )
    }
}
