import PDFKit
import SealedSealCore
import SwiftUI

/// An open file: the way back, the content and the controls for its type.
public struct ViewerView: View {
    @Bindable private var model: ViewerModel
    @Environment(\.isTouch) private var isTouch
    @Environment(\.isNarrow) private var isNarrow
    @Environment(\.verticalSizeClass) private var heightClass

    public init(model: ViewerModel) {
        self.model = model
    }

    public var body: some View {
        Group {
            if isTouch, model.entry.kind == .photo {
                TouchPhotoView(model: model) { header }
            } else {
                VStack(spacing: 0) {
                    if !model.isFullScreen {
                        header
                        Theme.Colors.rowSeparator.frame(height: 1)
                    }
                    content.frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
        }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .overlay {
            // Here, so that they stay while another photo loads and with one that is damaged.
            if !isTouch, model.isFullScreen, model.entry.kind == .photo {
                PhotoFullScreenControls(model: model, onLeave: model.toggleFullScreen)
            }
        }
        .background(Theme.Colors.player)
        .background { if !isTouch { ViewerKeys(model: model) } }
        #if os(macOS)
        .background { WindowReader { [model] in model.fullScreenWindow.attach($0) } }
        .onContinuousHover { phase in
            if case .active = phase {
                model.controls.pointerMoved(to: NSEvent.mouseLocation)
            } else {
                model.controls.pointerMoved(to: nil)
            }
        }
        #else
        .statusBarHidden(model.isFullScreen)
        .persistentSystemOverlays(model.isFullScreen ? .hidden : .automatic)
        #endif
        .task {
            model.preparesNeighbors = isTouch
            await model.load()
        }
        .alert(
            Text(.mainWindow("Something went wrong")),
            isPresented: Binding(get: { model.refusal != nil }, set: { if !$0 { model.refusal = nil } }),
            presenting: model.refusal
        ) { _ in
            Button(.common("OK")) { model.refusal = nil }
        } message: { refusal in
            Text(refusal.message)
        }
        // Also when the window closes: a closed viewer would stay blank in the next one.
        .onDisappear { model.leave() }
    }

    /// iPhone in landscape, where every row takes a lot of the content.
    private var isLow: Bool { isTouch && heightClass == .compact }

    @ViewBuilder private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            headerRow
            if isNarrow, !isLow { statusLabel.padding(.horizontal, 10) }
        }
        .padding(.horizontal, isNarrow ? 8 : 20)
        .padding(.vertical, isLow ? 0 : isTouch ? 4 : 12)
        // One row has to be enough also for large text.
        .dynamicTypeSize(...(isLow ? DynamicTypeSize.accessibility1 : .accessibility5))
    }

