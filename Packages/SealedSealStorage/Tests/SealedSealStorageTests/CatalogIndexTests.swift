import Foundation
import SealedSealCore
import Testing

@testable import SealedSealStorage

@Suite struct CatalogIndexTests {
    /// Identifiers with a higher number are higher in byte order.
    private func fileID(_ number: Int) throws -> FileID {
        let tail = withUnsafeBytes(of: UInt64(number).bigEndian) { Data($0) }
        return try FileID(bytes: Data(count: 8) + tail)
    }

    private func stored(
        _ number: Int, _ name: String, in parent: Int? = nil, kind: EntryKind = .folder, trashedAt: TimeInterval? = nil
    ) throws -> StoredEntry {
        let date = Date(timeIntervalSince1970: 1_000)
        let entry = CatalogEntry(
            id: try fileID(number), parentID: try parent.map(fileID), name: name, kind: kind, layout: nil,
            createdAt: date, modifiedAt: date, trashedAt: trashedAt.map(Date.init(timeIntervalSince1970:)))
        return StoredEntry(recordName: "record-\(number)", entry: entry)
    }

    private func names(_ entries: [CatalogEntry]) -> [String] { entries.map(\.name) }

    @Test func childrenAreSortedAndWithoutTrash() throws {
        let index = CatalogIndex([
            try stored(1, "10.pdf", kind: .pdf), try stored(2, "9.pdf", kind: .pdf),
            try stored(3, "1.pdf", kind: .pdf, trashedAt: 5),
            try stored(5, "same", in: 6), try stored(4, "same", in: 6), try stored(6, "folder"),
        ])
        #expect(names(index.children(of: nil)) == ["9.pdf", "10.pdf", "folder"])
        #expect(try index.children(of: fileID(6)).map(\.id) == [fileID(4), fileID(5)])
        #expect(index.all.count == 6)
    }

    @Test func trashedFolderHidesItsContent() throws {
        let index = CatalogIndex([
            try stored(1, "folder", trashedAt: 5), try stored(2, "inner", in: 1),
            try stored(3, "a.pdf", in: 2, kind: .pdf), try stored(4, "live"),
        ])
        #expect(try index.isInTrash(fileID(3)))
        #expect(try index.isInTrash(fileID(1)))
        #expect(try !index.isInTrash(fileID(4)))
        #expect(names(index.trashed()) == ["folder"])
        #expect(names(index.children(of: nil)) == ["live"])
        #expect(try index.children(of: fileID(2)).isEmpty)
        #expect(try index.descendants(of: fileID(1)).count == 2)
    }

    @Test func trashIsSortedFromNewest() throws {
        let index = CatalogIndex([
            try stored(1, "old", trashedAt: 5), try stored(2, "new", trashedAt: 9),
            try stored(3, "middle", in: 1, trashedAt: 7),
        ])
        #expect(names(index.trashed()) == ["new", "middle", "old"])
        #expect(try names(index.descendants(of: fileID(1)).map(\.entry)) == ["middle"])
    }

    @Test func orphanAppearsInRoot() throws {
        var index = CatalogIndex([
            try stored(1, "a.pdf", in: 9, kind: .pdf), try stored(2, "b.pdf", in: 1, kind: .pdf),
        ])
        #expect(names(index.children(of: nil)) == ["a.pdf", "b.pdf"])
        #expect(try index[fileID(1)]?.entry.parentID == fileID(9))
        #expect(try index.children(of: fileID(1)).isEmpty)
        #expect(try index.ancestors(of: fileID(2)).isEmpty)

        // The folder arrives later and disappears again.
        index.upsert(try stored(9, "folder"))
        #expect(names(index.children(of: nil)) == ["b.pdf", "folder"])
        #expect(try names(index.children(of: fileID(9))) == ["a.pdf"])
        index.remove(try fileID(9))
        #expect(names(index.children(of: nil)) == ["a.pdf", "b.pdf"])
    }

    @Test func cycleAppearsInRoot() throws {
        let entries = [
            try stored(2, "B", in: 1), try stored(1, "A", in: 2), try stored(3, "a.pdf", in: 2, kind: .pdf),
            try stored(4, "self", in: 4),
        ]
        var updated = CatalogIndex()
        entries.forEach { updated.upsert($0) }
        for index in [CatalogIndex(entries), updated] {
            #expect(names(index.children(of: nil)) == ["A", "self"])
            #expect(try names(index.children(of: fileID(1))) == ["B"])
            #expect(try names(index.children(of: fileID(2))) == ["a.pdf"])
            #expect(try names(index.ancestors(of: fileID(3))) == ["B", "A"])
            #expect(try index.ancestors(of: fileID(1)).isEmpty)
            #expect(try index.descendants(of: fileID(1)).count == 2)
            #expect(try index.descendants(of: fileID(4)).isEmpty)
            #expect(try index[fileID(1)]?.entry.parentID == fileID(2))
        }
        // Moving one member out ends the cycle.
        updated.upsert(try stored(2, "B"))
        #expect(names(updated.children(of: nil)) == ["B", "self"])
        #expect(try names(updated.children(of: fileID(2))) == ["A", "a.pdf"])
    }

    @Test func deepTreeDoesNotOverflow() throws {
        let count = 20_000
        let index = CatalogIndex(try (1...count).map { try stored($0, "f", in: $0 == 1 ? nil : $0 - 1) })
        #expect(try index.descendants(of: fileID(1)).count == count - 1)
        #expect(try index.ancestors(of: fileID(count)).count == count - 1)
        #expect(throws: StorageError.wouldCreateCycle) { try index.checkMove(fileID(1), into: fileID(count)) }
    }

