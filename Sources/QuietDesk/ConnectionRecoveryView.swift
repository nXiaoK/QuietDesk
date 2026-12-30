#if SWIFT_PACKAGE
import QuietDeskCore
#endif
import SwiftUI

struct ReconnectWait: Equatable {
    let attempt: Int
    let delay: TimeInterval
    let reason: String
    let deadline: TimeInterval

    init(attempt: Int, delay: TimeInterval, reason: String, now: TimeInterval) {
        self.attempt = attempt
        self.delay = delay
        self.reason = reason
        deadline = now + delay
    }

    func remainingSeconds(at now: TimeInterval) -> Int {
        Int(min(delay, max(0, deadline - now)).rounded(.up))
    }

    func countdown(at now: TimeInterval) -> String {
        let seconds = remainingSeconds(at: now)
        return seconds > 0 ? QuietDeskText.secondsUntilRetry(seconds, attempt: attempt)
            : QuietDeskText.format("即将开始第 %lld 次重连", Int64(attempt))
    }

    var status: String { "等待第 \(attempt) 次重连 · \(reason)" }
}

struct ConnectionRecoveryPresentation {
    enum State { case paused, waiting, connecting, disconnected }
    let state: State
    let title: String
    let detail: String
    let reason: String?
    let actionTitle: String

    init(
        reconnecting: Bool,
        paused: Bool,
        wait: ReconnectWait?,
        status: String,
        now: TimeInterval,
        connecting: Bool = false,
        failure: String? = nil,
        disconnectedActionTitle: String = QuietDeskText.text("返回连接"),
        isDedicatedSessionWindow: Bool = false,
        hostUpdateStatus: String? = nil
    ) {
        if reconnecting, let hostUpdateStatus {
            state = wait == nil ? .connecting : .waiting
            title = QuietDeskText.text("等待被控端更新重启")
            detail = hostUpdateStatus
            reason = wait?.countdown(at: now)
            actionTitle = QuietDeskText.text("取消连接")
        } else if reconnecting && paused {
            state = .paused
            title = QuietDeskText.text("空闲暂停，等待返回窗口")
            detail = status
            reason = nil
            actionTitle = QuietDeskText.text("停止重连")
        } else if reconnecting, let wait {
            state = .waiting
            title = QuietDeskText.text("连接中断，等待自动重连")
            detail = wait.countdown(at: now)
            reason = wait.reason
            actionTitle = QuietDeskText.text("停止重连")
        } else if reconnecting {
            state = .connecting
            title = QuietDeskText.text("连接中断，正在自动重连…")
            detail = status
            reason = nil
            actionTitle = QuietDeskText.text("停止重连")
        } else if connecting {
            state = .connecting
            title = QuietDeskText.text("正在建立加密连接…")
            detail = status
            reason = nil
            actionTitle = QuietDeskText.text("取消连接")
        } else if let failure, !failure.isEmpty {
            state = .disconnected
            title = QuietDeskText.text("连接未建立或已断开")
            detail = QuietDeskText.text(failure)
            reason = nil
            actionTitle = disconnectedActionTitle
        } else if isDedicatedSessionWindow {
            state = .disconnected
            title = QuietDeskText.text("远程连接已结束")
            detail = QuietDeskText.text("可关闭此窗口返回主界面，或重新连接此设备。")
            reason = nil
            actionTitle = disconnectedActionTitle
        } else {
            state = .disconnected
            title = QuietDeskText.text("尚未连接")
            detail = QuietDeskText.text("退出全屏后输入地址和配对码")
            reason = nil
            actionTitle = disconnectedActionTitle
        }
    }

    var showsActivity: Bool { state == .connecting }
    var symbol: String {
        switch state {
        case .paused: return "pause.circle"
        case .waiting: return "clock.arrow.circlepath"
        case .connecting: return "arrow.triangle.2.circlepath"
        case .disconnected: return "desktopcomputer"
        }
    }
}

struct ConnectionRecoveryView: View {
    let reconnecting: Bool
    let paused: Bool
    let wait: ReconnectWait?
    let status: String
    let now: () -> TimeInterval
    let stop: () -> Void
    let returnToConnection: () -> Void
    var connecting: Bool = false
    var failure: String? = nil
    var disconnectedActionTitle: String = QuietDeskText.text("返回连接")
    var isDedicatedSessionWindow: Bool = false
    var retry: (() -> Void)? = nil
    var reverifyID: (() -> Void)? = nil
    var hostUpdateStatus: String? = nil
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency

    var body: some View {
        TimelineView(.periodic(from: .now, by: 1)) { _ in
            let presentation = ConnectionRecoveryPresentation(
                reconnecting: reconnecting,
                paused: paused,
                wait: wait,
                status: status,
                now: now(),
                connecting: connecting,
                failure: failure,
                disconnectedActionTitle: disconnectedActionTitle,
                isDedicatedSessionWindow: isDedicatedSessionWindow,
                hostUpdateStatus: hostUpdateStatus
            )
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 10) {
                    if presentation.showsActivity {
                        ProgressView().controlSize(.small)
                    } else {
                        Image(systemName: presentation.symbol)
                            .font(.system(size: 18, weight: .medium))
                            .foregroundStyle(DeskPalette.secondary)
                            .accessibilityHidden(true)
                    }
                    Text(presentation.title)
                        .font(.headline)
                        .accessibilityAddTraits(.isHeader)
                }

                Text(QuietDeskText.text(presentation.detail))
                    .font(.system(size: 13.5))
                    .foregroundStyle(DeskPalette.ink)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)

                if let reason = presentation.reason {
                    Text(QuietDeskText.text(reason))
                        .font(.system(size: 12.5))
                        .foregroundStyle(DeskPalette.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if reconnecting {
                    Text(QuietDeskText.text("键盘鼠标暂不发送；可随时取消重连。"))
                        .font(.system(size: 12))
                        .foregroundStyle(DeskPalette.secondary)
                }

                HStack(spacing: 8) {
                    Spacer(minLength: 0)
                    if reconnecting || connecting {
                        Button(presentation.actionTitle, action: stop)
                            .buttonStyle(DeskButtonStyle(.secondary))
                    } else {
                        Button(presentation.actionTitle, action: returnToConnection)
                            .buttonStyle(DeskButtonStyle(retry == nil ? .primary : .secondary))
                        if let reverifyID {
                            Button(QuietDeskText.text("输入验证码"), action: reverifyID)
                                .buttonStyle(DeskButtonStyle(.secondary))
                        }
                        if let retry {
                            Button(QuietDeskText.text("重新连接"), action: retry)
                                .buttonStyle(DeskButtonStyle(.primary))
                        }
                    }
                }
                .padding(.top, 8)
            }
            .padding(24)
            .frame(maxWidth: 430)
            .foregroundStyle(DeskPalette.ink)
            .background {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(DeskPalette.cardBackground)
                    .shadow(color: reduceTransparency ? .clear : .black.opacity(0.09), radius: 15, y: 5)
            }
            .overlay { RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(DeskPalette.hairline) }
        }
    }
}
