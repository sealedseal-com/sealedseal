import SwiftUI

/// A screen with one centered column: setup, recovery key and unlocking.
struct FormScreen<Content: View>: View {
    let icon: String
    let title: LocalizedStringResource
    let text: LocalizedStringResource?
    @ViewBuilder let content: Content
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        Group {
            if isTouch {
                // Scrolls when the text is large or the software keyboard takes half of the screen.
                ScrollView {
                    column.frame(maxWidth: 440).padding(24).frame(maxWidth: .infinity)
                }
                .scrollBounceBehavior(.basedOnSize)
                .scrollDismissesKeyboard(.interactively)
            } else {
                column.frame(width: 400).padding(28)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Theme.Colors.background)
    }

    private var column: some View {
        VStack(alignment: .leading, spacing: 16) {
            Image(systemName: icon)
                .font(.system(size: 28))
                .foregroundStyle(Theme.Colors.accent)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 6) {
                Text(title).font(Theme.Fonts.title).accessibilityAddTraits(.isHeader)
                if let text { Text(text).foregroundStyle(Theme.Colors.textSecondary) }
            }
            content
        }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .fixedSize(horizontal: false, vertical: true)
    }
}

/// A field for a secret. Always a secure one, because the system then refuses to copy, cut or drag the text out.
struct LabeledField: View {
    let label: LocalizedStringResource
    @Binding var text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(label)
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
                .accessibilityHidden(true)
            SecureField(text: $text, prompt: noPrompt) { Text(label) }
                .labelsHidden()
                .textFieldStyle(.plain)
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .frame(minHeight: Theme.Metrics.controlHeight)
                .background(Theme.Colors.control, in: shape)
                .overlay(shape.strokeBorder(Theme.Colors.controlBorder))
        }
    }

    /// Without it the label would be repeated inside the empty field.
    private var noPrompt: Text { Text(verbatim: "") }
    private var shape: RoundedRectangle { RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius) }
}

struct NewPasswordFields: View {
    @Binding var newPassword: NewPassword

    var body: some View {
        LabeledField(label: .setup("New password"), text: $newPassword.password)
        LabeledField(label: .setup("New password again"), text: $newPassword.confirmation)
        switch newPassword.visibleProblem {
        case .tooShort:
            ErrorText(.setup("Use at least \(NewPassword.minimumLength) characters."))
        case .different: ErrorText(.setup("The passwords are not the same."))
        case nil:
            Text(.setup("Use at least \(NewPassword.minimumLength) characters."))
                .font(Theme.Fonts.caption)
                .foregroundStyle(Theme.Colors.textSecondary)
        }
    }
}

struct ErrorText: View {
    let message: LocalizedStringResource

    init(_ message: LocalizedStringResource) { self.message = message }

    var body: some View {
        Label {
            Text(message)
        } icon: {
            Image(systemName: "exclamationmark.circle")
        }
        .foregroundStyle(Theme.Colors.error)
        .onAppear { AccessibilityNotification.Announcement(String(localized: message)).post() }
    }
}

/// The main button of a form; it reacts to Return and shows that work is in progress.
struct SubmitButton: View {
    let title: LocalizedStringResource
    let isWorking: Bool
    let isEnabled: Bool
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            ZStack {
                Text(title).opacity(isWorking ? 0 : 1)
                if isWorking { ProgressView().controlSize(.small) }
            }
            .frame(maxWidth: .infinity)
        }
        .buttonStyle(.themePrimary)
        .keyboardShortcut(.defaultAction)
        .disabled(!isEnabled)
    }
}
