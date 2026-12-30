#if os(macOS)
import AppKit
import ImageIO
import PDFKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing
import UniformTypeIdentifiers

@testable import SealedSealUI

@MainActor @Suite struct ViewerTests {
    private final class Calls {
        var closed = 0
        var locked = 0
    }

    private let calls = Calls()

    private func unlockedVault() async throws -> InMemoryVaultService {
        let vault = InMemoryVaultService(password: "correct", chunkSize: 4 << 20)
        try await vault.unlock(password: "correct")
        return vault
    }

    private func viewer(
        _ entry: CatalogEntry, in vault: InMemoryVaultService, items: [CatalogEntry] = []
    ) -> ViewerModel {
        ViewerModel(
            service: vault, entry: entry, folderItems: items, folderName: nil,
            onClose: { [calls] in calls.closed += 1 }, onLocked: { [calls] in calls.locked += 1 })
    }

    /// The window can be closed and opened again with the vault still unlocked. A closed viewer would then stay blank.
    @Test func disappearingViewLeavesViewer() async throws {
        let vault = try await unlockedVault()
        let model = viewer(try await vault.addFile(named: "a.txt", content: Data("made up".utf8)), in: vault)
        let host = NSHostingView(rootView: AnyView(ViewerView(model: model)))
        host.frame = CGRect(x: 0, y: 0, width: 800, height: 600)
        host.layoutSubtreeIfNeeded()
        #expect(calls.closed == 0)
        host.rootView = AnyView(EmptyView())
        host.layoutSubtreeIfNeeded()
        let deadline = ContinuousClock.now + .seconds(5)
        while calls.closed == 0, ContinuousClock.now < deadline { try await Task.sleep(for: .milliseconds(10)) }
        #expect(calls.closed == 1)
        guard case .closed = model.content else {
            Issue.record("The content was not released")
            return
        }
    }

