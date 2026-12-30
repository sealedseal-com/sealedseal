import CloudTransferKit
import Foundation
import Observation

#if os(iOS)
import UIKit
#else
import AppKit
#endif

@MainActor
@Observable
final class SpikeModel {
    enum Status { case idle, running, paused, storageFull, notReady, noAccount, failed, finished }
    private enum Stop: Error { case notReady, noAccount }

    var totalMegabytes = 100
    var chunkMegabytes = 4
    var parallel = 3
    var continuesInBackground = true

    private(set) var status = Status.idle
    /// The running, unfinished or last finished job.
    private(set) var job: Job?
    /// There is a job or a series to resume. No other job may start until it is finished or discarded.
    private(set) var isUnfinished = false
    private(set) var catalog: CatalogResult?
    private(set) var log: [String] = []
    /// Everything measured on this device; only the last series can be unfinished.
    private(set) var measurements: [Series] = []

    @ObservationIgnored private lazy var store = CloudKitStore()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let activity = SystemActivity()
    @ObservationIgnored private let journal: JobJournal
    @ObservationIgnored private let logFile: URL
    @ObservationIgnored private let measurementsFile: URL
    @ObservationIgnored private let deviceInfo = DeviceInfo()

    var isRunning: Bool { status == .running }
    var canResume: Bool { !isRunning && isUnfinished }
    var unfinishedSeries: Series? { measurements.last.flatMap { $0.canContinue ? $0 : nil } }
    var results: String { MeasurementReport.text(measurements) }

