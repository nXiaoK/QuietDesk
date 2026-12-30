import AppKit
import QuietDeskCore

/// AppKit owns the candidate UI. The controller only draws the marked string
/// beside the last click and never requests the remote document's contents.
@MainActor
final class ApplicationWindowInput {
    var anchor: CGPoint?
    var handling: UUID?
    var command = false
    var handled = false
    var discarding = false
    var marked = NSAttributedString(string: "")
    var selection = NSRange(location: 0, length: 0)
    var label: NSTextField?

    static func chunks(_ text: String) -> [String] {
        guard !text.isEmpty, text.utf8.count <= 4096,
              !text.unicodeScalars.contains(where: { $0.properties.generalCategory == .control }) else { return [] }
        var result = [String]()
        var piece = ""
        for scalar in text.unicodeScalars {
            if piece.utf16.count + scalar.utf16.count > RemoteInput.maximumApplicationTextUnits {
                result.append(piece)
                piece = ""
            }
            piece.unicodeScalars.append(scalar)
        }
        if !piece.isEmpty { result.append(piece) }
        return result
    }
}

extension RemoteCanvas: @preconcurrency NSTextInputClient {
    private var localTextTarget: UUID? {
        guard canControl, !pointerInputSuspended, let window, window.isKeyWindow,
              window.firstResponder === self, window.attachedSheet == nil else { return nil }
        return localInputEpoch
    }

    /// Preserve navigation keys and shortcuts outside preedit. During preedit the
    /// IME owns Return, Space, numeric selection, arrows and cancellation.
    func processLocalInput(_ event: NSEvent, using handler: ((NSEvent) -> Bool)? = nil) -> Bool {
        guard let epoch = localTextTarget, !composition.discarding else { return true }
        let composing = hasMarkedText()
        if !composing && ([36, 48, 51, 53, 76, 117].contains(event.keyCode)
            || event.modifierFlags.contains(.function)) { return false }
        composition.handling = epoch
        composition.command = false
        composition.handled = false
        defer { composition.handling = nil }
        let accepted = handler?(event) ?? inputContext?.handleEvent(event) ?? false
        if composing || composition.handled || localTextTarget != epoch { return true }
        if composition.command { return false }
        if !accepted, let text = event.characters, !ApplicationWindowInput.chunks(text).isEmpty {
            insertText(text, replacementRange: NSRange(location: NSNotFound, length: 0))
            return true
        }
        return accepted
    }

    func cancelComposition() {
        guard hasMarkedText() || composition.handling != nil else { return }
        composition.discarding = true
        composition.handling = nil
        inputContext?.discardMarkedText()
        unmarkText()
        composition.discarding = false
    }

    func insertText(_ string: Any, replacementRange: NSRange) {
        guard !composition.discarding, let epoch = localTextTarget,
              composition.handling == epoch || hasMarkedText(),
              let text = (string as? NSAttributedString)?.string ?? string as? String else { return }
        unmarkText()
        for piece in ApplicationWindowInput.chunks(text) {
            guard localTextTarget == epoch else { return }
            var input = RemoteInput(kind: .keyDown)
            input.applicationEpoch = epoch
            input.applicationText = piece
            onInput?(input)
        }
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        guard !composition.discarding, let epoch = localTextTarget,
              composition.handling == epoch || hasMarkedText(),
              let text = (string as? NSAttributedString)?.string ?? string as? String else { return }
        guard !text.isEmpty, text.utf8.count <= 4096 else { unmarkText(); return }
        composition.handled = true
        composition.marked = NSAttributedString(string: text)
        let length = composition.marked.length
        let start = min(max(0, selectedRange.location), length)
        composition.selection = NSRange(location: start, length: min(max(0, selectedRange.length), length - start))
        let label = composition.label ?? NSTextField(labelWithString: "")
        label.stringValue = text
        label.font = .systemFont(ofSize: 15)
        label.textColor = .labelColor
        label.backgroundColor = .controlBackgroundColor
        label.drawsBackground = true
        label.lineBreakMode = .byTruncatingHead
        label.wantsLayer = true
        label.layer?.zPosition = 4
        label.layer?.cornerRadius = 4
        if label.superview == nil { addSubview(label) }
        composition.label = label
        label.frame = localCompositionRect
        inputContext?.invalidateCharacterCoordinates()
    }

    func unmarkText() {
        composition.handled = true
        composition.marked = NSAttributedString(string: "")
        composition.selection = NSRange(location: 0, length: 0)
        composition.label?.removeFromSuperview()
        composition.label = nil
    }

    func hasMarkedText() -> Bool { composition.marked.length != 0 }
    func markedRange() -> NSRange {
        NSRange(location: hasMarkedText() ? 0 : NSNotFound, length: composition.marked.length)
    }
    func selectedRange() -> NSRange { composition.selection }
    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }
    func characterIndex(for point: NSPoint) -> Int { NSNotFound }
    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        guard hasMarkedText(), range.location >= 0, range.location < composition.marked.length, range.length > 0 else { return nil }
        let part = NSRange(location: range.location, length: min(range.length, composition.marked.length - range.location))
        actualRange?.pointee = part
        return composition.marked.attributedSubstring(from: part)
    }

    private var localCompositionRect: NSRect {
        let anchor = composition.anchor ?? CGPoint(x: bounds.midX, y: bounds.midY)
        let width = min(max(32, (composition.label?.intrinsicContentSize.width ?? 0) + 10), max(32, bounds.width - 12))
        return NSRect(x: max(4, min(anchor.x, bounds.maxX - width - 6)),
                      y: max(4, min(anchor.y + 12, bounds.maxY - 30)), width: width, height: 24)
    }

    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window else { return .zero }
        actualRange?.pointee = NSRange(location: 0, length: composition.marked.length)
        return window.convertToScreen(convert(localCompositionRect, to: nil))
    }
}
