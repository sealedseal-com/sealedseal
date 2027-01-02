#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The date in a row on iPhone and iPad. The Mac draws the small text with 12 points and iPhone with 13, so the widths
/// are smaller in the same ratio.
@MainActor @Suite struct ItemDateTests {
    nonisolated private static let languages = ["en", "cs"]
    /// Of a row on an iPhone with 375 points.
    private static let narrowPhone: CGFloat =
        (375 * 12 / 13 - 2 * (Theme.Metrics.narrowEdge - ListMetrics.selectionReach)).rounded(.down)
    private static let dates = [1_692_000_000, 1_552_000_000].map { Date(timeIntervalSince1970: $0) }
    private static let longStates: [ItemState] = [.notUploadedYet, .uploadingElsewhere(percent: 13)]

    private let service = InMemoryVaultService()
    private let browser: VaultBrowser

    init() async throws {
        _ = try await service.createVault(password: "made up")
        await service.setSynchronized(true)
        browser = VaultBrowser(service: service, defaults: MemoryDefaults(), onLocked: {})
    }

    private func addFile(_ state: ItemState) async throws -> CatalogEntry {
        let file = try await service.addFile(named: "a.mp4", content: Data(count: 3_100_000))
        await service.setState(state, of: file.id)
        await browser.loadStatus(of: file.id)
        try #require(browser.statuses[file.id]?.state == state)
        return file
    }

    private func row(_ entry: CatalogEntry, _ language: String, _ typeSize: DynamicTypeSize) -> some View {
        ItemRow(model: browser, entry: entry, isSelected: false)
            .environment(\.isTouch, true).environment(\.isNarrow, true).environment(\.dynamicTypeSize, typeSize)
            .environment(\.locale, Locale(identifier: language)).environment(\.colorScheme, .dark)
    }

    private func draw(
        _ entry: CatalogEntry, width: CGFloat = Self.narrowPhone, _ language: String,
        _ typeSize: DynamicTypeSize = .large
    ) throws -> Pixels {
        let view = row(entry, language, typeSize)
        let height = NSHostingController(rootView: view).sizeThatFits(in: CGSize(width: width, height: 1000)).height
        let host = NSHostingView(rootView: view.frame(width: width).background(.black))
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        return try Pixels(pointsOf: host)
    }

    /// Of the file, or of its deletion in the trash.
    private func with(_ date: Date?, _ entry: CatalogEntry) -> CatalogEntry {
        var entry = entry
        if browser.location == .trash { entry.trashedAt = date } else { entry.originalDate = date }
        return entry
    }

    /// Whether a row depends on the date, which also must not change its height.
    private func showsDate(
        _ entry: CatalogEntry, width: CGFloat = Self.narrowPhone, _ language: String,
        _ typeSize: DynamicTypeSize = .large
    ) throws -> Bool {
        let rows = try Self.dates.map { try draw(with($0, entry), width: width, language, typeSize) }
        #expect(rows[0].height == rows[1].height)
        return rows[0].all != rows[1].all
    }

    /// Whether the narrow row has everything the wide one has.
    private func showsAll(_ narrow: Pixels, in wide: Pixels) -> Bool {
        guard narrow.height == wide.height else { return false }
        return (0..<wide.height).allSatisfy { row in
            (0..<wide.width).allSatisfy { column in
                column < narrow.width
                    ? narrow[column, row].distance(to: wide[column, row]) < 0.1 : wide[column, row].luminance < 0.01
            }
        }
    }

    @Test(arguments: languages) func ordinaryStatusLeavesSpaceForDate(language: String) async throws {
        let states: [ItemState] = [
            .onDevice, .uploading(percent: 13), .waitingForUpload, .inCloudOnly, .partial(percent: 12),
        ]
        for state in states {
            let file = try await addFile(state)
            #expect(try showsDate(file, language), "\(state)")
            let dated = with(Self.dates[0], file)
            let isWhole = try showsAll(draw(dated, language), in: draw(dated, width: 900, language))
            #expect(isWhole, "\(state)")
        }
    }

    /// Whatever the width, the date is there whole beside a whole status, or the row is the same as without any date.
    @Test(arguments: languages) func dateGivesWayToStatus(language: String) async throws {
        // Only in the trash an item may have no date.
        await browser.go(to: .trash)
        for state in Self.longStates + [.onDevice] {
            let file = try await addFile(state)
            let (dated, undated) = (with(Self.dates[0], file), with(nil, file))
            let wide = try draw(dated, width: 900, language)
            var shown: [Bool] = []
            for width in stride(from: CGFloat(200), through: 520, by: 20) {
                let (drawn, without) = (
                    try draw(dated, width: width, language), try draw(undated, width: width, language)
                )
                let isSame = drawn.all == without.all
                let isWhole = showsAll(drawn, in: wide)
                #expect(drawn.height == without.height && isSame != isWhole, "\(state), \(width)")
                shown.append(!isSame)
            }
            // Once it fits, it stays in every wider row.
            #expect(shown.first == false && shown.last == true && shown == shown.sorted { !$0 && $1 }, "\(state)")
        }
    }

