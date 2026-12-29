import SwiftUI

struct SetupView: View {
    @Bindable var model: SetupModel

    var body: some View {
        FormScreen(
            icon: "lock.shield", title: .setup("Create a vault"),
            text: .setup("The vault is encrypted with a password that only you know.")
        ) {
            NewPasswordFields(newPassword: $model.newPassword)
            WarningBox(
                text: .setup(
                    "Nobody can reset the password. If you also lose the recovery key, your data is lost for good."
                ))
            if let error = model.error { ErrorText(error.message) }
            SubmitButton(title: .setup("Create vault"), isWorking: model.isWorking, isEnabled: model.canSubmit) {
                Task { await model.submit() }
            }
        }
        .disabled(model.isWorking)
    }
}

struct RecoveryKeyView: View {
    @Bindable var model: RecoveryKeyModel

    var body: some View {
        FormScreen(
            icon: "key", title: .setup("Your recovery key"),
            text: .setup(
                "Write the key down and keep it safe. It opens the vault if you forget the password. It will not be shown again."
            )
        ) {
            // Not selectable: nothing from the vault may reach the clipboard.
            LazyVGrid(columns: Array(repeating: GridItem(.flexible()), count: 4), spacing: 12) {
                ForEach(Array(model.key.groups.enumerated()), id: \.offset) { index, group in
                    Text(verbatim: group)
                        .font(.system(size: 17, weight: .medium, design: .monospaced))
                        .speechSpellsOutCharacters()
                        .accessibilityLabel(Text(.setup("Group \(index + 1): \(group)")))
                }
            }
            .padding(16)
            .background(Theme.Colors.control, in: RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius))
            WarningBox(
                text: .setup("If you lose both the password and the recovery key, your data is lost for good."))
            Toggle(isOn: $model.isWrittenDown) { Text(.setup("I have written down the recovery key")) }
                .tint(Theme.Colors.accent)
            SubmitButton(title: .setup("Continue"), isWorking: false, isEnabled: model.isWrittenDown) {
                model.confirm()
            }
        }
    }
}

struct UnlockView: View {
    @Bindable var model: UnlockModel
    @FocusState private var isFocused: Bool

    var body: some View {
        FormScreen(icon: "lock", title: .setup("The vault is locked"), text: nil) {
            LabeledField(label: .setup("Password"), text: $model.password)
                .focused($isFocused)
                .disabled(model.isWorking)
            if let error = model.error { ErrorText(error.message) }
            SubmitButton(title: .setup("Unlock"), isWorking: model.isWorking, isEnabled: model.canSubmit) {
                Task {
                    await model.submit()
                    isFocused = true
                }
            }
            Button {
                model.forgotPassword()
            } label: {
                Text(.setup("Forgot your password?")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.themeSecondary)
            .disabled(model.isWorking)
        }
        .onAppear { isFocused = true }
    }
}

struct RecoveryView: View {
    @Bindable var model: RecoveryModel

    var body: some View {
        FormScreen(
            icon: "key", title: .setup("Unlock with the recovery key"),
            text: .setup("Type the key you wrote down when you created the vault, and choose a new password.")
        ) {
            LabeledField(label: .setup("Recovery key"), text: $model.keyText)
            if !model.keyText.isEmpty {
                // Shows what was typed, so that a mistake can be found. Not selectable, unlike an ordinary field.
                Text(verbatim: RecoveryKeyCode.grouped(model.keyText))
                    .font(.system(size: 13, design: .monospaced))
                    .speechSpellsOutCharacters()
            }
            if case .key(let error) = model.failure { ErrorText(error.message) }
            NewPasswordFields(newPassword: $model.newPassword)
            if case .vault(let error) = model.failure { ErrorText(error.message) }
            SubmitButton(
                title: .setup("Set password and unlock"), isWorking: model.isWorking, isEnabled: model.canSubmit
            ) {
                Task { await model.submit() }
            }
            Button {
                model.cancel()
            } label: {
                Text(.common("Cancel")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.themeSecondary)
            .keyboardShortcut(.cancelAction)
        }
        .disabled(model.isWorking)
    }
}

private struct WarningBox: View {
    let text: LocalizedStringResource

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(Theme.Colors.accent)
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .overlay(
            RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius).strokeBorder(Theme.Colors.controlBorder))
    }
}

extension RecoveryKeyCode.ParsingError {
    var message: LocalizedStringResource {
        switch self {
        case .incomplete: .setup("The recovery key is not complete.")
        case .tooLong: .setup("The recovery key has too many characters.")
        case .invalidCharacter: .setup("The recovery key contains a character that is never used in it.")
        case .mistyped: .setup("There is a typing mistake in the recovery key.")
        }
    }
}
