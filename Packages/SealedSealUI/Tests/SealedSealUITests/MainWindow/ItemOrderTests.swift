import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The order of the items in a folder.
@MainActor @Suite struct ItemOrderTests {
    nonisolated private static func item(
        _ name: String, kind: EntryKind? = nil, size: Int64? = 10, added: TimeInterval = 0,
        original: TimeInterval? = nil,
        id: FileID = FileID()
    ) -> CatalogEntry {
        let kind = kind ?? CatalogCipher.kind(forFilename: name)
        return CatalogEntry(
            id: id, parentID: nil, name: name, kind: kind,
            layout: kind == .folder ? nil : size.map { ChunkLayout(chunkSize: 1024, plaintextLength: $0) },
            createdAt: Date(timeIntervalSince1970: added), modifiedAt: Date(timeIntervalSince1970: 9000),
            originalDate: original.map(Date.init(timeIntervalSince1970:)))
    }

    private func names(
        _ items: [CatalogEntry], _ criterion: ItemOrder.Criterion, ascending: Bool = true, language: String = "en"
    ) async -> [String] {
        let byName = await ItemOrder.byName(items.shuffled(), locale: Locale(identifier: language))
        return ItemOrder(criterion: criterion, isAscending: ascending).sorted(byName).map(\.name)
    }

    // MARK: Sorting

    /// The folders were created in the opposite order of their names.
    private let mixed = [
        item("b folder", kind: .folder, added: 1), item("a folder", kind: .folder, added: 2),
        item("big.txt", size: 3000, added: 50, original: 10),
        item("medium.jpg", size: 200, added: 30),
        item("small.pdf", size: 1, added: 40, original: 20),
    ]

    private nonisolated static let orders: [(ItemOrder, [String])] = [
        (
            ItemOrder(criterion: .name, isAscending: true),
            ["a folder", "b folder", "big.txt", "medium.jpg", "small.pdf"]
        ),
        (
            ItemOrder(criterion: .name, isAscending: false),
            ["b folder", "a folder", "small.pdf", "medium.jpg", "big.txt"]
        ),
        // The picture has only the date it was added.
        (
            ItemOrder(criterion: .date, isAscending: true),
            ["b folder", "a folder", "big.txt", "small.pdf", "medium.jpg"]
        ),
        (
            ItemOrder(criterion: .date, isAscending: false),
            ["a folder", "b folder", "medium.jpg", "small.pdf", "big.txt"]
        ),
        (
            ItemOrder(criterion: .size, isAscending: true),
            ["a folder", "b folder", "small.pdf", "medium.jpg", "big.txt"]
        ),
        (
            ItemOrder(criterion: .size, isAscending: false),
            ["a folder", "b folder", "big.txt", "medium.jpg", "small.pdf"]
        ),
        // PDF, Photo, Text
        (
            ItemOrder(criterion: .type, isAscending: true),
            ["a folder", "b folder", "small.pdf", "medium.jpg", "big.txt"]
        ),
        (
            ItemOrder(criterion: .type, isAscending: false),
            ["a folder", "b folder", "big.txt", "medium.jpg", "small.pdf"]
        ),
    ]

    @Test(arguments: orders)
    func everyOrderHasFoldersFirst(order: ItemOrder, expected: [String]) async {
        #expect(await names(mixed, order.criterion, ascending: order.isAscending) == expected)
    }

    @Test(arguments: ItemOrder.Criterion.allCases, [true, false])
    func equalItemsGoByNameAndThenByIdentifier(criterion: ItemOrder.Criterion, ascending: Bool) async {
        let twins = (0..<6).map { _ in Self.item("same.txt") }
        let items = twins + [Self.item("a.txt"), Self.item("z.txt")]
        let order = ItemOrder(criterion: criterion, isAscending: ascending)
        let first = order.sorted(await ItemOrder.byName(items)).map(\.id)
        for _ in 0..<5 {
            #expect(order.sorted(await ItemOrder.byName(items.shuffled())).map(\.id) == first)
        }
        var expected: [String] = ["a.txt"] + twins.map(\CatalogEntry.name) + ["z.txt"]
        if criterion == .name, !ascending { expected.reverse() }
        #expect(await names(items, criterion, ascending: ascending) == expected)
    }

    @Test func missingSizeIsLastInBothDirections() async {
        let items = [Self.item("a.txt", size: nil), Self.item("b.txt", size: 0), Self.item("c.txt", size: 5)]
        #expect(await names(items, .size) == ["b.txt", "c.txt", "a.txt"])
        #expect(await names(items, .size, ascending: false) == ["c.txt", "b.txt", "a.txt"])
    }

    /// Files without a viewer go by the same type the list shows.
    @Test func typesGoByTheirTitles() async {
        let items = ["d.zip", "c.mp3", "b.docx", "a.mov", "e.ZIP"].map { Self.item($0) }
        // Archive, Document, Sound, Video
        #expect(await names(items, .type) == ["d.zip", "e.ZIP", "b.docx", "c.mp3", "a.mov"])
    }

