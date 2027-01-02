#if os(macOS)
import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// Images of the screens of iPhone and iPad; see `OffscreenRenderer`.
///
/// The Mac draws the text with 13 points, iPhone with 17 and in the largest size with 53. The widths are smaller in the
/// same ratio, so that lines break about as on the device: 300 points for iPhone, 130 for the largest text on it.
@MainActor @Suite(.enabled(if: OffscreenRenderer.directory != nil))
struct TouchRenderings {
    private struct Screen {
        let name: String
        let size: CGSize
        let isNarrow: Bool
        var isLow = false
    }

    private static let screens = [
        Screen(name: "iphone", size: CGSize(width: 300, height: 640), isNarrow: true),
        Screen(name: "large-text", size: CGSize(width: 130, height: 640), isNarrow: true),
        Screen(name: "ipad", size: CGSize(width: 820, height: 1000), isNarrow: false),
        // The smallest iPhone, 667 × 375, once with the lower height and once with the real size.
        Screen(name: "landscape-small", size: CGSize(width: 520, height: 300), isNarrow: true, isLow: true),
        Screen(name: "landscape", size: CGSize(width: 667, height: 375), isNarrow: true, isLow: true),
    ]

    private func render(_ view: some View, named name: String) async throws {
        for screen in Self.screens {
            try await OffscreenRenderer.render(
                view.environment(\.isTouch, true).environment(\.isNarrow, screen.isNarrow)
                    .environment(\.horizontalSizeClass, screen.isNarrow ? .compact : .regular)
                    .environment(\.verticalSizeClass, screen.isLow ? .compact : .regular)
                    .environment(\.dynamicTypeSize, screen.name == "large-text" ? .accessibility5 : .large),
                named: "\(screen.name)-\(name)", size: screen.size, languages: ["cs"])
        }
    }

    @Test func screensBeforeUnlocking() async throws {
        let model = AppModel(service: InMemoryVaultService())
        await model.start()
        let view = RootView(model: model)
        try await render(view, named: "1-setup")
        guard case .setup(let setup) = model.phase else { return }
        setup.newPassword.password = "made up password"
        setup.newPassword.confirmation = "made up password"
        await setup.submit()
        try await render(view, named: "2-recovery-key")
        await model.lock()
        guard case .recoveryKey(let recoveryKey) = model.phase else { return }
        recoveryKey.isWrittenDown = true
        recoveryKey.confirm()
        guard case .locked(let unlock) = model.phase else { return }
        unlock.password = "wrong"
        await unlock.submit()
        try await render(view, named: "3-locked")
        unlock.forgotPassword()
        guard case .recovery(let recovery) = model.phase else { return }
        recovery.keyText = String(repeating: "7KQ2-", count: 14)
        try await render(view, named: "4-recovery")
        model.isCovered = true
        try await render(view, named: "5-covered")
    }

    @Test func joining() async throws {
        let service = InMemoryVaultService()
        await service.setCloudVault(.unknown)
        let model = AppModel(service: service)
        await model.start()
        let view = RootView(model: model)
        try await render(view, named: "8-cloud-unknown")
        await service.setCloudVault(.found, password: "made up password")
        await model.start()
        guard case .join(let join) = model.phase else { return }
        join.password = "wrong"
        await join.submit()
        try await render(view, named: "9-join")
    }

    @Test func settings() async throws {
        let service = InMemoryVaultService(password: "made up password")
        await service.damageRecoveryPart()
        let model = AppModel(service: service)
        await model.start()
        guard case .locked(let unlock) = model.phase else { return }
        unlock.password = "made up password"
        await unlock.submit()
        await model.keys.checkRecoveryKey()
        let defaults = MemoryDefaults()
        let lock = BackgroundLock(model: model, defaults: defaults)
        model.autoLock = AutoLock(defaults: defaults, onExpire: {})
        let view = RootView(model: model).environment(lock)
        try await render(view, named: "settings-1-banner")
        model.openSettings()
        try await render(view, named: "settings-2-damaged")
        lock.minutes = 5
        model.keys.startPasswordChange()
        guard case .passwordChange(let form) = model.keys.screen else { return }
        form.currentPassword = "wrong"
        form.newPassword.password = "another password"
        form.newPassword.confirmation = "another password"
        await form.submit()
        try await render(view, named: "settings-3-password")
        form.currentPassword = "made up password"
        await form.submit()
        try await render(view, named: "settings-4-changed")
        model.keys.startRecoveryKeyRequest()
        try await render(view, named: "settings-5-request")
        guard case .recoveryKeyRequest(let request) = model.keys.screen else { return }
        request.password = "another password"
        await request.submit()
        await model.lock()
        try await render(view, named: "settings-6-key")
    }

