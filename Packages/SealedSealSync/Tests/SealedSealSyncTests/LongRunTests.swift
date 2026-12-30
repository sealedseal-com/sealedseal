import Foundation
import SealedSealCore
import SealedSealFakeCloud
import SealedSealStorage
import SealedSealSync
import Synchronization
import Testing

/// SplitMix64, so that a failure can be repeated with the same seed.
struct SeededGenerator: RandomNumberGenerator {
    var state: UInt64

    mutating func next() -> UInt64 {
        state &+= 0x9E37_79B9_7F4A_7C15
        var value = state
        value = (value ^ (value >> 30)) &* 0xBF58_476D_1CE4_E5B9
        value = (value ^ (value >> 27)) &* 0x94D0_49BB_1331_11EB
        return value ^ (value >> 31)
    }
}

extension Device {
    /// How many chunks of the file are on the disk, whatever the database says.
    func localChunks(of id: FileID, _ vaults: TestVaults) -> Int {
        let folder = vaults.directory.appending(path: "\(name)/chunks/\(id.hex)")
        return (try? FileManager.default.contentsOfDirectory(atPath: folder.path).count) ?? 0
    }

    /// As a viewer does it: what is not here is loaded first.
    func content(of id: FileID, chunks: Int) async throws -> Data {
        let reader = try await vault.openContent(id)
        try await engine.requestChunks(Array(0..<chunks), of: id, priority: .opened)
        return try reader.read(0..<Int64(chunks * TestVaults.chunkSize))
    }

    /// Everything in the vault, one line for each item.
    func tree(in folder: FileID? = nil, indent: String = "") async throws -> [String] {
        var lines = folder == nil ? try await vault.trash().map { "trash \($0.id.hex) \($0.name)" }.sorted() : []
        for item in try await vault.children(of: folder).sorted(by: { $0.id.hex < $1.id.hex }) {
            lines.append("\(indent)\(item.id.hex) \(item.name)")
            if item.kind == .folder { lines += try await tree(in: item.id, indent: indent + "  ") }
        }
        return lines
    }
}

