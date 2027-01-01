import Observation
import SwiftUI

/// When the controls over a full-screen video or photo are shown, and on the Mac the pointer with them. Full screen
/// starts without them.
@MainActor @Observable
final class FullScreenControls {
    static let delay = Duration.seconds(3)

    private var isOpen = false { didSet { updatePointer() } }
    /// For VoiceOver, which could not bring hidden controls back.
    var isAlwaysShown = false {
        didSet {
            restart()
            updatePointer()
        }
    }
    /// Paused, they stay. Always `true` for a photo.
    var isPlaying = false { didSet { if isPlaying != oldValue { restart() } } }
    /// While somebody holds a slider.
    var isDragging = false { didSet { restart() } }

    /// Every change starts without the controls. Outside full screen the pointer never hides.
    @ObservationIgnored var isFullScreen = false {
        didSet {
            hide()
            updatePointer()
        }
    }
    @ObservationIgnored private(set) var isPointerHidden = false
    /// On the display; `nil` when the pointer is not over the content.
    @ObservationIgnored private var pointer: CGPoint?
    @ObservationIgnored var hidePointer: @MainActor (Bool) -> Void = FullScreenControls.hideSystemPointer

    @ObservationIgnored private var countdown: Task<Void, Never>?
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    init(sleep: (@Sendable (Duration) async throws -> Void)? = nil) {
        self.sleep = sleep ?? { try await Task.sleep(for: $0) }
    }

    var isShown: Bool { isOpen || isAlwaysShown }

    func toggle() {
        isOpen.toggle()
        restart()
    }

    func show() {
        isOpen = true
        restart()
    }

    func hide() {
        isOpen = false
        isDragging = false
    }

    /// The content can move under a resting pointer, which must not bring the controls back.
    func pointerMoved(to place: CGPoint?) {
        guard place != pointer else { return }
        pointer = place
        if isFullScreen, place != nil { show() } else { updatePointer() }
    }

    private func updatePointer() {
        let hides = isFullScreen && pointer != nil && !isShown
        guard hides != isPointerHidden else { return }
        isPointerHidden = hides
        hidePointer(hides)
    }

    /// The system itself shows the pointer again when it moves.
    private static func hideSystemPointer(_ hides: Bool) {
        #if os(macOS)
        NSCursor.setHiddenUntilMouseMoves(hides)
        #endif
    }

    /// The controls stay for another while. Called after every use of them.
    func restart() {
        countdown?.cancel()
        countdown = nil
        guard isOpen, isPlaying, !isDragging, !isAlwaysShown else { return }
        countdown = Task { [weak self, sleep] in
            try? await sleep(Self.delay)
            if !Task.isCancelled { self?.isOpen = false }
        }
    }
}

/// Lies over the picture of a video. Only the buttons and sliders take touches; the rest belongs to the picture.
struct FullScreenControlsView: View {
    let model: VideoPlayerModel
    let onLeave: () -> Void
    var thumbnail = ThumbnailAction()
    /// `nil` when the video lies in no folder.
    var folderPicture: ThumbnailAction?
    @Environment(\.isTouch) private var isTouch

    private var controls: FullScreenControls { model.controls }

