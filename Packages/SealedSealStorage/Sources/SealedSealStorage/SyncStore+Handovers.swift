import Foundation
import SealedSealCore

/// Chunks handed over to the system, which sends them also while the app is suspended or closed. Kept until the answer is
/// known, so that the next start of the app finds it and nothing is sent twice.
public struct Handover: Sendable, Equatable, Codable {
    public struct Chunk: Sendable, Hashable, Codable {
        private let file: String
        public let index: Int

        public init(_ index: Int, of id: FileID) { (file, self.index) = (id.hex, index) }

        /// `nil` only for a damaged record.
        public var id: FileID? { FileID(hex: file) }
    }

    /// Of the operation in the system. Never logged.
    public let operation: String
    public var chunks: [Chunk]
    /// `SyncStore.suspensions` from before the chunks were sent.
    public let suspensions: Int
    /// Missing in records from before #239, whose operations use any network.
    private let isOnlyForWiFi: Bool?

    /// Whether the system may send the chunks over cellular data.
    public var allowsCellular: Bool { isOnlyForWiFi != true }

    public init(operation: String, chunks: [Chunk], suspensions: Int, allowsCellular: Bool = true) {
        (self.operation, self.chunks, self.suspensions) = (operation, chunks, suspensions)
        isOnlyForWiFi = !allowsCellular
    }
}

extension SyncStore {
    private static func key(_ operation: String) -> String { "handover.\(operation)" }

    /// To be called before the operation starts. An operation the store does not know could never confirm anything.
    public func addHandover(_ handover: Handover) throws {
        try setValue(JSONEncoder().encode(handover), of: Self.key(handover.operation))
    }

    public func removeHandover(_ operation: String) throws {
        try database.run("DELETE FROM meta WHERE key = ?", [.text(Self.key(operation))])
    }

    public func handovers() throws -> [Handover] {
        try database.rows("SELECT value FROM meta WHERE key LIKE 'handover.%' ORDER BY rowid").compactMap {
            // What cannot be read is as good as forgotten: its chunks are sent again.
            Self.data($0[0]).flatMap { try? JSONDecoder().decode(Handover.self, from: $0) }
        }
    }
}
