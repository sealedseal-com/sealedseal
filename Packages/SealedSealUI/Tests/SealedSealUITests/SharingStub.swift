import SealedSealUI

/// Made-up sharing. Tests never look at the real screen and audio of the Mac they run on.
@MainActor final class SharingStub: SharingSource {
    var screenVerdict = SharingVerdict.notShared
    var audioVerdict = SharingVerdict.notShared
    private var onChange: @MainActor @Sendable () -> Void = {}

    func screen() -> SharingVerdict { screenVerdict }
    func audio() -> SharingVerdict { audioVerdict }
    func observe(_ onChange: @escaping @MainActor @Sendable () -> Void) { self.onChange = onChange }

    /// Without `isNoticed` the notification of the system is late.
    func set(screen: SharingVerdict = .notShared, audio: SharingVerdict = .notShared, isNoticed: Bool = true) {
        (screenVerdict, audioVerdict) = (screen, audio)
        if isNoticed { onChange() }
    }
}

extension AppModel {
    convenience init(service: any VaultService) {
        self.init(service: service, sharingSource: SharingStub())
    }
}
