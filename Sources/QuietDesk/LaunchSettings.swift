import AppKit
import ServiceManagement

@MainActor
enum LaunchSettings {
    static var status: (enabled: Bool, needsApproval: Bool) {
        let status = SMAppService.mainApp.status
        return (status == .enabled || status == .requiresApproval, status == .requiresApproval)
    }
    static func setEnabled(_ enabled: Bool) throws {
        if enabled {
            if SMAppService.mainApp.status != .enabled { try SMAppService.mainApp.register() }
        } else if SMAppService.mainApp.status != .notRegistered { try SMAppService.mainApp.unregister() }
    }
    static func openSettings() { SMAppService.openSystemSettingsLoginItems() }
}
