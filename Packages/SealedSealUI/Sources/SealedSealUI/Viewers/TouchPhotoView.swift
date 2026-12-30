import SealedSealCore
import SwiftUI

/// A photo on iPhone and iPad. It always has the whole display, so that hiding the header and the controls, which lie
/// over it, does not move it.
struct TouchPhotoView<Header: View>: View {
    let model: ViewerModel
    @ViewBuilder let header: Header
    @State private var window = CGSize(width: 1, height: 1)
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let isHidden = model.isFullScreen
        ZStack {
            GeometryReader { area in PhotoPager(model: model, window: area.size) }
                .onGeometryChange(for: CGSize.self) {
                    $0.size
                } action: {
                    window = $0
                }
                .ignoresSafeArea()
            VStack(spacing: 0) {
                VStack(spacing: 0) {
                    header
                    Theme.Colors.rowSeparator.frame(height: 1)
                }
                .background(Theme.Colors.player)
                Spacer(minLength: 0)
                if model.photo != nil || model.photoCount > 1 {
                    ControlBar(entry: model.entry) {
                        if let photo = model.photo {
                            PhotoZoomButtons(
                                model: model, fit: PhotoZoom.fit(photo.size, in: window), displayScale: displayScale)
                        }
                        if model.photoCount > 1 { PhotoPaging(model: model) }
                    }
                }
            }
            // Not removed, so that the keyboard shortcuts keep working.
            .opacity(isHidden ? 0 : 1)
            .allowsHitTesting(!isHidden)
            .accessibilityHidden(isHidden)
        }
    }
}

/// The open photo with its neighbours, which come from the sides under the finger.
private struct PhotoPager: View {
    private static let gap: CGFloat = 20

    let model: ViewerModel
    let window: CGSize
    @State private var offset: CGFloat = 0
    /// The neighbour that is next to the photo: -1 or 1.
    @State private var side: Int?
    @State private var isSettling = false
    @State private var isPinching = false
    /// Resets also when the system takes the touch away, for example for the app switcher.
    @GestureState private var isDragging = false
    @Environment(\.displayScale) private var displayScale
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var fit: CGFloat { model.photo.map { PhotoZoom.fit($0.size, in: window) } ?? 1 }
    private var swipe: PhotoSwipe {
        PhotoSwipe(
            width: window.width, hasPrevious: model.canShowPhoto(by: -1), hasNext: model.canShowPhoto(by: 1),
            isCloseUp: model.photo != nil && model.zoom.isCloseUp(fit: fit))
    }

    var body: some View {
        ZStack {
            current.frame(width: window.width, height: window.height).offset(x: offset)
            if let side, let entry = model.photo(by: side) {
                neighbor(model.prepared[entry.id])
                    .frame(width: window.width, height: window.height)
                    .offset(x: offset + CGFloat(side) * (window.width + Self.gap))
                    .transition(.identity)
                    .accessibilityHidden(true)
            }
        }
        .contentShape(Rectangle())
        .simultaneousGesture(drag, isEnabled: !swipe.isCloseUp && !isSettling)
        .gesture(
            TapGesture(count: 2).onEnded { model.zoom.toggleCloseUp(fit: fit, displayScale: displayScale) }
                .exclusively(
                    before: TapGesture().onEnded {
                        withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.2)) { model.isFullScreen.toggle() }
                    })
        )
        .onChange(of: isDragging) { if !isDragging { returnToPlace() } }
        .onChange(of: isPinching) { if isPinching { returnToPlace() } }
        .onChange(of: model.entry.id) { isPinching = false }
    }

    @ViewBuilder private var current: some View {
        switch model.content {
        case .photo(let photo):
            PhotoCanvas(model: model, photo: photo, window: window) { isPinching = $0 }
                .scrollDisabled(!swipe.isCloseUp)
                // Another photo starts in its middle again.
                .id(model.entry.id)
        case .failed(let problem): ProblemMessage(problem: problem).modifier(PhotoActions(model: model))
        case .closed: Color.clear
        default: ProgressView().modifier(PhotoActions(model: model))
        }
    }

    @ViewBuilder private func neighbor(_ photo: DecodedPhoto?) -> some View {
        if let photo {
            let fit = PhotoZoom.fit(photo.size, in: window)
            Image(decorative: photo.image, scale: 1).resizable().interpolation(.high)
                .frame(width: photo.size.width * fit, height: photo.size.height * fit)
        } else {
            ProgressView()
        }
    }

    private var drag: some Gesture {
        DragGesture(minimumDistance: 10)
            .updating($isDragging) { _, isDragging, _ in isDragging = true }
            .onChanged { value in
                guard !isPinching, !isSettling else { return }
                offset = swipe.offset(value.translation.width)
                side = offset > 0 ? -1 : 1
            }
            .onEnded { value in
                guard !isPinching, !isSettling else { return }
                let step = swipe.step(
                    translation: value.translation.width, predicted: value.predictedEndTranslation.width)
                if step != 0 { slide(by: step) }
            }
    }

    private func returnToPlace() {
        guard !isSettling else { return }
        withAnimation(reduceMotion ? nil : .spring(duration: 0.3)) { offset = 0 }
    }

    private func slide(by step: Int) {
        let id = model.entry.id
        let show = {
            // Both changes at once, so that the neighbour in the middle becomes the open photo.
            _ = Task {
                (offset, side, isSettling) = (0, nil, false)
                // The buttons work also during the slide.
                if model.entry.id == id { await model.showPhoto(by: step) }
            }
        }
        isSettling = true
        if reduceMotion { return show() }
        withAnimation(.easeOut(duration: 0.25)) {
            offset = -CGFloat(step) * (window.width + Self.gap)
        } completion: {
            show()
        }
    }
}

/// What VoiceOver offers for a photo, because it cannot reach hidden controls.
struct PhotoActions: ViewModifier {
    let model: ViewerModel
    @Environment(\.isTouch) private var isTouch

    func body(content: Content) -> some View {
        if isTouch {
            content.accessibilityElement(children: .combine).accessibilityActions {
                Button(model.isFullScreen ? .viewers("Show Controls") : .viewers("Hide Controls")) {
                    model.isFullScreen.toggle()
                }
                if model.canShowPhoto(by: 1) {
                    Button(.viewers("Next Photo")) { Task { await model.showPhoto(by: 1) } }
                }
                if model.canShowPhoto(by: -1) {
                    Button(.viewers("Previous Photo")) { Task { await model.showPhoto(by: -1) } }
                }
            }
        } else {
            content
        }
    }
}
