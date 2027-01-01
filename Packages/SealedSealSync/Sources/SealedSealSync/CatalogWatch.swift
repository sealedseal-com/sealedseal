import Foundation
import SealedSealCore
import SealedSealStorage

/// Which part of the sync a request belongs to. Everything a task starts inherits it, so each part sets its own.
enum SyncLane: Sendable {
    /// The structure of the vault: short requests that nothing else may hold.
    case catalog
    /// What follows the catalog, with the number of suspensions when it began.
    case rest(suspensions: Int)

    @TaskLocal static var current: SyncLane?
    /// Inside `withCatalog`, where a request without an answer would hold back everything else.
    @TaskLocal static var hasCatalog = false

    /// For a new task, which may have been started inside another part.
    static func run(
        _ lane: SyncLane?, isolation: isolated (any Actor)? = #isolation, _ work: () async -> Void
    ) async {
        await $current.withValue(lane) { await $hasCatalog.withValue(false) { await work() } }
    }
}

/// Lets one task at a time change the entries here and in iCloud, in the order they asked.
struct CatalogTurn {
    fileprivate var isTaken = false
    fileprivate var waiting: [(id: UUID, continuation: CheckedContinuation<Bool, Never>)] = []
}

extension SyncEngine {
    func withCatalog<Value>(_ work: () async throws -> Value) async throws -> Value {
        try await takeCatalog()
        defer { passCatalog() }
        return try await SyncLane.$hasCatalog.withValue(true) { try await work() }
    }

    private func takeCatalog() async throws {
        try Task.checkCancellation()
        if !turn.isTaken { return turn.isTaken = true }
        let id = UUID()
        let hasIt = await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled { return continuation.resume(returning: false) }
                turn.waiting.append((id, continuation))
            }
        } onCancel: {
            Task { await self.giveUpCatalog(id) }
        }
        if !hasIt { throw CancellationError() }
    }

    private func passCatalog() {
        if turn.waiting.isEmpty {
            turn.isTaken = false
        } else {
            turn.waiting.removeFirst().continuation.resume(returning: true)
        }
    }

    private func giveUpCatalog(_ id: UUID) {
        guard let index = turn.waiting.firstIndex(where: { $0.id == id }) else { return }
        turn.waiting.remove(at: index).continuation.resume(returning: false)
    }
}

// MARK: - Questions about changes

/// While the user can see the open vault, iCloud is asked every few seconds whether the catalog has changed: nothing
/// promises that a notification comes, or when.
extension SyncEngine {
    public func setVisible(_ isVisible: Bool) {
        self.isVisible = isVisible
        watchCatalog()
    }

    public func sendChanges() async {
        if changeTimer != nil { startCycle() }
        await cycle?.value
    }

    /// To be called when something it depends on may have changed.
    func watchCatalog() {
        guard isVisible, vault != nil, !hasLeft else {
            catalogWatch?.cancel()
            return catalogWatch = nil
        }
        guard catalogWatch == nil else { return }
        catalogWatch = Task { [weak self, sleep] in
            while let wait = await self?.nextQuestion(), (try? await sleep(wait)) != nil, !Task.isCancelled {
                await self?.askAboutCatalog()
            }
        }
    }

    /// What the server asked of any request applies to these too.
    private func nextQuestion() -> Double {
        let now = now()
        let ends = [publisher.throttledUntil, questionsWaitUntil].compactMap { $0?.timeIntervalSince(now) }
        return max(configuration.watchInterval, ends.max() ?? 0)
    }

    /// One small request. Its answer is never stored, because it may come from another account or zone: when there is
    /// anything new or strange, a cycle checks them and asks again.
    func askAboutCatalog() async {
        guard cycle == nil, publisher.stop == nil, !hasLeft else { return }
        if let end = publisher.throttledUntil, end > now() { return }
        let (cloud, limit) = (cloud, configuration.catalogAnswerLimit)
        do {
            guard let token = try await store.token(of: .catalog) else { return startCycle() }
            let page = try await Watchdog(sleep: sleep).run(
                { try await cloud.changes(in: .catalog, since: token) }, limit: { limit })
            (failedQuestions, questionsWaitUntil) = (0, nil)
            guard !page.records.isEmpty || !page.deletedNames.isEmpty || page.hasMore else { return catalogIsCurrent() }
        } catch CloudError.throttled(let after) {
            return postponeQuestions(atLeast: after ?? 0)
        } catch CloudError.other, CloudError.stalled {
            return postponeQuestions(atLeast: 0)
        } catch is CancellationError {
            return
        } catch {
            // The cycle finds out what it means, and shows it.
        }
        if !Task.isCancelled { startCycle() }
    }

    /// At once, so that the status does not promise more than is sent.
    func countWaitingChanges() async {
        guard let changes = try? await store.waiting().changes else { return }
        publisher.update { $0.waitingChanges = changes }
    }

    /// iCloud has just had nothing new. Not every question is worth a new state.
    func catalogIsCurrent() {
        guard vault != nil else { return }
        let now = now()
        publisher.update {
            if let last = $0.checkedAt, abs(now.timeIntervalSince(last)) < Self.checkPrecision { return }
            $0.checkedAt = now
        }
    }

    private static let checkPrecision = 20.0

    private func postponeQuestions(atLeast seconds: Double) {
        failedQuestions += 1
        let wait = configuration.watchInterval * pow(2, Double(min(failedQuestions, 16)))
        questionsWaitUntil = now().addingTimeInterval(max(seconds, min(wait, configuration.interval)))
    }

    // MARK: Notifications

    /// Before the fetch, so that no change falls between them. A request that stands may hold the catalog only for a moment;
    /// it goes on next to it. Without it changes come with the questions and the regular cycle.
    func subscribeIfNeeded() async {
        guard !isSubscribed, subscribing == nil else { return }
        let (cloud, limit) = (cloud, configuration.answerLimit)
        let (end, signal) = AsyncStream<Void>.makeStream()
        isSubscribedLate = false
        subscribing = Task { [weak self, sleep] in
            let isDone =
                (try? await Watchdog(sleep: sleep).run({ try await cloud.subscribe() }, limit: { limit })) != nil
            await self?.didSubscribe(isDone && !Task.isCancelled)
            signal.finish()
        }
        await withTaskGroup(of: Void.self) { group in
            group.addTask { for await _ in end {} }
            group.addTask { [sleep] in try? await sleep(Watchdog.step) }
            await group.next()
            group.cancelAll()
        }
        isSubscribedLate = !isSubscribed
    }

    /// Whether the system registered this device for notifications.
    public func setRegistered(_ isRegistered: Bool) { notificationsFail.registration = !isRegistered }

    private func didSubscribe(_ isDone: Bool) async {
        if !Task.isCancelled { notificationsFail.subscription = !isDone }
        if isDone {
            isSubscribed = true
            if isSubscribedLate {
                await cycle?.value
                // What changed between the fetch and the subscription is announced by nobody.
                await askAboutCatalog()
            }
        }
        subscribing = nil
    }
}
