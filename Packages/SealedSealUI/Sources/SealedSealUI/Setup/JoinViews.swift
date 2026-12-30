import SwiftUI

/// Asks for the password of the vault found in iCloud.
struct JoinView: View {
    @Bindable var model: JoinModel
    @FocusState private var isFocused: Bool

    var body: some View {
        FormScreen(
            icon: "icloud", title: .setup("Your vault was found in iCloud"),
            text: .setup("Enter its password to use it on this device too.")
        ) {
            LabeledField(label: .setup("Password"), text: $model.password)
                .focused($isFocused)
                .disabled(model.isWorking)
                .onAppear { isFocused = true }
                // The field loses the focus while it is disabled.
                .onChange(of: model.isWorking) { if !model.isWorking { isFocused = true } }
            if let error = model.error { ErrorText(error.message) }
            SubmitButton(title: .setup("Open vault"), isWorking: model.isWorking, isEnabled: model.canSubmit) {
                Task { await model.submit() }
            }
            Button {
                model.forgotPassword()
            } label: {
                Text(.setup("Forgot your password?")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.themeSecondary)
            .disabled(model.isWorking)
        }
        .submitsFromKeyboard { await model.submit() }
    }
}

/// iCloud could not be asked for a vault, so creating one must be a decision of the user.
struct CloudUnknownView: View {
    let onTryAgain: () async -> Void
    let onCreate: () -> Void

    var body: some View {
        FormScreen(
            icon: "exclamationmark.icloud", title: .setup("iCloud could not be checked"),
            text: .setup("You may already have a vault there. A vault created now may stay only on this device.")
        ) {
            SubmitButton(title: .common("Try Again"), isWorking: false, isEnabled: true) {
                Task { await onTryAgain() }
            }
            Button(action: onCreate) {
                Text(.setup("Create a Vault on This Device")).frame(maxWidth: .infinity)
            }
            .buttonStyle(.themeSecondary)
        }
    }
}
