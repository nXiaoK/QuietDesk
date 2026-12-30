import AppKit
import SystemConfiguration
import QuietDeskCore

/// Boot-time unattended sharing. A launch agent limited to the login window session starts this
/// app as root before anyone signs in, so the login window can be seen and operated remotely.
/// The root process is its own device in the account and keeps its state in root's home folder.
/// It never stores or types a macOS password; macOS still signs the user in.
enum LoginWindowHost {
    enum Mode { case host, enroll, remove }

    static let hostArgument = "--login-window-host"
    static let setupArgument = "--login-window-setup"
    private static let label = "local.quietdesk.login-window"
    private static let agent = URL(fileURLWithPath: "/Library/LaunchAgents/\(label).plist")

    /// Set only in a root process started for the login window. Every other process keeps the signed-in rules.
    private(set) static var mode: Mode?
    private static var hadStateBeforeSetup = false
    static var active: Bool { mode != nil }
    /// The login window offers the screen, keyboard and pointer only.
    static let capabilities: Set<SessionCapability> = [.qualityPreset, .desktopTransitionV1]
    /// Whether the launch agent is installed on this Mac.
    static var enabled: Bool { FileManager.default.fileExists(atPath: agent.path) }

    private struct Request: Codable {
        let link: String
        let pin: String
    }

    private static var stateDirectory: URL {
        URL(fileURLWithPath: "/var/root/Library/Application Support/\(AppDataLocation.folderName())", isDirectory: true)
    }
    private static var request: URL { stateDirectory.appendingPathComponent("login-window-request.json") }

