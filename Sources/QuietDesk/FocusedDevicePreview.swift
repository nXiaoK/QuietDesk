import AppKit
import Combine

@MainActor
final class FocusedDevicePreview: ObservableObject {
    enum Target: Equatable {
        case record(UUID)
        case account(AccountInstallationBinding, UUID)
    }

    private var target: Target?
    private var request: Task<Void, Never>?
    @Published private var preview: DeviceCardPreview?

    func focus(_ newTarget: Target?, fetch: @escaping @MainActor () async -> DeviceCardPreview? = { nil }) {
        guard newTarget != target else { return }
        request?.cancel()
        request = nil
        target = newTarget
        preview = nil
        guard newTarget != nil else { return }
        request = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await fetch()
            guard !Task.isCancelled else { return }
            self?.preview = result
            self?.request = nil
        }
    }

    func image(for visibleTarget: Target?) -> CGImage? {
        visibleTarget == target ? preview?.image : nil
    }
}
