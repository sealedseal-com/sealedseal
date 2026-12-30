#if os(iOS)
import AVFAudio
import UIKit

/// The capture of the window and the audio route of iPhone and iPad. Create it before the first window appears.
@MainActor
public final class PhoneSharingSource: SharingSource {
    /// Collected from notifications, because `UIApplication.shared` does not exist yet when the app is created.
    private let scenes = NSHashTable<UIWindowScene>.weakObjects()

    public init() {}

    public func screen() -> SharingVerdict {
        SharingVerdict(
            captures: scenes.allObjects.map { scene -> Bool? in
                switch scene.traitCollection.sceneCaptureState {
                case .active: true
                case .inactive: false
                case .unspecified: nil
                @unknown default: nil
                }
            })
    }

    /// Only reads the route; the audio session is not activated.
    public func audio() -> SharingVerdict {
        SharingVerdict(
            outputs: AVAudioSession.sharedInstance().currentRoute.outputs.map {
                AudioOutput(kind: AudioOutput.Kind(port: $0.portType), name: $0.portName)
            })
    }

    /// The observers stay until the app ends.
    public func observe(_ onChange: @escaping @MainActor @Sendable () -> Void) {
        let center = NotificationCenter.default
        onNotification(UIScene.willConnectNotification) { [weak self] scene in
            self?.scenes.add(scene)
            scene.registerForTraitChanges([UITraitSceneCaptureState.self]) { (_: UIWindowScene, _) in onChange() }
            onChange()
        }
        onNotification(UIScene.didDisconnectNotification) { [weak self] scene in
            self?.scenes.remove(scene)
            onChange()
        }
        // The change of the route is posted on another thread; the queue moves it to the main one.
        for name in [
            UIScene.willEnterForegroundNotification, UIScene.didActivateNotification,
            AVAudioSession.routeChangeNotification, AVAudioSession.mediaServicesWereResetNotification,
        ] {
            _ = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onChange() }
            }
        }
    }

    private func onNotification(
        _ name: Notification.Name, perform action: @escaping @MainActor @Sendable (UIWindowScene) -> Void
    ) {
        _ = NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { notification in
            // The notification comes on the main thread and is used only here.
            nonisolated(unsafe) let object = notification.object
            MainActor.assumeIsolated {
                if let scene = object as? UIWindowScene { action(scene) }
            }
        }
    }
}

extension AudioOutput.Kind {
    fileprivate init(port: AVAudioSession.Port) {
        switch port {
        case .airPlay: self = .airPlay
        case .builtInSpeaker, .builtInReceiver: self = .builtIn
        case .headphones: self = .wiredHeadphones
        case .bluetoothA2DP, .bluetoothLE, .bluetoothHFP: self = .bluetooth
        default: self = .other
        }
    }
}
#endif
