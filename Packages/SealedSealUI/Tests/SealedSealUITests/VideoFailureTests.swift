#if os(macOS)
import AVFoundation
import AudioToolbox
import SealedSealCore
import SealedSealInMemoryVault
import Testing
import VideoToolbox

@testable import SealedSealUI

/// A video that does not play although nothing is wrong with its file. Independent of the sound output of the Mac.
@MainActor @Suite struct VideoFailureTests {
    private nonisolated static let chunkSize = 1 << 20
    /// Without sound, so that its time moves also on a Mac that plays no sound.
    private static let video = Task { try await VideoViewerTests.makeVideo(hasSound: false) }

    private final class Failures { var all: [any Error] = [] }
    private let failures = Failures()

    /// Some chunks come from iCloud only when the test says so; then they are on this device.
    private actor Download {
        private var isFinished = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func wait() async {
            if !isFinished { await withCheckedContinuation { waiting.append($0) } }
        }

        func finish() {
            isFinished = true
            for one in waiting { one.resume() }
            waiting = []
        }
    }

    private struct LateReader: ContentReader {
        let reader: any ContentReader
        let late: Range<Int>
        let download: Download
        var entry: CatalogEntry { reader.entry }

        func read(_ range: Range<Int64>) async throws -> Data {
            if late.contains(Int(range.lowerBound) / chunkSize) { await download.wait() }
            return try await reader.read(range)
        }
    }

    private func reader(damaging chunk: Int? = nil) async throws -> any ContentReader {
        let vault = InMemoryVaultService(password: "a", chunkSize: Self.chunkSize)
        try await vault.unlock(password: "a")
        let entry = try await vault.addFile(named: "a.mov", content: await Self.video.value)
        if let chunk { await vault.damageChunk(chunk, of: entry.id) }
        return try await vault.openContent(entry.id)
    }

