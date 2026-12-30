import AVFoundation
import ChunkedVideoKit
import CryptoKit
import UniformTypeIdentifiers

// chunked-video [size in MB] [latency ms] [Mbit/s] [only cases whose name starts with this text]
// Generates the test videos in a temporary folder, measures every case in a fresh child process
// (so that start time and peak memory are not affected by the previous one) and deletes the folder.

setvbuf(stdout, nil, _IOLBF, 0)

func format(_ value: Double?) -> String { value.map { String(format: "%.2f", $0) } ?? "none" }

func summary(_ values: [Double?]) -> String {
    let good = values.compactMap { $0 }.sorted()
    guard !good.isEmpty else { return "none" }
    let middle = good.count / 2
    let median = good.count % 2 == 0 ? (good[middle - 1] + good[middle]) / 2 : good[middle]
    return "median \(format(median)) s, worst \(format(good.last)) s, \(good.count)/\(values.count) succeeded"
}

struct Variant {
    let name: String
    let type: AVFileType
    let indexFirst: Bool
}

struct Case: Codable {
    var name: String
    var directory: String
    var plainSize: Int
    var type: String
    var duration: Double
    var segmentSeconds: Double
    /// Fewer seeks and shorter playback, for development with a small video.
    var quick: Bool
    var latency: Double?
    var megabitsPerSecond: Double?
    var chunksPerRequest: Int? = 2
    var faults = false
    /// Start as soon as there is a picture instead of waiting for a reserve of data.
    var immediate = false
}

func describe(_ requests: ArraySlice<PlayerLoader.Request>) -> String {
    let megabyte = 1_048_576.0
    let shown = requests.prefix(8).map {
        let length = $0.toEnd ? "end" : format(Double($0.length) / megabyte)
        return "@\(format(Double($0.offset) / megabyte))+\(length) got \(format(Double($0.delivered) / megabyte))"
            + " \($0.outcome)"
    }
    return "\(requests.count) requests (offset+length in MiB): " + shown.joined(separator: "; ")
}

func measure(_ probe: Probe, _ test: Case) {
    let start = CACurrentMediaTime()
    probe.open()
    let opening = probe.waitForPlayback(at: 0, since: start)
    print("  start: first frame \(format(opening.frame)) s, running \(format(opening.running)) s")
    print("  start chunks \(probe.reader.fetched), \(describe(probe.loader.log[...]))")
    let length: Double = test.quick ? 4 : 20
    let advanced = probe.play(for: length)
    let delivered = probe.loader.log.reduce(0) { $0 + $1.delivered } >> 20
    print(
        "  \(Int(length)) s of playback: advanced \(format(advanced)) s, stalls \(probe.stalls),"
            + " delivered \(delivered) MiB, chunks fetched \(probe.reader.fetched.count)")

    var random = SplitMix(state: 6)
    let positions = (0..<(test.quick ? 6 : 24)).map { _ in Double.random(in: 0...(test.duration - 8), using: &random) }
    measureSeeks("random seek", probe, count: positions.count) { index, _ in positions[index] }
    _ = probe.seek(to: 2)
    let step: Double = test.quick ? 4 : 10
    measureSeeks("skip \(Int(step)) s forward", probe, count: test.quick ? 3 : 8) { _, now in now + step }
    print(
        "  whole session: \(probe.loader.log.count) requests, \(probe.reader.fetched.count) chunks fetched,"
            + " \(Set(probe.reader.fetched).count) distinct of \(probe.reader.store.chunkCount)")
    print("  frames checked \(probe.frames), wrong \(probe.wrongFrames), stalls in total \(probe.stalls)")
}

