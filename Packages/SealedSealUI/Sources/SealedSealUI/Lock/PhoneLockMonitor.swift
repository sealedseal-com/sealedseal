import SwiftUI

/// What the system says about the window of the app on iPhone and iPad.
public enum SceneState: Sendable {
    case active
    /// Visible but not in use: in the app switcher, under the Control Center or a phone call.
    case inactive
    case background
}

extension AppModel {
    /// Covers the content whenever the window is not active and locks as soon as it goes to the background.
    /// The returned task ends when the keys are wiped; `nil` when nothing is locked.
    @discardableResult
    public func sceneChanged(to state: SceneState) -> Task<Void, Never>? {
        isCovered = state != .active
        return state == .background ? beginLocking() : nil
    }
}

#if os(iOS)
/// Passes the changes of the window to the app and covers everything in it.
@MainActor
public final class PhoneLockMonitor: NSObject {
    private let model: AppModel
    private var isStarted = false
    /// Alerts and sheets lie above the cover in `RootView`, so there is one more window above them.
    private var cover: UIWindow?

    public init(model: AppModel) {
        self.model = model
    }

    public func start() {
        guard !isStarted else { return }
        isStarted = true
        for (name, selector) in [
            (UIScene.willDeactivateNotification, #selector(deactivate)),
            (UIScene.didEnterBackgroundNotification, #selector(enterBackground)),
            (UIScene.didActivateNotification, #selector(activate)),
        ] {
            NotificationCenter.default.addObserver(self, selector: selector, name: name, object: nil)
        }
    }

    @objc private func deactivate(_ notification: Notification) {
        model.sceneChanged(to: .inactive)
        showCover(in: notification.object as? UIWindowScene)
    }

    /// The system takes the picture for the app switcher after this returns.
    @objc private func enterBackground(_ notification: Notification) {
        showCover(in: notification.object as? UIWindowScene)
        guard let locking = model.sceneChanged(to: .background) else { return }
        // Without this the app could be suspended before the keys are wiped.
        let work = BackgroundWork()
        work.begin()
        Task {
            await locking.value
            work.end()
        }
    }

    @objc private func activate() {
        cover?.isHidden = true
        cover = nil
        model.sceneChanged(to: .active)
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
