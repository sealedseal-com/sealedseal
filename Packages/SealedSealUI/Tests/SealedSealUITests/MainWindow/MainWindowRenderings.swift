#if os(macOS)
import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Synchronization
import Testing

@testable import SealedSealUI

/// Images of the main window for a comparison with `docs/screens/mac-file-list.png`; see `OffscreenRenderer`.
@MainActor @Suite(.enabled(if: OffscreenRenderer.directory != nil))
struct MainWindowRenderings {
    @Test func folderWithItems() async throws {
        let (service, browser) = try await makeVault()
        let documents = try await service.createFolder(named: "Dokumenty", in: nil).id
        let contracts = try await service.createFolder(named: "Smlouvy", in: documents).id
        for name in ["Fotky", "Videa"] { _ = try await service.createFolder(named: name, in: nil) }
        _ = try await service.createFolder(named: "Doklady", in: documents)
        let year = try await service.createFolder(named: "2025", in: contracts).id
        for number in 1...12 { try await service.addFile(named: "\(number).txt", content: Data([1]), into: year) }
        let files = [
            ("najem-byt.pdf", 1_200_000), ("predavaci-protokol-01.heic", 3_400_000), ("predani-bytu.mov", 9_100_000),
            ("poznamky-k-jednani.txt", 4_000), ("kupni-smlouva-auto.pdf", 860_000),
            ("rozpocet.xlsx", 48_000), ("nahravka.m4a", 2_300_000), ("zaloha.zip", 7_500_000), ("klic", 300),
        ]
        for (name, size) in files {
            try await service.addFile(named: name, content: Data(count: size), into: contracts)
        }
        await browser.go(to: .folder(contracts))
        // The text and one PDF have none.
        var pictured: [FileID] = []
        for (number, name) in ["predavaci-protokol-01.heic", "predani-bytu.mov", "najem-byt.pdf"].enumerated() {
            let isPage = name.hasSuffix("pdf")
            let picture = try ThumbnailTests.thumbnail(
                width: isPage ? 362 : 512, height: isPage ? 512 : 340, shift: number)
            let id = try #require(browser.items.first { $0.name == name }).id
            await service.setThumbnail(picture, of: id)
            pictured.append(id)
        }
        let lease = try #require(browser.items.first { $0.name == "najem-byt.pdf" })
        let video = try #require(browser.items.first { $0.kind == .video })
        browser.select(lease.id)
        await service.setState(.missing, of: video.id)
        try await OffscreenRenderer.render(
            MainWindowView(model: browser, layout: .constant(.list)).environment(AutoLock {}), named: "main-1-list")
        for (name, layout) in [("list", MainWindowView.ItemLayout.list), ("grid", .grid)] {
            try await OffscreenRenderer.render(
                MainWindowView(model: browser, layout: .constant(layout)).environment(AutoLock {}),
                named: "main-2-narrow-\(name)", size: CGSize(width: 860, height: 720)
            ) {
                pictured.allSatisfy { browser.thumbnails.cached($0, layout == .list ? .row : .tile) != nil }
            }
        }
        for (name, text) in [("found", "ov"), ("nothing", "made up")] {
            browser.search(for: text)
            await browser.indexing?.value
            for (name, layout) in [("\(name)-list", MainWindowView.ItemLayout.list), ("\(name)-grid", .grid)] {
                try await OffscreenRenderer.render(
                    MainWindowView(model: browser, layout: .constant(layout)), named: "main-10-\(name)",
                    size: CGSize(width: 860, height: 720))
            }
        }
        browser.endSearch()
        browser.importProgress = ImportProgress(
            fileName: "vypis-z-uctu.pdf", finishedFiles: 1, totalFiles: 3, fraction: 0.5)
        let grid = MainWindowView(model: browser, layout: .constant(.grid))
        try await OffscreenRenderer.render(grid, named: "main-2-grid", size: CGSize(width: 860, height: 720))

        let move = MoveSheet(folders: browser.moveDestinations(for: [year])) { _ in }
        try await OffscreenRenderer.render(move, named: "main-3-move", size: CGSize(width: 400, height: 440))
        let rename = NameSheet(title: .mainWindow("Rename"), action: .mainWindow("Rename"), name: lease.name) { _ in }
        try await OffscreenRenderer.render(rename, named: "main-3-rename", size: CGSize(width: 400, height: 200))
        let outcome = ImportOutcome(
            originals: [
                ImportedOriginal(url: URL(filePath: "/a.pdf")), ImportedOriginal(url: URL(filePath: "/b.pdf")),
            ],
            failures: [
                ImportFailure(fileName: "Aplikace.app", error: .notARegularFile),
                ImportFailure(fileName: "video.mov", error: .diskFull),
            ],
            folders: [
                ImportedFolder(
                    original: ImportedOriginal(url: URL(filePath: "/Dovolená")),
                    tree: ImportNode(url: URL(filePath: "/Dovolená"), path: "Dovolená", content: .folder([])),
                    state: .incomplete)
            ])
        try await OffscreenRenderer.render(
            ImportOutcomeView(model: browser, outcome: outcome), named: "main-4-import",
            size: CGSize(width: 480, height: 500))
    }

