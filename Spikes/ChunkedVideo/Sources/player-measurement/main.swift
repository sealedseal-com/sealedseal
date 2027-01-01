import AVFoundation
import ChunkedVideoKit
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealSync

@testable import SealedSealUI
@testable import SealedSealVault

// player-measurement [size in MB] [latency ms] [Mbit/s] ["local" for content on the disk]
// The player of the app with a made-up video that is only in a simulated cloud. Nothing uses the network, and the
// temporary folder is deleted at the end.

setvbuf(stdout, nil, _IOLBF, 0)

/// As `SimulatedLink`: every chunk waits for the latency, then all transfers share the speed.
actor Connection {
    private let latency: Double
    private let bitsPerSecond: Double
    private var freeAt = ContinuousClock.now

    init(latency: Double, bitsPerSecond: Double) {
        (self.latency, self.bitsPerSecond) = (latency, bitsPerSecond)
    }

    func transfer(bytes: Int) async throws {
        try await Task.sleep(for: .seconds(latency))
        var left = bytes
        while left > 0 {
            let slice = min(left, 64 << 10)
            freeAt = max(freeAt, .now) + .seconds(Double(slice * 8) / bitsPerSecond)
            try await Task.sleep(until: freeAt, tolerance: .zero, clock: .continuous)
            left -= slice
        }
    }
}

/// The same positions as in the spike.
struct SplitMix: RandomNumberGenerator {
    var state: UInt64
    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

@MainActor final class Measurement {
    struct Timing {
        var frame: Double?
        var running: Double?
        /// Whether the viewer said before the first picture that it is loading.
        var showedLoading = false
    }

    let cloud: FakeCloud
    let video: VideoPlayerModel
    private let output = AVPlayerItemVideoOutput(pixelBufferAttributes: [
        kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
    ])
    private let segmentFrames: Int
    private var wrongFrames = 0
    private let opened = ContinuousClock.now

    init(reader: any SealedSealUI.ContentReader, cloud: FakeCloud, segmentSeconds: Double) {
        self.cloud = cloud
        segmentFrames = Int(segmentSeconds) * Int(TestVideo.framesPerSecond)
        video = VideoPlayerModel(
            reader: reader,
            makeItem: { [output] asset in
                let item = AVPlayerItem(asset: asset)
                item.add(output)
                return item
            }, onFailure: { print("  failure: \($0)") })
        video.isMuted = true
        video.player.preventsDisplaySleepDuringVideoPlayback = false
    }

    private func downloads() async -> [String] {
        await cloud.calls.filter { $0.operation == .loadChunk }.flatMap(\.names)
    }

    private func nextFrameTime() -> Double? {
        let now = output.itemTime(forHostTime: CACurrentMediaTime())
        var shown = CMTime.invalid
        guard output.hasNewPixelBuffer(forItemTime: now),
            let buffer = output.copyPixelBuffer(forItemTime: now, itemTimeForDisplay: &shown)
        else { return nil }
        let expected = Int((shown.seconds * Double(TestVideo.framesPerSecond) + 0.01).rounded(.down)) % segmentFrames
        if TestVideo.frameNumber(in: buffer) != expected { wrongFrames += 1 }
        return shown.seconds
    }

    private func waitForPlayback(at target: Double, since start: ContinuousClock.Instant) async throws -> Timing {
        var timing = Timing()
        while ContinuousClock.now - start < .seconds(20) {
            try await Task.sleep(for: .milliseconds(2))
            if timing.frame == nil, video.isLoading { timing.showedLoading = true }
            guard let time = nextFrameTime(), time > target - 0.04, time < target + 5 else { continue }
            let elapsed = (ContinuousClock.now - start) / .seconds(1)
            if timing.frame == nil { timing.frame = elapsed }
            if time >= target + 0.1 {
                timing.running = elapsed
                break
            }
        }
        return timing
    }

    private func play(for seconds: Double) async throws -> Double {
        let before = video.player.currentTime().seconds
        try await Task.sleep(for: .seconds(seconds))
        return video.player.currentTime().seconds - before
    }

