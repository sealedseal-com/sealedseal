import AVFoundation
import SwiftUI

/// The picture with the controls below it. In full screen they hide on the Mac when the pointer rests; on iPhone and iPad
/// they are `FullScreenControlsView` over the picture, which then has the whole display.
struct VideoView<Info: View>: View {
    let model: VideoPlayerModel
    @Binding var isFullScreen: Bool
    @ViewBuilder let info: Info
    #if os(macOS)
    @State private var window: NSWindow?
    #endif
    @Environment(\.isTouch) private var isTouch
    @Environment(\.isNarrow) private var isNarrow
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.accessibilityVoiceOverEnabled) private var hasVoiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var hasSwitchControl
    @State private var pointerRests = false
    @State private var pointerMoves = 0

    private var showsControls: Bool { !isFullScreen || !pointerRests || !model.isPlaying }
    /// iPhone in landscape.
    private var isLow: Bool { heightClass == .compact }

    var body: some View {
        VStack(spacing: 0) {
            picture
                // In full screen it would otherwise be hidden with the controls.
                .onChange(of: model.isDamaged) {
                    pointerRests = false
                    pointerMoves += 1
                }
                .onChange(of: model.isStuck) {
                    pointerRests = false
                    pointerMoves += 1
                }
                .overlay { if !model.isReady, !model.isStuck { ProgressView() } }
                .contentShape(Rectangle())
                .onTapGesture { tapPicture() }
            if !isTouch {
                // Hidden, not removed, so that the keyboard shortcuts keep working.
                controls
                    .opacity(showsControls ? 1 : 0)
                    .frame(height: showsControls ? nil : 0, alignment: .top)
                    .clipped()
            } else if !isFullScreen {
                touchControls
            }
        }
        .overlay {
            if isTouch, isFullScreen { FullScreenControlsView(model: model, onLeave: toggleFullScreen) }
        }
        .onChange(of: hasVoiceOver || hasSwitchControl, initial: true) { model.controls.isAlwaysShown = $1 }
        .onContinuousHover { _ in
            pointerRests = false
            pointerMoves += 1
        }
        .task(id: pointerMoves) {
            try? await Task.sleep(for: .seconds(3))
            if !Task.isCancelled { pointerRests = true }
        }
        #if os(macOS)
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) {
            if $0.object as? NSWindow === window { isFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) {
            if $0.object as? NSWindow === window { isFullScreen = false }
        }
        #else
        .statusBarHidden(isFullScreen)
        .persistentSystemOverlays(isFullScreen ? .hidden : .automatic)
        #endif
    }

    @ViewBuilder private var picture: some View {
        #if os(macOS)
        PlayerLayerView(player: model.player, window: $window)
        #else
        PlayerLayerView(player: model.player).ignoresSafeArea(edges: isFullScreen ? .all : [])
        #endif
    }

    private func tapPicture() {
        if isTouch, isFullScreen { model.controls.toggle() } else { model.togglePlayback() }
    }

    private func toggleFullScreen() {
        guard !isTouch else { return isFullScreen.toggle() }
        #if os(macOS)
        window?.toggleFullScreen(nil)
        #endif
    }

    /// Only as high as the buttons, so that the picture gets the rest.
    private var touchControls: some View {
        VStack(spacing: 0) {
            if model.isDamaged { VideoWarning.damaged.padding(.vertical, 4) }
            if model.isStuck { VideoWarning.stuck(model).padding(.vertical, 4) }
            if isLow || !isNarrow {
                HStack(spacing: 4) {
                    transport
                    VideoPosition(model: model).padding(.horizontal, 8)
                    if !isLow { info.padding(.horizontal, 8) }
                    screenButtons
                }
            } else {
                VideoPosition(model: model).padding(.horizontal, 8)
                HStack(spacing: 4) {
                    transport
                    Spacer(minLength: 0)
                    screenButtons
                }
            }
        }
        .tint(Theme.Colors.accent)
        .disabled(!model.isReady && !model.isStuck)
        .padding(.horizontal, isNarrow || isLow ? 8 : 20)
        .padding(.vertical, 4)
    }

    @ViewBuilder private var transport: some View {
        backButton
        IconButton(
            icon: model.isPlaying ? "pause.fill" : "play.fill",
            title: model.isPlaying ? .viewers("Pause") : .viewers("Play")
        ) { model.togglePlayback() }
        .keyboardShortcut(.space, modifiers: [])
        forwardButton
    }

    @ViewBuilder private var screenButtons: some View {
        // The only way to turn the sound on again outside full screen.
        if model.isMuted { MuteButton(model: model) }
        fullScreenButton
    }

    private var backButton: some View {
        IconButton(icon: "gobackward.10", title: .viewers("Back 10 Seconds")) {
            model.skip(by: -VideoPlayerModel.skipSeconds)
        }
        .keyboardShortcut(.leftArrow, modifiers: [])
    }

    private var forwardButton: some View {
        IconButton(icon: "goforward.10", title: .viewers("Forward 10 Seconds")) {
            model.skip(by: VideoPlayerModel.skipSeconds)
        }
        .keyboardShortcut(.rightArrow, modifiers: [])
    }

    private var fullScreenButton: some View {
        IconButton(
            icon: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
            title: .viewers("Full Screen")
        ) { toggleFullScreen() }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            if model.isDamaged { VideoWarning.damaged }
            if model.isStuck { VideoWarning.stuck(model) }
            VideoPosition(model: model)
            HStack(spacing: 12) {
                backButton
                playButton
                forwardButton
                volume
                Spacer(minLength: 0)
                info
                fullScreenButton
            }
        }
        .tint(Theme.Colors.accent)
        .disabled(!model.isReady && !model.isStuck)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var volume: some View {
        Image(systemName: "speaker.wave.2").foregroundStyle(Theme.Colors.textSecondary).accessibilityHidden(true)
        Slider(value: Binding(get: { model.volume }, set: { model.volume = $0 }), in: 0...1) {
            Text(.viewers("Volume"))
        }
        .labelsHidden()
        .controlSize(.mini)
        .frame(width: 90)
    }

    private var playButton: some View {
        Button {
            model.togglePlayback()
        } label: {
            Image(systemName: model.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: 18))
                .foregroundStyle(Theme.Colors.player)
                .frame(width: 52, height: 52)
                .background(Theme.Colors.textPrimary, in: Circle())
        }
        .buttonStyle(.plain)
        .keyboardShortcut(.space, modifiers: [])
        .accessibilityLabel(Text(model.isPlaying ? .viewers("Pause") : .viewers("Play")))
    }
}

