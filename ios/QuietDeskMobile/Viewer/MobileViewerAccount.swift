import Combine
import Foundation
import QuietDeskCore
#if os(iOS)
import UIKit
#endif

extension MobileViewerSession {
    var switchablePlatformNode: String? {
        guard phase == .connected, !remoteApplications.scoped, !isBackgrounded, hostUpdateRestartStartedAt == nil,
              relaySwitchAllowed, let route = activeAccountRoute, route.offer == nil, route.credential.scope == .full,
              route.kind == .relay, accountTargetID == route.target.uuid,
              account?.snapshot?.allowsRelaySwitch(toDevice: route.target.uuid) == true else { return nil }
        return route.relayNode
    }

    var relayMenuScope: MobileRelayMenu.Scope? {
        guard let current = switchablePlatformNode, let route = activeAccountRoute,
              let login = MobileHubScope(account?.snapshot), MobileAccountMembership(account?.snapshot) == route.membership else { return nil }
        return .init(attempt: attemptGeneration, login: login, current: current, peer: route.target.uuid, nid: route.target.nid)
    }

    func relayMenu() async throws -> MobileRelayMenu {
        guard let account, let scope = relayMenuScope else { throw CancellationError() }
        let nodes = try await AccountIDConnection.relayNodes(for: scope.peer, through: account)
        guard !Task.isCancelled, scope == relayMenuScope else { throw CancellationError() }
        return try MobileRelayMenu(scope: scope, nodes: nodes)
    }

    func switchPlatformRelay(to choice: MobileRelayMenu.Choice, in menu: MobileRelayMenu, unattendedPIN: String) async throws {
        guard let account, let original = activeAccountRoute, let scope = relayMenuScope, menu.scope == scope,
              scope.current != choice.id, menu.choices.contains(choice), target != nil else { throw CancellationError() }
        let route = try await account.openRoute(to: scope.peer, reuse: false, unattendedPIN: unattendedPIN,
            onProxy: { _ in }, requireProxy: accountRequiresProxy, selectedRelay: choice.selection)
        guard !Task.isCancelled, activeAccountRoute === original, relayMenuScope == scope,
              route.relayNode == choice.id, route.controlPath == choice.selection.path, route.target.nid == scope.nid,
              route.target.uuid == scope.peer, route.membership == original.membership else {
            route.close()
            throw CancellationError()
        }
        if let scope = route.desktop?.proxyScope, !OutboundProxyRouting.required(scope) {
            route.close()
            throw OutboundProxy.Failure.configuration
        }
        releaseAllInputs()
        restoreRelayNode = MobileRelaySelection(id: scope.current, peer: scope.peer, nid: scope.nid, path: original.controlPath)
        selectedRelayNode = choice.selection
        dialAttempt(attemptNumber: 1) {
            try account.validate(route)
            return route
        }
    }

    func refreshAccountLinePath() {
        let now = SessionClock.uptime
        guard let route = activeAccountRoute, let exchange = route.exchange, !isBackgrounded,
              usageProbe == nil, now >= nextAccountLinePathProbe else { return }
        nextAccountLinePathProbe = now + 1
        usageProbe = Task { @MainActor [weak self, weak route] in
            let receipt = await exchange.sample()
            guard !Task.isCancelled, let self, let route, activeAccountRoute === route else { return }
            usageProbe = nil
            if exchangeUsage != receipt.usage { exchangeUsage = receipt.usage }
            if let warning = receipt.warning { relayBudgetWarning = warning }
        }
    }

