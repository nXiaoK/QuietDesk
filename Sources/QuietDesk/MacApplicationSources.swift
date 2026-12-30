import AppKit
import ApplicationServices
import CryptoKit
import QuietDeskCore
import ScreenCaptureKit

@MainActor
final class MacApplicationSources {
    typealias Reply = RemoteApplicationResponse
    private struct Entry {
        let item: RemoteApplication
        let owner: NSRunningApplication?
        let approval: ApprovedApplication?
        let windows: [UUID: SCWindow]
    }

    @MainActor
    struct Target {
        let owner: NSRunningApplication
        let name: String
        let windowID: CGWindowID?
        let title: String?
        let approval: ApprovedApplication?

        func validate() async throws {
            guard !owner.isTerminated, owner == NSRunningApplication(processIdentifier: owner.processIdentifier)
            else { throw DeskError.invalid("所选应用已经退出") }
            if let approval { try await approval.validateRunning(owner) }
        }

        /// Raising an individual window is best effort. The input check still requires a fresh hit test.
        func activate(in layout: MacApplicationLayout) {
            guard !owner.isTerminated, owner.processIdentifier == layout.pid,
                  windowID == layout.windowID, AXIsProcessTrusted() else { return }
            owner.activate(options: windowID == nil ? [.activateAllWindows] : [])
            let app = AXUIElementCreateApplication(layout.pid)
            AXUIElementSetMessagingTimeout(app, 0.15)
            // The host can be a background menu-bar app. Request focus once, only for an explicit selection.
            if !owner.isActive {
                AXUIElementSetAttributeValue(app, kAXFrontmostAttribute as CFString, kCFBooleanTrue)
            }
            guard windowID != nil else { return }
            MacApplicationWindowAccess.raise(pid: layout.pid, bounds: layout.bounds, title: title)
        }
    }

    struct Active {
        let target: Target
        let input: MacApplicationInput
        let displayID: CGDirectDisplayID
        var focused: Bool
        var selection: RemoteApplicationSelection {
            .init(epoch: input.epoch, name: target.name, windowTitle: target.title, focused: focused)
        }
    }

    let applicationOnly: Bool
    private var selectionDeadline: Task<Void, Never>?

    init(applicationOnly: Bool = false) {
        self.applicationOnly = applicationOnly
    }

    var needsSelection: Bool { applicationOnly && active == nil }
    var allowedCapabilities: Set<SessionCapability>? {
        applicationOnly ? SessionCapabilities.applicationOnlySet : nil
    }

    func accepts(_ operation: RemoteApplicationRequest.Operation) -> Bool {
        !applicationOnly || operation != .desktop
    }

    /// Input, media and keepalives are authorized separately on the fast path.
    func acceptsControl(_ kind: MessageKind) -> Bool {
        guard applicationOnly else { return true }
        switch kind {
        case .capabilityOffer, .remoteApplication, .controlStatus, .displayControl, .sessionPauseRequest,
             .typeTextRequest, .directPaste, .streamSettingsRequest, .releaseInput, .sessionTermination, .acknowledgement:
            return true
        default: return false
        }
    }

    func waitForSelection(timeout: Duration = .seconds(180), expired: @escaping @MainActor () -> Void) {
        guard needsSelection, selectionDeadline == nil else { return }
        selectionDeadline = Task { [weak self] in
            do { try await Task.sleep(for: timeout) } catch { return }
            guard self?.needsSelection == true else { return }
            expired()
        }
    }

    private var catalog: [UUID: Entry] = [:]
    private var catalogID: UUID?
    private var catalogRevision: UUID?
    private var catalogScope: MacApplicationSharing.Scope?
    private var catalogTask: Task<Void, Never>?
    private var lastQuery: TimeInterval = -.infinity
    var active: Active? {
        didSet { if active != nil { selectionDeadline?.cancel(); selectionDeadline = nil } }
    }
    var monitor: Task<Void, Never>?
    var switching = false
    var awaitingBinding = false
    var scoped: Bool { applicationOnly || active != nil || switching }

    // App and window capture use SDR. Remember the negotiated desktop format across
    // a chain of selections, and honor a later quality change made inside the app.
    private var desktopMain10PQ: Bool?

    func beginCapture(desktop: Bool, currentMain10PQ: Bool) -> Bool {
        if desktop {
            defer { desktopMain10PQ = nil }
            return desktopMain10PQ ?? currentMain10PQ
        }
        if desktopMain10PQ == nil { desktopMain10PQ = currentMain10PQ }
        return false
    }

    func effectiveMain10PQ(requested: Bool) -> Bool {
        desktopMain10PQ == nil && requested
    }

    func appliedSettings(requestedMain10PQ: Bool) {
        if desktopMain10PQ != nil { desktopMain10PQ = requestedMain10PQ }
    }

