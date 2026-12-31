import Foundation
import SealedSealCore
import Testing
import UniformTypeIdentifiers

@testable import SealedSealShare

/// The rule in the Info.plist of the extension, by which the system decides whether to offer SealedSeal.
@Suite struct ActivationRuleTests {
    private func isOffered(_ items: [[UTType]]) throws -> Bool {
        let url = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../../../Apps/SealedSeal-iOS-Share/Info.plist").standardizedFileURL
        let plist = try PropertyListSerialization.propertyList(from: Data(contentsOf: url), format: nil)
        let info = try #require((plist as? [String: Any])?["NSExtension"] as? [String: Any])
        let attributes = try #require(info["NSExtensionAttributes"] as? [String: Any])
        let rule = try #require(attributes["NSExtensionActivationRule"] as? String)
        let attachments = items.map { ["registeredTypeIdentifiers": $0.map(\.identifier)] }
        return NSPredicate(format: rule).evaluate(with: ["extensionItems": [["attachments": attachments]]])
    }

    private func expect(_ isFile: Bool, _ types: [UTType]) throws {
        #expect(try isOffered([types]) == isFile, "\(types)")
        #expect((ProvidedItem.fileType(of: types) != nil) == isFile, "\(types)")
    }

    @Test func everyFileIsOffered() throws {
        for type in FileType.all.map(\.contentType) { try expect(true, [type]) }
        // Known to the system, unknown and without any extension.
        let names = ["gif", "dng", "docx", "doc", "xlsx", "pages", "zip", "7z", "mp3", "html", "rtf", "csv", "qqq"]
        for name in names { try expect(true, [#require(UTType(filenameExtension: name))]) }
        try expect(true, [.data])
        try expect(true, [.appleProtectedMPEG4Video])
        // Photos offers the original together with a JPEG, a browser a picture with its address.
        try expect(true, [.rawImage, .jpeg])
        try expect(true, [.jpeg, .url])
        // By its address, whatever else is there.
        for others in [[], [.url], [.plainText], [.utf8PlainText], [.zip]] as [[UTType]] {
            try expect(true, [.fileURL] + others)
        }
    }

    @Test func linksTextAndFoldersAreNot() throws {
        for types in [
            [.url], [.url, .plainText], [.utf8PlainText], [.url, .utf8PlainText], [.html, .rtf, .utf8PlainText],
            [.webArchive, .flatRTFD, .utf8PlainText], [.folder], [.package], [],
        ] as [[UTType]] {
            try expect(false, types)
        }
        #expect(try !isOffered([]))
        #expect(try !isOffered([[.url], [.utf8PlainText]]))
        // The sheet then says what was refused.
        #expect(try isOffered([[.url], [.zip]]))
    }
}
