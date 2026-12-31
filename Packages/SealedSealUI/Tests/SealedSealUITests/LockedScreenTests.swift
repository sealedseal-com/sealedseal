import Foundation
import SealedSealInMemoryVault
import Testing

@testable import SealedSealUI

#if os(macOS)
import AppKit
import SwiftUI
#endif

/// Which form the locked screen shows, and what it looks like.
@MainActor @Suite(.timeLimit(.minutes(1))) struct LockedScreenTests {
    private struct WrongScreen: Error {}

    private let password = "made-up password"
    private let service = InMemoryVaultService(password: "made-up password")

    private func setBiometrics(
        _ method: BiometricMethod? = .touchID, isReady: Bool = true, key: BiometricStatus.Key = .on
    ) async {
        await service.setBiometrics(BiometricStatus(method: method, isReady: isReady, key: key))
    }

    /// The locked screen after the first prompt was cancelled, or without one when nothing can be asked for.
    private func lockedModel(cancelled: Bool = true) async throws -> AppModel {
        if cancelled { await service.setFailure(.biometricsCancelled, for: .biometrics) }
        let model = AppModel(service: service)
        await model.start()
        let unlock = try unlockModel(model)
        try await wait { unlock.form != .unknown && !unlock.isWorking }
        if cancelled { try await wait { await service.promptCount == 1 && !unlock.isWorking } }
        return model
    }

    private func unlockModel(_ model: AppModel) throws -> UnlockModel {
        guard case .locked(let unlock) = model.phase else { throw WrongScreen() }
        return unlock
    }

    private func wait(until isDone: () async -> Bool) async throws {
        for _ in 0..<1000 where await !isDone() { try await Task.sleep(for: .milliseconds(5)) }
        try #require(await isDone())
    }

    // MARK: Forms

    @Test func nothingIsOfferedUntilBiometricsAreKnown() async {
        let gate = VaultGate(service: service) { false }
        let unlock = UnlockModel(gate: gate, onUnlock: {}, onForgottenPassword: {})
        #expect(unlock.form == .unknown)
        await unlock.refreshBiometrics()
        #expect(unlock.form == .password(alternative: nil))
    }

    @Test(arguments: [BiometricMethod.touchID, .faceID])
    func biometricsComeFirstAlsoAfterCancel(method: BiometricMethod) async throws {
        await setBiometrics(method)
        let unlock = try unlockModel(try await lockedModel())
        #expect(unlock.form == .biometrics(method))
        #expect(unlock.error == nil)
    }

    @Test func linksSwitchFormsAndLinkBackOpensOnePrompt() async throws {
        await setBiometrics()
        let model = try await lockedModel()
        let unlock = try unlockModel(model)
        unlock.choosePassword()
        #expect(unlock.form == .password(alternative: .touchID))
        unlock.password = "wrong"
        await unlock.submit()
        #expect(unlock.error == .wrongPassword && unlock.form == .password(alternative: .touchID))
        unlock.password = "half typed"
        #expect(await service.promptCount == 1)
        await service.holdPrompts()
        let choosing = Task { await unlock.chooseBiometrics() }
        try await wait { await service.promptCount == 2 }
        #expect(unlock.form == .biometrics(.touchID) && unlock.isWorking)
        #expect(unlock.password.isEmpty && unlock.error == nil)
        // A double click, and the events that come with the prompt.
        await unlock.chooseBiometrics()
        await model.userDidReturn()?.value
        #expect(await service.promptCount == 2)
        await service.answerPrompts()
        await choosing.value

        // Cancelled, so only the button or the link asks again.
        #expect(unlock.form == .biometrics(.touchID) && unlock.error == nil && !unlock.isWorking)
        model.registerActivity()
        await model.userDidReturn()?.value
        #expect(await service.promptCount == 2)
        unlock.choosePassword()
        await service.setFailure(nil, for: .biometrics)
        await unlock.chooseBiometrics()
        #expect(await service.promptCount == 3)
        guard case .unlocked = model.phase else { throw WrongScreen() }
    }

    @Test func everyLockStartsWithBiometrics() async throws {
        await setBiometrics()
        let model = try await lockedModel()
        let unlock = try unlockModel(model)
        unlock.choosePassword()
        unlock.password = password
        await unlock.submit()
        guard case .unlocked(let browser) = model.phase else { throw WrongScreen() }
        browser.lock()
        let next = try unlockModel(model)
        try await wait { next.form == .biometrics(.touchID) }
        next.choosePassword()
        await model.lock()
        let last = try unlockModel(model)
        try await wait { last.form == .biometrics(.touchID) }
    }

    @Test(arguments: [
        BiometricStatus.unavailable, BiometricStatus(method: .touchID, isReady: true, key: .off),
        BiometricStatus(method: .touchID, isReady: false, key: .on),
        BiometricStatus(method: .faceID, isReady: true, key: .lost(.enrollmentChanged)),
    ])
    func passwordIsShownAtOnceWithoutWayBack(status: BiometricStatus) async throws {
        await service.setBiometrics(status)
        let unlock = try unlockModel(try await lockedModel(cancelled: false))
        #expect(unlock.form == .password(alternative: nil))
        #expect(await service.promptCount == 0)
    }

    @Test func failedAttemptStaysAndLockoutShowsPasswordWithReason() async throws {
        await setBiometrics()
        let unlock = try unlockModel(try await lockedModel())
        await service.setFailure(.biometricsNotRecognized, for: .biometrics)
        await unlock.unlockWithBiometrics()
        #expect(unlock.form == .biometrics(.touchID) && unlock.error == .biometricsNotRecognized)
        // The system allows no more attempts.
        await service.holdPrompts()
        let attempt = Task { await unlock.unlockWithBiometrics() }
        try await wait { await service.promptCount == 3 }
        await setBiometrics(isReady: false)
        await service.answerPrompts()
        await attempt.value
        #expect(unlock.form == .password(alternative: nil) && unlock.error == .biometricsNotRecognized)
    }

    /// For example when the lid of a Mac is opened: the typed text must not disappear.
    @Test(arguments: [true, false]) func typedPasswordStaysWhenBiometricsBecomeUsable(isTyped: Bool) async throws {
        await setBiometrics(isReady: false)
        let unlock = try unlockModel(try await lockedModel(cancelled: false))
        if isTyped { unlock.password = "half typed" }
        await setBiometrics()
        await unlock.refreshBiometrics()
        #expect(unlock.form == (isTyped ? .password(alternative: .touchID) : .biometrics(.touchID)))
        #expect(unlock.password == (isTyped ? "half typed" : ""))
    }

    // MARK: View

    #if os(macOS)
    /// The approved picture is kept in the brand assets too.
    @Test func pictureIsApprovedOne() throws {
        let tests = URL(filePath: #filePath).deletingLastPathComponent()
        let asset = "../../Sources/SealedSealUI/Resources/Images.xcassets/LockSeal.imageset/lock-seal.svg"
        let used = try Data(contentsOf: tests.appending(path: asset).standardized)
        let source = tests.appending(path: "../../../../assets/brand/lock-seal.svg").standardized
        #expect(try used == Data(contentsOf: source))
    }

    private static func field(in view: NSView) -> NSTextField? {
        if let field = view as? NSTextField, field.isEditable { return field }
        return view.subviews.lazy.compactMap { field(in: $0) }.first
    }

    /// The window is never shown.
    @Test func passwordFieldGetsFocus() async throws {
        await setBiometrics()
        let unlock = try unlockModel(try await lockedModel())
        let window = NSWindow(
            contentRect: CGRect(x: 0, y: 0, width: 860, height: 720), styleMask: [], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        let host = NSHostingView(rootView: UnlockView(model: unlock))
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        #expect(Self.field(in: host) == nil)

        unlock.choosePassword()
        try await wait {
            host.layoutSubtreeIfNeeded()
            return Self.field(in: host)?.currentEditor() != nil
        }
        // The field is disabled during the work, which takes the focus away.
        unlock.password = "wrong"
        await unlock.submit()
        #expect(unlock.error == .wrongPassword)
        try await wait {
            host.layoutSubtreeIfNeeded()
            return Self.field(in: host)?.currentEditor() != nil
        }

        // A lockout shows the field while the work still runs.
        await service.setFailure(.biometricsNotRecognized, for: .biometrics)
        await service.holdPrompts()
        let attempt = Task { await unlock.chooseBiometrics() }
        try await wait { await service.promptCount == 2 }
        try await wait {
            host.layoutSubtreeIfNeeded()
            return Self.field(in: host) == nil
        }
        await setBiometrics(isReady: false)
        await service.answerPrompts()
        await attempt.value
        try await wait {
            host.layoutSubtreeIfNeeded()
            return Self.field(in: host)?.currentEditor() != nil
        }
    }

    /// The picture is the first thing to give way, and only as much as needed.
    @Test func pictureShrinksInLowWindow() {
        let rest: CGFloat = 300
        func side(_ available: CGFloat, width: CGFloat? = 400) -> CGFloat {
            PictureColumn(availableHeight: available).pictureSide(width: width, rest: rest)
        }
        #expect(side(1000) == 150)
        #expect(side(466) == 150)
        #expect(side(400) == 84)
        #expect(side(200) == 48)
        #expect(side(1000, width: 100) == 100)
    }

    // MARK: Cover

    /// The rows of the seal, which is alone above the title.
    private struct Seal: Equatable {
        let top: Int
        let pixels: [[UInt8]]

        /// The seal is round, so its middle row is the widest one.
        var middle: CGPoint {
            let row = pixels[pixels.count / 2]
            let isSeal = { (column: Int) in row[column * 4] != row[0] || row[column * 4 + 1] != row[1] }
            let columns = 0..<row.count / 4
            return CGPoint(
                x: Double((columns.first(where: isSeal) ?? 0) + (columns.last(where: isSeal) ?? 0) + 1) / 2,
                y: Double(top) + Double(pixels.count) / 2)
        }
    }

    /// The rows of what the view draws in a window that does not exist.
    private func rows(of view: some View, size: CGSize, isTouch: Bool) throws -> [[UInt8]] {
        let host = NSHostingView(
            rootView: view.environment(\.isTouch, isTouch).environment(\.isNarrow, isTouch)
                .environment(\.colorScheme, .dark).environment(\.locale, Locale(identifier: "cs"))
                .frame(width: size.width, height: size.height))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(origin: .zero, size: size)
        host.layoutSubtreeIfNeeded()
        let bitmap = try #require(
            NSBitmapImageRep(
                bitmapDataPlanes: nil, pixelsWide: Int(size.width), pixelsHigh: Int(size.height), bitsPerSample: 8,
                samplesPerPixel: 4, hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0,
                bitsPerPixel: 32))
        bitmap.size = size
        host.cacheDisplay(in: host.bounds, to: bitmap)
        let data = try #require(bitmap.bitmapData)
        return (0..<bitmap.pixelsHigh).map { row in
            Array(UnsafeBufferPointer(start: data + row * bitmap.bytesPerRow, count: bitmap.pixelsWide * 4))
        }
    }

    private func seal(in view: some View, size: CGSize, isTouch: Bool) throws -> Seal {
        let rows = try rows(of: view, size: size, isTouch: isTouch)
        let top = try #require(rows.firstIndex { $0 != rows[0] })
        // Up to the empty space above the title.
        return Seal(top: top, pixels: Array(rows[top...].prefix { $0 != rows[0] }))
    }

    /// The picture must not jump when the locked screen follows the cover.
    @Test(arguments: [
        BiometricStatus(method: .touchID, isReady: true, key: .on),
        BiometricStatus(method: .faceID, isReady: true, key: .lost(.enrollmentChanged)), .unavailable,
    ])
    func sealStaysWhereCoverShowedIt(status: BiometricStatus) async throws {
        // Without the picture the titles would be compared, and those are different.
        try #require(
            Bundle.module.image(forResource: "LockSeal") != nil,
            "The asset catalog is not compiled; run the tests with make test")
        let model = AppModel(service: service)
        await model.start()
        let first = try unlockModel(model)
        first.password = password
        await first.submit()
        guard case .unlocked = model.phase else { throw WrongScreen() }
        // Afterwards, because the password ends the loss of a key.
        await service.setBiometrics(status)
        await model.keys.refreshBiometrics()

        let sizes = [(860.0, 720.0, false), (860, 420, false), (300, 640, true), (820, 1000, true)]
        func covers() throws -> [Seal] {
            try sizes.map { try seal(in: CoverView(model: model), size: CGSize(width: $0, height: $1), isTouch: $2) }
        }
        let open = try covers()
        #expect(open[0].pixels.count > 130 && open[2].pixels.count > 130)
        model.isCovered = true
        await model.lock()
        let unlock = try unlockModel(model)
        try await wait { unlock.form != .unknown }
        let locked = try sizes.map {
            try seal(in: UnlockView(model: unlock), size: CGSize(width: $0, height: $1), isTouch: $2)
        }
        for (index, seal) in locked.enumerated() {
            let places = try [open[index].top, covers()[index].top, seal.top]
            #expect(Set(places).count == 1, "\(sizes[index]): \(places)")
            #expect(try open[index] == seal && covers()[index] == seal, "\(sizes[index])")
        }
    }

    /// On iPhone and iPad the seal is in the middle of the display, and neither the form nor a message moves it.
    @Test(arguments: [BiometricStatus(method: .faceID, isReady: true, key: .on), .unavailable])
    func sealIsInMiddleOfDisplay(status: BiometricStatus) async throws {
        try #require(Bundle.module.image(forResource: "LockSeal") != nil, "Run the tests with make test")
        await service.setBiometrics(status)
        let model = try await lockedModel(cancelled: status.canUnlock)
        let unlock = try unlockModel(model)
        func check(_ size: CGSize) throws {
            let locked = try seal(in: UnlockView(model: unlock), size: size, isTouch: true)
            let isSameAsCover = try seal(in: CoverView(model: model), size: size, isTouch: true) == locked
            // Only numbers, so that a failure does not describe every pixel.
            let (middle, height) = (locked.middle, locked.pixels.count)
            #expect(height > 130)
            #expect(abs(middle.x - size.width / 2) <= 1 && abs(middle.y - size.height / 2) <= 1, "\(size): \(middle)")
            #expect(isSameAsCover, "\(size)")
        }
        let displays = [(402.0, 874.0), (375, 667), (820, 1180), (1180, 820)].map { CGSize(width: $0, height: $1) }
        for size in displays {
            try check(size)
            // Other tests need the main actor too.
            await Task.yield()
        }
        if status.canUnlock {
            await service.setFailure(.biometricsNotRecognized, for: .biometrics)
            await unlock.unlockWithBiometrics()
        } else {
            unlock.password = "wrong"
            await unlock.submit()
        }
        #expect(unlock.error != nil)
        try check(displays[0])
    }

    /// The horizontal middle of the title, which is the first thing under the seal.
    private func titleMiddle(in view: some View, under seal: Seal, size: CGSize) throws -> Double {
        let rows = try rows(of: view, size: size, isTouch: false)
        let title = rows[(seal.top + seal.pixels.count)...].drop { $0 == rows[0] }.prefix { $0 != rows[0] }
        let columns = (0..<Int(size.width)).filter { column in
            title.contains { $0[column * 4..<column * 4 + 3] != rows[0][column * 4..<column * 4 + 3] }
        }
        return Double(try #require(columns.first) + #require(columns.last) + 1) / 2
    }

    /// On the Mac the seal and the title are in the middle of the column, which is in the middle of the window.
    @Test(arguments: [
        (BiometricStatus(method: .touchID, isReady: true, key: .on), 300.0), (.unavailable, 380),
    ])
    func sealIsInMiddleOfColumnOnMac(status: BiometricStatus, lowHeight: Double) async throws {
        try #require(Bundle.module.image(forResource: "LockSeal") != nil, "Run the tests with make test")
        await service.setBiometrics(status)
        let model = try await lockedModel(cancelled: status.canUnlock)
        let unlock = try unlockModel(model)
        func check(_ view: some View, _ size: CGSize, isReduced: Bool = false) throws {
            let seal = try seal(in: view, size: size, isTouch: false)
            let (middle, height) = (seal.middle.x, seal.pixels.count)
            #expect(isReduced ? (48..<130).contains(height) : height > 130, "\(size): \(height)")
            #expect(abs(middle - size.width / 2) <= 1, "\(size): \(middle)")
            let title = try titleMiddle(in: view, under: seal, size: size)
            #expect(abs(title - size.width / 2) <= 2, "\(size): \(title)")
        }
        let windows = [(860.0, 720.0), (1281, 800), (860, lowHeight)].map { CGSize(width: $0, height: $1) }
        for size in windows {
            try check(UnlockView(model: unlock), size, isReduced: size.height == lowHeight)
            // Other tests need the main actor too.
            await Task.yield()
            try check(CoverView(model: model), size, isReduced: size.height == lowHeight)
            await Task.yield()
        }
        if status.canUnlock {
            await service.setFailure(.biometricsNotRecognized, for: .biometrics)
            await unlock.unlockWithBiometrics()
        } else {
            unlock.password = "wrong"
            await unlock.submit()
        }
        #expect(unlock.error != nil)
        try check(UnlockView(model: unlock), windows[0])
    }

    /// Without enough room the seal first moves up and only then gets smaller; the form stays whole.
    @Test func sealGivesWayOnlyWhenFormDoesNotFit() {
        func seal(_ height: CGFloat, keyboard: CGFloat = 0, form: CGFloat) -> CGRect {
            let insets = EdgeInsets(top: 0, leading: 0, bottom: keyboard, trailing: 0)
            return CenteredPictureColumn(area: CGSize(width: 667, height: height - keyboard), insets: insets)
                .seal(formHeight: form)
        }
        #expect(seal(667, form: 230).midY == 333.5)
        // The parts of the display under the camera and the home indicator are not the same.
        let insets = EdgeInsets(top: 62, leading: 0, bottom: 34, trailing: 0)
        let column = CenteredPictureColumn(area: CGSize(width: 402, height: 778), insets: insets)
        #expect(column.seal(formHeight: 230).midY + 62 == 437 && column.seal(formHeight: 230).midX == 201)
        #expect(seal(667, keyboard: 260, form: 230).width == 141)
        #expect(seal(667, keyboard: 240, form: 230) == CGRect(x: 258.5, y: 23, width: 150, height: 150))
        #expect(seal(375, form: 150) == CGRect(x: 258.5, y: 51, width: 150, height: 150))
        #expect(seal(375, form: 230).size == CGSize(width: 109, height: 109))
        // The largest text needs the whole width of a narrow window.
        let narrow = CenteredPictureColumn(area: CGSize(width: 130, height: 640), insets: EdgeInsets())
        #expect(narrow.seal(formHeight: 300).width == 82)
        #expect(seal(375, keyboard: 200, form: 230) == CGRect(x: 309.5, y: 12, width: 48, height: 48))
    }

    /// See `OffscreenRenderer` and `TouchRenderings`.
    @Test(.enabled(if: OffscreenRenderer.directory != nil)) func pictures() async throws {
        await setBiometrics()
        let model = try await lockedModel()
        let unlock = try unlockModel(model)
        model.isCovered = true
        try await render(model, "0-cover")
        model.isCovered = false
        try await render(model, "1-touch-id")
        unlock.choosePassword()
        try await render(model, "2-password")
        await service.setFailure(.biometricsNotRecognized, for: .biometrics)
        await unlock.chooseBiometrics()
        try await render(model, "3-not-recognized")
        await service.setFailure(.biometricKeyLost(.enrollmentChanged), for: .biometrics)
        await unlock.unlockWithBiometrics()
        try await render(model, "4-lost")
        await setBiometrics(.faceID)
        await unlock.refreshBiometrics()
        try await render(model, "5-face-id")
    }

    private func render(_ model: AppModel, _ name: String) async throws {
        let sizes = [
            ("mac", 860.0, 720.0), ("low", 860, 420), ("narrow", 300, 640), ("large-text", 130, 640),
            ("keyboard", 300, 330), ("landscape", 667, 375), ("ipad", 1000, 820),
        ]
        for (kind, width, height) in sizes {
            let isTouch = kind != "mac" && kind != "low"
            let view = RootView(model: model).environment(\.isTouch, isTouch).environment(\.isNarrow, isTouch)
                .environment(\.dynamicTypeSize, kind == "large-text" ? .accessibility5 : .large)
            try await OffscreenRenderer.render(
                view, named: "lock-\(name)-\(kind)", size: CGSize(width: width, height: height))
        }
    }
    #endif
}
