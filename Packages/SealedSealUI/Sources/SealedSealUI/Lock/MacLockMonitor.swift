#if os(macOS)
import AppKit

/// Passes the events of the Mac to the app: locks when the screen locks, another user takes over or the Mac sleeps,
/// covers the windows while the app is not active and reports the activity of the user to `AutoLock`.
@MainActor
public final class MacLockMonitor: NSObject {
    /// Not documented by Apple, but there is no documented notification of a locked screen.
    static let screenIsLocked = Notification.Name("com.apple.screenIsLocked")
    /// The system waits for the handler of the sleep, up to 30 seconds.
    private static let longestDelayOfSleep = DispatchTimeInterval.seconds(5)

    private let model: AppModel
    private let autoLock: AutoLock
    private let workspaceCenter: NotificationCenter
    private let distributedCenter: NotificationCenter
    private let appCenter: NotificationCenter
    private var isStarted = false
    /// Sheets and popovers lie above the cover, so they are made transparent.
    private var hiddenWindows: [(window: NSWindow, alpha: CGFloat)] = []

    public convenience init(model: AppModel, autoLock: AutoLock) {
        self.init(
            model: model, autoLock: autoLock, workspaceCenter: NSWorkspace.shared.notificationCenter,
            distributedCenter: DistributedNotificationCenter.default(), appCenter: .default)
    }

    init(
        model: AppModel, autoLock: AutoLock, workspaceCenter: NotificationCenter,
        distributedCenter: NotificationCenter, appCenter: NotificationCenter
    ) {
        self.model = model
        self.autoLock = autoLock
        self.workspaceCenter = workspaceCenter
        self.distributedCenter = distributedCenter
        self.appCenter = appCenter
    }

    /// Call it when the window appears; the monitor then works until the app ends.
    public func start() {
        guard !isStarted else { return }
        isStarted = true
        observe()
        NSEvent.addLocalMonitorForEvents(matching: [
            .keyDown, .flagsChanged, .mouseMoved, .leftMouseDown, .leftMouseDragged, .rightMouseDown, .otherMouseDown,
            .scrollWheel, .magnify, .swipe, .rotate, .smartMagnify,
        ]) { [autoLock] event in
            autoLock.registerActivity()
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
            (appCenter, NSApplication.willResignActiveNotification, #selector(cover)),
            (appCenter, NSApplication.didBecomeActiveNotification, #selector(uncover)),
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

    @objc private func cover() {
        model.isCovered = true
        guard hiddenWindows.isEmpty, let windows = NSApp?.windows else { return }
        hiddenWindows = windows.filter { $0.sheetParent != nil || $0.parent != nil }.map { ($0, $0.alphaValue) }
        for (window, _) in hiddenWindows { window.alphaValue = 0 }
    }

    @objc private func uncover() {
        for (window, alpha) in hiddenWindows { window.alphaValue = alpha }
        hiddenWindows = []
        model.isCovered = false
    }
}
#endif