    @Test func statesOfSync() async throws {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made up")
        try await MainWindowRenderings.addStates(to: service)
        let browser = VaultBrowser(service: service, onOpenFile: { _ in }, onLocked: {})
        await browser.reload()
        for (name, layout) in [("8-states-list", MainWindowView.ItemLayout.list), ("8-states-grid", .grid)] {
            try await render(MainWindowView(model: browser, layout: .constant(layout), onSettings: {}), named: name)
        }
        let file = try #require(browser.items.first { $0.name.hasPrefix("7") })
        let viewer = ViewerModel(
            service: service, entry: file, folderItems: [], folderName: nil, onClose: {}, onLocked: {})
        try await OffscreenRenderer.render(
            ViewerView(model: viewer).environment(\.isTouch, true).environment(\.isNarrow, true),
            named: "iphone-9-viewer", size: Self.screens[0].size, languages: ["cs"]
        ) { viewer.modeChoice != nil }
    }

    /// The bar at the bottom in both languages.
    @Test func actionBar() async throws {
        let service = InMemoryVaultService(password: "made up")
        try await service.unlock(password: "made up")
        await service.setSynchronized(true)
        for name in ["Dovolená", "Doklady"] { _ = try await service.createFolder(named: name, in: nil) }
        for name in ["IMG_0412.heic", "IMG_0413.heic", "video.mp4"] {
            let id = try await service.addFile(named: name, content: Data(count: 3_100_000), into: nil).id
            await service.setThumbnail(try ThumbnailTests.thumbnail(), of: id)
        }
        let browser = VaultBrowser(service: service, onOpenFile: { _ in }, onLocked: {})
        await browser.reload()
        let folder = FileManager.default.testDirectory.appending(path: UUID().uuidString)
        let view = MainWindowView(model: browser, layout: .constant(.list), onSettings: {})
            .environment(ShareOut(service: service, copies: ReadableCopies(folder: folder)))
            .environment(\.isTouch, true).environment(\.isNarrow, true)
        func render(_ name: String) async throws {
            try await OffscreenRenderer.render(view, named: "iphone-12-\(name)", size: Self.screens[0].size) {
                browser.items.allSatisfy { browser.statuses[$0.id] != nil || browser.location == .trash }
            }
        }
        try await render("bar")
        browser.startSelecting()
        try await render("bar-selecting-nothing")
        let files = browser.items.filter { $0.kind != .folder }.map(\.id)
        for id in files.prefix(2) { browser.select(id, .toggle) }
        try await render("bar-selecting")
        await browser.moveToTrash(files)
        await browser.go(to: .trash)
        try await render("bar-trash")
        browser.startSelecting(with: files[0])
        try await render("bar-trash-selecting")
    }

    @Test func sharingOut() async throws {
        let service = InMemoryVaultService(password: "made up")
        try await service.unlock(password: "made up")
        let file = try await service.addFile(named: "a.txt", content: Data(count: 10))
        let hooked = HookedVault(service)
        let (released, release) = AsyncStream.makeStream(of: Void.self)
        await hooked.setDuringExport { _, _, progress in
            progress(.downloading(0.4))
            for await _ in released {}
        }
        let folder = FileManager.default.testDirectory.appending(path: UUID().uuidString)
        let model = ShareOut(service: hooked, copies: ReadableCopies(folder: folder))
        let task = model.confirm([file, file])
        try await render(Theme.Colors.background.modifier(ShareOutPresentation(model: model)), named: "sharing-out")
        model.cancelPreparation()
        release.finish()
        await task?.value
    }

