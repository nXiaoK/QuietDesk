import AppKit
import QuietDeskCore
import SwiftUI

/// A target can be withdrawn and requested again at the same address. Each
/// presentation is bound to its own target and local input time boundary.
@MainActor
final class PortMappingApprovalCard {
    private weak var manager: PortMappingManager?
    private var target: PortMappingTarget?
    private var presentation: UUID?
    private var presentedAt = TimeInterval.infinity
    private let card: HostDrawerCard

    init(manager: PortMappingManager, drawer: HostSessionDrawer? = nil) {
        self.manager = manager
        card = HostDrawerCard(drawer: drawer)
    }

    func refresh() { render(activate: false) }

    func present(_ selected: PortMappingTarget? = nil) {
        if let selected, manager?.pendingTargets.contains(selected) == true { target = selected }
        render(activate: true)
        if selected != nil { card.focus() }
    }

    private func render(activate: Bool) {
        guard let manager else { close(); return }
        if target.map(manager.pendingTargets.contains) != true { target = manager.pendingTargets.first }
        guard let target else { close(); return }
        let token = UUID()
        presentation = token
        presentedAt = ProcessInfo.processInfo.systemUptime
        let reject: () -> Void = { [weak self] in self?.respond(target, token: token, allow: false) }
        let explanation = manager.usesAccountOnlyGrants
            ? "允许后，通过本次账号共享连接的设备可以访问此地址和端口。停止共享后授权失效。"
            : "允许后，持有当前配对码的设备都可访问此地址和端口。可在「本机映射授权」撤回。"
        let count = manager.pendingTargets.count
        card.show(QuietDeskText.text("TCP 端口映射"), tab: .devices, required: true, activate: activate, close: reject) {
            VStack(alignment: .leading, spacing: 14) {
                Text(QuietDeskText.text("允许访问这个 TCP 服务？")).font(.headline)
                Text(verbatim: target.mappingAddress).font(.system(.body, design: .monospaced))
                    .fixedSize(horizontal: false, vertical: true)
                Text(QuietDeskText.text(explanation)).fixedSize(horizontal: false, vertical: true)
                Text(QuietDeskText.format("%d 个待确认目标", count)).foregroundStyle(.secondary)
                HStack {
                    Button(QuietDeskText.text("拒绝"), role: .cancel, action: reject)
                        .keyboardShortcut(.defaultAction)
                    Button(QuietDeskText.text("允许此目标")) { [weak self] in self?.respond(target, token: token, allow: true) }
                }
            }
        }
    }

    private func respond(_ target: PortMappingTarget, token: UUID, allow: Bool) {
        guard presentation == token, self.target == target, let manager, manager.pendingTargets.contains(target) else { return }
        if allow {
            guard let event = NSApp.currentEvent, event.timestamp >= presentedAt else { return }
        }
        // The manager performs the independent event-type and PID check.
        manager.decide(target, allow: allow)
    }

    func close() {
        target = nil
        presentation = nil
        presentedAt = .infinity
        card.dismiss()
    }
}