func measureSeeks(_ name: String, _ probe: Probe, count: Int, target: (Int, Double) -> Double) {
    var timings: [Probe.Timing] = []
    var chunks: [Int] = []
    var delivered: [Double] = []
    var advanced: [Double] = []
    // An immediate start could be paid for by stalls right after it, so let it play longer.
    let pause = probe.startsImmediately ? 3 : 0.5
    for index in 0..<count {
        let position = target(index, probe.player.currentTime().seconds)
        let chunksBefore = probe.reader.fetched.count
        let logBefore = probe.loader.log
        let bytesBefore = logBefore.reduce(0) { $0 + $1.delivered }
        let timing = probe.seek(to: position)
        timings.append(timing)
        let new = probe.reader.fetched[chunksBefore...]
        let log = probe.loader.log
        chunks.append(new.count)
        delivered.append(Double(log.reduce(0) { $0 + $1.delivered } - bytesBefore) / 1_048_576)
        if index < 2 || (timing.running ?? .infinity) > 3 {
            print(
                "  \(name) to \(format(position)): \(format(timing.running)) s, chunks \(new),"
                    + " \(describe(log[logBefore.count...])); \(probe.state)")
        }
        advanced.append(probe.play(for: pause))
    }
    print("  \(name), first frame: \(summary(timings.map(\.frame)))")
    print("  \(name), running: \(summary(timings.map(\.running)))")
    print("  \(name), all: \(timings.map { format($0.running) }.joined(separator: " "))")
    print("  \(name), playback in the following \(pause) s: \(advanced.map { format($0) }.joined(separator: " "))")
    print("  \(name), chunks until running: \(chunks), MiB \(delivered.map { format($0) }.joined(separator: " "))")
}

/// Damages a chunk in the middle, removes a later one, then damages the chunk with the index.
func measureFaults(_ store: SealedStore, _ test: Case) throws {
    let rate = Double(store.plainSize) / test.duration
    let seconds = { (chunk: Int) in Double(chunk * store.chunkSize) / rate }
    let damaged = store.chunkCount / 3
    let missing = store.chunkCount * 2 / 3
    func damage(_ index: Int) throws {
        var bytes = try store.readSealed(index)
        bytes[bytes.count / 2] ^= 1
        try bytes.write(to: store.url(index))
    }
    try damage(damaged)
    try FileManager.default.removeItem(at: store.url(missing))

    for (name, index) in [("damaged", damaged), ("missing", missing)] {
        let probe = Probe(store: store, link: nil, test: test)
        probe.open()
        _ = probe.waitForPlayback(at: 0, since: CACurrentMediaTime())
        // Start well before the bad chunk, so that playback runs into it.
        _ = probe.seek(to: seconds(index) - 6)
        _ = probe.play(for: 9)
        print(
            "  play into \(name) chunk: stopped at \(format(probe.player.currentTime().seconds)) s,"
                + " chunk starts near \(format(seconds(index))) s; \(probe.state)")
        let inside = probe.seek(to: seconds(index) + 0.5, timeout: 6)
        print("  seek into \(name) chunk: running \(format(inside.running)); \(probe.state)")
        let away = probe.seek(to: seconds(index + store.chunkCount / 6))
        print("  seek away, same item: running \(format(away.running)); \(probe.state)")
        probe.open()
        _ = probe.waitForPlayback(at: 0, since: CACurrentMediaTime())
        let recovered = probe.seek(to: seconds(index + store.chunkCount / 6))
        print("  seek away, new item: running \(format(recovered.running)); \(probe.state)")
        print("  failed requests: \(Set(probe.loader.log.map(\.outcome).filter { $0.hasPrefix("failed") }))")
    }

    try damage(store.chunkCount - 1)
    let probe = Probe(store: store, link: nil, test: test)
    let start = CACurrentMediaTime()
    probe.open()
    let opening = probe.waitForPlayback(at: 0, since: start)
    print(
        "  damaged last chunk (index): running \(format(opening.running)) after"
            + " \(format(CACurrentMediaTime() - start)) s; \(probe.state)")
}

/// Repeatable random positions.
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

/// Child process: the key arrives through standard input and is never stored.
func runChild(_ json: String) throws {
    let test = try JSONDecoder().decode(Case.self, from: Data(json.utf8))
    let key = SymmetricKey(data: try FileHandle.standardInput.read(upToCount: 32)!)
    let store = SealedStore(directory: URL(fileURLWithPath: test.directory), key: key, plainSize: test.plainSize)
    let link = test.latency.map { SimulatedLink(latency: $0, bitsPerSecond: test.megabitsPerSecond! * 1_000_000) }
    print("\n\(test.name)")
    if test.faults {
        try measureFaults(store, test)
    } else {
        measure(Probe(store: store, link: link, test: test), test)
    }
    let usage = processUsage()
    print("  peak memory \(Int(usage.peakMegabytes)) MB, written to disk by the process \(usage.writtenBytes) B")
}

func spawn(_ test: Case, key: SymmetricKey) throws -> Process {
    let child = Process()
    child.executableURL = Bundle.main.executableURL
    child.arguments = ["--child", String(bytes: try JSONEncoder().encode(test), encoding: .utf8)!]
    let input = Pipe()
    child.standardInput = input
    try child.run()
    try input.fileHandleForWriting.write(contentsOf: key.withUnsafeBytes { Data($0) })
    try input.fileHandleForWriting.close()
    return child
}

