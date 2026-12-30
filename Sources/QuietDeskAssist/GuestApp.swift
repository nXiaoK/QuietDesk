import AppKit
import Darwin
import ApplicationServices
import QuietDeskCore
import ScreenCaptureKit
import SwiftUI
import UniformTypeIdentifiers

@main
@MainActor
enum GuestApp {
    static func main() {
        signal(SIGPIPE, SIG_IGN)
        let app = NSApplication.shared
        let delegate = GuestAppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
        withExtendedLifetime(delegate) {}
    }
}

@MainActor
private final class GuestAppDelegate: NSObject, NSApplicationDelegate, NSWindowDelegate {
    private let remoteEventTag = Int64.random(in: 1...Int64.max)
    private var window: NSPanel?
    private var eventMonitor: Any?
    private var session: GuestSession?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let executable = Bundle.main.bundleURL.appending(path: "Contents/Helpers/QuietDeskAssistKernel")
        let session = GuestSession(executable: executable, screenPermission: CGPreflightScreenCaptureAccess,
                                   inputPermission: AXIsProcessTrusted, prepareDesktop: prepareDesktop,
                                   prepareWindow: prepareWindow) {
            NSApp.terminate(nil)
        }
        self.session = session
        let controller = NSHostingController(rootView: GuestView(session: session))
        let panel = NSPanel(contentViewController: controller)
        panel.title = "QuietDesk 临时协助"
        panel.styleMask = [.titled, .closable]
        panel.isFloatingPanel = true
        panel.level = .floating
        panel.hidesOnDeactivate = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        panel.center()
        panel.makeKeyAndOrderFront(nil)
        window = panel
        eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .any) { [remoteEventTag] event in
            event.cgEvent?.getIntegerValueField(.eventSourceUserData) == remoteEventTag ? nil : event
        }

        let menu = NSMenu()
        let appItem = NSMenuItem()
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "结束并退出 QuietDesk 临时协助",
                        action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appItem.submenu = appMenu
        menu.addItem(appItem)
        NSApp.mainMenu = menu
        NSApp.activate(ignoringOtherApps: true)
        if CommandLine.arguments == [CommandLine.arguments[0], "--host-sdk-v1"] {
            runHostSDK()
        }
    }

    private func runHostSDK() {
        Task.detached { [weak self] in
            let input = FileHandle.standardInput
            let output = FileHandle.standardOutput
            let encoder = JSONEncoder()
            defer {
                Task { @MainActor [weak self] in
                    self?.session?.finish("宿主已关闭，协助已结束", exit: true)
                }
            }
            while let byte = try? input.read(upToCount: 1), let command = byte.first {
                guard let state = await self?.handleHostCommand(command) else { return }
                var line = try encoder.encode(state)
                line.append(10)
                try output.write(contentsOf: line)
                if command == 69 { return }
            }
        }
    }

    private func handleHostCommand(_ command: UInt8) -> String? {
        guard let session else { return nil }
        switch command {
        case 80: // P
            window?.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
        case 83: break // S
        case 69: // E
            session.finish("协助已结束", exit: true)
        default: return nil
        }
        return session.lastState == "connected" && !session.sharing ? "approved" : session.lastState
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        NSApp.terminate(nil)
        return false
    }

    func applicationWillTerminate(_ notification: Notification) {
        session?.finish("协助已结束")
        if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
    }

    private func prepareWindow(app: ApprovedApplication?, onEnd: @escaping (String) -> Void) async throws -> GuestSession.Desktop {
        // Earlier versions have no frame-level Presenter Overlay metadata to reject composite frames.
        guard #available(macOS 14.2, *) else {
            throw DeskError.invalid("单窗口协助需要 macOS 14.2 或更新版本")
        }
        var launched: NSRunningApplication?
        if let app {
            guard #available(macOS 15.2, *) else {
                throw DeskError.invalid("登记 App 的窗口共享需要 macOS 15.2 或更新版本")
            }
            launched = try await app.launch()
        }
        let picker = SelectedWindowPicker()
        let termination = launched?.observe(\.isTerminated, options: [.initial, .new]) { [weak picker] application, _ in
            if application.isTerminated {
                Task { @MainActor in picker?.applicationDidTerminate() }
            }
        }
        do {
            let filter = try await picker.select(onEnd: onEnd)
            try Task.checkCancellation()
            var validateWindow: (() async throws -> Void)?
            if #available(macOS 15.2, *), let app, let launched {
                let windows = filter.includedWindows
                guard windows.count == 1, let window = windows.first,
                      app.matchesWindowOwner(bundleID: window.owningApplication?.bundleIdentifier,
                                             pid: window.owningApplication?.processID,
                                             applicationPID: launched.processIdentifier) else {
                    throw DeskError.invalid("所选窗口不属于刚打开的 App，协助已结束")
                }
                let windowID = window.windowID
                let owner = launched.processIdentifier
                validateWindow = {
                    try await app.validateRunning(launched)
                    guard await SelectedWindowPicker.windowExists(windowID, owner: owner) else {
                        throw DeskError.invalid("所选窗口已关闭或不可用，协助已结束")
                    }
                    try Task.checkCancellation()
                }
                try await validateWindow?()
                picker.monitorWindow(windowID, owner: owner)
            }
            let settings = StreamSettings()
            let plan = try ScreenStreamer.prepareSelectedWindow(filter: filter, settings: settings)
            let streamer = ScreenStreamer()
            let hello = Self.hello(name: "QuietDesk 单窗口协助", plan: plan, settings: settings)
            return GuestSession.Desktop(hello: hello, start: { send, end in
                try await validateWindow?()
                streamer.onFrame = send
                streamer.onError = end
                try await streamer.start(plan, includesCursor: false)
            }, stop: {
                termination?.invalidate()
                picker.stop()
                Task { await streamer.stop() }
            }, input: { _ in }, release: {}, acknowledge: streamer.acknowledge)
        } catch {
            termination?.invalidate()
            picker.stop()
            throw error
        }
    }

    private func prepareDesktop() async throws -> GuestSession.Desktop {
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let main = CGMainDisplayID()
        guard let display = content.displays.first(where: { $0.displayID == main }) else {
            throw DeskError.invalid("找不到可共享的主屏幕")
        }
        let settings = StreamSettings()
        let plan = ScreenStreamer.prepareCapture(display: display, settings: settings)
        let streamer = ScreenStreamer()
        let injector = InputInjector(bounds: CGDisplayBounds(main), postEvent: { [remoteEventTag] event in
            event.setIntegerValueField(.eventSourceUserData, value: remoteEventTag)
            event.post(tap: .cghidEventTap)
        })
        let hello = Self.hello(name: "QuietDesk 临时协助", plan: plan, settings: settings)
        return GuestSession.Desktop(hello: hello, start: { send, end in
            streamer.onFrame = send
            streamer.onError = end
            streamer.onUserStop = { end("系统已停止屏幕共享") }
            try await streamer.start(plan)
        }, stop: {
            Task { await streamer.stop() }
        }, input: { input in
            switch input.kind {
            case .move, .drag, .down, .up, .scroll, .keyDown, .keyUp, .flags:
                _ = try injector.receiveImmediate(input)
            default: break
            }
        }, release: injector.releaseAll, acknowledge: streamer.acknowledge)
    }

    private static func hello(name: String, plan: ScreenStreamer.CapturePlan, settings: StreamSettings) -> Hello {
        Hello(name: name, width: plan.width, height: plan.height, settings: settings,
              canControl: false, inputActions: false, clipboardSync: false, liveSettings: false,
              controlStatusUpdates: false, extendedVideoSettings: false, hostPlatform: "macos",
              capabilityNegotiationV1: true)
    }
}

