import Foundation
import QuietDeskCore

extension MobileViewerSession {
    func handleAccountControlFailure(reason: String, retryable: Bool, authenticated: Bool,
                                             allowsAlternate: Bool, securityFailure: Bool, proxyFailure: OutboundProxy.Failure?,
                                             handshakeTimedOut: Bool) -> Bool {
        guard let route = activeAccountRoute, let desktop = route.desktop, let target, !hostEndedExplicitly else { return false }
        let established = connectedAtUptime != nil
        let setupFailure = (proxyFailure as (any Error)?) ?? route.relayBridge?.setupFailure
        if route.kind == .publicDirect && !established && !isBackgrounded, let alternate = route.takeAlternate() {
            desktop.record(.failed)
            reopenAccountAfterFailure(alternate, reason: reason)
            return true
        }
        if !authenticated, (securityFailure || handshakeTimedOut), setupFailure == nil,
           let refresh = desktop.refreshCredential, !isBackgrounded {
            account?.invalidateCredential(for: route.target.uuid)
            reopenAccountAfterFailure({ try await refresh(!securityFailure) }, reason: reason)
            return true
        }
        let recoverable = !securityFailure && (setupFailure.map { MobileAccountRouteExecutor.canTryAlternate(after: $0) }
            ?? (established ? retryable || allowsAlternate : !authenticated && allowsAlternate))
        if recoverable {
            desktop.record(.failed)
            if let previous = restoreRelayNode, !established, !isBackgrounded {
                restoreRelayNode = nil
                selectedRelayNode = previous
                dialAttempt(attemptNumber: 1)
                return true
            }
            if !isBackgrounded, (!established || target.autoReconnect), let alternate = route.takeAlternate() {
                reopenAccountAfterFailure(alternate, reason: reason)
                return true
            }
            return false
        }
        let message = setupFailure?.localizedDescription ?? reason
        stopInternal(reason: message, resetTarget: false)
        return true
    }

    private func reopenAccountAfterFailure(_ open: @escaping @MainActor () async throws -> MobileAccountRoute, reason: String) {
        teardownActiveTransport(result: "failed", reason: reason)
        dialAttempt(attemptNumber: max(1, backoff.attempt)) { [weak account] in
            let route = try await open()
            guard let account else { route.close(); throw CancellationError() }
            try account.validate(route)
            return route
        }
    }

    func handleIDControlFailure(reason: String, retryable: Bool, authenticated: Bool, allowsAlternate: Bool) -> Bool {
        guard let route = activeAccountRoute, route.offer != nil, route.reusedCredential,
              connectedAtUptime == nil, !idSessionStarting, let target else { return false }
        let setupFailed = route.relayBridge?.setupFailure != nil
        if !authenticated, allowsAlternate || setupFailed, let alternate = route.takeAlternate() {
            teardownActiveTransport(result: "failed", reason: reason)
            attemptGeneration &+= 1
            openAccountRoute(target: target, generation: attemptGeneration) { [weak account] in
                let route = try await alternate()
                guard let account else { route.close(); throw CancellationError() }
                try account.validate(route)
                return route
            }
        } else if !setupFailed {
            let message = retryable && !authenticated ? reason : MobileIDCodeRequired(previouslyAuthorized: true).localizedDescription
            stopInternal(reason: message, resetTarget: false)
            needsIDCode = true
        } else {
            return false
        }
        return true
    }

    func handlePeerClosed(reason: String, peerRetryable: Bool) {
        defer { updateIdleTimer() }
        if let connectedSince = connectedAtUptime, SessionClock.uptime - connectedSince >= 30 {
            backoff.reset()
        }
        let applicationWasActive = remoteApplications.scoped
        let hadEstablishedSession = connectedAtUptime != nil
        let failedDirectAutomaticAttempt = !hadEstablishedSession
            && !usingRelayTransport
            && target?.relay?.strategy == .automatic
            && (target?.accountRelayID != nil || target?.relayAccessKey != nil)
            && (directProxy == nil || OutboundProxyRouting.required(.relay))
        let retainMandatoryRelay = usingRelayTransport && target?.relay?.strategy == .automatic
            && OutboundProxyRouting.required(.relay) && !OutboundProxyRouting.required(.direct)
        let idRoute = activeAccountRoute?.offer != nil
        let reusedAccountCredential = !idRoute && activeAccountRoute?.reusedCredential == true
        let usesAccountRouteSelection = activeAccountRoute?.desktop != nil
        reportReason = peerRetryable ? .network : .unknown
        teardownActiveTransport(result: hostEndedExplicitly ? "ok" : "failed", reason: reason)

        if applicationWasActive {
            mailbox.clear()
            transition(to: .ended(reason: hostEndReason ?? reason))
            return
        }
        if !hadEstablishedSession, reusedAccountCredential, !usesAccountRouteSelection, let id = accountTargetID {
            account?.invalidateCredential(for: id)
            if !isBackgrounded {
                dialAttempt(attemptNumber: max(1, backoff.attempt))
                return
            }
        }

        guard target != nil else {
            transition(to: .idle)
            return
        }
        guard sessionPairingKey != nil else {
            transition(to: .ended(reason: reason))
            return
        }
        if let hostEndReason {
            mailbox.clear()
            transition(to: .ended(reason: hostEndReason))
            return
        }
        if idRoute, (target?.recordID ?? savedIDRecordID).flatMap({ store?.loadIDApproval(for: $0) }) == nil {
            needsIDCode = true
            transition(to: .ended(reason: reason))
            return
        }
        if failedDirectAutomaticAttempt {
            forceRelayNextAttempt = true
            dialAttempt(attemptNumber: max(1, backoff.attempt))
            return
        }
        if hostUpdateRestartStartedAt != nil, let id = accountTargetID {
            account?.invalidateCredential(for: id)
        }
        forceRelayNextAttempt = retainMandatoryRelay
        scheduleReconnect(reason: reason, hadEstablishedSession: hadEstablishedSession, peerRetryable: peerRetryable)
    }

    func scheduleReconnect(reason: String, hadEstablishedSession: Bool, peerRetryable: Bool) {
        guard let target else { return }
        let shouldRetry = target.autoReconnect && (peerRetryable || hadEstablishedSession || hostUpdateRestartStartedAt != nil)
        guard shouldRetry else {
            transition(to: .ended(reason: reason))
            return
        }

        let delaySeconds: TimeInterval
        if let restartStart = hostUpdateRestartStartedAt,
           let fastDelay = HostUpdateRestartNotice.reconnectDelay(startedAt: restartStart, now: SessionClock.uptime) {
            delaySeconds = fastDelay
        } else {
            delaySeconds = backoff.next()
        }
        let attempt = max(1, backoff.attempt)
        let rounded = max(1, Int(ceil(delaySeconds)))

        if isBackgrounded {
            deferredReconnectReason = reason
            transition(to: .reconnecting(attempt: attempt, secondsRemaining: rounded, reason: reason))
            return
        }

        transition(to: .reconnecting(attempt: attempt, secondsRemaining: rounded, reason: reason))
        reconnectTask?.cancel()
        reconnectTask = Task { @MainActor [weak self] in
            var remaining = rounded
            while remaining > 0 {
                try? await Task.sleep(nanoseconds: 1_000_000_000)
                if Task.isCancelled { return }
                remaining -= 1
                if remaining > 0 {
                    self?.transition(to: .reconnecting(attempt: attempt, secondsRemaining: remaining, reason: reason))
                }
            }
            guard !Task.isCancelled else { return }
            self?.dialAttempt(attemptNumber: attempt + 1)
        }
    }
}
