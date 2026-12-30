#if os(macOS)
import AVFoundation
import SwiftUI

/// The picture with the controls of the design. In full screen they hide when the pointer rests.
struct VideoView<Info: View>: View {
    let model: VideoPlayerModel
    @Binding var isFullScreen: Bool
    @ViewBuilder let info: Info
    @State private var window: NSWindow?
    @State private var pointerRests = false
    @State private var pointerMoves = 0

    private var showsControls: Bool { !isFullScreen || !pointerRests || !model.isPlaying }

    var body: some View {
        VStack(spacing: 0) {
            PlayerLayerView(player: model.player, window: $window)
                .overlay { if !model.isReady { ProgressView() } }
                .overlay(alignment: .topLeading) { if showsControls { MemoryLabel().padding(16) } }
                .contentShape(Rectangle())
                .onTapGesture { model.togglePlayback() }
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
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) {
            if $0.object as? NSWindow === window { isFullScreen = true }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.willExitFullScreenNotification)) {
            if $0.object as? NSWindow === window { isFullScreen = false }
        }
    }

    private var controls: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                timeText(model.time)
                Slider(
                    value: Binding(get: { model.time }, set: { model.seek(to: $0) }), in: 0...max(model.duration, 0.1)
                ) { Text(.viewers("Position")) }
                .labelsHidden()
                .controlSize(.small)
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
                Image(systemName: "speaker.wave.2").foregroundStyle(Theme.Colors.textSecondary).accessibilityHidden(
                    true)
                Slider(value: Binding(get: { model.volume }, set: { model.volume = $0 }), in: 0...1) {
                    Text(.viewers("Volume"))
                }
                .labelsHidden()
                .controlSize(.mini)
                .frame(width: 90)
                Spacer(minLength: 0)
                info
                IconButton(
                    icon: isFullScreen
                        ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right",
                    title: .viewers("Full Screen")
                ) { window?.toggleFullScreen(nil) }
            }
        }
        .tint(Theme.Colors.accent)
        .disabled(!model.isReady)
        .padding(.horizontal, 20)
        .padding(.vertical, 12)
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
            .frame(minWidth: 44)
    }
}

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
#endif