    func dialAccount(target: Target, generation: UInt64, unattendedPIN: String) {
        let secret = idSecret
        idSecret = nil
        guard let account, account.snapshot?.phase == .loggedIn else {
            transition(to: .ended(reason: account?.snapshot?.phase == .suspended ? "账号已停用" : "请先登录账号"))
            return
        }
        if let bound = sessionMembership, MobileAccountMembership(account.snapshot) != bound {
            stopInternal(reason: "账号状态已更改，请重新发起连接。", resetTarget: true)
            return
        }
        sessionMembership = MobileAccountMembership(account.snapshot)
        let address = idAddress
        let directoryID = accountTargetID ?? (address == nil ? target.accountDeviceID ?? (try? AccountAddress.parsed(target.host)).flatMap { parsed in
            account.snapshot?.devices.first(where: { $0.nid == parsed.nid })?.uuid
        } : nil)
        guard address != nil || directoryID != nil else {
            transition(to: .ended(reason: "未在本账号目录中找到该设备"))
            return
        }

        accountTargetID = directoryID
        if accountObservation == nil {
            knownAccountRevocations = account.snapshot?.revocationCutoffs ?? [:]
            accountObservation = account.$snapshot.sink { [weak self] state in
                Task { @MainActor [weak self] in self?.handleAccountState(state) }
            }
        }
        usingRelayTransport = false
        sessionPairingKey = nil
        mediaPathLabel = "正在建立账号连接…"
        let approval = secret == nil ? (target.recordID ?? savedIDRecordID).flatMap { store?.loadIDApproval(for: $0) } : nil
        let waitForHost: @Sendable () async -> Void = { @MainActor [weak self] in
            guard let self, self.attemptGeneration == generation else { return }
            self.awaitingIDConfirmation = true
        }
        let requireProxy = accountRequiresProxy
        if let directoryID, account.snapshot?.allowsRelaySwitch(toDevice: directoryID) != true { selectedRelayNode = nil }
        let selected = selectedRelayNode
        let onProxy: @MainActor (UUID) -> Void = { [weak self] device in
            guard let self, !Task.isCancelled else { return }
            self.accountTargetID = device
            self.accountRequiresProxy = true
        }
        openAccountRoute(target: target, generation: generation) {
            if let directoryID {
                return try await account.openRoute(to: directoryID, reuse: unattendedPIN.isEmpty, unattendedPIN: unattendedPIN,
                                                   onProxy: onProxy, requireProxy: requireProxy, selectedRelay: selected)
            }
            if let address {
                return try await account.openIDRoute(to: address, secret: secret, approval: approval,
                                                     onAwaitingHostResult: waitForHost, onProxy: onProxy,
                                                     requireProxy: requireProxy)
            }
            throw CancellationError()
        }
    }

