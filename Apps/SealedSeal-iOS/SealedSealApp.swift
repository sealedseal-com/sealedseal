import SealedSealCloudKit
import SealedSealStorage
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
        // The app may have ended while files were being shared or imported.
        ShareOut.removeLeftovers()
        PhotosImport.removeLeftovers()
        // Only in a build with the entitlements for iCloud.
        let cloud = CloudKitDatabase(bundle: .main)
        let service = StoredVaultService(
            biometrics: BiometricKeys(store: KeychainKeyStore()), cloud: cloud,
            handoff: HandoffDescriptor.container(for: .main))
        let model = AppModel(service: service, sharingSource: PhoneSharingSource())
        let backgroundLock = BackgroundLock(model: model)
        let lockMonitor = PhoneLockMonitor(model: model, backgroundLock: backgroundLock)
        // Before the first window, so that no change of its state is missed.
        lockMonitor.start()
        _model = State(initialValue: model)
        _backgroundLock = State(initialValue: backgroundLock)
        _lockMonitor = State(initialValue: lockMonitor)
        if cloud != nil { Self.startSync(of: service) }
        // On iPad the app can stay active next to the one that shares.
        Task { for await _ in HandoffSignal().arrivals() { await model.takeOverSharedFiles() } }
    }

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .environment(backgroundLock)
        }
    }

    /// Runs until the app ends, also when the system starts the app only for a notification.
    private static func startSync(of service: StoredVaultService) {
        let triggers = SyncTriggers(target: service)
        AppDelegate.syncTriggers = triggers
        Visibility(target: service).followApp()
        let activations = SyncTriggers.activations(UIApplication.didBecomeActiveNotification)
        Task {
            await triggers.run(
                activations: activations, network: SyncTriggers.network(), accounts: SyncTriggers.accounts())
        }

        let task = PhoneTransferTask(
            title: String(localized: UploadTaskText.title), handedOver: String(localized: UploadTaskText.handedOver)
        ) {
            String(localized: UploadTaskText.subtitle(done: $0.done, total: $0.total))
        }
        let transfer = BackgroundTransfer(target: service, task: task) {
            UIApplication.shared.applicationState != .background
        }
        let requests = PhoneWakeRequests()
        let wakes = UploadWakes(target: service, requests: requests) {
            transfer.isRunning || UIApplication.shared.applicationState != .background
        }
        requests.register(wakes)
        Task { await transfer.run(service.transfers, wakes: wakes) }
    }
}

private final class AppDelegate: NSObject, UIApplicationDelegate {
    /// `nil` in a build without sync.
    static var syncTriggers: SyncTriggers?

    /// A keyboard of another developer could read the password and the names.
    func application(
        _ application: UIApplication,
        shouldAllowExtensionPointIdentifier extensionPointIdentifier: UIApplication.ExtensionPointIdentifier
    ) -> Bool { extensionPointIdentifier != .keyboard }

    func application(
        _ application: UIApplication, didFinishLaunchingWithOptions options: [UIApplication.LaunchOptionsKey: Any]?
    ) -> Bool {
        // Silent notifications need no permission of the user.
        if Self.syncTriggers != nil { application.registerForRemoteNotifications() }
        return true
    }

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        didRegister(true)
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: any Error) {
        didRegister(false)
    }

    private func didRegister(_ isRegistered: Bool) {
        guard let triggers = Self.syncTriggers else { return }
        Task { await triggers.registered(isRegistered) }
    }

    /// The only notifications are those of iCloud, and they only hint that something changed.
    func application(
        _ application: UIApplication, didReceiveRemoteNotification userInfo: [AnyHashable: Any]
    ) async -> UIBackgroundFetchResult {
        guard let triggers = Self.syncTriggers else { return .noData }
        return await triggers.notificationArrived() ? .newData : .failed
    }
}