private struct GuestView: View {
    @ObservedObject var session: GuestSession
    @State private var server = ""
    @State private var code = ""
    @State private var approvedApp: ApprovedApplication?
    @State private var registrationError: String?
    @State private var registrationTask: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("临时协助", systemImage: "macwindow")
                .font(.title2.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            Text(session.status)
                .fixedSize(horizontal: false, vertical: true)

            if let technician = session.technician {
                LabeledContent("技术员", value: technician)
            }
            if let invitation = session.invitationCode {
                Text(invitation).font(.title2.monospaced()).textSelection(.enabled)
                Text("请通过你信任的渠道把协助码发给技术员。")
                    .foregroundStyle(.secondary)
            }
            if session.confirming {
                if !session.screenAllowed {
                    permissionHelp(
                        "等待屏幕录制权限。在系统设置中允许此 App 后返回。若系统要求重新打开 App，请重新开始协助。",
                        button: "打开屏幕录制设置", pane: "Privacy_ScreenCapture"
                    )
                }
                HStack {
                    Button("拒绝邀请") { session.decide(view: false) }
                    Button("选择一个窗口…") { session.chooseWindow() }
                        .buttonStyle(.borderedProminent)
                    Button("同意观看主屏幕") { session.decide(view: true) }
                        .disabled(!session.screenAllowed)
                }
                if #available(macOS 15.2, *) {
                    applicationShortcut
                }
            } else if session.sharing && session.windowOnly {
                Label("单窗口 · 仅观看", systemImage: "macwindow")
                    .font(.headline)
            } else if session.sharing {
                Label(session.controlling ? "键鼠控制已开启" : "仅观看",
                      systemImage: session.controlling ? "keyboard" : "eye")
                    .font(.headline)
                if !session.inputAllowed {
                    permissionHelp("等待辅助功能权限。系统授权生效后，可在这里单独允许键鼠控制。",
                                   button: "打开辅助功能设置", pane: "Privacy_Accessibility")
                }
                Button(session.controlling ? "撤回键鼠控制" : "允许键鼠控制", action: session.toggleControl)
                    .disabled(!session.inputAllowed)
            } else if !session.running && !session.exiting {
                VStack(alignment: .leading, spacing: 8) {
                    TextField("账号服务器", text: $server, prompt: Text("https://"))
                    TextField("协助码", text: $code)
                }
                .textFieldStyle(.roundedBorder)
                HStack {
                    Button("生成协助码") { start(claiming: false) }
                        .disabled(server.isEmpty)
                    Button("领取邀请") { start(claiming: true) }
                        .disabled(server.isEmpty || code.isEmpty)
                }
                if #available(macOS 15.2, *) {
                    applicationShortcut
                }
            }

            Divider()
            Button(session.running ? "结束并退出" : "退出") {
                session.finish("协助已结束", exit: true)
            }
            .buttonStyle(.borderedProminent)
            .tint(session.running ? .red : .accentColor)
            .disabled(session.exiting)
        }
        .controlSize(.large)
        .padding(24)
        .frame(width: 420)
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            session.refreshPermissions()
        }
    }

    private var applicationShortcut: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let approvedApp {
                Text(approvedApp.url.path)
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if session.confirming {
                    Button("打开已登记的 App 并选窗…") { session.chooseWindow(opening: approvedApp) }
                }
            }
            HStack {
                Button(approvedApp == nil ? "登记本机 App…" : "更换已登记的 App…", action: registerApp)
                if approvedApp != nil {
                    Button("移除登记") {
                        registrationTask?.cancel()
                        approvedApp = nil
                        registrationError = nil
                    }
                }
            }
            Text(registrationError ?? "登记保留到退出临时协助。共享前须在系统选择器中确认窗口。")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }

    private func registerApp() {
        guard let window = NSApp.keyWindow else { return }
        registrationTask?.cancel()
        registrationError = nil
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.applicationBundle]
        panel.directoryURL = URL(fileURLWithPath: "/Applications", isDirectory: true)
        panel.prompt = "登记"
        panel.beginSheetModal(for: window) { response in
            guard response == .OK, let url = panel.url else { return }
            registrationTask = Task { @MainActor in
                do {
                    registrationError = "正在核对 App 签名…"
                    let registered = try await ApprovedApplication(at: url)
                    try Task.checkCancellation()
                    approvedApp = registered
                    registrationError = nil
                } catch {
                    if !Task.isCancelled { registrationError = error.localizedDescription }
                }
            }
        }
    }

    private func start(claiming: Bool) {
        session.start(server: server, code: claiming ? code.trimmingCharacters(in: .whitespacesAndNewlines) : nil)
        code = ""
    }

    private func permissionHelp(_ detail: String, button: String, pane: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(detail).foregroundStyle(.secondary)
            Button(button) {
                if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)") {
                    NSWorkspace.shared.open(url)
                }
                session.refreshPermissions()
            }
        }
    }
}
