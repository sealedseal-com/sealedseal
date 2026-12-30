import PDFKit
import SealedSealCore
import SwiftUI

/// An open file: the way back, the content and the controls for its type.
public struct ViewerView: View {
    @Bindable private var model: ViewerModel
    @Environment(\.isNarrow) private var isNarrow

    public init(model: ViewerModel) {
        self.model = model
    }

    public var body: some View {
        VStack(spacing: 0) {
            if !model.isFullScreen {
                header
                Theme.Colors.rowSeparator.frame(height: 1)
            }
            content.frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .font(Theme.Fonts.body)
        .foregroundStyle(Theme.Colors.textPrimary)
        .background(Theme.Colors.player)
        .task { await model.load() }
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

    @ViewBuilder private var header: some View {
        VStack(alignment: .leading, spacing: 4) {
            headerRow
            if isNarrow {
                MemoryLabel()
                statusLabel.padding(.horizontal, 10)
            }
        }
        .padding(.horizontal, isNarrow ? 8 : 20)
        .padding(.vertical, 12)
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
            .keyboardShortcut(.cancelAction)
            .accessibilityLabel(backTitle)
            Text(verbatim: model.entry.name)
                .font(Theme.Fonts.viewerTitle)
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityAddTraits(.isHeader)
            Spacer(minLength: 0)
            // At their full width, so that a long name is shortened first.
            if !isNarrow {
                statusLabel.fixedSize()
                MemoryLabel().fixedSize()
            }
            ShareButton(entry: model.entry) { model.pause() }
            if let keepSwitch = model.keepSwitch { keepMenu(keepSwitch) }
        }
    }

    @ViewBuilder private var statusLabel: some View {
        if let status = model.status {
            StatusLabel(status: StatusText(status, isSynchronized: true)).font(Theme.Fonts.caption)
        }
    }

    /// A menu, because it also has room for the reason why the switch cannot be changed.
    private func keepMenu(_ keepSwitch: KeepSwitch) -> some View {
        Menu {
            KeepSwitchItems(keepSwitch: keepSwitch) { isKept in Task { await model.setKeptOnDevice(isKept) } }
        } label: {
            HeaderIcon(name: keepSwitch.isOn ? "pin.fill" : "pin")
        }
        .menuStyle(.button)
        .menuIndicator(.hidden)
        .buttonStyle(.themeSecondary)
        .fixedSize()
        .accessibilityLabel(Text(.mainWindow("Keep on This Device")))
        .accessibilityValue(Text(keepSwitch.isOn ? .mainWindow("On") : .mainWindow("Off")))
        .help(Text(.mainWindow("Keep on This Device")))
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
                Image(systemName: "exclamationmark.triangle").font(.system(size: 28))
                Text(problem.message).multilineTextAlignment(.center)
                if problem.canTryAgain {
                    Button(.common("Try Again")) { Task { await model.load() } }.buttonStyle(.themeSecondary)
                }
            }
            .foregroundStyle(Theme.Colors.textSecondary)
            .padding(40)
            // Paging has to work past a damaged photo.
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .safeAreaInset(edge: .bottom, spacing: 0) {
                if model.photoCount > 1 { ControlBar(entry: model.entry) { PhotoPaging(model: model) } }
            }
        case .photo(let image): PhotoView(model: model, image: image)
        case .pdf(let pdf):
            VStack(spacing: 0) {
                PDFDocumentView(model: pdf)
                ControlBar(entry: model.entry) { PDFControls(model: pdf) }
            }
            .onReceive(NotificationCenter.default.publisher(for: .PDFViewPageChanged)) { _ in pdf.updatePage() }
        case .video(let video):
            VideoView(model: video, isFullScreen: $model.isFullScreen) { FileInfo(entry: model.entry) }
        case .text(let text):
            VStack(spacing: 0) {
                PlainTextView(text: text)
                ControlBar(entry: model.entry) { EmptyView() }
            }
        }
    }
}

/// The only protection label that is always true here: nothing is known about where the picture or sound goes.
/// It never lies over the content: it is in the header, in full screen among the controls that hide.
struct MemoryLabel: View {
    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "lock").foregroundStyle(Theme.Colors.accent)
            Text(.viewers("Decrypted only in memory"))
        }
        .font(Theme.Fonts.caption)
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
    }
}

/// What is known about the file.
private struct FileInfo: View {
    let entry: CatalogEntry

    private let dateFormat = Date.FormatStyle.dateTime.day().month().year()
    private var size: Int64 { entry.layout?.plaintextLength ?? 0 }

    var body: some View {
        HStack(spacing: 20) {
            Text(size, format: .byteCount(style: .file))
            Text(verbatim: (entry.name as NSString).pathExtension.uppercased())
            Text(.viewers("Added \(entry.createdAt, format: dateFormat)"))
        }
        .font(Theme.Fonts.caption)
        .foregroundStyle(Theme.Colors.textSecondary)
        .lineLimit(1)
    }
}

/// The part below the content.
private struct ControlBar<Controls: View>: View {
    let entry: CatalogEntry
    @ViewBuilder let controls: Controls
    @Environment(\.isNarrow) private var isNarrow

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
    let image: CGImage
    @State private var window = CGSize(width: 1, height: 1)
    @State private var pinchStart: CGFloat?
    @Environment(\.displayScale) private var displayScale

    private var size: CGSize { CGSize(width: image.width, height: image.height) }
    private var fit: CGFloat { PhotoZoom.fit(size, in: window) }

    var body: some View {
        let scale = model.zoom.scale(fit: fit)
        VStack(spacing: 0) {
            ScrollView([.horizontal, .vertical]) {
                Image(decorative: image, scale: 1)
                    .resizable()
                    .interpolation(.high)
                    .frame(width: size.width * scale, height: size.height * scale)
                    .frame(minWidth: window.width, minHeight: window.height)
                    .accessibilityElement()
                    .accessibilityLabel(Text(verbatim: model.entry.name))
                    .accessibilityAddTraits(.isImage)
            }
            .defaultScrollAnchor(.center)
            .scrollBounceBehavior(.basedOnSize, axes: [.horizontal, .vertical])
            .onGeometryChange(for: CGSize.self) {
                $0.size
            } action: {
                window = $0
            }
            .gesture(
                MagnifyGesture()
                    .onChanged { value in
                        let start = pinchStart ?? scale
                        pinchStart = start
                        model.zoom.set(start * value.magnification, fit: fit, displayScale: displayScale)
                    }
                    .onEnded { _ in pinchStart = nil }
            )
            .onTapGesture(count: 2) {
                model.zoom.toggleActualPixels(displayScale: displayScale)
            }
            ControlBar(entry: model.entry) {
                ZoomButtons(
                    zoomOut: { model.zoom.change(by: 1 / PhotoZoom.step, fit: fit, displayScale: displayScale) },
                    fit: { model.zoom.reset() },
                    zoomIn: { model.zoom.change(by: PhotoZoom.step, fit: fit, displayScale: displayScale) })
                if model.photoCount > 1 { PhotoPaging(model: model) }
            }
        }
    }
}

private struct PhotoPaging: View {
    let model: ViewerModel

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
            .keyboardShortcut(key, modifiers: [])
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
            pages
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
        .frame(width: isNarrow ? nil : 200, height: isTouch ? Theme.Metrics.controlHeight : 32)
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
