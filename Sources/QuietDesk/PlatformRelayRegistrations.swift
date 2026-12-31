import Foundation
import QuietDeskCore

/// A listener's private and platform relays and the temporary registrations used for
/// switching nodes. All state and callback identity checks belong to the main actor.
@MainActor
final class PlatformRelayRegistrations {
    private struct Binding: Equatable {
        let owner: AccountInstallationBinding
        let port: UInt16
        // A deletion and reinstallation can arrive in one snapshot.
        let epoch: UInt64
        let platform: Bool
    }

    private let bridge: any AccountKernelBridge
    private let snapshot: () -> AccountStateSnapshot?
    private let onPeerPath: (RelayPeerPathState) -> Void
    private let onProbe: @Sendable (RelayPeerProbeSummary) -> Void
    private var binding: Binding?
    private var primary: RelayHostRegistration?
    private var primaryNode: String?
    private var primaryOnline = false
    private var startup: Task<Void, Never>?
    private var extras: [String: RelayHostRegistration] = [:]
    private var extraTasks: [String: Task<Void, Never>] = [:]
    private var owned: [AccountOwnedRelayRef: RelayHostRegistration] = [:]
    private var onlineOwned = Set<AccountOwnedRelayRef>()
    private var ownedTasks: [AccountOwnedRelayRef: Task<Void, Never>] = [:]

    var registrations: [RelayHostRegistration] {
        (primary.map { [$0] } ?? []) + Array(extras.values) + Array(owned.values)
    }

    func node(for registration: RelayHostRegistration?) -> String? {
        guard let registration else { return nil }
        if primary === registration { return primaryNode }
        if let ref = owned.first(where: { $0.value === registration })?.key { return ref.node }
        return extras.first(where: { $0.value === registration })?.key
    }

    var peerAssist: RelayPeerAssistMode {
        didSet { registrations.forEach { $0.setPeerAssistMode(peerAssist) } }
    }

    init(bridge: any AccountKernelBridge, snapshot: @escaping () -> AccountStateSnapshot?,
         peerAssist: RelayPeerAssistMode, onPeerPath: @escaping (RelayPeerPathState) -> Void,
         onProbe: @escaping @Sendable (RelayPeerProbeSummary) -> Void) {
        self.bridge = bridge
        self.snapshot = snapshot
        self.peerAssist = peerAssist
        self.onPeerPath = onPeerPath
        self.onProbe = onProbe
    }

    deinit {
        for task in ownedTasks.values { task.cancel() }
        for registration in owned.values { registration.stop() }
        startup?.cancel()
        for task in extraTasks.values { task.cancel() }
        primary?.stop()
        for registration in extras.values { registration.stop() }
    }

    func reconcile(_ state: AccountStateSnapshot?, port: UInt16?) {
        guard let owner = AccountInstallationBinding(snapshot: state), let state, let port else {
            stop()
            return
        }
        let target = Binding(owner: owner, port: port, epoch: state.relayEpoch ?? 0,
                             platform: state.server.features.platformRelay)
        let desired = state.settings.accountDirect && state.server.features.ownedRelay == true
            && !OutboundProxyRouting.required(.relay) ? Set(state.ownedHosts ?? []) : []
        guard target.platform || !desired.isEmpty else { stop(); return }
        if binding != target {
            stop()
            binding = target
        }
        reconcileOwned(desired, target)
        guard target.platform else { return }
        if startup != nil {
            if state.server.features.clientRouteSwitch == true, state.settings.accountDirect {
                for node in state.relayRequests ?? [] where node != primaryNode && extraTasks[node] == nil {
                    guard !desired.contains(where: { $0.node == node }) else { continue }
                    guard extraTasks.count < 8 else { break }
                    prepareExtra(node, target)
                }
            }
            return
        }
        startup = Task { [weak self, bridge] in
            var installed: AccountRelayRoute?
            while !Task.isCancelled {
                if installed != nil {
                    do { try await Task.sleep(for: .seconds(Int.random(in: 36...42))) }
                    catch { return }
                    guard self?.binding == target else { return }
                    if self?.primaryOnline == true { continue }
                }
                do {
                    let ticket = try await AccountIDConnection.hostTicket(through: bridge)
                    guard let self, !Task.isCancelled, self.binding == target,
                          ticket.route.deviceID == owner.installation else { return }
                    if installed == ticket.route || self.primaryOnline { continue }
                    try self.installPrimary(ticket, target)
                    installed = ticket.route
                } catch {
                    try? await Task.sleep(for: .seconds(4))
                }
            }
        }
    }