    private var headerRow: some View {
        HStack(spacing: isNarrow ? 4 : 16) {
            Button {
                model.leave()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                    if !isNarrow { backTitle }
                }
                .padding(.horizontal, 10)
                .frame(minHeight: Theme.Metrics.controlHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(Theme.Colors.textSecondary)
            .keyboardShortcut(isTouch ? .cancelAction : nil)
            .accessibilityLabel(backTitle)
            Text(verbatim: model.entry.name)
                .font(Theme.Fonts.viewerTitle)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            // At their full width, so that a long name is shortened first.
            if !isNarrow || isLow { statusLabel.fixedSize().padding(.trailing, isNarrow ? 8 : 0) }
            // A video has it next to Use as Thumbnail, because it takes the frame that is shown.
            if model.entry.kind == .photo, model.offersFolderPicture { folderPictureButton }
            ShareButton(entry: model.entry) { model.pause() }
            if let choice = model.modeChoice { modeMenu(choice) }
        }
    }

    @ViewBuilder private var statusLabel: some View {
        if let status = model.status {
            StatusLabel(status: StatusText(status, isSynchronized: true)).font(Theme.Fonts.caption)
        }
    }

    private var folderPicture: ThumbnailAction {
        ThumbnailAction(isEnabled: model.canUseAsFolderPicture) { Task { await model.useAsFolderPicture() } }
    }

    private var folderPictureButton: some View {
        Button(action: folderPicture.run) { HeaderIcon(name: ThumbnailButton.folderIcon) }
            .buttonStyle(.themeSecondary)
            .fixedSize()
            .disabled(!folderPicture.isEnabled)
            .accessibilityLabel(Text(.viewers("Use as Folder Picture")))
            .help(Text(.viewers("Use as Folder Picture")))
    }

    private func modeMenu(_ choice: ModeChoice) -> some View {
        let mode = choice.mode ?? .automatic
        return Menu {
            ModeChoiceItems(choice: choice) { mode in
                Task { await model.setMode(mode) }
            } onRemove: {
                Task { await model.removeFromDevice() }
            }
        } label: {
            HeaderIcon(name: mode.icon)
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.themeSecondary)
        .fixedSize()
        .accessibilityLabel(Text(.mainWindow("Content on This Device")))
        .accessibilityValue(Text(mode.title))
        .help(Text(.mainWindow("Content on This Device")))
    }

    private var backTitle: Text {
        model.folderName.map { Text(verbatim: $0) } ?? Text(.viewers("Back"))
    }

    @ViewBuilder private var content: some View {
        switch model.content {
        case .loading: ProgressView()
        case .closed: Color.clear
        case .failed(let problem):
            VStack(spacing: 12) {
                ProblemMessage(problem: problem)
                if problem.canTryAgain {
                    Button(.common("Try Again")) { Task { await model.load() } }.buttonStyle(.themeSecondary)
                }
            }
            .padding(40)
            // Paging has to work past a damaged photo.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if model.photoCount > 1, !model.isFullScreen {
                    ControlBar(entry: model.entry) { PhotoPaging(model: model) }
                }
            }
        case .photo(let photo):
            PhotoView(model: model, photo: photo).overlay(alignment: .top) { ThumbnailNoticeView(model: model) }
        case .pdf(let pdf):
            VStack(spacing: 0) {
                PDFDocumentView(model: pdf)
                ControlBar(entry: model.entry) { PDFControls(model: pdf) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged)) { _ in pdf.updatePage() }
        case .video(let video):
            VideoView(
                model: video, isFullScreen: model.isFullScreen, toggleFullScreen: model.toggleFullScreen,
                thumbnail: ThumbnailAction(isEnabled: model.canUseAsThumbnail) {
                    Task { await model.useAsThumbnail() }
                }, folderPicture: model.offersFolderPicture ? folderPicture : nil
            ) { FileInfo(entry: model.entry) }
            .overlay(alignment: .top) { ThumbnailNoticeView(model: model) }
        case .noPreview: NoPreviewView(entry: model.entry)
        case .text(let text):
            VStack(spacing: 0) {
                PlainTextView(text: text)
                ControlBar(entry: model.entry) { EmptyView() }
            }
        }
    }
}

struct ProblemMessage: View {
    let problem: ViewerProblem

    var body: some View {
        VStack(spacing: 12) {
            Image(systemName: "exclamationmark.triangle").font(.system(size: 28))
            Text(problem.message).multilineTextAlignment(.center)
        }
        .foregroundStyle(Theme.Colors.textSecondary)
    }
}

/// What is known about the file, on one line. What does not fit whole is left out: first the date it was added, then the
/// type and then its own date. The size stays the longest.
struct FileInfo: View {
    private struct Parts {
        var spacing: CGFloat = 20
        var hasType = true
        var hasDate = true
        var hasAdded = true
    }

    let entry: CatalogEntry

    private let dateFormat = Date.FormatStyle.dateTime.day().month().year()
    private var size: Int64 { entry.layout?.plaintextLength ?? 0 }

