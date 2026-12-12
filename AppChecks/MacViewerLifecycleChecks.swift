import AppKit
import QuietDeskCore
@testable import QuietDesk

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
}
