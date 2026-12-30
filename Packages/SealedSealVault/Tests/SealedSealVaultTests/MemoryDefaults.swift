import Foundation

/// Settings of one test, only in memory. Every real suite leaves a file in the Preferences folder, even after
/// `removePersistentDomain`. The typed methods of `UserDefaults` that the app uses are all here.
final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private let lock = NSLock()
    private nonisolated(unsafe) var values: [String: Any] = [:]

    convenience init() { self.init(suiteName: nil)! }

    override func object(forKey key: String) -> Any? { lock.withLock { values[key] } }

    override func set(_ value: Any?, forKey key: String) {
        // The real settings end the app for anything else.
        if let value { precondition(PropertyListSerialization.propertyList(value, isValidFor: .binary)) }
        lock.withLock { values[key] = value }
    }

    override func removeObject(forKey key: String) { set(nil, forKey: key) }

    override func set(_ value: Int, forKey key: String) { set(value as Any?, forKey: key) }
    override func set(_ value: Bool, forKey key: String) { set(value as Any?, forKey: key) }
    override func integer(forKey key: String) -> Int { object(forKey: key) as? Int ?? 0 }
    override func bool(forKey key: String) -> Bool { object(forKey: key) as? Bool ?? false }
    override func dictionary(forKey key: String) -> [String: Any]? { object(forKey: key) as? [String: Any] }
}