    var body: some View {
        ViewThatFits(in: .horizontal) {
            line(Parts())
            // Everything fits an ordinary iPhone only closer together.
            line(Parts(spacing: 12))
            line(Parts(hasAdded: false))
            line(Parts(hasType: false, hasAdded: false))
            line(Parts(hasType: false, hasDate: false, hasAdded: false))
            Color.clear.frame(width: 0, height: 0)
        }
        .font(Theme.Fonts.caption)
        .foregroundStyle(Theme.Colors.textSecondary)
        .lineLimit(1)
    }

    private func line(_ parts: Parts) -> some View {
        HStack(spacing: parts.spacing) {
            Text(size, format: .byteCount(style: .file))
            if parts.hasType { Text(verbatim: (entry.name as NSString).pathExtension.uppercased()) }
            if parts.hasDate, let date = entry.originalDate { Text(.viewers("Date \(date, format: dateFormat)")) }
            if parts.hasAdded { Text(.viewers("Added \(entry.createdAt, format: dateFormat)")) }
        }
    }
}

/// The part below the content.
struct ControlBar<Controls: View>: View {
    let entry: CatalogEntry
    @ViewBuilder let controls: Controls
    @Environment(\.isNarrow) private var isNarrowWindow
    @Environment(\.isTouch) private var isTouch
    @Environment(\.verticalSizeClass) private var heightClass

    /// iPhone in landscape: there is width for one row, and more rows would take the height of the content.
    private var isLow: Bool { isTouch && heightClass == .compact }
    private var isNarrow: Bool { isNarrowWindow && !isLow }

    var body: some View {
        Group {
            if isNarrow {
                VStack(spacing: 4) {
                    HStack(spacing: 12) { controls }
                    FileInfo(entry: entry).dynamicTypeSize(...DynamicTypeSize.accessibility1)
                }
                .padding(.vertical, 8)
            } else {
                HStack(spacing: 12) {
                    FileInfo(entry: entry)
                    Spacer(minLength: 0)
                    controls
                }
            }
        }
        .padding(.horizontal, isNarrow ? 12 : 20)
        .frame(maxWidth: .infinity, minHeight: 60)
        .background(Theme.Colors.player)
        .environment(\.isNarrow, isNarrow)
        .dynamicTypeSize(...(isLow ? DynamicTypeSize.xxLarge : .accessibility5))
    }
}

struct IconButton: View {
    let icon: String
    let title: LocalizedStringResource
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: icon)
                .font(.system(size: 16))
                .frame(width: Theme.Metrics.controlHeight, height: Theme.Metrics.controlHeight)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(Text(title))
        .help(Text(title))
    }
}

private struct ZoomButtons: View {
    let zoomOut: () -> Void
    let fit: () -> Void
    let zoomIn: () -> Void

    var body: some View {
        HStack(spacing: 0) {
            IconButton(icon: "minus.magnifyingglass", title: .viewers("Zoom Out"), action: zoomOut)
                .keyboardShortcut("-")
            IconButton(
                icon: "arrow.up.left.and.down.right.magnifyingglass", title: .viewers("Zoom to Fit"), action: fit
            )
            .keyboardShortcut("0")
            IconButton(icon: "plus.magnifyingglass", title: .viewers("Zoom In"), action: zoomIn)
                .keyboardShortcut("+")
        }
    }
}

/// "3 of 12" for photos, pages and matches.
private struct PositionText: View {
    let index: Int
    let count: Int

    var body: some View {
        Text(.viewers("\(index + 1) of \(count)")).monospacedDigit().foregroundStyle(Theme.Colors.textSecondary)
            // It stands between buttons, which do not grow.
            .dynamicTypeSize(...DynamicTypeSize.accessibility2)
    }
}

// MARK: Photos

