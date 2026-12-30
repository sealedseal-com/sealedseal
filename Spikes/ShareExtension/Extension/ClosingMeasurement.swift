import Foundation
import SealedSealCore
import ShareSpikeKit

/// Works on after the sheet was closed and writes down how long the system let it.
enum ClosingMeasurement {
    /// How long the work goes on after the warning. The real extension will stop at once; here we want to know the
    /// reserve it has.
    private static let secondsAfterWarning = 10.0

    static func start(_ journal: RunJournal, asksForTime: Bool) {
        let start = ContinuousClock.now
        if asksForTime { askForTime(journal, since: start) }
        Thread.detachNewThread {
            var time = AliveTime()
            let cipher = ChunkCipher(key: VaultKey().fileKey(for: FileID()), fileID: FileID())
            let chunk = Data(count: 4 << 20)
            while true {
                let verdict = time.beat(at: seconds(since: start))
                if verdict == .wasSuspended { break }
                journal.ran(afterClosing: time.seconds)
                if verdict == .limitReached {
                    journal.add(String(localized: "Still running at the limit of the measurement"))
                    break
                }
                // Work similar to the real one.
                autoreleasepool { _ = try? cipher.seal(chunk, index: 0, isFinal: false) }
                Thread.sleep(forTimeInterval: 0.2)
            }
        }
    }

    /// The system calls the block with `false` and, shortly before it suspends the process, with `true` again, while the
    /// first call still runs. If it gives no time at all, there is only the call with `true`.
    private static func askForTime(_ journal: RunJournal, since start: ContinuousClock.Instant) {
        let warning = DispatchSemaphore(value: 0)
        ProcessInfo.processInfo.performExpiringActivity(withReason: "Share spike") { isExpiring in
            let time = secondsText(seconds(since: start))
            if isExpiring {
                journal.add(String(localized: "The system WARNED \(time) after closing"))
                warning.signal()
            } else {
                journal.add(String(localized: "The system gave time \(time) after closing"))
                if warning.wait(timeout: .now() + AliveTime.defaultLimit) == .success {
                    Thread.sleep(forTimeInterval: secondsAfterWarning)
                }
            }
        }
    }
}
