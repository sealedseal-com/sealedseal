import SealedSealCore
import SealedSealStorage
import SealedSealUI

extension StoredVaultService {
    public func status(of id: FileID) async throws -> SealedSealUI.ItemStatus {
        let store = try openStore()
        let (transfers, moving) = (engine?.transfers ?? [:], syncStatus.transferring)
        let (waiting, elsewhere) = (syncStatus.waitingForWiFi, syncStatus.uploadsElsewhere)
        return try await mappingErrors {
            SealedSealUI.ItemStatus(
                try await store.status(
                    of: id, transfers: transfers, moving: moving, waitingForWiFi: waiting, elsewhere: elsewhere))
        }
    }

    public func setShownItems(_ ids: Set<FileID>) async {
        guard (try? openStore()) != nil else { return }
        shownItems = ids
        await engine?.setShown(ids)
    }
}
