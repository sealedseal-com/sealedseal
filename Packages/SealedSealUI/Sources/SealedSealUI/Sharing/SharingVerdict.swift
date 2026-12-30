/// Whether the screen or the audio leaves the device, as far as the system tells.
public enum SharingVerdict: Equatable, Sendable {
    /// The name of the target often contains the name of a person. Show it only in the warning, never log it.
    case shared(target: String?)
    case notShared
    /// The system gives no answer, or the specification does not say how to treat it. It blocks nothing.
    case unclear

    var isShared: Bool { if case .shared = self { true } else { false } }
}

/// Where the audio goes.
struct AudioOutput: Equatable {
    enum Kind: CaseIterable {
        case airPlay
        /// The speaker or the receiver of the device. The Mac reports also wired headphones like this.
        case builtIn
        case wiredHeadphones
        /// Headphones and speakers look the same.
        case bluetooth
        /// HDMI, DisplayPort, USB, line out, a car, a virtual device and everything newer.
        case other
    }

    let kind: Kind
    var name = ""
}

extension SharingVerdict {
    /// One AirPlay output is enough. Otherwise all outputs must be known as local.
    init(outputs: [AudioOutput]) {
        if let remote = outputs.first(where: { $0.kind == .airPlay }) {
            self = .shared(target: remote.name.isEmpty ? nil : remote.name)
        } else if !outputs.isEmpty, outputs.allSatisfy({ $0.kind != .other }) {
            self = .notShared
        } else {
            self = .unclear
        }
    }

    /// One value for every display or scene, `nil` when the system does not know it. The system never says where the
    /// picture goes.
    init(captures: [Bool?]) {
        if captures.contains(true) {
            self = .shared(target: nil)
        } else {
            self = captures.isEmpty || captures.contains(nil) ? .unclear : .notShared
        }
    }
}
