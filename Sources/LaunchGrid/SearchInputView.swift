import AppKit
import Carbon.HIToolbox
import Observation
import QuickLookUI
import SwiftUI
import LaunchGridCore

extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}

/// Holds what an input method is composing in the search, for the search field to show.
@MainActor @Observable
final class SearchComposition {
    static let shared = SearchComposition()
    var marked = ""
    /// The search field's frame in the hosting view (from its top left), for the candidate window.
    @ObservationIgnored var fieldFrame: CGRect = .zero
}

/// An invisible text input client for the search. Keys reach it from the overlay's key
/// monitor through `handle(_:)`, so dead keys and input methods (CJK) compose: marked text
/// is shown in the search field and committed text goes to `onInsert`. Its document is only
/// the marked text, since the search keeps its own text and caret.
@MainActor
final class SearchInputView: NSView, @preconcurrency NSTextInputClient {
    var onInsert: (String) -> Void = { _ in }
    var markedSelection = NSRange(location: 0, length: 0)
    var composition: SearchComposition { .shared }

    override var acceptsFirstResponder: Bool { true }
    override func isAccessibilityElement() -> Bool { false }

    /// Interprets a key as text, through the input context. Returns whether it took the key.
    @discardableResult
    func handle(_ event: NSEvent) -> Bool {
        if let context = inputContext, context.handleEvent(event) { return true }
        return false
    }

    /// Drops a composition in progress, without inserting it.
    func discardComposition() {
        guard hasMarkedText() else { return }
        inputContext?.discardMarkedText()
        composition.marked = ""
    }

    static func plain(_ string: Any) -> String {
        (string as? NSAttributedString)?.string ?? (string as? String) ?? ""
    }

    // MARK: NSTextInputClient

    func insertText(_ string: Any, replacementRange: NSRange) {
        composition.marked = ""
        let text = Self.plain(string)
        // Function keys and control characters aren't text. Foundation's controlCharacters
        // also includes format characters: joiners in Indic text, Persian and emoji are text.
        guard !text.isEmpty, text.unicodeScalars.allSatisfy({
            $0.properties.generalCategory != .control && $0.properties.generalCategory != .privateUse
        }) else { return }
        onInsert(text)
    }

    func setMarkedText(_ string: Any, selectedRange: NSRange, replacementRange: NSRange) {
        composition.marked = Self.plain(string)
        markedSelection = selectedRange
    }

    func unmarkText() {
        let text = composition.marked
        composition.marked = ""
        if !text.isEmpty { onInsert(text) }
    }

    func hasMarkedText() -> Bool { !composition.marked.isEmpty }

    func markedRange() -> NSRange {
        hasMarkedText() ? NSRange(location: 0, length: (composition.marked as NSString).length)
            : NSRange(location: NSNotFound, length: 0)
    }

    func selectedRange() -> NSRange {
        hasMarkedText() ? markedSelection : NSRange(location: 0, length: 0)
    }

    func validAttributesForMarkedText() -> [NSAttributedString.Key] { [] }

    func attributedSubstring(forProposedRange range: NSRange, actualRange: NSRangePointer?) -> NSAttributedString? {
        let text = composition.marked as NSString
        let r = NSIntersectionRange(range, NSRange(location: 0, length: text.length))
        guard r.length > 0 else { return nil }
        actualRange?.pointee = r
        return NSAttributedString(string: text.substring(with: r))
    }

    func characterIndex(for point: NSPoint) -> Int { NSNotFound }

    /// Below the search field, where the candidate window belongs.
    func firstRect(forCharacterRange range: NSRange, actualRange: NSRangePointer?) -> NSRect {
        guard let window, let content = window.contentView else { return .zero }
        let f = composition.fieldFrame
        let bottomLeft = content.isFlipped ? NSPoint(x: f.minX, y: f.maxY) : NSPoint(x: f.minX, y: content.bounds.height - f.maxY)
        let inWindow = content.convert(bottomLeft, to: nil)
        return window.convertToScreen(NSRect(x: inWindow.x, y: inWindow.y, width: f.width, height: f.height))
    }

    /// Editing commands (arrows, Return) are the key monitor's; nothing to do here.
    override func doCommand(by selector: Selector) {}
}

/// How a hide is going, for telling a failed save once both the save and the fade are done.
@MainActor final class HideProgress {
    var saved: Bool?
    var gone = false
    /// Whether the fade's end hands focus back; a later hide during the fade can turn it off.
    var deactivate = true
}
