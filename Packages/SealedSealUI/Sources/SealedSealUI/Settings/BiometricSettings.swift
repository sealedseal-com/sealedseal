import Observation
import SwiftUI

/// Asking for the password before the key is stored on the device.
@MainActor @Observable
final class BiometricRequestModel {
    let method: BiometricMethod
    var password = ""
    private(set) var isWorking = false
    private(set) var error: VaultError?

    private let service: any VaultService
    private let onTurnOn: (BiometricRequestModel) -> Void

    init(method: BiometricMethod, service: any VaultService, onTurnOn: @escaping (BiometricRequestModel) -> Void) {
        self.method = method
        self.service = service
        self.onTurnOn = onTurnOn
    }

    var canSubmit: Bool { !isWorking && !password.isEmpty }

    func submit() async {
        guard canSubmit else { return }
        isWorking = true
        error = nil
        defer { isWorking = false }
        do {
            try await service.turnOnBiometrics(password: password)
            password = ""
            onTurnOn(self)
        } catch {
            password = ""
            self.error = VaultError(error)
        }
    }
}

/// The switch, only where it can do something.
struct BiometricSection: View {
    let keys: KeySettingsModel

    var body: some View {
        if keys.isUnlocked, let name = keys.biometrics.method?.name, keys.biometrics.isReady || isOn {
            SettingsSection(title: .settings("Unlocking")) {
                Toggle(isOn: Binding(get: { isOn }, set: { keys.setBiometrics($0) })) {
                    Text(.settings("Unlock with \(name)"))
                }
                .tint(Theme.Colors.accent)
                if case .lost(let loss) = keys.biometrics.key { ErrorText(VaultError.biometricKeyLost(loss).message) }
                if let error = keys.biometricsError { ErrorText(error.message) }
                SettingsNote(
                    text: .settings(
                        "The key of the vault stays only on this device. Turn this on again after you add or remove a fingerprint or face."
                    ))
            }
        }
    }

    private var isOn: Bool { keys.biometrics.key == .on }
}

struct BiometricRequestView: View {
    @Bindable var model: BiometricRequestModel
    let onCancel: () -> Void

    var body: some View {
        let name = model.method.name
        FormScreen(
            icon: model.method.icon, title: .settings("Unlock with \(name)"),
            text: .settings("Anyone whose fingerprint or face is set up on this device will be able to open the vault.")
        ) {
            LabeledField(label: .settings("Current password"), text: $model.password)
            if let error = model.error { ErrorText(error.message) }
            SubmitButton(title: .settings("Turn on"), isWorking: model.isWorking, isEnabled: model.canSubmit) {
                Task { await model.submit() }
            }
            CancelButton(action: onCancel)
        }
        .submitsFromKeyboard { await model.submit() }
        .disabled(model.isWorking)
    }
}

extension BiometricMethod {
    /// Names of Apple, the same in every language.
    var name: String {
        switch self {
        case .touchID: "Touch ID"
        case .faceID: "Face ID"
        }
    }

    var icon: String {
        switch self {
        case .touchID: "touchid"
        case .faceID: "faceid"
        }
    }
}