/// The slider between the time and the length of the video.
struct VideoPosition: View {
    let model: VideoPlayerModel
    var lengthColor = Theme.Colors.textSecondary
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        HStack(spacing: 12) {
            timeText(model.time)
            Slider(
                value: Binding(get: { model.time }, set: { model.seek(to: $0) }), in: 0...max(model.duration, 0.1)
            ) {
                Text(.viewers("Position"))
            } onEditingChanged: {
                model.controls.isDragging = $0
            }
            .labelsHidden()
            .controlSize(.small)
            .frame(minWidth: isTouch ? 100 : nil, minHeight: isTouch ? Theme.Metrics.controlHeight : nil)
            timeText(model.duration).foregroundStyle(lengthColor)
        }
    }

    private func timeText(_ seconds: Double) -> some View {
        let pattern: Duration.TimeFormatStyle.Pattern = model.duration >= 3600 ? .hourMinuteSecond : .minuteSecond
        return Text(Duration.seconds(seconds.rounded(.down)), format: .time(pattern: pattern))
            .monospacedDigit()
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .fixedSize()
            .frame(minWidth: 44)
    }
}

@MainActor enum VideoWarning {
    static var damaged: some View {
        box(.viewers("A part of the file is damaged. The player skips it."))
    }

    static func stuck(_ model: VideoPlayerModel) -> some View {
        VStack(spacing: 12) {
            box(.viewers("The video cannot be played right now. Check the sound output and try again."))
            Button(.common("Try Again")) { model.togglePlayback() }.buttonStyle(.themeSecondary)
        }
    }

    private static func box(_ text: LocalizedStringResource) -> some View {
        WarningBox(text: text).font(Theme.Fonts.body).foregroundStyle(Theme.Colors.textPrimary)
    }
}

#if os(macOS)
/// Only the picture. `AVPlayerView` would add its own menu, picture in picture and the Now Playing information.
private struct PlayerLayerView: NSViewRepresentable {
    final class LayerView: NSView {
        let playerLayer = AVPlayerLayer()
        var onWindowChange: ((NSWindow?) -> Void)?

        override func makeBackingLayer() -> CALayer { playerLayer }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            // Not during the update of the views that is running now.
            DispatchQueue.main.async { [weak self] in self?.onWindowChange?(self?.window) }
        }
    }

    let player: AVPlayer
    @Binding var window: NSWindow?

    func makeNSView(context: Context) -> LayerView {
        let view = LayerView()
        view.wantsLayer = true
        view.playerLayer.player = player
        view.onWindowChange = { window = $0 }
        return view
    }

    func updateNSView(_ view: LayerView, context: Context) {}

    static func dismantleNSView(_ view: LayerView, coordinator: ()) {
        view.playerLayer.player = nil
        view.onWindowChange = nil
    }
}
#else
/// Only the picture. `AVPlayerViewController` would add AirPlay, picture in picture and the Now Playing information.
private struct PlayerLayerView: UIViewRepresentable {
    final class LayerView: UIView {
        override static var layerClass: AnyClass { AVPlayerLayer.self }
        var playerLayer: AVPlayerLayer? { layer as? AVPlayerLayer }
    }

    let player: AVPlayer

    func makeUIView(context: Context) -> LayerView {
        let view = LayerView()
        view.playerLayer?.player = player
        return view
    }

    func updateUIView(_ view: LayerView, context: Context) {}

    static func dismantleUIView(_ view: LayerView, coordinator: ()) {
        view.playerLayer?.player = nil
    }
}
#endif
