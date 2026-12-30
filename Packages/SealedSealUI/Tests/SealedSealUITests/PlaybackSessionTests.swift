#if os(macOS)
import AVFoundation
import SealedSealCore
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

/// Remembers the calls; the real audio session exists only on iPhone and iPad.
@MainActor final class SessionStub: PlaybackSession {
    var onInterruption: () -> Void = {}
    var calls: [String] = []
    var isRefused = false
    /// Called at the end of an activation, when the system knows the new route.
    var onActivate: () -> Void = {}
    /// To find out whether the player had really stopped.
    weak var player: AVPlayer?

    func activate() throws {
        calls.append("activate")
        if isRefused { throw NSError(domain: NSOSStatusErrorDomain, code: 1) }
        onActivate()
    }

    func deactivate() {
        calls.append(player.map { $0.timeControlStatus == .paused } ?? true ? "deactivate" : "deactivate too early")
    }
}

/// The sound of a video on iPhone and iPad, without any sound.
@MainActor @Suite struct PlaybackSessionTests {
    /// Its time moves also on a Mac that plays no sound.
    private static let content = Task { try await VideoViewerTests.makeVideo(hasSound: false) }

    private let session = SessionStub()
    private let player = RecordingPlayer()

    private func open(isSharing: @escaping @MainActor () -> Bool = { false }) async throws -> VideoPlayerModel {
        let vault = InMemoryVaultService(password: "a", chunkSize: 1 << 20)
        try await vault.unlock(password: "a")
        let entry = try await vault.addFile(named: "a.mov", content: await Self.content.value)
        session.player = player
        let video = VideoPlayerModel(
            reader: try await vault.openContent(entry.id), player: player, session: session, isSharing: isSharing
        ) { Issue.record($0) }
        try await VideoLayoutTests.wait { video.isReady }
        // However late a test looks, the video still plays.
        player.actionAtItemEnd = .none
        return video
    }

    @Test func onlyPlaybackTakesTheSound() async throws {
        let video = try await open()
        video.seek(to: 3)
        video.isMuted = true
        #expect(player.isMuted)
        video.isMuted = false
        #expect(!player.isMuted && player.volume == 1)
        video.close()
        #expect(session.calls.isEmpty)
    }

    @Test func playPauseAndClose() async throws {
        let video = try await open()
        session.onActivate = { [player] in #expect(player.starts.isEmpty) }
        video.togglePlayback()
        #expect(session.calls == ["activate"])
        #expect(player.starts.count == 1)
        try await VideoLayoutTests.wait { video.isPlaying }
        video.togglePlayback()
        // Playback may go on in a moment.
        #expect(session.calls == ["activate"])
        video.close()
        video.close()
        #expect(session.calls == ["activate", "deactivate"])
    }

    @Test func coverStopsPlayerFirst() async throws {
        let video = try await open()
        video.togglePlayback()
        try await VideoLayoutTests.wait { video.isPlaying }
        video.suspend()
        #expect(session.calls == ["activate", "deactivate"])
        try await VideoLayoutTests.wait { !video.isPlaying }
        // The user continues.
        session.onActivate = {}
        video.togglePlayback()
        #expect(session.calls == ["activate", "deactivate", "activate"])
        #expect(player.starts.count == 2)
        video.close()
        #expect(session.calls.last == "deactivate")
    }

    @Test func interruptionPausesUntilUserContinues() async throws {
        let video = try await open()
        video.togglePlayback()
        try await VideoLayoutTests.wait { video.isPlaying }
        session.onInterruption()
        #expect(player.rate == 0)
        try await VideoLayoutTests.wait { !video.isPlaying }
        #expect(!video.isStuck)
        #expect(player.starts.count == 1)
        video.togglePlayback()
        #expect(session.calls == ["activate", "activate"])
        #expect(player.starts.count == 2)
        video.close()
    }

    /// For example during a call. The message must not blame the file, which `open` would report.
    @Test func refusedSessionCanBeTriedAgain() async throws {
        let video = try await open()
        session.isRefused = true
        video.togglePlayback()
        #expect(video.isStuck && !video.isDamaged)
        #expect(player.starts.isEmpty)
        session.isRefused = false
        video.togglePlayback()
        #expect(!video.isStuck)
        #expect(player.starts.count == 1)
        video.close()
    }

    /// The new category may send the sound to AirPlay. The app has to notice before the first sound.
    @Test func activationThatLeadsToAirPlayLocksWithoutSound() async throws {
        let vault = InMemoryVaultService(password: "a", chunkSize: 1 << 20)
        try await vault.unlock(password: "a")
        let entry = try await vault.addFile(named: "a.mov", content: await Self.content.value)
        let sharing = SharingStub()
        let model = AppModel(service: vault, sharingSource: sharing)
        model.makePlaybackSession = { [session] in session }
        await model.start()
        guard case .locked(let unlock) = model.phase else { throw ViewerProblem.unreadable }
        unlock.password = "a"
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { throw ViewerProblem.unreadable }
        await browser.reload()
        await browser.open(entry.id)
        let viewer = try #require(model.viewer)
        await viewer.load()
        guard case .video(let video) = viewer.content else { throw ViewerProblem.unreadable }
        try await VideoLayoutTests.wait { video.isReady }

        // The notification of the system is late.
        session.onActivate = { sharing.set(audio: .shared(target: nil), isNoticed: false) }
        video.togglePlayback()
        #expect(video.player.rate == 0)
        #expect(model.sharing.isSharing)
        try await VideoLayoutTests.wait { if case .locked = model.phase { true } else { false } }
        #expect(session.calls == ["activate", "deactivate"])
    }

    /// Headphones, the speaker and a route the system does not know yet.
    @Test(arguments: [SharingVerdict.notShared, .unclear]) func otherRoutesPlay(verdict: SharingVerdict) async throws {
        let video = try await open(isSharing: { verdict.isShared })
        video.togglePlayback()
        #expect(player.starts.count == 1)
        video.close()
    }
}
#endif
