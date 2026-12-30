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
        .submitsFromKeyboard { await model.submit() }
        .disabled(model.isWorking)
    }
}

struct RecoveryKeyView: View {
    @Bindable var model: RecoveryKeyModel
    /// Whether the key is valid, when that is not certain.
    var notice: LocalizedStringResource?
    @Environment(\.isTouch) private var isTouch
    /// Room for one group of the key, also in large text.
    @ScaledMetric(relativeTo: .body) private var groupWidth: CGFloat = 60

    private var columns: [GridItem] {
        isTouch ? [GridItem(.adaptive(minimum: groupWidth))] : Array(repeating: GridItem(.flexible()), count: 4)
    }

    var body: some View {
        FormScreen(
            icon: "key", title: .setup("Your recovery key"),
            text: .setup(
                "Save the key somewhere safe. It opens the vault if you forget the password. It will not be shown again."
            )
        ) {
            if let notice { WarningBox(text: notice) }
            // Not selectable: a copy by ⌘C or drag would go around the protection of `RecoveryKeyClipboard`.
            LazyVGrid(columns: columns, spacing: 12) {
                ForEach(Array(model.key.groups.enumerated()), id: \.offset) { index, group in
                    Text(verbatim: group)
                        .font(Theme.Fonts.recoveryKey)
                        .speechSpellsOutCharacters()
                        .accessibilityLabel(Text(.setup("Group \(index + 1): \(group)")))
                }
            }
            .padding(16)
            .background(Theme.Colors.control, in: RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius))
            Button {
                model.copy()
            } label: {
                Label {
                    Text(.setup("Copy"))
                } icon: {
                    Image(systemName: "doc.on.doc")
                }
                .frame(maxWidth: .infinity)
            }
            .buttonStyle(.themeSecondary)
            if model.isCopied { CopiedMessage() }
            WarningBox(
                text: .setup("If you lose both the password and the recovery key, your data is lost for good."))
            Toggle(isOn: $model.isWrittenDown) { Text(.setup("I have saved the recovery key")) }
                .tint(Theme.Colors.accent)
            SubmitButton(title: .setup("Continue"), isWorking: false, isEnabled: model.isWrittenDown) {
                model.confirm()
            }
        }
    }
}

private struct CopiedMessage: View {
    private let text = LocalizedStringResource.setup("The key is copied. The clipboard will be cleared in 60 seconds.")

    var body: some View {
        Label {
            Text(text)
        } icon: {
            Image(systemName: "checkmark.circle").foregroundStyle(Theme.Colors.accent)
        }
        .onAppear { AccessibilityNotification.Announcement(String(localized: text)).post() }
    }
}

struct UnlockView: View {
    @Bindable var model: UnlockModel
    @FocusState private var isFocused: Bool

    var body: some View {
        FormScreen(picture: .seal, title: .setup("The vault is locked"), text: nil) {
            if case .lost(let loss) = model.biometrics.key {
                WarningBox(text: VaultError.biometricKeyLost(loss).message)
            }
            switch model.form {
            case .unknown: EmptyView()
            case .biometrics(let method): biometricForm(method)
            case .password(let alternative): passwordForm(alternative)
            }
        }
        .submitsFromKeyboard { await submit() }
    }

    @ViewBuilder private func biometricForm(_ method: BiometricMethod) -> some View {
        SubmitButton(
            title: method.unlockTitle, icon: method.icon, isWorking: model.isWorking, isEnabled: !model.isWorking
        ) {
            Task { await model.unlockWithBiometrics() }
        }
        if let error = model.error { ErrorText(error.message) }
        LinkButton(title: .setup("Unlock with the password")) { model.choosePassword() }
            .disabled(model.isWorking)
    }

    @ViewBuilder private func passwordForm(_ alternative: BiometricMethod?) -> some View {
        LabeledField(label: .setup("Password"), text: $model.password)
            .focused($isFocused)
            .disabled(model.isWorking)
            .onAppear { isFocused = true }
            // The field loses the focus while it is disabled.
            .onChange(of: model.isWorking) { if !model.isWorking { isFocused = true } }
        if let error = model.error { ErrorText(error.message) }
        // Enabled also without a password; then it only returns the focus to the field.
        SubmitButton(title: .setup("Unlock"), isWorking: model.isWorking, isEnabled: !model.isWorking) {
            Task { await submit() }
        }
        Button {
            model.forgotPassword()
        } label: {
            Text(.setup("Forgot your password?")).frame(maxWidth: .infinity)
        }
        .buttonStyle(.themeSecondary)
        .disabled(model.isWorking)
        if let alternative {
            LinkButton(title: alternative.unlockTitle) { Task { await model.chooseBiometrics() } }
                .disabled(model.isWorking)
        }
    }

    private func submit() async {
        guard model.canSubmit else { return isFocused = true }
        await model.submit()
    }
}

/// The space of the form in `UnlockView`, for the cover. Without fields, which would offer saved passwords.
struct UnlockFormSpace: View {
    let biometrics: BiometricStatus
    let form: UnlockModel.Form

    var body: some View {
        if case .lost(let loss) = biometrics.key { WarningBox(text: VaultError.biometricKeyLost(loss).message) }
        switch form {
        case .unknown: EmptyView()
        case .biometrics(let method):
            button(method.unlockTitle, icon: method.icon)
            LinkButton(title: .setup("Unlock with the password")) {}
        case .password(let alternative):
            VStack(alignment: .leading, spacing: 6) {
                Text(.setup("Password")).font(Theme.Fonts.caption)
                Text(verbatim: " ").padding(.vertical, 8).frame(minHeight: Theme.Metrics.controlHeight)
            }
            button(.setup("Unlock"))
            Button {
            } label: {
                Text(.setup("Forgot your password?")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.themeSecondary)
            if let alternative { LinkButton(title: alternative.unlockTitle) {} }
        }
    }

    private func button(_ title: LocalizedStringResource, icon: String? = nil) -> some View {
        SubmitButton(title: title, icon: icon, isWorking: false, isEnabled: false, isDefault: false) {}
    }
}

extension BiometricMethod {
    fileprivate var unlockTitle: LocalizedStringResource {
        switch self {
        case .touchID: .setup("Unlock with Touch ID")
        case .faceID: .setup("Unlock with Face ID")
        }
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
                    .font(Theme.Fonts.typedRecoveryKey)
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
        .submitsFromKeyboard { await model.submit() }
        .disabled(model.isWorking)
    }
}

struct WarningBox: View {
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
