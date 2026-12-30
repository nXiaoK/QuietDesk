import AppKit
import Carbon
import QuietDeskCore
import ScreenCaptureKit
import UniformTypeIdentifiers

/// A candidate list is a separate input-method surface, not a child of the
/// selected document. Never use a display screenshot to fill in missing pixels.
@MainActor
final class MacApplicationCandidates {
    static let maximumBytes = 96 * 1024
    private var task: Task<Void, Never>?
    private var epoch: UUID?
    private var lastKey: TimeInterval = 0
    private var revision: UInt64 = 0
    private var displayed = false
    private var transmit: ((Message) -> Void)?
    private let currentProvider: () -> Provider?
    private let owns: (Provider, pid_t) -> Bool
    private let screenshot: (MacApplicationWindow, Provider) async throws -> Data?

    init(currentProvider: @escaping () -> Provider? = { Provider.current() },
         owns: @escaping (Provider, pid_t) -> Bool = { $0.owns(pid: $1) },
         screenshot: @escaping @MainActor (MacApplicationWindow, Provider) async throws -> Data? = {
             try await MacApplicationCandidates.capture($0, provider: $1)
         }) {
        self.currentProvider = currentProvider
        self.owns = owns
        self.screenshot = screenshot
    }

    struct Provider: Equatable {
        let bundleID: String
        let sourceID: String

        static func current() -> Self? {
            guard let source = TISCopyCurrentKeyboardInputSource()?.takeRetainedValue() else { return nil }
            func string(_ key: CFString) -> String? {
                guard let raw = TISGetInputSourceProperty(source, key) else { return nil }
                return Unmanaged<CFString>.fromOpaque(raw).takeUnretainedValue() as String
            }
            guard let id = string(kTISPropertyBundleID), !id.isEmpty,
                  let sourceID = string(kTISPropertyInputSourceID),
                  let type = string(kTISPropertyInputSourceType),
                  type == kTISTypeKeyboardInputMode as String || type == kTISTypeKeyboardInputMethodWithoutModes as String
            else { return nil }
            return Provider(bundleID: id, sourceID: sourceID)
        }

        func owns(bundle: String, executable: URL) -> Bool {
            guard bundle == bundleID, executable.isFileURL else { return false }
            let path = executable.resolvingSymlinksInPath().standardizedFileURL.path
            let roots = ["/System/Library/Input Methods/", "/Library/Input Methods/",
                         FileManager.default.homeDirectoryForCurrentUser.path + "/Library/Input Methods/"]
            return roots.contains(where: path.hasPrefix) && path.contains("/Contents/MacOS/")
        }

        func owns(pid: pid_t) -> Bool {
            guard let owner = NSRunningApplication(processIdentifier: pid), !owner.isTerminated,
                  let bundle = owner.bundleIdentifier, let executable = owner.executableURL else { return false }
            return owns(bundle: bundle, executable: executable)
        }
    }

    /// Reject preference windows, menus, ambiguous floating surfaces and panels
    /// belonging to an input method other than the one currently in use.
    static func panel(in windows: [MacApplicationWindow], layout: MacApplicationLayout,
                      belongsToProvider: (pid_t) -> Bool) -> MacApplicationWindow? {
        var match: MacApplicationWindow?
        for window in windows {
            let rect = window.bounds
            guard window.pid != layout.pid, window.layer > 0, window.layer < Int(CGWindowLevelForKey(.screenSaverWindow)),
                  (44...1200).contains(rect.width), (18...400).contains(rect.height),
                  rect.intersects(layout.bounds.insetBy(dx: -24, dy: -48)),
                  belongsToProvider(window.pid) else { continue }
            guard match == nil else { return nil }
            match = window
        }
        return match
    }

