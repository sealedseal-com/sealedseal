import SealedSealCloudKit
import SealedSealUI
import SealedSealVault
import SwiftUI

@main
struct SealedSealApp: App {
    @NSApplicationDelegateAdaptor private var appDelegate: AppDelegate
    @State private var model: AppModel
    @State private var autoLock: AutoLock
    @State private var backgroundLock: BackgroundLock
    @State private var lockMonitor: MacLockMonitor
    @State private var about = AboutPresenter(bundle: .main)

    init() {
        // Only in a build with the entitlements for iCloud.
        let cloud = CloudKitDatabase(bundle: .main)
        let service = StoredVaultService(biometrics: BiometricKeys(store: KeychainKeyStore()), cloud: cloud)
        let model = AppModel(service: service, sharingSource: MacSharingSource())
        let autoLock = AutoLock { [weak model] in model?.beginLocking() }
        model.autoLock = autoLock
        _model = State(initialValue: model)
        _autoLock = State(initialValue: autoLock)
        let backgroundLock = BackgroundLock(model: model, autoLock: autoLock)
        _backgroundLock = State(initialValue: backgroundLock)
        _lockMonitor = State(
            initialValue: MacLockMonitor(model: model, autoLock: autoLock, backgroundLock: backgroundLock))
        if cloud != nil {
            let triggers = SyncTriggers(target: service)
            AppDelegate.syncTriggers = triggers
            Visibility(target: service).followApp()
            let activations = SyncTriggers.activations(NSApplication.didBecomeActiveNotification)
            // Until the app ends, also with the vault locked.
            Task {
                await triggers.run(
                    activations: activations, network: SyncTriggers.network(), accounts: SyncTriggers.accounts())
            }
        }
    }

    var body: some Scene {
        Window("SealedSeal", id: "main") {
            RootView(model: model)
                .environment(autoLock)
                .frame(minWidth: 860, minHeight: 720)
                .onAppear { lockMonitor.start() }
        }
        .defaultSize(width: 1280, height: 800)
        .commands { AboutCommands(about: about) }

        Settings {
            SettingsView(model: model, autoLock: autoLock, backgroundLock: backgroundLock)
                // A typed password must not wait in a closed window.
                .onDisappear { model.keys.cancel() }
        }
    }
}

@MainActor private final class AppDelegate: NSObject, NSApplicationDelegate {
    /// `nil` in a build without sync.
    static var syncTriggers: SyncTriggers?

    func applicationDidFinishLaunching(_ notification: Notification) {
        // Silent notifications need no permission of the user.
        if Self.syncTriggers != nil { NSApplication.shared.registerForRemoteNotifications() }
    }

    func application(_ application: NSApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        didRegister(true)
    }

    func application(_ application: NSApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        didRegister(false)
    }

    private func didRegister(_ isRegistered: Bool) {
        guard let triggers = Self.syncTriggers else { return }
        Task { await triggers.registered(isRegistered) }
    }

    /// The only notifications are those of iCloud, and they only hint that something changed.
    func application(_ application: NSApplication, didReceiveRemoteNotification userInfo: [String: Any]) {
        guard let triggers = Self.syncTriggers else { return }
        Task { await triggers.notificationArrived() }
    }
}
