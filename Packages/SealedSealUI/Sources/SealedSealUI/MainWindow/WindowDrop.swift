#if os(macOS)
import AppKit
import SealedSealCore
import SwiftUI
import UniformTypeIdentifiers

/// Takes what is dropped around the items into the open folder, and into a folder among the items when it is over one.
///
/// Such a folder takes drops itself, but only until other content is shown: SwiftUI then puts the new items under the
/// view that takes the drops of this modifier, whatever their order is. So it looks for the folder on its own.
struct WindowDrop: ViewModifier {
    let model: VaultBrowser
    @Environment(\.isTouch) private var isTouch
    @State private var area = DropAreaView()
    @State private var isTargeted = false

    func body(content: Content) -> some View {
        content
            .background { DropArea(view: area) }
            .overlay { if isTargeted, model.folderUnderDrop == nil, model.canImport { DropHighlight() } }
            .onDrop(of: Self.types(isTouch: isTouch), delegate: self)
    }

    private static func types(isTouch: Bool) -> [UTType] {
        isTouch ? [VaultItemsDrag.type] : [VaultItemsDrag.type, .fileURL]
    }
}

extension WindowDrop: @MainActor DropDelegate {
    func dropEntered(info: DropInfo) { follow(info) }

    func dropUpdated(info: DropInfo) -> DropProposal? {
        follow(info)
        return DropProposal(operation: .copy)
    }

    func dropExited(info: DropInfo) { end() }

    func performDrop(info: DropInfo) -> Bool {
        let folder = folder(at: info)
        end()
        guard folder != nil || model.canImport else { return false }
        return model.takeDrop(
            info.itemProviders(for: Self.types(isTouch: isTouch)), into: folder ?? model.currentFolder?.id,
            isTouch: isTouch)
    }

    /// It comes with every move of the pointer, so nothing is drawn again without a change.
    private func follow(_ info: DropInfo) {
        let folder = folder(at: info)
        if model.folderUnderDrop != folder { model.folderUnderDrop = folder }
        if !isTargeted { isTargeted = true }
    }

    /// Not one of the dragged items.
    private func folder(at info: DropInfo) -> FileID? {
        area.folder(at: info.location).flatMap { model.drag?.isDragging($0) == true ? nil : $0 }
    }

    private func end() {
        model.folderUnderDrop = nil
        isTargeted = false
    }
}

private struct DropArea: NSViewRepresentable {
    let view: DropAreaView

    func makeNSView(context: Context) -> DropAreaView { view }
    func updateNSView(_ view: DropAreaView, context: Context) {}
}

/// Has the place of the items in the window, and finds the folders among them by their `ItemMouseView`.
private final class DropAreaView: NSView {
    override var isFlipped: Bool { true }
    override func hitTest(_ point: NSPoint) -> NSView? { nil }

    func folder(at location: CGPoint) -> FileID? {
        guard let content = window?.contentView else { return nil }
        return Self.folder(at: convert(location, to: nil), in: content)
    }

    private static func folder(at point: CGPoint, in view: NSView) -> FileID? {
        if let item = view as? ItemMouseView {
            // Not the part that is scrolled away under the headings. The visible part may reach beyond the bounds.
            let visible = item.bounds.intersection(item.visibleRect)
            return visible.contains(item.convert(point, from: nil)) ? item.folder : nil
        }
        for subview in view.subviews {
            if let folder = folder(at: point, in: subview) { return folder }
        }
        return nil
    }
}
#endif
