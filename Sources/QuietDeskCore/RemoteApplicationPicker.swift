import SwiftUI

/// The same source picker is used in a Mac window, full screen and the mobile operations sheet.
@MainActor
public struct RemoteApplicationPicker: View {
    private enum Filter { case apps, windows, favorites }
    @ObservedObject private var viewer: RemoteApplicationViewer
    @State private var query = ""
    @State private var filter: Filter = .apps
    @State private var launch: RemoteApplication?
    @State private var expandedID: UUID?
    private let close: () -> Void

    public init(viewer: RemoteApplicationViewer, close: @escaping () -> Void) {
        self.viewer = viewer
        self.close = close
    }

    private func title(_ text: String) -> String { QuietDeskText.text(text) }

    private var results: [RemoteApplication] {
        viewer.applications.filter { app in
            if filter == .favorites && !viewer.favorites.contains(app.key) { return false }
            if filter == .windows && app.windows.isEmpty { return false }
            return matches(app.name) || app.windows.contains { matches($0.title) }
        }
    }

    private func matches(_ text: String) -> Bool {
        let search = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return search.isEmpty || text.localizedStandardContains(search)
    }

    private var scopeHint: String {
        if filter == .windows { return title("仅显示所选窗口。其他窗口和独立弹窗不会跟随。") }
        #if os(macOS)
        return title("点按应用打开独立窗口。多个窗口时可选其中一个或查看全部。")
        #else
        return title("显示应用在同一屏幕上的窗口。控制时需保持应用在前台。")
        #endif
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 14) {
                Label(title(viewer.applicationOnly ? "仅应用模式" : "远程应用"), systemImage: "square.grid.2x2")
                    .font(.headline)
                Spacer()
                Button { viewer.refresh() } label: {
                    Image(systemName: "arrow.clockwise").frame(minWidth: 28, minHeight: 28)
                }
                .accessibilityLabel(title("刷新应用列表"))
                .help(title("刷新应用列表"))
                .disabled(viewer.busy || viewer.loading)
                Button(title(viewer.needsSelection ? "断开连接" : "关闭"), action: close)
                    .keyboardShortcut(.cancelAction)
                    .disabled(viewer.switching)
            }
            if let selection = viewer.selection {
                HStack(spacing: 8) {
                    Image(systemName: selection.focused ? "checkmark.circle.fill" : "pause.circle")
                        .foregroundStyle(selection.focused ? Color.accentColor : .orange)
                    VStack(alignment: .leading, spacing: 3) {
                        Text(verbatim: selection.windowTitle ?? selection.name)
                            .fontWeight(.medium).lineLimit(1)
                        if !selection.focused {
                            Text(title("应用已失去焦点，请重新选择")).font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    Spacer(minLength: 4)
                    if !viewer.applicationOnly {
                        Button(title("返回完整桌面")) { viewer.desktop() }
                            .disabled(viewer.busy)
                    }
                }
                .font(.callout)
                .padding(10)
                .background(Color.accentColor.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }
            Picker(title("选择范围"), selection: $filter) {
                Text(title("应用")).tag(Filter.apps)
                Text(title("单个窗口")).tag(Filter.windows)
                Text(title("收藏")).tag(Filter.favorites)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField(title("搜索应用或窗口"), text: $query)
                    .textFieldStyle(.plain)
                    .autocorrectionDisabled()
                if !query.isEmpty {
                    Button { query = "" } label: { Image(systemName: "xmark.circle.fill") }
                        .buttonStyle(.plain).foregroundStyle(.secondary).accessibilityLabel(title("清除搜索"))
                }
            }
            .padding(.horizontal, 10).padding(.vertical, 8)
            .background(.quaternary.opacity(0.6), in: RoundedRectangle(cornerRadius: 9))
            if let failure = viewer.failure {
                HStack {
                    Label(title(failure), systemImage: "exclamationmark.circle").font(.callout)
                    Spacer()
                    Button(title("重试")) { viewer.refresh() }.disabled(viewer.busy)
                }
            }
            content
            if viewer.busy {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text(title("正在切换画面…"))
                }.font(.callout)
            } else {
                Text(scopeHint)
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(18)
        #if os(macOS)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
        #else
        .presentationDragIndicator(viewer.needsSelection ? .hidden : .visible)
        #endif
        .interactiveDismissDisabled(viewer.switching || viewer.needsSelection)
        .onAppear { if !viewer.busy { viewer.refresh() } }
        .onDisappear { viewer.dismiss() }
        .onChange(of: filter) { _, _ in expandedID = nil }
        .onChange(of: viewer.loading) { _, loading in if loading { expandedID = nil } }
        .onChange(of: viewer.confirmedSwitch) { _, id in if id != nil { close() } }
        .onChange(of: viewer.available) { _, value in if !value { close() } }
        .alert(title("在远端 Mac 打开应用？"), isPresented: Binding(
            get: { launch != nil }, set: { if !$0 { launch = nil } }
        ), presenting: launch) { app in
            Button(title("打开应用")) { viewer.select(app) }
            Button(title("取消"), role: .cancel) {}
        } message: { app in
            Text(verbatim: app.name)
        }
    }

    @ViewBuilder
    private var content: some View {
        if viewer.loading {
            ProgressView(title("正在读取窗口…")).frame(maxWidth: .infinity, maxHeight: .infinity)
        } else if results.isEmpty {
            VStack(spacing: 10) {
                if viewer.failure == nil {
                    Image(systemName: filter == .favorites ? "star" : "macwindow")
                        .font(.largeTitle).foregroundStyle(.tertiary)
                    Text(title(!query.isEmpty ? "没有匹配的应用或窗口" : filter == .favorites
                               ? "点按应用旁的星标来收藏" : "暂无可共享的窗口"))
                        .font(.callout).foregroundStyle(.secondary)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        } else {
            ScrollView {
                LazyVStack(spacing: 4) {
                    ForEach(results) { app in
                        if filter == .windows {
                            ForEach(app.windows.filter { matches(app.name) || matches($0.title) }) { window in
                                row(app, window: window)
                            }
                        } else {
                            row(app, window: nil)
                            #if os(macOS)
                            if expandedID == app.id {
                                VStack(alignment: .leading, spacing: 2) {
                                    ForEach(app.windows) { window in row(app, window: window) }
                                    Button { viewer.select(app) } label: {
                                        Label(title("查看全部窗口"), systemImage: "rectangle.on.rectangle")
                                    }
                                    .buttonStyle(.borderless)
                                    .disabled(app.requiresRestore(nil) && !viewer.mayLaunch)
                                    .padding(.vertical, 8)
                                }
                                .padding(.leading, 24)
                                .padding(.trailing, 8)
                                .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 9))
                            }
                            #endif
                        }
                    }
                }
            }
            .scrollDismissesKeyboard(.immediately)
            .disabled(viewer.busy)
        }
    }

    private func row(_ app: RemoteApplication, window: RemoteApplication.Window?) -> some View {
        let favorite = viewer.favorites.contains(app.key)
        let image = (window ?? app.windows.first).flatMap { viewer.thumbnails[$0.id] }
        let restore = app.requiresRestore(window)
        let detail: String
        if restore {
            let action = title(viewer.mayLaunch ? "还原窗口" : "仅可由控制者还原")
            detail = window == nil ? action : action + " · " + app.name
        } else if window != nil {
            detail = app.name
        } else if app.requiresLaunch {
            detail = title(viewer.mayLaunch ? "打开应用" : "仅可由控制者打开")
        } else {
            detail = QuietDeskText.count(app.windows.count, key: "%lld 个窗口")
        }
        return HStack(spacing: 4) {
            Button {
                if let window { viewer.select(app, window: window); return }
                #if os(macOS)
                switch app.pickerAction {
                case .confirmLaunch: launch = app
                case .open(let single): viewer.select(app, window: single)
                case .chooseWindow: expandedID = expandedID == app.id ? nil : app.id
                }
                #else
                if app.requiresLaunch { launch = app }
                else { viewer.select(app) }
                #endif
            } label: {
                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6).fill(.quaternary.opacity(0.65))
                        if let image {
                            Image(decorative: image, scale: 1).resizable().scaledToFit()
                        } else {
                            Image(systemName: app.requiresLaunch ? "arrow.up.forward.app" : "macwindow")
                                .font(.title2).foregroundStyle(.secondary)
                        }
                    }
                    .frame(width: 80, height: 52)
                    .clipShape(RoundedRectangle(cornerRadius: 6))
                    VStack(alignment: .leading, spacing: 4) {
                        Text(verbatim: window?.title ?? app.name)
                            .font(.body.weight(.medium)).lineLimit(1).truncationMode(.middle)
                        Text(verbatim: detail).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                    }
                    Spacer(minLength: 0)
                    Image(systemName: expandedID == app.id && window == nil ? "chevron.down" : "chevron.right")
                        .font(.caption).foregroundStyle(.tertiary)
                }
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .disabled((app.requiresLaunch || restore) && !viewer.mayLaunch)
            if window == nil {
                Button { viewer.toggleFavorite(app) } label: {
                    Image(systemName: favorite ? "star.fill" : "star")
                        .foregroundStyle(favorite ? Color.orange : .secondary)
                        .frame(width: 40, height: 44).contentShape(Rectangle())
                }
                .accessibilityLabel(title(favorite ? "取消收藏应用" : "收藏应用"))
            }
        }
        .buttonStyle(.plain)
    }
}
