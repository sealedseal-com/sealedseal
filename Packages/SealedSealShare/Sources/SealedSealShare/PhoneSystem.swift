import Foundation

/// Whether the screen or the audio leaves the device, as far as the system tells. No answer blocks nothing, as in the app.
@MainActor
public protocol CaptureSource: AnyObject {
    var isCaptured: Bool { get }
    func observe(_ onChange: @escaping @MainActor @Sendable () -> Void)
}

/// Tells the system that the extension works, and learns that it is going to be suspended.
public protocol ExpiringActivity: Sendable {
    /// `onExpiration` runs on any thread. The system goes on only after `end`, so the work should end soon after it.
    func begin(onExpiration: @escaping @Sendable () -> Void)
    func end()
}

#if os(iOS)
import AVFAudio
import Synchronization
import UIKit

/// The capture of the window with the sheet, and AirPlay. `PhoneSharingSource` of the app follows the same rules.
public final class PhoneCapture: CaptureSource {
    private weak var controller: UIViewController?

    public init(_ controller: UIViewController) { self.controller = controller }

    public var isCaptured: Bool {
        controller?.traitCollection.sceneCaptureState == .active
            || AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
    }

    public func observe(_ onChange: @escaping @MainActor @Sendable () -> Void) {
        controller?.registerForTraitChanges([UITraitSceneCaptureState.self]) { (_: UIViewController, _) in onChange() }
        // The change of the route is posted on another thread; the queue moves it to the main one.
        _ = NotificationCenter.default.addObserver(
            forName: AVAudioSession.routeChangeNotification, object: nil, queue: .main
        ) { _ in MainActor.assumeIsolated { onChange() } }
    }
}

public final class SystemActivity: ExpiringActivity {
    private let running = Mutex<DispatchGroup?>(nil)

    public init() {}

    public func begin(onExpiration: @escaping @Sendable () -> Void) {
        let group = DispatchGroup()
        group.enter()
        running.withLock { $0 = group }
        // The first call lasts as long as the work; the second one, before the suspension, comes on another thread.
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Saving to the vault") { isExpired in
            if isExpired { onExpiration() }
            group.wait()
        }
    }

    public func end() {
        running.withLock { group in
            group?.leave()
            group = nil
        }
    }
}
#endif
