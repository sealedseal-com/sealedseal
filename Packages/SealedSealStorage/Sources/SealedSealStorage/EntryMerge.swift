import Foundation
import SealedSealCore

extension CatalogEntry {
    /// Merges an unsent change with the version from iCloud, both made from `base`, the version they last had in common.
    ///
    /// A field changed only on one side keeps that change. Of two different changes the one from the version with the
    /// newer `modifiedAt` wins, and the one from iCloud when they are equal. Without a `base` every field that differs
    /// counts as changed on both sides. A permanent deletion wins over everything. What never changes after the import,
    /// and `modifiedAt`, is taken from iCloud.
    ///
    /// `sent` are the versions sent from this device since `base` with no answer. The version from iCloud may be made from
    /// any of them, so a value it has from them was not changed there, and a return to the value of `base` is a change.
    static func merge(
        base: CatalogEntry?, sent: [CatalogEntry] = [], local: CatalogEntry, remote: CatalogEntry
    ) -> CatalogEntry {
        if remote.deletedAt != nil { return remote }
        if local.deletedAt != nil { return local }
        let isLocalNewer = local.modifiedAt > remote.modifiedAt
        let known = sent + (base.map { [$0] } ?? [])

        func takesLocal(_ isSame: (CatalogEntry, CatalogEntry) -> Bool) -> Bool {
            if known.isEmpty { return isLocalNewer }
            if known.allSatisfy({ isSame(local, $0) }) { return false }
            return known.contains { isSame(remote, $0) } || isLocalNewer
        }

        var merged = remote
        if takesLocal({ $0.hasSameName(as: $1) }) { merged.name = local.name }
        if takesLocal({ $0.parentID == $1.parentID }) { merged.parentID = local.parentID }
        if takesLocal({ $0.trashedAt == $1.trashedAt }) { merged.trashedAt = local.trashedAt }
        return merged
    }

    /// Whether the entries agree in everything a user can change.
    func hasSameState(as other: CatalogEntry) -> Bool {
        hasSameName(as: other) && parentID == other.parentID && trashedAt == other.trashedAt
            && deletedAt == other.deletedAt
    }

    /// Compared as bytes, because `==` ignores the Unicode form.
    func hasSameName(as other: CatalogEntry) -> Bool {
        name.utf8.elementsEqual(other.name.utf8)
    }

    /// Successive changes always grow, so a device whose clock is behind can still change what it has seen. The version
    /// confirmed by iCloud is never newer than the current one, so comparing with the current one is enough.
    mutating func markModified(at time: Date) {
        modifiedAt = max(time, modifiedAt + 0.001)
    }
}
