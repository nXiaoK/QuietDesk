import AppKit
import QuietDeskCore
@testable import QuietDesk

private struct OfflineBridge: AccountKernelBridge {
    func request(_ json: Data) async throws -> Data { throw DeskError.invalid("Offline viewer fixture") }
}

@main
@MainActor
private struct MacViewerLifecycleChecks {
    static func main() throws {
        let bundle = "local.quietdesk.checks.viewer-lifecycle"
        let home = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "viewer-home")
        guard Bundle.main.bundleIdentifier == bundle, AppDataLocation.folderName() == "QuietDesk-" + bundle,
              URL.applicationSupportDirectory.resolvingSymlinksInPath().path.hasPrefix(home.resolvingSymlinksInPath().path + "/") else {
            throw DeskError.invalid("Viewer checks require their isolated fixture bundle and home")
        }
        try checkInputOnlyWithdrawal()
        _ = NSApplication.shared
        let peer = AccountPeerState(uuid: UUID(), nid: 210_000_001, name: "Synthetic A", platform: "macos",
                                    online: true, status: .connectable)
        let snapshot = AccountStateSnapshot(rev: 1, phase: .loggedIn, server: .init(url: "https://viewer.invalid"),
            account: .init(id: UUID(), username: "fixture", displayName: "Synthetic Account"),
            device: .init(uuid: UUID(), name: "Synthetic Viewer"), devices: [peer])
        let services = DeskServices(account: AccountModel(bridge: OfflineBridge(), remembersConfiguration: false,
                                                          snapshot: snapshot))
        let models = DeskModels(services: services)
        try checkDisplayRetry(models, peer: peer)
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        if !condition { throw DeskError.invalid(message) }
    }

    private static func checkInputOnlyWithdrawal() throws {
        for awaitingPause in [false, true] {
            var state = SessionPauseTransmission()
            state.choose(paused: true, keepInput: true)
            guard let pause = state.nextViewerRequest(mayView: true) else { throw DeskError.invalid("Missing pause") }
            let result = SessionPauseResult(id: pause.id, paused: true)
            if !awaitingPause { try require(state.receive(result), "Missing input-only acknowledgement") }
            try require(!state.leaveUnavailableInputOnly(available: true), "A valid session unexpectedly resumed")
            try require(state.leaveUnavailableInputOnly(available: false) && !state.inputOnly && state.inputSuspended,
                        "Control loss left input-only mode active")
            if awaitingPause {
                try require(state.nextViewerRequest(mayView: true) == nil && state.receive(result), "Overlapping resume")
            }
            try require(state.nextViewerRequest(mayView: false) == nil, "Resumed without view permission")
            guard let resume = state.nextViewerRequest(mayView: true), !resume.paused, resume.keepInput == nil else {
                throw DeskError.invalid("Lost resume after input withdrawal")
            }
            try require(!state.receive(result) && state.receive(.init(id: resume.id, paused: false)), "Stale pause accepted")
            guard let token = state.freshFrameToken, state.inputSuspended else { throw DeskError.invalid("Missing frame gate") }
            try require(!state.decodedFreshFrame(token: UUID()) && state.decodedFreshFrame(token: token)
                        && !state.inputSuspended && !state.inputOnly, "Resume did not wait for the matching frame")
        }
        var idle = SessionPauseTransmission(paused: true)
        try require(!idle.leaveUnavailableInputOnly(available: false) && idle.desiredPaused, "Idle pause changed")
        print("PASS input-only control withdrawal, pending acknowledgement, view return and fresh-frame gate")
    }

    private static func checkDisplayRetry(_ models: DeskModels, peer: AccountPeerState) throws {
        guard let launch = models.viewer.prepareAccountLaunch(peer), launch.selectedConnectionID == nil else {
            throw DeskError.invalid("Expected a fresh, isolated directory device")
        }
        let host = UUID()
        func hello(host: UUID, includeSecond: Bool) -> Hello {
            var displays = [RemoteDisplayInfo(id: 1, name: "First", width: 1920, height: 1080, isMain: true)]
            if includeSecond { displays.append(.init(id: 2, name: "Second", width: 1280, height: 720, isMain: false)) }
            return Hello(name: "Synthetic Mac", width: 1920, height: 1080, settings: StreamSettings(),
                         canControl: false, deviceID: host, displaySwitchingV1: true, displayWindowsV1: true,
                         displays: displays, selectedDisplayID: 1)
        }
        let both = hello(host: host, includeSecond: true)
        try both.validate()
        for target: UInt32? in [nil, 2] {
            let viewer = DeskModel(mode: .viewer, services: models.services)
            viewer.startLaunchedSession(launch, displayWindow: target, displayHostID: target == nil ? nil : host)
            viewer.stop(reason: "Synthetic interruption")
            viewer.retryLastSessionLaunch()
            try require(viewer.active && viewer.displayWindowTarget == target
                        && viewer.canvas.requiresDisplayWindowBinding == (target != nil), "Retry changed display binding")
            try require(viewer.displayWindowError(for: both) == nil, "A valid retry was rejected")
            try require((viewer.displayWindowError(for: hello(host: UUID(), includeSecond: true)) != nil) == (target != nil),
                        "Retry changed host binding")
            try require((viewer.displayWindowError(for: hello(host: host, includeSecond: false)) != nil) == (target != nil),
                        "An unplugged target fell back to the main screen")
            viewer.stop(reason: "Synthetic cleanup")
            viewer.configureRemoteDisplays(from: both)
            viewer.connected = true
            try require(viewer.canSelectRemoteDisplay(2) == (target == nil) && !viewer.canSelectRemoteDisplay(1)
                        && !viewer.canSelectRemoteDisplay(3), "Picker accepted an invalid choice")
            viewer.displayAvailableInWindow = { _ in false }
            try require(!viewer.canSelectRemoteDisplay(2), "Picker allowed an occupied display")
            viewer.connected = false
        }
        print("PASS primary and secondary display retry, host binding, unplugged and occupied displays")
    }
}