    func openAccountRoute(target: Target, generation: UInt64,
                                  open: @escaping @MainActor () async throws -> MobileAccountRoute) {
        accountTask = Task { @MainActor [weak self] in
            do {
                let route = try await open()
                guard let self, self.attemptGeneration == generation, !Task.isCancelled else {
                    route.close()
                    return
                }
                self.accountTask = nil
                self.awaitingIDConfirmation = false
                if let desktop = route.desktop, let scope = desktop.proxyScope {
                    guard OutboundProxyRouting.required(scope) else {
                        route.close()
                        throw OutboundProxy.Failure.configuration
                    }
                    self.accountRequiresProxy = true
                }
                self.activeAccountRoute = route
                self.relaySwitchAllowed = self.account?.snapshot?.allowsRelaySwitch(toDevice: route.target.uuid) == true
                self.accountRouteSelectionReason = route.desktop?.reason
                if route.offer == nil { self.accountTargetID = route.target.uuid }
                self.accountLineLabel = route.lineName
                self.sessionPairingKey = route.credential.pairingKey
                self.relayBridge = route.relayBridge
                self.usingRelayTransport = route.kind == .relay
                // Configure the bridge before the first DTLS packet opens its UDP lease, including
                // after credential refresh, route fallback and an explicit platform node switch.
                if let desktop = route.desktop {
                    route.relayBridge?.setPeerAssistMode(desktop.relayAssist(target.relayPeerAssist,
                        viewerUDP: target.udpEnabled, routeUDP: route.udpEnabled))
                }
                if let bridge = route.relayBridge { self.bindRelayPath(bridge, generation: generation) }
                let timeout = route.reusedCredential ? min(3.5, target.handshakeTimeout) : target.handshakeTimeout
                self.beginPeerConnection(host: route.endpoint.host, port: route.endpoint.port,
                                         direct: route.isDirect,
                                         handshakeTimeout: timeout, target: target, generation: generation)
            } catch {
                guard let self, self.attemptGeneration == generation, !Task.isCancelled else { return }
                self.accountTask = nil
                self.awaitingIDConfirmation = false
                if let challenge = error as? MobileUnattendedPINRequired {
                    self.accountTargetID = challenge.device
                    self.transition(to: .awaitingUnattendedPIN(incorrect: challenge.incorrect))
                    return
                }
                let kernelError = error as? AccountKernelError
                if self.selectedRelayNode != nil, kernelError?.code == "no_route", target.autoReconnect,
                   self.accountSessionPreviouslyEstablished {
                    self.selectedRelayNode = nil
                    self.scheduleReconnect(reason: error.localizedDescription, hadEstablishedSession: true, peerRetryable: true)
                    return
                }
                let awaitingHostUpdate = self.hostUpdateRestartStartedAt.map {
                    HostUpdateRestartNotice.reconnectDelay(startedAt: $0, now: SessionClock.uptime) != nil
                } ?? false
                if (self.accountSessionPreviouslyEstablished && kernelError?.code == "network")
                    || (awaitingHostUpdate && HostUpdateRestartNotice.shouldRetryAccountSetupError(error)) {
                    self.scheduleReconnect(reason: error.localizedDescription, hadEstablishedSession: true, peerRetryable: true)
                } else {
                    if error is MobileIDCodeRequired || kernelError?.code == "bad_secret" {
                        self.needsIDCode = true
                    }
                    self.reportReason = self.needsIDCode ? .auth : .classify(error)
                    self.transition(to: .ended(reason: error.localizedDescription))
                }
            }
        }
    }

    private func handleAccountState(_ state: AccountStateSnapshot?) {
        if let review = fileReview, review.channel.login != MobileHubScope(state) { invalidateFileAccess() }
        let allowed = accountTargetID.map { state?.allowsRelaySwitch(toDevice: $0) == true } ?? false
        if relaySwitchAllowed != allowed { relaySwitchAllowed = allowed }
        guard let state else { return }
        if state.phase == .loggedOut {
            stopInternal(reason: "此设备已被移出账号，需要重新登录。", resetTarget: true)
        } else if state.phase == .suspended {
            stopInternal(reason: "账号已停用", resetTarget: true)
        } else if let sessionMembership, MobileAccountMembership(state) != sessionMembership {
            stopInternal(reason: "账号状态已更改，请重新发起连接。", resetTarget: true)
        } else if let offer = activeAccountRoute?.offer, state.endedSessions?.contains(offer.id) == true {
            stopInternal(reason: "连接已结束，请重新发起。", resetTarget: false)
        } else if let id = accountTargetID {
            let newlyRevoked = state.revocations(newerThan: knownAccountRevocations)
            knownAccountRevocations = state.revocationCutoffs
            if newlyRevoked.contains(id) || (state.phase == .loggedIn && !state.devices.contains(where: { $0.uuid == id })) {
                stopInternal(reason: "对端设备已从账号中移除", resetTarget: true)
            }
        }
    }

    /// Use the current account identity, not a host-provided display name or a session key.
    var unsavedDirectoryDevice: AccountPeerState? {
        guard phase == .connected, savedIDRecordID == nil, !isBackgrounded,
              let store, let route = activeAccountRoute, route.offer == nil,
              let id = accountTargetID, id == route.target.uuid,
              let snapshot = account?.snapshot, MobileAccountMembership(snapshot) == route.membership,
              let peer = snapshot.devices.first(where: { !$0.isSelf && $0.uuid == id && $0.nid == route.target.nid }),
              let address = try? AccountAddress(nid: peer.nid),
              !store.records().contains(where: {
                  peer.matchesSavedDeviceID($0.deviceID) || $0.address.caseInsensitiveCompare(address.canonicalAddress) == .orderedSame
              }) else { return nil }
        return peer
    }

