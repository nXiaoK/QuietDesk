#if os(iOS)
import QuietDeskCore
import SwiftUI

struct MobileRelaySettingsSheet: View {
    private enum EditorRoute: Identifiable {
        case scanner
        case manual(MobileRelayStore.OfflineRevision?)
        case review(MobileRelayCode, MobileRelayStore.OfflineRevision?)
        case export(MobileRelayStore.OfflineRevision)

        var id: String {
            switch self {
            case .scanner: "scanner"
            case .manual(let revision): "edit:" + (revision?.endpoint.address ?? "")
            case .review(let code, _): "review:" + code.endpoint.address
            case .export(let revision): "export:" + revision.endpoint.address
            }
        }
    }

    @Environment(\.dismiss) private var dismiss
    let relayStore: MobileRelayStore
    let currentNodes: [MobileRelayNodeRecord]?
    let onChanged: () -> Void

    init(relayStore: MobileRelayStore, currentNodes: [MobileRelayNodeRecord]? = nil, onChanged: @escaping () -> Void) {
        self.relayStore = relayStore
        self.currentNodes = currentNodes
        self.onChanged = onChanged
    }

    @State private var nodes: [MobileRelayNodeRecord] = []
    @State private var editorRoute: EditorRoute?
    @State private var probeStatusByNode: [String: String] = [:]
    @State private var probingNodeID: String?

