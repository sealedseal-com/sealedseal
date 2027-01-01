import SwiftUI

// The parts of the settings shared by the window of the Mac and the screen of iPhone and iPad.

/// The overview, or the form or the new recovery key opened from it.
struct KeySettingsScreen<Overview: View>: View {
    let model: AppModel
    @ViewBuilder let overview: Overview

    private var keys: KeySettingsModel { model.keys }

    var body: some View {
        switch keys.screen {
        case .overview: overview.task { await keys.refreshBiometrics() }
        case .passwordChange(let form): PasswordChangeView(model: form) { keys.cancel() }
        case .recoveryKeyRequest(let form): RecoveryKeyRequestView(model: form) { keys.cancel() }
        case .recoveryKey(let recoveryKey): RecoveryKeyView(model: recoveryKey, notice: model.sync.keyNotice)
        case .biometricRequest(let form): BiometricRequestView(model: form) { keys.cancel() }
        }
    }
}

struct SettingsSection<Content: View>: View {
    let title: LocalizedStringResource
    @ViewBuilder let content: Content

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title).font(Theme.Fonts.bodyEmphasized).accessibilityAddTraits(.isHeader)
            content
        }
    }
}

struct SettingsNote: View {
    let text: LocalizedStringResource

    var body: some View {
        Text(text).font(Theme.Fonts.caption).foregroundStyle(Theme.Colors.textSecondary)
    }
}

/// What can be done with the password and the recovery key.
struct KeySettingsActions: View {
    let keys: KeySettingsModel
    let sync: SyncModel
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        if keys.isUnlocked {
            if keys.isRecoveryKeyDamaged { WarningBox(text: .damagedRecoveryKey) }
            if let notice = sync.keyNotice { WarningBox(text: notice) }
            if keys.isPasswordChanged {
                Label {
                    Text(.settings("The password was changed."))
                } icon: {
                    Image(systemName: "checkmark.circle").foregroundStyle(Theme.Colors.accent)
                }
            }
            let layout = isTouch ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 12))
            layout {
                button(.settings("Change Password…")) { keys.startPasswordChange() }
                button(.settings("New Recovery Key…")) { keys.startRecoveryKeyRequest() }
            }
        } else {
            SettingsNote(text: .settings("Unlock the vault to change the password or the recovery key."))
        }
    }

    private func button(_ title: LocalizedStringResource, action: @escaping () -> Void) -> some View {
        Button(action: action) { Text(title).frame(maxWidth: isTouch ? .infinity : nil) }
            .buttonStyle(.themeSecondary)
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
        .submitsFromKeyboard { await model.submit() }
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
        .submitsFromKeyboard { await model.submit() }
        .disabled(model.isWorking)
    }
}

struct CancelButton: View {
    let action: () -> Void

    var body: some View {
        Button(action: action) { Text(.common("Cancel")).frame(maxWidth: .infinity) }
            .buttonStyle(.themeSecondary)
            .keyboardShortcut(.cancelAction)
    }
}

/// Offers a new recovery key above the main window.
struct DamagedRecoveryKeyBanner: View {
    /// Used only on iPhone and iPad. The Mac opens the window with the settings.
    let onOpenSettings: () -> Void
    @Environment(\.isTouch) private var isTouch
    @Environment(\.isNarrow) private var isNarrowWindow
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.dynamicTypeSize) private var typeSize

    /// On iPhone in landscape two rows would leave no room for the items.
    private var isNarrow: Bool { isNarrowWindow && (heightClass != .compact || typeSize.isAccessibilitySize) }

    var body: some View {
        let layout = isNarrow ? AnyLayout(VStackLayout(spacing: 12)) : AnyLayout(HStackLayout(spacing: 16))
        layout {
            WarningBox(text: .damagedRecoveryKey)
            if isTouch {
                Button(action: onOpenSettings) { openTitle.frame(maxWidth: isNarrow ? .infinity : nil) }
                    .buttonStyle(.themeSecondary)
            } else {
                #if os(macOS)
                SettingsLink { openTitle }.buttonStyle(.themeSecondary)
                #endif
            }
        }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .padding(12)
        .background(Theme.Colors.background)
    }

    private var openTitle: Text { Text(.settings("Open Settings…")) }
}

extension LocalizedStringResource {
    fileprivate static var damagedRecoveryKey: LocalizedStringResource {
        .settings("The stored recovery key is damaged and cannot open the vault. Create a new one.")
    }
}

/// A choice of the time before a lock.
struct MinutesText: View {
    let minutes: Int

    var body: some View {
        if minutes == 0 {
            Text(.settings("Immediately"))
        } else {
            Text(Duration.seconds(minutes * 60), format: .units(allowed: [.minutes], width: .wide))
        }
    }
}
