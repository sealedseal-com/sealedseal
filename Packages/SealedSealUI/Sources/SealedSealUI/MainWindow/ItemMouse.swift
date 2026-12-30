#if os(macOS)
import AppKit
import SwiftUI

/// Clicks and drags with the left button on an item. `onDrag` of SwiftUI places the picture by the middle of the item,
/// which may be far from the pointer, and cannot promise files.
struct ItemMouse: NSViewRepresentable {
    let onClick: (_ count: Int) -> Void
    /// `nil` when the item cannot be dragged.
    let onDrag: () -> ItemsDrag?

    func makeNSView(context: Context) -> ItemMouseView { ItemMouseView() }

    func updateNSView(_ view: ItemMouseView, context: Context) {
        view.onClick = onClick
        view.onDrag = onDrag
    }
}

/// Lies over the item and takes only the left button; the rest, such as menus and drops, belongs to SwiftUI.
class ItemMouseView: NSView {
    private static let dragDistance: CGFloat = 4

    var onClick: (Int) -> Void = { _ in }
    var onDrag: () -> ItemsDrag? = { nil }
    /// The press that is neither a click nor a drag yet.
    private var press: NSEvent?

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// The event being handled. Tests replace it.
    static var currentEvent: () -> NSEvent? = { NSApp?.currentEvent }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = Self.currentEvent(), Self.takes(event) else { return nil }
        return super.hitTest(point)
    }

    /// A click with Control opens the menu.
    static func takes(_ event: NSEvent) -> Bool {
        event.type == .leftMouseDown && !event.modifierFlags.contains(.control)
    }

    override func mouseDown(with event: NSEvent) { press = event }

    override func mouseDragged(with event: NSEvent) {
        guard let press else { return }
        let (start, now) = (press.locationInWindow, event.locationInWindow)
        guard hypot(now.x - start.x, now.y - start.y) >= Self.dragDistance else { return }
        self.press = nil
        guard let drag = onDrag() else { return }
        let items = drag.draggingItems(at: convert(start, from: nil), scale: window?.backingScaleFactor ?? 2)
        guard !items.isEmpty else { return drag.end(with: []) }
        begin(drag, with: items, from: press)
    }

    /// The system measures from the event it gets, so it must be the one the picture was placed by.
    func begin(_ drag: ItemsDrag, with items: [NSDraggingItem], from press: NSEvent) {
        beginDraggingSession(with: items, event: press, source: drag).draggingFormation = .none
    }

    override func mouseUp(with event: NSEvent) {
        guard press != nil else { return }
        press = nil
        onClick(event.clickCount)
    }
}
#endif