    /// The smallest window with the row of the actions.
    @Test func actionRow() async throws {
        let (service, browser) = try await makeVault()
        await service.setSynchronized(true)
        _ = try await service.createFolder(named: "Smlouvy", in: nil)
        let files = [("najem-bytu.pdf", 1_200_000), ("predani-bytu.pdf", 3_400_000), ("rozpocet.xlsx", 48_000)]
        for (name, size) in files {
            try await service.addFile(named: name, content: Data(count: size), into: nil)
        }
        await browser.reload()
        func render(_ name: String, _ layout: MainWindowView.ItemLayout = .list) async throws {
            try await OffscreenRenderer.render(
                MainWindowView(model: browser, layout: .constant(layout)).environment(AutoLock {}),
                named: "main-11-row-\(name)", size: CGSize(width: 860, height: 720)
            ) { browser.statuses.count >= browser.items.count }
        }
        try await render("nothing")
        browser.select(browser.items[1].id)
        try await render("one")
        browser.startSelecting()
        browser.select(browser.items[2].id, .toggle)
        try await render("selecting")
        try await render("selecting-grid", .grid)
        await browser.moveToTrash(browser.selectedItems.map(\.id))
        await browser.go(to: .trash)
        browser.select(browser.items[0].id)
        try await render("trash")
    }

    /// The columns of the list in the narrowest, a middle and a wide window, with and without the marks.
    @Test func columns() async throws {
        let now = Mutex(Date(timeIntervalSince1970: 1_700_000_000))
        let (service, browser) = try await makeVault(now: { now.withLock { $0 } })
        try await Self.addStates(to: service)
        _ = try await service.createFolder(named: "Smlouvy a dokumenty k bytu v Brně", in: nil)
        let elsewhere = try await service.addFile(
            named: "najem-byt-s-dodatkem-2026.pdf", content: Data(count: 1_200_000))
        await service.setState(.uploadingElsewhere(percent: 13), of: elsewhere.id)
        await browser.reload()
        for isSelecting in [false, true] {
            if isSelecting { browser.startSelecting() }
            for width in [860, 1000, 1280] {
                try await OffscreenRenderer.render(
                    MainWindowView(model: browser, layout: .constant(.list)).environment(AutoLock {}),
                    named: "main-12-columns-\(width)\(isSelecting ? "-selecting" : "")",
                    size: CGSize(width: width, height: 720)
                ) { browser.statuses.count >= browser.items.count }
            }
        }
        browser.sort(by: .date)
        browser.endSelecting()
        for id in [elsewhere.id] + browser.items.prefix(3).map(\.id) {
            now.withLock { $0 += 40 * 86_400 }
            await browser.moveToTrash([id])
        }
        for (name, location, width) in [
            ("date", VaultLocation.folder(nil), 1280), ("trash", .trash, 1280), ("trash-narrow", .trash, 860),
        ] {
            await browser.go(to: location)
            try await OffscreenRenderer.render(
                MainWindowView(model: browser, layout: .constant(.list)).environment(AutoLock {}),
                named: "main-12-columns-\(name)", size: CGSize(width: width, height: 720))
        }
    }

