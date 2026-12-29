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
#elseif os(iOS)
import SwiftUI

/// A visible text field whose text cannot leave it: a confidential phrase from a document or the name of an item.
struct ProtectedSearchField: UIViewRepresentable {
    /// Lets a keyboard shortcut move the focus to the field.
    @MainActor final class Focus {
        fileprivate weak var field: UITextField?

        func take() { field?.becomeFirstResponder() }
    }

    @Binding var text: String
    let prompt: LocalizedStringResource
    let focus: Focus
    /// Takes the focus and selects the text when it appears.
    var isFocusedAtStart = false
    let onSubmit: () -> Void
    /// Not used: Escape on a hardware keyboard presses the Cancel button.
    var onCancel: (() -> Void)?
    @Environment(\.locale) private var locale

    func makeCoordinator() -> Coordinator { Coordinator(self) }

    func makeUIView(context: Context) -> UITextField {
        let field = ProtectedTextField()
        field.isFocusedAtStart = isFocusedAtStart
        // Limited, because the field has a fixed height.
        field.font = UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: 17), maximumPointSize: 28)
        field.adjustsFontForContentSizeCategory = true
        field.textColor = UIColor(Theme.Colors.textPrimary)
        // Searching keeps the field open; a name is finished.
        field.returnKeyType = isFocusedAtStart ? .done : .search
        // The system must neither learn the words nor process them.
        field.autocorrectionType = .no
        field.spellCheckingType = .no
        field.inlinePredictionType = .no
        field.writingToolsBehavior = .none
        field.textDragInteraction?.isEnabled = false
        field.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        field.delegate = context.coordinator
        field.addTarget(context.coordinator, action: #selector(Coordinator.changed), for: .editingChanged)
        focus.field = field
        return field
    }

    func updateUIView(_ field: UITextField, context: Context) {
        context.coordinator.parent = self
        if field.text != text { field.text = text }
        var prompt = prompt
        prompt.locale = locale
        field.placeholder = String(localized: prompt)
        field.accessibilityLabel = field.placeholder
    }

    static func dismantleUIView(_ field: UITextField, coordinator: Coordinator) {
        field.text = ""
    }

    @MainActor final class Coordinator: NSObject, UITextFieldDelegate {
        fileprivate var parent: ProtectedSearchField

        init(_ parent: ProtectedSearchField) { self.parent = parent }

        @objc fileprivate func changed(_ field: UITextField) { parent.text = field.text ?? "" }

        func textFieldShouldReturn(_ field: UITextField) -> Bool {
            field.resignFirstResponder()
            parent.onSubmit()
            return false
        }

        /// Only Paste. The suggested menu also has Look Up, Translate and sharing.
        func textField(
            _ textField: UITextField, editMenuForCharactersIn range: NSRange, suggestedActions: [UIMenuElement]
        ) -> UIMenu? { UIMenu(children: Self.pasteCommands(in: suggestedActions)) }

        /// The command of the system, because an own one would ask for permission to paste.
        private static func pasteCommands(in elements: [UIMenuElement]) -> [UIMenuElement] {
            elements.flatMap { element -> [UIMenuElement] in
                if let menu = element as? UIMenu { return pasteCommands(in: menu.children) }
                let action = (element as? UICommand)?.action
                return action == #selector(UIResponderStandardEditActions.paste(_:)) ? [element] : []
            }
        }
    }
}

/// Text can be typed and pasted, but not copied or cut.
private final class ProtectedTextField: UITextField {
    var isFocusedAtStart = false

    override func didMoveToWindow() {
        super.didMoveToWindow()
        guard isFocusedAtStart, window != nil else { return }
        isFocusedAtStart = false
        // Later, because the sheet is still being put together.
        Task { [weak self] in
            guard let self, becomeFirstResponder() else { return }
            selectedTextRange = textRange(from: beginningOfDocument, to: endOfDocument)
        }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool {
        action == #selector(paste(_:)) && super.canPerformAction(action, withSender: sender)
    }
    override func copy(_ sender: Any?) {}
    override func cut(_ sender: Any?) {}
}
#endif
