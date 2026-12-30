import AppKit
import QuietDeskCore
import Combine
import UniformTypeIdentifiers

@MainActor
final class MacApplicationSharing: ObservableObject {
    enum Mode: String { case off, openWindows, registered }
    struct Scope: Equatable {
        let mode: Mode
        let unattended: Bool

        var openWindows: Bool { unattended || mode == .openWindows }
        var registered: Bool { mode == .registered }
        var available: Bool { openWindows || registered }
    }

    func scope(unattended: Bool) -> Scope { Scope(mode: mode, unattended: unattended) }

    private static let applicationOnlyKey = "remoteApplicationOnly"
    private static let modeKey = "remoteApplicationSharingMode"
    private static let packagesKey = "remoteApplicationRegistrations"
    private let defaults: UserDefaults
    @Published private(set) var forceApplicationOnly: Bool
    @Published private(set) var mode: Mode
    @Published private(set) var registrations: [ApprovedApplication]
    @Published private(set) var notice: String?
    @Published private(set) var checking = false
    @Published private(set) var pending: ApprovedApplication?
    private(set) var revision = UUID()
    var onChange: (() -> Void)?

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        forceApplicationOnly = defaults.bool(forKey: Self.applicationOnlyKey)
        mode = Mode(rawValue: defaults.string(forKey: Self.modeKey) ?? "") ?? .off
        registrations = defaults.data(forKey: Self.packagesKey).flatMap {
            try? PropertyListDecoder().decode([ApprovedApplication].self, from: $0)
        } ?? []
    }

    private func changed() {
        revision = UUID()
        pending = nil
        notice = nil
        onChange?()
    }

    private func locallyConfirmed() -> Bool {
        guard let event = NSApp.currentEvent, let source = event.cgEvent,
              [.leftMouseUp, .leftMouseDown, .keyDown, .keyUp].contains(event.type),
              source.getIntegerValueField(.eventSourceUnixProcessID) != Int64(getpid()) else {
            notice = "请在这台 Mac 上确认远程应用设置"
            return false
        }
        return true
    }

    func setApplicationOnly(_ value: Bool) {
        guard value != forceApplicationOnly, locallyConfirmed() else { return }
        forceApplicationOnly = value
        defaults.set(value, forKey: Self.applicationOnlyKey)
        changed()
    }

    /// Decide once per authenticated connection. A restricted connection can never upgrade in place.
    func requiresApplicationSelection(requested: Bool, personal: Bool, eligible: Bool,
                                      unattended: Bool, unlocked: Bool) throws -> Bool {
        guard requested || (personal && forceApplicationOnly) else { return false }
        guard #available(macOS 14.2, *), personal, eligible, unlocked,
              scope(unattended: unattended).available else {
            throw DeskError.invalid("当前连接不支持仅应用模式，请确认 Mac 已解锁并允许远程应用")
        }
        return true
    }

    func setMode(_ value: Mode) {
        guard value != mode, value == .off || locallyConfirmed() else { return }
        mode = value
        defaults.set(value.rawValue, forKey: Self.modeKey)
        changed()
    }

    func remove(_ app: ApprovedApplication) {
        registrations.removeAll { $0.bundleID == app.bundleID }
        persist()
    }

    private func persist() {
        defaults.set(try? PropertyListEncoder().encode(registrations), forKey: Self.packagesKey)
        changed()
    }

    func finishRegistration(_ allow: Bool) {
        guard allow else { pending = nil; return }
        guard let app = pending, mode == .registered, locallyConfirmed() else { return }
        registrations.removeAll { $0.bundleID == app.bundleID }
        registrations.append(app)
        persist()
    }

    func register() {
        guard !checking, locallyConfirmed() else { return }
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.application]
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.prompt = QuietDeskText.text("登记应用")
        panel.allowsMultipleSelection = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        checking = true
        let token = revision
        Task {
            defer { checking = false }
            do {
                let app = try await ApprovedApplication(at: url)
                guard revision == token, mode == .registered else { return }
                pending = app
            } catch { notice = error.localizedDescription }
        }
    }
}