    private func reconcileOwned(_ desired: Set<AccountOwnedRelayRef>, _ target: Binding) {
        for ref in Set(ownedTasks.keys).subtracting(desired) {
            ownedTasks.removeValue(forKey: ref)?.cancel()
            onlineOwned.remove(ref)
            owned.removeValue(forKey: ref)?.stop()
            publishOwnedOffline(ref, target)
        }
        for ref in desired where ownedTasks[ref] == nil {
            extraTasks.removeValue(forKey: ref.node)?.cancel()
            if let extra = extras.removeValue(forKey: ref.node) {
                extra.stop()
                publishOffline(ref.node, target, additional: true)
            }
            ownedTasks[ref] = Task { [weak self, bridge] in
                var delay = 2
                while !Task.isCancelled {
                    do {
                        let ticket = try await AccountIDConnection.ownedHostTicket(ref, epoch: target.epoch, through: bridge)
                        guard self?.binding == target, !Task.isCancelled,
                              ticket.route.deviceID == target.owner.installation else { return }
                        try self?.installOwned(ticket, ref, target)
                        // Transport reconnects get their full grace period. Retry a
                        // stalled credential refresh only after streams have drained.
                        delay = 2
                        while !Task.isCancelled {
                            try await Task.sleep(for: .seconds(45))
                            guard self?.binding == target, let registration = self?.owned[ref] else { return }
                            if self?.onlineOwned.contains(ref) == false, await registration.stopIfIdle() {
                                if self?.owned[ref] === registration { self?.owned[ref] = nil }
                                break
                            }
                        }
                    } catch {
                        try? await Task.sleep(for: .seconds(delay))
                        delay = min(30, delay * 2)
                    }
                }
            }
        }
    }

    private func installOwned(_ ticket: AccountIDConnection.HostTicket, _ ref: AccountOwnedRelayRef,
                              _ target: Binding) throws {
        let registration = try AccountIDConnection.hostRegistration(for: ticket, localPort: target.port,
            through: bridge, peerAssist: peerAssist, owned: ref, relayEpoch: target.epoch)
        owned[ref] = registration
        registration.onPeerProbe = onProbe
        registration.onPeerPath = { [weak self, weak registration] path in
            Task { @MainActor in
                guard let registration, self?.owned[ref] === registration else { return }
                self?.onPeerPath(path)
            }
        }
        registration.onStatus = { [weak self, weak registration, bridge] status in
            Task { @MainActor in
                guard let registration, self?.owned[ref] === registration else { return }
                let online = if case .online = status { true } else { false }
                if online { self?.onlineOwned.insert(ref) } else { self?.onlineOwned.remove(ref) }
                do {
                    try await AccountIDConnection.ownedHostStatus(ref, epoch: target.epoch, online: online, through: bridge)
                } catch {
                    if self?.owned[ref] === registration { self?.onlineOwned.remove(ref) }
                }
            }
        }
        registration.start()
    }

    private func publishOwnedOffline(_ ref: AccountOwnedRelayRef, _ previous: Binding) {
        guard previous.owner == AccountInstallationBinding(snapshot: snapshot()) else { return }
        Task { [bridge] in
            try? await AccountIDConnection.ownedHostStatus(ref, epoch: previous.epoch, online: false, through: bridge)
        }
    }

