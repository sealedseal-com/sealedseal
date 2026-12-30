#if os(macOS)
import AppKit
import SwiftUI

/// A visible text field whose text cannot leave it: the user may type a confidential phrase from a document.
struct ProtectedSearchField: NSViewRepresentable {
    /// Lets a keyboard shortcut move the focus to the field.
    @MainActor final class Focus {
        fileprivate weak var field: NSTextField?

        func take() { field?.window?.makeFirstResponder(field) }
    }

    @Binding var text: String
    let prompt: LocalizedStringResource
    let focus: Focus
    let onSubmit: () -> Void
    @Environment(\.locale) private var locale

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = NSTextField()
        let cell = ProtectedTextFieldCell(textCell: "")
        cell.isEditable = true
        cell.isSelectable = true
        cell.isScrollable = true
        cell.usesSingleLineMode = true
        // Return only; the default also submits when the field loses the focus.
        cell.sendsActionOnEndEditing = false
        field.cell = cell
        field.isBordered = false
        field.drawsBackground = false
        field.focusRingType = .none
        field.font = .systemFont(ofSize: 13)
        field.textColor = NSColor(Theme.Colors.textPrimary)
        field.delegate = context.coordinator
        field.target = context.coordinator
        field.action = #selector(Coordinator.submit)
        focus.field = field
        return field
    }

    func updateNSView(_ field: NSTextField, context: Context) {
        context.coordinator.parent = self
        if field.stringValue != text { field.stringValue = text }
        var prompt = prompt
        prompt.locale = locale
        field.placeholderString = String(localized: prompt)
        field.setAccessibilityLabel(field.placeholderString)
    }

    static func dismantleNSView(_ field: NSTextField, coordinator: Coordinator) {
        field.abortEditing()
        field.stringValue = ""
    }

    @MainActor final class Coordinator: NSObject, NSTextFieldDelegate {
        fileprivate var parent: ProtectedSearchField

        init(_ parent: ProtectedSearchField) { self.parent = parent }

        func controlTextDidChange(_ notification: Notification) {
            guard let field = notification.object as? NSTextField else { return }
            parent.text = field.stringValue
        }

        @objc fileprivate func submit() { parent.onSubmit() }
    }
}

final class ProtectedTextFieldCell: NSTextFieldCell {
    private lazy var editor: ProtectedFieldEditor = {
        let editor = ProtectedFieldEditor()
        editor.isFieldEditor = true
        return editor
    }()

    // The shared editor of the window would offer copying.
    override func fieldEditor(for controlView: NSView) -> NSTextView? { editor }
}

/// Text can be typed and pasted, but not copied, cut, dragged out, sent to a service or looked up.
final class ProtectedFieldEditor: NSTextView {
    override var writablePasteboardTypes: [NSPasteboard.PasteboardType] { [] }
    override func copy(_ sender: Any?) {}
    override func cut(_ sender: Any?) {}
    override func menu(for event: NSEvent) -> NSMenu? { nil }
    override func quickLook(with event: NSEvent) {}
    override func dragSelection(with event: NSEvent, offset mouseOffset: NSSize, slideBack: Bool) -> Bool { false }
    // "Use Selection for Find" writes to a pasteboard shared by all apps.
    override func performFindPanelAction(_ sender: Any?) {}
    override func performTextFinderAction(_ sender: Any?) {}
    override func validRequestor(
        forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?
    ) -> Any? { nil }
}
#endif