    init() {
        let folder = URL.applicationSupportDirectory.appending(path: "CloudTransfer")
        journal = JobJournal(file: folder.appending(path: "job.json"))
        logFile = folder.appending(path: "log.txt")
        measurementsFile = folder.appending(path: "measurements.json")
        try? FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        // Files of chunks whose upload was cut off by the end of the app.
        try? FileManager.default.removeItem(at: CloudKitStore.uploadFolder)
        log = ((try? String(contentsOf: logFile, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
        note("app started")
        do {
            job = try journal.load()
            if let job {
                isUnfinished = true
                status = .paused
                note("unfinished job found: \(describe(job))")
            }
        } catch { note("unreadable journal: \(error)") }
        guard FileManager.default.fileExists(atPath: measurementsFile.path) else { return }
        do {
            measurements = try JSONDecoder().decode([Series].self, from: Data(contentsOf: measurementsFile))
            if unfinishedSeries != nil {
                isUnfinished = true
                status = .paused
                note("unfinished measurement found")
            }
        } catch { note("unreadable measurements: \(error)") }
    }

    // MARK: Measurements

    /// The first device: the uploads that compare chunk sizes, then the catalog for the first sync.
    func measureAsFirstDevice() {
        startSeries("measure as the first device") { store in
            try await store.prepareUpload()
            try await store.prepareCatalog()
            return .upload(TestSet())
        }
    }

    /// The second device: the same data down, then the first sync three times.
    func measureAsSecondDevice() {
        startSeries("measure as the second device") { store in
            do { return .download(try await store.loadTestSet()) } catch StoreError.missing { throw Stop.notReady }
        }
    }

    func measureFirstSync() {
        startSeries("measure the first sync") { store in
            do { _ = try await store.loadTestSet() } catch StoreError.missing { throw Stop.notReady }
            return .firstSync()
        }
    }

    func copyResults() {
        #if os(iOS)
        UIPasteboard.general.string = results
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(results, forType: .string)
        #endif
        note("results copied")
    }

    /// The system suspends the app soon after it leaves the screen, which would spoil the times.
    func leftScreen() {
        guard isRunning, unfinishedSeries != nil else { return }
        note("the app left the screen, pausing the measurement")
        pause()
    }

    private func startSeries(_ what: String, make: @escaping @MainActor (CloudKitStore) async throws -> Series) {
        perform(what, inBackground: false) { store in
            guard try await store.accountStatus() == .available else { throw Stop.noAccount }
            var series = try await make(store)
            series.device = DeviceInfo.description
            series.mayBeCached = series.setID != nil && self.measurements.contains { $0.setID == series.setID }
            self.measurements.append(series)
            try await self.run(series, store)
        }
    }

    private func run(_ series: Series, _ store: CloudKitStore) async throws {
        let info = deviceInfo
        let runner = SeriesRunner(
            store: store, journal: journal, network: { info.network },
            onJob: { event in Task { @MainActor in self.handle(event) } },
            onCatalog: { event in
                Task { @MainActor in
                    switch event {
                    case .progress(let result): self.catalog = result
                    case .retrying(let what, let error, let delay): self.noteRetry(what, error, delay)
                    }
                }
            },
            onStep: { try await self.save($0) }
        )
        _ = try await runner.run(series)
    }

    private func save(_ series: Series) throws {
        measurements[measurements.count - 1] = series
        try saveMeasurements()
        note("\(series.kind.rawValue): \(series.results.count) of \(series.steps.count) steps done")
        if !series.isFinished, case .loadCatalog = series.steps[series.results.count] { job = nil }
    }

    private func saveMeasurements() throws {
        try JSONEncoder().encode(measurements).write(to: measurementsFile, options: .atomic)
    }

    private func discardSeries() throws {
        guard unfinishedSeries != nil else { return }
        measurements[measurements.count - 1].isDiscarded = true
        try saveMeasurements()
    }

    // MARK: Actions

    func upload() {
        let plan = TransferPlan(totalBytes: totalMegabytes << 20, chunkSize: chunkMegabytes << 20)
        start("prepare upload") { store in
            try await store.prepareUpload()
            return Job(.upload(plan))
        }
    }

    func download() { start("find the last upload") { Job(.download(try await $0.loadManifest())) } }

    func resume() {
        guard canResume else { return }
        if let series = unfinishedSeries {
            perform("resume the measurement", inBackground: false) { try await self.run(series, $0) }
            return
        }
        guard let job else { return }
        start("resume") { _ in job }
    }

    func pause() { task?.cancel() }

    func discard() {
        guard !isRunning else { return }
        do {
            try journal.clear()
            try discardSeries()
            job = nil
            isUnfinished = false
            status = .idle
            note("unfinished work discarded")
        } catch { note("cannot discard: \(error)") }
    }

    func checkAccount() {
        perform("check account", inBackground: false) { store in
            let names = ["could not determine", "available", "restricted", "no account", "temporarily unavailable"]
            let status = try await store.accountStatus().rawValue
            self.note("account: \(names.indices.contains(status) ? names[status] : "\(status)")")
        }
    }

    func deleteEverything() {
        perform("delete everything", inBackground: false) { store in
            try await store.deleteEverything()
            try self.journal.clear()
            try self.discardSeries()
            self.job = nil
        }
    }

    func clearLog() {
        log = []
        try? FileManager.default.removeItem(at: logFile)
    }

    // MARK: Running

    private func start(_ what: String, makeJob: @escaping @MainActor (CloudKitStore) async throws -> Job) {
        let parallel = parallel
        perform(what, inBackground: continuesInBackground) { store in
            let job = try await makeJob(store)
            self.job = job
            self.note("start: \(self.describe(job)), \(parallel) at once")
            let runner = JobRunner(store: store, journal: self.journal, parallel: parallel) { event in
                Task { @MainActor in self.handle(event) }
            }
            let finished = try await runner.run(job)
            self.job = finished
            self.note("done: \(self.describe(finished))")
        }
    }

    private func perform(
        _ what: String, inBackground: Bool, _ work: @escaping @MainActor (CloudKitStore) async throws -> Void
    ) {
        guard !isRunning else { return }
        guard let store else {
            note("unsigned build: fill in Config/Local.xcconfig in the root of the repository and build again")
            status = .failed
            return
        }
        note(what)
        status = .running
        catalog = nil
        activity.begin(inBackground: inBackground, log: note) { [weak self] in
            self?.note("background task: ended by the system or by the user, pausing")
            self?.pause()
        }
        task = Task {
            do {
                try await work(store)
                status = .finished
                note("finished: \(what)")
            } catch is CancellationError {
                status = .paused
                note("paused: \(what)")
            } catch StoreError.storageFull(let text) {
                status = .storageFull
                note("ICLOUD STORAGE FULL, paused: \(text)")
            } catch Stop.notReady {
                status = .notReady
                note("the first device has not finished its part")
            } catch Stop.noAccount {
                status = .noAccount
                note("no usable iCloud account")
            } catch {
                status = .failed
                note("FAILED: \(error)")
            }
            let saved = (try? journal.load()) ?? nil
            isUnfinished = saved != nil || unfinishedSeries != nil
            if let saved { job = saved }
            activity.end(success: status == .finished)
        }
    }

    private func handle(_ event: JobEvent) {
        guard isRunning else { return }
        switch event {
        case .progress(let new):
            // Events may arrive out of order.
            if let job, job.work == new.work, new.done.count < job.done.count { return }
            job = new
            activity.update(done: new.done.count, total: new.unitCount)
        case .retrying(let what, let error, let delay): noteRetry(what, error, delay)
        }
    }

    // MARK: Log

    /// The log survives a restart. It never contains anything but made-up data, identifiers and error messages.
    func note(_ text: String) {
        let line = "\(Date.now.formatted(.iso8601.dateTimeSeparator(.space))) \(text)"
        log.append(line)
        guard let handle = try? FileHandle(forWritingTo: logFile) else {
            try? Data((line + "\n").utf8).write(to: logFile)
            return
        }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: Data((line + "\n").utf8))
    }

    private func noteRetry(_ what: String, _ error: StoreError, _ delay: TimeInterval) {
        note("\(what): \(error), next attempt in \(seconds(delay))")
    }

    private func describe(_ job: Job) -> String {
        let name =
            switch job.work {
            case .upload(let plan): "upload in chunks of \(plan.chunkSize >> 20) MiB"
            case .download(let plan): "download in chunks of \(plan.chunkSize >> 20) MiB"
            case .createCatalog: "create catalog"
            }
        return "\(name), \(job.done.count)/\(job.unitCount) units, \(job.doneBytes >> 20)/\(job.totalBytes >> 20) MiB, "
            + "\(seconds(job.seconds)), \(String(format: "%.2f", job.bytesPerSecond / 1_048_576)) MiB/s, run \(job.runs)"
    }
}

private func seconds(_ value: TimeInterval) -> String { String(format: "%.1f s", value) }
