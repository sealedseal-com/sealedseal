import Foundation

/// The uploads that compare chunk sizes. The uploading device publishes the set last, so the other device
/// never measures an incomplete one. Every run has its own data, so no download can profit from an earlier one.
public struct TestSet: Codable, Equatable, Sendable {
    public struct Run: Codable, Equatable, Sendable {
        public let plan: TransferPlan
        public let parallel: Int
    }

    public let id: String
    public let runs: [Run]

    /// `unit` is 1 MiB; only tests use a smaller one.
    public init(runBytes: Int = 128 << 20, unit: Int = 1 << 20) {
        // One chunk at a time shows how long a seek in a video would wait, more at once show the speed.
        let variants = [(1, 1), (1, 3), (1, 6), (4, 1), (4, 3), (4, 6), (16, 3)]
        id = UUID().uuidString
        runs = (variants + variants.reversed()).map { chunk, parallel in
            Run(plan: TransferPlan(totalBytes: runBytes, chunkSize: chunk * unit), parallel: parallel)
        }
    }
}

public struct StepResult: Codable, Equatable, Sendable {
    public enum Outcome: Codable, Equatable, Sendable {
        case transfer(Job)
        case catalog(CatalogResult)
        case published
    }

    public let outcome: Outcome
    public let parallel: Int
    /// The type of the network at the end of the step.
    public let network: String
}

/// Measurements started with one button, with everything needed to continue after a restart of the app.
public struct Series: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        case upload = "Upload"
        case download = "Download"
        case firstSync = "First sync"
    }

    public enum Step: Codable, Equatable, Sendable {
        case transfer(Job.Work, parallel: Int)
        case loadCatalog(CatalogPlan)
        case publish(TestSet)
    }

    public let kind: Kind
    public let setID: String?
    public let steps: [Step]
    public internal(set) var results: [StepResult] = []
    /// Model and system, never the name of the device.
    public var device = ""
    /// This device has already uploaded or downloaded the same files.
    public private(set) var filesMayBeCached = false
    /// This device has already created or loaded the catalog, which is always the same.
    public private(set) var catalogMayBeCached = false
    public var isDiscarded = false

    public var isFinished: Bool { results.count == steps.count }
    public var canContinue: Bool { !isFinished && !isDiscarded }

    /// Marks what this device may have in a local cache from its earlier series.
    public func after(_ earlier: [Series]) -> Series {
        var series = self
        series.filesMayBeCached = setID != nil && earlier.contains { $0.setID == setID }
        // Every kind of series creates or loads the catalog.
        series.catalogMayBeCached = kind != .upload && !earlier.isEmpty
        return series
    }

    public static func upload(_ set: TestSet, _ catalog: CatalogPlan = CatalogPlan()) -> Series {
        let uploads = set.runs.map { Step.transfer(.upload($0.plan), parallel: $0.parallel) }
        let rest = [Step.transfer(.createCatalog(catalog), parallel: 3), .publish(set)]
        return Series(kind: .upload, setID: set.id, steps: uploads + rest)
    }

    public static func download(_ set: TestSet, _ catalog: CatalogPlan = CatalogPlan()) -> Series {
        let downloads = set.runs.map { Step.transfer(.download($0.plan), parallel: $0.parallel) }
        return Series(kind: .download, setID: set.id, steps: downloads + firstSync(catalog).steps)
    }

    /// Three times, so that one slow moment of the network does not decide.
    public static func firstSync(_ catalog: CatalogPlan = CatalogPlan()) -> Series {
        Series(kind: .firstSync, setID: nil, steps: [Step](repeating: .loadCatalog(catalog), count: 3))
    }
}

/// Runs the steps that have no result yet. An interrupted transfer continues from the journal and its number
/// of runs shows it; an interrupted load of the catalog starts again.
public struct SeriesRunner: Sendable {
    private let store: any CloudStore
    private let journal: JobJournal
    private let retry: RetryPolicy
    private let network: @Sendable () -> String
    private let onJob: @Sendable (JobEvent) -> Void
    private let onCatalog: @Sendable (CatalogLoader.CatalogEvent) -> Void
    private let onStep: @Sendable (Series) async throws -> Void

    /// `onStep` has to save the series; it is called at the start and after every step.
    public init(
        store: any CloudStore,
        journal: JobJournal,
        retry: RetryPolicy = RetryPolicy(),
        network: @escaping @Sendable () -> String,
        onJob: @escaping @Sendable (JobEvent) -> Void = { _ in },
        onCatalog: @escaping @Sendable (CatalogLoader.CatalogEvent) -> Void = { _ in },
        onStep: @escaping @Sendable (Series) async throws -> Void
    ) {
        self.store = store
        self.journal = journal
        self.retry = retry
        self.network = network
        self.onJob = onJob
        self.onCatalog = onCatalog
        self.onStep = onStep
    }

