import Foundation
import SealedSealCore

/// A catalog entry with the random name of the record it is stored in.
struct StoredEntry: Sendable, Equatable {
    let recordName: String
    var entry: CatalogEntry
}

/// The folder tree, kept only in memory.
///
/// The stored `parentID` of an entry can be unusable: the folder is missing or is not a folder, or the entries form
/// a cycle after concurrent moves on two devices. Such an entry is shown in the root and its `parentID` is not changed.
/// In a cycle it is the member with the smallest identifier, so every device shows the same tree.
/// While the catalog is still arriving, entries with an unusable folder are not shown in the root, and later not those
/// that wait for a folder on its way.
struct CatalogIndex: Sendable {
    private static let maximumNameLength = 255

    private var entries: [FileID: StoredEntry] = [:]
    /// Children by the stored `parentID`, usable or not.
    private var childrenByParent: [FileID?: Set<FileID>] = [:]
    /// Keys of `childrenByParent` that are not an existing folder.
    private var unusableParents: Set<FileID> = []
    /// The member of each cycle that is shown in the root.
    private var cycleRoots: Set<FileID> = []

    var hidesOrphans: Bool
    /// Entries that wait for their folder and are shown nowhere until it arrives.
    var waitingForFolder: Set<FileID> = []
    /// Folders and files known to be deleted, so nobody waits for them.
    private var deleted: Set<FileID>

    /// If an identifier repeats, the last entry wins.
    init(_ entries: [StoredEntry] = [], hidesOrphans: Bool = false, deleted: Set<FileID> = []) {
        (self.hidesOrphans, self.deleted) = (hidesOrphans, deleted)
        for stored in entries { self.entries[stored.entry.id] = stored }
        for (id, stored) in self.entries { childrenByParent[stored.entry.parentID, default: []].insert(id) }
        for case let parent? in childrenByParent.keys where !isFolder(parent) { unusableParents.insert(parent) }
        findAllCycles()
    }

    mutating func upsert(_ stored: StoredEntry) {
        deleted.remove(stored.entry.id)
        replace(stored.entry.id, with: stored)
    }

    /// Entries inside a removed folder stay and are shown in the root.
    mutating func remove(_ id: FileID) {
        recordDeletion(of: id)
        replace(id, with: nil)
    }

    /// Of an entry that may have never been here.
    mutating func recordDeletion(of id: FileID) { deleted.insert(id) }

    subscript(id: FileID) -> StoredEntry? { entries[id] }

    /// Entries whose folder is missing or is not a folder.
    var orphans: Set<FileID> { unusableParents.reduce(into: []) { $0.formUnion(childrenByParent[$1, default: []]) } }

    /// Entries whose folder has never been here, so it may still arrive.
    var entriesOfUnknownFolders: Set<FileID> {
        unusableParents.reduce(into: []) { result, parent in
            guard entries[parent] == nil, !deleted.contains(parent) else { return }
            result.formUnion(childrenByParent[parent, default: []])
        }
    }

    /// All entries in no particular order.
    var all: [StoredEntry] { Array(entries.values) }

    /// The content of a folder sorted by name, `nil` for the root. Without items in the trash, so a folder
    /// in the trash has no children here.
    func children(of parent: FileID?) -> [CatalogEntry] {
        liveChildren(of: parent).sorted { first, second in
            switch first.name.localizedStandardCompare(second.name) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: first.id.precedes(second.id)
            }
        }
    }

    /// The folders the item is in, the nearest first.
    func ancestors(of id: FileID) -> [CatalogEntry] {
        var result: [CatalogEntry] = []
        var current = shownParent(of: id)
        while let parent = current, let stored = entries[parent] {
            result.append(stored.entry)
            current = shownParent(of: parent)
        }
        return result
    }

    /// Everything inside the item, in no particular order. `includingTrash: false` leaves out what was moved to the trash
    /// from inside it; the item itself may be in the trash.
    func descendants(of id: FileID, includingTrash: Bool = true) -> [StoredEntry] {
        var result: [StoredEntry] = []
        var pending = [id]
        while let parent = pending.popLast() {
            for child in shownChildren(of: parent) {
                guard let stored = entries[child], includingTrash || stored.entry.trashedAt == nil else { continue }
                result.append(stored)
                if stored.entry.kind == .folder { pending.append(child) }
            }
        }
        return result
    }

    /// Whether the item itself or a folder it is in was moved to the trash.
    func isInTrash(_ id: FileID) -> Bool {
        entries[id]?.entry.trashedAt != nil || ancestors(of: id).contains { $0.trashedAt != nil }
    }

    /// The items that were moved to the trash themselves, the newest first.
    func trashed() -> [CatalogEntry] {
        entries.values.map(\.entry).filter { $0.trashedAt != nil }.sorted { first, second in
            let (firstDate, secondDate) = (first.trashedAt ?? .distantPast, second.trashedAt ?? .distantPast)
            return firstDate == secondDate ? first.id.precedes(second.id) : firstDate > secondDate
        }
    }

    func checkMove(_ id: FileID, into parent: FileID?) throws {
        guard entries[id] != nil else { throw StorageError.itemNotFound }
        guard let parent else { return }
        guard entries[parent] != nil, !isInTrash(parent) else { throw StorageError.itemNotFound }
        guard isFolder(parent) else { throw StorageError.notAFolder }
        guard parent != id, !ancestors(of: parent).contains(where: { $0.id == id }) else {
            throw StorageError.wouldCreateCycle
        }
    }

    /// The name itself, or with the lowest free number from 2 when a live item in the folder already has it.
    /// Expects a name from `validatedName`.
    func availableName(for name: String, in parent: FileID?) -> String {
        let taken = Set(liveChildren(of: parent).map { Self.comparisonKey($0.name) })
        var candidate = name
        var number = 2
        while taken.contains(Self.comparisonKey(candidate)) {
            candidate = Self.numberedName(name, number)
            number += 1
        }
        return candidate
    }

    /// The name without whitespace at both ends; its Unicode form does not change.
    static func validatedName(_ name: String) throws -> String {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        // Scalars, because "/" followed by a combining mark is a different `Character`.
        guard !trimmed.isEmpty, trimmed != ".", trimmed != "..", trimmed.utf8.count <= maximumNameLength,
            !trimmed.unicodeScalars.contains(where: { $0 == "/" || $0 == "\0" })
        else { throw StorageError.invalidName }
        return trimmed
    }
}

