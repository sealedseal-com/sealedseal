import Foundation
import Testing

@testable import SealedSealUI

/// Reads the string catalogs in the sources, so it covers every feature that adds one.
@Suite struct StringCatalogTests {
    private struct Catalog: Decodable {
        struct Entry: Decodable {
            let localizations: [String: Localization]?
            let shouldTranslate: Bool?
        }
        struct Localization: Decodable {
            let stringUnit: Unit?
            let variations: Variations?
        }
        struct Variations: Decodable { let plural: [String: Localization]? }
        struct Unit: Decodable { let state, value: String }
        let sourceLanguage: String
        let strings: [String: Entry]
    }

    private static var catalogs: [URL] {
        let package = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../..").standardized
        let resources = package.appending(path: "Sources/SealedSealUI/Resources")
        let files = try? FileManager.default.contentsOfDirectory(at: resources, includingPropertiesForKeys: nil)
        return (files ?? []).filter { $0.pathExtension == "xcstrings" }
    }

    @Test func everyTextIsInCzech() throws {
        #expect(!Self.catalogs.isEmpty)
        for url in Self.catalogs {
            let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
            #expect(catalog.sourceLanguage == "en")
            for (key, entry) in catalog.strings where entry.shouldTranslate != false {
                let czech = entry.localizations?["cs"]
                let plural = czech?.variations?.plural
                let units = [czech?.stringUnit].compactMap(\.self) + (plural?.values.compactMap(\.stringUnit) ?? [])
                #expect(!units.isEmpty, "\(url.lastPathComponent): \(key)")
                #expect(units.allSatisfy { $0.state == "translated" && !$0.value.isEmpty }, "\(key)")
                if let plural { #expect(Set(plural.keys).isSuperset(of: ["one", "few", "other"]), "\(key)") }
            }
        }
    }

    @Test func everyErrorHasMessageInCatalog() throws {
        let url = try #require(Self.catalogs.first { $0.lastPathComponent == "Errors.xcstrings" })
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
        let errors: [VaultError] = [
            .vaultNotFound, .vaultAlreadyExists, .wrongPassword, .wrongRecoveryKey, .vaultDamaged, .newerVersion,
            .locked, .diskFull, .unsupportedType, .notARegularFile, .sourceUnreadable, .sourceChanged, .itemNotFound,
            .notAFolder, .invalidName, .wouldCreateCycle, .contentNotLocal, .contentDamaged(chunk: 1), .invalidRange,
            .exportFailed, .storage(code: 13),
        ]
        for error in errors { #expect(catalog.strings[error.message.key] != nil, "\(error)") }
        #expect(Set(errors.map(\.message.key)) == Set(catalog.strings.keys))
    }
}
