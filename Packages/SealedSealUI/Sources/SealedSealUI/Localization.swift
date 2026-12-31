import Foundation

// One catalog in `Resources/` per feature; the name of the function is the name of the catalog.
extension LocalizedStringResource {
    static func about(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "About", bundle: .module)
    }

    static func common(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "Common", bundle: .module)
    }

    static func mainWindow(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "MainWindow", bundle: .module)
    }

    static func settings(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "Settings", bundle: .module)
    }

    static func setup(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "Setup", bundle: .module)
    }

    static func sharing(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "Sharing", bundle: .module)
    }

    static func sync(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "Sync", bundle: .module)
    }

    static func viewers(_ key: String.LocalizationValue) -> LocalizedStringResource {
        LocalizedStringResource(key, table: "Viewers", bundle: .module)
    }
}
