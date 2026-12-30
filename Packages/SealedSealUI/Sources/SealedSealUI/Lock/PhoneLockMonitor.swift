#if os(iOS)
import SwiftUI

/// Passes the changes of the window and the lock of the device to `BackgroundLock`, covers everything in the window and
/// locks after inactivity.
@MainActor
public final class PhoneLockMonitor: NSObject {
    private let model: AppModel
    private let backgroundLock: BackgroundLock
    private let activityMonitor: PhoneActivityMonitor
    private var isStarted = false
    /// Alerts and sheets lie above the cover in `RootView`, so there is one more window above them.
    private var cover: UIWindow?

    public init(model: AppModel, backgroundLock: BackgroundLock) {
        self.model = model
        self.backgroundLock = backgroundLock
        activityMonitor = PhoneActivityMonitor { [weak model] in model?.registerActivity() }
        super.init()
        model.autoLock = AutoLock { [weak self] in self?.lockAfterInactivity() }
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        // Until the first window is active; the system would refuse a prompt for Face ID before that.
        model.isCovered = true
        activityMonitor.start()
        for (name, selector) in [
            (UIScene.willDeactivateNotification, #selector(deactivate)),
            (UIScene.didEnterBackgroundNotification, #selector(enterBackground)),
            (UIScene.willEnterForegroundNotification, #selector(enterForeground)),
            (UIScene.didActivateNotification, #selector(activate)),
            // Only a device with a passcode sends these, some seconds after it was locked. A suspended app may get them
            // when it runs again, so also the second one means that the device was locked meanwhile.
            (UIApplication.protectedDataWillBecomeUnavailableNotification, #selector(deviceDidLock)),
            (UIApplication.protectedDataDidBecomeAvailableNotification, #selector(deviceDidLock)),
        ] {
            NotificationCenter.default.addObserver(self, selector: selector, name: name, object: nil)
        }
    }

    @objc private func deactivate(_ notification: Notification) {
        backgroundLock.sceneChanged(to: .inactive)
        showCover(in: notification.object as? UIWindowScene)
    }

    /// The system takes the picture for the app switcher after this returns.
    @objc private func enterBackground(_ notification: Notification) {
        showCover(in: notification.object as? UIWindowScene)
        keepRunning(until: backgroundLock.sceneChanged(to: .background))
    }

    /// The first chance to lock after a suspension. The cover is still shown.
    @objc private func enterForeground(_ notification: Notification) {
        keepRunning(until: backgroundLock.sceneChanged(to: .inactive))
        closeSheetsOfLockedVault(in: notification.object as? UIWindowScene)
    }

    @objc private func activate(_ notification: Notification) {
        keepRunning(until: backgroundLock.sceneChanged(to: .active))
        closeSheetsOfLockedVault(in: notification.object as? UIWindowScene)
        cover?.isHidden = true
        cover = nil
    }

    @objc private func deviceDidLock() {
        keepRunning(until: backgroundLock.deviceDidLock())
    }

    private func lockAfterInactivity() {
        keepRunning(until: model.beginLocking())
        for scene in UIApplication.shared.connectedScenes { closeSheetsOfLockedVault(in: scene as? UIWindowScene) }
    }

    /// Without this the app could be suspended before the keys are wiped. With a delay the system lets the app wait
    /// only for a short time, usually long enough to find out that the device was locked.
    private func keepRunning(until locking: Task<Void, Never>?) {
        guard let locking else { return }
        let work = BackgroundWork()
        work.begin()
        Task {
            await locking.value
            work.end()
        }
    }

    /// SwiftUI would close them with an animation, during which the content could still be read.
    private func closeSheetsOfLockedVault(in scene: UIWindowScene?) {
        if case .unlocked = model.phase { return }
        for window in scene?.windows ?? [] where window.rootViewController?.presentedViewController != nil {
            window.rootViewController?.dismiss(animated: false)
        }
    }

    private func showCover(in scene: UIWindowScene?) {
        guard cover == nil, let scene else { return }
        // The keyboard can suggest words that were typed, and it lies above all windows.
        for window in scene.windows { window.endEditing(true) }
        let window = UIWindow(windowScene: scene)
        window.windowLevel = UIWindow.Level(rawValue: UIWindow.Level.alert.rawValue + 1)
        window.overrideUserInterfaceStyle = .dark
        window.backgroundColor = UIColor(Theme.Colors.background)
        window.rootViewController = UIHostingController(rootView: CoverView())
        window.isHidden = false
        cover = window
    }
}

/// Time the system gives the app after it went to the background.
@MainActor
private final class BackgroundWork {
    private var id = UIBackgroundTaskIdentifier.invalid

    func begin() {
        id = UIApplication.shared.beginBackgroundTask(withName: "Locking the vault") { [weak self] in
            MainActor.assumeIsolated { self?.end() }
        }
    }

    func end() {
        guard id != .invalid else { return }
        UIApplication.shared.endBackgroundTask(id)
        id = .invalid
    }
}
#endif
