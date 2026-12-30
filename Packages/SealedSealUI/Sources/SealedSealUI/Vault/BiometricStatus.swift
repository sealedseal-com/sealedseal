public enum BiometricMethod: Sendable, Equatable {
    case touchID, faceID
}

/// Why the key of the vault that was protected by biometrics is gone.
public enum BiometricLoss: Sendable, Equatable, CaseIterable {
    /// A finger or a face was added or removed.
    case enrollmentChanged
    /// The passcode of the device was removed, which deletes the key.
    case passcodeRemoved
    case keyMissing
}

/// Whether this device can open this vault with biometrics.
public struct BiometricStatus: Sendable, Equatable {
    public enum Key: Sendable, Equatable {
        /// The user has not turned the unlocking on.
        case off
        case on
        /// It was on. It stays lost until the vault is unlocked in another way, and must be turned on again.
        case lost(BiometricLoss)
    }

    public static let unavailable = BiometricStatus(method: nil, isReady: false, key: .off)

    /// `nil` when the device or this build of the app cannot use biometrics.
    public let method: BiometricMethod?
    /// `false` for example when nothing is enrolled, after too many attempts or with a closed lid of a Mac.
    public let isReady: Bool
    public let key: Key

    public init(method: BiometricMethod?, isReady: Bool, key: Key) {
        self.method = method
        self.isReady = isReady
        self.key = key
    }

    public var canUnlock: Bool { method != nil && isReady && key == .on }
}
