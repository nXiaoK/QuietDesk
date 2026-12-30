import Combine
import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// One viewer per control connection. A peer's catalog, previews and live handles never leave memory.
@MainActor
public final class RemoteApplicationViewer: ObservableObject {
    public enum Change {
        case preparing, accepted, rejected, presented, updated
    }

    @Published public private(set) var applicationOnly = false
    @Published public private(set) var available = false
    @Published public private(set) var selection: RemoteApplicationSelection?
    @Published public private(set) var loading = false
    @Published public private(set) var switching = false
    @Published public private(set) var waitingForFrame = false
    @Published public private(set) var applications: [RemoteApplication] = []
    @Published public private(set) var thumbnails: [UUID: CGImage] = [:]
    @Published public private(set) var failure: String?
    @Published public private(set) var favorites: Set<String> = []
    @Published public private(set) var confirmedSwitch: UUID?

    private weak var extensions: AppleSessionExtensions?
    private let defaults: UserDefaults
    private var favoritesKey: String?
    private var listID: UUID?
    private var pending: RemoteApplicationRequest?
    private var agreementTimer: Task<Void, Never>?
    private var listTimer: Task<Void, Never>?
    private var switchTimer: Task<Void, Never>?
    private var send: ((Message) -> Void)?
    private var change: ((Change) -> Void)?
    private var canSwitch: (() -> Bool)?
    private var canLaunch: (() -> Bool)?
    private var onTimeout: (() -> Void)?

    public init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    public var needsSelection: Bool { applicationOnly && selection == nil }
    public var scoped: Bool { applicationOnly || selection != nil || switching || waitingForFrame }
    public var blocksInput: Bool { needsSelection || switching || waitingForFrame || selection?.focused == false }
    private var applicationInputActions = false
    public var allowsInputSourceSwitch: Bool { !blocksInput && (!scoped || applicationInputActions) }
    public var mayLaunch: Bool { canLaunch?() == true }
    public var busy: Bool { switching || waitingForFrame }

