import Foundation
import SealedSealCore
import SealedSealStorage
import SealedSealUI

/// Files that the share extension left for this vault in the shared container.
extension StoredVaultService {
    public func takeOverSharedFiles() async throws -> [SharedFileProblem] {
        guard let task = try startTakeOver() else { return [] }
        return try await task.value
    }

    /// Runs outside the call, so that an unlocking does not wait for large files. One at a time: a file that came during
    /// the running take-over is found by the next one. `lock` ends it by closing the vault.
    @discardableResult
    func startTakeOver() throws -> Task<[SharedFileProblem], any Error>? {
        let store = try openStore()
        guard let handoff else { return nil }
        let previous = takeOver
        let task = Task { [weak self] in
            _ = await previous?.result
            let report = try await mappingErrors { try await store.takeOverHandoff(from: handoff) }
            if !report.added.isEmpty { await self?.sharedFilesWereAdded() }
            return report.problems.map(SharedFileProblem.init)
        }
        takeOver = task
        return task
    }

    /// The interface loads the catalog again and the files are sent to iCloud, as after an import.
    private func sharedFilesWereAdded() async {
        syncStatus.update { $0.catalogVersion += 1 }
        await engine?.vaultChanged()
        await engine?.transferRequested()
    }

    /// Tells the extension which vault there is and whether it can ask for its key. A failure is not an error here: with
    /// an old description the extension saves nothing, or leaves files that wait for their vault. The next call repairs it.
    func describeVaultForExtension() {
        guard let handoff else { return }
        let header: VaultHeader?
        do { header = try VaultStore.storedHeader(at: root) } catch { return }
        guard let header else {
            try? HandoffDescriptor.remove(from: handoff)
            return
        }
        let descriptor = HandoffDescriptor(
            vaultID: header.vaultID, isBiometricsOn: biometrics?.status(of: header.vaultID).key == .on)
        guard descriptor != HandoffDescriptor.read(from: handoff) else { return }
        try? descriptor.write(to: handoff)
    }
}

extension SharedFileProblem {
    fileprivate init(_ problem: HandoffProblem) {
        self =
            switch problem {
            case .newerVersion: .newerVersion
            case .damaged: .damaged
            case .failed(let error): .failed(VaultError(mapping: error))
            }
    }
}
