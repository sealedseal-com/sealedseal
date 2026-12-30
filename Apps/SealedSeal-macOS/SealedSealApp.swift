import SealedSealCloudKit
import SealedSealUI
import SealedSealVault
import SwiftUI

@main
struct SealedSealApp: App {
    @State private var model: AppModel
    @State private var autoLock: AutoLock
    @State private var lockMonitor: MacLockMonitor

    init() {
        let service = StoredVaultService(
            biometrics: BiometricKeys(store: KeychainKeyStore()),
            // Only in a build with the entitlements for iCloud.
            cloud: CloudKitDatabase(bundle: .main))
        let model = AppModel(service: service, sharingSource: MacSharingSource())
        let autoLock = AutoLock { [weak model] in model?.beginLocking() }
        model.autoLock = autoLock
        _model = State(initialValue: model)
        _autoLock = State(initialValue: autoLock)
        _lockMonitor = State(initialValue: MacLockMonitor(model: model, autoLock: autoLock))
    }

    var body: some Scene {
        Window("SealedSeal", id: "main") {
            RootView(model: model)
                .environment(autoLock)
                .frame(minWidth: 860, minHeight: 720)
                .onAppear { lockMonitor.start() }
        }
        .defaultSize(width: 1280, height: 800)

        Settings {
            SettingsView(model: model, autoLock: autoLock)
                // A typed password must not wait in a closed window.
                .onDisappear { model.keys.cancel() }
        }
    }
}