private struct PhotoView: View {
    let model: ViewerModel
    let photo: DecodedPhoto
    @State private var window = CGSize(width: 1, height: 1)
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        VStack(spacing: 0) {
            PhotoCanvas(model: model, photo: photo, window: window)
                .onGeometryChange(for: CGSize.self) {
                    $0.size
                } action: {
                    window = $0
                }
                .onTapGesture(count: 2, perform: doubleClick)
            if !model.isFullScreen {
                ControlBar(entry: model.entry) {
                    PhotoZoomButtons(
                        model: model, fit: PhotoZoom.fit(photo.size, in: window), displayScale: displayScale)
                    if model.photoCount > 1 { PhotoPaging(model: model) }
                    EnterFullScreenButton(action: model.toggleFullScreen)
                }
            }
        }
    }

    /// The other choice is `model.zoom.toggleActualPixels(displayScale: displayScale)`.
    private func doubleClick() { model.toggleFullScreen() }
}

/// The photo itself, which can be zoomed and moved.
struct PhotoCanvas: View {
    let model: ViewerModel
    let photo: DecodedPhoto
    let window: CGSize
    var onPinch: (Bool) -> Void = { _ in }
    @State private var pinchStart: CGFloat?
    /// Resets also when the system takes the touches away.
    @GestureState private var isPinching = false
    @Environment(\.displayScale) private var displayScale

    var body: some View {
        let fit = PhotoZoom.fit(photo.size, in: window)
        let scale = model.zoom.scale(fit: fit)
        ScrollView([.horizontal, .vertical]) {
            PhotoPicture(
                photo: photo, size: CGSize(width: photo.size.width * scale, height: photo.size.height * scale)
            )
            .frame(minWidth: window.width, minHeight: window.height)
            .accessibilityElement()
            .accessibilityLabel(Text(verbatim: model.entry.name))
            .accessibilityAddTraits(.isImage)
            .modifier(PhotoActions(model: model))
        }
        .defaultScrollAnchor(.center)
        .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
        .gesture(
            MagnifyGesture()
                .updating($isPinching) { _, isPinching, _ in isPinching = true }
                .onChanged { value in
                    let start = pinchStart ?? scale
                    pinchStart = start
                    model.zoom.set(start * value.magnification, fit: fit, displayScale: displayScale)
                }
        )
        .onChange(of: isPinching) {
            if !isPinching { pinchStart = nil }
            onPinch(isPinching)
        }
    }
}

struct PhotoZoomButtons: View {
    let model: ViewerModel
    let fit: CGFloat
    let displayScale: CGFloat

    var body: some View {
        ZoomButtons(
            zoomOut: { model.zoom.change(by: 1 / PhotoZoom.step, fit: fit, displayScale: displayScale) },
            fit: { model.zoom.reset() },
            zoomIn: { model.zoom.change(by: PhotoZoom.step, fit: fit, displayScale: displayScale) })
    }
}

/// The keys of the Mac are in `ViewerKeys`.
struct PhotoPaging: View {
    let model: ViewerModel
    @Environment(\.isTouch) private var isTouch

    var body: some View {
        HStack(spacing: 0) {
            button("chevron.left", .viewers("Previous Photo"), .leftArrow, offset: -1)
            PositionText(index: model.photoIndex ?? 0, count: model.photoCount)
            button("chevron.right", .viewers("Next Photo"), .rightArrow, offset: 1)
        }
    }

    private func button(
        _ icon: String, _ title: LocalizedStringResource, _ key: KeyEquivalent, offset: Int
    ) -> some View {
        IconButton(icon: icon, title: title) { Task { await model.showPhoto(by: offset) } }
            .keyboardShortcut(isTouch ? KeyboardShortcut(key, modifiers: []) : nil)
            .disabled(!model.canShowPhoto(by: offset))
    }
}

// MARK: PDF

private struct PDFControls: View {
    @Bindable var model: PDFViewerModel
    @State private var searchFocus = ProtectedSearchField.Focus()
    @Environment(\.isTouch) private var isTouch
    @Environment(\.isNarrow) private var isNarrow

