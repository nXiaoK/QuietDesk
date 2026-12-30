import AppKit

private struct PermissionGuideCheckFailure: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

@MainActor
private func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw PermissionGuideCheckFailure(message) }
}

@MainActor
private final class SyntheticPermissionState {
    var screenRecording = false
    var accessibility = false
    var inputMonitoring = false
    var checked: [PermissionGuide.Kind] = []

    func check(_ kind: PermissionGuide.Kind) -> Bool {
        checked.append(kind)
        switch kind {
        case .screenRecording: return screenRecording
        case .accessibility: return accessibility
        case .inputMonitoring: return inputMonitoring
        }
    }
}

@main
private struct PermissionGuideChecks {
    @MainActor
    static func main() {
        print("Synthetic permission and workspace routing checks. No system settings are accessed.")
        var passed = 0, failed = 0
        func run(_ name: String, _ body: () throws -> Void) {
            do { try body(); passed += 1; print("PASS \(name)") }
            catch { failed += 1; print("FAIL \(name): \(error)") }
        }
        run("Each settings destination explains its local purpose without granting or starting work") {
            try require(PermissionGuide.Kind.screenRecording.purpose.contains("不会自动开始"), "Screen permission implies automatic sharing")
            try require(PermissionGuide.Kind.accessibility.purpose.contains("两台 Mac 的授权不能互相代替"), "Accessibility mixes the two Macs")
            try require(PermissionGuide.Kind.inputMonitoring.purpose.contains("这台控制 Mac"), "Input Monitoring points to wrong device")
            for (kind, pane) in [(PermissionGuide.Kind.screenRecording, "Privacy_ScreenCapture"),
                                 (.accessibility, "Privacy_Accessibility"), (.inputMonitoring, "Privacy_ListenEvent")] {
                try require(kind.settingsURL?.absoluteString.hasSuffix(pane) == true, "Wrong settings destination")
            }
        }

        for kind in [PermissionGuide.Kind.screenRecording, .accessibility, .inputMonitoring] {
            run("\(kind.title) refreshes until effective without presenting another window") {
                let state = SyntheticPermissionState()
                let guide = PermissionGuide(permissionCheck: state.check)
                var routes = 0
                guide.showPermissions = { routes += 1 }
                guide.present(for: kind)
                guide.refreshStatus()
                try require(routes == 1 && guide.pending == kind && state.checked == [kind,kind], "Wrong page or permission")
                switch kind {
                case .screenRecording: state.screenRecording = true
                case .accessibility: state.accessibility = true
                case .inputMonitoring: state.inputMonitoring = true
                }
                guide.refreshStatus()
                guide.refreshStatus()
                try require(guide.pending == nil && state.checked.count == 3, "A granted permission was still pending")
                guide.present(for: kind)
                try require(guide.pending == nil && routes == 1, "Opened an unnecessary page")
            }
        }
        run("Leaving a permission page stops checks and changing permissions replaces the target") {
            let state = SyntheticPermissionState()
            let guide = PermissionGuide(permissionCheck: state.check)
            guide.present(for: .accessibility)
            guide.present(for: .inputMonitoring)
            try require(guide.pending == .inputMonitoring, "Old target stayed active")
            guide.close()
            guide.refreshStatus()
            try require(guide.pending == nil && state.checked == [.accessibility, .inputMonitoring], "Dismissed page was reopened")
        }
        print("\(passed) passed, \(failed) failed")
        if failed > 0 { exit(1) }
    }
}
