import SwiftUI

/// Hides a part of the controls over a full-screen picture. Hidden, not removed, so that the keyboard shortcuts keep
/// working and the picture does not move.
struct HidingWithControls: ViewModifier {
    let controls: FullScreenControls
    @Environment(\.isTouch) private var isTouch
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    func body(content: Content) -> some View {
        content
            .opacity(controls.isShown ? 1 : 0)
            .allowsHitTesting(controls.isShown)
            .accessibilityHidden(!controls.isShown)
            .animation(reduceMotion && !isTouch ? nil : .easeOut(duration: 0.2), value: controls.isShown)
    }
}

/// Outside full screen. The key is in `ViewerKeys`.
struct EnterFullScreenButton: View {
    let action: () -> Void

    var body: some View {
        IconButton(icon: "arrow.up.left.and.arrow.down.right", title: .viewers("Full Screen"), action: action)
    }
}

/// In full screen. The keys of the Mac are in `ViewerKeys`.
struct LeaveFullScreenButton: View {
    let action: () -> Void
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        IconButton(icon: "arrow.down.right.and.arrow.up.left", title: .viewers("Leave Full Screen"), action: action)
            .keyboardShortcut(isTouch ? .cancelAction : nil)
    }
}

/// The keys of the Mac that work in full screen and outside it: Escape, F and the arrows for photos. They are apart from
/// the visible buttons, because a shortcut that comes to the window during the press of another one may not work.
struct ViewerKeys: View {
    let model: ViewerModel

    var body: some View {
        ZStack {
            key(.cancelAction) {
                ignoringRepeats { if model.isFullScreen { model.toggleFullScreen() } else { model.leave() } }
            }
            key(KeyboardShortcut("f", modifiers: [])) { ignoringRepeats(model.toggleFullScreen) }
                .disabled(!model.canToggleFullScreen)
            if model.entry.kind == .photo {
                key(KeyboardShortcut(.leftArrow, modifiers: [])) { page(by: -1) }.disabled(!model.canShowPhoto(by: -1))
                key(KeyboardShortcut(.rightArrow, modifiers: [])) { page(by: 1) }.disabled(!model.canShowPhoto(by: 1))
            }
        }
        .opacity(0)
        .allowsHitTesting(false)
        .accessibilityHidden(true)
    }

    private func key(_ shortcut: KeyboardShortcut, action: @escaping () -> Void) -> some View {
        Button(action: action) { Color.clear }.buttonStyle(.plain).keyboardShortcut(shortcut).focusable(false)
    }

    private func page(by offset: Int) {
        Task { await model.showPhoto(by: offset) }
    }

    /// A held F would switch there and back all the time, and a held Escape would also close the file.
    private func ignoringRepeats(_ action: () -> Void) {
        #if os(macOS)
        if let event = NSApp?.currentEvent, event.type == .keyDown, event.isARepeat { return }
        #endif
        action()
    }
}

/// Lies over a photo in full screen on the Mac.
struct PhotoFullScreenControls: View {
    let model: ViewerModel
    let onLeave: () -> Void
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityVoiceOverEnabled) private var hasVoiceOver
    @Environment(\.accessibilitySwitchControlEnabled) private var hasSwitchControl

    var body: some View {
        GeometryReader { area in
            HStack(spacing: 12) {
                if model.photoCount > 1 { PhotoPaging(model: model) }
                PhotoZoomButtons(
                    model: model, fit: model.photo.map { PhotoZoom.fit($0.size, in: area.size) } ?? 1,
                    displayScale: displayScale
                )
                .disabled(model.photo == nil)
                LeaveFullScreenButton(action: onLeave)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 8)
            .background(.black.opacity(0.7), in: Capsule())
            .foregroundStyle(.white)
            .modifier(HidingWithControls(controls: model.photoControls))
            .padding(.bottom, 24)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottom)
        }
        .onChange(of: hasVoiceOver || hasSwitchControl, initial: true) { model.photoControls.isAlwaysShown = $1 }
        // Every use keeps them for another while.
        .onChange(of: model.entry.id) { model.photoControls.restart() }
        .onChange(of: model.zoom) { model.photoControls.restart() }
    }
}
