import Foundation
import QuietDeskCore

/// The web view only gets redacted previews. The full command is copied by
/// the host on a specific user action for the current installation.
struct WorkspaceDeployment: Decodable {
    let node, command, docker, systemd: String
    let expiresAt: Int64

    func preview() throws -> RPC.Deployment {
        func redacted(_ text: String) throws -> String {
            guard let range = text.range(of: " | "), !text.contains("\n"), text.count < 4096 else {
                throw RPC.Failure.stale
            }
            return "printf '%s\\n' '••••••' | " + text[range.upperBound...]
        }
        return try .init(id: node, expires: expiresAt, docker: redacted(docker),
                         systemd: redacted(systemd), binary: redacted(command))
    }
}

@MainActor
final class WorkspaceTraffic {
    var owner: AccountInstallationBinding?
    var loginEpoch: UInt64?
    var latest: RPC.RelayHub?
    var inventory: Int64?
    var attempted = false
    var task: Task<Void, Never>?
    var deploying = false
    var issuing = false
    var deployment: WorkspaceDeployment?
    var expiry = Date.distantPast
    var warning: String?

    func forgetSecret() {
        if issuing {
            task?.cancel()
            task = nil
            issuing = false
        }
        deployment = nil
        expiry = .distantPast
    }

    func stop() {
        task?.cancel()
        forgetSecret()
    }
}

private struct CheckInRequest: Encodable {
    struct Scope: Encodable {
        let server, account, device: String
        let directoryEpoch: UInt64
    }
    let scope: Scope

    init(owner: AccountInstallationBinding, epoch: UInt64) {
        scope = Scope(server: owner.serverURL, account: owner.account.uuidString.lowercased(),
                      device: owner.installation.uuidString.lowercased(), directoryEpoch: epoch)
    }
}

private struct HubRequest: Encodable {
    var action: String
    var revision: Int64?
    var node: String?
    var region: String?
    var enabled: Bool?
    var consent: Bool?
    var threshold: String?
}

extension WorkspacePanels {
    func trafficState(_ account: AccountModel) -> RPC.TrafficState {
        let state = account.snapshot
        let current = AccountInstallationBinding(snapshot: state)
        if traffic.owner != current || traffic.loginEpoch != state?.directoryEpoch {
            traffic.stop()
            traffic = WorkspaceTraffic()
            traffic.owner = current
            traffic.loginEpoch = state?.directoryEpoch
            resetFields()
            problem = nil
            message = nil
        }
        let proxy = OutboundProxyRouting.required(.relay)
        guard let current, let state else {
            return .init(connected: false, loading: false, proxy: proxy, options: [], deploying: false)
        }
        let inventory = state.exchangeInventory
        if traffic.expiry <= Date() { traffic.deployment = nil }
        if traffic.task == nil, !traffic.attempted || traffic.inventory != inventory?.updated {
            requestHub(.init(action: "read"), account, current)
        }
        var options = (inventory?.nodes ?? []).map { node in
            RPC.AvailableRelay(id: node.id, name: node.name, catalog: .exchange, platform: node.platform,
                               enabled: node.disabled != true, peers: [])
        }
        for node in state.platformRelays ?? [] {
            let peers = state.devices.filter { !$0.isSelf && $0.relayNode == node.id }.map(\.name)
            options.append(.init(id: node.id, name: node.name, catalog: .platform, platform: true, enabled: node.enabled,
                                 region: node.region, state: node.state, registered: node.registered, peers: peers))
        }
        return .init(connected: true, loading: traffic.task != nil || account.busy, proxy: proxy,
                     group: inventory?.group, cached: inventory.map {
                        .init(updated: $0.updated, qualityFirst: $0.qualityFirst, consume: $0.consume, available: $0.available, held: $0.held)
                     }, hub: traffic.latest, options: options, deploying: traffic.deploying,
                     deployment: try? traffic.deployment?.preview(), caution: traffic.warning ?? account.actionError)
    }

