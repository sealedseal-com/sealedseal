#if os(macOS)
import AVFoundation
import AudioToolbox
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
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

    private final class Items {
        var all: [FailingItem] = []
        /// So many of the first items fail at once, before they are ready.
        var failing = 0
    }
    private let items = Items()

    private static func failure(_ cause: OSStatus) -> NSError {
        let cause = NSError(domain: NSOSStatusErrorDomain, code: Int(cause))
        return NSError(
            domain: AVFoundationErrorDomain, code: AVError.unknown.rawValue, userInfo: [NSUnderlyingErrorKey: cause])
    }
    private static let noSound = failure(kAudioQueueErr_CannotStart)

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
        let video = VideoPlayerModel(
            reader: reader, player: player,
            makeItem: { [items] asset in
                let item = FailingItem(asset: asset)
                items.all.append(item)
                if items.all.count <= items.failing { item.fail(Self.noSound) }
                return item
            }, onFailure: { [failures] in failures.all.append($0) })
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

    /// The player gives up until the video is stuck. While it still reads ahead, the video rightly starts again once the
    /// content is there, and a player without sound then gives up again. The video has only a few chunks to read.
    private func giveUp(
        _ player: RecordingPlayer, of video: VideoPlayerModel, notifies: Bool = true,
        at location: SourceLocation = #_sourceLocation
    ) async throws {
        for _ in 0..<10 where !video.isStuck {
            let starts = player.starts.count
            player.giveUp(notifies: notifies)
            try await wait(at: location) { video.isStuck || player.starts.count > starts }
        }
        #expect(video.isStuck, sourceLocation: location)
    }

    @Test(arguments: [true, false]) func givingUpIsNoDamage(notifies: Bool) async throws {
        let (video, player) = open(try await reader())
        try await wait { video.isReady }
        video.seek(to: 4)
        try await wait { !video.isSeeking }
        player.hasNoSound = true
        for _ in 1...2 {
            let starts = player.starts.count
            video.togglePlayback()
            #expect(player.starts.count == starts + 1)
            #expect(!video.isStuck)
            try await wait { video.isPlaying && !video.isRunning }
            try await giveUp(player, of: video, notifies: notifies)
            try await wait { !video.isPlaying }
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
        try await giveUp(player, of: video)
        #expect(failures.all.isEmpty)
        video.togglePlayback()
        player.giveUp(cause: 0)
        try await wait { !failures.all.isEmpty }
        #expect(failures.all.first as? VaultError == .contentDamaged(chunk: 5))
        video.close()
    }

    /// On the Mac, where the controls hide during playback.
    @Test func warningStaysInFullScreenWithoutControls() async throws {
        func brightest(damaging chunk: Int?) async throws -> Double {
            let (video, _) = open(try await reader(damaging: chunk))
            try await wait { video.isReady && video.isDamaged == (chunk != nil) }
            video.controls.hide()
            let host = NSHostingView(
                rootView: Color.black.overlay { FullScreenControlsView(model: video) {} }
                    .transaction { $0.disablesAnimations = true })
            host.frame = CGRect(x: 0, y: 0, width: 600, height: 400)
            defer { video.close() }
            return try Pixels(of: host).all.map(\.luminance).max() ?? 0
        }
        #expect(try await brightest(damaging: nil) < 0.01)
        #expect(try await brightest(damaging: 5) > 0.5)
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

    // MARK: An item that failed for good

    @Test(arguments: [true, false]) func failedItemIsReplacedAtItsPlace(isPlaying: Bool) async throws {
        let (video, player) = open(try await reader())
        try await wait { video.isReady }
        video.seek(to: 4)
        try await wait { !video.isSeeking }
        player.hasNoSound = true
        if isPlaying { video.togglePlayback() }
        player.failItem(Self.noSound)
        try await wait { video.isStuck && !video.isPlaying }
        #expect(video.time == 4)
        // The user can also choose another place meanwhile.
        video.seek(to: 6)
        #expect(video.time == 6 && !video.isSeeking)
        // The next try fails too, now while it plays.
        video.togglePlayback()
        #expect(!video.isStuck)
        try await wait { items.all.count == 2 && video.isPlaying }
        player.failItem(Self.noSound)
        try await wait { video.isStuck && !video.isPlaying }
        #expect(video.time == 6)
        player.hasNoSound = false
        video.togglePlayback()
        try await wait { video.time > 6.3 }
        // Where it was started, not where it is now, which depends on the load.
        #expect(abs(try #require(player.starts.last) - 6) < 0.01)
        #expect(items.all.count == 3 && player.currentItem === items.all.last)
        #expect(!video.isStuck)
        #expect(failures.all.isEmpty)
        video.close()
    }

    @Test func itemFailedBeforeStartIsReplaced() async throws {
        items.failing = 2
        let (video, player) = open(try await reader())
        for count in 1...2 {
            try await wait { video.isStuck }
            #expect(!video.isReady && items.all.count == count)
            #expect(player.starts.isEmpty)
            video.togglePlayback()
            #expect(!video.isStuck)
        }
        try await wait { video.time > 0.3 }
        #expect(video.isReady && items.all.count == 3)
        #expect(player.starts.count == 1)
        #expect(failures.all.isEmpty)
        video.close()
    }

    /// The player may first only report that it gave up, and the item fails later.
    @Test func itemFailedAfterGivingUpIsReplaced() async throws {
        let (video, player) = open(try await reader())
        try await wait { video.isReady }
        player.hasNoSound = true
        video.togglePlayback()
        try await giveUp(player, of: video)
        player.failItem(Self.noSound)
        // Only another report of the same failure.
        player.giveUp(cause: 0)
        try await Task.sleep(for: .milliseconds(100))
        #expect(video.isStuck)
        player.hasNoSound = false
        video.togglePlayback()
        try await wait { video.time > 0.3 }
        #expect(items.all.count == 2)
        #expect(failures.all.isEmpty)
        video.close()
    }

    /// The new item reports the damaged chunk again. Its gap is already known and is skipped only once. How a gap is
    /// found that the previous item could not find is in `lateIndexOnlyDelaysVideo`.
    @Test func gapIsKeptInNewItem() async throws {
        let (video, player) = open(try await reader(damaging: 5))
        try await wait { video.isReady && !video.gaps.isEmpty }
        let gap = try #require(video.gaps.first)
        video.seek(to: gap.lowerBound - 0.5)
        try await wait { !video.isSeeking }
        player.failItem(Self.noSound)
        try await wait { video.isStuck }
        video.togglePlayback()
        try await wait { video.time > gap.upperBound + 0.3 }
        #expect(items.all.count == 2)
        #expect(video.gaps == [gap] && player.boundaries.count == 1)
        #expect(failures.all.isEmpty)
        video.close()
    }

    @Test func pauseDuringRetryIsKept() async throws {
        items.failing = 1
        let (video, player) = open(try await reader())
        try await wait { video.isStuck }
        video.togglePlayback()
        // As when the app is covered.
        video.pause()
        try await wait { video.isReady }
        try await Task.sleep(for: .milliseconds(200))
        #expect(player.starts.isEmpty && !video.isPlaying && !video.isStuck)
        video.close()
    }

    @Test func lockDuringRetryIsFinal() async throws {
        items.failing = 1
        let (video, player) = open(try await reader())
        try await wait { video.isStuck }
        video.togglePlayback()
        video.close()
        video.togglePlayback()
        try await Task.sleep(for: .milliseconds(200))
        #expect(items.all.count == 1 && player.currentItem == nil)
        #expect(!video.isReady && !video.isStuck && player.starts.isEmpty)
        #expect(failures.all.isEmpty)
    }

    @Test func failedItemWithAnotherReason() async throws {
        let (video, player) = open(try await reader())
        try await wait { video.isReady }
        player.hasNoSound = true
        video.togglePlayback()
        // Late content: goes on by itself.
        player.failItem(NSError(domain: NSURLErrorDomain, code: NSURLErrorTimedOut))
        try await wait { items.all.count == 2 && video.isPlaying }
        #expect(!video.isStuck && failures.all.isEmpty)
        player.failItem(Self.failure(0))
        try await wait { !failures.all.isEmpty }
        #expect(failures.all.first as? ViewerProblem == .notPlayable)
        video.close()
    }

    // MARK: Seeks

    @Test func givingUpAfterSeekIsNoticed() async throws {
        let (video, player) = open(try await reader())
        try await wait { video.isReady }
        player.hasNoSound = true
        video.togglePlayback()
        video.seek(to: 4)
        try await wait { !video.isSeeking }
        try await giveUp(player, of: video, notifies: false)
        #expect(video.time == 4)
        video.close()
    }

    @Test func seekOfStoppedVideoIsNotStuck() async throws {
        let (video, player) = open(try await reader())
        try await wait { video.isReady }
        video.togglePlayback()
        try await wait { video.time > 0.3 }
        // As the system during a call.
        player.rate = 0
        try await wait { !video.isPlaying }
        for target in [4, video.duration] {
            video.seek(to: target)
            try await wait { !video.isSeeking }
            #expect(!video.isStuck)
        }
        // Playback that is moved to the end stops there.
        video.seek(to: 5)
        try await wait { !video.isSeeking }
        video.togglePlayback()
        try await wait { video.time > 5.2 }
        video.seek(to: video.duration)
        try await wait { !video.isSeeking && !video.isPlaying }
        #expect(!video.isStuck)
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
