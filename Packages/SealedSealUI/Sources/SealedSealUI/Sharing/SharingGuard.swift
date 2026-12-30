import Observation

/// What the system says about sharing. Reading must be cheap and must not change anything, for example activate audio.
@MainActor
public protocol SharingSource: AnyObject {
    func screen() -> SharingVerdict
    func audio() -> SharingVerdict
    /// Calls `onChange` whenever the verdict may be different and when the app becomes active. Called once.
    func observe(_ onChange: @escaping @MainActor @Sendable () -> Void)
}

/// The one place that says whether the device is sharing.
@MainActor @Observable
final class SharingGuard {
    private(set) var screen = SharingVerdict.unclear
    private(set) var audio = SharingVerdict.unclear

    @ObservationIgnored private let source: any SharingSource
    @ObservationIgnored private var onStart: () -> Void = {}

    init(source: any SharingSource) {
        self.source = source
    }

    var isSharing: Bool { screen.isShared || audio.isShared }

    /// `onStart` is called every time sharing starts, also when it already runs now.
    func start(onStart: @escaping () -> Void) {
        self.onStart = onStart
        source.observe { [weak self] in self?.refresh() }
        refresh()
    }

    /// Reads the state now and returns whether the device is sharing.
    @discardableResult
    func refresh() -> Bool {
        let wasSharing = isSharing
        let (newScreen, newAudio) = (source.screen(), source.audio())
        if newScreen != screen { screen = newScreen }
        if newAudio != audio { audio = newAudio }
        if isSharing, !wasSharing { onStart() }
        return isSharing
    }
}
