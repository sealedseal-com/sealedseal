import SealedSealCloudKit
import SealedSealUI
import SealedSealVault
import SwiftUI

@main
struct SealedSealApp: App {
    @UIApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var model: AppModel
    @State private var backgroundLock: BackgroundLock
    @State private var lockMonitor: PhoneLockMonitor

    init() {
        let service = StoredVaultService(
            biometrics: BiometricKeys(store: KeychainKeyStore()),
            // Only in a build with the entitlements for iCloud.
            cloud: CloudKitDatabase(bundle: .main))
        let model = AppModel(service: service, sharingSource: PhoneSharingSource())
        let backgroundLock = BackgroundLock(model: model)
        let lockMonitor = PhoneLockMonitor(model: model, backgroundLock: backgroundLock)
        // Before the first window, so that no change of its state is missed.
        lockMonitor.start()
        _model = State(initialValue: model)
        _backgroundLock = State(initialValue: backgroundLock)
        _lockMonitor = State(initialValue: lockMonitor)
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .environment(backgroundLock)
        }
    }
}

private final class AppDelegate: NSObject, UIApplicationDelegate {
    /// A keyboard of another developer could read the password and the names.
    func application(
        _ application: UIApplication,
        shouldAllowExtensionPointIdentifier extensionPointIdentifier: UIApplication.ExtensionPointIdentifier
    ) -> Bool { extensionPointIdentifier != .keyboard }
}
