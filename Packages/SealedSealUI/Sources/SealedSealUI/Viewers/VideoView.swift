import AVFoundation
import SwiftUI

/// The picture with the controls of the design. In full screen they hide when the pointer rests.
struct VideoView<Info: View>: View {
    let model: VideoPlayerModel
    @Binding var isFullScreen: Bool
    @ViewBuilder let info: Info
    #if os(macOS)
    @State private var window: NSWindow?
    #endif
    @Environment(\.isTouch) private var isTouch
    @Environment(\.isNarrow) private var isNarrow
    @Environment(\.accessibilityVoiceOverEnabled) private var hasVoiceOver
    @State private var pointerRests = false
    @State private var pointerMoves = 0

    private var showsControls: Bool {
        // VoiceOver could not bring hidden controls back.
        !isFullScreen || !pointerRests || !model.isPlaying || (isTouch && hasVoiceOver)
    }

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
            // Hidden, not removed, so that the keyboard shortcuts keep working.
            controls
                .opacity(showsControls ? 1 : 0)
                .frame(height: showsControls ? nil : 0, alignment: .top)
                .clipped()
        }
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

    /// In full screen a finger hides and shows the controls, because there is no pointer that could rest.
    private func tapPicture() {
        guard isTouch, isFullScreen else { return model.togglePlayback() }
        pointerRests.toggle()
        pointerMoves += 1
    }

    private func toggleFullScreen() {
        #if os(macOS)
        window?.toggleFullScreen(nil)
        #else
        isFullScreen.toggle()
        pointerRests = false
        pointerMoves += 1
        #endif
    }

    private var controls: some View {
        VStack(spacing: 12) {
            // Full screen has no header.
            if isFullScreen { MemoryLabel() }
            if model.isDamaged {
                WarningBox(text: .viewers("A part of the file is damaged. The player skips it."))
                    .font(Theme.Fonts.body)
                    .foregroundStyle(Theme.Colors.textPrimary)
            }
            if model.isStuck {
                WarningBox(
                    text: .viewers("The video cannot be played right now. Check the sound output and try again.")
                )
                .font(Theme.Fonts.body)
                .foregroundStyle(Theme.Colors.textPrimary)
                Button(.common("Try Again")) { model.togglePlayback() }.buttonStyle(.themeSecondary)
            }
            HStack(spacing: 12) {
                timeText(model.time)
                Slider(
                    value: Binding(get: { model.time }, set: { model.seek(to: $0) }), in: 0...max(model.duration, 0.1)
                ) { Text(.viewers("Position")) }
                .labelsHidden()
                .controlSize(.small)
                .frame(minWidth: isNarrow ? 100 : nil)
                timeText(model.duration).foregroundStyle(Theme.Colors.textSecondary)
            }
            HStack(spacing: 12) {
                IconButton(icon: "gobackward.10", title: .viewers("Back 10 Seconds")) {
                    model.skip(by: -VideoPlayerModel.skipSeconds)
                }
                .keyboardShortcut(.leftArrow, modifiers: [])
                playButton
                IconButton(icon: "goforward.10", title: .viewers("Forward 10 Seconds")) {
                    model.skip(by: VideoPlayerModel.skipSeconds)
                }
                .keyboardShortcut(.rightArrow, modifiers: [])
                // iPhone and iPad have buttons for the volume.
                if !isTouch { volume }
                Spacer(minLength: 0)
                if !isNarrow { info }
                IconButton(
                    icon: isFullScreen
                        ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    title: .viewers("Full Screen")
                ) { toggleFullScreen() }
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

    private func timeText(_ seconds: Double) -> some View {
        let pattern: Duration.TimeFormatStyle.Pattern = model.duration >= 3600 ? .hourMinuteSecond : .minuteSecond
        return Text(Duration.seconds(seconds.rounded(.down)), format: .time(pattern: pattern))
            .monospacedDigit()
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
            .frame(minWidth: 44)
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