    private func requestHub(_ request: HubRequest, _ account: AccountModel, _ owner: AccountInstallationBinding,
                            install: RPC.RelayInstall? = nil) {
        let slot = traffic
        slot.attempted = true
        slot.inventory = account.snapshot?.exchangeInventory?.updated
        slot.warning = nil
        slot.issuing = install != nil
        slot.task = Task { [weak self, weak account, weak slot] in
            guard let self, let account, let slot else { return }
            defer {
                if !Task.isCancelled && slot === self.traffic {
                    slot.task = nil
                    slot.issuing = false
                    self.changed?()
                }
            }
            guard !Task.isCancelled, AccountInstallationBinding(snapshot: account.snapshot) == owner,
                  account.snapshot?.directoryEpoch == slot.loginEpoch else { return }
            do {
                if let install {
                    let value: WorkspaceDeployment = try await account.bridge.call("account.enrollRelay", params: install)
                    guard !Task.isCancelled, slot === self.traffic, slot.deploying,
                          AccountInstallationBinding(snapshot: account.snapshot) == owner else { return }
                    _ = try value.preview()
                    slot.expiry = min(Date(timeIntervalSince1970: TimeInterval(value.expiresAt)), Date().addingTimeInterval(900))
                    slot.deployment = value
                } else {
                    let value: RPC.RelayHub
                    if request.action == "checkin" {
                        guard let epoch = slot.loginEpoch else { throw RPC.Failure.stale }
                        value = try await account.bridge.call("account.checkIn", params: CheckInRequest(owner: owner, epoch: epoch))
                    } else {
                        value = try await account.bridge.call("account.relayHub", params: request)
                    }
                    guard !Task.isCancelled, slot === self.traffic, account.snapshot?.directoryEpoch == slot.loginEpoch,
                          AccountInstallationBinding(snapshot: account.snapshot) == owner else { return }
                    slot.latest = value
                    if let pending = slot.deployment, value.mine.contains(where: { $0.id == pending.node }) {
                        slot.forgetSecret()
                        slot.deploying = false
                    }
                }
            } catch {
                guard !Task.isCancelled, slot === self.traffic else { return }
                slot.warning = self.t(error.localizedDescription,
                    install == nil ? "Could not update traffic or nodes. Refresh and check your permissions."
                    : "Could not issue a deployment command. Check the public address, registration limit and account permissions.")
            }
        }
    }

