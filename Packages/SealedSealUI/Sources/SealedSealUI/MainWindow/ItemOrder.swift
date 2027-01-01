import Foundation
import SealedSealCore

extension CatalogEntry {
    /// The date in the list and in the order by date: the original one of a file, or when the item was added.
    var shownDate: Date { kind == .folder ? createdAt : originalDate ?? createdAt }
}

/// The order of the items in a folder. One for the whole vault on this device; the trash does not use it.
struct ItemOrder: Equatable, Sendable {
    enum Criterion: String, CaseIterable, Sendable {
        case name, date, size, type
    }

    var criterion: Criterion
    var isAscending: Bool

    static let standard = ItemOrder(criterion: .name, isAscending: true)

    /// The order after the user picks a criterion: the one already chosen turns the direction. Dates start with the
    /// newest and sizes with the largest.
    func choosing(_ new: Criterion) -> ItemOrder {
        if new == criterion { return ItemOrder(criterion: new, isAscending: !isAscending) }
        return ItemOrder(criterion: new, isAscending: new == .name || new == .type)
    }

    // MARK: Setting

    private static let key = "itemOrder"

    init(criterion: Criterion, isAscending: Bool) {
        self.criterion = criterion
        self.isAscending = isAscending
    }

    /// The standard order when nothing valid is stored.
    init(from defaults: UserDefaults) {
        let parts = (defaults.object(forKey: Self.key) as? String ?? "").split(separator: " ")
        guard parts.count == 2, let criterion = Criterion(rawValue: String(parts[0])),
            ["ascending", "descending"].contains(parts[1])
        else {
            self = .standard
            return
        }
        self.init(criterion: criterion, isAscending: parts[1] == "ascending")
    }

    func store(in defaults: UserDefaults) {
        defaults.set("\(criterion.rawValue) \(isAscending ? "ascending" : "descending")" as Any?, forKey: Self.key)
    }

    // MARK: Sorting

    /// The items by name as the Finder sorts them, equal names by their identifiers. Outside the main actor, because
    /// comparing names is the slow part. Items the vault has already sorted take only one pass.
    static func byName(_ items: [CatalogEntry], locale: Locale = .current) async -> [CatalogEntry] {
        // The options of `localizedStandardCompare`, which takes no locale.
        let options: String.CompareOptions = [.caseInsensitive, .numeric, .widthInsensitive, .forcedOrdering]
        return items.sorted { first, second in
            switch first.name.compare(second.name, options: options, locale: locale) {
            case .orderedAscending: true
            case .orderedDescending: false
            case .orderedSame: first.id.bytes.lexicographicallyPrecedes(second.id.bytes)
            }
        }
    }

    /// Folders first, equal items by name. Compares only numbers, so it is fast enough for the main actor.
    /// - Parameter items: The result of `byName`.
    func sorted(_ items: [CatalogEntry]) -> [CatalogEntry] {
        let folders = items.filter { $0.kind == .folder }
        let files = items.filter { $0.kind != .folder }
        switch criterion {
        case .name:
            return isAscending ? folders + files : folders.reversed() + files.reversed()
        case .date:
            return sorted(folders, by: \.shownDate) + sorted(files, by: \.shownDate)
        case .size:
            return folders + sorted(files) { $0.layout?.plaintextLength }
        case .type:
            let ranks = Self.typeRanks(of: files)
            return folders + sorted(files) { ranks[TypeKey($0)] }
        }
    }

    /// Items without a value are last in both directions.
    private func sorted<Value: Comparable>(
        _ items: [CatalogEntry], by value: (CatalogEntry) -> Value?
    ) -> [CatalogEntry] {
        let keys = items.map(value)
        return items.indices.sorted { first, second in
            switch (keys[first], keys[second]) {
            case (let one?, let other?) where one != other: isAscending ? one < other : one > other
            case (.some, nil): true
            case (nil, .some): false
            default: first < second
            }
        }.map { items[$0] }
    }

    /// What `typeTitle` depends on.
    private struct TypeKey: Hashable {
        let kind: EntryKind
        let filenameExtension: String

        init(_ entry: CatalogEntry) {
            kind = entry.kind
            filenameExtension = entry.kind == .other ? (entry.name as NSString).pathExtension : ""
        }
    }

    /// The place of each type by the title the user sees. The system is asked only once about each extension.
    private static func typeRanks(of files: [CatalogEntry]) -> [TypeKey: Int] {
        var titles: [TypeKey: String] = [:]
        for file in files {
            let key = TypeKey(file)
            if titles[key] == nil { titles[key] = String(localized: file.typeTitle) }
        }
        let order = Set(titles.values).sorted { $0.localizedStandardCompare($1) == .orderedAscending }
        let places = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return titles.compactMapValues { places[$0] }
    }
}
