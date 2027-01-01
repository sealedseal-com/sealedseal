#if os(macOS)
import AppKit

/// Passes the events of the Mac to the app: locks when the screen locks, another user takes over or the Mac sleeps,
/// covers the windows while the app is in the background and tells that to `BackgroundLock`, and reports the activity of
/// the user to `AutoLock`.
///
/// The app is in the background when another app is active, when it is hidden and when none of its windows is open. Its
/// own sheets, panels, popovers and menus do not count as windows, but they do not make another app active either.
@MainActor
public final class MacLockMonitor: NSObject {
    /// Not documented by Apple, but there is no documented notification of a locked screen.
    static let screenIsLocked = Notification.Name("com.apple.screenIsLocked")
    /// The system waits for the handler of the sleep, up to 30 seconds.
    private static let longestDelayOfSleep = DispatchTimeInterval.seconds(5)

    private let model: AppModel
    private let autoLock: AutoLock
    private let backgroundLock: BackgroundLock
    private let workspaceCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private let appCenter: NotificationCenter
    private let windows: () -> [NSWindow]
    private var isStarted = false
    private var isActive = true
    private var isHidden = false
    private var isInBackground = false
    /// Windows that are being minimized or closed, which are still visible.
    private var leavingWindows: Set<ObjectIdentifier> = []
    /// Windows above the cover are made transparent. The value is the transparency to return to.
    private var hiddenWindows: [NSWindow: CGFloat] = [:]
    /// Run while the app is covered, because a window can also be presented in the background.
    private var hidingObservers: [CFRunLoopObserver] = []

    public convenience init(model: AppModel, autoLock: AutoLock, backgroundLock: BackgroundLock) {
        self.init(
            model: model, autoLock: autoLock, backgroundLock: backgroundLock,
            workspaceCenter: NSWorkspace.shared.notificationCenter,
            distributedCenter: DistributedNotificationCenter.default(), appCenter: .default)
    }

    init(
        model: AppModel, autoLock: AutoLock, backgroundLock: BackgroundLock,
        workspaceCenter: NotificationCenter, distributedCenter: NotificationCenter, appCenter: NotificationCenter,
        windows: @escaping () -> [NSWindow] = { NSApp?.windows ?? [] }
    ) {
        self.model = model
        self.autoLock = autoLock
        self.backgroundLock = backgroundLock
        self.workspaceCenter = workspaceCenter
        self.distributedCenter = distributedCenter
        self.appCenter = appCenter
        self.windows = windows
    }

