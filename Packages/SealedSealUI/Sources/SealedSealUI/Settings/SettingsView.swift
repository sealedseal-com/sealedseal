import SwiftUI

/// The content of the settings window: locking, keys and language.
public struct SettingsView: View {
    private static let languageSettings = URL(
        string: "x-apple.systempreferences:com.apple.Localization-Settings.extension")

    private let model: AppModel
    @Bindable private var autoLock: AutoLock
    @Environment(\.openURL) private var openURL

    public init(model: AppModel, autoLock: AutoLock) {
        self.model = model
        self.autoLock = autoLock
    }

    public var body: some View {
        screen
            .frame(width: 460)
            .fixedSize(horizontal: false, vertical: true)
            .background(Theme.Colors.background)
            .modifier(PrivacyCover(isCovered: model.isCovered))
            .preferredColorScheme(.dark)
            .tint(Theme.Colors.accent)
    }

    @ViewBuilder private var screen: some View {
        switch model.keys.screen {
        case .overview: overview
        case .passwordChange(let form): PasswordChangeView(model: form) { model.keys.cancel() }
        case .recoveryKeyRequest(let form): RecoveryKeyRequestView(model: form) { model.keys.cancel() }
        case .recoveryKey(let recoveryKey): RecoveryKeyView(model: recoveryKey)
        }
    }

    private var overview: some View {
        VStack(alignment: .leading, spacing: 28) {
            section(.settings("Locking")) {
                Picker(selection: $autoLock.minutes) {
                    ForEach(AutoLock.choices, id: \.self) { minutes in
                        Text(Duration.seconds(minutes * 60), format: .units(allowed: [.minutes], width: .wide))
                    }
                } label: {
                    Text(.settings("Lock after inactivity"))
                }
                note(.settings("The vault also locks when the screen locks and when the Mac goes to sleep."))
            }
            section(.settings("Password and recovery key")) { keys }
            section(.settings("Language")) {
                note(
                    .settings(
                        "The app uses the language of the system. You can choose another one in System Settings, under Language & Region."
                    ))
                if let url = Self.languageSettings {
                    button(.settings("Open System Settings")) { openURL(url) }
                }
            }
        }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(28)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    @ViewBuilder private var keys: some View {
        if model.keys.isUnlocked {
            if model.keys.isRecoveryKeyDamaged { WarningBox(text: .damagedRecoveryKey) }
            if model.keys.isPasswordChanged {
                Label {
                    Text(.settings("The password was changed."))
                } icon: {
                    Image(systemName: "checkmark.circle").foregroundStyle(Theme.Colors.accent)
                }
            }
            HStack(spacing: 12) {
                button(.settings("Change Password…")) { model.keys.startPasswordChange() }
                button(.settings("New Recovery Key…")) { model.keys.startRecoveryKeyRequest() }
            }
        } else {
            note(.settings("Unlock the vault to change the password or the recovery key."))
        }
    }

    private func section(
        _ title: LocalizedStringResource, @ViewBuilder content: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(Theme.Fonts.bodyEmphasized).accessibilityAddTraits(.isHeader)
            content()
        }
    }

    private func note(_ text: LocalizedStringResource) -> some View {
        Text(text).font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textSecondary)
    }

    private func button(_ title: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title) }.buttonStyle(.themeSecondary)
    }
}

private struct PasswordChangeView: View {
    @Bindable var model: PasswordChangeModel
    let onCancel: () -> Void

    var body: some View {
        FormScreen(
            icon: "lock.rotation", title: .settings("Change the password"),
            text: .settings("The recovery key stays the same.")
        ) {
            LabeledField(label: .settings("Current password"), text: $model.currentPassword)
            NewPasswordFields(newPassword: $model.newPassword)
            if let error = model.error { ErrorText(error.message) }
            SubmitButton(
                title: .settings("Change password"), isWorking: model.isWorking, isEnabled: model.canSubmit
            ) {
                Task { await model.submit() }
            }
            CancelButton(action: onCancel)
        }
        .disabled(model.isWorking)
    }
}

private struct RecoveryKeyRequestView: View {
    @Bindable var model: RecoveryKeyRequestModel
    let onCancel: () -> Void

    var body: some View {
        FormScreen(
            icon: "key", title: .settings("Create a new recovery key"),
            text: .settings("The new key replaces the old one, which stops working at once.")
        ) {
            LabeledField(label: .settings("Current password"), text: $model.password)
            if let error = model.error { ErrorText(error.message) }
            SubmitButton(title: .settings("Create key"), isWorking: model.isWorking, isEnabled: model.canSubmit) {
                Task { await model.submit() }
            }
            CancelButton(action: onCancel)
        }
        .disabled(model.isWorking)
    }
}

private struct CancelButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(.common("Cancel")).frame(maxWidth: .infinity) }
            .buttonStyle(.themeSecondary)
            .keyboardShortcut(.cancelAction)
    }
}

#if os(macOS)
/// Offers a new recovery key above the main window.
struct DamagedRecoveryKeyBanner: View {
    var body: some View {
        HStack(spacing: 16) {
            WarningBox(text: .damagedRecoveryKey)
            SettingsLink { Text(.settings("Open Settings…")) }.buttonStyle(.themeSecondary)
        }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(12)
        .background(Theme.Colors.background)
    }
}
#endif

extension LocalizedStringResource {
    fileprivate static var damagedRecoveryKey: LocalizedStringResource {
        .settings("The stored recovery key is damaged and cannot open the vault. Create a new one.")
    }
}