    var body: some View {
        ZStack {
            // Over the middle of the picture, not of the safe area.
            center.frame(maxWidth: .infinity, maxHeight: .infinity).ignoresSafeArea()
            VStack(spacing: 8) {
                HStack(spacing: 12) {
                    LeaveFullScreenButton(action: onLeave)
                    ThumbnailButton(action: thumbnail) { controls.restart() }
                    if let folderPicture {
                        ThumbnailButton(action: folderPicture, isForFolder: true) { controls.restart() }
                    }
                    Spacer(minLength: 0)
                    // The system shows its own volume only while this one is not there.
                    if controls.isShown { volume }
                }
                .modifier(hiding)
                Spacer(minLength: 0)
                if model.isDamaged { warning(VideoWarning.damaged) }
                VideoPosition(model: model, lengthColor: .white).disabled(!model.isReady).modifier(hiding)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
        }
        .foregroundStyle(.white)
        .tint(Theme.Colors.accent)
        .dynamicTypeSize(...DynamicTypeSize.accessibility1)
        .background { shade.ignoresSafeArea().allowsHitTesting(false).modifier(hiding) }
        .accessibilityAction(.escape, onLeave)
    }

    private var hiding: HidingWithControls { HidingWithControls(controls: controls) }

    /// On the Mac it stays without the controls.
    @ViewBuilder private func warning(_ warning: some View) -> some View {
        if isTouch { warning.modifier(hiding) } else { warning }
    }

    /// Light over the picture, darker behind the texts.
    private var shade: some View {
        ZStack {
            Color.black.opacity(0.35)
            LinearGradient(
                stops: [
                    .init(color: .black.opacity(0.6), location: 0), .init(color: .clear, location: 0.3),
                    .init(color: .clear, location: 0.65), .init(color: .black.opacity(0.7), location: 1),
                ], startPoint: .top, endPoint: .bottom)
        }
    }

    @ViewBuilder private var center: some View {
        if model.isStuck {
            warning(VideoWarning.stuck(model).keyboardShortcut(isTouch ? nil : .init(.space, modifiers: [])))
                .frame(maxWidth: 440).padding(.horizontal, 24)
        } else if model.isReady {
            HStack(spacing: 28) {
                button("gobackward.10", .viewers("Back 10 Seconds"), size: 24, diameter: 56) {
                    model.skip(by: -VideoPlayerModel.skipSeconds)
                }
                .keyboardShortcut(.leftArrow, modifiers: [])
                button(
                    model.isPlaying ? "pause.fill" : "play.fill",
                    model.isPlaying ? .viewers("Pause") : .viewers("Play"), size: 32, diameter: 76
                ) { model.togglePlayback() }
                .keyboardShortcut(.space, modifiers: [])
                button("goforward.10", .viewers("Forward 10 Seconds"), size: 24, diameter: 56) {
                    model.skip(by: VideoPlayerModel.skipSeconds)
                }
                .keyboardShortcut(.rightArrow, modifiers: [])
            }
            .modifier(hiding)
        }
    }

    private func button(
        _ icon: String, _ title: LocalizedStringResource, size: CGFloat, diameter: CGFloat,
        action: @escaping () -> Void
    ) -> some View {
        Button {
            action()
            controls.restart()
        } label: {
            Image(systemName: icon)
                .font(.system(size: size))
                .frame(width: diameter, height: diameter)
                .background(.black.opacity(0.4), in: Circle())
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
    }

    @ViewBuilder private var volume: some View {
        if isTouch { touchVolume } else { VideoVolume(model: model, width: 120, iconColor: .white) }
    }

    private var touchVolume: some View {
        HStack(spacing: 4) {
            MuteButton(model: model)
            #if os(iOS)
            SystemVolumeSlider { isTouched in
                controls.isDragging = isTouched
                if isTouched { model.isMuted = false }
            }
            .frame(maxWidth: 160)
            .frame(height: Theme.Metrics.controlHeight)
            #else
            // Only in tests, which must not touch the volume of the Mac.
            Slider(value: .constant(0.5)) { Text(.viewers("Volume")) }.labelsHidden().frame(maxWidth: 160)
            #endif
        }
    }
}

/// Turns off only the sound of the video; an app cannot change the volume of the system by itself.
struct MuteButton: View {
    let model: VideoPlayerModel

    var body: some View {
        IconButton(
            icon: model.isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill",
            title: model.isMuted ? .viewers("Unmute") : .viewers("Mute")
        ) {
            model.isMuted.toggle()
            model.controls.restart()
        }
    }
}

#if os(iOS)
import MediaPlayer

/// The volume of the system, the same one as the buttons of the device change.
private struct SystemVolumeSlider: UIViewRepresentable {
    final class VolumeView: MPVolumeView {
        /// As high as the view, so that it is easy to touch.
        override func volumeSliderRect(forBounds bounds: CGRect) -> CGRect { bounds }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var onTouch: (Bool) -> Void = { _ in }

        @objc func touch(_ recognizer: UIGestureRecognizer) {
            switch recognizer.state {
            case .began: onTouch(true)
            case .ended, .cancelled, .failed: onTouch(false)
            default: break
            }
        }

        func gestureRecognizer(
            _ recognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith other: UIGestureRecognizer
        ) -> Bool { true }
    }

    /// `true` when a finger touches the slider, `false` when it leaves.
    let onTouch: (Bool) -> Void

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> VolumeView {
        let view = VolumeView()
        // Sound must not go to another device. The property is deprecated, but the button is still there without this.
        view.setValue(false, forKey: "showsRouteButton")
        view.accessibilityLabel = String(localized: .viewers("Volume"))
        // Only watches; the slider gets every touch.
        let watcher = UILongPressGestureRecognizer(
            target: context.coordinator, action: #selector(Coordinator.touch))
        watcher.minimumPressDuration = 0
        watcher.cancelsTouchesInView = false
        watcher.delaysTouchesEnded = false
        watcher.delegate = context.coordinator
        view.addGestureRecognizer(watcher)
        return view
    }

    func updateUIView(_ view: VolumeView, context: Context) { context.coordinator.onTouch = onTouch }
}
#endif
