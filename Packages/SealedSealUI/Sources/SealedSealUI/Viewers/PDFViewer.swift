import Foundation
import Observation
import PDFKit
import SwiftUI

/// The page and the search of an open document.
@MainActor @Observable
final class PDFViewerModel: NSObject, PDFDocumentDelegate {
    private(set) var document: PDFDocument?
    private(set) var page = 0
    var query = ""
    private(set) var matches: [PDFSelection] = []
    private(set) var currentMatch: Int?
    /// The text the matches belong to; `nil` before the first search.
    private(set) var searchedText: String?
    private(set) var isSearching = false
    @ObservationIgnored weak var view: PDFView?

    init(document: PDFDocument) {
        self.document = document
        super.init()
        document.delegate = self
    }

    var pageCount: Int { document?.pageCount ?? 0 }

    func close() {
        document?.cancelFindString()
        document?.delegate = nil
        view?.highlightedSelections = nil
        view?.document = nil
        document = nil
        matches = []
        currentMatch = nil
        query = ""
        searchedText = nil
    }

    // MARK: Pages

    func updatePage() {
        guard let document, let current = view?.currentPage else { return }
        page = document.index(for: current)
    }

    func showPage(by offset: Int) {
        guard let target = document?.page(at: min(max(page + offset, 0), pageCount - 1)) else { return }
        view?.go(to: target)
    }

    // MARK: Search

    /// Searches for a new text; for the same text goes to the next match.
    func search() {
        let text = query.trimmingCharacters(in: .whitespaces)
        guard text != searchedText else { return showMatch(by: 1) }
        document?.cancelFindString()
        matches = []
        currentMatch = nil
        view?.highlightedSelections = nil
        searchedText = text.isEmpty ? nil : text
        isSearching = !text.isEmpty
        if !text.isEmpty { document?.beginFindString(text, withOptions: [.caseInsensitive, .diacriticInsensitive]) }
    }

    /// After the last match comes the first one.
    func showMatch(by offset: Int) {
        guard !matches.isEmpty else { return }
        let index = ((currentMatch ?? -offset) + offset + matches.count) % matches.count
        currentMatch = index
        let match = matches[index]
        match.color = .systemYellow
        view?.highlightedSelections = [match]
        view?.go(to: match)
    }

    // PDFKit searches in steps on the run loop of the thread that started the search, here the main one.

    nonisolated func didMatchString(_ instance: PDFSelection) {
        nonisolated(unsafe) let match = instance
        MainActor.assumeIsolated {
            matches.append(match)
            if matches.count == 1 { showMatch(by: 0) }
        }
    }

    nonisolated func documentDidEndDocumentFind(_ notification: Notification) {
        MainActor.assumeIsolated { isSearching = false }
    }
}

#if os(macOS)
struct PDFDocumentView: NSViewRepresentable {
    let model: PDFViewerModel

    func makeNSView(context: Context) -> ProtectedPDFView {
        let view = ProtectedPDFView()
        view.displayMode = .singlePageContinuous
        view.autoScales = true
        view.backgroundColor = NSColor(Theme.Colors.player)
        view.delegate = model
        view.document = model.document
        model.view = view
        return view
    }

    func updateNSView(_ view: ProtectedPDFView, context: Context) {}

    static func dismantleNSView(_ view: ProtectedPDFView, coordinator: ()) {
        view.highlightedSelections = nil
        view.document = nil
    }
}

/// A PDF view that gives the content to nobody: no copying, no context menu, services, Look Up or opened links.
final class ProtectedPDFView: PDFView {
    override func copy(_ sender: Any?) {}
    override func menu(for event: NSEvent) -> NSMenu? { nil }
    override func quickLook(with event: NSEvent) {}
    override func validRequestor(
        forSendType sendType: NSPasteboard.PasteboardType?, returnType: NSPasteboard.PasteboardType?
    ) -> Any? { nil }
}
#else
struct PDFDocumentView: UIViewRepresentable {
    let model: PDFViewerModel

    func makeUIView(context: Context) -> ProtectedPDFView {
        let view = ProtectedPDFView()
        view.displayMode = .singlePageContinuous
        view.autoScales = true
        view.backgroundColor = UIColor(Theme.Colors.player)
        view.delegate = model
        view.document = model.document
        model.view = view
        return view
    }

    func updateUIView(_ view: ProtectedPDFView, context: Context) {}

    static func dismantleUIView(_ view: ProtectedPDFView, coordinator: ()) {
        view.highlightedSelections = nil
        view.document = nil
    }
}

/// A PDF view that gives the content to nobody. Without a selection there is nothing to copy, drag, share or look up;
/// the search only highlights.
final class ProtectedPDFView: PDFView {
    override init(frame: CGRect) {
        super.init(frame: frame)
        NotificationCenter.default.addObserver(
            self, selector: #selector(dropSelection), name: .PDFViewSelectionChanged, object: self)
    }

    @available(*, unavailable) required init?(coder: NSCoder) { nil }

    @objc private func dropSelection() {
        if currentSelection != nil { clearSelection() }
    }

    override func canPerformAction(_ action: Selector, withSender sender: Any?) -> Bool { false }
    override func copy(_ sender: Any?) {}
}
#endif

// Not the view itself: PDFKit calls its own methods through the delegate and would never return.
extension PDFViewerModel: @MainActor PDFViewDelegate {
    /// Without this method PDFKit would open the address in the browser.
    func pdfViewWillClick(onLink sender: PDFView, with url: URL) {}
}