/// Two devices for months and for thousands of steps. Here and not in the tests of the whole service, because they need
/// a clock of their own and small chunks. The random work takes over a minute, because the storage waits for the drive.
@Suite(.timeLimit(.minutes(10))) struct LongRunTests {
    private let vaults: TestVaults
    private let cloud = FakeCloud()

    init() throws { vaults = try TestVaults() }

    // MARK: Months offline

    /// The cases of the plan in which a device could bring a deleted file back: it had changed or pinned the file, it does
    /// not know that its import was stored, it was still uploading it; with a valid and with an expired token.
    @Test(arguments: [false, true]) func deletedFileNeverReturnsAfterMonths(tokenExpires: Bool) async throws {
        let clock = TestClock()
        let mac = try await Device("Mac", vaults, cloud, clock: clock, vaultClock: clock)
        let kept = try await mac.importFile("kept.txt", chunks: 2, vaults)
        let renamed = try await mac.importFile("renamed.txt", chunks: 2, vaults)
        let deleted = try await mac.importFile("deleted.jpg", chunks: 2, vaults)
        let pinned = try await mac.importFile("pinned.jpg", chunks: 2, vaults)
        let trashed = try await mac.importFile("trashed.jpg", chunks: 2, vaults)
        await mac.sync()

        // iCloud has the entry and a part of the content, but the phone does not learn it.
        var phone = try await Device("Phone", vaults, cloud, failsOnce: true, clock: clock, vaultClock: clock)
        await phone.sync()
        try await phone.vault.setMode(.alwaysOffline, of: pinned.id)
        await phone.sync()
        let lost = try await phone.importFile("lost.jpg", chunks: 9, vaults)
        await cloud.setAfterCall { [link = phone.cloud] call in
            if call.operation == .saveChunk { link.setOffline(true) }
        }
        await phone.sync()
        await cloud.setAfterCall(nil)
        #expect(await cloud.records(in: .chunks).keys.contains { $0.hasPrefix(lost.id.hex) })
        #expect(phone.localChunks(of: pinned.id, vaults) == 2)

        clock.advance(by: 86_400)
        _ = try await phone.vault.rename(renamed.id, to: "older name")
        _ = try await phone.vault.rename(deleted.id, to: "changed offline")
        let folder = try await phone.vault.createFolder(named: "Folder of the phone", in: nil)
        _ = try await phone.vault.move(trashed.id, into: folder.id)
        let own = try await phone.importFile("own.txt", chunks: 3, vaults)
        await phone.close()

        clock.advance(by: 86_400)
        await mac.sync()
        _ = try await mac.vault.rename(renamed.id, to: "newer name")
        for id in [deleted.id, pinned.id, lost.id] {
            try await mac.vault.moveToTrash(id)
            try await mac.vault.deletePermanently(id)
        }
        try await mac.vault.moveToTrash(trashed.id)
        await mac.sync()
        clock.advance(by: 198 * 86_400)
        await mac.sync()
        #expect(try await mac.vault.trash().isEmpty)
        if tokenExpires { await cloud.expireTokens() }

        phone = try await Device("Phone", vaults, cloud, clock: clock, vaultClock: clock)
        for device in [phone, mac, phone] { await device.sync() }
        let live = [kept, renamed, own]
        for device in [mac, phone] {
            #expect(
                try await device.vault.children(of: nil).map(\.name).sorted()
                    == ["Folder of the phone", "kept.txt", "newer name", "own.txt"])
            #expect(try await device.vault.children(of: folder.id).isEmpty)
            #expect(try await device.vault.trash().isEmpty)
            for id in [deleted.id, pinned.id, lost.id, trashed.id] {
                #expect(device.localChunks(of: id, vaults) == 0)
            }
        }
        #expect(
            await cloud.records(in: .chunks).keys.allSatisfy { name in live.contains { name.hasPrefix($0.id.hex) } })
        #expect(await cloud.records(in: .chunks).count == 7)
        #expect(await cloud.records(in: .thumbnails).isEmpty)
        #expect(try await mac.content(of: own.id, chunks: 3) == TestVaults.content(chunks: 3))
    }

    // MARK: Random work

    /// After each of 1,000 steps in both variants every file that nobody deleted is whole on a device or in iCloud. With `switchesAccount`
    /// the devices also move between accounts, at any moment of a cycle.
    @Test(arguments: [false, true]) func releasedFileIsAlwaysInCloud(switchesAccount: Bool) async throws {
        var life = try await RandomLife(vaults, cloud, seed: 14, switchesAccount: switchesAccount)
        for step in 1...1000 {
            let action = try await life.step()
            let missing = await life.missingFiles()
            try #require(missing.isEmpty, "Step \(step), \(action): \(missing)")
        }
        try await life.calmDown()
        #expect(await life.missingFiles().isEmpty)
        #expect(life.releases > 20 && life.files.count > 50)
        let trees = [try await life.devices[0].tree(), try await life.devices[1].tree()]
        #expect(trees[0] == trees[1])
        for (id, chunks) in life.files.filter({ !life.deleted.contains($0.key) }).prefix(30) {
            for device in life.devices {
                #expect(try await device.content(of: id, chunks: chunks) == TestVaults.content(chunks: chunks))
            }
        }
    }
}

/// Two devices on which things happen at random. The order of the work next to them is not fixed by the seed.
private struct RandomLife {
    let vaults: TestVaults
    let cloud: FakeCloud
    var random: SeededGenerator
    let switchesAccount: Bool
    var devices: [Device] = []
    /// All imported files with their numbers of chunks, and those the user deleted for good.
    private(set) var files: [FileID: Int] = [:]
    private(set) var deleted: Set<FileID> = []
    private(set) var releases = 0
    private var order: [FileID] = []
    private var folders: [FileID] = []

    init(_ vaults: TestVaults, _ cloud: FakeCloud, seed: UInt64, switchesAccount: Bool) async throws {
        (self.vaults, self.cloud, self.switchesAccount) = (vaults, cloud, switchesAccount)
        random = SeededGenerator(state: seed)
        // The other account has zones of the same names.
        try await cloud.device(account: "other").createZones(Set(CloudZone.allCases))
        for name in ["Mac", "Phone"] { devices.append(try await open(name)) }
    }

    /// Without a connection the work ends instead of waiting.
    private func open(_ name: String) async throws -> Device {
        let link = Link()
        let device = try await Device(
            name, vaults, cloud,
            retry: RetryPolicy(sleep: { _ in
                if link.device.withLock({ $0?.isOffline ?? false }) { throw CloudError.offline }
                await Task.yield()
            }))
        link.device.withLock { $0 = device.cloud }
        // Room for a few files, so that the limit releases them too.
        try await device.vault.setConfiguration(
            StorageConfiguration(cacheLimitBytes: 12_000, keepEverythingLocal: false))
        return device
    }

