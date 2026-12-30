import AVFAudio
import LocalAuthentication
import SealedSealCore
import ShareSpikeKit
import SwiftUI
import UIKit

/// The sheet of the extension. Everything starts by itself as soon as the sheet is on the screen.
final class ShareViewController: UIViewController {
    private let journal = SharedItems.journal(String(localized: "Sharing"))
    private var isStarted = false
    private var isClosed = false

    override func viewDidLoad() {
        super.viewDidLoad()
        let view = ShareView(
            journal: journal, askAgain: { [weak self] in Task { _ = await self?.readKey() } },
            close: { [weak self] asksForTime in self?.close(asksForTime: asksForTime) })
        let host = UIHostingController(rootView: view)
        addChild(host)
        host.view.frame = self.view.bounds
        host.view.autoresizingMask = [.flexibleWidth, .flexibleHeight]
        self.view.addSubview(host.view)
        host.didMove(toParent: self)
        registerForTraitChanges([UITraitSceneCaptureState.self]) { (self: Self, _) in self.noteCapture() }
        for name in [UIScreen.capturedDidChangeNotification, AVAudioSession.routeChangeNotification] {
            NotificationCenter.default.addObserver(self, selector: #selector(captureChanged), name: name, object: nil)
        }
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        guard !isStarted, journal.isSaved else { return }
        isStarted = true
        Task { await measure() }
    }

    override func viewDidDisappear(_ animated: Bool) {
        super.viewDidDisappear(animated)
        guard !isClosed else { return }
        isClosed = true
        journal.add(String(localized: "The sheet was closed by a swipe"))
        ClosingMeasurement.start(journal, asksForTime: false)
    }

    private func measure() async {
        noteLeftovers()
        noteCapture()
        let memory = MemoryUse.now()
        let (used, available) = (megabytes(memory.used), megabytes(memory.available))
        journal.add(String(localized: "Memory at the start: used \(used), available \(available)"))
        // Without the right key the other questions can still be answered.
        let measurement = FileMeasurement(journal: journal, key: await readKey() ?? VaultKey())
        let items = extensionContext?.inputItems.compactMap { $0 as? NSExtensionItem } ?? []
        let providers = items.flatMap { $0.attachments ?? [] }
        for (index, provider) in providers.enumerated() {
            journal.add(String(localized: "File \(index + 1) of \(providers.count)"))
            await measurement.run(provider)
        }
        journal.finish()
    }

    // MARK: Face ID

    private func readKey() async -> VaultKey? {
        var problem: NSError?
        let isReady = LAContext().canEvaluatePolicy(.deviceOwnerAuthenticationWithBiometrics, error: &problem)
        if !isReady { journal.add(String(localized: "Biometrics are not ready: \(errorCode(problem))")) }
        if let expected = SharedItems.all(in: SharedItems.enrollment).first {
            journal.add(
                SpikeKey.enrollmentHash() == expected
                    ? String(localized: "State of biometrics: same as in the app")
                    : String(localized: "State of biometrics: different from the app"))
        }
        journal.add(String(localized: "Asking for the key with Face ID"))
        let reason = String(localized: "Read the made-up test key")
        let start = ContinuousClock.now
        // The Keychain blocks the thread for as long as the prompt is shown, so it must not be one of Swift.
        let result = await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                let context = LAContext()
                context.localizedReason = reason
                context.localizedFallbackTitle = ""
                continuation.resume(returning: SpikeKey.read(with: context))
            }
        }
        let time = secondsText(seconds(since: start))
        journal.add(
            result.key != nil
                ? String(localized: "Key READ after \(time)")
                : String(localized: "Key NOT read after \(time), status \(String(result.status))"))
        return result.key
    }

    // MARK: Capture and leftovers

    @objc private nonisolated func captureChanged() { Task { @MainActor in noteCapture() } }

    private func noteCapture() {
        guard !isClosed else { return }
        let scene =
            switch traitCollection.sceneCaptureState {
            case .active: "active"
            case .inactive: "inactive"
            case .unspecified: "unspecified"
            @unknown default: "unknown"
            }
        let screen = view.window?.windowScene?.screen.isCaptured.description ?? "nil"
        let isAirPlay = AVAudioSession.sharedInstance().currentRoute.outputs.contains { $0.portType == .airPlay }
        journal.add(
            String(
                localized:
                    "Capture: sceneCaptureState \(scene), isCaptured \(screen), sound to AirPlay \(isAirPlay.description)"
            ))
    }

    /// Copies that the system left in the folder of the extension after the previous runs.
    private func noteLeftovers() {
        try? FileManager.default.removeItem(at: FileMeasurement.scratch)
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        let files = FileManager.default.enumerator(
            at: FileManager.default.temporaryDirectory, includingPropertiesForKeys: Array(keys))
        let sizes = (files?.allObjects as? [URL] ?? []).compactMap { url -> Int? in
            guard let values = try? url.resourceValues(forKeys: keys), values.isRegularFile == true else { return nil }
            return values.fileSize ?? 0
        }
        let size = megabytes(sizes.reduce(0, +))
        journal.add(String(localized: "Left in tmp from before: \(sizes.count) files, \(size)"))
    }

    // MARK: Closing

    private func close(asksForTime: Bool) {
        guard !isClosed, let context = extensionContext else { return }
        isClosed = true
        journal.add(
            asksForTime
                ? String(localized: "Closed with a request for time")
                : String(localized: "Closed without a request for time"))
        ClosingMeasurement.start(journal, asksForTime: asksForTime)
        context.completeRequest(returningItems: nil)
    }
}

private struct ShareView: View {
    let journal: RunJournal
    let askAgain: () -> Void
    let close: (_ asksForTime: Bool) -> Void

    var body: some View {
        if journal.isSaved {
            TimelineView(.periodic(from: .now, by: 0.5)) { _ in content(journal.record) }
        } else {
            VStack(spacing: 16) {
                Text("The results cannot be saved, nothing can be measured.")
                Button("Close") { close(false) }
            }
        }
    }

    private func content(_ record: RunRecord) -> some View {
        List {
            Section {
                if record.isFinished {
                    Text("Finished. Close the sheet with one of the buttons.").font(.headline)
                } else {
                    Label {
                        Text("Measuring, please wait")
                    } icon: {
                        ProgressView()
                    }.font(.headline)
                }
                Button("Close") { close(false) }
                Button("Close and ask for time") { close(true) }
                if record.isFinished { Button("Ask for Face ID again", action: askAgain) }
            }
            Section {
                ForEach(Array(record.lines.enumerated().reversed()), id: \.offset) { _, line in
                    Text(verbatim: "\(secondsText(line.seconds))  \(line.text)").font(.caption.monospacedDigit())
                }
            }
        }
    }
}
