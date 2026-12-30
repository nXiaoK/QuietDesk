#if os(iOS)
import QuietDeskCore
import SwiftUI
import UIKit

struct MobilePortMappingSheet: View {
    @ObservedObject var manager: MobilePortMappingManager
    let savedRecords: [ConnectionRecord]
    @ObservedObject var account: MobileAccountManager
    private enum Destination: Hashable {
        case saved(UUID), account(UUID)
    }
    @Environment(\.dismiss) private var dismiss

    @State private var showingEditor = false
    @State private var titleDraft = ""
    @State private var selectedDevice: Destination?
    @State private var targetHostDraft = "127.0.0.1"
    @State private var targetPortDraft = "3000"
    @State private var localPortDraft = "0"
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            List {
                if manager.rules.isEmpty {
                    ContentUnavailableView(
                        "暂无 TCP 端口映射规则",
                        systemImage: "arrow.left.arrow.right.square",
                        description: Text("将远端电脑上的回环或局域网服务（如 127.0.0.1:3000、SSH、Web 调试端口）加密映射为本机 127.0.0.1 端口")
                    )
                } else {
                    ForEach(manager.rules) { rule in
                        let recordName = rule.accountDeviceID.flatMap { id in accountPeers.first(where: { $0.uuid == id })?.name }
                            ?? savedRecords.first(where: { $0.id == rule.deviceRecordID })?.displayName
                            ?? (rule.accountDeviceID != nil ? "账号设备" : "未知设备")
                        let state = manager.states[rule.id] ?? .stopped
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(rule.displayTitle)
                                        .font(.headline)
                                    Text("\(recordName) · 远端 \(rule.targetHost):\(rule.targetPort)")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Toggle("", isOn: Binding(
                                    get: { manager.isActive(rule.id) },
                                    set: { on in
                                        if on { manager.startRule(rule.id) }
                                        else { manager.stopRule(rule.id) }
                                    }
                                ))
                                .labelsHidden()
                            }

                            HStack {
                                Text(stateDescription(state, configuredPort: rule.localPort))
                                    .font(.caption)
                                    .foregroundStyle(stateColor(state))
                                Spacer()
                                if case .listening(let boundPort, _) = state {
                                    Button("复制本机地址") {
                                        UIPasteboard.general.string = "127.0.0.1:\(boundPort)"
                                    }
                                    .font(.caption)
                                }
                            }
                        }
                        .swipeActions {
                            Button(role: .destructive) {
                                manager.deleteRule(rule.id)
                            } label: {
                                Label("删除", systemImage: "trash")
                            }
                        }
                    }
                }
            }
            .navigationTitle("TCP 端口映射")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button("关闭") { dismiss() }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        selectedDevice = initialDestination
                        titleDraft = ""
                        targetHostDraft = "127.0.0.1"
                        targetPortDraft = "3000"
                        localPortDraft = "0"
                        showingEditor = true
                    } label: {
                        Label("添加规则", systemImage: "plus")
                    }
                    .disabled(initialDestination == nil)
                }
            }
            .sheet(isPresented: $showingEditor) {
                NavigationStack {
                    Form {
                        Section("远端主机与目标服务") {
                            Picker("远端设备", selection: $selectedDevice) {
                                ForEach(savedRecords) { rec in
                                    Text(rec.displayName).tag(Optional(Destination.saved(rec.id)))
                                }
                                ForEach(accountPeers) { peer in
                                    Text(peer.name + " · 账号设备").tag(Optional(Destination.account(peer.uuid)))
                                }
                            }
                            TextField("规则备注（可选）", text: $titleDraft)
                            TextField("远端目标 IP（如 127.0.0.1 或 192.168.1.2）", text: $targetHostDraft)
                                .keyboardType(.numbersAndPunctuation)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled()
                            TextField("远端目标端口（1-65535）", text: $targetPortDraft)
                                .keyboardType(.numberPad)
                        }
                        Section {
                            TextField("本机回环端口（0 表示自动分配）", text: $localPortDraft)
                                .keyboardType(.numberPad)
                        } header: {
                            Text("本机监听（127.0.0.1）")
                        } footer: {
                            Text("端口映射全程经过 quietdesk-mapping/1 独立密钥 TLS 加密，支持直连与自研中继线路。")
                        }
                    }
                    .navigationTitle("新建端口映射")
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showingEditor = false }
                        }
                        ToolbarItem(placement: .confirmationAction) {
                            Button("保存并启用") {
                                saveNewRule()
                            }
                        }
                    }
                }
            }
            .alert("无法保存映射规则", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("好", role: .cancel) { errorMessage = nil }
            } message: {
                Text(errorMessage ?? "")
            }
        }
    }

    private var accountPeers: [AccountPeerState] {
        guard account.snapshot?.phase == .loggedIn else { return [] }
        return account.snapshot?.devices.filter { !$0.isSelf && $0.status != .viewerOnly && $0.status != .needsUpgrade } ?? []
    }

    private var initialDestination: Destination? {
        savedRecords.first.map { .saved($0.id) } ?? accountPeers.first.map { .account($0.uuid) }
    }

    private func saveNewRule() {
        guard let selected = selectedDevice ?? initialDestination else {
            errorMessage = "请先添加至少一台远端设备"
            return
        }
        let devID: UUID
        let accountDeviceID: UUID?
        switch selected {
        case .saved(let id): (devID, accountDeviceID) = (id, nil)
        case .account(let id): (devID, accountDeviceID) = (id, id)
        }
        guard let tPort = UInt16(targetPortDraft.trimmingCharacters(in: .whitespacesAndNewlines)), tPort > 0 else {
            errorMessage = "请输入 1 至 65535 之间的远端目标端口"
            return
        }
        let lPort = UInt16(localPortDraft.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 0
        do {
            let rule = try manager.upsertRule(
                title: titleDraft,
                deviceRecordID: devID,
                targetHost: targetHostDraft,
                targetPort: tPort,
                localPort: lPort,
                accountDeviceID: accountDeviceID
            )
            showingEditor = false
            manager.startRule(rule.id)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func stateDescription(_ state: PortMappingState, configuredPort: UInt16) -> String {
        switch state {
        case .authorizing:
            return "正在请求被控端授权…"
        case .listening(let port, let conns):
            return "已就绪 · 127.0.0.1:\(port)（活动连接 \(conns)）"
        case .targetFailed(let port, let reason):
            return "127.0.0.1:\(port) 目标连接失败：\(reason)"
        case .failed(let reason):
            return "失败：\(reason)"
        case .stopped:
            return configuredPort == 0 ? "未启用（自动分配端口）" : "未启用（预设 127.0.0.1:\(configuredPort)）"
        }
    }

    private func stateColor(_ state: PortMappingState) -> Color {
        switch state {
        case .listening: return .green
        case .authorizing: return .orange
        case .targetFailed, .failed: return .red
        case .stopped: return .secondary
        }
    }
}
#endif
