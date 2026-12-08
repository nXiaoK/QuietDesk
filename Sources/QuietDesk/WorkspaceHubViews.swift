import AppKit
import QuietDeskCore
import SwiftUI

struct DeskUnderlineTabs<Tab: Hashable>: View {
    let tabs: [(id: Tab, title: String)]
    @Binding var selection: Tab
    var badge: (Tab) -> (text: String, tint: Color)? = { _ in nil }
    var canSelect: (Tab) -> Bool = { _ in true }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            tabStrip(distributed: true)
            ScrollView(.horizontal, showsIndicators: false) {
                tabStrip(distributed: false)
            }
        }
        .background(alignment: .bottom) {
            Rectangle()
                .fill(DeskPalette.hairline)
                .frame(height: 1)
        }
    }

    private func tabStrip(distributed: Bool) -> some View {
        HStack(spacing: 0) {
            ForEach(tabs, id: \.id) { tab in
                let isSelected = selection == tab.id
                let isEnabled = canSelect(tab.id)
                Button {
                    selection = tab.id
                } label: {
                    HStack(spacing: 6) {
                        Text(tab.title)
                            .font(.system(size: 12.5, weight: isSelected ? .semibold : .medium))
                            .fixedSize(horizontal: true, vertical: false)
                        if let tag = badge(tab.id) {
                            Circle()
                                .fill(tag.tint)
                                .frame(width: 6, height: 6)
                                .accessibilityLabel(tag.text)
                        }
                    }
                    .foregroundStyle(isSelected ? DeskPalette.accent : DeskPalette.secondary)
                    .frame(height: 36)
                    .overlay(alignment: .bottom) {
                        if isSelected {
                            RoundedRectangle(cornerRadius: 1)
                                .fill(DeskPalette.accent)
                                .frame(height: 2)
                        }
                    }
                    .padding(.horizontal, 10)
                    .frame(maxWidth: distributed ? .infinity : nil)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(!isEnabled)
                .opacity(isEnabled ? 1 : 0.52)
                .accessibilityAddTraits(isSelected ? .isSelected : [])
            }
        }
    }
}

/// Places settings groups side by side when their controls have room and stacks at narrow window widths.
struct DeskSettingsColumns<Leading: View, Trailing: View>: View {
    var minimumColumnWidth: CGFloat = 300
    @ViewBuilder let leading: () -> Leading
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        DeskSettingsColumnLayout(minimumColumnWidth: minimumColumnWidth) {
            leading().frame(maxWidth: .infinity, alignment: .leading)
            trailing().frame(maxWidth: .infinity, alignment: .leading)
        }
    }
}

private struct DeskSettingsColumnLayout: Layout {
    let minimumColumnWidth: CGFloat
    private let gap: CGFloat = 16

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let width: CGFloat
        if let proposedWidth = proposal.width, proposedWidth.isFinite {
            width = proposedWidth
        } else {
            let idealColumnWidth = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
            width = max(minimumColumnWidth, idealColumnWidth) * CGFloat(subviews.count) + gaps(subviews.count)
        }

        let arrangement = arrange(width: width, count: subviews.count)
        let sizes = subviews.map { $0.sizeThatFits(arrangement.proposal) }
        let height = arrangement.sideBySide
            ? sizes.map(\.height).max() ?? 0
            : sizes.map(\.height).reduce(0, +) + gaps(subviews.count)
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        let arrangement = arrange(width: bounds.width, count: subviews.count)
        var origin = bounds.origin
        for subview in subviews {
            subview.place(at: origin, anchor: .topLeading, proposal: arrangement.proposal)
            if arrangement.sideBySide {
                origin.x += arrangement.columnWidth + gap
            } else {
                origin.y += subview.sizeThatFits(arrangement.proposal).height + gap
            }
        }
    }

    private func gaps(_ count: Int) -> CGFloat {
        CGFloat(max(0, count - 1)) * gap
    }

    private func arrange(width: CGFloat, count: Int) -> (sideBySide: Bool, columnWidth: CGFloat, proposal: ProposedViewSize) {
        let columnWidth = (width - gaps(count)) / CGFloat(count)
        let sideBySide = columnWidth >= minimumColumnWidth
        return (sideBySide, columnWidth, ProposedViewSize(width: sideBySide ? columnWidth : width, height: nil))
    }
}

