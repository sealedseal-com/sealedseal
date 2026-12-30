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
    private let windows: () -> [NSWindow]
    private var isStarted = false
    private var videoObserver: Task<Void, Never>?
    /// Windows above the cover are made transparent. The value is the transparency to return to.
    private var hiddenWindows: [NSWindow: CGFloat] = [:]
    /// Run while the app is covered, because a window can also be presented in the background.
    private var hidingObservers: [CFRunLoopObserver] = []

    public convenience init(model: AppModel, autoLock: AutoLock) {
        self.init(
            model: model, autoLock: autoLock, workspaceCenter: NSWorkspace.shared.notificationCenter,
            distributedCenter: DistributedNotificationCenter.default(), appCenter: .default)
    }

    init(
        model: AppModel, autoLock: AutoLock, workspaceCenter: NotificationCenter,
        distributedCenter: NotificationCenter, appCenter: NotificationCenter,
        windows: @escaping () -> [NSWindow] = { NSApp?.windows ?? [] }
    ) {
        self.model = model
        self.autoLock = autoLock
        self.workspaceCenter = workspaceCenter
        self.distributedCenter = distributedCenter
        self.appCenter = appCenter
        self.windows = windows
    }

    deinit { videoObserver?.cancel() }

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
        videoObserver = Task { [model, autoLock] in
            for await isRunning in Observations({ model.viewer?.isVideoRunning ?? false }) {
                autoLock.videoChanged(isRunning: isRunning)
            }
        }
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

    @objc private func uncover() {
        for observer in hidingObservers { CFRunLoopObserverInvalidate(observer) }
        hidingObservers = []
        for (window, alpha) in hiddenWindows { window.alphaValue = alpha }
        hiddenWindows = [:]
        model.isCovered = false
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
