import Foundation

/// Operations that the system goes on with while the app is suspended or closed. It keeps their answers for the next
/// start of the app, but may forget them after a day.
///
/// A cancellation of the task that waits for an operation cancels the operation too. When the app ends, it goes on.
public protocol BackgroundUploads: Sendable {
    /// Sends the chunks in one operation and waits for its answer. Without `allowsCellular` the operation waits for another
    /// network, also without the app, or ends with `CloudError.offline`. `willStart` gets its identifier before it starts.
    /// `progress` gets the name of a chunk and its finished part, which is not a confirmation.
    func send(
        _ chunks: [ChunkFile], allowsCellular: Bool, willStart: @escaping @Sendable (String) async throws -> Void,
        progress: @escaping @Sendable (String, Double) -> Void
    ) async throws -> UploadAnswer

    /// Waits for the answer of an operation started before, perhaps by the app before it was closed. `nil` when the system
    /// does not know it.
    func attach(
        to operation: String, progress: @escaping @Sendable (String, Double) -> Void
    ) async throws -> UploadAnswer?

    /// Does not wait. Whoever waits for the answer gets one.
    func cancel(_ operation: String)
}

/// A sealed chunk, named as in iCloud.
public struct ChunkFile: Sendable {
    public let name: String
    public let file: URL

    public init(name: String, file: URL) { (self.name, self.file) = (name, file) }
}

/// The end of an operation.
public struct UploadAnswer: Sendable {
    /// By the name of the chunk. Only a success here is a confirmation.
    public var results: [String: Result<Void, CloudError>]
    /// Of the chunks that are not in `results`.
    public var error: CloudError?

    public init(results: [String: Result<Void, CloudError>], error: CloudError?) {
        (self.results, self.error) = (results, error)
    }
}