struct DeskSettingsPageTabs<Tab: Hashable, Content: View>: View {
    let tabs: [(id: Tab, title: String)]
    @Binding var selection: Tab
    var badge: (Tab) -> (text: String, tint: Color)? = { _ in nil }
    var canSelect: (Tab) -> Bool = { _ in true }
    var prefersSidebar = false
    @ViewBuilder let content: () -> Content

    var body: some View {
        GeometryReader { geometry in
            let showSidebar = prefersSidebar && geometry.size.width >= 740
            HStack(spacing: 0) {
                if showSidebar {
                    sidebar
                    Divider()
                }
                VStack(alignment: .leading, spacing: 0) {
                    if !showSidebar {
                        DeskUnderlineTabs(tabs: tabs, selection: $selection, badge: badge, canSelect: canSelect)
                            .padding(.horizontal, 22)
                            .padding(.top, 4)
                    }
                    content()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                }
            }
        }
        .background(DeskPalette.canvasBackground)
    }

    private var sidebar: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 4) {
                ForEach(tabs, id: \.id) { tab in
                    let selected = selection == tab.id
                    Button {
                        selection = tab.id
                    } label: {
                        VStack(alignment: .leading, spacing: 3) {
                            Text(tab.title)
                                .font(.system(size: 12, weight: selected ? .semibold : .medium))
                            if let notice = badge(tab.id) {
                                Text(notice.text).font(.caption2).foregroundStyle(notice.tint)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 7)
                        .padding(.horizontal, 9)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(selected ? DeskPalette.accent : DeskPalette.ink)
                    .background(selected ? DeskPalette.selection : .clear, in: RoundedRectangle(cornerRadius: 7))
                    .disabled(!canSelect(tab.id))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                }
            }
            .padding(10)
        }
        .frame(width: 142)
        .background(DeskPalette.cardBackground)
    }
}

struct DeskSettingsPageHeading: View {
    let title: String
    var detail: String? = nil
    var badgeText: String? = nil
    var badgeTint: Color = DeskPalette.emerald

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(alignment: .center, spacing: 10) {
                Text(title)
                    .font(.system(size: 25, weight: .bold))
                    .foregroundStyle(DeskPalette.ink)
                    .accessibilityAddTraits(.isHeader)
                if let badgeText {
                    DeskPillBadge(text: badgeText, symbol: "circle.fill", tint: badgeTint)
                }
            }
            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 13))
                    .foregroundStyle(DeskPalette.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }
}

struct DeskWorkspaceCardTitle: View {
    let title: String
    let symbol: String

    var body: some View {
        HStack {
            Text(title)
                .font(.system(size: 15, weight: .semibold))
                .foregroundStyle(DeskPalette.ink)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 8)
            Image(systemName: symbol)
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(DeskPalette.accent)
                .accessibilityHidden(true)
        }
    }
}

struct DeskWorkspaceGlyph: View {
    let symbol: String
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size >= 44 ? 19 : 15, weight: .medium))
            .foregroundStyle(DeskPalette.accent)
            .frame(width: size, height: size)
            .background(DeskPalette.selection, in: RoundedRectangle(cornerRadius: 9))
            .accessibilityHidden(true)
    }
}

enum NetworkWorkspaceSubTab: String, CaseIterable, Hashable {
    case overview
    case viewerMappings
    case tailnet
    case accountLines
    case relayNodes
    case hostApprovals
}

enum DiagnosticsWorkspaceSubTab: String, CaseIterable, Hashable {
    case benchmark
    case traffic
}

enum PreferencesWorkspaceSubTab: String, CaseIterable, Hashable {
    case keyboard
    case privacy
    case connectionDefaults
    case updates
}