    @Test(arguments: languages) func longStatusHasRowForItself(language: String) async throws {
        for state in Self.longStates {
            let file = try await addFile(state)
            #expect(try !showsDate(file, language), "\(state)")
        }
    }

    @Test(arguments: languages) func largeTextHasNoDate(language: String) async throws {
        let file = try await addFile(.onDevice)
        for size in [DynamicTypeSize.accessibility1, .accessibility5] {
            #expect(try !showsDate(file, language, size), "\(size)")
        }
        #expect(try showsDate(file, language, .xxxLarge))
    }

    @Test(arguments: languages) func fileWithoutDateHasThatOfAdding(language: String) async throws {
        let file = try await addFile(.onDevice)
        #expect(try draw(with(nil, file), language).all == draw(with(file.createdAt, file), language).all)
    }

    @Test(arguments: languages) func trashHasDateOfDeletion(language: String) async throws {
        var file = try await addFile(.onDevice)
        await browser.go(to: .trash)
        #expect(try showsDate(file, language))
        // The date of the file is not there.
        file = with(Self.dates[0], file)
        let old = try draw(file, language)
        file.originalDate = Self.dates[1]
        #expect(try draw(file, language).all == old.all)
    }

    @Test(arguments: languages) func folderHasNoDate(language: String) async throws {
        let folder = try await service.createFolder(named: "a", in: nil)
        await browser.reload()
        for place in [VaultLocation.folder(nil), .trash] {
            await browser.go(to: place)
            let rows = try Self.dates.map { date in
                let item = CatalogEntry(
                    id: folder.id, parentID: nil, name: "a", kind: .folder, layout: nil, createdAt: date,
                    modifiedAt: date, trashedAt: date)
                return try draw(item, language).all
            }
            #expect(rows[0] == rows[1])
        }
    }
}

/// In that suite, because the switch for the elements of VoiceOver is one for the whole process and it runs its tests one
/// after another.
extension FolderNavigationTests {
    @Test func rowOfPhoneReadsDate() async throws {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made up")
        await service.setSynchronized(true)
        let browser = VaultBrowser(service: service, defaults: MemoryDefaults(), onLocked: {})
        let date = Date(timeIntervalSince1970: 1_692_000_000)
        let short = CatalogEntry.shortDate(date, in: Locale(identifier: "en"))
        func spoken(_ state: ItemState, trashedAt: Date? = nil) async throws -> String {
            var file = try await service.addFile(named: "a.mp4", content: Data(count: 1000), originalDate: date)
            await service.setState(state, of: file.id)
            await browser.loadStatus(of: file.id)
            file.trashedAt = trashedAt
            // Combined as in the list.
            let row = ItemRow(model: browser, entry: file, isSelected: false).accessibilityElement(children: .combine)
                .environment(\.isTouch, true).environment(\.locale, Locale(identifier: "en"))
            let window = NSWindow(
                contentRect: CGRect(x: 0, y: 0, width: 330, height: 60), styleMask: .borderless, backing: .buffered,
                defer: true)
            window.isReleasedWhenClosed = false
            defer { window.close() }
            let host = NSHostingView(rootView: row.frame(width: 330, height: 60))
            window.contentView = host
            host.layoutSubtreeIfNeeded()
            return texts(in: host).joined(separator: ", ")
        }
        let whole = try await spoken(.onDevice)
        #expect(whole.contains(short) && !whole.contains("Deleted"), "\(whole)")
        // A date that is not shown is not read either.
        let long = try await spoken(.uploadingElsewhere(percent: 13))
        #expect(long.contains("Uploading") && !long.contains("2023"), "\(long)")
        await browser.go(to: .trash)
        let deleted = try await spoken(.onDevice, trashedAt: date)
        #expect(deleted.contains("Deleted on \(short)"), "\(deleted)")
    }

    /// The labels and the values of everything in the view.
    private func texts(in object: Any) -> [String] {
        guard let element = AccessibleElement(object) else { return [] }
        return element.names + [element.value as? String].compactMap(\.self) + element.children.flatMap(texts)
    }
}
#endif
