import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The modes of the content in the main window and in the viewer.
@MainActor @Suite struct ModeChoiceTests {
    private struct Fixture {
        let service: InMemoryVaultService
        let browser: VaultBrowser
        let folder: CatalogEntry
        let files: [CatalogEntry]
    }

    /// The open folder "Contracts" has three files.
    private func makeFixture(isSynchronized: Bool = true) async throws -> Fixture {
        let service = InMemoryVaultService()
        _ = try await service.createVault(password: "made-up password")
        await service.setSynchronized(isSynchronized)
        let folder = try await service.createFolder(named: "Contracts", in: nil)
        var files: [CatalogEntry] = []
        for name in ["a.txt", "b.txt", "c.txt"] {
            files.append(try await service.addFile(named: name, content: Data("made up".utf8), into: folder.id))
        }
        let browser = VaultBrowser(service: service, onOpenFile: { _ in }, onLocked: {})
        await browser.go(to: .folder(folder.id))
        return Fixture(service: service, browser: browser, folder: folder, files: files)
    }

    /// What the menu of the selected items offers.
    private func choice(for entries: [CatalogEntry], in browser: VaultBrowser) async -> ModeChoice? {
        browser.clearSelection()
        for entry in entries { browser.select(entry.id, .toggle) }
        await browser.loadSelectedStatuses()
        return browser.modeChoice(for: entries)
    }