private enum NetworkWorkspacePage: Hashable {
    case network(NetworkWorkspaceSubTab)
    case diagnostics(DiagnosticsWorkspaceSubTab)

    static let tabs: [(id: Self, title: String)] = [
        (.network(.overview), "线路总览"),
        (.network(.viewerMappings), "端口映射"),
        (.network(.relayNodes), "自托管中继"),
        (.network(.tailnet), "Tailscale"),
        (.network(.hostApprovals), "本机映射授权"),
        (.diagnostics(.benchmark), "线路实测"),
        (.diagnostics(.traffic), "地址流量")
    ]
}

struct NetworkWorkspaceView: View {
    @ObservedObject var viewer: DeskModel
    @ObservedObject var host: DeskModel
    @ObservedObject var portMappings: PortMappingManager
    @ObservedObject private var benchmarkStore: RouteQualityBenchmarkStore
    @ObservedObject private var account: AccountModel
    @ObservedObject private var tailnet: EmbeddedTailnet
    @Binding var subTab: NetworkWorkspaceSubTab
    @Binding var preferredDeviceID: UUID?
    let openBenchmarkForRecord: (ConnectionRecord?) -> Void
    let openDiagnostics: (DiagnosticsWorkspaceSubTab) -> Void
    @State private var showDirectRouteDetails = false
    @State private var showAccountRouteDetails = false

    init(
        viewer: DeskModel,
        host: DeskModel,
        portMappings: PortMappingManager,
        subTab: Binding<NetworkWorkspaceSubTab>,
        preferredDeviceID: Binding<UUID?>,
        openBenchmarkForRecord: @escaping (ConnectionRecord?) -> Void,
        openDiagnostics: @escaping (DiagnosticsWorkspaceSubTab) -> Void
    ) {
        self.viewer = viewer
        self.host = host
        self.portMappings = portMappings
        self._benchmarkStore = ObservedObject(wrappedValue: viewer.routeBenchmarkStore)
        self._account = ObservedObject(wrappedValue: viewer.services.account)
        self._tailnet = ObservedObject(wrappedValue: viewer.services.tailnet)
        self._subTab = subTab
        self._preferredDeviceID = preferredDeviceID
        self.openBenchmarkForRecord = openBenchmarkForRecord
        self.openDiagnostics = openDiagnostics
    }

    private var showsAccountLines: Bool { AccountLinePresentation.showsLines(account.snapshot) }

    private var visibleSubTab: NetworkWorkspaceSubTab {
        subTab == .accountLines && !showsAccountLines ? .tailnet : subTab
    }

    private var visiblePages: [(id: NetworkWorkspacePage, title: String)] {
        var pages = NetworkWorkspacePage.tabs
        if showsAccountLines {
            pages.insert((.network(.accountLines), "账号线路"), at: 4)
        }
        return pages
    }

