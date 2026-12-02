import AppKit
import SwiftUI

/// A text view for configuration text: what is typed is what is stored.
///
/// SwiftUI's TextEditor follows the system settings for smart quotes, smart dashes and
/// text replacement, and has no switch for them. A typed `"` or `--` then becomes a
/// character the VPN service refuses. This one turns every substitution off.
struct PlainTextEditor: NSViewRepresentable {
    /// A line to select and bring into view. `request` tells one request from the next
    /// for the same line.
    struct Focus: Equatable {
        let line: Int
        let request: Int
    }

    @Binding var text: String
    var editable = true
    var focus: Focus?
    var label = "Text"

    /// The scroll view with its text view, as the editor uses it. A function of its
    /// own so that Tests/ProfileCheck.swift can look at the result.
    static func makeScrollView() -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.autohidesScrollers = true
        scroll.borderType = .bezelBorder
        let size = scroll.contentSize
        let view = NSTextView(frame: NSRect(origin: .zero, size: size))
        view.minSize = NSSize(width: 0, height: size.height)
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.isVerticallyResizable = true
        view.isHorizontallyResizable = false
        view.autoresizingMask = [.width]
        view.textContainer?.containerSize = NSSize(width: size.width, height: CGFloat.greatestFiniteMagnitude)
        view.textContainer?.widthTracksTextView = true
        view.textContainerInset = NSSize(width: 4, height: 6)
        // Plain text, exactly as typed.
        view.isRichText = false
        view.importsGraphics = false
        view.usesFontPanel = false
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isAutomaticTextCompletionEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.isAutomaticDataDetectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isGrammarCheckingEnabled = false
        view.smartInsertDeleteEnabled = false
        view.allowsUndo = true
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.font = NSFont.monospacedSystemFont(ofSize: NSFont.systemFontSize, weight: .regular)
        view.textColor = .textColor
        view.backgroundColor = .textBackgroundColor
        scroll.documentView = view
        return scroll
    }

    /// The range of a 1-based line in `text`, without its line end. Nil when the text
    /// has fewer lines. Lines end at "\n", as the service counts them.
    static func range(ofLine line: Int, in text: String) -> NSRange? {
        guard line >= 1 else { return nil }
        let content = text as NSString
        var start = 0
        var current = 1
        while current < line {
            let next = content.range(of: "\n", range: NSRange(location: start, length: content.length - start))
            if next.location == NSNotFound { return nil }
            start = next.location + 1
            current += 1
        }
        let end = content.range(of: "\n", range: NSRange(location: start, length: content.length - start))
        let stop = end.location == NSNotFound ? content.length : end.location
        return NSRange(location: start, length: stop - start)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(text: $text)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = PlainTextEditor.makeScrollView()
        if let view = scroll.documentView as? NSTextView {
            view.delegate = context.coordinator
            view.string = text
            view.setAccessibilityLabel(label)
        }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        context.coordinator.text = $text
        // Only a change from outside: setting the string while the user types would
        // move the insertion point and empty the undo stack.
        if view.string != text { view.string = text }
        view.isEditable = editable
        if let focus, focus != context.coordinator.shown {
            context.coordinator.shown = focus
            if let range = PlainTextEditor.range(ofLine: focus.line, in: view.string) {
                view.setSelectedRange(range)
                view.scrollRangeToVisible(range)
                view.showFindIndicator(for: range)
            }
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: Binding<String>
        var shown: Focus?

        init(text: Binding<String>) {
            self.text = text
        }

        func textDidChange(_ notification: Notification) {
            guard let view = notification.object as? NSTextView else { return }
            text.wrappedValue = view.string
        }
    }
}

/// Makes the sheet it is placed in resizable. A SwiftUI sheet on macOS 13 has the size
/// of its content and no resize control; its window accepts one.
struct ResizableSheet: NSViewRepresentable {
    final class Anchor: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            window?.styleMask.insert(.resizable)
        }
    }

    func makeNSView(context: Context) -> Anchor {
        Anchor()
    }

    func updateNSView(_ view: Anchor, context: Context) {}
}
