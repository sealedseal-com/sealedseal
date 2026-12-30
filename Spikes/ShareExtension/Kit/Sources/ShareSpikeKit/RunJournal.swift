import Foundation
import Synchronization

/// What happened in one run of the extension or in one preparation by the app.
public struct RunRecord: Codable, Sendable, Equatable {
    public struct Line: Codable, Sendable, Equatable {
        public let seconds: Double
        public let text: String
    }

    public let title: String
    public let start: Date
    public internal(set) var lines: [Line] = []
    /// `false` in a stored record means that the system ended the process during the step of the last line.
    public internal(set) var isFinished = false
    /// How long the process certainly ran after the sheet was closed; `nil` when it was not closed.
    public internal(set) var secondsAfterClosing: Double?
}

/// Saves the record after every line, because the system may end the extension at any time.
public final class RunJournal: Sendable {
    /// Returns `false` when the record could not be saved.
    public typealias Save = @Sendable (Data) -> Bool

    /// `false` when the empty record could not be saved, so nothing would be left of the measurement.
    public let isSaved: Bool
    private let save: Save
    private let start = ContinuousClock.now
    private let state: Mutex<RunRecord>

    public init(title: String, now: Date = Date(), save: @escaping Save) {
        let record = RunRecord(title: title, start: now)
        state = Mutex(record)
        self.save = save
        isSaved = Self.write(record, with: save)
    }

    public var record: RunRecord { state.withLock { $0 } }

    public func add(_ text: String) {
        change { $0.lines.append(.init(seconds: (ContinuousClock.now - start) / .seconds(1), text: text)) }
    }

    public func finish() { change { $0.isFinished = true } }

    public func ran(afterClosing seconds: Double) { change { $0.secondsAfterClosing = seconds } }

    /// Oldest first. Data that cannot be read are left out.
    public static func records(from saved: [Data]) -> [RunRecord] {
        saved.compactMap { try? JSONDecoder().decode(RunRecord.self, from: $0) }.sorted { $0.start < $1.start }
    }

    private func change(_ body: (inout RunRecord) -> Void) {
        state.withLock { record in
            body(&record)
            // A lost line must not stop the measurement.
            _ = Self.write(record, with: save)
        }
    }

    private static func write(_ record: RunRecord, with save: Save) -> Bool {
        (try? JSONEncoder().encode(record)).map(save) ?? false
    }
}

/// Follows a process that reports itself regularly after the sheet was closed.
public struct AliveTime: Sendable {
    public enum Verdict: Sendable, Equatable {
        case running
        /// The process stood still, so the system had suspended it. The time before that is what counts.
        case wasSuspended
        case limitReached
    }

    public static let defaultLimit = 180.0

    public private(set) var seconds = 0.0
    private let longestGap: Double
    private let limit: Double

    public init(longestGap: Double = 2, limit: Double = defaultLimit) {
        self.longestGap = longestGap
        self.limit = limit
    }

    public mutating func beat(at now: Double) -> Verdict {
        guard now - seconds <= longestGap else { return .wasSuspended }
        seconds = now
        return now < limit ? .running : .limitReached
    }
}