    @Test func folderAndViewers() async throws {
        let service = InMemoryVaultService(password: "made up", chunkSize: 4 << 20)
        let model = AppModel(service: service)
        await model.start()
        guard case .locked(let unlock) = model.phase else { return }
        unlock.password = "made up"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { return }
        let taken = Date(timeIntervalSince1970: 1_692_000_000)
        let documents = try await service.createFolder(named: "Dokumenty", in: nil).id
        _ = try await service.createFolder(named: "Smlouvy", in: documents)
        try await service.addFile(
            named: "1.jpg", content: ViewerContentTests.photo(), into: documents, originalDate: taken)
        try await service.addFile(
            named: "2.jpg", content: ViewerContentTests.photo(), into: documents, originalDate: taken)
        let pages = ["Made up contract", "Second page"]
        let pdf = "predavaci-protokol-k-bytu-v-prvnim-patre.pdf"
        try await service.addFile(
            named: pdf, content: ViewerTests.pdf(pages: pages), into: documents, originalDate: taken)
        try await service.addFile(
            named: "4.txt", content: Data("Příliš žluťoučký kůň".utf8), into: documents, originalDate: taken)
        try await service.addFile(
            named: "5.mov", content: await VideoViewerTests.video.value, into: documents, originalDate: taken)
        try await service.addFile(
            named: "6-zaloha.zip", content: Data(count: 48_000), into: documents, originalDate: taken)
        await browser.go(to: .folder(documents))
        for (number, entry) in browser.items.enumerated() where ![.folder, .text, .other].contains(entry.kind) {
            let isPage = entry.kind == .pdf
            await service.setThumbnail(
                try ThumbnailTests.thumbnail(width: isPage ? 362 : 512, height: isPage ? 512 : 340, shift: number),
                of: entry.id)
        }
        for (name, layout) in [("6-list", MainWindowView.ItemLayout.list), ("7-grid", .grid)] {
            try await render(MainWindowView(model: browser, layout: .constant(layout), onSettings: {}), named: name)
        }
        browser.openSearch()
        try await render(MainWindowView(model: browser, layout: .constant(.list)), named: "11-search")
        browser.search(for: "m")
        await browser.indexing?.value
        for (name, layout) in [("11-found-list", MainWindowView.ItemLayout.list), ("11-found-grid", .grid)] {
            try await render(MainWindowView(model: browser, layout: .constant(layout)), named: name)
        }
        browser.endSearch()
        browser.startSelecting()
        for entry in browser.items.prefix(3) { browser.select(entry.id, .toggle) }
        for (name, layout) in [("10-selecting-list", MainWindowView.ItemLayout.list), ("10-selecting-grid", .grid)] {
            try await render(MainWindowView(model: browser, layout: .constant(layout), onSettings: {}), named: name)
        }
        browser.endSelecting()
        let folder = FileManager.default.testDirectory.appending(path: UUID().uuidString)
        let shareOut = ShareOut(service: service, copies: ReadableCopies(folder: folder))
        for entry in browser.items where entry.kind != .folder {
            // The buttons do not grow with the text, so the narrowest picture would say nothing here.
            for screen in Self.screens where screen.name != "large-text" {
                let viewer = ViewerModel(
                    service: service, entry: entry, folderItems: browser.items, folderName: "Dokumenty", onClose: {},
                    onLocked: {})
                try await OffscreenRenderer.render(
                    ViewerView(model: viewer).environment(shareOut)
                        .environment(\.isTouch, true).environment(\.isNarrow, screen.isNarrow)
                        .environment(\.verticalSizeClass, screen.isLow ? .compact : .regular),
                    named: "\(screen.name)-viewer-\(entry.kind)", size: screen.size, languages: ["cs"]
                ) {
                    switch viewer.content {
                    case .loading: false
                    case .video(let video): video.isReady
                    default: true
                    }
                }
            }
        }
    }
}
#endif
