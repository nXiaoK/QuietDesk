import Foundation
import QuietDeskCore
#if os(iOS)
import UIKit
#endif

extension MobileViewerSession {
    func receiveHello(_ message: Message, peer: Peer, target: Target, generation: UInt64, validatedIDHello: Hello?) throws {
        guard connectedAtUptime == nil else { throw DeskError.invalid("重复的会话信息") }
        let hello: Hello
        if let validatedIDHello {
            hello = validatedIDHello
        } else {
            hello = try Wire.readJSON(Hello.self, message.payload)
            try hello.validateApplicationMode(requested: requiresApplicationOnly)
            if let route = activeAccountRoute, let offer = route.offer, phase != .connected {
                confirmIDControl(message, hello: hello, peer: peer, target: target,
                                 generation: generation, route: route, offer: offer)
                return
            }
        }
        if let route = activeAccountRoute, route.desktop != nil,
           let deviceID = hello.deviceID, deviceID != route.target.uuid,
           !matchesAccountNativeDeviceID(deviceID, route: route) {
            throw DeskError.invalid("对端返回的设备身份无效")
        }
        try nearbySession?.validate(hello.deviceID)
        try remoteApplications.configure(hello: hello, requested: requiresApplicationOnly)
        if remoteApplications.applicationOnly {
            requiresApplicationOnly = true
            needsReconnectFrame = false
            mailbox.clear()
        }
        negotiateTools(hello, via: peer)
        acceptDisplay(hello, target: target)
        try subscribe(hello, via: peer)
        if hello.clipboardSync == true { bindClipboard(to: peer, generation: generation) }
        let settings = try initialQuality(hello, via: peer, target: target)
        try startMedia(hello, via: peer, target: target, settings: settings, generation: generation)
        synchronizeScenePause()
    }

