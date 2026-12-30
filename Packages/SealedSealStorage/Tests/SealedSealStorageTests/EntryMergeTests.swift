import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite struct EntryMergeTests {
    private static let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let base = CatalogEntry(
        id: FileID(), parentID: FileID(), name: "a", kind: .folder, layout: nil, createdAt: start, modifiedAt: start)

    private func changed(after seconds: TimeInterval, _ change: (inout CatalogEntry) -> Void) -> CatalogEntry {
        var entry = base
        change(&entry)
        entry.modifiedAt = Self.start + seconds
        return entry
    }

    @Test(arguments: [(1.0, 2.0), (2.0, 1.0)]) func renameAndMoveBothSurvive(_ local: Double, _ remote: Double) {
        let folder = FileID()
        let merged = CatalogEntry.merge(
            base: base, local: changed(after: local) { $0.name = "b" },
            remote: changed(after: remote) { $0.parentID = folder })
        #expect(merged.name == "b")
        #expect(merged.parentID == folder)
        #expect(merged.trashedAt == nil)
    }

    @Test(arguments: [(1.0, 2.0, "there"), (2.0, 1.0, "here"), (1.0, 1.0, "there")])
    func newerRenameWins(_ local: Double, _ remote: Double, _ name: String) {
        let merged = CatalogEntry.merge(
            base: base, local: changed(after: local) { $0.name = "here" },
            remote: changed(after: remote) { $0.name = "there" })
        #expect(merged.name == name)
    }

    @Test func newerMoveWins() {
        let (here, there) = (FileID(), FileID())
        for (local, remote, parent) in [(1.0, 2.0, there), (2.0, 1.0, here)] {
            let merged = CatalogEntry.merge(
                base: base, local: changed(after: local) { $0.parentID = here },
                remote: changed(after: remote) { $0.parentID = there })
            #expect(merged.parentID == parent)
        }
    }

    @Test func trashAndRenameCombine() {
        let trashed = changed(after: 1) { $0.trashedAt = Self.start + 1 }
        let renamed = changed(after: 2) { $0.name = "b" }
        for (local, remote) in [(trashed, renamed), (renamed, trashed)] {
            let merged = CatalogEntry.merge(base: base, local: local, remote: remote)
            #expect(merged.name == "b")
            #expect(merged.trashedAt == Self.start + 1)
        }
    }

    @Test func newerOfRestoreAndTrashWins() {
        var base = base
        base.trashedAt = Self.start
        for (local, remote, isTrashed) in [(1.0, 2.0, true), (2.0, 1.0, false)] {
            let merged = CatalogEntry.merge(
                base: base, local: changed(after: local) { $0.trashedAt = nil },
                remote: changed(after: remote) { $0.trashedAt = Self.start + remote })
            #expect((merged.trashedAt != nil) == isTrashed)
        }
    }

    @Test func withoutBaseNewerVersionWinsWhole() {
        let local = changed(after: 2) { $0.name = "b" }
        let remote = changed(after: 1) { $0.trashedAt = Self.start }
        #expect(CatalogEntry.merge(base: nil, local: local, remote: remote).hasSameState(as: local))
        #expect(CatalogEntry.merge(base: nil, local: remote, remote: local) == local)
    }

    /// The server has stored `sent`, also when the other device has changed something else on top of it since.
    @Test(arguments: [false, true]) func returnAfterSentChangeIsAChange(_ isChangedThere: Bool) {
        let folder = FileID()
        let sent = changed(after: 1) { $0.name = "b" }
        let remote = changed(after: isChangedThere ? 9 : 1) {
            $0.name = "b"
            if isChangedThere { $0.parentID = folder }
        }
        let merged = CatalogEntry.merge(base: base, sent: [sent], local: changed(after: 2) { _ in }, remote: remote)
        #expect(merged.name == "a")
        #expect(merged.parentID == remote.parentID)
    }

    @Test(arguments: [(3.0, "there"), (1.5, "a")]) func returnCompetesWithNewerRename(_ time: Double, _ name: String) {
        let merged = CatalogEntry.merge(
            base: base, sent: [changed(after: 1) { $0.name = "b" }], local: changed(after: 2) { _ in },
            remote: changed(after: time) { $0.name = "there" })
        #expect(merged.name == name)
    }

    @Test func deletionWinsOverNewerChange() {
        let deleted = base.tombstone(at: Self.start + 1)
        let renamed = changed(after: 2) { $0.name = "b" }
        #expect(CatalogEntry.merge(base: base, local: renamed, remote: deleted) == deleted)
        #expect(CatalogEntry.merge(base: base, local: deleted, remote: renamed) == deleted)
    }

    @Test func unicodeFormIsAChange() {
        let (composed, decomposed) = ("\u{e9}", "e\u{301}")
        var base = base
        base.name = composed
        let merged = CatalogEntry.merge(
            base: base, local: changed(after: 1) { $0.name = decomposed },
            remote: changed(after: 2) { $0.name = composed })
        #expect(merged.name.utf8.elementsEqual(decomposed.utf8))
    }
}