    public func run(_ start: Series) async throws -> Series {
        var series = start
        try await onStep(series)
        while !series.isFinished {
            var parallel = 1
            let outcome: StepResult.Outcome
            switch series.steps[series.results.count] {
            case .transfer(let work, let count):
                parallel = count
                let saved = try journal.load()
                let job = saved.flatMap { $0.work == work ? $0 : nil } ?? Job(work)
                // The journal keeps the finished job until its result is saved with the series.
                let runner = JobRunner(
                    store: store, journal: journal, retry: retry, parallel: count, keepsFinishedJob: true,
                    onEvent: onJob)
                outcome = .transfer(try await runner.run(job))
            case .loadCatalog(let plan):
                let loader = CatalogLoader(store: store, retry: retry, onEvent: onCatalog)
                outcome = .catalog(try await loader.load(plan, withThumbnails: true))
            case .publish(let set):
                try await retry.run(
                    onRetry: { onJob(.retrying(what: "test set", $0, delay: $1)) },
                    { try await store.saveTestSet(set) }
                )
                outcome = .published
            }
            series.results.append(StepResult(outcome: outcome, parallel: parallel, network: network()))
            try await onStep(series)
            try journal.clear()
        }
        return series
    }
}

/// The results as Markdown. Only numbers, the model, the system and the type of the network: no error messages,
/// names or identifiers, so the text can be published as it is.
public enum MeasurementReport {
    public static func text(_ all: [Series]) -> String {
        (["# CloudKit measurement, made-up data only"] + all.map(section)).joined(separator: "\n\n") + "\n"
    }

    static func section(_ series: Series) -> String {
        let state = series.isFinished ? "finished" : "NOT FINISHED"
        var lines = [
            "## \(series.kind.rawValue): \(series.device)", "",
            "\(state), \(series.results.count) of \(series.steps.count) steps",
        ]
        if series.filesMayBeCached {
            lines.append("This device had the files before, they may come from a local cache.")
        }
        if series.catalogMayBeCached {
            lines.append("This device had the catalog before, it may come from a local cache.")
        }
        let transfers = series.results.filter { if case .transfer = $0.outcome { true } else { false } }
        if !transfers.isEmpty {
            lines += [
                "",
                "| Chunk | At once | MiB | Seconds | MiB/s | Seconds per chunk | Retries: net/throttled/other "
                    + "| Runs | Network |",
                "| --- | --- | --- | --- | --- | --- | --- | --- | --- |",
            ]
            lines += transfers.map(row)
        }
        let loads = series.results.filter { if case .catalog = $0.outcome { true } else { false } }
        if !loads.isEmpty {
            lines += [
                "",
                "| First sync | First page | All entries | With thumbnails | Pages | Complete "
                    + "| Retries: net/throttled/other | Network |",
                "| --- | --- | --- | --- | --- | --- | --- | --- |",
            ]
            lines += loads.map(row)
        }
        return lines.joined(separator: "\n")
    }

    static func row(_ result: StepResult) -> String {
        let cells: [String]
        switch result.outcome {
        case .published: return ""
        case .transfer(let job):
            let name =
                switch job.work {
                case .upload(let plan), .download(let plan): "\(plan.chunkSize >> 20) MiB"
                case .createCatalog(let plan): "catalog of \(plan.itemCount)"
                }
            let perUnit = job.seconds * Double(min(result.parallel, job.unitCount)) / Double(max(1, job.unitCount))
            cells = [
                name, "\(result.parallel)", "\(job.doneBytes >> 20)", decimal(job.seconds, 1),
                decimal(job.bytesPerSecond / 1_048_576, 2), decimal(perUnit, 2), job.retries.text, "\(job.runs)",
            ]
        case .catalog(let catalog):
            let entries = catalog.parts.first
            cells = [
                "\(catalog.itemCount) items", decimal(entries?.firstPageSeconds ?? 0, 1) + " s",
                decimal(entries?.seconds ?? 0, 1) + " s", decimal(catalog.parts.last?.seconds ?? 0, 1) + " s",
                "\(catalog.parts.reduce(0) { $0 + $1.pages })", catalog.isComplete ? "yes" : "NO", catalog.retries.text,
            ]
        }
        return "| " + (cells + [result.network]).joined(separator: " | ") + " |"
    }

    private static func decimal(_ value: Double, _ places: Int) -> String { String(format: "%.\(places)f", value) }
}
