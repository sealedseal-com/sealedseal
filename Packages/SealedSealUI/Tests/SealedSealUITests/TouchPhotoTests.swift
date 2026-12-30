#if os(macOS)
import AppKit
import SealedSealCore
import SealedSealInMemoryVault
import SwiftUI
import Testing

@testable import SealedSealUI

/// Photos on iPhone and iPad: full screen, swiping and what is decoded ahead for it.
@MainActor @Suite(.serialized, .timeLimit(.minutes(2))) struct TouchPhotoTests {
    private let vault = InMemoryVaultService(password: "made up", chunkSize: 4 << 20)

    /// `nil` is a damaged photo.
    private func open(_ photos: [Data?], at index: Int = 0) async throws -> ViewerModel {
        try await vault.unlock(password: "made up")
        for (number, photo) in photos.enumerated() {
            try await vault.addFile(named: "\(number).jpg", content: photo ?? Data("damaged".utf8))
        }
        let items = try await vault.children(of: nil)
        let model = ViewerModel(
            service: vault, entry: items[index], folderItems: items, folderName: nil, onClose: {}, onLocked: {})
        model.preparesNeighbors = true
        return model
    }

    private func small() throws -> Data { try ViewerTests.photo(width: 40, height: 20) }

    /// The names of the photos decoded ahead, when that is finished.
    private func prepared(_ model: ViewerModel) async throws -> [String] {
        await model.preparing?.value
        return try await vault.children(of: nil).filter { model.prepared[$0.id] != nil }.map(\.name)
    }

    // MARK: Swiping

    @Test func swipeFollowsFingerAndEndsAtNeighbor() {
        let swipe = PhotoSwipe(width: 400, hasPrevious: true, hasNext: true, isCloseUp: false)
        #expect(swipe.offset(-120) == -120 && swipe.offset(120) == 120)
        #expect(swipe.step(translation: -120, predicted: -150) == 0)
        #expect(swipe.step(translation: -210, predicted: -210) == 1)
        #expect(swipe.step(translation: 60, predicted: 500) == -1)
        // The finger turned back.
        #expect(swipe.step(translation: -120, predicted: 300) == 0)
    }

    @Test func swipeSpringsBackAtBothEnds() {
        let first = PhotoSwipe(width: 400, hasPrevious: false, hasNext: true, isCloseUp: false)
        #expect(first.offset(300) == 100 && first.step(translation: 300, predicted: 900) == 0)
        #expect(first.step(translation: -300, predicted: -900) == 1)
        let last = PhotoSwipe(width: 400, hasPrevious: true, hasNext: false, isCloseUp: false)
        #expect(last.offset(-300) == -100 && last.step(translation: -300, predicted: -900) == 0)
        #expect(last.step(translation: 300, predicted: 900) == -1)
    }

    @Test func zoomedPhotoDoesNotPage() {
        let fit: CGFloat = 0.25
        var zoom = PhotoZoom()
        #expect(!zoom.isCloseUp(fit: fit))
        zoom.change(by: PhotoZoom.step, fit: fit)
        #expect(zoom.isCloseUp(fit: fit))
        let swipe = PhotoSwipe(width: 400, hasPrevious: true, hasNext: true, isCloseUp: true)
        #expect(swipe.offset(-300) == 0 && swipe.step(translation: -300, predicted: -900) == 0)
        // Smaller than in the window there is nothing to move.
        zoom.toggleActualPixels(displayScale: 3)
        zoom.set(0.5, fit: 1, displayScale: 3)
        #expect(!zoom.isCloseUp(fit: 1))
    }

    /// Large, small and a photo whose actual pixels are smaller than the window.
    @Test(arguments: [0.1, 0.5, 1]) func doubleTapZoomsInAndBack(fit: CGFloat) {
        var zoom = PhotoZoom()
        zoom.toggleCloseUp(fit: fit, displayScale: 3)
        #expect(zoom.isCloseUp(fit: fit))
        zoom.toggleCloseUp(fit: fit, displayScale: 3)
        #expect(zoom == PhotoZoom())
    }

    // MARK: Neighbours

    @Test func onlyNeighborsArePreparedAndThenReleased() async throws {
        let model = try await open((0..<5).map { _ in try small() })
        await model.load()
        #expect(try await prepared(model) == ["1.jpg"])
        await model.showPhoto(by: 1)
        #expect(try await prepared(model) == ["1.jpg", "2.jpg", "0.jpg"].sorted())
        await model.showPhoto(by: 1)
        await model.showPhoto(by: 1)
        // The open one only if there was time to prepare it.
        #expect(try await prepared(model).filter { $0 != "3.jpg" } == ["2.jpg", "4.jpg"])
        model.leave()
        #expect(model.prepared.isEmpty)
    }

    @Test(arguments: [true, false]) func lockReleasesPhotos(isPrepared: Bool) async throws {
        let model = try await open([small(), small()])
        await model.load()
        let preparing = model.preparing
        if isPrepared { #expect(try await prepared(model) == ["1.jpg"]) }
        // What `AppModel` does before it wipes the keys. A photo decoded meanwhile must not come back.
        model.close()
        await preparing?.value
        #expect(model.prepared.isEmpty && model.photo == nil)
    }

    @Test func nothingIsDownloadedAhead() async throws {
        let model = try await open((0..<3).map { _ in try small() }, at: 1)
        let items = try await vault.children(of: nil)
        await vault.setState(.inCloudOnly, of: items[0].id)
        await vault.setState(.waitingForUpload, of: items[2].id)
        await model.load()
        #expect(try await prepared(model) == ["2.jpg"])
    }

    /// The preview takes the place of the photo without a jump, and the best image then the place of the preview.
    @Test func neighborIsShownAtOnceAndThenAtItsBest() async throws {
        let model = try await open([small(), ViewerContentTests.photo()])
        await model.load()
        _ = try await prepared(model)
        let id = try #require(model.photo(by: 1)?.id)
        let preview = try #require(model.prepared[id])
        #expect(preview.image.width == 3000 && preview.size == CGSize(width: 4032, height: 3024))
        let paging = Task { await model.showPhoto(by: 1) }
        while model.entry.id != id { await Task.yield() }
        #expect(model.photo?.size == preview.size)
        await paging.value
        #expect(model.photo?.image.width == 4032 && model.photo?.size == preview.size)
    }

    // MARK: Full screen

    @Test func fullScreenStaysWhilePagingAlsoPastDamagedPhoto() async throws {
        let model = try await open([small(), nil, small()])
        await model.load()
        model.isFullScreen = true
        await model.showPhoto(by: 1)
        guard case .failed(.unreadable) = model.content else { return #expect(Bool(false), "\(model.content)") }
        #expect(model.isFullScreen)
        #expect(try await prepared(model) == ["0.jpg", "2.jpg"])
        await model.showPhoto(by: 1)
        #expect(model.isFullScreen && model.photo != nil)
        model.close()
        #expect(!model.isFullScreen)
    }

    private func host(_ view: some View, width: CGFloat, height: CGFloat) -> NSHostingView<some View> {
        let host = NSHostingView(
            rootView: view.environment(\.isTouch, true).environment(\.isNarrow, true)
                .environment(\.colorScheme, .dark).frame(width: width, height: height))
        host.appearance = NSAppearance(named: .darkAqua)
        host.frame = CGRect(x: 0, y: 0, width: width, height: height)
        host.layoutSubtreeIfNeeded()
        return host
    }

    /// Ends with the first success and looks at most 200 times, because every look draws the whole view again.
    private func wait(until isDone: () throws -> Bool) async throws {
        let end = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < end {
            if try autoreleasepool(invoking: isDone) { return }
            try await Task.sleep(for: .milliseconds(50))
        }
        Issue.record("Nothing came in time")
    }

    @Test(arguments: [CGSize(width: 300, height: 640), CGSize(width: 667, height: 375)])
    func hidingControlsDoesNotMovePhoto(size: CGSize) async throws {
        let model = try await open([ViewerContentTests.photo(width: 800, height: 600)])
        let host = host(ViewerView(model: model), width: size.width, height: size.height)
        try await wait { model.photo != nil }
        // The edges of the photo when it has the whole display.
        let fit = PhotoZoom.fit(CGSize(width: 800, height: 600), in: size)
        let (width, height) = (800 * fit / size.width, 600 * fit / size.height)
        func isWhole(rows: [Double]) throws -> Bool {
            let pixels = try Pixels(of: host)
            return [-0.48, 0.48].allSatisfy { column in
                rows.allSatisfy { row in
                    Sample.isColor(
                        (row < 0 ? 0 : 2) + (column < 0 ? 0 : 1),
                        pixels.color(atX: 0.5 + column * width, y: 0.5 + row * height))
                }
            }
        }
        // With the controls only the middle is certain to be free.
        try await wait { try isWhole(rows: [-0.1, 0.1]) }
        model.isFullScreen = true
        try await wait { try isWhole(rows: [-0.48, -0.1, 0.1, 0.48]) }
        model.close()
    }

    @Test(arguments: [CGSize(width: 300, height: 640), CGSize(width: 667, height: 375)])
    func coverHidesFullScreenPhoto(size: CGSize) async throws {
        let app = AppModel(service: vault)
        await app.start()
        guard case .locked(let unlock) = app.phase else { return #expect(Bool(false)) }
        unlock.password = "made up"
        await unlock.submit()
        let photo = try await vault.addFile(named: "a.jpg", content: ViewerContentTests.photo(width: 800, height: 600))
        guard case .unlocked(let browser) = app.phase else { return #expect(Bool(false)) }
        await browser.reload()
        await browser.open(photo.id)
        let viewer = try #require(app.viewer)
        viewer.isFullScreen = true
        let host = host(RootView(model: app), width: size.width, height: size.height)
        func hasPhoto() throws -> Bool {
            // One point in the red and one in the green quarter.
            let pixels = try Pixels(of: host)
            return Sample.isColor(0, pixels.color(atX: 0.4, y: 0.45))
                || Sample.isColor(1, pixels.color(atX: 0.6, y: 0.45))
        }
        try await wait { try hasPhoto() }
        app.isCovered = true
        // At once, without waiting for any animation.
        #expect(try !hasPhoto())
        await app.lock()
        #expect(app.viewer == nil && viewer.photo == nil && viewer.prepared.isEmpty)
    }

    // MARK: Orientations

    /// The keys that Xcode puts into the Info.plist of the app; the files with the rest must not contradict them.
    @Test func appDeclaresOrientations() throws {
        let root = URL(filePath: #filePath).deletingLastPathComponent().appending(path: "../../../..").standardized
        let project = try String(contentsOf: root.appending(path: "project.yml"), encoding: .utf8)
        let prefix = "UIInterfaceOrientation"
        let phone = ["Portrait", "LandscapeLeft", "LandscapeRight"]
        for (device, expected) in [("iPhone", phone), ("iPad", phone + ["PortraitUpsideDown"])] {
            let key = "INFOPLIST_KEY_UISupportedInterfaceOrientations_\(device): "
            let line = try #require(project.split(separator: "\n").first { $0.contains(key) })
            let value = try #require(line.split(separator: ": ").last).trimmingCharacters(in: ["\"", " "])
            #expect(Set(value.split(separator: " ").map(String.init)) == Set(expected.map { prefix + $0 }))
        }
        for name in ["Info", "InfoSync"] {
            let data = try Data(contentsOf: root.appending(path: "Apps/SealedSeal-iOS/\(name).plist"))
            let plist = try PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any]
            #expect(try #require(plist).keys.allSatisfy { !$0.hasPrefix("UISupportedInterfaceOrientations") })
        }
    }
}
#endif