/// Runs the cases one after another, so that they do not affect the times of each other. Only the quick mode for
/// development runs them at once; its numbers are not meant for the report and the lines may be mixed.
func run(_ tests: [Case], key: SymmetricKey) throws {
    var children: [Process] = []
    for test in tests {
        let child = try spawn(test, key: key)
        if !test.quick { child.waitUntilExit() }
        children.append(child)
    }
    for child in children {
        child.waitUntilExit()
        if child.terminationStatus != 0 { print("A case ended with status \(child.terminationStatus)") }
    }
}

func runAll(megabytes: Int, latency: Double, speed: Double, only: String?) async throws {
    let folder = FileManager.default.temporaryDirectory.appendingPathComponent("chunked-video-\(getpid())")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: folder) }
    print("Test data: \(folder.path) (deleted at the end)")

    let segment = folder.appendingPathComponent("segment.mp4")
    let quick = megabytes < 500
    let times = quick ? 2 : 8
    let began = Date()
    let segmentSeconds = try TestVideo.generate(at: segment, megabytes: megabytes / times)
    print("Segment of \(segmentSeconds) s generated in \(Int(Date().timeIntervalSince(began))) s")

    let variants = [
        Variant(name: "MP4, index at the end", type: .mp4, indexFirst: false),
        Variant(name: "MP4, index at the beginning", type: .mp4, indexFirst: true),
        Variant(name: "MOV, index at the end", type: .mov, indexFirst: false),
    ]
    // `only` may be shorter than the name of a variant ("MOV") or longer (one case of it).
    let selected = variants.filter { variant in
        only.map { $0.hasPrefix(variant.name) || variant.name.hasPrefix($0) } ?? true
    }
    if selected.isEmpty { print("No case name starts with the given text.") }
    for variant in selected.prefix(quick ? 1 : 3) {
        let plain = folder.appendingPathComponent("plain")
        try await TestVideo.assemble(
            segment, times: times, to: plain, type: variant.type, indexFirst: variant.indexFirst)
        let boxes = try TestVideo.layout(of: plain).joined(separator: " ")
        let sealed = folder.appendingPathComponent("sealed")
        let damaged = folder.appendingPathComponent("damaged")
        let key = SymmetricKey(size: .bits256)
        let store = try SealedStore.seal(file: plain, into: sealed, key: key)
        try FileManager.default.removeItem(at: plain)
        print("\n== \(variant.name): \(store.plainSize) B, \(store.chunkCount) chunks, \(boxes)")

        let local = Case(
            name: "\(variant.name), local disk", directory: sealed.path, plainSize: store.plainSize,
            type: variant.type.rawValue, duration: segmentSeconds * Double(times), segmentSeconds: segmentSeconds,
            quick: quick)
        var cloud = local
        cloud.name = "\(variant.name), cloud \(Int(latency)) ms, \(speed) Mbit/s"
        cloud.latency = latency / 1000
        cloud.megabitsPerSecond = speed
        var tests = [local, cloud]
        if variant.name == variants[0].name {
            var immediate = cloud
            immediate.name += ", immediate start"
            immediate.immediate = true
            tests.append(immediate)
            cloud.name += ", no request limit, nothing abandoned"
            cloud.chunksPerRequest = nil
            tests.append(cloud)
            var faults = local
            faults.name = "\(variant.name), faults, local disk"
            faults.faults = true
            faults.directory = damaged.path
            try FileManager.default.copyItem(at: sealed, to: damaged)
            tests.append(faults)
        }
        if let only { tests.removeAll { !$0.name.hasPrefix(only) } }
        try run(tests, key: key)
        try? FileManager.default.removeItem(at: damaged)
        try FileManager.default.removeItem(at: sealed)
    }
}

let arguments = CommandLine.arguments
if arguments.count == 3, arguments[1] == "--child" {
    try runChild(arguments[2])
} else {
    let numbers = arguments.dropFirst().compactMap(Double.init)
    try await runAll(
        megabytes: numbers.isEmpty ? 2048 : Int(numbers[0]), latency: numbers.count > 1 ? numbers[1] : 100,
        speed: numbers.count > 2 ? numbers[2] : 50,
        only: arguments.count > 4 ? arguments[4] : nil)
}
