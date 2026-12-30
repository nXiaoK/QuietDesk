import AppKit
import Combine

@MainActor
final class FocusedDevicePreview: ObservableObject {
    enum Target: Equatable {
        case record(UUID)
        case account(AccountInstallationBinding, UUID)
    }

    struct Selection: Equatable {
        let target: Target
        let isFocused: Bool
    }

    private var selection: Selection?
    private var request: Task<Void, Never>?
    @Published private var preview: DeviceCardPreview?

    func update(_ newSelection: Selection?, fetch: @escaping @MainActor () async -> DeviceCardPreview? = { nil }) {
        guard newSelection != selection else { return }
        request?.cancel()
        request = nil
        // Keep the current device's authorized frame until a refresh succeeds.
        if newSelection?.target != selection?.target { preview = nil }
        selection = newSelection
        guard newSelection?.isFocused == true else { return }
        request = Task { [weak self] in
            guard !Task.isCancelled else { return }
            let result = await fetch()
            guard !Task.isCancelled, let self else { return }
            self.request = nil
            if let result, result.image != nil { self.preview = result }
        }
    }

    func image(for visibleTarget: Target?) -> CGImage? {
        visibleTarget == selection?.target ? preview?.image : nil
    }
}
