import Foundation
import Observation

/// What a reading means for the rule "do not unlock while sharing" (docs/specification.md, section 6).
enum Verdict: String {
    case shared = "SHARED"
    case notShared = "not shared"
    /// The system gives no answer, or the specification does not say how to treat the value.
    case unclear = "UNCLEAR"
}

/// Looks up a text chosen at run time. The model and the log stay in English, only the view translates;
/// names of devices and other values from the system are not in the catalog and come back unchanged.
func localized(_ text: String) -> String {
    Bundle.main.localizedString(forKey: text, value: text, table: nil)
}

/// One value reported by the system. Without a verdict it is only context.
struct Reading: Equatable, Identifiable {
    let name: String
    /// Distinguishes several readings of the same name (displays).
    var number: Int?
    let value: String
    var verdict: Verdict?

    var id: String { title(name) }
    var localizedTitle: String { title(localized(name)) }

    private func title(_ name: String) -> String { number.map { "\(name) \($0)" } ?? name }
}

struct LogEntry: Identifiable {
    let id: Int
    let date: Date
    let text: String

    var line: String { "\(date.formatted(LogEntry.timeFormat))  \(text)" }

    private static let timeFormat = Date.VerbatimFormatStyle(
        format: """
            \(hour: .twoDigits(clock: .twentyFourHour, hourCycle: .zeroBased)):\(minute: .twoDigits):\
            \(second: .twoDigits).\(secondFraction: .fractional(3))
            """,
        timeZone: .current, calendar: .current)
}

/// Platform part: reads the current state and reports system notifications.
@MainActor
protocol SystemProbe: AnyObject {
    func read() -> [Reading]
    /// Calls `onEvent` on the main actor with the name of every system notification.
    func observe(_ onEvent: @escaping @MainActor @Sendable (String) -> Void)
}

/// Rereads the state after every notification and once a second. The log says which of the two noticed a change:
/// a change found only by polling means that the app cannot rely on the notification.
@MainActor
@Observable
final class Monitor {
    private(set) var readings: [Reading] = []
    private(set) var log: [LogEntry] = []

    private let probe: any SystemProbe
    private var polling: Task<Void, Never>?

    init(probe: any SystemProbe) {
        self.probe = probe
    }

    var logText: String { log.map(\.line).joined(separator: "\n") }

    func start() {
        guard polling == nil else { return }
        readings = probe.read()
        add("started on \(ProcessInfo.processInfo.operatingSystemVersionString)")
        for reading in readings { add("initial: \(describe(reading))") }
        probe.observe { [weak self] event in self?.refresh(after: event) }
        polling = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                self?.refresh(after: nil)
            }
        }
    }

    /// `event` is the notification that caused the refresh, nil means polling.
    func refresh(after event: String?) {
        let source = event ?? "poll"
        let old = readings
        let new = probe.read()
        guard new != old else {
            if event != nil { add("[\(source)] no change") }
            return
        }
        readings = new
        for reading in new where !old.contains(reading) { add("[\(source)] \(describe(reading))") }
        for reading in old where !new.contains(where: { $0.id == reading.id }) {
            add("[\(source)] \(reading.id): gone")
        }
    }

    func add(_ text: String) {
        log.append(LogEntry(id: (log.last?.id ?? 0) + 1, date: .now, text: text))
    }

    func clearLog() {
        log = []
    }

    private func describe(_ reading: Reading) -> String {
        let verdict = reading.verdict.map { " → \($0.rawValue)" } ?? ""
        return "\(reading.id): \(reading.value)\(verdict)"
    }
}