    func changeTraffic(_ operation: RPC.Operation, _ account: AccountModel) throws {
        guard let owner = AccountInstallationBinding(snapshot: account.snapshot), traffic.owner == owner,
              account.snapshot?.directoryEpoch == traffic.loginEpoch else { throw RPC.Failure.stale }
        if case .hideDeployment = operation, traffic.deploying {
            traffic.forgetSecret()
            traffic.deploying = false
            traffic.warning = nil
            return
        }
        guard traffic.task == nil, !account.busy else { throw RPC.Failure(code: "busy") }
        switch operation {
        case .readHub: requestHub(.init(action: "read"), account, owner)
        case .checkIn:
            guard !traffic.deploying, let offer = traffic.latest?.checkIn,
                  offer.enabled, !offer.signed, offer.reasonCode.isEmpty else { throw RPC.Failure.stale }
            requestHub(.init(action: "checkin"), account, owner)
        case .webTarget(let input): account.openWeb(section: input.section.rawValue)
        case .localRelay(let input):
            guard trafficState(account).options.contains(where: {
                $0.id == input.id && $0.catalog == input.catalog && $0.enabled != input.enabled
            }) else { throw RPC.Failure.stale }
            if input.catalog == .exchange { account.setExchangeRelayEnabled(input.id, enabled: input.enabled) }
            else { account.setPlatformRelayEnabled(input.id, enabled: input.enabled) }
        case .startDeployment where traffic.latest?.canRegister == true && !traffic.deploying:
            traffic.deploying = true
        case .deployRelay(let input) where traffic.deploying && traffic.deployment == nil && traffic.latest?.canRegister == true:
            guard !input.name.isEmpty, input.name.unicodeScalars.count <= 40, !input.name.contains(where: \.isNewline) else {
                throw RPC.Failure.invalid("name", t("请输入 1 至 40 字的名称", "Enter a name of 1–40 characters"))
            }
            guard (try? RelayEndpoint(address: input.address)) != nil else {
                throw RPC.Failure.invalid("address", t("请填写公网域名或 IP 与端口", "Enter a public host and port"))
            }
            for (key, field) in [("region", input.region), ("carrier", input.carrier)] {
                guard field.unicodeScalars.count <= 32, field.allSatisfy({ $0.isLetter || $0.isNumber || "-_ ·".contains($0) }) else {
                    throw RPC.Failure.invalid(key, t("仅使用文字、数字、空格或 - _ ·", "Use letters, numbers, spaces or - _ ·"))
                }
            }
            requestHub(.init(action: "enroll"), account, owner, install: input)
        case .copyDeployment(let request) where traffic.deploying:
            guard let value = traffic.deployment, value.node == request.id, traffic.expiry > Date() else { throw RPC.Failure.stale }
            switch request.method {
            case .binary: copy(value.command)
            case .docker: copy(value.docker)
            case .systemd: copy(value.systemd)
            }
        default:
            guard let hub = traffic.latest, !traffic.deploying else { throw RPC.Failure.stale }
            requestHub(try hubChange(operation, hub), account, owner)
        }
    }

    private func hubChange(_ operation: RPC.Operation, _ hub: RPC.RelayHub) throws -> HubRequest {
        let prefs = hub.preferences
        switch operation {
        case .changePriority(let value) where value.revision >= 0 && value.revision == hub.priorityRevision
            && hub.qualityFirst == !value.enabled:
            return .init(action: "priority", revision: value.revision, enabled: value.enabled)
        case .changeConsume(let value) where value.revision == hub.consumptionRevision && value.enabled != hub.consume
            && (!value.enabled || (hub.canConsume && value.consent)):
            return .init(action: "consume", revision: value.revision, enabled: value.enabled, consent: value.consent)
        case .changeGuard(let value) where value.revision == prefs.revision:
            guard let threshold = Int64(value.threshold), (1...1_099_511_627_776).contains(threshold) else {
                throw RPC.Failure.invalid("threshold", t("请设置不超过 1024 GB 的正数", "Use a positive size up to 1024 GB"))
            }
            return .init(action: "guard", revision: value.revision, enabled: value.ownOnly, threshold: String(threshold))
        case .preferRegion(let value) where value.revision == prefs.revision:
            guard value.region.isEmpty || hub.plaza.contains(where: { $0.region == value.region }) else { throw RPC.Failure.stale }
            return .init(action: "region", revision: value.revision, region: value.region)
        case .favoriteRelay(let value) where value.revision == prefs.revision:
            guard hub.plaza.contains(where: { $0.id == value.id && $0.favorite != value.enabled }) else { throw RPC.Failure.stale }
            return .init(action: "favorite", revision: value.revision, node: value.id, enabled: value.enabled)
        case .publishRelay(let value):
            guard let node = hub.mine.first(where: { $0.id == value.id && $0.revision == value.revision }),
                  node.registered, node.shared != value.enabled, value.enabled == value.consent,
                  !value.enabled || (hub.canShare && node.state != .blocked) else { throw RPC.Failure.stale }
            return .init(action: "share", revision: value.revision, node: value.id, enabled: value.enabled, consent: value.consent)
        case .probeRelay(let value):
            guard hub.mine.contains(where: { $0.id == value.id && $0.revision == value.revision && $0.canProbe }) else { throw RPC.Failure.stale }
            return .init(action: "check", revision: value.revision, node: value.id)
        default: throw RPC.Failure.stale
        }
    }
}
