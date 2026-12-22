import Foundation
import SwiftUI

/// This preference belongs to one account on this device. Only the kernel
/// receives the revision. The UI never assumes a write has succeeded.
public struct AccountTelemetry: Equatable, Sendable {
    public enum Kind: CaseIterable, Sendable { case incidents, connections }
    public let kind: Kind
    public let server: String
    private let accountID: String
    private let deviceUUID: String
    let revision: String
    public var enabled: Bool { !revision.isEmpty }

    public static func available(_ snapshot: AccountStateSnapshot?) -> [Self] {
        Kind.allCases.compactMap { Self(snapshot, kind: $0) }
    }

    public init?(_ snapshot: AccountStateSnapshot?, kind: Kind = .incidents) {
        guard let state = snapshot, state.phase == .loggedIn, let account = state.account,
              !state.server.url.isEmpty else { return nil }
        let features = state.server.features
        let supported = kind == .connections ? features.connectionReports : features.clientIncidents
        let revision = (kind == .connections ? state.connectionReportRevision : state.telemetryRevision) ?? ""
        guard (revision.isEmpty && supported == true) || Self.valid(revision) else { return nil }
        self.kind = kind
        self.server = state.server.url
        self.accountID = account.id.uuidString.lowercased()
        self.deviceUUID = state.device.uuid.uuidString.lowercased()
        self.revision = revision
    }

    private static func valid(_ revision: String) -> Bool {
        revision.utf8.count == 32 && revision.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    private struct Change: Encodable {
        let server, accountID, deviceUUID, revision: String
        let enabled: Bool
    }

    private struct Receipt: Decodable { let revision: String? }

    public func setEnabled(_ enabled: Bool, through bridge: any AccountKernelBridge) async throws {
        guard self.enabled != enabled else { return }
        let params = Change(server: server, accountID: accountID, deviceUUID: deviceUUID, revision: revision, enabled: enabled)
        let operation = kind == .connections ? "account.connectionReports.set" : "account.telemetry.set"
        let response: Receipt = try await bridge.call(operation, params: params)
        let next = response.revision ?? ""
        guard enabled ? Self.valid(next) : next.isEmpty else {
            throw DeskError.invalid(QuietDeskText.text("未能确认诊断设置，请刷新后重试。"))
        }
    }
}

@MainActor
public struct AccountTelemetryToggle: View {
    private let preference: AccountTelemetry
    private let canEnable: () -> Bool
    private let apply: (AccountTelemetry, Bool) -> Void
    @State private var pending: AccountTelemetry?

    public init(_ preference: AccountTelemetry, canEnable: @escaping () -> Bool = { true },
                apply: @escaping (AccountTelemetry, Bool) -> Void) {
        self.preference = preference
        self.canEnable = canEnable
        self.apply = apply
    }

    private var connections: Bool { preference.kind == .connections }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Toggle(connections ? QuietDeskText.text("发送本设备的连接诊断") : QuietDeskText.text("发送本设备的故障统计"), isOn: Binding(
                get: { preference.enabled },
                set: { enabled in
                    if !enabled {
                        apply(preference, false)
                    } else if canEnable() {
                        pending = preference
                    }
                }
            ))
            .accessibilityIdentifier(connections ? "connectionReportConsent" : "clientIncidentConsent")
            .disabled(!preference.enabled && !canEnable())
            Text(connections
                 ? QuietDeskText.text("按次记录远程连接和传输切换。管理员可查看和导出，最多保留 14 天。")
                 : QuietDeskText.text("统计连接失败、系统报告的崩溃和卡顿。按天汇总，保留 14 天。"))
                .font(.footnote).foregroundStyle(.secondary)
            Text(verbatim: preference.server).font(.footnote).foregroundStyle(.secondary)
            if !preference.enabled && !canEnable() {
                Text(QuietDeskText.text("请先结束本机被控会话，再在本机开启。")).font(.footnote)
            }
        }
        .onChange(of: preference) { _, _ in pending = nil }
        .onDisappear { pending = nil }
        .alert(connections ? QuietDeskText.text("允许发送本设备的连接诊断？") : QuietDeskText.text("允许发送本设备的故障统计？"), isPresented: .init(
            get: { pending != nil }, set: { if !$0 { pending = nil } }
        ), presenting: pending) { reviewed in
            Button(QuietDeskText.text("取消"), role: .cancel) {}
            Button(QuietDeskText.text("允许发送")) {
                if canEnable(), reviewed == preference { apply(reviewed, true) }
            }
        } message: { reviewed in
            if reviewed.kind == .connections {
                Text(QuietDeskText.format("接收服务器 %@\n开启后自动发送每次新连接的时间、结果、设备平台、传输路径、质量指标和切换事件。管理员可按账号和设备查看和导出。不发送画面、输入、剪贴板、密码、连接地址或原始日志。关闭后停止上报并清空待发送记录。", reviewed.server))
            } else {
                Text(QuietDeskText.format("接收服务器 %@\n请求使用设备签名，服务器可识别来源。仅上报版本、平台、架构、角色、阶段及错误分类，不发送画面、输入、剪贴板、连接地址或原始日志。可随时关闭。", reviewed.server))
            }
        }
    }
}
