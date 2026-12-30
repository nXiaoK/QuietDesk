import Foundation
import QuietDeskCore
import ScreenCaptureKit

@MainActor
final class SelectedWindowPicker: NSObject, SCContentSharingPickerObserver {
    private static weak var active: SelectedWindowPicker?
    private let picker = SCContentSharingPicker.shared
    private var windowMonitor: Task<Void, Never>?
    private var selection: CheckedContinuation<SCContentFilter, Error>?
    private var onEnd: ((String) -> Void)?

    func select(onEnd: @escaping (String) -> Void) async throws -> SCContentFilter {
        try await withTaskCancellationHandler {
            try Task.checkCancellation()
            if let previous = Self.active, previous !== self { previous.fail(CancellationError()) }
            Self.active = self
            self.onEnd = onEnd
            return try await withCheckedThrowingContinuation { continuation in
                selection = continuation
                var configuration = SCContentSharingPickerConfiguration()
                configuration.allowedPickerModes = .singleWindow
                configuration.allowsChangingSelectedContent = false
                if let bundleID = Bundle.main.bundleIdentifier { configuration.excludedBundleIDs = [bundleID] }
                picker.defaultConfiguration = configuration
                picker.maximumStreamCount = 1
                picker.add(self)
                picker.isActive = true
                picker.present(using: .window)
            }
        } onCancel: {
            Task { @MainActor in self.stop() }
        }
    }

    func stop() {
        guard onEnd != nil else { return }
        onEnd = nil
        windowMonitor?.cancel()
        windowMonitor = nil
        picker.remove(self)
        if Self.active === self {
            picker.isActive = false
            Self.active = nil
        }
        selection?.resume(throwing: CancellationError())
        selection = nil
    }

    /// A window can close while its application and the last encoded frame remain alive.
    func monitorWindow(_ windowID: CGWindowID, owner: pid_t) {
        windowMonitor?.cancel()
        windowMonitor = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                let available = await Self.windowExists(windowID, owner: owner)
                guard let self, !Task.isCancelled else { return }
                if !available {
                    fail(DeskError.invalid("所选窗口已关闭或不可用，协助已结束"))
                    return
                }
            }
        }
    }

    nonisolated static func windowExists(_ windowID: CGWindowID, owner: pid_t) async -> Bool {
        let entries = CGWindowListCopyWindowInfo(.optionIncludingWindow, windowID) as? [[String: Any]]
        return entries?.contains {
            $0[kCGWindowNumber as String] as? CGWindowID == windowID &&
            $0[kCGWindowOwnerPID as String] as? pid_t == owner
        } == true
    }

    func applicationDidTerminate() {
        fail(DeskError.invalid("登记的 App 已退出，协助已结束"))
    }

    private func fail(_ error: Error) {
        let waiting = selection
        let end = onEnd
        selection = nil
        stop()
        if let waiting { waiting.resume(throwing: error) }
        else { end?(error.localizedDescription) }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didCancelFor stream: SCStream?) {
        Task { @MainActor in
            self.fail(DeskError.invalid("已取消窗口选择，协助已结束"))
        }
    }

    nonisolated func contentSharingPicker(_ picker: SCContentSharingPicker, didUpdateWith filter: SCContentFilter,
                                          for stream: SCStream?) {
        let isInitialSelection = stream == nil
        Task { @MainActor in
            guard let selection = self.selection, isInitialSelection else {
                self.fail(DeskError.invalid("系统共享范围已更改，协助已结束"))
                return
            }
            self.selection = nil
            selection.resume(returning: filter)
        }
    }

    nonisolated func contentSharingPickerStartDidFailWithError(_ error: Error) {
        Task { @MainActor in self.fail(error) }
    }
}
