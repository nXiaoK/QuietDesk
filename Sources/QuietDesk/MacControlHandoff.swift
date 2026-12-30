import QuietDeskCore
import SwiftUI

@MainActor
final class MacControlHandoff: ObservableObject {
    @Published private(set) var available = false
    @Published private(set) var requested = false
    private(set) var locallyWithdrawn = false
    private weak var extensions: AppleSessionExtensions?
    private var send: ((Message) -> Void)?
    private var changed: (() -> Void)?
    private var withdrawn: (() -> Void)?

    private enum Signal: String, Codable {
        case request, withdraw, grant, reset
    }

    func register(in extensions: AppleSessionExtensions, viewer: Bool, changed: @escaping () -> Void,
                  withdrawn: @escaping () -> Void, send: @escaping (Message) -> Void) {
        self.extensions = extensions
        self.send = send
        self.changed = changed
        self.withdrawn = withdrawn
        extensions.register(.controlHandoff, requiring: .controlHandoff, consent: {
            .init(hostAllows: true, viewerAllows: true)
        }, onEnd: { [weak self] in
            self?.available = false
            self?.requested = false
            self?.send = nil
        }) { [weak self] in
            guard let self, available else { return }
            let signal = try Wire.readJSON(Signal.self, $0.payload)
            switch (viewer, signal) {
            case (false, .request):
                if !requested { requested = true; changed() }
            case (false, .withdraw):
                requested = false
                withdrawn()
                changed()
            case (true, .grant):
                if requested {
                    requested = false
                    locallyWithdrawn = false
                    changed()
                }
            case (true, .reset):
                requested = false
                changed()
            default: throw DeskError.invalid("交接控制消息方向无效")
            }
        }
    }

    func negotiated() {
        guard let grants = extensions?.capabilities?.negotiated else { return }
        available = grants.contains(.controlHandoff) && grants.contains(.sessionPermissions)
    }

    func request() {
        guard available, !requested else { return }
        requested = true
        transmit(.request)
        changed?()
    }

    func withdraw() {
        guard available else { return }
        requested = false
        locallyWithdrawn = true
        withdrawn?()
        transmit(.withdraw)
        changed?()
    }

    func grant() {
        guard available, requested else { return }
        requested = false
        transmit(.grant)
    }

    func reset() {
        guard available else { return }
        requested = false
        transmit(.reset)
    }

    private func transmit(_ signal: Signal) {
        if let message = try? Wire.json(.controlHandoff, signal) { send?(message) }
    }
}

struct MacControlHandoffControls: View {
    @ObservedObject var handoff: MacControlHandoff
    let controlling: Bool
    let canRequest: Bool
    let request: () -> Void

    var body: some View {
        if handoff.available {
            if controlling {
                Button("交还键鼠控制", action: handoff.withdraw)
            } else if handoff.requested {
                Text("等待主持人授予本机键鼠控制").foregroundStyle(.secondary)
                Button("撤回控制申请", action: handoff.withdraw)
            } else {
                Button("申请控制对方屏幕", action: request).disabled(!canRequest)
            }
        }
    }
}
