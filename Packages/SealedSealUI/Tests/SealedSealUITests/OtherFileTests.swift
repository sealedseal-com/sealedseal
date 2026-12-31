#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import Testing
import UniformTypeIdentifiers

@testable import SealedSealUI

/// Files without a viewer: they are only stored.
@MainActor @Suite struct OtherFileTests {
    private let vault = InMemoryVaultService(password: "made up", chunkSize: 1 << 20)

    private func viewer(_ entry: CatalogEntry, items: [CatalogEntry] = []) -> ViewerModel {
        ViewerModel(service: vault, entry: entry, folderItems: items, folderName: nil, onClose: {}, onLocked: {})
    }

    /// A file whose content cannot be read shows the same, so nothing was asked for.
    @Test func openFileIsNotRead() async throws {
        try await vault.unlock(password: "made up")
        let entry = try await vault.addFile(named: "a.docx", content: Data(count: 100))
        await vault.setFailure(.notAvailableOffline, for: .openContent)
        let model = viewer(entry)
        await model.load()
        guard case .noPreview = model.content else {
            Issue.record("\(model.content)")
            return
        }
        model.close()
    }

    @Test func pagingSkipsFilesWithoutPreview() async throws {
        try await vault.unlock(password: "made up")
        for name in ["1.jpg", "2.gif", "3.zip", "4", "5.jpg"] {
            try await vault.addFile(named: name, content: ViewerTests.photo(width: 40, height: 20))
        }
        let items = try await vault.children(of: nil)
        #expect(items.count == 5)
        let model = viewer(items[0], items: items)
        await model.load()
        #expect(model.photoCount == 2)
        await model.showPhoto(by: 1)
        #expect(model.entry.name == "5.jpg" && !model.canShowPhoto(by: 1))
        model.close()
    }

    @Test(arguments: [
        ("a.GIF", FileSort.picture), ("a.dng", .picture), ("a.svg", .picture), ("a.mp3", .sound), ("a.flac", .sound),
        ("a.avi", .video), ("a.zip", .archive), ("a.7z", .archive), ("a.dmg", .archive), ("a.docx", .document),
        ("a.doc", .document), ("a.xls", .document), ("a.odt", .document), ("a.csv", .document), ("a.qqq", .other),
        ("Makefile", .other), ("", .other), (".zip", .other),
    ])
    func sortIsByExtension(name: String, sort: FileSort) {
        #expect(FileSort(forFilename: name) == sort)
        let entry = CatalogEntry(
            id: FileID(), parentID: nil, name: name, kind: .other, layout: nil, createdAt: Date(), modifiedAt: Date())
        #expect(entry.icon == sort.icon && entry.typeTitle.key == sort.title.key)
    }

    @Test func everyIconExists() {
        for sort in FileSort.allCases {
            #expect(NSImage(systemSymbolName: sort.icon, accessibilityDescription: nil) != nil, "\(sort)")
        }
    }

    /// The system then lets the user choose any of them.
    @Test(arguments: ["zip", "docx", "qqq", "exe", "gif"]) func pickerOffersFile(fileExtension: String) throws {
        #expect(try #require(UTType(filenameExtension: fileExtension)).conforms(to: .item))
    }

    @Test(arguments: [("a.zip", UTType.zip), ("a.qqq", .data), ("Makefile", .data)])
    func draggedFileHasItsType(name: String, type: UTType) {
        let entry = CatalogEntry(
            id: FileID(), parentID: nil, name: name, kind: .other, layout: nil, createdAt: Date(), modifiedAt: Date())
        #expect(ItemsDrag.type(of: entry) == type)
    }
}
#endif
