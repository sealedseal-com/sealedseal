import Foundation
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// The switch Keep on This Device in the main window and in the viewer.
@MainActor @Suite struct KeepOnDeviceTests {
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
    private func keepSwitch(for entries: [CatalogEntry], in browser: VaultBrowser) async -> KeepSwitch? {
        browser.clearSelection()
        for entry in entries { browser.select(entry.id, .toggle) }
        await browser.loadSelectedStatuses()
        return browser.keepSwitch(for: entries)
    }

    @Test func refusedReleaseKeepsSwitchOn() async throws {
        let fixture = try await makeFixture()
        let (browser, file) = (fixture.browser, fixture.files[0])
        await fixture.service.setState(.waitingForUpload, of: file.id)
        await browser.setKeptOnDevice(true, [file.id])
        #expect(browser.problem == nil)
        await browser.setKeptOnDevice(false, [file.id])
        #expect(browser.problem == .vault(.notInCloudYet(files: 1)))
        #expect(await keepSwitch(for: [file], in: browser) == KeepSwitch(isOn: true))
        #expect(try await fixture.service.status(of: file.id).state == .waitingForUpload)
    }

    @Test func mixedFolderSaysHowManyStay() async throws {
        let fixture = try await makeFixture()
        let (browser, folder) = (fixture.browser, fixture.folder)
        for file in fixture.files.prefix(2) { await fixture.service.setState(.waitingForUpload, of: file.id) }
        await browser.go(to: .folder(nil))
        await browser.setKeptOnDevice(true, [folder.id])
        await browser.setKeptOnDevice(false, [folder.id])
        #expect(browser.problem == .filesStay(count: 2))
        #expect(await keepSwitch(for: [folder], in: browser)?.isOn == false)
        #expect(try await fixture.service.status(of: fixture.files[2].id).state == .inCloudOnly)
    }

    @Test func switchInPinnedFolderIsDisabled() async throws {
        let fixture = try await makeFixture()
        _ = try await fixture.service.setKeptOnDevice(true, fixture.folder.id)
        await fixture.browser.reload()
        let expected = KeepSwitch(isOn: true, lock: .folder(name: "Contracts"))
        #expect(await keepSwitch(for: [fixture.files[0]], in: fixture.browser) == expected)
        #expect(await keepSwitch(for: fixture.files, in: fixture.browser) == expected)

        let viewer = makeViewer(fixture, fixture.files[0])
        await viewer.load()
        #expect(viewer.keepSwitch == expected)
    }

    @Test func switchOfSeveralItemsIsOnWhenAllArePinned() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        await browser.setKeptOnDevice(true, [fixture.files[0].id])
        #expect(await keepSwitch(for: fixture.files, in: browser) == KeepSwitch(isOn: false))
        await browser.setKeptOnDevice(true, fixture.files.map(\.id))
        #expect(await keepSwitch(for: fixture.files, in: browser) == KeepSwitch(isOn: true))

        // Two files cannot be released, the third one is.
        for file in fixture.files.prefix(2) { await fixture.service.setState(.waitingForUpload, of: file.id) }
        await browser.setKeptOnDevice(false, fixture.files.map(\.id))
        #expect(browser.problem == .filesStay(count: 2))
        #expect(try await fixture.service.status(of: fixture.files[2].id) == ItemStatus(state: .inCloudOnly))
    }

    @Test func onlyCachedFileCanBeRemoved() async throws {
        let fixture = try await makeFixture()
        let (browser, file) = (fixture.browser, fixture.files[0])
        #expect(await keepSwitch(for: [file], in: browser) == KeepSwitch(isOn: false, canRemove: true))
        await browser.setKeptOnDevice(false, [file.id])
        #expect(await keepSwitch(for: [file], in: browser) == KeepSwitch(isOn: false))
        #expect(browser.statuses[file.id]?.state == .inCloudOnly)
        await fixture.service.setState(.waitingForUpload, of: file.id)
        await browser.reload()
        #expect(await keepSwitch(for: [file], in: browser)?.canRemove == false)
    }

    @Test func vaultWithoutSyncHasNoSwitch() async throws {
        let fixture = try await makeFixture(isSynchronized: false)
        #expect(await keepSwitch(for: [fixture.files[0]], in: fixture.browser) == nil)
        let viewer = makeViewer(fixture, fixture.files[0])
        await viewer.load()
        #expect(viewer.keepSwitch == nil && viewer.status == nil)

        // The sync may start while the window is open.
        await fixture.service.setSynchronized(true)
        await fixture.browser.reload()
        #expect(await keepSwitch(for: [fixture.files[0]], in: fixture.browser) != nil)
    }

    #if os(macOS)
    /// The menu of a folder in the sidebar has the switch also while the folder is open and its own row is not shown.
    @Test func sidebarKnowsStatusOfFolders() async throws {
        let fixture = try await makeFixture()
        let browser = fixture.browser
        let host = NSHostingView(rootView: SidebarView(model: browser, onPrompt: { _ in }, onSettings: nil))
        host.frame = CGRect(x: 0, y: 0, width: 240, height: 600)
        for isOn in [false, true] {
            host.layoutSubtreeIfNeeded()
            let deadline = ContinuousClock.now + .seconds(5)
            while browser.keepSwitch(for: [fixture.folder]) != KeepSwitch(isOn: isOn), ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(browser.keepSwitch(for: [fixture.folder]) == KeepSwitch(isOn: isOn))
            await browser.setKeptOnDevice(true, [fixture.folder.id])
        }
    }
    #endif

    @Test func statusesDoNotOutliveLock() async throws {
        let fixture = try await makeFixture()
        #expect(await keepSwitch(for: fixture.files, in: fixture.browser) != nil)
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

    @Test func viewerHasSwitchOfItsFile() async throws {
        let fixture = try await makeFixture()
        let file = fixture.files[0]
        let viewer = makeViewer(fixture, file)
        await viewer.load()
        #expect(viewer.keepSwitch == KeepSwitch(isOn: false, canRemove: true))
        await viewer.setKeptOnDevice(true)
        #expect(viewer.keepSwitch == KeepSwitch(isOn: true))
        await fixture.service.setState(.uploading(percent: 10), of: file.id)
        await viewer.setKeptOnDevice(false)
        #expect(viewer.refusal == .notInCloudYet(files: 1))
        #expect(viewer.keepSwitch == KeepSwitch(isOn: true) && viewer.status?.state == .uploading(percent: 10))
        guard case .text("made up") = viewer.content else { return #expect(Bool(false), "The content is gone") }
        viewer.close()
        #expect(viewer.keepSwitch == nil && viewer.refusal == nil)
    }

    /// A file that is not here can be kept from the message that it is not here.
    @Test func switchIsThereWithoutContent() async throws {
        let fixture = try await makeFixture()
        await fixture.service.setState(.inCloudOnly, of: fixture.files[0].id)
        let viewer = makeViewer(fixture, fixture.files[0])
        await viewer.load()
        #expect(viewer.keepSwitch == KeepSwitch(isOn: false))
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