    /// Random changes, including cycles, orphans and folders that turn into files, against an index built at once.
    @Test func updatesMatchNewIndex() throws {
        var state: UInt64 = 17
        func random(_ bound: Int) -> Int {
            state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
            return Int((state >> 33) % UInt64(bound))
        }
        let count = 12
        var index = CatalogIndex()
        for _ in 0..<3_000 {
            let number = random(count)
            if random(5) == 0 {
                index.remove(try fileID(number))
            } else {
                let parent = random(6) == 0 ? nil : random(count)
                index.upsert(try stored(number, "n\(number)", in: parent, kind: random(6) == 0 ? .pdf : .folder))
            }
            let rebuilt = CatalogIndex(index.all)
            #expect(index.children(of: nil) == rebuilt.children(of: nil))
            var reachable = index.children(of: nil).count
            for other in 0..<count {
                let children = try index.children(of: fileID(other))
                #expect(try children == rebuilt.children(of: fileID(other)))
                reachable += children.count
            }
            #expect(reachable == index.all.count)
        }
    }

    @Test func moveIntoOwnDescendantIsRefused() throws {
        let index = CatalogIndex([try stored(1, "A"), try stored(2, "B", in: 1), try stored(3, "C", in: 2)])
        for target in 1...3 {
            #expect(throws: StorageError.wouldCreateCycle) { try index.checkMove(fileID(1), into: fileID(target)) }
        }
        try index.checkMove(fileID(3), into: fileID(1))
        try index.checkMove(fileID(3), into: nil)
    }

    @Test func moveIntoFileOrTrashIsRefused() throws {
        let index = CatalogIndex([
            try stored(1, "a.pdf", kind: .pdf), try stored(2, "b.pdf", kind: .pdf),
            try stored(3, "trashed", trashedAt: 5), try stored(4, "inside", in: 3),
        ])
        #expect(throws: StorageError.notAFolder) { try index.checkMove(fileID(1), into: fileID(2)) }
        for target in [3, 4, 9] {
            #expect(throws: StorageError.itemNotFound) { try index.checkMove(fileID(1), into: fileID(target)) }
        }
        #expect(throws: StorageError.itemNotFound) { try index.checkMove(fileID(9), into: nil) }
    }

    @Test(arguments: [
        "", "  \n", ".", "..", " .. ", "a/b", "a/\u{301}b", "a\0b", String(repeating: "ř", count: 128),
    ])
    func invalidNames(name: String) {
        #expect(throws: StorageError.invalidName) { try CatalogIndex.validatedName(name) }
    }

    @Test func validNameKeepsItsForm() throws {
        let decomposed = "smlouve\u{30C}.pdf"
        let result = try CatalogIndex.validatedName(" \t\(decomposed)\n")
        #expect(Array(result.utf8) == Array(decomposed.utf8))
        let longest = String(repeating: "a", count: 255)
        #expect(try CatalogIndex.validatedName(longest) == longest)
    }

    @Test func duplicateNamesGetNumber() throws {
        var index = CatalogIndex([
            try stored(1, "a.jpg", kind: .photo), try stored(2, "2025"), try stored(3, "Dr. Novák"),
            try stored(4, "b.jpg", kind: .photo, trashedAt: 5), try stored(5, "c.jpg", in: 2, kind: .photo),
        ])
        #expect(index.availableName(for: "a.jpg", in: nil) == "a 2.jpg")
        #expect(index.availableName(for: "A.JPG", in: nil) == "A 2.JPG")
        #expect(index.availableName(for: "2025", in: nil) == "2025 2")
        #expect(index.availableName(for: "Dr. Novák", in: nil) == "Dr. Novák 2")
        #expect(index.availableName(for: "b.jpg", in: nil) == "b.jpg")
        #expect(index.availableName(for: "c.jpg", in: nil) == "c.jpg")
        #expect(try index.availableName(for: "c.jpg", in: fileID(2)) == "c 2.jpg")
        index.upsert(try stored(6, "a 2.jpg", kind: .photo))
        #expect(index.availableName(for: "a.jpg", in: nil) == "a 3.jpg")
    }

    @Test func decomposedNameClashes() throws {
        let index = CatalogIndex([try stored(1, "smlouv\u{11B}.pdf", kind: .pdf)])
        let result = index.availableName(for: "smlouve\u{30C}.pdf", in: nil)
        #expect(Array(result.utf8) == Array("smlouve\u{30C} 2.pdf".utf8))
    }

    @Test func longNameStaysWithinLimit() throws {
        func check(_ name: String, _ expected: String) throws {
            let index = CatalogIndex([try stored(1, name, kind: .photo)])
            let result = index.availableName(for: name, in: nil)
            #expect(result == expected)
            #expect(result.utf8.count <= 255)
        }
        func repeated(_ text: String, _ count: Int) -> String { String(repeating: text, count: count) }

        try check("\(repeated("a", 251)).jpg", "\(repeated("a", 249)) 2.jpg")
        // Two-byte characters are never split.
        try check("a\(repeated("ř", 125)).jpg", "a\(repeated("ř", 124)) 2.jpg")
        // An extension that leaves no room for a base name is shortened too.
        try check("a.\(repeated("x", 253))", "a.\(repeated("x", 251)) 2")
    }
}