    /// Local copies first: a copy is released only after iCloud has the file.
    func missingFiles() async -> [String] {
        let candidates = files.filter { file in
            !deleted.contains(file.key)
                && !devices.contains { $0.localChunks(of: file.key, vaults) == file.value }
        }
        if candidates.isEmpty { return [] }
        let stored = await cloud.names(in: .chunks)
        return candidates.filter { file in
            !(0..<file.value).allSatisfy { stored.contains("\(file.key.hex)-\($0)") }
        }.map(\.key.hex)
    }

    /// Returns what was done. What the app refuses is a result too.
    mutating func step() async throws -> String {
        let number = Int.random(in: 0..<devices.count, using: &random)
        let device = devices[number]
        let kind = Int.random(in: 0..<100, using: &random)
        do {
            switch kind {
            case 0..<40: return "\(device.name) \(try await changeFile(kind, on: device))"
            case 40..<65: await device.sync()
            // Goes on during the next steps.
            case 65..<75: await device.engine.startCycle()
            case 75..<83: await prepareFailure()
            case 83..<87: device.cloud.setOffline(!device.cloud.isOffline)
            case 87..<90: await cloud.setQuota(Bool.random(using: &random) ? nil : cloud.usedBytes() + 3000)
            case 90..<92: await cloud.expireTokens()
            case 92..<95:
                await device.close()
                devices[number] = try await open(device.name)
            default: if switchesAccount { await switchAccount(of: device) }
            }
        } catch is StorageError {
        } catch is CloudError {
        }
        return "\(device.name) \(kind)"
    }

    private mutating func changeFile(_ kind: Int, on device: Device) async throws -> String {
        guard kind >= 10, let file = order.randomElement(using: &random), let chunks = files[file] else {
            let count = Int.random(in: 1...6, using: &random)
            let source = try vaults.makeSource("a", chunks: count)
            defer { try? FileManager.default.removeItem(at: source) }
            let entry = try await device.vault.importFile(
                at: source, named: "\(files.count).\(count > 3 ? "jpg" : "txt")",
                into: folders.randomElement(using: &random))
            files[entry.id] = count
            order.append(entry.id)
            return "import"
        }
        let name = "\(Int.random(in: 0..<1000, using: &random)).txt"
        switch kind {
        case 10..<18:
            _ = try await device.vault.release(file)
            releases += 1
            return "release \(file.hex)"
        case 18..<22: _ = try await device.content(of: file, chunks: chunks)
        case 22..<24:
            let mode = try #require(
                [StorageMode.automatic, .alwaysOffline, .alwaysOnline].randomElement(using: &random))
            try await device.vault.setMode(mode, of: file)
        case 24..<27: _ = try await device.vault.rename(file, to: name)
        case 27..<30: _ = try await device.vault.move(file, into: folders.randomElement(using: &random))
        case 30..<31: folders.append(try await device.vault.createFolder(named: name, in: folders.last).id)
        case 31..<34: try await device.vault.moveToTrash(file)
        case 34..<37: _ = try await device.vault.restore(file)
        default:
            try await device.vault.moveToTrash(file)
            try await device.vault.deletePermanently(file)
            deleted.insert(file)
            return "delete \(file.hex)"
        }
        return "\(kind) \(file.hex)"
    }

    private mutating func prepareFailure() async {
        let failures: [FakeCloud.Failure] = [
            .before(.offline), .afterStoring(.offline), .before(.throttled(after: 0)), .afterStoring(.other(code: 1)),
            .before(.storageFull),
        ]
        let call = await cloud.calls.count + Int.random(in: 1...12, using: &random)
        await cloud.fail(failures.randomElement(using: &random) ?? .before(.offline), at: call)
    }

    /// Back, or away after one of the next calls.
    private mutating func switchAccount(of device: Device) async {
        if device.cloud.account != FakeCloud.defaultAccount {
            device.cloud.signIn(to: FakeCloud.defaultAccount)
        } else {
            let last = await cloud.calls.count + Int.random(in: 1...15, using: &random)
            await cloud.setAfterCall { [link = device.cloud] call in if call.number == last { link.signIn(to: "other") }
            }
        }
        await device.sync()
    }

    /// Everything works again and both devices finish.
    func calmDown() async throws {
        await cloud.setAfterCall(nil)
        await cloud.setQuota(nil)
        for device in devices {
            device.cloud.setOffline(false)
            device.cloud.signIn(to: FakeCloud.defaultAccount)
        }
        for _ in 0..<4 { for device in devices { await device.sync() } }
    }
}

/// The connection, which exists only after the engine that asks for it.
private final class Link: Sendable {
    let device = Mutex<FakeDevice?>(nil)
}