    @Test func namesCompareAsInFinder() async {
        let numbers = ["Photo 10.jpg", "photo 2.jpg", "Photo 1.jpg"].map { Self.item($0) }
        #expect(await names(numbers, .name) == ["Photo 1.jpg", "photo 2.jpg", "Photo 10.jpg"])

        let czech: [String] = [
            "Cibule", "Čaj", "Dům", "Hrad", "Chata", "Ivan", "Rys", "Řeka", "Zebra", "Žába",
        ]
        let items = czech.map { Self.item($0) }
        #expect(await names(items, .name, language: "cs") == czech)
        // In the language of the tests the same as the system function without a locale.
        let system = czech.sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        #expect(await ItemOrder.byName(items).map(\.name) == system)
    }

    @Test func largeFolderIsSorted() async {
        let extensions: [String] = ["jpg", "mov", "zip", "pdf", "txt"]
        let items: [CatalogEntry] = (0..<10_000).map { (number: Int) -> CatalogEntry in
            let shuffled: Int = number * 7919 % 10_000
            let size: Int = number * 31 % 5000
            let added: Int = number * 17 % 3000
            let name: String = "IMG_\(shuffled).\(extensions[number % 5])"
            return Self.item(name, size: Int64(size), added: TimeInterval(added))
        }
        let byName = await ItemOrder.byName(items)
        #expect(byName[9].name.hasPrefix("IMG_9."))
        for criterion in ItemOrder.Criterion.allCases {
            let sorted: [CatalogEntry] = ItemOrder(criterion: criterion, isAscending: false).sorted(byName)
            let ids: Set<FileID> = Set(sorted.map(\CatalogEntry.id))
            #expect(ids.count == items.count)
            guard criterion == .size else { continue }
            let sizes: [Int64] = sorted.compactMap(\CatalogEntry.layout?.plaintextLength)
            #expect(sizes == sizes.sorted(by: >))
        }
    }

    // MARK: The choice

    @Test func sameCriterionTurnsDirection() {
        let order = ItemOrder.standard
        #expect(order == ItemOrder(criterion: .name, isAscending: true))
        #expect(order.choosing(.name) == ItemOrder(criterion: .name, isAscending: false))
        #expect(order.choosing(.name).choosing(.name) == order)
        #expect(order.choosing(.type).isAscending)
        #expect(!order.choosing(.date).isAscending && !order.choosing(.size).isAscending)
    }

    @Test func choiceIsStored() {
        let defaults = MemoryDefaults()
        #expect(ItemOrder(from: defaults) == .standard)
        for criterion in ItemOrder.Criterion.allCases {
            for isAscending in [true, false] {
                let order = ItemOrder(criterion: criterion, isAscending: isAscending)
                order.store(in: defaults)
                #expect(ItemOrder(from: defaults) == order)
            }
        }
        for damaged: Any in ["", "name", "color ascending", "name up", 5] {
            defaults.set(damaged, forKey: "itemOrder")
            #expect(ItemOrder(from: defaults) == .standard)
        }
    }

    // MARK: The window

    private func makeVault() async throws -> InMemoryVaultService {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made-up password")
        for (name, size) in [("a.jpg", 20), ("b.jpg", 30), ("c.jpg", 10)] {
            _ = try await service.addFile(named: name, content: Data(count: size))
        }
        _ = try await service.createFolder(named: "Folder", in: nil)
        return service
    }

    @Test func browserKeepsChoiceForEveryFolderAndUnlock() async throws {
        let (service, defaults) = (try await makeVault(), MemoryDefaults())
        let browser = VaultBrowser(service: service, defaults: defaults, onLocked: {})
        await browser.reload()
        #expect(browser.items.map(\.name) == ["Folder", "a.jpg", "b.jpg", "c.jpg"])
        browser.sort(by: .size)
        #expect(browser.items.map(\.name) == ["Folder", "b.jpg", "a.jpg", "c.jpg"])
        await browser.go(to: .folder(browser.items[0].id))
        #expect(browser.order.criterion == .size)
        await browser.go(to: .folder(nil))
        #expect(browser.items.map(\.name) == ["Folder", "b.jpg", "a.jpg", "c.jpg"])

        let next = VaultBrowser(service: service, defaults: defaults, onLocked: {})
        await next.reload()
        #expect(next.items == browser.items)
        next.sort(by: .size)
        #expect(next.items.map(\.name) == ["Folder", "c.jpg", "a.jpg", "b.jpg"])
        next.close()
        next.sort(by: .name)
        #expect(next.items.isEmpty && ItemOrder(from: defaults).criterion == .size)
    }

