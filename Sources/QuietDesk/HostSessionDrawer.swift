import AppKit
import QuietDeskCore
import SwiftUI

/// A host does not have a viewer canvas. Local approvals from concurrent
/// sessions therefore share one native drawer at the right of the screen.
/// No decision is delegated to a web view, a remote peer or a window title.
@MainActor
final class HostSessionDrawer: NSObject, ObservableObject, NSWindowDelegate {
    static let shared = HostSessionDrawer()

    struct Item: Identifiable {
        let id: UUID
        let revision = UUID()
        let tab: SessionDrawerTab?
        let title: String
        let required: Bool
        let video: Bool
        let body: AnyView
        let cancel: () -> Void
    }

    @Published private(set) var items: [Item] = []
    @Published private(set) var selected: UUID?
    @Published private(set) var collapsed = false
    private(set) var window: NSWindow?
    private let bringForward: @MainActor (NSWindow, Bool) -> Void
    private var cancelling: Set<UUID> = []
    private var anchor: NSScreen?

    init(bringForward: @escaping @MainActor (NSWindow, Bool) -> Void = { window, activate in
        if activate {
            NSApp.activate()
            window.makeKeyAndOrderFront(nil)
        } else if !window.isVisible {
            window.orderFrontRegardless()
        }
    }) {
        self.bringForward = bringForward
    }

    var current: Item? { items.first { $0.id == selected } }
    var hasRequests: Bool { items.contains(where: \.required) }

    func present(_ item: Item, activate: Bool) {
        let prior = current
        let replacing = items.firstIndex { $0.id == item.id }
        if let replacing { items[replacing] = item } else { items.append(item) }
        // Do not replace a pending decision underneath a pointer. An updated
        // grant for the same card invalidates the previous close action.
        if prior == nil || prior?.id == item.id || (prior?.required != true && item.required) {
            selected = item.id
        }
        if item.required || item.video { collapsed = false }
        if item.video && prior?.required != true { selected = item.id }
        if prior?.id == item.id && !item.required, let next = items.first(where: \.required) { selected = next.id }
        layout(activate: activate)
    }

    func select(_ id: UUID) {
        guard items.contains(where: { $0.id == id }) else { return }
        selected = id
        collapsed = false
        layout(activate: false)
    }

    func toggle() {
        guard !hasRequests, current?.video != true else { return }
        collapsed.toggle()
        layout(activate: false)
    }

    func cancel(_ item: Item) {
        guard items.contains(where: { $0.id == item.id && $0.revision == item.revision }),
              cancelling.insert(item.revision).inserted else { return }
        defer { cancelling.remove(item.revision) }
        item.cancel()
        if items.contains(where: { $0.revision == item.revision }) { remove(item.id) }
    }

    @discardableResult
    func remove(_ id: UUID) -> CGWindowID? {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return nil }
        let item = items.remove(at: index)
        if selected == id { selected = (items.first(where: \.required) ?? items.first)?.id }
        let old = window.map { CGWindowID(clamping: $0.windowNumber) }
        // Reverse playback must retire its entire window before host capture
        // resumes. A remaining approval gets a fresh window number.
        if items.isEmpty || item.video {
            let previous = window
            window = nil
            previous?.delegate = nil
            previous?.orderOut(nil)
            previous?.contentViewController = nil
            previous?.close()
        }
        if items.isEmpty {
            anchor = nil
            collapsed = false
        } else {
            layout(activate: false)
        }
        return old
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard window === sender, let current else { return true }
        cancel(current)
        return false
    }

    private func layout(activate: Bool) {
        guard let current else { return }
        if window == nil {
            let host = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 462, height: 520),
                                styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
            host.isReleasedWhenClosed = false
            host.isRestorable = false
            host.hidesOnDeactivate = false
            host.canHide = false
            host.level = .floating
            host.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
            host.delegate = self
            host.sharingType = .none
            host.contentViewController = NSHostingController(rootView: HostSessionDrawerView(drawer: self))
            window = host
            anchor = NSApp.keyWindow?.screen ?? NSScreen.main
        }
        guard let window, let area = (anchor ?? NSScreen.main)?.visibleFrame else { return }
        window.title = "QuietDesk · " + QuietDeskText.text("本机共享")
        let width = min(area.width, current.video ? 846 : 462)
        let height = min(area.height - 16, collapsed ? 140 + CGFloat(items.count) * 42 : current.video ? 704 : 558)
        window.minSize = .init(width: min(392, width), height: min(232, height))
        let desired = NSRect(x: area.maxX - width - 8, y: area.maxY - height - 8, width: width, height: height)
        if !window.isVisible || window.frame.size != desired.size { window.setFrame(desired, display: true) }
        bringForward(window, activate)
    }
}

