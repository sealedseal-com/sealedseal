#if os(macOS)
import AVFoundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// A video whose content comes late, as from iCloud. Only one test needs its time to move, and the video has no sound.
@MainActor @Suite(.serialized, .timeLimit(.minutes(5))) struct VideoLoadingTests {
    private nonisolated static let chunkSize = 1 << 20
    private static let video = Task { try await VideoViewerTests.makeVideo(hasSound: false) }

    /// Holds the chunks the test chooses. Who stops waiting gets a `CancellationError`, as from the real reader.
    private final class Connection: @unchecked Sendable {
        private let lock = NSLock()
        private var held: Range<Int> = 0..<0
        private var waiting: [UUID: CheckedContinuation<Void, any Error>] = [:]
        private var cancellations = 0

        var waitingCount: Int { lock.withLock { waiting.count } }
        var cancelledCount: Int { lock.withLock { cancellations } }

        func hold(_ chunks: Range<Int>) {
            let released = lock.withLock {
                held = chunks
                defer { waiting = [:] }
                return waiting
            }
            for one in released.values { one.resume() }
        }

        func wait(for chunk: Int) async throws {
            let id = UUID()
            try await withTaskCancellationHandler {
                try await withCheckedThrowingContinuation { continuation in
                    let isFree = lock.withLock {
                        if Task.isCancelled || !held.contains(chunk) { return true }
                        waiting[id] = continuation
                        return false
                    }
                    if isFree { continuation.resume() }
                }
                try Task.checkCancellation()
            } onCancel: {
                let one = lock.withLock {
                    cancellations += 1
                    return waiting.removeValue(forKey: id)
                }
                one?.resume(throwing: CancellationError())
            }
        }
    }

    private final class CloudReader: ContentReader {
        let reader: any ContentReader
        let connection: Connection
        var entry: CatalogEntry { reader.entry }

        init(reader: any ContentReader, connection: Connection) {
            (self.reader, self.connection) = (reader, connection)
        }

        func read(_ range: Range<Int64>) async throws -> Data {
            try await connection.wait(for: Int(range.lowerBound) / chunkSize)
            return try await reader.read(range)
        }
    }

    private let connection = Connection()
    /// Held from the beginning, because from this Mac the player reads everything ahead at once. The start needs only the
    /// chunks before them and the last ones.
    private func middle(of reader: CloudReader) -> Range<Int> { 5..<Int(reader.length) / Self.chunkSize - 2 }

    private func reader(damaging chunk: Int? = nil) async throws -> CloudReader {
        let vault = InMemoryVaultService(password: "a", chunkSize: Self.chunkSize)
        try await vault.unlock(password: "a")
        let entry = try await vault.addFile(named: "a.mov", content: await Self.video.value)
        if let chunk { await vault.damageChunk(chunk, of: entry.id) }
        return CloudReader(reader: try await vault.openContent(entry.id), connection: connection)
    }

    /// Somebody has to want the pictures, as the view does. Otherwise a seek ends before its content comes.
    private func open(_ reader: CloudReader, in player: AVPlayer = AVPlayer()) -> VideoPlayerModel {
        VideoPlayerModel(
            reader: reader, player: player,
            makeItem: {
                let item = AVPlayerItem(asset: $0)
                item.add(AVPlayerItemVideoOutput(pixelBufferAttributes: nil))
                return item
            }, onFailure: { Issue.record($0) })
    }

    private func wait(at location: SourceLocation = #_sourceLocation, for condition: () -> Bool) async throws {
        // The limit only ends a test that would wait forever.
        let end = ContinuousClock.now + .seconds(60)
        while ContinuousClock.now < end {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        Issue.record("Nothing came in time", sourceLocation: location)
    }

    @Test func showsLoadingAtStartAndAfterSeek() async throws {
        connection.hold(0..<100)
        let reader = try await reader()
        let video = open(reader)
        #expect(video.isLoading && !video.isReady)
        try await wait { connection.waitingCount > 0 }
        #expect(video.isLoading)
        connection.hold(middle(of: reader))
        try await wait { video.isReady && !video.isLoading }

        video.seek(to: 6)
        try await wait { video.isLoading }
        #expect(video.isSeeking && video.time == 6)
        connection.hold(0..<0)
        try await wait { !video.isLoading }
        #expect(!video.isSeeking)
        #expect(abs(video.player.currentTime().seconds - 6) < 0.01)
        video.close()
        #expect(!video.isLoading)
    }

    @Test func seekEndsRequestsForOldPosition() async throws {
        let reader = try await reader()
        connection.hold(middle(of: reader))
        let video = open(reader)
        try await wait { video.isReady && !video.isLoading }
        video.seek(to: 4)
        try await wait { video.isLoading && connection.waitingCount > 0 }
        let before = connection.cancelledCount
        // The seek that waits does not delay the next one.
        video.seek(to: 7)
        #expect(connection.cancelledCount > before)
        try await wait { connection.waitingCount > 0 }
        connection.hold(0..<0)
        try await wait { !video.isSeeking }
        #expect(abs(video.player.currentTime().seconds - 7) < 0.01)
        video.close()
    }

    @Test func closingEndsRequestsAndReleasesReader() async throws {
        weak var released: CloudReader?
        do {
            let reader = try await reader()
            connection.hold(middle(of: reader))
            released = reader
            let video = open(reader)
            try await wait { video.isReady }
            video.seek(to: 6)
            try await wait { connection.waitingCount > 0 }
            video.close()
            try await wait { connection.waitingCount == 0 }
        }
        try await wait { released == nil }
    }

    /// The player reads ahead. After a refused chunk it may wait forever also when the damaged part is still far.
    @Test func stallLongBeforeDamagedPartEnds() async throws {
        let player = RecordingPlayer()
        let video = open(try await reader(damaging: 10), in: player)
        try await wait { video.isReady && !video.gaps.isEmpty }
        #expect(try #require(video.gaps.first).lowerBound > 2.5)
        player.waitsForMore = true
        video.togglePlayback()
        try await wait { video.time > 0.3 }
        #expect(player.immediateStarts >= 1)
        #expect(player.seeks.isEmpty)
        // Paused, before the app learns about it from the player.
        video.pause()
        let starts = player.immediateStarts
        video.leaveStall()
        #expect(player.immediateStarts == starts && player.rate == 0)
        video.close()
    }

    /// Healthy content that only comes slowly is not skipped.
    @Test func stallDuringDownloadSkipsNothing() async throws {
        let player = RecordingPlayer()
        player.hasNoSound = true
        let reader = try await reader(damaging: 9)
        connection.hold(middle(of: reader))
        let video = open(reader, in: player)
        try await wait { video.isReady }
        // The player would have to get to the chunk, and which ones it needs for that differs from video to video.
        video.chunkIsDamaged(9)
        try await wait { !video.gaps.isEmpty }
        let gap = try #require(video.gaps.first)
        let target = gap.lowerBound - 0.5
        video.seek(to: target)
        video.togglePlayback()
        try await wait { connection.waitingCount > 0 && video.isLoading }
        // Longer than the player may stand when nothing is on its way.
        try await Task.sleep(for: .milliseconds(1500))
        #expect(video.time == target)
        #expect(player.seeks.last.map { abs($0.target - target) < 0.01 } == true)
        connection.hold(0..<0)
        try await wait { !video.isSeeking }
        #expect(abs(player.currentTime().seconds - target) < 0.01)
        video.close()
    }

    @Test func textIsInBothLanguages() throws {
        let text = LocalizedStringResource.viewers("Loading the video")
        #expect(try StringCatalogTests.text(text, in: "en") == "Loading the video")
        #expect(try StringCatalogTests.text(text, in: "cs") == "Video se načítá")
    }
}
#endif