    var body: some View {
        DeskSettingsPageTabs(
            tabs: visiblePages,
            selection: Binding(
                get: { .network(visibleSubTab) },
                set: { page in
                    switch page {
                    case .network(let tab): subTab = tab
                    case .diagnostics(let tab): openDiagnostics(tab)
                    }
                }
            ),
            badge: { page in
                if page == .network(.hostApprovals) && host.portMappings.hostApprovalPending {
                    return ("待确认请求", DeskPalette.amber)
                }
                return nil
            },
            prefersSidebar: true
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch visibleSubTab {
                    case .overview:
                        routeOverview
                        OutboundProxySettingsView()
                    case .viewerMappings:
                        PortMappingView(
                            model: viewer,
                            manager: portMappings,
                            done: {},
                            embedded: true,
                            workspaceDeviceID: $preferredDeviceID
                        ) { record in
                            deviceRouteSummaryCard(for: record)
                        }
                    case .relayNodes:
                        DeskSettingsPageHeading(
                            title: "自托管中继",
                            detail: "两端主动连接同一自建节点；配置在下次共享或连接时生效"
                        )
                        RelaySettingsView(
                            enabled: viewer.relayEnabled,
                            nodes: viewer.manualRelayNodes,
                            deviceID: viewer.relayDeviceID,
                            locked: viewer.relaySettingsLocked,
                            nodeNames: viewer.manualRelayNodeNames, accountNodes: viewer.accountRelayNodes,
                            measurements: viewer.relayNodeMeasurements,
                            nodeInfos: viewer.relayNodeInfos,
                            probing: viewer.relayProbing,
                            measure: { viewer.measureRelayNodes() },
                            embedded: true,
                            loadTrust: viewer.relayCertificate,
                            saveNode: viewer.saveRelayNode(address:name:accessCode:certificate:),
                            save: viewer.saveRelayConfiguration(enabled:nodes:nodeNames:deviceID:)
                        )
                    case .tailnet:
                        TailnetSettingsView(tailnet: tailnet)
                    case .accountLines:
                        AccountNetworkLinesView(account: account, tailnet: tailnet)
                    case .hostApprovals:
                        DeskSettingsPageHeading(title: "本机映射授权")
                        PortMappingHostView(
                            model: host,
                            manager: host.portMappings,
                            done: {},
                            embedded: true
                        )
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 20)
                .frame(maxWidth: 920, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .background(DeskPalette.canvasBackground)
    }

    private var routeOverview: some View {
        let relayNodeCount = viewer.relayNodes.count
        return VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                DeskSettingsPageHeading(title: "网络与线路")
                Spacer(minLength: 0)
                Button {
                    openDiagnostics(.benchmark)
                } label: {
                    Label("线路实测", systemImage: "speedometer")
                }
                .buttonStyle(DeskButtonStyle(.secondary))
            }
            DeskSurfaceCard(padding: 16, cornerRadius: 14) {
                VStack(alignment: .leading, spacing: 10) {
                    DeskWorkspaceCardTitle(title: "连接线路", symbol: "point.3.connected.trianglepath.dotted")
                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 0) {
                        GridRow {
                            Text("线路")
                            Text("本机状态")
                            Text("用途")
                            Color.clear.frame(width: 1, height: 1)
                        }
                        .font(.caption)
                        .foregroundStyle(DeskPalette.secondary)
                        .frame(minHeight: 28, alignment: .leading)
                        .accessibilityHidden(true)

                        Divider().gridCellUnsizedAxes(.horizontal)
                        routeRow("局域网直连", symbol: "cable.connector", status: "按需连接", detail: "按地址和端口连接") {
                            routeDetailsButton("局域网直连") { showDirectRouteDetails = true }
                                .popover(isPresented: $showDirectRouteDetails, arrowEdge: .bottom) {
                                    routeExplanation("局域网直连", detail: "同一局域网内可使用被控端的共享地址与端口。实际连通性在发起连接时确认。")
                                }
                        }
                        Divider().gridCellUnsizedAxes(.horizontal)
                        tailnetRouteRow("Tailscale", snapshot: tailnet.official, detail: "官方组网")
                        Divider().gridCellUnsizedAxes(.horizontal)
                        tailnetRouteRow("Headscale", snapshot: tailnet.custom, detail: "自建组网")
                        Divider().gridCellUnsizedAxes(.horizontal)
                        routeRow(
                            "自托管中继", symbol: "server.rack",
                            status: relayNodeCount == 0 ? "未配置" : "已配置 \(relayNodeCount) 个",
                            detail: "管理中继节点"
                        ) {
                            routeDetailsButton("自托管中继") { subTab = .relayNodes }
                        }
                        Divider().gridCellUnsizedAxes(.horizontal)
                        routeRow("账号线路", symbol: "person.crop.circle", status: accountRouteStatus,
                                 tint: account.snapshot?.phase == .suspended ? DeskPalette.amber : DeskPalette.secondary,
                                 detail: "账号服务提供") {
                            routeDetailsButton("账号线路") {
                                if showsAccountLines { subTab = .accountLines }
                                else { showAccountRouteDetails = true }
                            }
                            .popover(isPresented: $showAccountRouteDetails, arrowEdge: .bottom) {
                                routeExplanation("账号线路", detail: "登录 QuietDesk 账号后，可在此查看和管理该账号的线路。")
                            }
                        }
                    }
                    Divider()
                    Text("设备连通性和实际路径在会话建立时确认。")
                        .font(.caption)
                        .foregroundStyle(DeskPalette.secondary)
                }
            }
        }
    }

    private var accountRouteStatus: String {
        switch account.snapshot?.phase {
        case .loggedIn: return account.snapshot?.lines.isEmpty == true ? "暂无线路" : "按需协商"
        case .suspended: return "账号受限"
        default: return "需要登录"
        }
    }

    private func tailnetRouteRow(_ title: String, snapshot: EmbeddedTailnet.NodeSnapshot, detail: String) -> some View {
        let status = snapshot.isRunning ? "已连接" : (snapshot.enabled ? "未连接" : "未启用")
        return routeRow(title, symbol: "point.3.connected.trianglepath.dotted", status: status,
                        tint: snapshot.isRunning ? DeskPalette.emerald : DeskPalette.secondary, detail: detail) {
            routeDetailsButton(title) { subTab = .tailnet }
        }
    }

    private func routeRow<Action: View>(
        _ title: String, symbol: String, status: String, tint: Color = DeskPalette.secondary, detail: String,
        @ViewBuilder action: () -> Action
    ) -> some View {
        GridRow {
            HStack(spacing: 9) {
                DeskWorkspaceGlyph(symbol: symbol)
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(DeskPalette.ink)
            }
            DeskPillBadge(text: status, symbol: "circle.fill", tint: tint)
                .fixedSize()
            Text(detail)
                .font(.system(size: 12))
                .foregroundStyle(DeskPalette.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
            action()
                .gridColumnAlignment(.trailing)
        }
        .frame(minHeight: 50, alignment: .leading)
    }

    private func routeDetailsButton(_ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 6) {
                Text("详情")
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
            }
            .fixedSize()
        }
        .buttonStyle(DeskButtonStyle(.quiet, compact: true))
        .accessibilityLabel("查看\(title)详情")
    }

    private func routeExplanation(_ title: String, detail: String) -> some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline)
            Text(detail)
                .foregroundStyle(DeskPalette.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(16)
        .frame(width: 300, alignment: .leading)
    }

    @ViewBuilder
    private func deviceRouteSummaryCard(for record: ConnectionRecord) -> some View {
        let descriptor = viewer.buildRouteBenchmarkTargetDescriptor(for: record)
        let runs = descriptor.hasIdentity ? benchmarkStore.archive.runs(matching: descriptor) : []
        let assessment = RouteBenchmarkHistoryEvaluator.assess(runs: runs, targetOverride: descriptor)

        DeskSurfaceCard(padding: 14, cornerRadius: 10) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("线路质量档案")
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(DeskPalette.ink)
                        .accessibilityAddTraits(.isHeader)
                    if let assessment {
                        DeskPillBadge(
                            text: "综合 \(assessment.overallScore) 分",
                            tint: assessment.overallGrade.deskTint
                        )
                    }
                }

                if let assessment {
                    if let best = assessment.recommendedRoute {
                        Text("长期推荐 · \(best.candidate.displayTitle(relayNodeNames: viewer.relayNodeNames))")
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(DeskPalette.ink)
                            .fixedSize(horizontal: false, vertical: true)
                            .help(best.candidate.subtitle)
                    }
                    Text(assessment.recommendationReason)
                        .font(.caption)
                        .foregroundStyle(DeskPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else {
                    Text("尚未执行过线路质量实测。实测可对比直连与各中继节点的帧率、延迟和 UDP 丢包。")
                        .font(.caption)
                        .foregroundStyle(DeskPalette.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 10) {
                    if let assessment {
                        Text("累计 \(assessment.runCount) 次实测 · \(assessment.overallGrade.title)")
                            .font(.caption)
                            .foregroundStyle(DeskPalette.secondary)
                    }
                    Spacer(minLength: 0)
                    Button {
                        openBenchmarkForRecord(record)
                    } label: {
                        Label("前往线路实测…", systemImage: "speedometer")
                    }
                    .buttonStyle(DeskButtonStyle(.secondary, compact: true))
                    .disabled(viewer.active || viewer.working)
                }

                if let assessment, !assessment.routeSummaries.isEmpty {
                    DisclosureGroup("候选线路概览") {
                        VStack(alignment: .leading, spacing: 7) {
                            ForEach(Array(assessment.routeSummaries.prefix(3))) { item in
                                HStack {
                                    Text(item.candidate.displayTitle(relayNodeNames: viewer.relayNodeNames))
                                        .font(.system(size: 11.5, weight: .medium))
                                        .fixedSize(horizontal: false, vertical: true)
                                        .help(item.candidate.subtitle)
                                    Spacer(minLength: 6)
                                    if let rtt = item.meanRTTMilliseconds {
                                        Text(String(format: "延迟 %.1f ms", rtt))
                                    }
                                    if let loss = item.meanUDPLossPercent {
                                        Text(String(format: "丢包 %.1f%%", loss))
                                    }
                                    if let fps = item.meanFPS {
                                        Text(String(format: "%.0f fps", fps))
                                    }
                                }
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(DeskPalette.secondary)
                            }
                        }
                        .padding(.top, 7)
                    }
                    .font(.system(size: 12))
                }
            }
        }
    }
}

