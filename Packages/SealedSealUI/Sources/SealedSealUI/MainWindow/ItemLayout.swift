import Foundation

/// The choice between the list and the grid is one for the whole app on this device, like `ItemOrder`.
extension MainWindowView.ItemLayout {
    private static let key = "itemLayout"

    /// The list when nothing valid is stored.
    init(from defaults: UserDefaults) {
        self = (defaults.object(forKey: Self.key) as? String).flatMap(Self.init) ?? .list
    }

    func store(in defaults: UserDefaults) {
        defaults.set(rawValue as Any?, forKey: Self.key)
    }
}
