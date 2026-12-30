import Foundation
import SealedSealKeychain
import SealedSealStorage
import Testing

@testable import SealedSealShare

@MainActor @Suite(.timeLimit(.minutes(5))) struct ShareModelTests {
    private let place: TestPlace
    private let capture = FakeCapture()
    private let activity = FakeActivity()
    private let prompt: FakePrompt

    init() throws {
        place = try TestPlace()
        prompt = FakePrompt(.success(place.vaultKey))
    }

    private func model(
        _ items: [any SharedItem], prompt: FakePrompt? = nil, place: TestPlace? = nil, hasContainer: Bool = true
    ) -> ShareModel {
        let prompt = prompt ?? self.prompt
        return ShareModel(
            items: items, container: hasContainer ? (place ?? self.place).container : nil, capture: capture,
            activity: activity
        ) { _, _ in prompt }
    }

    private func item(_ name: String, gate: Gate? = nil, parts: [Double?] = []) throws -> FakeItem {
        FakeItem(url: try place.makeSource(name), gate: gate, parts: parts)
    }

    private func run(_ model: ShareModel) async {
        model.start()
        await model.waitUntilFinished()
    }

    /// Lets the model work until something happens in it.
    private func wait(_ isDone: () -> Bool) async { while !isDone() { await Task.yield() } }

    private func expectNothingSaved(prompts: Int) {
        #expect(prompt.count.withLock { $0 } == prompts)
        #expect(place.count(in: "ready") == 0 && place.count(in: "staging") == 0)
    }

    // MARK: Whole files

    @Test func filesReachTheVault() async throws {
        let model = model([try item("a.txt"), try item("b.txt")])
        await run(model)
        #expect(model.phase == .finished(nil) && model.savedCount == 2)
        #expect(prompt.count.withLock { $0 } == 1)
        #expect(!activity.isRunning.withLock { $0 })
        #expect(try await place.takeOver() == ["a.txt", "b.txt"])
    }

    @Test func oneBadFileDoesNotStopOthers() async throws {
        let missing = FakeItem(url: place.directory.appending(path: "missing.txt"))
        let model = model([
            try item("a.txt"), FakeItem(url: missing.url, isSupported: false), missing, try item("b.zip"),
            try item("c.txt"),
        ])
        await run(model)
        #expect(
            model.files.map(\.state) == [
                .saved, .failed(.unsupportedType), .failed(.unreadable), .failed(.unsupportedType), .saved,
            ])
        #expect(model.phase == .finished(nil))
        #expect(place.count(in: "ready") == 2)
    }

    /// The delivered copy may have a name of the system.
    @Test func filesKeepNamesFromSheet() async throws {
        let model = model([
            FakeItem(url: try place.makeSource("tmp1.txt"), suggestedName: "Diary.txt"),
            FakeItem(url: try place.makeSource("tmp2"), suggestedName: "Letter", fileExtension: "txt"),
        ])
        await run(model)
        #expect(model.savedCount == 2)
        #expect(try await place.takeOver() == ["Diary.txt", "Letter.txt"])
    }

    /// Until the last file is whole and durable, the sheet has only the button that cancels.
    @Test func sheetStaysOpenUntilFilesAreReady() async throws {
        let gate = Gate()
        let model = model([try item("a.txt"), try item("b.txt", gate: gate)])
        model.start()
        await wait { model.files[1].state == .delivering(nil) }
        #expect(!model.isFinished && model.savedCount == 1)
        #expect(activity.isRunning.withLock { $0 })
        gate.open()
        await model.waitUntilFinished()
        #expect(model.isFinished && place.count(in: "ready") == model.savedCount && model.savedCount == 2)
    }

    @Test func keyIsDroppedAtEnd() async throws {
        let gate = Gate()
        let model = model([try item("a.txt", gate: gate)])
        model.start()
        await wait { model.writer != nil }
        let writer = try #require(model.writer)
        gate.open()
        await model.waitUntilFinished()
        #expect(model.writer == nil)
        let source = try place.makeSource("b.txt")
        await #expect(throws: StorageError.closed) { try await writer.write(source) }
    }

    // MARK: Nothing is read

    @Test func sharingRefusesBeforePrompt() async throws {
        capture.isCaptured = true
        let model = model([try item("a.txt")])
        await run(model)
        #expect(model.phase == .finished(.captured) && !model.canRepeat)
        expectNothingSaved(prompts: 0)
    }

    @Test func noVaultExplains() async throws {
        let empty = try TestPlace(isBiometricsOn: nil)
        let off = try TestPlace(isBiometricsOn: false)
        let cases: [(ShareModel, ShareModel.StopReason)] = [
            (model([try item("a.txt")], hasContainer: false), .noVault),
            (model([try item("a.txt")], place: empty), .noVault),
            (model([try item("a.txt")], place: off), .biometricsOff),
            (model([FakeItem(url: place.directory, isSupported: false)]), .nothingSupported),
            (model([]), .nothingSupported),
        ]
        for (model, reason) in cases {
            await run(model)
            #expect(model.phase == .finished(reason))
        }
        expectNothingSaved(prompts: 0)
    }

    @Test(arguments: [
        (KeyStoreError.cancelled, ShareModel.StopReason.promptCancelled), (.notRecognized, .notRecognized),
        (.notFound, .keyUnavailable), (.unsupported, .keyUnavailable), (.notAllowedNow, .keyUnavailable),
        (.other(code: -50), .keyUnavailable),
    ])
    func cancelledPromptSavesNothing(error: KeyStoreError, reason: ShareModel.StopReason) async throws {
        let refused = FakePrompt(.failure(error))
        let model = model([try item("a.txt")], prompt: refused)
        await run(model)
        #expect(model.phase == .finished(reason) && model.files[0].state == .cancelled)
        expectNothingSaved(prompts: 0)
        // Only the user decides about another prompt.
        #expect(refused.count.withLock { $0 } == 1)
        model.start()
        await model.waitUntilFinished()
        #expect(refused.count.withLock { $0 } == (model.canRepeat ? 2 : 1))
        // The app is told nothing and its description of the vault stays.
        #expect(HandoffDescriptor.read(from: place.container)?.isBiometricsOn == true)
    }

    /// An extension sees another state than the app, so nothing here may even read it.
    @Test func stateOfBiometricsIsNeverCompared() throws {
        let sources = URL(filePath: #filePath).deletingLastPathComponent()
            .appending(path: "../../Sources/SealedSealShare").standardizedFileURL
        let files = try FileManager.default.contentsOfDirectory(at: sources, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "swift" }
        #expect(files.count > 3)
        for file in files {
            let source = try String(contentsOf: file, encoding: .utf8)
            for word in ["LAContext", "domainState", "stateHash", "SecItem", "KeychainKeyStore"] {
                #expect(!source.contains(word), "\(file.lastPathComponent): \(word)")
            }
        }
    }

    // MARK: Stopped

    @Test func sharingDuringPromptDropsAnswer() async throws {
        let held = FakePrompt(.success(place.vaultKey), isHeld: true)
        let model = model([try item("a.txt")], prompt: held)
        model.start()
        await wait { held.count.withLock { $0 } == 1 }
        capture.isCaptured = true
        await model.waitUntilFinished()
        #expect(held.cancelCount.withLock { $0 } == 1)
        #expect(model.phase == .finished(.captured) && model.writer == nil)
        expectNothingSaved(prompts: 0)
    }

    /// The task of the model has not run yet, so there is no request to cancel.
    @Test func cancellationBeforePromptShowsNone() async throws {
        let model = model([try item("a.txt")])
        model.start()
        model.cancel()
        await model.waitUntilFinished()
        #expect(model.phase == .finished(.cancelled) && model.files[0].state == .cancelled)
        expectNothingSaved(prompts: 0)
    }

    enum Stop: CaseIterable { case captured, cancelled, expired }

    @Test(arguments: Stop.allCases) func sharingDuringImportStops(stop: Stop) async throws {
        let model = model([try item("a.txt"), try item("b.txt", gate: Gate()), try item("c.txt")])
        model.start()
        await wait { model.files[1].state == .delivering(nil) }
        // The item is stopped only by the cancellation of its task.
        let expected: ShareModel.StopReason
        switch stop {
        case .captured:
            capture.isCaptured = true
            expected = .captured
        case .cancelled:
            model.cancel()
            expected = .cancelled
        case .expired:
            activity.expire()
            expected = .expired
        }
        await model.waitUntilFinished()
        #expect(model.phase == .finished(expected) && !model.canRepeat)
        #expect(model.files.map(\.state) == [.saved, .cancelled, .cancelled])
        #expect(place.count(in: "ready") == 1 && place.count(in: "staging") == 0)
    }

    /// The system does not wait for the main thread: the writer is closed when the call returns.
    @Test func expirationReleasesFiles() async throws {
        let model = model([try item("a.txt", gate: Gate())])
        model.start()
        await wait { model.writer != nil }
        let writer = try #require(model.writer)
        activity.expire()
        let source = try place.makeSource("b.txt")
        await #expect(throws: StorageError.closed) { try await writer.write(source) }
        await model.waitUntilFinished()
        #expect(!activity.isRunning.withLock { $0 })
        expectNothingSaved(prompts: 1)
    }

    @Test func slowDeliveryShowsProgressAndCancels() async throws {
        let model = model([try item("a.txt", gate: Gate(), parts: [nil, 0.25, 0.5])])
        model.start()
        await wait { model.files[0].state == .delivering(0.5) }
        model.cancel()
        await model.waitUntilFinished()
        #expect(model.phase == .finished(.cancelled) && model.files[0].state == .cancelled)
        expectNothingSaved(prompts: 1)
    }
}
