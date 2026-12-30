import Foundation

/// A transfer with everything needed to continue it after a restart of the app.
public struct Job: Codable, Equatable, Sendable {
    public enum Work: Codable, Equatable, Sendable {
        case upload(TransferPlan)
        case download(TransferPlan)
        case createCatalog(CatalogPlan)
    }

    public let work: Work
    /// Finished units: chunks, or batches of catalog records.
    public internal(set) var done: Set<Int> = []
    /// Time spent running, including waiting for the network or the server, excluding pauses.
    public internal(set) var seconds: TimeInterval = 0
    /// How many times the job was started or resumed.
    public internal(set) var runs = 0
    public internal(set) var retries = RetryCount()

    public init(_ work: Work) { self.work = work }

    public var unitCount: Int {
        switch work {
        case .upload(let plan), .download(let plan): plan.chunkCount
        case .createCatalog(let plan): plan.batchCount
        }
    }

    public var totalBytes: Int { (0..<unitCount).reduce(0) { $0 + size(ofUnit: $1) } }
    public var doneBytes: Int { done.reduce(0) { $0 + size(ofUnit: $1) } }
    public var bytesPerSecond: Double { seconds > 0 ? Double(doneBytes) / seconds : 0 }

    private func size(ofUnit unit: Int) -> Int {
        switch work {
        case .upload(let plan), .download(let plan): return plan.size(ofChunk: unit)
        case .createCatalog(let plan):
            let batch = plan.batch(unit)
            return batch.items.count * plan.bytes(of: batch.kind)
        }
    }
}

/// Keeps the unfinished job on disk. It holds only identifiers and numbers.
public struct JobJournal: Sendable {
    private let file: URL

    public init(file: URL) { self.file = file }

    public func load() throws -> Job? {
        guard FileManager.default.fileExists(atPath: file.path) else { return nil }
        return try JSONDecoder().decode(Job.self, from: Data(contentsOf: file))
    }

    public func save(_ job: Job) throws {
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(job).write(to: file, options: .atomic)
    }

    public func clear() throws {
        guard FileManager.default.fileExists(atPath: file.path) else { return }
        try FileManager.default.removeItem(at: file)
    }
}