struct DiagnosticsWorkspaceView: View {
    @ObservedObject var models: DeskModels
    @ObservedObject var viewer: DeskModel
    @ObservedObject var history: TrafficHistoryFeed
    @Binding var subTab: DiagnosticsWorkspaceSubTab
    @Binding var benchmarkTargetRecord: ConnectionRecord?
    let openNetwork: (NetworkWorkspaceSubTab) -> Void
    @State private var inlineRunner: RouteQualityBenchmarkRunner?

    var body: some View {
        DeskSettingsPageTabs(
            tabs: NetworkWorkspacePage.tabs,
            selection: Binding(
                get: { .diagnostics(subTab) },
                set: { page in
                    switch page {
                    case .network(let tab): openNetwork(tab)
                    case .diagnostics(let tab): subTab = tab
                    }
                }
            ),
            badge: { page in
                if page == .network(.hostApprovals) && models.host.portMappings.hostApprovalPending {
                    return ("待确认请求", DeskPalette.amber)
                }
                return nil
            },
            canSelect: { !viewer.isRunningRouteBenchmark || $0 == .diagnostics(subTab) }
        ) {
            switch subTab {
            case .benchmark:
                if let runner = inlineRunner {
                    RouteQualityBenchmarkView(
                        runner: runner,
                        onConnectCandidate: { candidate, record in
                            runner.shutdown()
                            DispatchQueue.main.async {
                                _ = models.connectUsingBenchmarkCandidate(candidate, record: record)
                            }
                        },
                        onClose: {
                            runner.shutdown()
                        },
                        embedded: true,
                        availableRecords: viewer.connections,
                        selectedTargetRecord: benchmarkTargetRecord,
                        onSelectTargetRecord: { rebuildRunner(for: $0) },
                        relayNodeNames: viewer.relayNodeNames
                    )
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            case .traffic:
                TrafficStatisticsView(model: viewer, history: history, reportHistory: viewer.connectionReportHistory,
                                      reportHistoryStore: viewer.connectionReportHistoryStore, done: {}, embedded: true)
            }
        }
        .background(DeskPalette.canvasBackground)
        .onAppear {
            if inlineRunner == nil {
                if benchmarkTargetRecord == nil, viewer.address.trimmingCharacters(in: .whitespaces).isEmpty {
                    benchmarkTargetRecord = viewer.connections.first
                }
                inlineRunner = RouteQualityBenchmarkRunner(model: viewer, record: benchmarkTargetRecord)
            }
        }
        .onChange(of: benchmarkTargetRecord?.id) { _, _ in
            rebuildRunner(for: benchmarkTargetRecord)
        }
        .onDisappear {
            inlineRunner?.shutdown()
        }
    }

    private func rebuildRunner(for record: ConnectionRecord?) {
        inlineRunner?.shutdown()
        benchmarkTargetRecord = record
        inlineRunner = RouteQualityBenchmarkRunner(model: viewer, record: record)
    }
}

struct PreferencesWorkspaceView: View {
    @ObservedObject var viewer: DeskModel
    @ObservedObject var updates: UpdateController
    @Binding var subTab: PreferencesWorkspaceSubTab
    let connectedSessions: [DeskModel]
    let openSession: (DeskModel) -> Void
    let openBenchmark: () -> Void
    let openTraffic: () -> Void
    @State private var selectedPrivacySessionID: UUID?