// MARK: - Names

extension CatalogIndex {
    private static func comparisonKey(_ name: String) -> String {
        name.precomposedStringWithCanonicalMapping.folding(options: .caseInsensitive, locale: nil)
            .precomposedStringWithCanonicalMapping
    }

    private static func numberedName(_ name: String, _ number: Int) -> String {
        let (base, fileExtension) = splitExtension(name)
        return shortened(base, suffix: " \(number)\(fileExtension)")
            ?? shortened(name, suffix: " \(number)")
            ?? "\(number)"
    }

    /// The base shortened by whole characters so that the result fits the limit; `nil` if nothing of it would remain.
    private static func shortened(_ base: String, suffix: String) -> String? {
        var base = base
        while !base.isEmpty, base.utf8.count + suffix.utf8.count > maximumNameLength { base.removeLast() }
        return base.isEmpty ? nil : base + suffix
    }

    /// The extension includes the dot. Text with a space is not an extension ("Dr. Novák").
    private static func splitExtension(_ name: String) -> (base: String, fileExtension: String) {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return (name, "") }
        let fileExtension = name[dot...]
        guard fileExtension.count > 1, !fileExtension.contains(where: \.isWhitespace) else { return (name, "") }
        return (String(name[..<dot]), String(fileExtension))
    }
}

// MARK: - Structure

extension CatalogIndex {
    private func isFolder(_ id: FileID) -> Bool { entries[id]?.entry.kind == .folder }

    /// The stored parent if it is an existing folder; following it can lead into a cycle.
    private func usableParent(of id: FileID) -> FileID? {
        guard let parent = entries[id]?.entry.parentID, isFolder(parent) else { return nil }
        return parent
    }

    /// The folder the item is shown in, `nil` for the root; following it always ends.
    private func shownParent(of id: FileID) -> FileID? {
        cycleRoots.contains(id) ? nil : usableParent(of: id)
    }

    private func shownChildren(of parent: FileID?) -> [FileID] {
        if let parent {
            guard isFolder(parent) else { return [] }
            return childrenByParent[parent, default: []].filter { !cycleRoots.contains($0) }
        }
        return Array(childrenByParent[nil, default: []]) + (hidesOrphans ? [] : orphans.subtracting(waitingForFolder))
            + cycleRoots
    }

    private func liveChildren(of parent: FileID?) -> [CatalogEntry] {
        if let parent, isInTrash(parent) { return [] }
        return shownChildren(of: parent).compactMap { entries[$0]?.entry }.filter { $0.trashedAt == nil }
    }

    /// Only a cycle through the changed entry can end or arise.
    private mutating func replace(_ id: FileID, with stored: StoredEntry?) {
        if let root = Self.smallest(cycle(through: id)) { cycleRoots.remove(root) }
        if let old = entries[id] {
            let parent = old.entry.parentID
            childrenByParent[parent]?.remove(id)
            if childrenByParent[parent]?.isEmpty == true { childrenByParent[parent] = nil }
            entries[id] = nil
            updateUsability(of: parent)
        }
        if let stored {
            entries[id] = stored
            childrenByParent[stored.entry.parentID, default: []].insert(id)
            updateUsability(of: stored.entry.parentID)
        }
        updateUsability(of: id)
        if let root = Self.smallest(cycle(through: id)) { cycleRoots.insert(root) }
    }

    private mutating func updateUsability(of parent: FileID?) {
        guard let parent else { return }
        if childrenByParent[parent] != nil, !isFolder(parent) {
            unusableParents.insert(parent)
        } else {
            unusableParents.remove(parent)
        }
    }

    /// The members of the cycle the entry is part of; empty if there is none.
    private func cycle(through id: FileID) -> [FileID] {
        var path = [id]
        var visited: Set<FileID> = [id]
        var current = id
        while let parent = usableParent(of: current) {
            if parent == id { return path }
            // A cycle further up that the entry is not part of.
            guard visited.insert(parent).inserted else { return [] }
            path.append(parent)
            current = parent
        }
        return []
    }

    /// Visits every entry once, so the time does not grow with the depth of the tree.
    private mutating func findAllCycles() {
        var finished: Set<FileID> = []
        for id in entries.keys {
            var path: [FileID] = []
            var positions: [FileID: Int] = [:]
            var current: FileID? = id
            while let next = current, !finished.contains(next) {
                if let start = positions[next] {
                    if let root = Self.smallest(path[start...]) { cycleRoots.insert(root) }
                    break
                }
                positions[next] = path.count
                path.append(next)
                current = usableParent(of: next)
            }
            finished.formUnion(path)
        }
    }

    private static func smallest(_ ids: some Sequence<FileID>) -> FileID? {
        ids.min { $0.precedes($1) }
    }
}

extension FileID {
    /// Byte order.
    fileprivate func precedes(_ other: FileID) -> Bool { bytes.lexicographicallyPrecedes(other.bytes) }
}
