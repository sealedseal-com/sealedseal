import Foundation
import SealedSealCore
import Testing

@testable import SealedSealUI

/// Reads the string catalogs in the sources, so it covers every feature that adds one.
@Suite struct StringCatalogTests {
    struct Catalog: Decodable {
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

    /// The text as the user sees it, with `argument` in the place of a number or a text. From the sources, because
    /// packages built by Xcode 26 have no compiled catalogs, so the system finds only the English keys there.
    static func text(
        _ resource: LocalizedStringResource, in language: String, argument: String = "", count: Int? = nil
    ) throws -> String {
        let url = try #require(catalogs.first { $0.lastPathComponent == "\(resource.table ?? "").xcstrings" })
        let catalog = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url))
        let entry = try #require(catalog.strings[resource.key])
        var text = language == catalog.sourceLanguage ? resource.key : nil
        if let localization = entry.localizations?[language] {
            let isFew = language == "cs" && count.map((2...4).contains) == true
            let form = count == 1 ? "one" : isFew ? "few" : "other"
            text = (localization.variations?.plural?[form] ?? localization).stringUnit?.value
        }
        return try #require(text).replacing(/%(lld|@)/, with: argument)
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
        let errors: [VaultError] =
            [
                .vaultNotFound, .vaultAlreadyExists, .wrongPassword, .wrongRecoveryKey, .vaultDamaged, .newerVersion,
                .locked, .diskFull, .unsupportedType, .notARegularFile, .sourceUnreadable, .sourceChanged,
                .itemNotFound,
                .notAFolder, .invalidName, .wouldCreateCycle, .contentNotLocal, .contentDamaged(chunk: 1),
                .invalidRange,
                .exportFailed, .storage(code: 13), .inUse, .sharing, .biometricsUnavailable, .biometricsCancelled,
                .biometricsNotRecognized, .sourceDownloadFailed, .importInterrupted, .notAvailableOffline,
                .noCloudAccount, .cloudUnavailable, .cloudVaultNotFound, .cloudVaultExists, .cloud(code: 1),
                .keysChangedElsewhere,
                .notInCloudYet(files: 1), .cloudNotChecked, .pinnedByFolder(FileID()), .catalogIncomplete,
            ] + BiometricLoss.allCases.map { .biometricKeyLost($0) }
        for error in errors { #expect(catalog.strings[error.message.key] != nil, "\(error)") }
        #expect(Set(errors.map(\.message.key)) == Set(catalog.strings.keys))
    }

    /// `.setup("…")` in the code must be in `Setup.xcstrings` and the other way round.
    @Test(arguments: ["Common", "MainWindow", "Settings", "Setup", "Sharing", "Sync", "Viewers"])
    func codeAndCatalogAgree(table: String) throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/SealedSealUI").standardized
        let url = try #require(Self.catalogs.first { $0.lastPathComponent == "\(table).xcstrings" })
        let keys = try JSONDecoder().decode(Catalog.self, from: Data(contentsOf: url)).strings.keys
        let call = try Regex<(Substring, Substring)>(
            "\\.\(table.prefix(1).lowercased() + table.dropFirst())\\(\\s*\"([^\"]+)\"")
        let files = FileManager.default.enumerator(at: sources, includingPropertiesForKeys: nil)
        var used: Set<String> = []
        while let file = files?.nextObject() as? URL {
            guard file.pathExtension == "swift" else { continue }
            for match in try String(contentsOf: file, encoding: .utf8).matches(of: call) {
                used.insert(String(match.1).replacing(/\\\([^)]*\)/, with: "%"))
            }
        }
        let known = Set(keys.map { $0.replacing(/%(lld|@)/, with: "%") })
        #expect(used.subtracting(known).isEmpty)
        if table != "Common" { #expect(known.subtracting(used).isEmpty) }
    }
}