    /// Returns true when the process was started for the login window and must not continue as the normal app.
    static func prepare(_ arguments: [String] = CommandLine.arguments) -> Bool {
        if arguments.count > 1, arguments[1] == LoginWindowInput.helperArgument { LoginWindowInput.runHelper() }
        guard arguments.count > 1, [hostArgument, setupArgument].contains(arguments[1]) else { return false }
        guard geteuid() == 0 else { return true }
        // Root keeps its own account sign-in and settings, whichever session started it.
        setenv("HOME", "/var/root", 1)
        setenv("CFFIXED_USER_HOME", "/var/root", 1)
        if arguments[1] == hostArgument {
            mode = .host
            ScreenLockState.atLoginWindow = true
            InputInjector.loginWindowPost = { LoginWindowInput.post($0) }
            return false
        }
        do {
            switch arguments.dropFirst(2).first {
            case "enable":
                guard arguments.count == 4 else { exit(64) }
                let source = URL(fileURLWithPath: arguments[3])
                let data = try Data(contentsOf: source)
                let decoded = try JSONDecoder().decode(Request.self, from: data)
                guard OfficialAccount.isEnrollmentLink(decoded.link) else { exit(64) }
                try? FileManager.default.removeItem(at: source)
                hadStateBeforeSetup = enabled || FileManager.default.fileExists(atPath: stateDirectory.path)
                try FileManager.default.createDirectory(at: stateDirectory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                guard FileManager.default.createFile(atPath: request.path, contents: data,
                                                      attributes: [.posixPermissions: 0o600]) else { exit(1) }
                mode = .enroll
            case "disable":
                try? FileManager.default.removeItem(at: agent)
                guard FileManager.default.fileExists(atPath: stateDirectory.path) else { exit(0) }
                mode = .remove
            default:
                exit(64)
            }
        } catch {
            exit(1)
        }
        return false
    }

    /// Runs after the app's models exist. The host mode keeps running; the setup modes exit when done.
    @MainActor
    static func start(_ models: DeskModels) {
        guard let mode else { return }
        NSApp.setActivationPolicy(.prohibited)
        NSApp.windows.forEach { $0.orderOut(nil) }
        // This process has no interface; a window created later must never appear over the login window.
        NotificationCenter.default.addObserver(forName: NSWindow.didUpdateNotification, object: nil, queue: .main) { note in
            MainActor.assumeIsolated { (note.object as? NSWindow)?.orderOut(nil) }
        }
        Task { @MainActor in
            switch mode {
            case .host:
                watchConsole()
                if FileManager.default.fileExists(atPath: request.path) { _ = await enroll(models) }
                models.host.restoreAutomaticSharing()
            case .enroll:
                let enrolled = await enroll(models)
                if enrolled { try? install() }
                if !enrolled || !enabled {
                    // A failed re-enrollment must not delete a previous profile or its isolated state.
                    if !hadStateBeforeSetup { await remove(models) }
                    exit(1)
                }
                exit(0)
            case .remove:
                await remove(models)
                exit(0)
            }
        }
    }

    /// A signed-in user's own QuietDesk takes over once the login window is gone.
    @MainActor
    private static func watchConsole() {
        Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { _ in
            if let user = SCDynamicStoreCopyConsoleUser(nil, nil, nil) as String?, user != "loginwindow", !user.isEmpty { exit(0) }
        }
    }

    @MainActor
    private static func enroll(_ models: DeskModels) async -> Bool {
        defer { try? FileManager.default.removeItem(at: request) }
        guard let data = try? Data(contentsOf: request), let request = try? JSONDecoder().decode(Request.self, from: data),
              OfficialAccount.isEnrollmentLink(request.link) else { return false }
        let account = models.services.account
        account.login(link: request.link)
        for _ in 0..<240 {
            // The account model drops a request made while another one is running.
            if !account.busy, account.snapshot?.phase == .loggedIn, let owner = AccountInstallationBinding(snapshot: account.snapshot) {
                // The password replaces the confirmation nobody is present to give.
                account.updateSettings(accountDirect: true, confirmAccountDirect: false)
                guard (try? UnattendedPassword.shared.save(request.pin, expiresAt: nil, for: owner)) != nil else { return false }
                models.host.unattendedPasswordChanged(enabled: true)
                models.host.autoStartSharing = true
                // Lets the settings request reach the account service before a setup process exits.
                try? await Task.sleep(for: .seconds(2))
                return true
            }
            try? await Task.sleep(for: .milliseconds(250))
        }
        return false
    }

    @MainActor
    private static func remove(_ models: DeskModels) async {
        try? FileManager.default.removeItem(at: agent)
        // Removing the device from the account is best effort; the local sign-in is deleted either way.
        models.services.account.logout()
        try? await Task.sleep(for: .seconds(3))
        models.services.account.stop()
        try? retireProfile(at: stateDirectory)
        for domain in ["Library/Preferences/\(Bundle.main.bundleIdentifier ?? "QuietDesk").plist",
                       "Library/Logs/\(AppDataLocation.folderName())"] {
            try? FileManager.default.removeItem(atPath: "/var/root/" + domain)
        }
    }

    /// The old encrypted profile and its local storage key must remain together.
    /// After migration only the active sign-in is removed on explicit disable.
    static func retireProfile(at directory: URL) throws {
        let files = FileManager.default
        let account = directory.appendingPathComponent("Account", isDirectory: true)
        guard try directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == false else {
            throw DeskError.invalid("登录窗口数据目录无效")
        }
        let hasAccount = files.fileExists(atPath: account.path)
        if hasAccount, try account.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink != false {
            throw DeskError.invalid("登录窗口账号目录无效")
        }
        if hasAccount, try files.contentsOfDirectory(atPath: account.path).contains(where: {
               $0.hasPrefix("kernel.state.previous-origin-") || $0.hasPrefix("kernel.state.corrupt-")
           }) {
            let archive = directory.deletingLastPathComponent()
                .appendingPathComponent("\(directory.lastPathComponent).isolated-\(UUID().uuidString)")
            try files.moveItem(at: directory, to: archive)
            do {
                try files.removeItem(at: archive.appendingPathComponent("Account/kernel.state"))
            } catch CocoaError.fileNoSuchFile {
                // The previous profile may have been isolated before a new login was saved.
            }
        } else {
            try files.removeItem(at: directory)
        }
    }

    private static func install() throws {
        guard let executable = Bundle.main.executableURL?.path else { throw DeskError.invalid("找不到应用可执行文件") }
        let plist: [String: Any] = [
            "Label": label,
            "ProgramArguments": [executable, hostArgument],
            "LimitLoadToSessionType": ["LoginWindow"],
            "RunAtLoad": true,
            // Exiting cleanly after a user signs in must not start it again in that session.
            "KeepAlive": ["SuccessfulExit": false],
            "ProcessType": "Interactive"
        ]
        let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
        try data.write(to: agent, options: .atomic)
        try FileManager.default.setAttributes([.posixPermissions: 0o644, .ownerAccountID: 0, .groupOwnerAccountID: 0], ofItemAtPath: agent.path)
    }

    /// Asks for an administrator and runs the setup half as root. Returns false when cancelled or failed.
    static func runAsAdministrator(_ arguments: [String]) async -> Bool {
        guard let executable = Bundle.main.executableURL?.path else { return false }
        let command = ([executable, setupArgument] + arguments).map { "'" + $0.replacingOccurrences(of: "'", with: "'\\''") + "'" }.joined(separator: " ")
        let script = "do shell script \"" + command.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
            + "\" with administrator privileges"
        return await Task.detached {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
            process.arguments = ["-e", script]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0
        }.value
    }

    /// Enrolls this Mac's login window as a device of the account that created `link`.
    static func enable(link: String, pin: String) async -> Bool {
        guard OfficialAccount.isEnrollmentLink(link) else { return false }
        let file = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        guard let data = try? JSONEncoder().encode(Request(link: link, pin: pin)),
              FileManager.default.createFile(atPath: file.path, contents: data, attributes: [.posixPermissions: 0o600]) else { return false }
        defer { try? FileManager.default.removeItem(at: file) }
        return await runAsAdministrator(["enable", file.path])
    }

    static func disable() async -> Bool { await runAsAdministrator(["disable"]) }
}
