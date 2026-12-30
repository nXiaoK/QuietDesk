import AppKit
import QuietDeskCore
@testable import QuietDesk

private struct OfflineBridge: AccountKernelBridge {
    func request(_ json: Data) async throws -> Data { throw DeskError.invalid("Offline viewer fixture") }
}

@main
@MainActor
private struct InputBlockNoticeChecks {
    static func main() async throws {
        let prefix = "local.quietdesk.checks.input-block-notice."
        let home = Bundle.main.bundleURL.deletingLastPathComponent().appending(path: "viewer-home")
        guard let bundle = Bundle.main.bundleIdentifier, bundle.hasPrefix(prefix),
              UUID(uuidString: String(bundle.dropFirst(prefix.count))) != nil,
              AppDataLocation.folderName() == "QuietDesk-" + bundle,
              URL.applicationSupportDirectory.resolvingSymlinksInPath().path.hasPrefix(home.resolvingSymlinksInPath().path + "/") else {
            throw DeskError.invalid("Viewer checks require their isolated fixture bundle and home")
        }
        _ = NSApplication.shared
        let services = DeskServices(account: AccountModel(bridge: OfflineBridge(), remembersConfiguration: false))
        let model = DeskModel(mode: .viewer, services: services)
        let viewer = AppleSessionExtensions()
        model.registerInputBlockNotice(in: viewer)
        defer { viewer.end() }
        let blocked = Message(.inputBlockNotice, Data([1]))
        func deliver(_ message: Message) throws {
            guard try viewer.receive(message, reply: { _ in fatalError("Unexpected reply") }) else {
                throw DeskError.invalid("Notice escaped extension dispatcher")
            }
        }
        guard let offer = viewer.beginViewer(hostAdvertised: true) else { fatalError("Missing offer") }
        try deliver(blocked)
        precondition(model.desktopActionNotice == nil)
        let legacy = AppleSessionExtensions()
        model.registerInputBlockNotice(in: legacy)
        defer { legacy.end() }
        guard legacy.beginViewer(hostAdvertised: false) == nil,
              try legacy.receive(blocked, reply: { _ in fatalError("Unexpected legacy reply") }),
              model.desktopActionNotice == nil else { fatalError("Legacy session displayed a notice") }
        print("PASS unnegotiated notice ignored")
        var host = SessionCapabilities.host(local: [.inputBlockNotice])
        guard let reply = try host.receive(offer.payload) else { fatalError("Missing agreement") }
        try deliver(reply)
        try deliver(Message(.inputBlockNotice, Data([255])))
        precondition(model.desktopActionNotice == nil && viewer.capabilities?.negotiated.contains(.inputBlockNotice) == true)
        try deliver(blocked)
        let key = "远端的管理员权限窗口拦截了键盘和鼠标输入。请在被控电脑上以管理员身份运行 QuietDesk，或改用开机无人值守连接。"
        precondition(QuietDeskText.text(key, locale: Locale(identifier: "zh-Hans")) == key)
        precondition(QuietDeskText.text(key, locale: Locale(identifier: "en")) == "An administrator window on the remote PC is blocking keyboard and mouse input. Run QuietDesk as administrator on that PC, or connect through unattended access.")
        let expected = QuietDeskText.text(key)
        precondition(model.desktopActionNotice == expected)
        print("PASS unknown reason ignored and next negotiated notice displayed")
        try await Task.sleep(for: .seconds(2))
        try deliver(blocked)
        try await Task.sleep(for: .milliseconds(7400))
        precondition(model.desktopActionNotice == expected)
        try await Task.sleep(for: .milliseconds(1100))
        precondition(model.desktopActionNotice == nil)
        print("PASS repeated notice resets eight-second expiry")
    }
}