    /// Noise, which does not compress, so that the file has a realistic size.
    static func photo(
        width: Int, height: Int, type: UTType = .jpeg, orientation: CGImagePropertyOrientation = .up
    ) throws -> Data {
        var pixels = Data(count: width * height * 4)
        pixels.withUnsafeMutableBytes { arc4random_buf($0.baseAddress, $0.count) }
        let provider = try #require(CGDataProvider(data: pixels as CFData))
        let image = try #require(
            CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                provider: provider, decode: nil, shouldInterpolate: false,
                intent: .defaultIntent))
        let data = NSMutableData()
        let target = try #require(CGImageDestinationCreateWithData(data, type.identifier as CFString, 1, nil))
        let properties = [kCGImagePropertyOrientation: orientation.rawValue] as CFDictionary
        CGImageDestinationAddImage(target, image, properties)
        try #require(CGImageDestinationFinalize(target))
        return data as Data
    }

    static func pdf(pages: [String], options: CFDictionary? = nil) throws -> Data {
        let data = NSMutableData()
        var box = CGRect(x: 0, y: 0, width: 595, height: 842)
        let consumer = try #require(CGDataConsumer(data: data))
        let context = try #require(CGContext(consumer: consumer, mediaBox: &box, options))
        for text in pages {
            context.beginPDFPage(nil)
            let line = CTLineCreateWithAttributedString(
                NSAttributedString(string: text, attributes: [.font: NSFont.systemFont(ofSize: 24)]))
            context.textPosition = CGPoint(x: 60, y: 700)
            CTLineDraw(line, context)
            context.endPDFPage()
        }
        context.closePDF()
        return data as Data
    }

    private func problem(_ model: ViewerModel) -> ViewerProblem? {
        if case .failed(let problem) = model.content { problem } else { nil }
    }

    // MARK: Photos

    @Test(arguments: [UTType.jpeg, .heic]) func showsPhotoUpright(type: UTType) async throws {
        let vault = try await unlockedVault()
        let content = try Self.photo(width: 4032, height: 3024, type: type, orientation: .right)
        let name = type == .jpeg ? "a.jpg" : "a.heic"
        let model = viewer(try await vault.addFile(named: name, content: content), in: vault)
        await model.load()
        guard case .photo(let image) = model.content else { return #expect(Bool(false), "\(model.content)") }
        #expect(image.width == 3024)
        #expect(image.height == 4032)
    }

    @Test func pagesThroughPhotosOfFolder() async throws {
        let vault = try await unlockedVault()
        for name in ["1.jpg", "3.jpg"] {
            try await vault.addFile(named: name, content: Self.photo(width: 40, height: 20))
        }
        try await vault.addFile(named: "2.txt", content: Data("text".utf8))
        try await vault.addFile(named: "4.jpg", content: Data("not a photo".utf8))
        let items = try await vault.children(of: nil)
        let model = viewer(items[0], in: vault, items: items)
        await model.load()
        model.zoom.change(by: 2, fit: 1)
        #expect(!model.canShowPhoto(by: -1))
        await model.showPhoto(by: 1)
        #expect(model.entry.name == "3.jpg")
        #expect(model.zoom == PhotoZoom())
        await model.showPhoto(by: 1)
        #expect(problem(model) == .unreadable)
        await model.showPhoto(by: 1)
        #expect(model.entry.name == "4.jpg")
        // The first of two quick steps must not replace the second one.
        async let first: Void = model.showPhoto(by: -1)
        async let second: Void = model.showPhoto(by: -1)
        _ = await (first, second)
        #expect(model.photoIndex == 0)
        guard case .photo = model.content else { return #expect(Bool(false), "\(model.content)") }
    }

    @Test func damagedPhotosEndInMessage() async throws {
        let vault = try await unlockedVault()
        let photo = try Self.photo(width: 3000, height: 2000)
        for content in [Data(), Data(photo.prefix(100)), Data(repeating: 7, count: 100_000)] {
            let model = viewer(try await vault.addFile(named: "a.jpg", content: content), in: vault)
            await model.load()
            #expect(problem(model) == .unreadable)
        }
        let entry = try await vault.addFile(named: "b.jpg", content: photo)
        await vault.damageChunk(0, of: entry.id)
        let model = viewer(entry, in: vault)
        await model.load()
        #expect(problem(model) == .vault(.contentDamaged(chunk: 0)))
    }

    /// On a Retina display a photo in its own pixels can be smaller than the one that fits the window.
    @Test func actualPixelsCanBeSmallerThanFit() {
        let fit = PhotoZoom.fit(CGSize(width: 1200, height: 800), in: CGSize(width: 1280, height: 700))
        #expect(fit == 0.875)
        var zoom = PhotoZoom()
        zoom.toggleActualPixels(displayScale: 2)
        #expect(zoom.scale(fit: fit) == 0.5)
        zoom.toggleActualPixels(displayScale: 2)
        #expect(zoom.chosen == nil)
        zoom.toggleActualPixels(displayScale: 2)
        zoom.change(by: 4, fit: fit, displayScale: 2)
        #expect(zoom.scale(fit: fit) == 2)
    }

    /// Zooming out must never enlarge a photo that is shown smaller than the window.
    @Test func zoomingOutEndsAtActualPixels() {
        let fit: CGFloat = 0.875
        var zoom = PhotoZoom()
        zoom.toggleActualPixels(displayScale: 2)
        zoom.change(by: 1 / PhotoZoom.step, fit: fit, displayScale: 2)
        #expect(zoom.scale(fit: fit) == 0.5)
        // A pinch out and back again.
        zoom.set(0.7, fit: fit, displayScale: 2)
        zoom.set(0.6, fit: fit, displayScale: 2)
        #expect(zoom.scale(fit: fit) == 0.6)
        zoom.reset()
        zoom.change(by: 1 / PhotoZoom.step, fit: fit, displayScale: 2)
        #expect(abs(zoom.scale(fit: fit) - fit / PhotoZoom.step) < 0.001)
        // A large photo still ends at the size of the window, which it then follows.
        zoom.set(0.1, fit: 0.25, displayScale: 2)
        #expect(zoom.chosen == nil)
    }

    @Test func zoomStaysInLimits() {
        let fit = PhotoZoom.fit(CGSize(width: 4000, height: 3000), in: CGSize(width: 1000, height: 1000))
        #expect(fit == 0.25)
        #expect(PhotoZoom.fit(CGSize(width: 10, height: 10), in: CGSize(width: 1000, height: 1000)) == 1)
        var zoom = PhotoZoom()
        zoom.change(by: 2, fit: fit)
        #expect(zoom.scale(fit: fit) == 0.5)
        zoom.change(by: 0.1, fit: fit)
        #expect(zoom.chosen == nil)
        zoom.change(by: 1000, fit: fit)
        #expect(zoom.scale(fit: fit) == PhotoZoom.maximum)
    }

    // MARK: PDF

    @Test func searchesPDFAndReleasesIt() async throws {
        let vault = try await unlockedVault()
        let pages = (1...300).map { $0.isMultiple(of: 100) ? "Nájemní smlouva \($0)" : "Page \($0)" }
        let model = viewer(try await vault.addFile(named: "a.pdf", content: Self.pdf(pages: pages)), in: vault)
        await model.load()
        weak var document: PDFDocument?
        do {
            guard case .pdf(let pdf) = model.content else { return #expect(Bool(false), "\(model.content)") }
            document = pdf.document
            #expect(pdf.pageCount == 300)
            pdf.query = "SMLOUVA"
            pdf.search()
            while pdf.isSearching { try await Task.sleep(for: .milliseconds(10)) }
            #expect(pdf.matches.count == 3)
            #expect(pdf.currentMatch == 0)
            pdf.search()
            #expect(pdf.currentMatch == 1)
            pdf.showMatch(by: -2)
            #expect(pdf.currentMatch == 2)
            pdf.query = "missing"
            pdf.search()
            while pdf.isSearching { try await Task.sleep(for: .milliseconds(10)) }
            #expect(pdf.matches.isEmpty && pdf.currentMatch == nil)
            pdf.query = "page"
            pdf.search()
        }
        #expect(document != nil)
        model.close()
        // PDFKit may hold the document until the running step of the search ends.
        for _ in 0..<200 where document != nil { try await Task.sleep(for: .milliseconds(10)) }
        #expect(document == nil)
    }

    @Test func pdfViewShowsPagesAndLetsDocumentGo() throws {
        let model = PDFViewerModel(document: try #require(PDFDocument(data: Self.pdf(pages: ["a", "b", "c"]))))
        let host = NSHostingView(rootView: PDFDocumentView(model: model).frame(width: 600, height: 800))
        host.frame = CGRect(x: 0, y: 0, width: 600, height: 800)
        host.layoutSubtreeIfNeeded()
        let view = try #require(model.view)
        #expect(view.document === model.document)
        model.showPage(by: 1)
        model.updatePage()
        #expect(model.page == 1)
        model.close()
        #expect(view.document == nil && model.document == nil)
    }

    @Test func damagedOrProtectedPDFEndsInMessage() async throws {
        let vault = try await unlockedVault()
        let protected = try Self.pdf(
            pages: ["a"],
            options: [kCGPDFContextUserPassword: "made up", kCGPDFContextOwnerPassword: "other"] as CFDictionary)
        let cases: [(Data, ViewerProblem)] = [
            (Data(), .unreadable), (Data("%PDF-1.7 nothing".utf8), .unreadable), (protected, .passwordProtected),
        ]
        for (content, expected) in cases {
            let model = viewer(try await vault.addFile(named: "a.pdf", content: content), in: vault)
            await model.load()
            #expect(problem(model) == expected)
        }
    }

    @Test func pdfViewGivesNothingToClipboard() throws {
        let document = try #require(ProtectedPDFDocument(data: Self.pdf(pages: ["Secret text"])))
        let view = ProtectedPDFView(frame: CGRect(x: 0, y: 0, width: 600, height: 800))
        view.document = document
        view.layoutDocumentView()
        view.setCurrentSelection(document.selectionForEntireDocument, animate: false)
        let before = NSPasteboard.general.changeCount
        view.copy(nil)
        let click = try #require(
            NSEvent.mouseEvent(
                with: .rightMouseDown, location: CGPoint(x: 300, y: 400), modifierFlags: [], timestamp: 0,
                windowNumber: 0, context: nil, eventNumber: 0, clickCount: 1, pressure: 1))
        var target = view.hitTest(CGPoint(x: 300, y: 400))
        #expect(target != nil)
        while let current = target, current !== view.superview {
            if current.responds(to: #selector(NSText.copy(_:))) {
                current.perform(#selector(NSText.copy(_:)), with: nil)
            }
            #expect(current.menu(for: click) == nil, "\(type(of: current))")
            #expect(current.validRequestor(forSendType: .string, returnType: nil) == nil, "\(type(of: current))")
            target = current.superview
        }
        #expect(NSPasteboard.general.changeCount == before)
    }

    @Test func searchFieldGivesNothingToClipboard() throws {
        let field = NSTextField()
        let cell = ProtectedTextFieldCell(textCell: "")
        field.cell = cell
        let editor = try #require(cell.fieldEditor(for: field))
        editor.string = "Secret text"
        editor.selectAll(nil)
        let before = NSPasteboard.general.changeCount
        let find = NSPasteboard(name: .find).changeCount
        editor.copy(nil)
        editor.cut(nil)
        let useSelection = NSMenuItem()
        useSelection.tag = NSTextFinder.Action.setSearchString.rawValue
        editor.performFindPanelAction(useSelection)
        editor.performTextFinderAction(useSelection)
        #expect(NSPasteboard.general.changeCount == before)
        #expect(NSPasteboard(name: .find).changeCount == find)
        let other = NSPasteboard.withUniqueName()
        defer { other.releaseGlobally() }
        #expect(!editor.writeSelection(to: other, types: [.string, .rtf]))
        #expect(other.string(forType: .string) == nil)
        #expect(editor.validRequestor(forSendType: .string, returnType: nil) == nil)
        #expect(editor.string == "Secret text")
    }

    /// Spelling and the other services would get the text and may remember it.
    @Test func protectedFieldUsesNoTextServices() throws {
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 200, height: 40), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let field = NSTextField(frame: CGRect(x: 0, y: 0, width: 200, height: 32))
        let cell = ProtectedTextFieldCell(textCell: "Secret text")
        cell.isEditable = true
        cell.isSelectable = true
        field.cell = cell
        window.contentView?.addSubview(field)
        #expect(window.makeFirstResponder(field))
        let editor = try #require(field.currentEditor() as? NSTextView)
        #expect(editor is ProtectedFieldEditor)
        #expect(editor.writingToolsBehavior == .none)
        #expect(editor.inlinePredictionType == .no)
        #expect(editor.mathExpressionCompletionType == .no)
        #expect(!editor.isContinuousSpellCheckingEnabled)
        #expect(!editor.isGrammarCheckingEnabled)
        #expect(!editor.isAutomaticSpellingCorrectionEnabled)
        #expect(!editor.isAutomaticTextReplacementEnabled)
        #expect(!editor.isAutomaticTextCompletionEnabled)
        #expect(!editor.isAutomaticDataDetectionEnabled)
        #expect(!editor.isAutomaticLinkDetectionEnabled)
    }

    @Test func searchFieldPassesTextAndSubmits() throws {
        let model = PDFViewerModel(document: try #require(PDFDocument(data: Self.pdf(pages: ["a"]))))
        var submitted = 0
        let host = NSHostingView(
            rootView: ProtectedSearchField(
                text: Binding(get: { model.query }, set: { model.query = $0 }), prompt: .viewers("Search in Document"),
                focus: ProtectedSearchField.Focus()
            ) { submitted += 1 })
        host.frame = CGRect(x: 0, y: 0, width: 200, height: 32)
        host.layoutSubtreeIfNeeded()
        func find(in view: NSView) -> NSTextField? {
            view as? NSTextField ?? view.subviews.lazy.compactMap { find(in: $0) }.first
        }
        let field = try #require(find(in: host))
        field.stringValue = "word"
        NotificationCenter.default.post(name: NSControl.textDidChangeNotification, object: field)
        #expect(model.query == "word")
        #expect(field.sendAction(field.action, to: field.target))
        #expect(submitted == 1)
    }

    // MARK: Text

    @Test(arguments: [
        ("Příliš žluťoučký kůň úpěl ďábelské ódy – „text“", [String.Encoding.utf8, .windowsCP1250, .utf16]),
        (
            "Příliš žluťoučký kůň úpěl ďábelské ódy, šest švestek",
            [
                .isoLatin2, .utf16LittleEndian, .utf16BigEndian, .utf32, .utf32LittleEndian, .utf32BigEndian,
            ]
        ),
        ("Zażółć gęślą jaźń", [.windowsCP1250, .isoLatin2]),
        ("Übergrößenträger äußern sich für schöne Grüße", [.windowsCP1252, .isoLatin1]),
        ("L’été, les élèves français naïfs reçoivent où ça des pâtés à la crème", [.windowsCP1252]),
        ("Měření čtvrté řady přineslo několik nových údajů", [.windowsCP1250, .isoLatin2]),
        ("Plain ASCII\r\n", [.ascii]), ("", [.utf8]),
    ])
    func detectsEncoding(text: String, encodings: [String.Encoding]) throws {
        for encoding in encodings {
            let data = try #require(text.data(using: encoding))
            #expect(TextDecoder.decode(data) == text, "\(encoding)")
        }
    }

    @Test func readsLongTextAndRefusesHugeOne() async throws {
        let vault = try await unlockedVault()
        let text = String(repeating: "Žluťoučký kůň\n", count: 600_000)
        let model = viewer(try await vault.addFile(named: "a.txt", content: Data(text.utf8)), in: vault)
        await model.load()
        guard case .text(let shown) = model.content else { return #expect(Bool(false)) }
        #expect(shown == text)
        let huge = Data(count: Int(DecodedContent.maximumTextSize) + 1)
        let refused = viewer(try await vault.addFile(named: "b.txt", content: huge), in: vault)
        await refused.load()
        #expect(problem(refused) == .tooLarge)
    }

    // MARK: Lock

    @Test func lockEndsLoadingAndClosedViewerStaysEmpty() async throws {
        let vault = try await unlockedVault()
        let entry = try await vault.addFile(named: "a.txt", content: Data("text".utf8))
        let model = viewer(entry, in: vault)
        await model.load()
        guard case .text = model.content else { return #expect(Bool(false)) }
        await vault.lock()
        await model.load()
        guard case .closed = model.content else { return #expect(Bool(false)) }
        #expect(calls.locked == 1)
        try await vault.unlock(password: "correct")
        await model.load()
        guard case .closed = model.content else { return #expect(Bool(false)) }

        let other = viewer(entry, in: vault)
        async let loading: Void = other.load()
        await Task.yield()
        other.leave()
        await loading
        guard case .closed = other.content else { return #expect(Bool(false)) }
        #expect(calls.closed == 1)
    }
}
#endif