    func saveDirectoryDevice(_ peer: AccountPeerState) throws {
        guard let store, let account, let route = activeAccountRoute, unsavedDirectoryDevice == peer else {
            throw DeskError.invalid("设备状态已变化，请刷新后重试。")
        }
        try account.validate(route)
        savedIDRecordID = try store.saveDirectoryDevice(peer).id
    }

    public var canSaveIDConnection: Bool {
        guard phase == .connected, !isBackgrounded, let idAddress, let route = activeAccountRoute,
              let store, savedIDRecordID == nil, route.target.nid == idAddress.nid,
              MobileAccountMembership(account?.snapshot) == route.membership else { return false }
        if route.offer == nil { return unsavedDirectoryDevice != nil }
        let existing = store.records().first(where: { $0.address == idAddress.canonicalAddress })
        guard existing?.id == target?.recordID else { return false }
        if let device = existing?.deviceID, device != route.target.uuid { return false }
        if existing != nil { return route.credential.persistent && !route.reusedCredential }
        return true
    }

    public func saveIDConnection() throws {
        guard canSaveIDConnection, let idAddress, let route = activeAccountRoute, let store else {
            throw DeskError.invalid("此连接已经结束")
        }
        if let peer = unsavedDirectoryDevice {
            try saveDirectoryDevice(peer)
            return
        }
        guard route.offer != nil, let account else { throw DeskError.invalid("此连接已经结束") }
        try account.validate(route)
        let existing = target?.recordID.flatMap { id in store.records().first { $0.id == id && $0.address == idAddress.canonicalAddress } }
        let approval: MobileIDApproval?
        if route.offer != nil && route.credential.persistent {
            let credential = ApprovedConnectionCredential(id: route.credential.id, key: route.credential.pairingKey)
            approval = MobileIDApproval(membership: route.membership, target: route.target, credential: credential)
        } else {
            approval = nil
        }
        let record = try store.upsert(id: existing?.id, address: idAddress.canonicalAddress, port: 5908,
                                      name: existing?.name ?? hostName, code: "",
                                      tcpOnly: existing.map { store.isTCPOnly($0.id) } ?? false,
                                      deviceID: route.target.uuid, idApproval: approval, replaceIDApproval: true)
        savedIDRecordID = record.id
    }

    func confirmIDControl(_ message: Message, hello: Hello, peer: Peer, target: Target, generation: UInt64,
                                  route: MobileAccountRoute, offer: MobileIDOffer) {
        guard !idSessionStarting else { return }
        idSessionStarting = true
        accountTask = Task { @MainActor [weak self] in
            do {
                try await offer.begin(route: .relay)
                guard let self, self.attemptGeneration == generation, self.activeAccountRoute === route,
                      self.controlPeer === peer, !Task.isCancelled else { return }
                self.accountTask = nil
                self.handleControlMessage(message, peer: peer, target: target, generation: generation, validatedIDHello: hello)
            } catch {
                guard let self, self.attemptGeneration == generation, self.activeAccountRoute === route,
                      self.controlPeer === peer, !Task.isCancelled else { return }
                self.stopInternal(reason: error.localizedDescription, resetTarget: false)
            }
        }
    }

    func matchesAccountNativeDeviceID(_ id: UUID, route: MobileAccountRoute) -> Bool {
        guard let snapshot = account?.snapshot, MobileAccountMembership(snapshot) == route.membership else { return false }
        return snapshot.devices.contains {
            $0.uuid == route.target.uuid && $0.nid == route.target.nid && $0.nativeDeviceID == id
        }
    }
}
