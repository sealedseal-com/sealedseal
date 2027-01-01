import Foundation
import Photos
import SealedSealCore
import SealedSealInMemoryVault
import Synchronization
import Testing

@testable import SealedSealUI

/// Deleting originals from Photos after an import, with a made-up library.
@MainActor @Suite(.timeLimit(.minutes(1))) final class PhotoOriginalsTests {
    private final class FakeLibrary: PhotoLibrary {
        struct State {
            var access = PhotoAccess.full
            var photos: [String: LibraryPhoto] = [:]
            var contents: [String: Data] = [:]
            var deleted: [Set<String>] = []
            var accessRequests = 0
            var deletionError: (any Error)?
            /// Runs after each part of each original.
            var duringReading: (@Sendable () async -> Void)?
            /// Runs before the first part and gets the way to report a download.
            var duringDownload: (@Sendable (@escaping @Sendable () -> Void) async -> Void)?
        }

        let state = Mutex(State())

        func requestAccess() async -> PhotoAccess {
            state.withLock {
                $0.accessRequests += 1
                return $0.access
            }
        }

        func photos(_ identifiers: Set<String>) async -> [String: LibraryPhoto] {
            state.withLock { $0.photos.filter { identifiers.contains($0.key) } }
        }

        func readOriginal(
            _ identifier: String, onDownload: @escaping @Sendable () -> Void,
            receive: @escaping @Sendable (Data) async throws -> Void
        ) async throws {
            let (content, download) = state.withLock { ($0.contents[identifier], $0.duringDownload) }
            let action = state.withLock { $0.duringReading }
            guard let content else { throw VaultError.sourceUnreadable }
            await download?(onDownload)
            // In parts that have nothing to do with those of the vault.
            for start in stride(from: 0, to: content.count, by: 7) {
                try await receive(content[start..<min(start + 7, content.count)])
                await action?()
            }
        }

        func delete(_ identifiers: Set<String>) async throws {
            try state.withLock {
                if let error = $0.deletionError { throw error }
                $0.deleted.append(identifiers)
            }
        }
    }

    private struct MadeUpPhoto: PhotoToImport {
        let name: String
        let file: URL
        var identifier: String?
        var isLivePhoto = false

        func store(
            in service: any VaultService, folder: FileID?, progress: @escaping @Sendable (ImportStep) -> Void
        ) async throws -> CatalogEntry {
            try await service.importFile(at: file, named: name, into: folder, progress: progress)
        }
    }

    private let directory = FileManager.default.testDirectory.appending(path: UUID().uuidString)
    private let service = InMemoryVaultService()
    private let library = FakeLibrary()

    deinit { try? FileManager.default.removeItem(at: directory) }

    private func makeBrowser() async throws -> VaultBrowser {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        _ = try await service.createVault(password: "made-up password")
        let browser = VaultBrowser(service: service, onLocked: {})
        browser.photoLibrary = library
        return browser
    }

    /// An item in the library and in the picker. Its identifier is its name.
    private func makePhoto(_ name: String, _ photo: LibraryPhoto? = LibraryPhoto()) throws -> MadeUpPhoto {
        let content = Data("made-up content of \(name)".utf8)
        let file = directory.appending(path: name)
        try content.write(to: file)
        library.state.withLock {
            $0.photos[name] = photo
            $0.contents[name] = content
        }
        return MadeUpPhoto(name: name, file: file, identifier: name)
    }

    private var deleted: [Set<String>] { library.state.withLock { $0.deleted } }

    @Test func wholeOriginalsAreDeletedAtOnce() async throws {
        let browser = try await makeBrowser()
        await browser.importPhotos([try makePhoto("a.heic"), try makePhoto("b.mov")], into: nil)
        #expect(browser.importOutcome?.photosToOffer.count == 2)
        #expect(library.state.withLock { $0.accessRequests } == 0 && deleted.isEmpty)
        await browser.deletePhotoOriginals()
        #expect(deleted == [["a.heic", "b.mov"]])
        #expect(browser.importOutcome?.photoDeletion == .finished(deleted: 2, kept: [], problem: nil))
        browser.keepOriginals()
        #expect(browser.importOutcome == nil)
    }

    @Test func keepingAsksForNoAccess() async throws {
        let browser = try await makeBrowser()
        await browser.importPhotos([try makePhoto("a.heic")], into: nil)
        browser.keepOriginals()
        await browser.deletePhotoOriginals()
        #expect(browser.importOutcome == nil && deleted.isEmpty)
        #expect(library.state.withLock { $0.accessRequests } == 0)
    }

    private nonisolated static let incomplete: [(LibraryPhoto?, PhotoKeepReason)] = [
        (nil, .notFound), (LibraryPhoto(parts: [.original, .pairedVideo]), .livePhoto),
        (LibraryPhoto(isLivePhoto: true), .livePhoto), (LibraryPhoto(parts: [.original, .edit]), .edited),
        (LibraryPhoto(isEdited: true), .edited), (LibraryPhoto(parts: [.original, .alternate]), .rawPair),
        (LibraryPhoto(isInBurst: true), .burst), (LibraryPhoto(parts: [.original, .other]), .otherParts),
        (LibraryPhoto(parts: [.original, .original]), .otherParts), (LibraryPhoto(parts: []), .otherParts),
        (LibraryPhoto(canBeDeleted: false), .notDeletable),
    ]

    @Test(arguments: incomplete.indices)
    func incompleteOriginalStaysAndOthersGo(index: Int) async throws {
        let (photo, reason) = Self.incomplete[index]
        let browser = try await makeBrowser()
        await browser.importPhotos([try makePhoto("a.heic", photo), try makePhoto("b.heic")], into: nil)
        await browser.deletePhotoOriginals()
        #expect(deleted == [["b.heic"]])
        let kept = [KeptPhoto(name: "a.heic", reason: reason)]
        #expect(browser.importOutcome?.photoDeletion == .finished(deleted: 1, kept: kept, problem: nil))
    }

    /// Nothing is offered, so the library is not even asked.
    @Test func knownLivePhotoAndUnknownItemAreNotOffered() async throws {
        let browser = try await makeBrowser()
        var live = try makePhoto("a.heic")
        live.isLivePhoto = true
        var unknown = try makePhoto("b.heic")
        unknown.identifier = nil
        await browser.importPhotos([live, unknown], into: nil)
        let outcome = try #require(browser.importOutcome)
        #expect(outcome.importedCount == 2 && outcome.photosToOffer.isEmpty)
        #expect(outcome.photosKeptFromStart.map(\.reason) == [.livePhoto, .notFound])
    }

    /// The same length, a shorter and a longer original, and one that cannot be read.
    @Test func originalThatDiffersFromVaultStays() async throws {
        let browser = try await makeBrowser()
        let names = ["same.heic", "short.heic", "long.heic", "none.heic"]
        await browser.importPhotos(try names.map { try makePhoto($0) }, into: nil)
        library.state.withLock {
            $0.contents["same.heic"]?[20] ^= 1
            $0.contents["short.heic"]?.removeLast()
            $0.contents["long.heic"]?.append(0)
            $0.contents["none.heic"] = nil
        }
        await browser.deletePhotoOriginals()
        let reasons: [PhotoKeepReason] = [.different, .different, .different, .notCompared]
        let kept = zip(names, reasons).map { KeptPhoto(name: $0, reason: $1) }
        #expect(browser.importOutcome?.photoDeletion == .finished(deleted: 0, kept: kept, problem: nil))
        #expect(deleted.isEmpty)
    }

    @Test func originalEditedDuringCheckStays() async throws {
        let browser = try await makeBrowser()
        await browser.importPhotos([try makePhoto("a.heic")], into: nil)
        library.state.withLock { [library] in
            $0.duringReading = { library.state.withLock { $0.photos["a.heic"]?.modifiedAt = .now } }
        }
        await browser.deletePhotoOriginals()
        let kept = [KeptPhoto(name: "a.heic", reason: .different)]
        #expect(browser.importOutcome?.photoDeletion == .finished(deleted: 0, kept: kept, problem: nil))
        #expect(deleted.isEmpty)
    }

    @Test(arguments: [
        (PhotoAccess.refused, PhotoDeletion.Problem.refusedAccess), (.limited, .limitedAccess),
    ])
    func nothingIsDeletedWithoutFullAccess(access: PhotoAccess, problem: PhotoDeletion.Problem) async throws {
        let browser = try await makeBrowser()
        await browser.importPhotos([try makePhoto("a.heic")], into: nil)
        library.state.withLock { $0.access = access }
        await browser.deletePhotoOriginals()
        #expect(browser.importOutcome?.photoDeletion == .finished(deleted: 0, kept: [], problem: problem))
        #expect(deleted.isEmpty)
    }

    @Test(arguments: [true, false])
    func refusedOrFailedDeletionIsTold(isRefused: Bool) async throws {
        let browser = try await makeBrowser()
        await browser.importPhotos([try makePhoto("a.heic")], into: nil)
        library.state.withLock { $0.deletionError = isRefused ? CancellationError() : VaultError.sourceUnreadable }
        await browser.deletePhotoOriginals()
        let problem = isRefused ? PhotoDeletion.Problem.cancelled : .failed
        #expect(browser.importOutcome?.photoDeletion == .finished(deleted: 0, kept: [], problem: problem))
    }

    @Test(arguments: [true, false])
    func lockOrChangeOfMindEndsCheck(isLock: Bool) async throws {
        let browser = try await makeBrowser()
        await browser.importPhotos([try makePhoto("a.heic")], into: nil)
        library.state.withLock {
            $0.duringReading = { @MainActor in if isLock { browser.lock() } else { browser.keepOriginals() } }
        }
        await browser.deletePhotoOriginals()
        #expect(deleted.isEmpty && browser.importOutcome == nil && browser.isLocked == isLock)
    }

    // MARK: The lock for inactivity and the screen

    @MainActor private final class Device {
        var now = ContinuousClock.now
        var isScreenKeptOn = false
    }

    /// The open vault in the whole app with one imported photo, whose original comes in four parts.
    private func makeApp(_ device: Device) async throws -> (AutoLock, VaultBrowser) {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let model = AppModel(
            service: InMemoryVaultService(password: "made-up password"), sharingSource: SharingStub(),
            clipboard: RecoveryKeyClipboard(),
            copies: ReadableCopies(folder: directory.appending(path: "SharedOut"), setProtection: { _, _ in }))
        // The timers never end during a test.
        let autoLock = AutoLock(
            defaults: MemoryDefaults(), minute: .seconds(60), now: { device.now },
            keepScreenOn: { device.isScreenKeptOn = $0 }, onExpire: { model.beginLocking() })
        model.autoLock = autoLock
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw VaultError.locked }
        unlock.password = "made-up password"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { throw VaultError.locked }
        browser.photoLibrary = library
        await browser.importPhotos([try makePhoto("a.heic")], into: nil)
        #expect(!device.isScreenKeptOn)
        return (autoLock, browser)
    }

    /// The comparison takes much longer than the limit, but it moves.
    @Test func movingCheckHoldsOffLockAndKeepsScreenOn() async throws {
        let device = Device()
        let (autoLock, browser) = try await makeApp(device)
        library.state.withLock {
            $0.duringReading = { @MainActor in
                #expect(device.isScreenKeptOn)
                device.now += .seconds(299)
                #expect(!autoLock.expireIfIdle())
            }
        }
        await browser.deletePhotoOriginals()
        #expect(deleted == [["a.heic"]] && !browser.isLocked && !device.isScreenKeptOn)
        // The time starts again from the end.
        device.now += .seconds(299)
        #expect(!autoLock.expireIfIdle())
        device.now += .seconds(1)
        #expect(autoLock.expireIfIdle())
    }

    @Test func downloadOfOriginalHoldsOffLock() async throws {
        let device = Device()
        let (autoLock, browser) = try await makeApp(device)
        library.state.withLock {
            $0.duringDownload = { @MainActor report in
                device.now += .seconds(299)
                report()
                for _ in 0..<1000 where !device.isScreenKeptOn { await Task.yield() }
                device.now += .seconds(299)
                #expect(!autoLock.expireIfIdle())
            }
        }
        await browser.deletePhotoOriginals()
        #expect(deleted == [["a.heic"]] && !browser.isLocked && !device.isScreenKeptOn)
    }

    enum End: CaseIterable { case keeping, button, inactivity }

    /// A check that stands still does not hold off the lock, and every end lets the screen go at once.
    @Test(arguments: End.allCases) func endOfCheckLetsScreenGo(end: End) async throws {
        let device = Device()
        let (autoLock, browser) = try await makeApp(device)
        library.state.withLock {
            $0.duringReading = { @MainActor in
                #expect(device.isScreenKeptOn)
                switch end {
                case .keeping: browser.keepOriginals()
                case .button: browser.lock()
                case .inactivity:
                    device.now += .seconds(300)
                    #expect(autoLock.expireIfIdle())
                }
                #expect(!device.isScreenKeptOn)
            }
        }
        await browser.deletePhotoOriginals()
        #expect(deleted.isEmpty && !device.isScreenKeptOn && browser.isLocked == (end != .keeping))
    }

    /// A failed or cancelled item never gets to the question.
    @Test func onlyStoredPhotosAreOffered() async throws {
        let browser = try await makeBrowser()
        let missing = MadeUpPhoto(name: "b.heic", file: directory.appending(path: "missing"), identifier: "b.heic")
        await browser.importPhotos([try makePhoto("a.heic"), missing], into: nil)
        #expect(browser.importOutcome?.photosToOffer.map(\.name) == ["a.heic"])
        #expect(browser.importOutcome?.failures.map(\.fileName) == ["b.heic"])
    }

    @Test func everyPartButTheOriginalIsAReason() {
        #expect([.photo, .video].allSatisfy { SystemPhotoLibrary.part($0) == .original })
        let others: [PHAssetResourceType] = [
            .audio, .alternatePhoto, .fullSizePhoto, .fullSizeVideo, .adjustmentData, .adjustmentBasePhoto,
            .pairedVideo, .fullSizePairedVideo, .adjustmentBasePairedVideo, .adjustmentBaseVideo, .photoProxy,
        ]
        for type in others {
            #expect(LibraryPhoto(parts: [.original, SystemPhotoLibrary.part(type)]).reasonToKeep != nil)
        }
    }

    @Test func purposeOfAccessIsInBothLanguages() throws {
        let app = URL(filePath: #filePath).deletingLastPathComponent().appending(
            path: "../../../../../Apps/SealedSeal-iOS")
        for name in ["Info", "InfoSync"] {
            let data = try Data(contentsOf: app.appending(path: "\(name).plist"))
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            #expect((plist?["NSPhotoLibraryUsageDescription"] as? String)?.isEmpty == false)
            #expect(plist?["PHPhotoLibraryPreventAutomaticLimitedAccessAlert"] as? Bool == true)
        }
        let catalog = try JSONDecoder().decode(
            StringCatalogTests.Catalog.self, from: Data(contentsOf: app.appending(path: "InfoPlist.xcstrings")))
        let texts = try #require(catalog.strings["NSPhotoLibraryUsageDescription"]?.localizations)
        #expect(Set(texts.keys) == ["cs", "en"])
    }
}
