import Foundation
import SealedSealCore
import SealedSealStorage

/// What a cycle fetches, and what follows it.
extension SyncEngine {
    /// The first pages of a joined vault are applied at once, so that it can be used before the last one arrives.
    func fetchCatalog() async throws {
        let loaded = try await store.joinedItemCount()
        publisher.update { $0.loadedItems = loaded }
        let afterPage = {
            guard loaded != nil else { return }
            _ = try await self.applyInbox()
            let loaded = try await self.store.joinedItemCount()
            self.publisher.update { $0.loadedItems = loaded }
        }
        try await fetch(.catalog, afterPage: afterPage) { records in
            self.touched.formUnion(records.map(\.name))
            var header: Data?
            var entries: [ReceivedEntry] = []
            for record in records {
                if record.name == SyncStore.headerName {
                    header = record.sealed
                } else if let entry = ReceivedEntry(record) {
                    entries.append(entry)
                }
            }
            return .catalog(entries: entries, header: header)
        }
        if loaded != nil { try await store.finishFetchingJoinedVault() }
    }

    func fetchThumbnails() async throws {
        try await fetch(.thumbnails) { records in
            .thumbnails(
                records.reduce(into: [:]) { thumbnails, record in
                    if let id = FileID(hex: record.name) { thumbnails[id] = record.sealed }
                })
        }
    }

    /// Records deleted in iCloud are ignored, because a deletion is a record of our own.
    private func fetch(
        _ zone: CloudZone, afterPage: () async throws -> Void = {},
        _ changes: ([CloudRecord]) throws -> ReceivedPage.Changes
    ) async throws {
        let cloud = cloud
        var token = try await store.token(of: zone)
        while true {
            do {
                let page = try await request { [token] in try await cloud.changes(in: zone, since: token) }
                let hasReplaced = try await store.receive(
                    ReceivedPage(changes: try changes(page.records), token: page.token))
                if zone == .thumbnails, !page.records.isEmpty {
                    publisher.update {
                        $0.thumbnailVersion += 1
                        if hasReplaced { $0.replacedThumbnailVersion += 1 }
                    }
                }
                try await afterPage()
                guard page.hasMore else { return }
                token = page.token
            } catch CloudError.tokenExpired where token != nil {
                token = nil
            }
        }
    }

    /// Returns whether the open vault has everything that was received.
    func applyInbox() async throws -> Bool {
        guard let vault else { return false }
        do {
            let changes = try await vault.applyInbox()
            if !changes.isEmpty { onChange(changes) }
            // Only here, because a busy vault must not hold back the other states.
            let (unreadable, waiting) = (await vault.unreadableEntryCount, await vault.waitingForFolderCount)
            publisher.update { ($0.unreadableItems, $0.itemsWithoutFolder) = (unreadable, waiting) }
            return true
        } catch StorageError.closed {
            // Locked meanwhile; the inbox waits.
            detach(vault)
            return false
        }
    }
}

extension ReceivedEntry {
    /// `nil` for a record that did not come from the server.
    init?(_ record: CloudRecord) {
        guard let systemFields = record.systemFields else { return nil }
        self.init(name: record.name, sealed: record.sealed, content: record.content ?? 0, systemFields: systemFields)
    }
}
