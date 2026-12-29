#if os(macOS)
import AppKit
import SwiftUI

/// A visible text field whose text cannot leave it: a confidential phrase from a document or the name of an item.
struct ProtectedSearchField: NSViewRepresentable {
    /// Lets a keyboard shortcut move the focus to the field.
    @MainActor final class Focus {
        fileprivate weak var field: NSTextField?

        func take() { field?.window?.makeFirstResponder(field) }
    }

    @Binding var text: String
    let prompt: LocalizedStringResource
    let focus: Focus
    /// Takes the focus and selects the text when it appears.
    var isFocusedAtStart = false
    let onSubmit: () -> Void
    /// What Escape does; `nil` leaves it to the window.
    var onCancel: (() -> Void)?
    @Environment(\.locale) private var locale

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeNSView(context: Context) -> NSTextField {
        let field = isFocusedAtStart ? FocusedTextField() : NSTextField()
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

        func control(_ control: NSControl, textView: NSTextView, doCommandBy command: Selector) -> Bool {
            guard command == #selector(NSResponder.cancelOperation(_:)), let onCancel = parent.onCancel else {
                return false
            }
            onCancel()
            return true
        }

        @objc fileprivate func submit() { parent.onSubmit() }
    }
}

private final class FocusedTextField: NSTextField {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        // Later, because the window is still being put together.
        Task { [weak self] in
            guard let self, currentEditor() == nil else { return }
            window?.makeFirstResponder(self)
        }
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

    override func setUpFieldEditorAttributes(_ textObj: NSText) -> NSText {
        let editor = super.setUpFieldEditorAttributes(textObj)
        // After the default, which follows the settings of the system.
        (editor as? ProtectedFieldEditor)?.turnOffTextServices()
        return editor
    }
}

/// Text can be typed and pasted, but not copied, cut, dragged out, sent to a service, looked up or spell checked.
final class ProtectedFieldEditor: NSTextView {
    /// They would get the text and may remember it.
    fileprivate func turnOffTextServices() {
        writingToolsBehavior = .none
        inlinePredictionType = .no
        mathExpressionCompletionType = .no
        isContinuousSpellCheckingEnabled = false
        isGrammarCheckingEnabled = false
        isAutomaticSpellingCorrectionEnabled = false
        isAutomaticTextReplacementEnabled = false
        isAutomaticTextCompletionEnabled = false
        isAutomaticDataDetectionEnabled = false
        isAutomaticLinkDetectionEnabled = false
    }

    // The commands of the Edit menu.
    override func checkSpelling(_ sender: Any?) {}
    override func showGuessPanel(_ sender: Any?) {}
    override func complete(_ sender: Any?) {}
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