    /// Call it when the window appears; the monitor then works until the app ends.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        observe()
        NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseDragged, .rightMouseDown, .otherMouseDown,
            .scrollWheel, .magnify, .swipe, .rotate, .smartMagnify,
        ]) { [model] event in
            model.registerActivity()
            return event
        }
        autoLock.registerActivity()
    }

    func observe() {
        if let center = distributedCenter as? DistributedNotificationCenter {
            // By default the notification would wait until the app is active again.
            center.addObserver(
                self, selector: #selector(lock), name: Self.screenIsLocked, object: nil,
                suspensionBehavior: .deliverImmediately)
        } else {
            distributedCenter.addObserver(self, selector: #selector(lock), name: Self.screenIsLocked, object: nil)
        }
        for (center, name, selector) in [
            (workspaceCenter, NSWorkspace.sessionDidResignActiveNotification, #selector(lock)),
            (workspaceCenter, NSWorkspace.willSleepNotification, #selector(lockBeforeSleep)),
            (appCenter, NSApplication.willResignActiveNotification, #selector(appWillResignActive)),
            (appCenter, NSApplication.didBecomeActiveNotification, #selector(appDidBecomeActive)),
            (appCenter, NSApplication.didHideNotification, #selector(appDidHide)),
            (appCenter, NSApplication.didUnhideNotification, #selector(appDidUnhide)),
            // Before the animation, so that it already shows the cover.
            (appCenter, NSWindow.willMiniaturizeNotification, #selector(windowWillLeave)),
            (appCenter, NSWindow.willCloseNotification, #selector(windowWillLeave)),
            (appCenter, NSWindow.didMiniaturizeNotification, #selector(windowDidLeave)),
            (appCenter, NSWindow.didDeminiaturizeNotification, #selector(windowDidAppear)),
            (appCenter, NSWindow.didBecomeKeyNotification, #selector(windowDidAppear)),
            (appCenter, NSWindow.didChangeOcclusionStateNotification, #selector(windowDidChange)),
        ] {
            center.addObserver(self, selector: selector, name: name, object: nil)
        }
    }

    @objc private func lock() {
        model.beginLocking()
    }

    /// Returns only when the keys are wiped, because the memory may be written to the disk during sleep.
    @objc private func lockBeforeSleep() {
        let locking = model.beginLocking()
        let isDone = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            await locking.value
            isDone.signal()
        }
        _ = isDone.wait(timeout: .now() + Self.longestDelayOfSleep)
    }

    // MARK: Background

    @objc private func appWillResignActive() {
        isActive = false
        update()
    }

    @objc private func appDidBecomeActive() {
        isActive = true
        update()
    }

    @objc private func appDidHide() {
        isHidden = true
        update()
    }

    @objc private func appDidUnhide() {
        isHidden = false
        update()
    }

    @objc private func windowWillLeave(_ notification: Notification) {
        guard let window = notification.object as? NSWindow, !Self.isAboveCover(window) else { return }
        leavingWindows.insert(ObjectIdentifier(window))
        update()
    }

    @objc private func windowDidLeave(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        leavingWindows.remove(ObjectIdentifier(window))
        update()
    }

    @objc private func windowDidAppear(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        leavingWindows.remove(ObjectIdentifier(window))
        // It is on its way to the screen, whatever it says itself.
        update(appearing: window)
    }

    /// Also a window that appears or goes away without any other notification.
    @objc private func windowDidChange(_ notification: Notification) {
        guard let window = notification.object as? NSWindow else { return }
        if !window.isVisible { leavingWindows.remove(ObjectIdentifier(window)) }
        update()
    }

    private func update(appearing: NSWindow? = nil) {
        let hasWindow = windows().contains { window in
            !Self.isAboveCover(window) && !leavingWindows.contains(ObjectIdentifier(window))
                && (window === appearing || (window.isVisible && !window.isMiniaturized))
        }
        let isInBackground = !isActive || isHidden || !hasWindow
        guard isInBackground != self.isInBackground else { return }
        self.isInBackground = isInBackground
        if isInBackground {
            cover()
            backgroundLock.sceneChanged(to: .background)
        } else {
            // First the lock, if the time is over, so that nothing of the vault appears.
            backgroundLock.sceneChanged(to: .active)
            showHiddenWindows()
        }
    }

    private func cover() {
        model.isCovered = true
        hideWindowsAboveCover()
        guard hidingObservers.isEmpty else { return }
        // Core Animation draws at the order 2 000 000 and SwiftUI may present a window during that, so look before
        // the drawing and after it.
        let hide: (CFRunLoopObserver?, CFRunLoopActivity) -> Void = { [weak self] _, _ in
            MainActor.assumeIsolated { self?.hideWindowsAboveCover() }
        }
        hidingObservers = [1_999_999, CFIndex.max].compactMap { order in
            CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true, order, hide)
        }
        for observer in hidingObservers { CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes) }
    }

    private func showHiddenWindows() {
        for observer in hidingObservers { CFRunLoopObserverInvalidate(observer) }
        hidingObservers = []
        for (window, alpha) in hiddenWindows { window.alphaValue = alpha }
        hiddenWindows = [:]
    }

    private func hideWindowsAboveCover() {
        // A hidden window is visible again when the system animates it; the last value is then the one to return to.
        for window in windows() where window.alphaValue != 0 && Self.isAboveCover(window) {
            hiddenWindows[window] = window.alphaValue
            window.alphaValue = 0
        }
    }

    /// Everything except the main windows, which cover their own content: sheets, alerts, panels, popovers, menus and
    /// tooltips.
    private static func isAboveCover(_ window: NSWindow) -> Bool {
        window.sheetParent != nil || window.parent != nil || window is NSPanel || !window.styleMask.contains(.titled)
    }
}
#endif
