import Testing

@testable import SealedSealUI

/// When the controls over a full-screen video hide. The clock is made up.
@MainActor @Suite struct FullScreenControlsTests {
    /// Ends a wait only when the test says so.
    private actor Clock {
        private(set) var waits: [Duration] = []
        private var waiting: [Int: CheckedContinuation<Void, Never>] = [:]

        func sleep(_ duration: Duration) async {
            waits.append(duration)
            await withCheckedContinuation { waiting[waits.count] = $0 }
        }

        func finish(_ number: Int) { waiting.removeValue(forKey: number)?.resume() }
        func finishAll() {
            for one in waiting.values { one.resume() }
            waiting = [:]
        }
    }

    private let clock = Clock()
    private let controls: FullScreenControls

    init() {
        controls = FullScreenControls { [clock] in await clock.sleep($0) }
    }

    /// Waits until the countdown of this number runs.
    private func wait(forCountdown number: Int) async {
        while await clock.waits.count < number { await Task.yield() }
    }

    private func settle() async {
        for _ in 0..<100 { await Task.yield() }
    }

    @Test func tapShowsAndHides() {
        #expect(!controls.isShown)
        controls.toggle()
        #expect(controls.isShown)
        controls.toggle()
        #expect(!controls.isShown)
    }

    @Test func hideDuringPlaybackAfterLastTouch() async {
        controls.isPlaying = true
        controls.toggle()
        await wait(forCountdown: 1)
        #expect(await clock.waits == [.seconds(3)])
        controls.restart()
        await wait(forCountdown: 2)
        // The one that was replaced does nothing.
        await clock.finish(1)
        await settle()
        #expect(controls.isShown)
        await clock.finish(2)
        while controls.isShown { await Task.yield() }
    }

    enum Reason: CaseIterable { case paused, dragging, voiceOver }

    @Test(arguments: Reason.allCases) func stay(reason: Reason) async {
        controls.isPlaying = true
        controls.toggle()
        await wait(forCountdown: 1)
        switch reason {
        case .paused: controls.isPlaying = false
        case .dragging: controls.isDragging = true
        case .voiceOver: controls.isAlwaysShown = true
        }
        await clock.finishAll()
        await settle()
        #expect(controls.isShown)
        #expect(await clock.waits.count == 1)

        // Then the time starts again.
        switch reason {
        case .paused: controls.isPlaying = true
        case .dragging: controls.isDragging = false
        case .voiceOver: controls.isAlwaysShown = false
        }
        await wait(forCountdown: 2)
        await clock.finishAll()
        while controls.isShown { await Task.yield() }
    }

    @Test func voiceOverAlwaysHasThem() {
        controls.isAlwaysShown = true
        #expect(controls.isShown)
        controls.hide()
        #expect(controls.isShown)
    }
}