    @State private var deleting: MobileRelayStore.OfflineRevision?

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Button {
                        editorRoute = .manual(nil)
                    } label: {
                        Label(QuietDeskText.text("添加中继"), systemImage: "plus")
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.borderedProminent)
                    Button { editorRoute = .scanner } label: {
                        Label(QuietDeskText.text("扫码导入中继"), systemImage: "qrcode.viewfinder")
                    }
                    .buttonStyle(.bordered)
                } footer: {
                    Text(QuietDeskText.text("本机中继只保存在此设备上。接入码不会上传到账号，也不会自动加入互助或计费。"))
                }
                Section(QuietDeskText.text("本机中继")) {
                    if nodes.allSatisfy({ $0.accountRelayID != nil }) {
                        Text(QuietDeskText.text("尚未添加本机中继")).foregroundStyle(.secondary)
                    }
                    ForEach(nodes.filter { $0.accountRelayID == nil }) { node in
                        row(node)
                            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                                Button(role: .destructive) { deleting = revision(node) } label: {
                                    Label(QuietDeskText.text("删除"), systemImage: "trash")
                                }
                            }
                    }
                }
                if nodes.contains(where: { $0.accountRelayID != nil }) {
                    Section {
                        ForEach(nodes.filter { $0.accountRelayID != nil }) { row($0) }
                    } header: {
                        Text(QuietDeskText.text("来自账号"))
                    } footer: {
                        Text(QuietDeskText.text("账号节点由服务器管理。需要调整时，请到互助页管理节点。"))
                    }
                }
            }
            .navigationTitle(QuietDeskText.text("自建中继"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(QuietDeskText.text("完成")) { dismiss() }
                }
            }
            .onAppear { reloadNodes() }
            .onChange(of: currentNodes) { _, _ in reloadNodes() }
            .sheet(item: $editorRoute) { route in
                switch route {
                case .scanner:
                    MobileQRScannerSheet(onRelay: { code in
                        editorRoute = .review(code, relayStore.offlineRevision(code.endpoint))
                    }, onManualEntry: {
                        editorRoute = .manual(nil)
                    })
                case .manual(let current):
                    MobileRelayNodeEditorSheet(relayStore: relayStore, revision: current, onSaved: changed)
                case .review(let code, let current):
                    MobileRelayImportSheet(code: code, revision: current, store: relayStore, onSaved: changed)
                case .export(let current):
                    MobileRelayExportSheet(revision: current, store: relayStore)
                }
            }
            .alert(QuietDeskText.text("删除本机中继"), isPresented: Binding(
                get: { deleting != nil }, set: { if !$0 { deleting = nil } }), presenting: deleting) { current in
                Button(QuietDeskText.text("删除"), role: .destructive) {
                    do {
                        try relayStore.remove(current.endpoint, reviewed: current)
                        changed()
                    } catch { probeStatusByNode[current.endpoint.address] = error.localizedDescription }
                }
                Button(QuietDeskText.text("取消"), role: .cancel) {}
            } message: { current in
                Text(QuietDeskText.format("确定删除“%@”及其本机密钥？依赖它的连接将无法通过该节点建立。", current.endpoint.address))
            }
        }
    }

    private func row(_ node: MobileRelayNodeRecord) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(node.customName.isEmpty ? node.endpoint.address : node.customName).font(.headline)
            if !node.customName.isEmpty {
                Text(node.endpoint.address).font(.callout).foregroundStyle(.secondary)
            }
            Text([QuietDeskText.text("QDP1 UDP 打洞"), QuietDeskText.text(node.peerAssist.title)].joined(separator: " · "))
                .font(.caption).foregroundStyle(.secondary)
            if let fp = node.pinnedFingerprint {
                Text(QuietDeskText.text("固定证书 SHA-256") + " · " + fp.prefix(23) + "…")
                    .font(.caption2.monospaced()).foregroundStyle(.secondary)
            } else {
                Text(QuietDeskText.text("使用系统信任证书")).font(.caption).foregroundStyle(.secondary)
            }
            if node.accountRelayID == nil {
                Toggle(QuietDeskText.text("启用本机中继"), isOn: Binding(
                    get: { node.isEnabled },
                    set: { enabled in
                        guard let current = revision(node) else { return }
                        do {
                            try relayStore.setEnabled(enabled, reviewed: current)
                            changed()
                        } catch { probeStatusByNode[node.id] = error.localizedDescription }
                    }
                )).font(.subheadline)
            }
            HStack(spacing: 8) {
                Button { runInspect(node) } label: {
                    if probingNodeID == node.id { ProgressView() }
                    else { Label(QuietDeskText.text("测速与鉴权"), systemImage: "speedometer") }
                }.disabled(probingNodeID != nil || !node.isEnabled)
                Spacer(minLength: 0)
                if node.accountRelayID == nil {
                    Button {
                        if let current = revision(node) { editorRoute = .export(current) }
                    } label: {
                        Label(QuietDeskText.text("显示离线二维码"), systemImage: "qrcode").labelStyle(.iconOnly)
                    }
                    Menu {
                        Button {
                            if let current = revision(node) { editorRoute = .manual(current) }
                        } label: {
                            Label(QuietDeskText.text("编辑节点"), systemImage: "pencil")
                        }
                        Button(role: .destructive) { deleting = revision(node) } label: {
                            Label(QuietDeskText.text("删除本机中继"), systemImage: "trash")
                        }
                    } label: {
                        Label(QuietDeskText.text("更多"), systemImage: "ellipsis").labelStyle(.iconOnly)
                    }
                }
            }
            .buttonStyle(.bordered).font(.subheadline)
            if let status = probeStatusByNode[node.id] {
                Text(status).font(.caption).foregroundStyle(.secondary)
            }
        }.padding(.vertical, 6)
    }

    private func revision(_ node: MobileRelayNodeRecord) -> MobileRelayStore.OfflineRevision? {
        guard let revision = relayStore.offlineRevision(node.endpoint), revision.node == node else {
            reloadNodes()
            probeStatusByNode[node.id] = QuietDeskText.text("节点已变化，请重新选择。")
            return nil
        }
        return revision
    }

    private func reloadNodes() {
        nodes = relayStore.nodes()
        probeStatusByNode.removeAll()
    }

    private func changed() {
        reloadNodes()
        onChanged()
    }

    private func runInspect(_ node: MobileRelayNodeRecord) {
        let current = node.accountRelayID == nil ? relayStore.offlineRevision(node.endpoint) : nil
        probingNodeID = node.id
        Task {
            do {
                let (measurement, info) = try await relayStore.inspectNode(endpoint: node.endpoint, requiring: node.accountRelayID)
                let rttText = measurement.milliseconds.map { String(format: "%.0f ms", $0) } ?? "—"
                let caps = RelayNodeNaming.capabilityLabel(info.capabilities)
                let ver = info.versionStatus.badgeText
                await MainActor.run {
                    if probingNodeID == node.id { probingNodeID = nil }
                    guard relayStore.node(for: node.endpoint, requiring: node.accountRelayID) == node,
                          current == nil || relayStore.offlineRevision(node.endpoint) == current else { return }
                    probeStatusByNode[node.id] = [QuietDeskText.text("节点在线"), rttText, ver, caps].joined(separator: " · ")
                }
            } catch {
                await MainActor.run {
                    if probingNodeID == node.id { probingNodeID = nil }
                    guard relayStore.node(for: node.endpoint, requiring: node.accountRelayID) == node,
                          current == nil || relayStore.offlineRevision(node.endpoint) == current else { return }
                    probeStatusByNode[node.id] = QuietDeskText.text("检测失败。请检查地址、证书和接入密钥。")
                }
            }
        }
    }
}
#endif