    private func negotiateTools(_ hello: Hello, via peer: Peer) {
        var outboundTools: Set<SessionCapability> = hello.liveSettings == true ? [.qualityPreset] : []
        #if os(iOS)
        if #available(iOS 17.4, *) {
            outboundTools.formUnion(MobileCollaboration.outboundSurfaceCapabilities)
            if UIDevice.current.userInterfaceIdiom != .pad { outboundTools.remove(.penInput) }
        }
        outboundTools.insert(.talkToHost)
        #endif
        if let offer = extensions?.beginViewer(hostAdvertised: hello.capabilityNegotiationV1 == true,
                                                outbound: outboundTools) {
            awaitingCapabilityOffer = true
            peer.send(offer)
        }
    }

    private func acceptDisplay(_ hello: Hello, target: Target) {
        activeAccountRoute?.desktop?.record(.connected)
        restoreRelayNode = nil
        connectedAtUptime = SessionClock.uptime
        if activeAccountRoute?.offer == nil && activeAccountRoute != nil {
            accountSessionStartedAt = Int64(Date().timeIntervalSince1970)
            accountSessionPreviouslyEstablished = true
        }
        hostUpdateRestartStartedAt = nil
        hostName = hello.name
        canControl = hello.canControl
        videoWidth = hello.width
        videoHeight = hello.height
        appliedSettings = hello.settings
        hostSupportsPause = hello.sessionPause == true
        hostSupportsLiveSettings = hello.liveSettings == true
        hostSupportsIndependentCursor = hello.independentCursorV1 == true && hello.mediaTransportV1 == true
        supportsTypeText = hello.typeTextV1 == true
        hostSupportsRelativeMouse = hello.relativeMouseV1 == true
        supportsTrackpadGestures = hello.trackpadGesturesV1 == true
        supportsInputActions = hello.supportsInputActions
        supportsRemoteAudio = hello.remoteAudioV1 == true
        supportsDisplaySwitching = hello.displaySwitchingV1 == true
        displays = hello.displays ?? []
        selectedDisplayID = hello.selectedDisplayID ?? hello.displays?.first?.id
        let options = MobileVideoOptions.probe(hello)
        videoOptions = options
        supportsHEVC = options.formats.contains(.hevc)
        supportsHEVC444 = options.trueColor
        supportsSessionEffects = hello.sessionEffects == true
        supportsSessionLock = hello.sessionLockV1 == true
        supportsDisplayDimming = hello.displayDimmingV1 == true
        builtInDisplayDimmable = hello.builtInDisplayDimmable == true
        sessionEffects = SessionEffectsState()
        sessionEffectsError = nil
        supportsSessionUnlock = hello.sessionUnlockV1 == true
        remoteScreenLocked = hello.screenLocked == true
        supportsDesktopActions = hello.desktopActionsV1 == true
        supportsShowDesktop = supportsDesktopActions && hello.showDesktopV1 == true
        supportsLockScreenAction = supportsDesktopActions && hello.lockScreenActionV1 == true
        supportsRestartSystem = supportsDesktopActions && hello.restartSystemV1 == true
        supportsShutDownSystem = supportsDesktopActions && hello.shutDownSystemV1 == true
        lastDesktopActionError = nil
        hostPlatform = hello.hostPlatform
        supportsClipboardSync = hello.clipboardSync == true
        diagnosticVideo = nil
        diagnosticExport?.update {
            $0.mediaRoute = .negotiating
            $0.routeSelectionReason = accountRouteSelectionReason
            $0.controlRoute = activeAccountRoute?.diagnosticControlRoute ?? (usingRelayTransport ? .relay : .direct)
        }
        diagnosticExport?.connected(hello: hello)
        transition(to: .connected)
        if activeAccountRoute?.exchange != nil { refreshAccountLinePath() }
        portMappingTraffic?.setDesktopActive(true)
        updateIdleTimer()

        if nearbySession != nil {
            confirmNearby(hello)
        } else if let recordID = target.recordID {
            do {
                try store?.updateConfirmedHost(
                    recordID: recordID,
                    remoteName: hello.name,
                    remoteDeviceID: activeAccountRoute?.target.uuid ?? hello.deviceID,
                    remoteRelayDeviceID: hello.relayDeviceID,
                    remoteRelayNodeDigests: hello.relayNodeDigests
                )
            } catch {
                lastDesktopActionError = error.localizedDescription
            }
        }
    }

    private func subscribe(_ hello: Hello, via peer: Peer) throws {
        if activeAccountRoute?.offer == nil, hello.deviceIdentityExchange == true, let identity = store?.localIdentity {
            peer.send(try Wire.json(.deviceIdentity, identity))
        }
        if hello.sessionTerminationV1 == true {
            let sub = SessionTermination(
                .subscribe,
                supportsUpdateRestart: hello.hostUpdateRestartV1 == true ? true : nil
            )
            peer.send(try sub.message())
        }
        if hello.controlStatusUpdates == true {
            peer.send(Message(.controlStatus))
        }
        if hello.providesDisplayState {
            let needsPresentedFrameBinding: Bool? = hello.hostPlatform == "macos" ? true : nil
            peer.send(try DisplayControl.subscribe(presentationBinding: needsPresentedFrameBinding).message())
        }
        if !viewOnly, hello.sessionEffects == true,
           let supported = effectsMemory.automaticConnectionState(
               hostPlatform: hello.hostPlatform,
               supportsSessionLock: supportsSessionLock,
               hostDisplayDimmable: supportsDisplayDimming && builtInDisplayDimmable
           ) {
            peer.send(try Wire.json(.sessionEffectsRequest, SessionEffectsRequest(state: supported)))
        }
        if let key = lockUnconfirmedKey, UserDefaults.standard.bool(forKey: key) {
            UserDefaults.standard.removeObject(forKey: key)
            lockReport = hello.screenLocked == true ? "上次断开后的自动锁屏已生效：被控端处于锁屏状态。"
                : "上次断开后被控端当前未处于锁屏状态，自动锁屏可能没有生效。"
        }
        #if !os(iOS)
        offerAutoUnlockIfLocked()
        #endif
    }
}