    @Test func everyModeCanBeChosen() async throws {
        let fixture = try await makeFixture()
        let (browser, file) = (fixture.browser, fixture.files[0])
        for (mode, state) in [
            (StorageMode.alwaysOnline, ItemState.inCloudOnly), (.alwaysOffline, .onDevice), (.automatic, .onDevice),
        ] {
            await browser.setMode(mode, of: [file.id])
            #expect(browser.problem == nil)
            #expect(
                await choice(for: [file], in: browser) == ModeChoice(modes: [mode], canRemove: mode == .automatic))
            #expect(browser.statuses[file.id]?.state == state)
        }
    }

    /// Nothing is refused: the content stays until it is in iCloud.
    @Test func fileNotInCloudCanBeAlwaysOnline() async throws {
        let fixture = try await makeFixture()
        let (browser, file) = (fixture.browser, fixture.files[0])
        await fixture.service.setState(.waitingForUpload, of: file.id)
        await browser.setMode(.alwaysOnline, of: [file.id])
        #expect(browser.problem == nil)
        #expect(await choice(for: [file], in: browser) == ModeChoice(modes: [.alwaysOnline]))
        #expect(browser.statuses[file.id]?.state == .waitingForUpload)
    }

    @Test func modeOfFolderNamesFolder() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        try await fixture.service.setMode(.alwaysOffline, of: fixture.folder.id)
        await browser.reload()
        let inherited = ModeChoice(modes: [.alwaysOffline], note: .folder(name: "Contracts"))
        #expect(await choice(for: [fixture.files[0]], in: browser) == inherited)
        #expect(await choice(for: fixture.files, in: browser) == inherited)
        let viewer = makeViewer(fixture, fixture.files[0])
        await viewer.load()
        #expect(viewer.modeChoice == inherited)

        // The mode of the file itself wins over the one of the folder.
        await browser.setMode(.alwaysOnline, of: [fixture.files[0].id])
        #expect(await choice(for: [fixture.files[0]], in: browser) == ModeChoice(modes: [.alwaysOnline]))
        #expect(await choice(for: [fixture.files[1]], in: browser) == inherited)
        #expect(browser.statuses[fixture.files[0].id]?.state == .inCloudOnly)
    }

    /// The menu does not swallow the mode that the folder already has.
    @Test func sameModeCanBeChosenAgainForFolder() async throws {
        let fixture = try await makeFixture()
        let (browser, folder, file) = (fixture.browser, fixture.folder, fixture.files[0])
        await browser.setMode(.alwaysOffline, of: [folder.id])
        await browser.setMode(.alwaysOnline, of: [file.id])
        await browser.go(to: .folder(nil))
        let choice = try #require(await choice(for: [folder], in: browser))
        var chosen: [StorageMode] = []
        let items = ModeChoiceItems(choice: choice, onChange: { chosen.append($0) }, onRemove: {})
        let marks = items.marks(of: .alwaysOffline)
        #expect(marks.map(\.wrappedValue) == [true])
        // The menu turns the mark off.
        marks.first?.wrappedValue = false
        #expect(chosen == [.alwaysOffline])
        await browser.setMode(try #require(chosen.first), of: [folder.id])
        let inherited = ItemStatus(state: .onDevice, mode: .alwaysOffline, source: .folder(folder.id))
        #expect(try await fixture.service.status(of: file.id) == inherited)
    }

    @Test func differentModesAreMixed() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.setMode(.alwaysOffline, of: [fixture.files[0].id])
        let mixed = try #require(await choice(for: fixture.files, in: browser))
        #expect(mixed == ModeChoice(modes: [.alwaysOffline, .automatic]) && mixed.mode == nil)
        await browser.setMode(.alwaysOnline, of: fixture.files.map(\.id))
        #expect(await choice(for: fixture.files, in: browser)?.mode == .alwaysOnline)
    }

    /// The setting is worth a note only for items it applies to.
    @Test func settingOfDeviceIsNoted() {
        let kept = ItemStatus(state: .onDevice, isKeptBySettings: true)
        let online = ItemStatus(state: .inCloudOnly, mode: .alwaysOnline, source: .own)
        #expect(ModeChoice([(.video, kept)]) { _ in nil } == ModeChoice(modes: [.automatic], note: .everything))
        #expect(
            ModeChoice([(.video, kept), (.video, online)]) { _ in nil }
                == ModeChoice(modes: [.automatic, .alwaysOnline]))
        #expect(ModeChoice([]) { _ in nil } == nil)
    }

    @Test func automaticFileCanBeRemovedOnce() async throws {
        let fixture = try await makeFixture()
        let (browser, file) = (fixture.browser, fixture.files[0])
        #expect(await choice(for: [file], in: browser)?.canRemove == true)
        await browser.removeFromDevice([file.id])
        #expect(await choice(for: [file], in: browser) == ModeChoice(modes: [.automatic]))
        #expect(browser.statuses[file.id]?.state == .inCloudOnly)
        await fixture.service.setState(.waitingForUpload, of: file.id)
        await browser.reload()
        #expect(await choice(for: [file], in: browser)?.canRemove == false)

        // The upload may start only after the menu was opened.
        await browser.removeFromDevice([file.id])
        #expect(browser.problem == .vault(.notInCloudYet(files: 1)))
        #expect(browser.statuses[file.id]?.state == .waitingForUpload)
    }

    /// Of several selected files only those that wait for Wi-Fi go over cellular data.
    @Test func waitingFilesCanGoOverCellular() async throws {
        let fixture = try await makeFixture()
        let (browser, files) = (fixture.browser, fixture.files)
        await fixture.service.setState(.waitingForWiFi, of: files[0].id)
        await fixture.service.setState(.waitingForUpload, of: files[1].id)
        await browser.reload()
        _ = await choice(for: files, in: browser)
        let waiting = browser.waitingForWiFi(files)
        #expect(waiting == [files[0].id])
        await browser.uploadOverCellular(waiting)
        _ = await choice(for: files, in: browser)
        #expect(browser.problem == nil && browser.waitingForWiFi(files).isEmpty)
        #expect(browser.statuses[files[0].id]?.state == .uploading(percent: 0))
        #expect(browser.statuses[files[1].id]?.state == .waitingForUpload)
    }

    @Test func removalOfFolderSaysHowManyFilesStay() async throws {
        let fixture = try await makeFixture()
        let (browser, folder) = (fixture.browser, fixture.folder)
        for file in fixture.files.prefix(2) { await fixture.service.setState(.waitingForUpload, of: file.id) }
        await fixture.service.setState(.waitingForUpload, of: folder.id)
        await browser.go(to: .folder(nil))
        #expect(await choice(for: [folder], in: browser)?.canRemove == true)
        await browser.removeFromDevice([folder.id])
        #expect(browser.problem == .filesStay(count: 2))
        #expect(try await fixture.service.status(of: fixture.files[2].id) == ItemStatus(state: .inCloudOnly))
    }

    @Test func vaultWithoutSyncHasNoModes() async throws {
        let fixture = try await makeFixture(isSynchronized: false)
        #expect(await choice(for: [fixture.files[0]], in: fixture.browser) == nil)
        let viewer = makeViewer(fixture, fixture.files[0])
        await viewer.load()
        #expect(viewer.modeChoice == nil && viewer.status == nil)

        // The sync may start while the window is open.
        await fixture.service.setSynchronized(true)
        await fixture.browser.reload()
        #expect(await choice(for: [fixture.files[0]], in: fixture.browser) != nil)
    }

    #if os(macOS)
    /// The menu of a folder in the sidebar has the modes also while the folder is open and its own row is not shown.
    @Test func sidebarKnowsStatusOfFolders() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        let host = NSHostingView(rootView: SidebarView(model: browser, onPrompt: { _ in }, onSettings: nil))
        host.frame = CGRect(x: 0, y: 0, width: 240, height: 600)
        for mode in [StorageMode.automatic, .alwaysOffline] {
            host.layoutSubtreeIfNeeded()
            let deadline = ContinuousClock.now + .seconds(5)
            while browser.modeChoice(for: [fixture.folder])?.mode != mode, ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(browser.modeChoice(for: [fixture.folder])?.mode == mode)
            await browser.setMode(.alwaysOffline, of: [fixture.folder.id])
        }
    }
    #endif

    @Test func statusesDoNotOutliveLock() async throws {
        let fixture = try await makeFixture()
        #expect(await choice(for: fixture.files, in: fixture.browser) != nil)
        fixture.browser.lock()
        #expect(fixture.browser.statuses.isEmpty && !fixture.browser.isSynchronized)
        await fixture.browser.loadStatus(of: fixture.files[0].id)
        #expect(fixture.browser.statuses.isEmpty)
    }

    // MARK: Viewer

    private func makeViewer(_ fixture: Fixture, _ entry: CatalogEntry) -> ViewerModel {
        ViewerModel(
            service: fixture.service, entry: entry, folderItems: [], folderName: "Contracts", onClose: {},
            onLocked: {})
    }

    @Test func viewerHasModeOfItsFile() async throws {
        let fixture = try await makeFixture()
        let file = fixture.files[0]
        let viewer = makeViewer(fixture, file)
        await viewer.load()
        #expect(viewer.modeChoice == ModeChoice(modes: [.automatic], canRemove: true))
        await viewer.setMode(.alwaysOffline)
        #expect(viewer.modeChoice == ModeChoice(modes: [.alwaysOffline]))
        await viewer.setMode(.automatic)
        await fixture.service.setState(.uploading(percent: 10), of: file.id)
        await viewer.removeFromDevice()
        #expect(viewer.refusal == .notInCloudYet(files: 1))
        #expect(viewer.modeChoice == ModeChoice(modes: [.automatic]))
        #expect(viewer.status?.state == .uploading(percent: 10))
        guard case .text("made up") = viewer.content else { return #expect(Bool(false), "The content is gone") }
        viewer.close()
        #expect(viewer.modeChoice == nil && viewer.refusal == nil)
    }

    /// The mode of a file that is not here can be changed from the message that it is not here.
    @Test func modeIsThereWithoutContent() async throws {
        let fixture = try await makeFixture()
        await fixture.service.setState(.inCloudOnly, of: fixture.files[0].id)
        let viewer = makeViewer(fixture, fixture.files[0])
        await viewer.load()
        #expect(viewer.modeChoice == ModeChoice(modes: [.automatic]))
    }

    private struct NotUnlocked: Error {}

    @Test func deletedOpenFileClosesViewer() async throws {
        let service = InMemoryVaultService(password: "made up")
        let model = AppModel(service: service)
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw NotUnlocked() }
        unlock.password = "made up"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { throw NotUnlocked() }
        let file = try await service.addFile(named: "a.txt", content: Data("made up".utf8))
        await browser.reload()
        await browser.open(file.id)
        let viewer = try #require(model.viewer)
        await viewer.load()

        // Another change does not touch the viewer, nor does the trash.
        _ = try await service.createFolder(named: "Photos", in: nil)
        try await service.moveToTrash(file.id)
        await model.vaultDidChange()
        #expect(model.viewer === viewer && browser.folders.count == 1)

        try await service.deletePermanently(file.id)
        await model.vaultDidChange()
        #expect(model.viewer == nil && browser.problem == .openFileDeleted && browser.items.count == 1)
        guard case .closed = viewer.content else { return #expect(Bool(false), "The content was not released") }
    }

    /// A video finds out by itself when it reads on.
    @Test func failedReadOfDeletedFileClosesViewer() async throws {
        let fixture = try await makeFixture()
        let file = fixture.files[0]
        var deletions = 0
        let viewer = ViewerModel(
            service: fixture.service, entry: file, folderItems: [], folderName: nil, onClose: {}, onLocked: {},
            onDeleted: { deletions += 1 })
        try await fixture.service.moveToTrash(file.id)
        try await fixture.service.deletePermanently(file.id)
        await viewer.load()
        #expect(deletions == 1)
        guard case .closed = viewer.content else { return #expect(Bool(false), "The viewer is still open") }
    }
}
