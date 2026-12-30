import Foundation
import QuietDeskCore

/// A listener's primary account relay and the temporary registrations used for
/// switching nodes. All state and callback identity checks belong to the main actor.
@MainActor
final class PlatformRelayRegistrations {
    private struct Binding: Equatable {
        let owner: AccountInstallationBinding
        let port: UInt16
        // A deletion and reinstallation can arrive in one snapshot.
        let epoch: UInt64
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
    var registrations: [RelayHostRegistration] {
        (primary.map { [$0] } ?? []) + Array(extras.values)
    }

    func node(for registration: RelayHostRegistration?) -> String? {
        guard let registration else { return nil }
        if primary === registration { return primaryNode }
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
        startup?.cancel()
        for task in extraTasks.values { task.cancel() }
        primary?.stop()
        for registration in extras.values { registration.stop() }
    }

    func reconcile(_ state: AccountStateSnapshot?, port: UInt16?) {
        guard let owner = AccountInstallationBinding(snapshot: state), let state,
              state.server.features.platformRelay, let port else {
            stop()
            return
        }
        let target = Binding(owner: owner, port: port, epoch: state.relayEpoch ?? 0)
        if binding == target {
            if state.server.features.clientRouteSwitch == true, state.settings.accountDirect {
                for node in state.relayRequests ?? [] where node != primaryNode && extraTasks[node] == nil {
                    guard extraTasks.count < 8 else { break }
                    prepareExtra(node, target)
                }
            }
            return
        }
        stop()
        binding = target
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
