#if os(macOS)
import Foundation
import SealedSealCore
import SealedSealStorage
import Testing

@testable import SealedSealUI
@testable import SealedSealVault

/// The dates of files that left the vault, read back from the disk, on the real storage with the real encryption.
@Suite(.timeLimit(.minutes(5)), .watchdog) struct ExportDateTests {
    private static let taken = Date(timeIntervalSince1970: 1_600_000_000.25)
    private static let beforeUnix = Date(timeIntervalSince1970: -500_000_000.75)

    private let place = TemporaryPlace()

    private struct Dates {
        let modified: Date
        let created: Date

        init(of url: URL) throws {
            var info = stat()
            try #require(stat(url.path, &info) == 0)
            func date(_ time: timespec) -> Date {
                Date(timeIntervalSince1970: TimeInterval(time.tv_sec) + TimeInterval(time.tv_nsec) / 1_000_000_000)
            }
            (modified, created) = (date(info.st_mtimespec), date(info.st_birthtimespec))
        }

        /// The catalog may round a date by less than a microsecond.
        func areBoth(_ date: Date) -> Bool {
            [modified, created].allSatisfy { abs($0.timeIntervalSince(date)) < 0.000_001 }
        }

        func areBoth(since start: Date) -> Bool {
            [modified, created].allSatisfy { $0 >= start && $0 <= Date.now + 1 }
        }
    }

    /// Made-up content of two chunks. The type has no date in itself, so the one on the disk is used.
    private func makeSource(modified: Date) throws -> URL {
        try FileManager.default.createDirectory(at: place.directory, withIntermediateDirectories: true)
        let url = place.directory.appending(path: "a.txt")
        try Data(repeating: 7, count: 5 << 20).write(to: url)
        try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: url.path)
        return url
    }

    private func openService() async throws -> StoredVaultService {
        let service = StoredVaultService(root: place.root, hasher: FastHasher())
        _ = try await service.createVault(password: "made-up password")
        return service
    }

    @Test(arguments: [taken, beforeUnix]) func exportedFileHasOriginalDate(date: Date) async throws {
        let service = try await openService()
        let folder = try await service.createFolder(named: "Folder", in: nil)
        let source = try makeSource(modified: date)
        for (number, parent) in [nil, folder.id].enumerated() {
            let entry = try await service.importFile(at: source, into: parent) { _ in }
            let target = place.directory.appending(path: "export-\(number).txt")
            try await service.export(entry.id, to: target)
            #expect(try Dates(of: target).areBoth(date))
            #expect(getxattr(target.path, "com.apple.quarantine", nil, 0, 0, 0) > 0)

            let again = try await service.importFile(at: target, into: nil) { _ in }
            let (first, second) = (try #require(entry.originalDate), try #require(again.originalDate))
            #expect(abs(first.timeIntervalSince(second)) < 0.000_001)
        }
        await service.lock()
    }

    /// Changing the modification date alone moves the creation date only back, never forward.
    @Test func replacedFileHasOriginalDate() async throws {
        let service = try await openService()
        let entry = try await service.importFile(at: try makeSource(modified: Self.taken), into: nil) { _ in }
        let target = place.directory.appending(path: "export.txt")
        try Data("an older file".utf8).write(to: target)
        try FileManager.default.setAttributes(
            [.creationDate: Self.beforeUnix, .modificationDate: Self.beforeUnix], ofItemAtPath: target.path)
        try await service.export(entry.id, to: target)
        #expect(try Dates(of: target).areBoth(Self.taken))
        await service.lock()
    }

    @Test func refusedDateDoesNotFailExport() async throws {
        let service = try await openService()
        let source = try makeSource(modified: Self.taken)
        let entry = try await service.importFile(at: source, into: nil) { _ in }
        let target = place.directory.appending(path: "export.txt")
        let start = Date.now - 1
        try Data().write(to: target)
        // The content can be written, the dates cannot be changed.
        let rule = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:deny:writeattr\n"
        let list = try #require(acl_from_text(rule))
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        try #require(acl_set_file(target.path, ACL_TYPE_EXTENDED, list) == 0)
        try await service.export(entry.id, to: target)
        #expect(try Dates(of: target).areBoth(since: start))
        #expect(try Data(contentsOf: target) == Data(contentsOf: source))
        await service.lock()
    }

    /// An entry without the date, as an older version made it, and dates no volume can store.
    @Test(arguments: [nil, 1e12, -1e12, 1e300]) func unusableDateKeepsTheOneOfTheSystem(seconds: Double?) async throws {
        let (header, key, _) = try VaultHeader.create(password: "made-up password", hasher: FastHasher())
        let vault = try VaultStore.create(
            at: place.root, header: header, vaultKey: key,
            configuration: StorageConfiguration(cacheLimitBytes: 1 << 30, keepEverythingLocal: true))
        let source = try makeSource(modified: Self.taken)
        var entry = try await vault.importFile(at: source)
        entry.originalDate = seconds.map { Date(timeIntervalSince1970: $0) }
        entry.modifiedAt += 1
        let name = try await vault.recordName(of: entry.id)
        let received = ReceivedEntry(
            name: name, sealed: try CatalogCipher(vaultKey: key).seal(entry, recordName: name), content: 1,
            systemFields: Data([1]))
        try await SyncStore(root: place.root).receive(
            ReceivedPage(changes: .catalog(entries: [received], header: nil), token: Data([1])))
        _ = try await vault.applyInbox()
        let reader = StoredContentReader(try await vault.openContent(entry.id), cache: ChunkCache())
        try #require(reader.entry.originalDate == entry.originalDate)

        let target = place.directory.appending(path: "export.txt")
        let start = Date.now - 1
        try await export(reader, to: target)
        #expect(try Dates(of: target).areBoth(since: start))
        #expect(try Data(contentsOf: target) == Data(contentsOf: source))
    }

    @MainActor @Test func promisedFileHasOriginalDate() async throws {
        let service = try await openService()
        let entry = try await service.importFile(at: try makeSource(modified: Self.taken), into: nil) { _ in }
        let browser = VaultBrowser(service: service, onLocked: {})
        await browser.reload()
        let drag = try #require(browser.startDrag(of: [entry]))
        drag.answer(true)
        let target = place.directory.appending(path: "promised.txt")
        try await drag.write(entry.id, to: target)
        #expect(try Dates(of: target).areBoth(Self.taken))
        await service.lock()
    }

    @MainActor @Test func copyForSharingHasOriginalDate() async throws {
        let service = try await openService()
        let entry = try await service.importFile(at: try makeSource(modified: Self.taken), into: nil) { _ in }
        // Without the protection, which not every Mac allows at every moment.
        let copies = ReadableCopies(
            folder: place.directory.appending(path: "SharedOut"), setProtection: { _, _ in }, freeBytes: { nil })
        let shareOut = ShareOut(service: service, copies: copies)
        await shareOut.confirm([entry])?.value
        guard case .sheet(let sheet) = shareOut.step else {
            Issue.record("No sheet")
            return
        }
        #expect(try Dates(of: try #require(sheet.files.first)).areBoth(Self.taken))
        copies.removeAll()
        await service.lock()
    }
}
#endif