    var body: some View {
        if isNarrow {
            VStack(spacing: 4) {
                HStack(spacing: 12) { search }
                HStack(spacing: 0) {
                    zoom
                    Spacer(minLength: 0)
                    pages.layoutPriority(1)
                }
            }
        } else {
            search
            zoom
            // On iPhone in landscape the field gives way first.
            pages.layoutPriority(1)
        }
    }

    @ViewBuilder private var search: some View {
        if let count = model.currentMatch {
            PositionText(index: count, count: model.matches.count)
            HStack(spacing: 0) {
                IconButton(icon: "chevron.up", title: .viewers("Previous Match")) { model.showMatch(by: -1) }
                IconButton(icon: "chevron.down", title: .viewers("Next Match")) { model.showMatch(by: 1) }
                    .keyboardShortcut("g")
            }
        } else if model.isSearching {
            ProgressView().controlSize(.small)
        } else if model.searchedText != nil {
            Text(.viewers("Not Found")).foregroundStyle(Theme.Colors.textSecondary)
        }
        ProtectedSearchField(
            text: $model.query, prompt: .viewers("Search in Document"), focus: searchFocus
        ) { model.search() }
        .padding(.horizontal, 10)
        .frame(minWidth: isTouch || isNarrow ? nil : 200, maxWidth: isNarrow ? nil : 200)
        .frame(height: isTouch ? Theme.Metrics.controlHeight : 32)
        .background(Theme.Colors.control, in: RoundedRectangle(cornerRadius: Theme.Metrics.controlRadius))
        .background {
            Button("") { searchFocus.take() }.keyboardShortcut("f").opacity(0).accessibilityHidden(true)
        }
    }

    private var zoom: some View {
        ZoomButtons(
            zoomOut: { model.view?.zoomOut(nil) }, fit: { model.view?.autoScales = true },
            zoomIn: { model.view?.zoomIn(nil) })
    }

    private var pages: some View {
        HStack(spacing: 0) {
            IconButton(icon: "chevron.left", title: .viewers("Previous Page")) { model.showPage(by: -1) }
                .disabled(model.page == 0)
            PositionText(index: model.page, count: model.pageCount)
            IconButton(icon: "chevron.right", title: .viewers("Next Page")) { model.showPage(by: 1) }
                .disabled(model.page >= model.pageCount - 1)
        }
    }
}

// MARK: Text

#if os(macOS)
/// A text view of the system, because it lays out only the visible part of a long text.
struct PlainTextView: NSViewRepresentable {
    let text: String

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSTextView.scrollableTextView()
        scrollView.drawsBackground = false
        guard let view = scrollView.documentView as? NSTextView else { return scrollView }
        view.isEditable = false
        // Without a selection nothing can be copied, dragged out or sent to a service.
        view.isSelectable = false
        view.drawsBackground = false
        view.textContainerInset = NSSize(width: 24, height: 24)
        view.font = .systemFont(ofSize: 14)
        view.textColor = NSColor(Theme.Colors.textPrimary)
        view.string = text
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {}

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: ()) {
        (scrollView.documentView as? NSTextView)?.string = ""
    }
}
#else
/// A text view of the system, because it lays out only the visible part of a long text.
struct PlainTextView: UIViewRepresentable {
    let text: String

    func makeUIView(context: Context) -> UITextView {
        let view = UITextView()
        view.isEditable = false
        // Without a selection nothing can be copied, dragged out, translated or looked up.
        view.isSelectable = false
        view.backgroundColor = .clear
        view.font = .preferredFont(forTextStyle: .body)
        view.adjustsFontForContentSizeCategory = true
        view.textColor = UIColor(Theme.Colors.textPrimary)
        view.textContainerInset = UIEdgeInsets(top: 16, left: 16, bottom: 24, right: 16)
        view.text = text
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {}

    static func dismantleUIView(_ view: UITextView, coordinator: ()) {
        view.text = ""
    }
}
#endif