    public func register(in extensions: AppleSessionExtensions, send: @escaping (Message) -> Void,
                         canSwitch: @escaping () -> Bool, canLaunch: @escaping () -> Bool,
                         onTimeout: @escaping () -> Void, change: @escaping (Change) -> Void) {
        self.extensions = extensions
        self.send = send
        self.change = change
        self.canSwitch = canSwitch
        self.canLaunch = canLaunch
        self.onTimeout = onTimeout
        extensions.register(.remoteApplication, requiring: .remoteApplication, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }, onEnd: { [weak self] in self?.reset() }) { [weak self] message in
            try self?.receive(RemoteApplicationResponse.read(message.payload))
        }
    }

    /// Called before the capability offer. Both a viewer request and a host policy are binding.
    public func configure(hello: Hello, requested: Bool) throws {
        try hello.validateApplicationMode(requested: requested)
        applicationInputActions = hello.supportsApplicationInputActions
        if hello.applicationOnlyV1 == true {
            guard let extensions, extensions.capabilities == nil else {
                throw DeskError.invalid("当前连接不支持仅应用模式")
            }
            applicationOnly = true
            extensions.registerOutbound(.applicationOnly)
            agreementTimer = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(15)) } catch { return }
                guard let self, self.needsSelection, !self.available else { return }
                self.onTimeout?()
            }
        }
        identifyHost(hello.deviceID)
    }

    public func validateAgreement() throws {
        guard !applicationOnly || extensions?.capabilities?.supportsApplicationOnly == true else {
            throw DeskError.invalid("对端不支持仅应用模式，已停止连接")
        }
    }

    public func identifyHost(_ id: UUID?) {
        favoritesKey = id.map {
            "remoteAppFavorites." + SHA256.hash(data: Data($0.uuidString.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
        }
        favorites = Set(favoritesKey.flatMap { defaults.stringArray(forKey: $0) }?.prefix(256) ?? [])
    }

    public func permissionsChanged(mayView: Bool) {
        let negotiated = extensions?.capabilities?.negotiated ?? []
        let enabled = mayView && negotiated.isSuperset(of: [.sessionPermissions, .remoteApplication])
            && (!applicationOnly || negotiated.contains(.applicationOnly))
        if enabled { agreementTimer?.cancel(); agreementTimer = nil }
        guard available != enabled else { return }
        available = enabled
        if !enabled { dismiss() }
        change?(.updated)
    }

    public func toggleFavorite(_ app: RemoteApplication) {
        guard applications.contains(app) else { return }
        if favorites.contains(app.key) { favorites.remove(app.key) }
        else {
            if favorites.count >= 256, let first = favorites.sorted().first { favorites.remove(first) }
            favorites.insert(app.key)
        }
        if let favoritesKey { defaults.set(favorites.sorted(), forKey: favoritesKey) }
    }

    public func refresh() {
        guard available, !busy else { return }
        dismiss()
        let request = RemoteApplicationRequest(.list)
        listID = request.id
        loading = true
        listTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(15)) } catch { return }
            guard let self, self.listID == request.id, self.loading else { return }
            self.dismiss()
            self.failure = "读取应用列表超时，请刷新"
        }
        transmit(request)
    }

    public func dismiss() {
        if let listID, !switching { transmit(.init(.dismiss, id: listID)) }
        clearList()
        failure = nil
    }

    public func select(_ app: RemoteApplication, window: RemoteApplication.Window? = nil) {
        let activate = mayLaunch
        guard applications.contains(app), window.map(app.windows.contains) != false,
              activate || (!app.requiresLaunch && !app.requiresRestore(window)) else { return }
        begin(.init(.select, applicationID: app.id, windowID: window?.id, activate: activate))
    }

    public func desktop() {
        guard !applicationOnly, selection != nil else { return }
        begin(.init(.desktop))
    }

    /// Called only when the platform renderer proves the newly declared stream and picture dimensions.
    public func presented() {
        guard waitingForFrame, !switching else { return }
        waitingForFrame = false
        switchTimer?.cancel()
        switchTimer = nil
        change?(.presented)
    }

    private func begin(_ request: RemoteApplicationRequest) {
        guard available, !busy else { return }
        guard canSwitch?() == true else {
            failure = "请先恢复画面或等待当前操作完成"
            return
        }
        failure = nil
        pending = request
        switching = true
        change?(.preparing)
        armTimeout()
        transmit(request)
    }

    private func transmit(_ request: RemoteApplicationRequest) {
        do { send?(try request.message()) }
        catch { failure = error.localizedDescription }
    }

    private func armTimeout() {
        switchTimer?.cancel()
        switchTimer = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(35)) } catch { return }
            guard let self, self.busy else { return }
            // A lost acknowledgement makes the input destination unknown. Never assume desktop.
            self.onTimeout?()
        }
    }

    private func receive(_ reply: RemoteApplicationResponse) throws {
        switch reply.operation {
        case .catalog:
            guard available, loading, let id = reply.id, listID == id else { return }
            listTimer?.cancel()
            applications = reply.applications ?? []
            loading = false
        case .thumbnail:
            guard available, !switching, let id = reply.id, listID == id, let window = reply.windowID,
                  thumbnails[window] == nil, applications.contains(where: { $0.windows.contains { $0.id == window } }),
                  let data = reply.jpeg, let image = Self.preview(data) else { return }
            thumbnails[window] = image
        case .failure:
            guard let id = reply.id else { return }
            if pending?.id == id {
                pending = nil
                switching = false
                if !waitingForFrame { switchTimer?.cancel() }
                change?(.rejected)
            } else if listID == id {
                clearList()
            } else { return }
            failure = reply.error
        case .state:
            guard !applicationOnly || reply.selection != nil else {
                throw DeskError.invalid("仅应用模式不能切换到桌面")
            }
            let explicit = reply.id != nil
            if let id = reply.id {
                guard let pending, pending.id == id else { return }
                guard (pending.operation == .desktop) == (reply.selection == nil),
                      (pending.windowID != nil) == (reply.selection?.windowTitle != nil) else {
                    throw DeskError.invalid("远程应用切换回复不匹配")
                }
                self.pending = nil
                switching = false
            } else {
                guard let old = selection, let next = reply.selection else { return }
                if old.epoch == next.epoch {
                    selection = next
                    change?(.updated)
                    return
                }
                if !switching { change?(.preparing) }
            }
            waitingForFrame = true
            selection = reply.selection
            if explicit {
                clearList()
                failure = nil
                confirmedSwitch = reply.id
            }
            armTimeout()
            change?(.accepted)
        }
    }

    private static func preview(_ bytes: Data) -> CGImage? {
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(bytes as CFData, options),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier,
              CGImageSourceGetCount(source) == 1,
              let meta = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = meta[kCGImagePropertyPixelWidth] as? Int, (1...320).contains(width),
              let height = meta[kCGImagePropertyPixelHeight] as? Int, (1...320).contains(height)
        else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }

    private func clearList() {
        listTimer?.cancel()
        listTimer = nil
        listID = nil
        loading = false
        applications = []
        thumbnails = [:]
    }

    private func reset() {
        agreementTimer?.cancel()
        agreementTimer = nil
        applicationOnly = false
        applicationInputActions = false
        clearList()
        switchTimer?.cancel()
        switchTimer = nil
        available = false
        selection = nil
        failure = nil
        pending = nil
        switching = false
        waitingForFrame = false
        confirmedSwitch = nil
        favorites = []
        favoritesKey = nil
        extensions = nil
        send = nil
        change = nil
        canSwitch = nil
        canLaunch = nil
        onTimeout = nil
    }
}
