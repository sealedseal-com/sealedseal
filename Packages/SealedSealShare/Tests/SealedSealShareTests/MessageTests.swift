import Foundation
import SealedSealCore
import Testing

@testable import SealedSealShare

@Suite struct MessageTests {
    private struct Catalog: Decodable {
        struct Entry: Decodable { let localizations: [String: Localization] }
        struct Localization: Decodable { let stringUnit: Unit }
        struct Unit: Decodable { let state, value: String }
        let sourceLanguage: String
        let strings: [String: Entry]
    }

    private static let sources = URL(filePath: #filePath).deletingLastPathComponent()
        .appending(path: "../../Sources/SealedSealShare").standardizedFileURL

    /// The code and the catalog have the same texts, all of them in Czech.
    @Test func textsAreInCatalogAndInCzech() throws {
        let data = try Data(contentsOf: Self.sources.appending(path: "Resources/Share.xcstrings"))
        let catalog = try JSONDecoder().decode(Catalog.self, from: data)
        #expect(catalog.sourceLanguage == "en")
        for (key, entry) in catalog.strings {
            let czech = try #require(entry.localizations["cs"]?.stringUnit, "\(key)")
            #expect(czech.state == "translated" && !czech.value.isEmpty)
        }
        var used: Set<String> = []
        for file in try FileManager.default.contentsOfDirectory(at: Self.sources, includingPropertiesForKeys: nil)
        where file.pathExtension == "swift" {
            for match in try String(contentsOf: file, encoding: .utf8).matches(of: /\.share\(\s*"([^"]+)"/) {
                used.insert(String(match.1).replacing(/\\\(.*\)/, with: "%lld"))
            }
        }
        #expect(used == Set(catalog.strings.keys))
        let messages = ShareModel.StopReason.allCases.map(\.message) + FileProblem.allCases.map(\.message)
        #expect(messages.allSatisfy { catalog.strings[$0.key] != nil })

        let unsupported = FileProblem.unsupportedType.message.key
        let czech = try #require(catalog.strings[unsupported]?.localizations["cs"]?.stringUnit.value)
        for type in FileType.all {
            #expect([unsupported, czech].allSatisfy { $0.lowercased().contains(type.extensions[0]) })
        }
    }
}