    private func open(_ reader: any ContentReader) -> (video: VideoPlayerModel, player: RecordingPlayer) {
        let player = RecordingPlayer()
        let video = VideoPlayerModel(reader: reader, player: player) { [failures] in failures.all.append($0) }
        video.volume = 0
        return (video, player)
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

    @Test(arguments: [true, false]) func givingUpIsNoDamage(notifies: Bool) async throws {
        let (video, player) = open(try await reader())
        try await wait { video.isReady }
        video.seek(to: 4)
        try await wait { !video.isSeeking }
        player.hasNoSound = true
        for count in 1...2 {
            video.togglePlayback()
            #expect(player.starts.count == count)
            #expect(!video.isStuck)
            try await wait { video.isPlaying && !video.isRunning }
            player.giveUp(notifies: notifies)
            try await wait { video.isStuck }
            #expect(!video.isPlaying)
            #expect(video.isReady && video.time == 4)
        }
        // The sound is back.
        player.hasNoSound = false
        video.togglePlayback()
        try await wait { video.time > 4.3 }
        #expect(!video.isStuck)
        #expect(failures.all.isEmpty)
        video.close()
    }

    @Test func pausedByUserIsNotStuck() async throws {
        let (video, player) = open(try await reader())
        try await wait { video.isReady }
        player.hasNoSound = true
        video.togglePlayback()
        try await wait { video.isPlaying }
        video.togglePlayback()
        try await wait { !video.isPlaying }
        #expect(!video.isStuck)
        #expect(failures.all.isEmpty)
        video.close()
    }

    @Test func givingUpWithDamagedChunkIsDamage() async throws {
        let (video, player) = open(try await reader(damaging: 5))
        try await wait { video.isReady && video.isDamaged }
        player.hasNoSound = true
        // The missing sound has nothing to do with the damage; the rest of the video can still be played.
        video.togglePlayback()
        player.giveUp()
        try await wait { video.isStuck }
        #expect(failures.all.isEmpty)
        video.togglePlayback()
        player.giveUp(cause: 0)
        try await wait { !failures.all.isEmpty }
        #expect(failures.all.first as? VaultError == .contentDamaged(chunk: 5))
        video.close()
    }

    /// The player itself waits only about 18 seconds for the index, which is in the last chunk. Before it the
    /// player also reads the second one. What a damaged chunk means is known only with the index.
    @Test(arguments: [nil, 1]) func lateIndexOnlyDelaysVideo(damagedChunk: Int?) async throws {
        let reader = try await reader(damaging: damagedChunk)
        let last = Int(reader.length - 1) / Self.chunkSize
        let download = Download()
        let (video, player) = open(LateReader(reader: reader, late: last..<last + 1, download: download))
        let item = try #require(player.currentItem)
        try await wait { item.status == .failed }
        try await Task.sleep(for: .milliseconds(100))
        #expect(!video.isReady && failures.all.isEmpty)
        await download.finish()
        try await wait { video.isReady }
        if damagedChunk != nil { try await wait { !video.gaps.isEmpty } }
        #expect(video.isDamaged == (damagedChunk != nil))
        video.togglePlayback()
        try await wait { video.time > 0.3 }
        #expect(failures.all.isEmpty)
        video.close()
    }

    @Test(arguments: [true, false]) func videoOpenedAgainGoesOn(isPlaying: Bool) async throws {
        let (video, player) = open(try await reader())
        try await wait { video.isReady }
        video.seek(to: 4)
        try await wait { !video.isSeeking }
        player.hasNoSound = true
        if isPlaying { video.togglePlayback() }
        let item = player.currentItem
        player.fail(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        try await wait { player.currentItem !== item && video.isReady && !video.isSeeking }
        #expect(video.time == 4)
        #expect(abs(player.currentTime().seconds - 4) < 0.01)
        #expect(player.starts.count == (isPlaying ? 2 : 0))
        #expect(failures.all.isEmpty)
        video.close()
    }

    /// More than the 15 seconds after which the player gives up without sound.
    @Test func lateContentOnlyStopsVideo() async throws {
        let reader = try await reader()
        let last = Int(reader.length - 1) / Self.chunkSize
        let download = Download()
        let (video, player) = open(LateReader(reader: reader, late: 2..<last, download: download))
        // Without somebody who wants the pictures the player would not wait for them.
        try #require(player.currentItem).add(AVPlayerItemVideoOutput(pixelBufferAttributes: nil))
        try await wait { video.isReady }
        video.togglePlayback()
        try await Task.sleep(for: .seconds(18))
        #expect(video.isPlaying && !video.isStuck)
        #expect(video.time < 3)
        await download.finish()
        try await wait { video.time > 3.5 }
        #expect(!video.isStuck)
        #expect(failures.all.isEmpty)
        video.close()
    }

    @Test func givingUpWhileContentIsOnItsWayStartsAgain() async throws {
        let reader = try await reader()
        let last = Int(reader.length - 1) / Self.chunkSize
        let download = Download()
        let (video, player) = open(LateReader(reader: reader, late: 1..<last, download: download))
        try await wait { video.isReady }
        player.hasNoSound = true
        video.togglePlayback()
        // The player asks for the next content by itself.
        try await Task.sleep(for: .seconds(1))
        player.giveUp()
        try await wait { !video.isPlaying }
        #expect(!video.isStuck)
        #expect(player.starts.count == 1)
        player.hasNoSound = false
        await download.finish()
        try await wait { video.time > 0.3 }
        #expect(player.starts.count == 2)
        #expect(!video.isStuck)
        #expect(failures.all.isEmpty)
        video.close()
    }

    @Test func onlyUndecodableContentIsDamaged() {
        func error(_ code: AVError.Code, _ cause: OSStatus) -> NSError {
            let cause = NSError(domain: NSOSStatusErrorDomain, code: Int(cause))
            return NSError(
                domain: AVFoundationErrorDomain, code: code.rawValue, userInfo: [NSUnderlyingErrorKey: cause])
        }
        #expect(VideoFailure.isUndecodable(error(.fileFailedToParse, -12848)))
        #expect(VideoFailure.isUndecodable(error(.decodeFailed, kVTVideoDecoderBadDataErr)))
        #expect(!VideoFailure.isUndecodable(error(.decodeFailed, kVTVideoDecoderMalfunctionErr)))
        #expect(!VideoFailure.isUndecodable(error(.unknown, kAudioQueueErr_CannotStart)))
        #expect(VideoFailure.isWithoutSound(error(.unknown, kAudioQueueErr_CannotStart)))
        #expect(!VideoFailure.isUndecodable(error(.sessionNotRunning, 0)))
        let timeout = NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut)
        #expect(VideoFailure.isTimeout(timeout) && !VideoFailure.isUndecodable(timeout))
        #expect(ViewerProblem.notPlayable.canTryAgain && !ViewerProblem.unreadable.canTryAgain)
    }
}
#endif
