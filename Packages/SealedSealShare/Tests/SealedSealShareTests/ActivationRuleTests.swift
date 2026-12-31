import Foundation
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

    @Test func everyAcceptedTypeIsOffered() throws {
        for type in ProvidedItem.types { #expect(try isOffered([[type]]), "\(type)") }
        #expect(try isOffered([[.utf8PlainText]]))
        for name in ["png", "heif", "hif", "webp", "m4v"] {
            #expect(try isOffered([[#require(UTType(filenameExtension: name))]]), "\(name)")
        }
        #expect(try isOffered([[.appleProtectedMPEG4Video]]))
        // Photos offers the original together with a JPEG.
        #expect(try isOffered([[.rawImage, .jpeg]]))
    }

    @Test func onlyFilesForVaultAreOffered() throws {
        for type in [UTType.gif, .rawImage, .zip, .url, .folder, .html, .mp3] {
            #expect(try !isOffered([[type]]), "\(type)")
        }
        #expect(try !isOffered([]))
        // The sheet then says which file was refused.
        #expect(try isOffered([[.zip], [.pdf]]))
    }
}
