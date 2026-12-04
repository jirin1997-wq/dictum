import AppKit
import SwiftUI

/// The text marked in a transcript line, so the line's context menu (beside the text) can offer to split it.
/// One at a time: marking text in another line clears the mark in the previous one. A caret is not a mark: a read-only
/// text view draws none, so a split at it is offered only from the right click on the text (where the click is).
@MainActor
final class BubbleSelection: ObservableObject {
    static let shared = BubbleSelection()

    struct Mark: Equatable {
        let index: Int
        let text: String
        let range: NSRange
    }

    @Published private(set) var mark: Mark?
    private weak var view: NSTextView?
    /// The view whose selection this object is clearing right now: its selection change is not the user's.
    private(set) weak var clearingView: NSTextView?

    /// The mark of a line, as long as the line still has the same text.
    func range(index: Int, text: String) -> NSRange? {
        guard let mark, mark.index == index, mark.text == text else { return nil }
        return mark.range
    }

    func update(_ mark: Mark, from view: NSTextView) {
        guard clearingView == nil else { return }
        guard mark.range.length > 0 else {
            // Unmarked (a click in the text): that line's mark goes. A caret in another line leaves the mark alone.
            if self.view === view || self.view == nil { forget() }
            return
        }
        if let previous = self.view, previous !== view { deselect(previous) }
        self.view = view
        if self.mark != mark { self.mark = mark }
    }

    func clear() {
        if let view { deselect(view) }
        forget()
    }

    /// A line's text view goes away (scrolled out of the lazy list): its mark is no longer shown, so it is no longer
    /// offered either.
    func forget(_ view: NSTextView) {
        guard self.view === view else { return }
        forget()
    }

    private func forget() {
        view = nil
        if mark != nil { mark = nil }
    }

    private func deselect(_ view: NSTextView) {
        clearingView = view
        view.setSelectedRange(NSRange(location: view.selectedRange().location, length: 0))
        clearingView = nil
    }
}

/// A menu item that runs a closure.
final class ActionMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: "")
        target = self
    }

    required init(coder: NSCoder) { fatalError("not used") }

    @objc private func fire() { handler() }
}

/// The text view of a line. It keeps the selection from before a right click: AppKit marks the word under the
/// pointer when the click lands outside the selection, so by the time the menu is built `selectedRange()` may no longer
/// be what the user marked or where they clicked.
final class BubbleTextView: NSTextView {
    private(set) var selectionBeforeMenu: NSRange?
    private var rememberedFor: TimeInterval?

    override func rightMouseDown(with event: NSEvent) {
        remember(event)
        super.rightMouseDown(with: event)
    }

    override func mouseDown(with event: NSEvent) {
        if event.modifierFlags.contains(.control) { remember(event) }
        super.mouseDown(with: event)
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        if rememberedFor != event.timestamp { remember(event) }
        return super.menu(for: event)
    }

    private func remember(_ event: NSEvent) {
        selectionBeforeMenu = selectedRange()
        rememberedFor = event.timestamp
    }
}

/// The text of a transcript line as a read-only NSTextView: it can be marked like before, and unlike a SwiftUI
/// `Text` it says what is marked (SwiftUI does not expose the selection of a selectable `Text`), which a split needs.
/// A right click on the text shows `menu` for the marked range, or for the caret where the click landed, followed by
/// the text view's own items (Copy, Look Up).
struct BubbleText: NSViewRepresentable {
    let text: String
    let index: Int
    var menu: (NSRange) -> [NSMenuItem] = { _ in [] }

    /// Render harness only: the range shown as marked in the line with this text.
    nonisolated(unsafe) static var previewMark: (text: String, range: NSRange)?

    static let fontSize: CGFloat = 15
    static let lineSpacing: CGFloat = 3

    static func attributed(_ text: String) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = lineSpacing
        let font = NSFont(name: "Inter", size: fontSize) ?? .systemFont(ofSize: fontSize)
        return NSAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.labelColor,
                                                             .paragraphStyle: paragraph])
    }

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextView {
        let view = BubbleTextView(frame: .zero)
        view.isEditable = false
        view.isSelectable = true
        view.isRichText = false
        view.drawsBackground = false
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.delegate = context.coordinator
        context.coordinator.updating = true
        view.textStorage?.setAttributedString(Self.attributed(text))
        if let mark = Self.previewMark, mark.text == text {
            // Drawn as a mark, not selected: the off-screen window is never key, and an inactive selection is faint.
            view.textStorage?.addAttribute(.backgroundColor, value: NSColor.controlAccentColor.withAlphaComponent(0.3), range: mark.range)
        }
        context.coordinator.updating = false
        return view
    }

    static func dismantleNSView(_ view: NSTextView, coordinator: Coordinator) {
        coordinator.cancel()
        BubbleSelection.shared.forget(view)
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.parent = self
        guard view.string != text else { return }
        context.coordinator.updating = true
        view.textStorage?.setAttributedString(Self.attributed(text))
        context.coordinator.updating = false
    }

    /// As wide as the text needs, up to the offered width, and as tall as its wrapped lines (like `Text`).
    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        let limit = min(proposal.width ?? .greatestFiniteMagnitude, 100_000)
        let storage = NSTextStorage(attributedString: Self.attributed(text))
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: NSSize(width: limit, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        return CGSize(width: min(ceil(used.width), limit), height: ceil(used.height))
    }

    @MainActor
    final class Coordinator: NSObject, NSTextViewDelegate {
        var parent: BubbleText
        var updating = false

        init(_ parent: BubbleText) { self.parent = parent }

        func textViewDidChangeSelection(_ notification: Notification) {
            guard !updating, let view = notification.object as? NSTextView,
                  // Cleared by BubbleSelection because another line got marked: not the user's change, and
                  // publishing it would clear that other line in turn.
                  BubbleSelection.shared.clearingView !== view else { return }
            let mark = BubbleSelection.Mark(index: parent.index, text: parent.text, range: view.selectedRange())
            // Published once the mouse rests (a drag changes the selection on every move, and every visible line
            // redraws on a change), and never while SwiftUI is drawing.
            pending?.cancel()
            let work = DispatchWorkItem { [weak view] in
                guard let view else { return }
                BubbleSelection.shared.update(mark, from: view)
            }
            pending = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.12, execute: work)
        }

        private var pending: DispatchWorkItem?

        func cancel() {
            pending?.cancel()
            pending = nil
        }

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            // The selection as it was before the click: split it when the click is on it, otherwise split at the
            // click (the word AppKit may have marked under the pointer is not what the user chose).
            let selected = (view as? BubbleTextView)?.selectionBeforeMenu ?? view.selectedRange()
            let onSelection = selected.length > 0 && charIndex >= selected.location && charIndex <= NSMaxRange(selected)
            let range = onSelection ? selected : NSRange(location: charIndex, length: 0)
            let items = parent.menu(range)
            guard !items.isEmpty else { return menu }
            let result = NSMenu()
            items.forEach(result.addItem)
            // The text view's own items (Copy, Look Up, …) after ours.
            let own = menu.items
            menu.removeAllItems()
            if !own.isEmpty { result.addItem(.separator()) }
            own.forEach(result.addItem)
            return result
        }
    }
}