    func stopPreviews() {
        catalogTask?.cancel()
        catalogTask = nil
    }

    func clearCatalog(id: UUID? = nil) {
        guard id == nil || catalogID == id else { return }
        stopPreviews()
        catalog.removeAll()
        catalogID = nil
        catalogRevision = nil
        catalogScope = nil
    }

    func end() {
        selectionDeadline?.cancel()
        selectionDeadline = nil
        clearCatalog()
        monitor?.cancel()
        monitor = nil
        active = nil
        desktopMain10PQ = nil
        switching = false
        awaitingBinding = false
    }

    nonisolated static func label(_ value: String?, fallback: String) -> String {
        let text = (value ?? "").components(separatedBy: .controlCharacters).joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        var result = ""
        for character in text {
            guard result.utf8.count + character.utf8.count <= Reply.maximumLabelBytes else { break }
            result.append(character)
        }
        return result.isEmpty ? fallback : result
    }

    nonisolated static func key(_ identifier: String) -> String {
        SHA256.hash(data: Data(identifier.utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    func list(id: UUID, policy: MacApplicationSharing, unattended: Bool = false, allowed: @escaping () -> Bool,
              mayLaunch: @escaping () -> Bool, send: @escaping (Reply) -> Void) {
        guard SessionClock.now - lastQuery >= 0.5 else {
            send(.failure("请稍后再刷新", id: id))
            return
        }
        lastQuery = SessionClock.now
        clearCatalog()
        let revision = policy.revision
        catalogID = id
        catalogRevision = revision
        let scope = policy.scope(unattended: unattended)
        catalogScope = scope
        catalogTask = Task { [weak self] in
            guard let self else { return }
            @MainActor func current() -> Bool {
                !Task.isCancelled && self.catalogID == id && revision == policy.revision && allowed()
            }
            do {
                guard current() else { return }
                let includeRestorable = scope.unattended && mayLaunch()
                let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: !includeRestorable)
                guard current() else { return }
                let entries = try await Self.entries(content, policy: policy, scope: scope, mayLaunch: mayLaunch())
                guard current() else { return }
                guard !includeRestorable || mayLaunch() else {
                    send(.failure("应用授权已变化", id: id))
                    return
                }
                self.catalog = Dictionary(uniqueKeysWithValues: entries.map { ($0.item.id, $0) })
                send(.catalog(entries.map(\.item), id: id))
                // Send one representative per application first. Each snapshot comes from its own window.
                let previewIDs = entries.compactMap { $0.item.windows.first?.id }
                    + entries.flatMap { $0.item.windows.dropFirst().map(\.id) }
                for preview in previewIDs {
                    guard current() else { return }
                    guard let entry = entries.first(where: { $0.windows[preview] != nil }),
                          let owner = entry.owner, !owner.isTerminated, let window = entry.windows[preview], window.isOnScreen,
                          let jpeg = try? await Self.thumbnail(window), !owner.isTerminated, current() else { continue }
                    send(.thumbnail(jpeg, windowID: preview, id: id))
                    try await Task.sleep(for: .milliseconds(45))
                }
            } catch {
                if current() { send(.failure("无法读取可共享的窗口，请检查屏幕录制权限后刷新", id: id)) }
            }
        }
    }

    private static func entries(_ content: SCShareableContent, policy: MacApplicationSharing,
                                scope: MacApplicationSharing.Scope, mayLaunch: Bool) async throws -> [Entry] {
        guard scope.available else { return [] }
        let registrations = policy.registrations
        let includeRestorable = scope.unattended && mayLaunch
        let discoveryDeadline = SessionClock.now + 1.5
        let windows = content.windows.filter {
            ($0.isOnScreen || (includeRestorable && $0.title?.isEmpty == false)) && $0.windowLayer == 0 && MacApplicationWindow.documentSize($0.frame) &&
                $0.owningApplication != nil && MacApplicationWindow.usable($0.frame)
        }
        let groups = Dictionary(grouping: windows, by: { $0.owningApplication?.processID ?? 0 })
        var entries: [Entry] = []
        var remaining = Reply.maximumWindows
        for (pid, group) in groups.sorted(by: { $0.key < $1.key }) {
            try Task.checkCancellation()
            guard entries.count < Reply.maximumApplications, remaining > 0 else { break }
            guard pid > 0, pid != getpid(), let owner = NSRunningApplication(processIdentifier: pid),
                  !owner.isTerminated, owner.activationPolicy == .regular,
                  let bundleID = owner.bundleIdentifier, bundleID != Bundle.main.bundleIdentifier,
                  group.first?.owningApplication?.bundleIdentifier == bundleID else { continue }
            let approval: ApprovedApplication?
            if !scope.openWindows {
                guard let registered = registrations.first(where: { $0.bundleID == bundleID }),
                      (try? await registered.validateRunning(owner)) != nil else { continue }
                approval = registered
            } else { approval = nil }
            var listed = group.filter(\.isOnScreen)
            if includeRestorable, listed.count < group.count, SessionClock.now < discoveryDeadline {
                let states = await MacApplicationWindowAccess.states(pid: pid, deadline: discoveryDeadline)
                let candidates = group.map(identity)
                listed += group.filter {
                    !$0.isOnScreen && MacApplicationWindowAccess.restorationIndex(
                        for: identity($0), candidates: candidates, windows: states, hidden: owner.isHidden) != nil
                }
            }
            guard !listed.isEmpty, !owner.isTerminated else { continue }
            let name = label(owner.localizedName, fallback: "App")
            var handles: [UUID: SCWindow] = [:]
            let items = listed.prefix(remaining).enumerated().map { index, window in
                let item = RemoteApplication.Window(title: label(window.title, fallback: "窗口 \(index + 1)"),
                                                    requiresRestore: !window.isOnScreen)
                handles[item.id] = window
                return item
            }
            remaining -= items.count
            entries.append(Entry(item: .init(name: name, key: key(bundleID), windows: items),
                                 owner: owner, approval: approval, windows: handles))
        }
        if scope.registered, mayLaunch {
            for registration in registrations where entries.count < Reply.maximumApplications {
                guard !entries.contains(where: { $0.owner?.bundleIdentifier == registration.bundleID }) else { continue }
                let name = label(registration.url.deletingPathExtension().lastPathComponent, fallback: "App")
                let item = RemoteApplication(name: name, key: key(registration.bundleID), windows: [])
                entries.append(Entry(item: item, owner: nil, approval: registration, windows: [:]))
            }
        }
        return entries.sorted { $0.item.name.localizedStandardCompare($1.item.name) == .orderedAscending }
    }

    private static func thumbnail(_ window: SCWindow) async throws -> Data {
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let scale = min(1, 288 / max(window.frame.width, window.frame.height))
        let configuration = SCStreamConfiguration()
        configuration.width = max(1, Int(window.frame.width * scale))
        configuration.height = max(1, Int(window.frame.height * scale))
        configuration.showsCursor = false
        configuration.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { configuration.includeChildWindows = false }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: configuration)
        guard image.width <= 320, image.height <= 320,
              let jpeg = NSBitmapImageRep(cgImage: image).representation(using: .jpeg, properties: [.compressionFactor: 0.58]),
              jpeg.count <= Reply.maximumThumbnailBytes else { throw DeskError.invalid("窗口预览不可用") }
        return jpeg
    }

    private static func identity(_ window: SCWindow) -> MacApplicationWindowAccess.Identity {
        .init(title: window.title ?? "", bounds: window.frame)
    }

    /// A window can be closed, replaced or restored between discovery and selection.
    private static func restore(_ window: SCWindow, target: Target, allowed: () -> Bool) async throws {
        guard allowed() else { throw DeskError.invalid("还原窗口需要控制权限") }
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: false)
        try await target.validate()
        guard allowed() else { throw DeskError.invalid("还原窗口需要控制权限") }
        let candidates = content.windows.filter {
            $0.windowLayer == 0 && $0.owningApplication?.processID == target.owner.processIdentifier
                && $0.owningApplication?.bundleIdentifier == target.owner.bundleIdentifier
        }
        // An application selection uses its visible windows first. Never expand its other documents.
        if target.windowID == nil && candidates.contains(where: \.isOnScreen) { return }
        let stale = DeskError.invalid("所选窗口已变化或无法还原，请刷新")
        guard let current = candidates.first(where: { $0.windowID == window.windowID }) else { throw stale }
        if !current.isOnScreen {
            guard identity(current) == identity(window),
                  MacApplicationWindowAccess.restore(identity(current), candidates: candidates.map(identity),
                                                     owner: target.owner, allowed: allowed) else { throw stale }
        }
        let pid = target.owner.processIdentifier, id = current.windowID
        let deadline = SessionClock.now + 5
        var restoration = MacApplicationWindowAccess.Restoration()
        repeat {
            try await Task.sleep(for: .milliseconds(100))
            let frame = await Task.detached(priority: .userInitiated) {
                MacApplicationWindow.visible().first { $0.pid == pid && $0.id == id && $0.layer == 0 }?.bounds
            }.value
            guard !target.owner.isTerminated, allowed() else { throw stale }
            if restoration.settled(frame, at: SessionClock.now) { return }
        } while SessionClock.now < deadline
        throw stale
    }

