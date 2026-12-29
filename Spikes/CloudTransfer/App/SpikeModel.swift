import CloudTransferKit
import Foundation
import Observation

@MainActor
@Observable
final class SpikeModel {
    enum Status { case idle, running, paused, storageFull, failed, finished }

    var totalMegabytes = 100
    var chunkMegabytes = 4
    var parallel = 3
    var continuesInBackground = true
    var withThumbnails = true

    private(set) var status = Status.idle
    /// The running, unfinished or last finished job.
    private(set) var job: Job?
    /// The journal holds a job to resume. No other job may start until it is finished or discarded.
    private(set) var isUnfinished = false
    private(set) var catalog: CatalogResult?
    private(set) var log: [String] = []

    @ObservationIgnored private lazy var store = CloudKitStore()
    @ObservationIgnored private var task: Task<Void, Never>?
    @ObservationIgnored private let activity = SystemActivity()
    @ObservationIgnored private let journal: JobJournal
    @ObservationIgnored private let logFile: URL

    var isRunning: Bool { status == .running }
    var canResume: Bool { !isRunning && isUnfinished }

    init() {
        let folder = URL.applicationSupportDirectory.appending(path: "CloudTransfer")
        journal = JobJournal(file: folder.appending(path: "job.json"))
        logFile = folder.appending(path: "log.txt")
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

    func createCatalog() {
        start("prepare catalog") { store in
            try await store.prepareCatalog()
            return Job(.createCatalog(CatalogPlan()))
        }
    }

    func resume() {
        guard let job, canResume else { return }
        start("resume") { _ in job }
    }

    func pause() { task?.cancel() }

    func discard() {
        guard !isRunning else { return }
        do {
            try journal.clear()
            job = nil
            isUnfinished = false
            status = .idle
            note("unfinished job discarded")
        } catch { note("cannot discard: \(error)") }
    }

    func loadCatalog() {
        let withThumbnails = withThumbnails
        perform("load catalog, thumbnails: \(withThumbnails)", inBackground: false) { store in
            self.catalog = nil
            let loader = CatalogLoader(store: store) { event in
                Task { @MainActor in
                    switch event {
                    case .progress(let result): self.catalog = result
                    case .retrying(let what, let error, let delay): self.noteRetry(what, error, delay)
                    }
                }
            }
            let result = try await loader.load(CatalogPlan(), withThumbnails: withThumbnails)
            self.catalog = result
            for part in result.parts {
                self.note(
                    "\(part.kind.rawValue): \(part.complete)/\(result.itemCount) complete, \(part.damaged) damaged, "
                        + "\(part.pages) pages, first page \(seconds(part.firstPageSeconds)), all \(seconds(part.seconds))"
                )
            }
            self.note(result.isComplete ? "catalog complete" : "CATALOG INCOMPLETE")
        }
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
            self.job = nil
            self.catalog = nil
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
            note("no container: fill in Config/Signing.local.xcconfig and build again")
            status = .failed
            return
        }
        note(what)
        status = .running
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
            } catch {
                status = .failed
                note("FAILED: \(error)")
            }
            let saved = (try? journal.load()) ?? nil
            isUnfinished = saved != nil
            if let saved { job = saved }
            activity.end(success: status == .finished)
        }
    }

    private func handle(_ event: JobEvent) {
        guard isRunning else { return }
        switch event {
        case .progress(let new):
            // Events may arrive out of order.
            if let job, new.done.count < job.done.count { return }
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
