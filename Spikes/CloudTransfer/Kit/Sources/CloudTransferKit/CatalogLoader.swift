import Foundation

/// The measured first sync.
public struct CatalogResult: Codable, Equatable, Sendable {
    public struct Part: Codable, Equatable, Sendable {
        public let kind: RecordKind
        /// Records with the right content.
        public internal(set) var complete = 0
        public internal(set) var damaged = 0
        public internal(set) var pages = 0
        /// Both times are counted from the start of the whole load.
        public internal(set) var firstPageSeconds: TimeInterval = 0
        public internal(set) var seconds: TimeInterval = 0
    }

    public let itemCount: Int
    public internal(set) var parts: [Part] = []
    public internal(set) var retries = RetryCount()

    /// Nothing is missing in the parts that were loaded.
    public var isComplete: Bool { parts.allSatisfy { $0.complete == itemCount && $0.damaged == 0 } }
}

/// Loads the whole catalog the way a new device would: entries first, then optionally all thumbnails.
/// It always starts from the beginning, because the time of a complete load is what is measured.
public struct CatalogLoader: Sendable {
    private let store: any CloudStore
    private let retry: RetryPolicy
    private let onEvent: @Sendable (CatalogEvent) -> Void

    public enum CatalogEvent: Sendable {
        case progress(CatalogResult)
        case retrying(what: String, StoreError, delay: TimeInterval)
    }

    public init(
        store: any CloudStore,
        retry: RetryPolicy = RetryPolicy(),
        onEvent: @escaping @Sendable (CatalogEvent) -> Void = { _ in }
    ) {
        self.store = store
        self.retry = retry
        self.onEvent = onEvent
    }

    public func load(_ plan: CatalogPlan, withThumbnails: Bool) async throws -> CatalogResult {
        let clock = ContinuousClock()
        let start = clock.now
        let retries = RetryCounter()
        var result = CatalogResult(itemCount: plan.itemCount)
        for kind in withThumbnails ? [RecordKind.entries, .thumbnails] : [.entries] {
            var part = CatalogResult.Part(kind: kind)
            var found = Set<Int>()
            var cursor: Data?
            var hasMore = true
            result.parts.append(part)
            while hasMore {
                let after = cursor
                let page = try await retry.run(
                    onRetry: {
                        retries.add($0)
                        onEvent(.retrying(what: "\(kind.rawValue) page", $0, delay: $1))
                    },
                    { try await store.loadPage(kind: kind, after: after) }
                )
                for record in page.records {
                    if let index = plan.index(of: record, kind: kind) {
                        found.insert(index)
                    } else {
                        part.damaged += 1
                    }
                }
                part.complete = found.count
                part.pages += 1
                part.seconds = (clock.now - start) / .seconds(1)
                if part.pages == 1 { part.firstPageSeconds = part.seconds }
                result.parts[result.parts.count - 1] = part
                result.retries = retries.value
                onEvent(.progress(result))
                cursor = page.cursor
                hasMore = page.hasMore
            }
        }
        return result
    }
}