    private func seek(_ name: String, to targets: [Double]) async throws {
        var timings: [Timing] = []
        var counts: [Int] = []
        for target in targets {
            let before = await downloads().count
            let start = ContinuousClock.now
            video.seek(to: target)
            let timing = try await waitForPlayback(at: target, since: start)
            timings.append(timing)
            let begun = await downloads().dropFirst(before).compactMap { $0.split(separator: "-").last }
            counts.append(begun.count)
            if timing.running ?? .infinity > 3 {
                let chunks = begun.joined(separator: " ")
                print("  \(name) to \(format(target)): \(format(timing.running)) s, chunks \(chunks)")
            }
            _ = try await play(for: 0.5)
        }
        print("  \(name), first frame: \(summary(timings.map(\.frame)))")
        print("  \(name), running: \(summary(timings.map(\.running)))")
        print("  \(name), all: \(timings.map { format($0.running) }.joined(separator: " "))")
        let slow = timings.filter { $0.frame ?? .infinity > 0.5 }
        print("  \(name), first frame after 0.5 s: \(slow.count), with loading \(slow.filter(\.showedLoading).count)")
        print("  \(name), downloads begun until running: \(counts)")
    }

    func run() async throws {
        while !video.isReady { try await Task.sleep(for: .milliseconds(2)) }
        video.togglePlayback()
        let opening = try await waitForPlayback(at: 0, since: opened)
        print("  start: first frame \(format(opening.frame)) s, running \(format(opening.running)) s")
        print("  10 s of playback: advanced \(format(try await play(for: 10))) s")
        var random = SplitMix(state: 6)
        let positions = (0..<12).map { _ in Double.random(in: 0...(video.duration - 8), using: &random) }
        try await seek("random seek", to: positions)
        try await seek("back to the first four", to: Array(positions.prefix(4)))
        // The slider dragged over four places; only the last one counts.
        let before = await downloads().count
        let start = ContinuousClock.now
        for part in [0.15, 0.35, 0.55, 0.93] {
            video.seek(to: video.duration * part)
            try await Task.sleep(for: .milliseconds(150))
        }
        let drag = try await waitForPlayback(at: video.duration * 0.93, since: start)
        print("  drag: running \(format(drag.running)) s, downloads \(await downloads().count - before)")
        let all = await downloads()
        print("  whole session: \(all.count) downloads, \(Set(all).count) distinct, wrong frames \(wrongFrames)")
        video.close()
    }
}

func format(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "none" }

func summary(_ values: [Double?]) -> String {
    let good = values.compactMap { $0 }.sorted()
    guard !good.isEmpty else { return "none" }
    let median = (good[(good.count - 1) / 2] + good[good.count / 2]) / 2
    return "median \(format(median)) s, worst \(format(good.last)) s, \(good.count)/\(values.count) succeeded"
}

func measure(megabytes: Int, latency: Double, speed: Double, isLocal: Bool) async throws {
    let folder = FileManager.default.temporaryDirectory.appending(path: "player-measurement-\(getpid())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    let segment = folder.appending(path: "segment.mp4")
    let source = folder.appending(path: "video.mp4")
    let segmentSeconds = try TestVideo.generate(at: segment, megabytes: megabytes / 8)
    try await TestVideo.assemble(segment, times: 8, to: source, type: .mp4, indexFirst: false)

    let cloud = FakeCloud()
    let (header, key, _) = try VaultHeader.create(password: "made up")
    var id: FileID?
    for name in isLocal ? ["Mac"] : ["Mac", "Phone"] {
        let root = folder.appending(path: name)
        let vault = try VaultStore.create(
            at: root, header: header, vaultKey: key,
            configuration: StorageConfiguration(cacheLimitBytes: 1 << 40, keepEverythingLocal: false))
        let isSource = id == nil
        if isSource { id = try await vault.importFile(at: source).id }
        let engine = SyncEngine(store: try SyncStore(root: root), cloud: await cloud.device())
        await engine.attach(vault)
        await engine.syncNow()
        await engine.waitUntilIdle()
        if isSource, !isLocal {
            await engine.stop()
            continue
        }
        guard let id else { return }
        let connection = Connection(latency: latency / 1000, bitsPerSecond: speed * 1_000_000)
        await cloud.setDuringTransfer { call, _ in
            // All chunks but the last one have the full size.
            if call.operation == .loadChunk { try await connection.transfer(bytes: 4 << 20) }
        }
        let reader = StoredContentReader(try await vault.openContent(id), cache: ChunkCache(), engine: engine)
        let chunks = reader.entry.layout?.chunkCount ?? 0
        print("\(isLocal ? "local" : "cloud \(latency) ms, \(speed) Mbit/s"), \(reader.length) B, \(chunks) chunks")
        try await Measurement(reader: reader, cloud: cloud, segmentSeconds: segmentSeconds).run()
        await engine.stop()
    }
}

let numbers = CommandLine.arguments.dropFirst().compactMap(Double.init)
try await measure(
    megabytes: numbers.isEmpty ? 400 : Int(numbers[0]), latency: numbers.count > 1 ? numbers[1] : 100,
    speed: numbers.count > 2 ? numbers[2] : 50, isLocal: CommandLine.arguments.contains("local"))