    func resolve(_ request: RemoteApplicationRequest, policy: MacApplicationSharing, unattended: Bool = false,
                 mayLaunch: @escaping () -> Bool) async throws -> Target {
        guard request.operation == .select, let id = request.applicationID, let entry = catalog[id],
              policy.revision == catalogRevision, let catalogScope, catalogScope.available,
              catalogScope == policy.scope(unattended: unattended) else {
            throw DeskError.invalid("应用列表已过期，请刷新")
        }
        let window = request.windowID.flatMap { entry.windows[$0] }
        guard request.windowID == nil || window != nil else { throw DeskError.invalid("所选窗口不在该应用中") }
        let owner: NSRunningApplication
        if let running = entry.owner {
            owner = running
        } else {
            guard request.activate == true, let approval = entry.approval, policy.mode == .registered, mayLaunch() else {
                throw DeskError.invalid("打开登记的应用需要控制权限")
            }
            let revision = policy.revision
            do {
                owner = try await approval.launch { policy.revision == revision && mayLaunch() }
            } catch { throw DeskError.invalid("应用未能启动，请检查本机登记和签名") }
        }
        let title = entry.item.windows.first(where: { $0.id == request.windowID })?.title
        let target = Target(owner: owner, name: entry.item.name, windowID: window?.windowID,
                            title: title, approval: entry.approval)
        try await target.validate()
        if entry.item.requiresRestore(entry.item.windows.first { $0.id == request.windowID }) {
            guard catalogScope.unattended, request.activate == true,
                  let restore = window ?? entry.item.windows.first.flatMap({ entry.windows[$0.id] }) else {
                throw DeskError.invalid("还原窗口需要控制权限")
            }
            try await Self.restore(restore, target: target) {
                self.catalog[id] != nil && self.catalogRevision == policy.revision && mayLaunch()
            }
        }
        return target
    }