@MainActor
final class HostDrawerCard {
    private let drawer: HostSessionDrawer
    private let id = UUID()
    init(drawer: HostSessionDrawer? = nil) { self.drawer = drawer ?? .shared }

    func show<Content: View>(_ title: String, tab: SessionDrawerTab?, required: Bool,
                             activate: Bool = false, video: Bool = false,
                             close: @escaping () -> Void, @ViewBuilder body: () -> Content) {
        drawer.present(.init(id: id, tab: tab, title: title, required: required, video: video,
                             body: AnyView(body()), cancel: close), activate: activate)
    }

    func focus() { drawer.select(id) }

    @discardableResult func dismiss() -> CGWindowID? { drawer.remove(id) }

    deinit {
        let drawer = self.drawer, id = self.id
        Task { @MainActor in drawer.remove(id) }
    }
}

private struct HostSessionDrawerView: View {
    @ObservedObject var drawer: HostSessionDrawer

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 8) {
                Label(QuietDeskText.text("本机共享"), systemImage: "display")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                if drawer.hasRequests {
                    Text(QuietDeskText.text("待确认")).foregroundStyle(DeskPalette.amber)
                } else if drawer.current?.video != true {
                    Button(QuietDeskText.text(drawer.collapsed ? "展开" : "收起")) { drawer.toggle() }
                        .buttonStyle(.plain)
                }
            }
            .padding(14)
            Divider()
            if drawer.items.count > 1 || drawer.collapsed {
                ScrollView {
                    VStack(spacing: 5) {
                        ForEach(drawer.items) { item in
                            HStack(spacing: 8) {
                                Button { drawer.select(item.id) } label: {
                                    Label(item.title, systemImage: item.tab?.symbol ?? "lock.shield")
                                        .foregroundStyle(item.required ? DeskPalette.amber : DeskPalette.ink)
                                        .lineLimit(2).truncationMode(.middle)
                                        .frame(maxWidth: .infinity, alignment: .leading)
                                        .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                Button(QuietDeskText.text(item.required ? "拒绝" : "停止"), role: .destructive) { drawer.cancel(item) }
                                    .controlSize(.small)
                            }
                            .padding(8)
                            .background(item.id == drawer.selected ? DeskPalette.selection : DeskPalette.insetBackground,
                                        in: RoundedRectangle(cornerRadius: 8))
                        }
                    }
                }
                .frame(maxHeight: drawer.collapsed ? .infinity : 106)
                .padding(8)
                Divider()
            }
            if !drawer.collapsed, let item = drawer.current {
                VStack(alignment: .leading, spacing: 0) {
                    Label(item.title, systemImage: item.tab?.symbol ?? "lock.shield")
                        .font(.system(size: 13, weight: .semibold)).padding(14).lineLimit(2)
                    if item.video || item.tab == nil {
                        item.body
                    } else {
                        ScrollView {
                            item.body.frame(maxWidth: .infinity, alignment: .leading).padding(16)
                        }
                    }
                }
                .id(item.revision)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .onExitCommand { drawer.cancel(item) }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .font(.system(size: 12.5))
        .foregroundStyle(DeskPalette.ink)
        .background(DeskPalette.canvasBackground)
        .tint(DeskPalette.accent)
    }
}
