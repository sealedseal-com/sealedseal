#if os(macOS)
import AppKit
import SealedSealCore
import SwiftUI

/// Clicks and drags with the left button on an item. `onDrag` of SwiftUI places the picture by the middle of the item,
/// which may be far from the pointer, and cannot promise files.
struct ItemMouse: NSViewRepresentable {
    /// The folder under it that takes drops, see `WindowDrop`.
    var folder: FileID?
    /// Gets the release of the button.
    let onClick: (NSEvent) -> Void
    /// `nil` when the item cannot be dragged.
    let onDrag: () -> ItemsDrag?

    func makeNSView(context: Context) -> ItemMouseView { ItemMouseView() }

    func updateNSView(_ view: ItemMouseView, context: Context) {
        view.folder = folder
        view.onClick = onClick
        view.onDrag = onDrag
    }
}

/// Lies over the item and takes only the left button; the rest, such as menus and drops, belongs to SwiftUI.
class ItemMouseView: NSView {
    private static let dragDistance: CGFloat = 4

    var folder: FileID?
    var onClick: (NSEvent) -> Void = { _ in }
    var onDrag: () -> ItemsDrag? = { nil }

    override var isFlipped: Bool { true }
    override var mouseDownCanMoveWindow: Bool { false }

    /// The event being handled. Tests replace it and the next one, because a window that is not shown gets no events.
    static var currentEvent: () -> NSEvent? = { NSApp?.currentEvent }
    static var nextEvent: (NSWindow?) -> NSEvent? = { $0?.nextEvent(matching: [.leftMouseDragged, .leftMouseUp]) }

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard let event = Self.currentEvent(), Self.takes(event) else { return nil }
        return super.hitTest(point)
    }

    /// A click with Control opens the menu.
    static func takes(_ event: NSEvent) -> Bool {
        event.type == .leftMouseDown && !event.modifierFlags.contains(.control)
    }

    /// Follows the mouse until the end of the click or the start of a drag, as a button does. Otherwise the gesture that
    /// clears the selection around the items could get the same click.
    override func mouseDown(with press: NSEvent) {
        while let event = Self.nextEvent(window) {
            let (start, now) = (press.locationInWindow, event.locationInWindow)
            if event.type == .leftMouseUp {
                if bounds.contains(convert(now, from: nil)) { onClick(event) }
                return
            }
            if hypot(now.x - start.x, now.y - start.y) >= Self.dragDistance { return startDrag(from: press) }
        }
    }

    private func startDrag(from press: NSEvent) {
        guard let drag = onDrag() else { return }
        let point = convert(press.locationInWindow, from: nil)
        let items = drag.draggingItems(at: point, scale: window?.backingScaleFactor ?? 2)
        guard !items.isEmpty else { return drag.end(with: []) }
        begin(drag, with: items, from: press)
    }

    /// The system measures from the event it gets, so it must be the one the picture was placed by.
    func begin(_ drag: ItemsDrag, with items: [NSDraggingItem], from press: NSEvent) {
        beginDraggingSession(with: items, event: press, source: drag).draggingFormation = .none
    }
}
#endif
