#if os(macOS)
import AppKit
import ImageIO
import SealedSealCore
import SealedSealInMemoryVault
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