    private func installPrimary(_ ticket: AccountIDConnection.HostTicket, _ target: Binding) throws {
        let node = ticket.route.node
        let registration = try AccountIDConnection.hostRegistration(for: ticket, localPort: target.port,
            through: bridge, peerAssist: peerAssist)
        // An offline registration has already had its transport resume grace.
        let retired = primary
        primary = registration
        primaryNode = node
        retired?.stop()
        registration.onStatus = { [weak self, weak registration, bridge] status in
            Task { @MainActor in
                guard let registration, self?.primary === registration else { return }
                let online = if case .online = status { true } else { false }
                self?.primaryOnline = online
                do {
                    try await AccountIDConnection.hostStatus(node: node, online: online, through: bridge,
                                                             switchable: true, relayEpoch: target.epoch, exchange: true,
                                                             idSwitch: self?.snapshot()?.server.features.idRelaySwitch == true)
                } catch {
                    if self?.primary === registration { self?.primaryOnline = false }
                }
            }
        }
        registration.onPeerProbe = onProbe
        registration.onPeerPath = { [weak self, weak registration] path in
            Task { @MainActor in
                guard let registration, self?.primary === registration else { return }
                self?.onPeerPath(path)
            }
        }
        registration.start()
    }

    private func prepareExtra(_ node: String, _ target: Binding) {
        extraTasks[node] = Task { [weak self, bridge] in
            do {
                let ticket = try await AccountIDConnection.extraHostTicket(node: node, through: bridge)
                try Task.checkCancellation()
                guard self?.binding == target, ticket.route.deviceID == target.owner.installation,
                      self?.snapshot()?.server.features.clientRouteSwitch == true,
                      let registration = try self?.installExtra(ticket, target) else { throw CancellationError() }
                // Keep handshakes and active transfers alive, then retire idle registrations.
                // Do not retain the owner across the sleep.
                while !Task.isCancelled {
                    try await Task.sleep(for: .seconds(60))
                    if await registration.stopIfIdle(grace: 20) {
                        self?.removeExtra(node, registration)
                        return
                    }
                }
            } catch {
                guard !Task.isCancelled, self?.binding == target else { return }
                try? await AccountIDConnection.hostStatus(node: node, online: false, through: bridge,
                                                          additional: true, relayEpoch: target.epoch)
                if !Task.isCancelled, self?.binding == target { self?.extraTasks[node] = nil }
            }
        }
    }

    private func installExtra(_ ticket: AccountIDConnection.HostTicket, _ target: Binding) throws -> RelayHostRegistration {
        let node = ticket.route.node
        let registration = try AccountIDConnection.hostRegistration(for: ticket, localPort: target.port,
            through: bridge, peerAssist: peerAssist, additional: true)
        extras[node] = registration
        registration.onPeerProbe = onProbe
        registration.onStatus = { [weak self, weak registration, bridge] status in
            Task { @MainActor in
                guard let registration, self?.extras[node] === registration else { return }
                if case .failed = status, await registration.stopIfIdle() {
                    self?.removeExtra(node, registration)
                    return
                }
                guard case .online = status else { return }
                do {
                    try await AccountIDConnection.hostStatus(node: node, online: true, through: bridge,
                                                             additional: true, relayEpoch: target.epoch)
                } catch {
                    if await registration.stopIfIdle() { self?.removeExtra(node, registration) }
                }
            }
        }
        registration.start()
        return registration
    }

    private func removeExtra(_ node: String, _ registration: RelayHostRegistration) {
        guard extras[node] === registration, let binding else { return }
        extraTasks.removeValue(forKey: node)?.cancel()
        extras[node] = nil
        publishOffline(node, binding, additional: true)
    }

    private func publishOffline(_ node: String, _ previous: Binding, additional: Bool) {
        guard previous.owner == AccountInstallationBinding(snapshot: snapshot()) else { return }
        Task { [bridge] in
            try? await AccountIDConnection.hostStatus(node: node, online: false, through: bridge,
                                                      additional: additional, relayEpoch: previous.epoch)
        }
    }

    func stop() {
        guard let previous = binding else { return }
        binding = nil
        for task in ownedTasks.values { task.cancel() }
        ownedTasks.removeAll()
        for (ref, registration) in owned {
            registration.stop()
            publishOwnedOffline(ref, previous)
        }
        owned.removeAll()
        onlineOwned.removeAll()
        for task in extraTasks.values { task.cancel() }
        extraTasks.removeAll()
        for (node, registration) in extras {
            registration.stop()
            publishOffline(node, previous, additional: true)
        }
        extras.removeAll()
        startup?.cancel()
        startup = nil
        primary?.stop()
        primary = nil
        primaryOnline = false
        if let node = primaryNode { publishOffline(node, previous, additional: false) }
        primaryNode = nil
    }
}
