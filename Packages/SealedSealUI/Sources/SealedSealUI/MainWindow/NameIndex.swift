import Foundation
import SealedSealCore

/// An item outside of the trash and the folder it is shown in; `entry.parentID` may name a folder that does not exist.
struct PlacedEntry: Sendable {
    let entry: CatalogEntry
    let parent: FileID?
}

/// The names of the whole vault prepared for searching, only in memory.
///
/// Folding and sorting take the most time, so they are done once. Then a search only compares bytes.
struct NameIndex: Sendable {
    /// In the order of the results: folders first, then by name.
    private var items: [(entry: CatalogEntry, key: [UInt8])] = []
    private var placed: [FileID: PlacedEntry] = [:]

    /// `nil` when the task was cancelled.
    @concurrent static func make(of tree: [PlacedEntry]) async -> NameIndex? {
        var index = NameIndex()
        let sorted = tree.sorted { first, second in
            let (first, second) = (first.entry, second.entry)
            guard (first.kind == .folder) == (second.kind == .folder) else { return first.kind == .folder }
            switch first.name.localizedStandardCompare(second.name) {
            case .orderedAscending: return true
            case .orderedDescending: return false
            case .orderedSame: return first.id.bytes.lexicographicallyPrecedes(second.id.bytes)
            }
        }
        index.items.reserveCapacity(sorted.count)
        for item in sorted {
            if Task.isCancelled { return nil }
            // An item that was moved while the tree was read can be in it twice.
            guard index.placed[item.entry.id] == nil else { continue }
            index.items.append((item.entry, Array(fold(item.entry.name).utf8)))
            index.placed[item.entry.id] = item
        }
        return index
    }

    /// The words of a text; each has to be in the name.
    static func words(in text: String) -> [[UInt8]] {
        fold(text).split(whereSeparator: \.isWhitespace).map { Array($0.utf8) }
    }

    /// Without case and accents, also for names from other systems that store accents separately. The keyboard of iPhone
    /// writes other quotation marks and dashes than most names have.
    private static func fold(_ text: String) -> String {
        var folded = text.folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil)
        for (marks, plain) in [("‘’‚", "'"), ("“”„", "\""), ("–—", "-")] where folded.contains(where: marks.contains) {
            folded = String(folded.map { marks.contains($0) ? Character(plain) : $0 })
        }
        return folded.precomposedStringWithCanonicalMapping
    }

    func entries(with words: [[UInt8]]) -> [CatalogEntry] {
        items.filter { item in words.allSatisfy { Self.contains($0, in: item.key) } }.map(\.entry)
    }

    private static func contains(_ word: [UInt8], in key: [UInt8]) -> Bool {
        key.withUnsafeBytes { key in
            word.withUnsafeBytes { word in
                guard let start = key.baseAddress, let wanted = word.baseAddress else { return word.isEmpty }
                return memmem(start, key.count, wanted, word.count) != nil
            }
        }
    }

    func contains(_ id: FileID) -> Bool { placed[id] != nil }

    /// `nil` for the top level.
    func parent(of id: FileID) -> FileID? { placed[id]?.parent }

    /// From the top level down. Of a very deep path only the end, because no more fits on the screen.
    func folderNames(above id: FileID) -> [String] {
        var names: [String] = []
        var parent = parent(of: id)
        while let id = parent, let folder = placed[id] {
            guard names.count < 6 else { return ["…"] + names.reversed() }
            names.append(folder.entry.name)
            parent = folder.parent
        }
        return names.reversed()
    }
}