    @Test func trashKeepsItsOrder() async throws {
        let (service, defaults) = (try await makeVault(), MemoryDefaults())
        let browser = VaultBrowser(service: service, defaults: defaults, onLocked: {})
        await browser.reload()
        browser.sort(by: .size)
        await browser.moveToTrash(browser.items.map(\.id))
        await browser.go(to: .trash)
        #expect(try await browser.items == service.trash())
        browser.sort(by: .name)
        #expect(browser.order.criterion == .size)
    }

    @Test func selectionFollowsOrderAndSurvivesChanges() async throws {
        let service = try await makeVault()
        let browser = VaultBrowser(service: service, defaults: MemoryDefaults(), onLocked: {})
        await browser.reload()
        browser.sort(by: .size)
        let ids = Dictionary(uniqueKeysWithValues: browser.items.map { ($0.name, $0.id) })
        browser.select(try #require(ids["b.jpg"]))
        browser.moveSelection(by: 1, extending: true)
        // Also what is dragged, shared and moved.
        #expect(browser.selectedItems.map(\.name) == ["b.jpg", "a.jpg"])

        // Another device has added one between them.
        _ = try await service.addFile(named: "new.jpg", content: Data(count: 25))
        await browser.reload()
        #expect(browser.items.map(\.name) == ["Folder", "b.jpg", "new.jpg", "a.jpg", "c.jpg"])
        #expect(browser.selectedItems.map(\.name) == ["b.jpg", "a.jpg"] && browser.cursor == ids["a.jpg"])
        browser.sort(by: .name)
        #expect(browser.selectedItems.map(\.name) == ["a.jpg", "b.jpg"] && browser.cursor == ids["a.jpg"])
        browser.moveSelection(by: -1)
        #expect(browser.selectedItems.map(\.name) == ["Folder"])
    }

    @Test func viewerPagesInShownOrder() async throws {
        let (service, defaults) = (try await makeVault(), MemoryDefaults())
        ItemOrder(criterion: .size, isAscending: false).store(in: defaults)
        await service.lock()
        let model = AppModel(
            service: service, sharingSource: SharingStub(), clipboard: RecoveryKeyClipboard(), defaults: defaults)
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw CocoaError(.featureUnsupported) }
        unlock.password = "made-up password"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { throw CocoaError(.featureUnsupported) }
        await browser.reload()
        await browser.open(try #require(browser.items.first { $0.name == "b.jpg" }).id)
        let viewer = try #require(model.viewer)
        var seen = [viewer.entry.name]
        while viewer.canShowPhoto(by: 1), seen.count < 5 {
            await viewer.showPhoto(by: 1)
            seen.append(viewer.entry.name)
        }
        #expect(seen == ["b.jpg", "a.jpg", "c.jpg"])
    }

    #if os(macOS)
    /// New items above what the user looks at must not push it away.
    @Test(arguments: [false, true]) func changedListKeepsItsPlace(isGrid: Bool) async throws {
        let vault = HookedVault(InMemoryVaultService())
        _ = try await vault.createVault(password: "made up")
        func photos(_ numbers: Range<Int>) -> [CatalogEntry] {
            numbers.map { Self.item("\($0).jpg", added: Double($0)) }
        }
        let old = photos(1000..<2000)
        await vault.setMadeUpItems(old, thumbnail: try ThumbnailTests.thumbnail())
        let browser = VaultBrowser(service: vault, defaults: MemoryDefaults(), onLocked: {})
        await browser.reload()
        let host = NSHostingView(
            rootView: MainWindowView(model: browser, layout: .constant(isGrid ? .grid : .list)))
        host.frame = CGRect(x: 0, y: 0, width: 900, height: 600)
        // Never shown; without a window a scroll view does not scroll.
        let window = NSWindow(contentRect: host.frame, styleMask: .borderless, backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }

        func isShown(_ id: FileID) -> Bool { browser.shownRows[id, default: 0] > 0 }
        try await waitUntil { isShown(old[0].id) }
        // At the top new items are seen.
        let early = photos(990..<1000)
        await vault.setMadeUpItems(early + old, thumbnail: try ThumbnailTests.thumbnail())
        await browser.reload()
        try await waitUntil { isShown(early[0].id) }

        let target = old[500].id
        browser.select(target)
        try await waitUntil { isShown(target) && !isShown(old[0].id) }
        await vault.setMadeUpItems(photos(0..<990) + early + old, thumbnail: try ThumbnailTests.thumbnail())
        await browser.reload()
        host.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(300))
        #expect(isShown(target) && !isShown(early[0].id) && browser.selection == [target])

        // The chosen item stays in sight also in another order.
        browser.sort(by: .date)
        try await waitUntil { isShown(target) && !isShown(old[400].id) }
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while !condition() {
            guard ContinuousClock.now < end else {
                Issue.record("Nothing happened in time")
                return
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }
    #endif
}
