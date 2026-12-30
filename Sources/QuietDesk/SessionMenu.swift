import AppKit
import SwiftUI

/// Build one native menu per click. Session telemetry can redraw the toolbar while AppKit
/// tracks the pointer, but must never replace the highlighted item or its open submenu.
@MainActor
struct SessionMenu {
    let menu = NSMenu()

    init() {
        menu.autoenablesItems = false
    }

    func group(_ title: String, _ symbol: String, enabled: Bool = true) -> SessionMenu {
        let child = SessionMenu()
        let item = add(title, symbol, enabled: enabled)
        child.menu.title = title
        item.submenu = child.menu
        return child
    }

    func divider() { menu.addItem(.separator()) }

    func addChoices<Value: Equatable>(_ title: String, _ symbol: String, values: [Value], selected: Value,
                                     label: (Value) -> String, select: @escaping @MainActor (Value) -> Void) {
        let choices = group(title, symbol, enabled: !values.isEmpty)
        for value in values {
            choices.add(label(value), checked: value == selected) { select(value) }
        }
    }

    func addTool(_ tool: SessionToolAction, in state: SessionToolsPresentation,
                 title: String? = nil, enabled: Bool = true, action: @escaping @MainActor () -> Void) {
        let item = add(title ?? tool.title(fullScreen: state.fullScreen, hasSession: state.hasSession),
                       tool.symbol(fullScreen: state.fullScreen),
                       enabled: enabled && state.isEnabled(tool), action: action)
        item.toolTip = tool.help
        switch tool {
        case .releaseControl:
            item.keyEquivalent = "\u{1b}"
            item.keyEquivalentModifierMask = [.control, .option]
        case .captureFrame:
            item.keyEquivalent = "s"
            item.keyEquivalentModifierMask = [.control, .command]
        case .fullScreen:
            item.keyEquivalent = "f"
            item.keyEquivalentModifierMask = [.control, .command]
        default: break
        }
    }

    @discardableResult
    func add(_ title: String, _ symbol: String? = nil, checked: Bool = false,
             enabled: Bool = true, key: String = "", modifiers: NSEvent.ModifierFlags = [],
             action: (@MainActor () -> Void)? = nil) -> NSMenuItem {
        let item = ActionItem(title: title, action: nil, keyEquivalent: key)
        item.keyEquivalentModifierMask = modifiers
        item.isEnabled = enabled
        item.state = checked ? .on : .off
        if let symbol {
            let config = NSImage.SymbolConfiguration(paletteColors: [.controlAccentColor])
            item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                .withSymbolConfiguration(config)
        }
        if enabled, let action {
            item.handler = action
            item.target = item
            item.action = #selector(ActionItem.invoke)
        }
        menu.addItem(item)
        return item
    }

    private final class ActionItem: NSMenuItem {
        var handler: (@MainActor () -> Void)?
        @MainActor @objc func invoke() { handler?() }
    }
}

@MainActor
final class SessionMenuAnchor {
    private weak var view: NSView?
    private weak var tracking: NSMenu?

    struct Background: NSViewRepresentable {
        let anchor: SessionMenuAnchor

        func makeNSView(context: Context) -> NSView { NSView() }
        func updateNSView(_ view: NSView, context: Context) { anchor.view = view }
    }

    func popUp(_ menu: NSMenu, toward edge: Edge) {
        guard let view, view.window != nil, tracking == nil else { return }
        tracking = menu
        defer { tracking = nil }
        let point = Self.origin(in: view.bounds, size: menu.size, toward: edge)
        menu.popUp(positioning: nil, at: point, in: view)
    }

    func cancel() { tracking?.cancelTracking() }

    // The background NSView uses AppKit coordinates. A nil positioning item anchors the top left.
    static func origin(in bounds: NSRect, size: NSSize, toward edge: Edge) -> NSPoint {
        switch edge {
        case .bottom: return NSPoint(x: bounds.maxX - size.width, y: bounds.minY - 4)
        case .top: return NSPoint(x: bounds.maxX - size.width, y: bounds.maxY + size.height + 4)
        case .leading: return NSPoint(x: bounds.minX - size.width - 4, y: bounds.maxY)
        case .trailing: return NSPoint(x: bounds.maxX + 4, y: bounds.maxY)
        }
    }
}