    var body: some View {
        DeskSettingsPageTabs(
            tabs: [
                (.keyboard, "键盘与快捷键"),
                (.connectionDefaults, "连接默认项"),
                (.privacy, "隐私偏好"),
                (.updates, "软件更新")
            ],
            selection: $subTab,
            badge: { tab in
                if tab == .updates && (updates.manifest != nil || updates.manualReleaseURL != nil) {
                    return ("有新版本", DeskPalette.accent)
                }
                return nil
            },
            prefersSidebar: true
        ) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    switch subTab {
                    case .keyboard:
                        DeskSettingsPageHeading(title: "键盘与快捷键", detail: "设置系统快捷键与 Caps Lock 转发。")
                        CapsLockSettingsView(model: viewer, done: {}, embedded: true)
                    case .privacy:
                        DeskSettingsPageHeading(title: "被控端隐私与安全", detail: "管理会话期间的隐私策略和本机保存的凭据。")
                        privacyContent
                    case .connectionDefaults:
                        DeskSettingsPageHeading(
                            title: "连接默认项",
                            detail: "用于新建连接的显示和传输设置。即时调整请在对应会话窗口进行。"
                        )
                        ConnectionSettingsView(
                            model: viewer,
                            openCaps: { subTab = .keyboard },
                            openTraffic: openTraffic,
                            openEffects: { subTab = .privacy },
                            openBenchmark: openBenchmark,
                            embedded: true
                        )
                    case .updates:
                        DeskSettingsPageHeading(title: "软件更新", detail: "查看版本与更新策略。")
                        UpdateSettingsPanel(controller: updates)
                    }
                }
                .padding(.horizontal, 22)
                .padding(.vertical, 20)
                .frame(maxWidth: 920, alignment: .leading)
                .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .background(DeskPalette.canvasBackground)
    }

