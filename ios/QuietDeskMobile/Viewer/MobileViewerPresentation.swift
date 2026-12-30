import Foundation
import QuietDeskCore
#if os(iOS)
import UIKit
#endif

extension MobileViewerSession {
    func presentedFirstPicture(connection: UInt64) {
        guard phase == .connected, !hasPresentedDesktop, connection == mailbox.activeConnectionToken else { return }
        hasPresentedDesktop = true
        refreshCollaboration()
        if assistanceInput == nil { offerAutoUnlockIfLocked() }
    }

    func setCompactViewing(_ compact: Bool) {
        guard compact != compactViewing, !compact || (phase == .connected && hasPresentedDesktop) else { return }
        releaseAllInputs()
        if compact {
            screenshotEpoch &+= 1
            collaboration.select(.mouse)
            #if os(iOS)
            pushToTalk.release()
            #endif
        }
        compactViewing = compact
        refreshCollaboration()
    }

    var accountRouteSelectionLabel: String? {
        switch accountRouteSelectionReason {
        case .accountPlan: "账号线路顺序"
        case .accountMeasuredQuality: "近期建连耗时与会话延迟"
        case .accountRecentFailure: "避开近期连接失败的线路"
        case .routeFallback: "已切换到可用备选线路"
        default: nil
        }
    }

    var accountConnectionPathSummary: String? {
        guard let route = activeAccountRoute else { return nil }
        switch route.kind {
        case .lan, .publicDirect: return AccountConnectionPath.direct.title
        case .relay:
            if relayVideo.punched { return AccountConnectionPath.relay.summary(video: .p2p) }
            return AccountConnectionPath.relay.title
        }
    }

    var sessionLink: SessionLinkSummary {
        let path = activeAccountRoute?.controlPath ?? (usingRelayTransport ? .manual : .direct)
        return SessionLinkSummary(path: path, node: currentRelayName, punched: usingRelayTransport && relayVideo.punched,
                                  rtt: roundTripMilliseconds, usage: exchangeUsage)
    }

    var measuredTraffic: String? {
        guard let usage = sessionLink.usage else { return nil }
        var labels = [QuietDeskText.format("已用 %@", MobileTrafficAmount(usage.used).text)]
        if let remaining = usage.remaining {
            labels.append(QuietDeskText.format("余约 %@", MobileTrafficAmount(remaining).text))
        }
        return labels.joined(separator: " · ")
    }

    var currentRelayName: String? { activeAccountRoute?.relayDisplayName }

    #if os(iOS)
    var screenshotContext: MobileScreenshotContext? {
        guard #available(iOS 17.4, *), assistanceInput == nil, !compactViewing,
              let hostPlatform, ["macos", "windows", "linux"].contains(hostPlatform),
              phase == .connected, !isPaused, !isResuming, !isBackgrounded, !remoteScreenLocked, pendingDisplayRequestID == nil, !remoteApplications.busy,
              tuning?.pending == nil, let permission = sessionTools.snapshot,
              permission.permissions.contains([.view, .screenshot]),
              let display = selectedDisplayID, let geometry = collaborationGeometry,
              let canvas = geometry.canvasGeneration, let stream = geometry.canvasBinding?.stream,
              let frame = presentedFrame, frame.stream == stream,
              frame.width == geometry.width, frame.height == geometry.height,
              geometry.width == videoWidth, geometry.height == videoHeight else { return nil }
        let connection = mailbox.activeConnectionToken
        guard mailbox.matches(connection: connection, stream: stream) else { return nil }
        return MobileScreenshotContext(connection: connection, epoch: screenshotEpoch, permission: permission,
                                       display: display, canvas: canvas, stream: stream,
                                       width: geometry.width, height: geometry.height)
    }
    #endif

    var usesWindowsKeyboard: Bool { hostPlatform == "windows" }

    // MARK: - Scene Lifecycle & Transport

    public func setSceneBackgrounded(_ backgrounded: Bool) {
        guard isBackgrounded != backgrounded else { return }
        isBackgrounded = backgrounded
        if backgrounded { screenshotEpoch &+= 1 }
        updateIdleTimer()

        if backgrounded {
            invalidateFileAccess()
            releaseAllInputs()
            if case .reconnecting(_, _, let reason) = phase {
                reconnectTask?.cancel()
                reconnectTask = nil
                deferredReconnectReason = reason
            }
        } else if deferredReconnectReason != nil, target != nil {
            deferredReconnectReason = nil
            dialAttempt(attemptNumber: max(1, backoff.attempt))
            return
        }
        synchronizeScenePause()
    }

    func synchronizeScenePause() {
        guard !remoteApplications.needsSelection else { return }
        pauseTransmission.choose(paused: isBackgrounded && hostSupportsPause)
        if !isBackgrounded, needsReconnectFrame, !pauseTransmission.inputSuspended {
            pauseTransmission.requireFreshFrame()
        }
        updatePauseState()
    }

    func updatePauseState() {
        pauseDeadline?.cancel()
        pauseDeadline = nil
        if let peer = controlPeer, hostSupportsPause, let request = pauseTransmission.nextRequest() {
            do { peer.send(try Wire.json(.sessionPauseRequest, request)) }
            catch { peer.close(error.localizedDescription); return }
        }
        freshFrameAfter = pauseTransmission.freshFrameToken == nil ? nil : SessionClock.uptime
        isPaused = pauseTransmission.appliedPaused
        isResuming = !isBackgrounded && pauseTransmission.inputSuspended
        refreshCollaboration()
        guard isResuming, let peer = controlPeer else { return }
        pauseDeadline = Task { [weak self, weak peer] in
            do { try await Task.sleep(for: .seconds(25)) } catch { return }
            guard let self, let peer, self.controlPeer === peer, self.isResuming else { return }
            peer.close("恢复画面超时，请重新连接", retryable: true)
        }
    }

    func receiveScenePause(_ result: SessionPauseResult, peer: Peer) {
        guard hostSupportsPause, let request = pauseTransmission.pending, pauseTransmission.receive(result) else { return }
        if result.paused != request.paused && (result.error == nil || !isBackgrounded && result.paused) {
            peer.close("无法确认远端画面状态，请重新连接", retryable: true)
            return
        }
        mediaSession?.setPaused(result.paused)
        if !isBackgrounded && !result.paused { pauseTransmission.requireFreshFrame() }
        updatePauseState()
    }

    func updateIdleTimer() {
        #if os(iOS)
        let keepAwake = !isBackgrounded && phase == .connected
        if UIApplication.shared.isIdleTimerDisabled != keepAwake {
            UIApplication.shared.isIdleTimerDisabled = keepAwake
        }
        #endif
    }
}