    @Test func emptyStates() async throws {
        let (service, browser) = try await makeVault()
        await browser.reload()
        try await OffscreenRenderer.render(
            MainWindowView(model: browser, layout: .constant(.list)), named: "main-5-empty")
        await browser.go(to: .trash)
        try await OffscreenRenderer.render(
            MainWindowView(model: browser, layout: .constant(.list)), named: "main-6-trash")
        let file = try await service.addFile(named: "a.txt", content: Data(count: 10), into: nil).id
        await browser.moveToTrash([file])
        browser.emptyTrashProgress = EmptyTrashProgress(finished: 1, total: 3)
        try await OffscreenRenderer.render(
            MainWindowView(model: browser, layout: .constant(.list)), named: "main-6-emptying")
        browser.emptyTrashProgress = nil
        await service.setFailure(.storage(code: 11), for: .children)
        await browser.go(to: .folder(nil))
        browser.problem = nil
        try await OffscreenRenderer.render(
            MainWindowView(model: browser, layout: .constant(.list)), named: "main-7-failed")
    }

    @Test func statesOfSync() async throws {
        let (service, browser) = try await makeVault()
        try await Self.addStates(to: service)
        await browser.reload()
        for (name, layout) in [("list", MainWindowView.ItemLayout.list), ("grid", .grid)] {
            try await OffscreenRenderer.render(
                MainWindowView(model: browser, layout: .constant(layout)), named: "main-8-states-\(name)"
            ) { browser.statuses.count == browser.items.count }
        }
        let file = try #require(browser.items.first { $0.name.hasPrefix("7") })
        // A viewer is closed when its picture is done.
        for language in ["en", "cs"] {
            let viewer = ViewerModel(
                service: service, entry: file, folderItems: [], folderName: nil, onClose: {}, onLocked: {})
            try await OffscreenRenderer.render(
                ViewerView(model: viewer), named: "main-9-viewer", size: CGSize(width: 860, height: 300),
                languages: [language]
            ) { viewer.modeChoice != nil }
        }
    }

    /// A file for every row of the table of the states, numbered like the table.
    static func addStates(to service: InMemoryVaultService) async throws {
        await service.setSynchronized(true)
        let states: [(Int, ItemState)] = [
            (1, .missing), (2, .uploading(percent: 43)), (3, .waitingForUpload), (5, .notUploadedYet),
            (6, .downloading(percent: 58)), (7, .onDevice), (8, .onDevice), (9, .partial(percent: 12)),
            (10, .inCloudOnly),
        ]
        for (number, state) in states {
            let file = try await service.addFile(named: "\(number)-smlouva.txt", content: Data("made up".utf8))
            await service.setState(state, of: file.id)
            // The mode is also next to the text of another state.
            if [6, 7].contains(number) { try await service.setMode(.alwaysOffline, of: file.id) }
            if number == 3 { try await service.setMode(.alwaysOnline, of: file.id) }
            await service.setState(state, of: file.id)
        }
    }

    private func makeVault(
        now: @escaping @Sendable () -> Date = { Date() }
    ) async throws -> (InMemoryVaultService, VaultBrowser) {
        let service = InMemoryVaultService(chunkSize: 1 << 20, now: now)
        _ = try await service.createVault(password: "made-up password")
        return (service, VaultBrowser(service: service, defaults: MemoryDefaults(), onLocked: {}))
    }
}
#endif