    @ViewBuilder
    private var privacyContent: some View {
        let selected = connectedSessions.count == 1 ? connectedSessions.first : connectedSessions.first { $0.id == selectedPrivacySessionID }
        if connectedSessions.isEmpty {
            SessionEffectsView(model: viewer, done: {}, embedded: true)
        } else {
            DeskSettingsGroup(title: "已连接会话") {
                if connectedSessions.count > 1 {
                    Picker("配置目标", selection: Binding(get: { selected?.id }, set: { selectedPrivacySessionID = $0 })) {
                        Text("请选择会话").tag(nil as UUID?)
                        ForEach(connectedSessions) { session in
                            Text("\(session.sessionWindowTitle) · \(session.sessionEndpointSubtitle)").tag(Optional(session.id))
                        }
                    }
                    .pickerStyle(.menu)
                }
                if let selected {
                    DeskSettingsRow(title: selected.sessionWindowTitle, detail: selected.sessionEndpointSubtitle) {
                        Button("切到会话窗口") { openSession(selected) }
                            .buttonStyle(DeskButtonStyle(.secondary))
                            .accessibilityLabel("切到 \(selected.sessionWindowTitle) 的会话窗口")
                    }
                }
            }
            if let selected {
                SessionEffectsView(model: selected, done: {}, embedded: true)
                    .id(selected.id)
                    .onAppear { selectedPrivacySessionID = selected.id }
            }
        }
    }
}