    private static func capture(_ panel: MacApplicationWindow, provider: Provider) async throws -> Data? {
        let content = try await SCShareableContent.excludingDesktopWindows(true, onScreenWindowsOnly: true)
        guard !Task.isCancelled,
              let window = content.windows.first(where: { $0.windowID == panel.id }),
              window.isOnScreen, window.windowLayer == panel.layer, window.frame == panel.bounds,
              window.owningApplication?.processID == panel.pid,
              window.owningApplication?.bundleIdentifier == provider.bundleID,
              provider.owns(pid: panel.pid) else { return nil }
        let filter = SCContentFilter(desktopIndependentWindow: window)
        let config = SCStreamConfiguration()
        let scale = min(2, 1800 / panel.bounds.width, 640 / panel.bounds.height)
        config.width = Int(panel.bounds.width * scale)
        config.height = Int(panel.bounds.height * scale)
        config.showsCursor = false
        config.ignoreShadowsSingleWindow = true
        if #available(macOS 14.2, *) { config.includeChildWindows = false }
        let image = try await SCScreenshotManager.captureImage(contentFilter: filter, configuration: config)
        guard !Task.isCancelled, image.width <= 1800, image.height <= 640 else { return nil }
        let bitmap = NSBitmapImageRep(cgImage: image)
        guard let data = bitmap.representation(using: .jpeg, properties: [.compressionFactor: 0.84]),
              !data.isEmpty, data.count <= maximumBytes else { return nil }
        return data
    }

    static func message(epoch: UUID, jpeg: Data?) -> Message {
        var data = withUnsafeBytes(of: epoch.uuid) { Data($0) }
        if let jpeg { data.append(jpeg) }
        return Message(.applicationCandidates, data)
    }

    static func matches(_ payload: Data, epoch: UUID) -> Bool {
        payload.prefix(16).elementsEqual(withUnsafeBytes(of: epoch.uuid) { Data($0) })
    }

    static func decode(_ payload: Data, for epoch: UUID) -> CGImage? {
        guard payload.count > 16, payload.count <= maximumBytes + 16, matches(payload, epoch: epoch) else { return nil }
        let options = [kCGImageSourceShouldCache: false] as CFDictionary
        guard let source = CGImageSourceCreateWithData(payload.dropFirst(16) as CFData, options),
              CGImageSourceGetType(source) as String? == UTType.jpeg.identifier, CGImageSourceGetCount(source) == 1,
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, options) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int, (1...1800).contains(width),
              let height = properties[kCGImagePropertyPixelHeight] as? Int, (1...640).contains(height)
        else { return nil }
        return CGImageSourceCreateImageAtIndex(source, 0, options)
    }

    func stop() {
        task?.cancel()
        task = nil
        if displayed, let epoch { transmit?(Self.message(epoch: epoch, jpeg: nil)) }
        displayed = false
        epoch = nil
        transmit = nil
    }

    /// Coalesce fast keys. Sample only while the selected application has recent
    /// keyboard activity. Once visible, check for dismissal without streaming idle images.
    func key(_ input: MacApplicationInput, allowed: @escaping () -> Bool, send: @escaping (Message) -> Void) {
        revision &+= 1
        lastKey = SessionClock.now
        if task != nil && epoch == input.epoch { return }
        stop()
        guard let provider = currentProvider() else { return }
        transmit = send
        epoch = input.epoch
        task = Task { [weak self] in
            var sampled: UInt64?
            var lastFrame: TimeInterval = 0
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(sampled == nil ? 45 : 85)) } catch { return }
                guard let self, self.epoch == input.epoch else { return }
                guard SessionClock.now - lastKey < (displayed ? 20 : 0.65),
                      allowed(), currentProvider() == provider, let rows = input.windowsForKeyboard() else { break }
                let ownsPanel = { [owns] (pid: pid_t) in owns(provider, pid) }
                guard let panel = Self.panel(in: rows, layout: input.layout, belongsToProvider: ownsPanel) else {
                    if displayed {
                        send(Self.message(epoch: input.epoch, jpeg: nil))
                        displayed = false
                        sampled = nil
                    }
                    continue
                }
                guard sampled != revision || SessionClock.now - lastFrame > 1.2 else { continue }
                let attempt = revision
                guard let jpeg = try? await screenshot(panel, provider) else { continue }
                guard !Task.isCancelled, allowed(), currentProvider() == provider,
                      let current = input.windowsForKeyboard() else { break }
                guard revision == attempt,
                      Self.panel(in: current, layout: input.layout, belongsToProvider: ownsPanel) == panel else { continue }
                sampled = attempt
                lastFrame = SessionClock.now
                displayed = true
                send(Self.message(epoch: input.epoch, jpeg: jpeg))
            }
            if !Task.isCancelled { self?.stop() }
        }
    }
}
