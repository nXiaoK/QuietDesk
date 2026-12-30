import AppKit
import SwiftUI
import QuietDeskCore

@MainActor
final class HostRecordingCard {
    private let card = HostDrawerCard()
    private var presentedAt: TimeInterval = 0

    func show(_ notice: MacHostSessionTools.RecordingNotice, sessionName: String, decide: @escaping (RecordingTicket, Bool) -> Void,
              stop: @escaping () -> Void) {
        switch notice {
        case .requested(let ticket):
            presentedAt = SessionClock.uptime
            let deny = { decide(ticket, false) }
            card.show(QuietDeskText.text("会话录制") + " · " + sessionName, tab: .capture,
                      required: true, activate: true, close: deny) {
                VStack(alignment: .leading, spacing: 12) {
                    Text(QuietDeskText.text("允许录制本次共享画面？")).font(.headline)
                    Text(QuietDeskText.format("%@ 将把共享画面保存在其设备上。此次请求只录制视频。你可以随时停止授权。", sessionName))
                        .foregroundStyle(DeskPalette.secondary).fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Spacer()
                        Button(QuietDeskText.text("拒绝"), action: deny).keyboardShortcut(.cancelAction)
                        Button(QuietDeskText.text("允许录制")) { [weak self] in
                            guard self?.isLocalConfirmation == true else { return }
                            decide(ticket, true)
                        }
                    }
                }
            }
        case .authorized:
            card.show(QuietDeskText.text("已允许录制本次共享画面") + " · " + sessionName, tab: .capture, required: false, close: stop) {
                VStack(alignment: .leading, spacing: 12) {
                    Label(QuietDeskText.format("%@ 可在其设备上保存共享视频。", sessionName), systemImage: "record.circle.fill")
                        .foregroundStyle(DeskPalette.coral)
                    Button(QuietDeskText.text("撤回录制许可"), role: .destructive, action: stop)
                }
            }
        }
    }

    private var isLocalConfirmation: Bool {
        guard !ScreenLockState.isLockedOnConsole, let event = NSApp.currentEvent, let source = event.cgEvent else {
            return false
        }
        return PortMappingManager.acceptsApproval(type: event.type,
            sourcePID: source.getIntegerValueField(.eventSourceUnixProcessID),
            timestamp: event.timestamp, requestedAt: presentedAt)
    }

    func dismiss() { card.dismiss() }
}