    /// An activating browser can briefly grow a border, even though its window ID stays the same.
    /// Bind the video and input together only after two matching snapshots across the animation.
    struct CaptureGeometry {
        private var previous: MacApplicationLayout?

        mutating func ready(_ layout: MacApplicationLayout?, captureFrame: CGRect) -> Bool {
            guard let layout, layout.windowID == nil || captureFrame == layout.bounds else {
                previous = nil
                return false
            }
            defer { previous = layout }
            return layout == previous
        }
    }

    @available(macOS 14.2, *)
    static func prepare(_ target: Target, preferredDisplay: CGDirectDisplayID, settings: StreamSettings,
                        viewport: VideoViewport?, waitForLaunch: Bool, activateIfAllowed: () -> Bool = { false })
        async throws -> (Active, ScreenStreamer.CapturePlan) {
        let pid = target.owner.processIdentifier
        let deadline = SessionClock.now + (waitForLaunch ? 8 : 2)
        var geometry = CaptureGeometry()
        var requestedActivation = false
        repeat {
            try Task.checkCancellation()
            let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
            try Task.checkCancellation()
            guard !target.owner.isTerminated else { throw DeskError.invalid("应用已经退出") }
            let windows = MacApplicationWindow.visible()
            let candidates = content.windows.filter {
                $0.isOnScreen && $0.windowLayer == 0 && $0.owningApplication?.processID == pid &&
                $0.owningApplication?.bundleIdentifier == target.owner.bundleIdentifier &&
                (target.windowID == nil || $0.windowID == target.windowID)
            }
            let displays = content.displays.filter { display in
                candidates.contains { $0.frame.intersects(display.frame) }
            }
            if let display = displays.first(where: { $0.displayID == preferredDisplay }) ?? displays.first,
               let window = candidates.first(where: { $0.frame.intersects(display.frame) }),
               let layout = MacApplicationLayout.resolve(pid: pid, windowID: target.windowID,
                                                        display: display.frame, windows: windows) {
                if !requestedActivation, activateIfAllowed() {
                    requestedActivation = true
                    target.activate(in: layout)
                }
                if geometry.ready(layout, captureFrame: window.frame) {
                    let plan = try ScreenStreamer.prepareApplication(window: window, display: display, crop: layout.crop,
                                                                     settings: settings, viewport: viewport)
                    let input = MacApplicationInput.live(owner: target.owner, layout: layout)
                    let active = Active(target: target, input: input, displayID: display.displayID,
                                        focused: target.owner.isActive && input.isFocused(in: windows))
                    return (active, plan)
                }
            } else {
                geometry = CaptureGeometry()
            }
            guard SessionClock.now < deadline else { break }
            try await Task.sleep(for: .milliseconds(150))
        } while !Task.isCancelled
        throw DeskError.invalid("找不到可共享的窗口，请打开或还原窗口后刷新")
    }

    func requiresLaunch(_ request: RemoteApplicationRequest) -> Bool {
        request.applicationID.flatMap { catalog[$0]?.item.requiresLaunch } == true
    }
}
