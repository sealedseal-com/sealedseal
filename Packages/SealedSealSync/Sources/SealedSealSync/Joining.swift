import Foundation
import SealedSealCore
import SealedSealStorage

/// The vault in iCloud, for a device that does not have it yet. Every request is sent once: the user waits for the answer
/// and can try again.
public struct CloudVault: Sendable {
    /// Never logged.
    public let account: String
    public let header: VaultHeader
    private let systemFields: Data?

    /// `false` only when the server said that there is none. A vault of a newer version of the app exists too.
    public static func exists(in cloud: any CloudDatabase) async throws -> Bool {
        _ = try await cloud.accountID()
        do {
            return try await !cloud.existing([SyncStore.headerName], in: .catalog).isEmpty
        } catch CloudError.zoneMissing, CloudError.zoneDeletedByUser {
            return false
        }
    }

    /// `nil` when there is none.
    public static func load(from cloud: any CloudDatabase) async throws -> CloudVault? {
        let account = try await cloud.accountID()
        do {
            guard let record = try await cloud.record(SyncStore.headerName, in: .catalog) else { return nil }
            return CloudVault(
                account: account, header: try decodedHeader(record), systemFields: record.systemFields)
        } catch CloudError.zoneMissing, CloudError.zoneDeletedByUser {
            return nil
        }
    }

    /// Saves a changed header, unless another device has changed it since `load`. After an error it may be saved too.
    public func replaceHeader(with new: VaultHeader, in cloud: any CloudDatabase) async throws {
        let record = CloudRecord(
            name: SyncStore.headerName, sealed: try VaultStore.encoded(new), systemFields: systemFields)
        let results = try await cloud.save([record], in: .catalog, policy: .ifServerRecordUnchanged)
        guard let result = results[record.name] else { throw CloudError.refusedWithBatch }
        _ = try result.get()
    }

    static func decodedHeader(_ record: CloudRecord) throws -> VaultHeader {
        do {
            return try JSONDecoder().decode(VaultHeader.self, from: record.sealed)
        } catch let error as CoreError {
            throw error
        } catch {
            throw CoreError.corruptedHeader
        }
    }
}
