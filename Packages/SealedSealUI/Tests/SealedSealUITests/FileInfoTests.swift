#if os(macOS)
import AppKit
import SealedSealCore
import SwiftUI
import Testing

@testable import SealedSealUI

/// The line with what is known about an open file.
@MainActor @Suite struct FileInfoTests {
    nonisolated private static let languages = ["en", "cs"]
    nonisolated private static let taken = Date(timeIntervalSince1970: 1_692_000_000)
    private static let added = Date(timeIntervalSince1970: 1_798_800_000)

    private func entry(_ original: Date?) -> CatalogEntry {
        CatalogEntry(
            id: FileID(), parentID: nil, name: "IMG_0412.heic", kind: .photo,
            layout: ChunkLayout(chunkSize: 1 << 20, plaintextLength: 3_100_000), createdAt: Self.added,
            modifiedAt: Self.added, originalDate: original)
    }

    private func size(_ view: some View, _ language: String, width: CGFloat = 1000) -> CGSize {
        let view = view.font(Theme.Fonts.caption).environment(\.locale, Locale(identifier: language))
        return NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 1000))
    }

    /// Everything, the same closer together, and then without the date of adding, the type and the date of the file.
    @Test(arguments: languages, [nil, taken]) func whatDoesNotFitIsLeftOutInOrder(
        language: String, original: Date?
    ) throws {
        let format = Date.FormatStyle.dateTime.day().month().year()
        func width(_ text: Text) -> CGFloat { size(text, language).width }
        let bytes = width(Text(3_100_000, format: .byteCount(style: .file)))
        let type = width(Text(verbatim: "HEIC"))
        let date = original.map { width(Text(.viewers("Date \($0, format: format)"))) }
        let added = width(Text(.viewers("Added \(Self.added, format: format)")))
        func line(_ parts: [CGFloat?], _ spacing: CGFloat = 20) -> CGFloat {
            let parts = parts.compactMap(\.self)
            return parts.reduce(0, +) + spacing * CGFloat(parts.count - 1)
        }
        let lines = [
            line([bytes, type, date, added]), line([bytes, type, date, added], 12), line([bytes, type, date]),
            line([bytes, date]), bytes, 0,
        ]
        let info = FileInfo(entry: entry(original))
        let height = size(Text(verbatim: "A"), language).height
        for space in stride(from: CGFloat(10), through: 500, by: 7) {
            let shown = size(info, language, width: space)
            let expected = try #require(lines.first { $0 <= space })
            #expect(abs(shown.width - expected) <= 1, "\(space)")
            #expect(shown.height == (expected == 0 ? 0 : height), "\(space)")
        }
    }

    /// The Mac draws the text with 12 points, iPhone with 13.
    @Test(arguments: languages) func everythingFitsNarrowPhone(language: String) throws {
        let space = ((375 - 2 * 12) * 12 / 13.0).rounded(.down)
        let whole = size(FileInfo(entry: entry(Self.taken)), language).width
        // Closer together by 8 points in three places.
        #expect(abs(size(FileInfo(entry: entry(Self.taken)), language, width: space).width - (whole - 24)) <= 1)
    }

    @Test func dateIsNamedInBothLanguages() throws {
        let text = LocalizedStringResource.viewers("Date \("14. 8. 2023")")
        #expect(try StringCatalogTests.text(text, in: "en", argument: "14. 8. 2023") == "Date 14. 8. 2023")
        #expect(try StringCatalogTests.text(text, in: "cs", argument: "14. 8. 2023") == "Datum 14. 8. 2023")
    }
}
#endif
