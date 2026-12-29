import AVFAudio
import UIKit

/// iPhone and iPad: three ways to ask about screen capture (to compare them) and the audio route.
@MainActor
final class PhoneProbe: SystemProbe {
    /// The SwiftUI value exists only inside a view, which stores it here.
    var isSceneCaptured = false

    private var tokens: [any NSObjectProtocol] = []

    func read() -> [Reading] {
        [
            Reading(
                name: "Screen (SwiftUI isSceneCaptured)", value: isSceneCaptured ? "captured" : "not captured",
                verdict: isSceneCaptured ? .shared : .notShared),
            sceneCaptureState(),
            screenIsCaptured(),
            audioRoute(),
        ]
    }

    func observe(_ onEvent: @escaping @MainActor @Sendable (String) -> Void) {
        let names: [(Notification.Name, String)] = [
            (UIScreen.capturedDidChangeNotification, "capturedDidChange"),
            (AVAudioSession.routeChangeNotification, "routeChange"),
            (AVAudioSession.interruptionNotification, "interruption"),
            (UIApplication.willResignActiveNotification, "willResignActive"),
            (UIApplication.didBecomeActiveNotification, "didBecomeActive"),
        ]
        // The route change is posted on a secondary thread, the queue moves it to the main one.
        tokens = names.map { name, label in
            NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onEvent(label) }
            }
        }
    }

    private var windowScene: UIWindowScene? {
        UIApplication.shared.connectedScenes.lazy.compactMap { $0 as? UIWindowScene }.first
    }

    private func sceneCaptureState() -> Reading {
        let name = "Screen (UIKit sceneCaptureState)"
        switch windowScene?.traitCollection.sceneCaptureState {
        case .active: return Reading(name: name, value: "active", verdict: .shared)
        case .inactive: return Reading(name: name, value: "inactive", verdict: .notShared)
        case .unspecified: return Reading(name: name, value: "unspecified", verdict: .unclear)
        case nil: return Reading(name: name, value: "no scene", verdict: .unclear)
        @unknown default: return Reading(name: name, value: "unknown value", verdict: .unclear)
        }
    }

    private func screenIsCaptured() -> Reading {
        let name = "Screen (UIScreen.isCaptured)"
        guard let screen = windowScene?.screen else {
            return Reading(name: name, value: "no scene", verdict: .unclear)
        }
        return Reading(
            name: name, value: screen.isCaptured ? "captured" : "not captured",
            verdict: screen.isCaptured ? .shared : .notShared)
    }

    private func audioRoute() -> Reading {
        let outputs = AVAudioSession.sharedInstance().currentRoute.outputs
        let value = outputs.map { "\($0.portName) (\($0.portType.rawValue))" }.joined(separator: " + ")
        return Reading(
            name: "Audio route", value: outputs.isEmpty ? "no output" : value,
            verdict: Self.verdict(for: outputs.map(\.portType)))
    }

    /// The most cautious verdict of all outputs wins.
    private static func verdict(for ports: [AVAudioSession.Port]) -> Verdict {
        if ports.contains(where: isRemote) { return .shared }
        let local: Set<AVAudioSession.Port> = [
            .builtInSpeaker, .builtInReceiver, .headphones, .bluetoothA2DP, .bluetoothLE, .bluetoothHFP,
        ]
        return !ports.isEmpty && ports.allSatisfy(local.contains) ? .notShared : .unclear
    }

    private static func isRemote(_ port: AVAudioSession.Port) -> Bool {
        if #available(iOS 27.0, *), port == .mediaDeviceExtension { return true }
        return port == .airPlay
    }
}
