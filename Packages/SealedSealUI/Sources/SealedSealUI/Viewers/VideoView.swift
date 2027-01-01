import AVFoundation
import SwiftUI

/// The picture with the controls below it. In full screen they are `FullScreenControlsView` over the picture, which then
/// has the whole display.
struct VideoView<Info: View>: View {
    let model: VideoPlayerModel
    let isFullScreen: Bool
    let toggleFullScreen: () -> Void
    var thumbnail = ThumbnailAction()
    /// `nil` when the video lies in no folder.
    var folderPicture: ThumbnailAction?
    @ViewBuilder let info: Info
    @Environment(\.isTouch) private var isTouch
    @Environment(\.isNarrow) private var isNarrow
    @Environment(\.verticalSizeClass) private var heightClass
    @Environment(\.accessibilityVoiceOverEnabled) private var hasVoiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var hasSwitchControl

    /// iPhone in landscape.
    private var isLow: Bool { heightClass == .compact }

    var body: some View {
        VStack(spacing: 0) {
            picture
                .overlay { if model.isLoading { LoadingMark(isLower: isFullScreen && model.controls.isShown) } }
                .contentShape(Rectangle())
                // Only there: a click on the Mac must not come from two places.
                .gesture(TapGesture().onEnded(tapPicture), isEnabled: isTouch)
                .overlay { clicks }
            if !isFullScreen {
                if isTouch { touchControls } else { controls }
            }
        }
        .overlay {
            if isFullScreen {
                FullScreenControlsView(
                    model: model, onLeave: toggleFullScreen, thumbnail: thumbnail, folderPicture: folderPicture)
            }
        }
        .onChange(of: hasVoiceOver || hasSwitchControl, initial: true) { model.controls.isAlwaysShown = $1 }
        // On the Mac they hide only during playback.
        .onChange(of: isFullScreen && !model.isPlaying, initial: true) {
            if $1, !isTouch { model.controls.show() }
        }
    }

    @ViewBuilder private var picture: some View {
        #if os(macOS)
        PlayerLayerView(player: model.player)
        #else
        PlayerLayerView(player: model.player).ignoresSafeArea(edges: isFullScreen ? .all : [])
        #endif
    }

    @ViewBuilder private var clicks: some View {
        #if os(macOS)
        if !isTouch { PictureClicks(model: model, onDoubleClick: toggleFullScreen) }
        #endif
    }

    private func tapPicture() {
        if isFullScreen { model.controls.toggle() } else { model.togglePlayback() }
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
                // All the buttons fit into the narrowest iPhone only without spaces.
                HStack(spacing: 0) {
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
        thumbnailButtons
        EnterFullScreenButton(action: toggleFullScreen)
    }

    @ViewBuilder private var thumbnailButtons: some View {
        ThumbnailButton(action: thumbnail)
        if let folderPicture { ThumbnailButton(action: folderPicture, isForFolder: true) }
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

    private var controls: some View {
        VStack(spacing: 12) {
            if model.isDamaged { VideoWarning.damaged }
            if model.isStuck { VideoWarning.stuck(model) }
            VideoPosition(model: model)
            HStack(spacing: 12) {
                backButton
                playButton
                forwardButton
                VideoVolume(model: model, width: 90)
                Spacer(minLength: 0)
                info
                thumbnailButtons
                EnterFullScreenButton(action: toggleFullScreen)
            }
        }
        .tint(Theme.Colors.accent)
        .disabled(!model.isReady && !model.isStuck)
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
}

/// On the Mac, where the video has its own volume.
struct VideoVolume: View {
    let model: VideoPlayerModel
    let width: CGFloat
    var iconColor = Theme.Colors.textSecondary

    var body: some View {
        Image(systemName: "speaker.wave.2").foregroundStyle(iconColor).accessibilityHidden(true)
        Slider(value: Binding(get: { model.volume }, set: { model.volume = $0 }), in: 0...1) {
            Text(.viewers("Volume"))
        } onEditingChanged: {
            model.controls.isDragging = $0
        }
        .labelsHidden()
        .controlSize(.mini)
        .frame(width: width)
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

/// Over the picture, whatever its colors are.
struct LoadingMark: View {
    /// Below the buttons in the middle.
    let isLower: Bool

    var body: some View {
        ProgressView()
            .environment(\.colorScheme, .dark)
            .padding(12)
            .background(.black.opacity(0.6), in: Circle())
            .offset(y: isLower ? 76 : 0)
            .allowsHitTesting(false)
            .accessibilityLabel(Text(.viewers("Loading the video")))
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
/// A click waits for a possible second one, so that a double click never starts or stops the video.
struct PictureClicks: NSViewRepresentable {
    final class ClickView: NSView {
        var model: VideoPlayerModel?
        var onDoubleClick: () -> Void = {}

        override func mouseDown(with event: NSEvent) {
            if event.clickCount > 1 { model?.cancelClick() }
        }

        override func mouseUp(with event: NSEvent) {
            guard bounds.contains(convert(event.locationInWindow, from: nil)) else { return }
            if event.clickCount == 2 { return onDoubleClick() }
            if event.clickCount == 1 { model?.click(waiting: .seconds(NSEvent.doubleClickInterval)) }
        }
    }

    let model: VideoPlayerModel
    let onDoubleClick: () -> Void

    func makeNSView(context: Context) -> ClickView { ClickView() }

    func updateNSView(_ view: ClickView, context: Context) {
        (view.model, view.onDoubleClick) = (model, onDoubleClick)
    }
}

/// Only the picture. `AVPlayerView` would add its own menu, picture in picture and the Now Playing information.
private struct PlayerLayerView: NSViewRepresentable {
    final class LayerView: NSView {
        let playerLayer = AVPlayerLayer()

        override func makeBackingLayer() -> CALayer { playerLayer }
    }

    let player: AVPlayer

    func makeNSView(context: Context) -> LayerView {
        let view = LayerView()
        view.wantsLayer = true
        view.playerLayer.player = player
        return view
    }

    func updateNSView(_ view: LayerView, context: Context) {}

    static func dismantleNSView(_ view: LayerView, coordinator: ()) {
        view.playerLayer.player = nil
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
