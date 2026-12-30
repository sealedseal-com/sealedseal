import Foundation
import Synchronization

@testable import SealedSealStorage

struct SimulatedCrash: Error {}

/// The real file system that fails at a chosen moment. Writes and operations are counted from 1.
final class FaultyFileSystem: FileSystem {
    enum Fault {
        /// This write and all later ones find the disk full.
        case diskFull(atWrite: Int)
        /// This operation and all later ones throw `SimulatedCrash` with no effect, so no cleanup can run, exactly as
        /// after a kill. Only a write at the moment of the crash stores half of its bytes.
        case crash(atOperation: Int)
    }

    private struct Counts {
        var operations = 0
        var writes = 0
    }

    private let base = PosixFileSystem()
    private let fault: Fault?
    private let availableCapacity: Int64?
    private let canClone: Bool
    private let counts = Mutex(Counts())
    /// Runs before each move.
    let beforeMove = Mutex<(@Sendable () -> Void)?>(nil)
    /// Runs once, after the next clone.
    let afterClone = Mutex<(@Sendable () -> Void)?>(nil)

    /// `availableCapacity` replaces the real free space.
    init(_ fault: Fault? = nil, availableCapacity: Int64? = nil, canClone: Bool = true) {
        self.canClone = canClone
        self.fault = fault
        self.availableCapacity = availableCapacity
    }

    var operationCount: Int { counts.withLock { $0.operations } }
    var writeCount: Int { counts.withLock { $0.writes } }

    func createDirectory(_ url: URL) throws {
        try countOperation()
        try base.createDirectory(url)
    }

    func write(_ data: Data, to url: URL) throws {
        let current = counts.withLock {
            $0.operations += 1
            $0.writes += 1
            return $0
        }
        switch fault {
        case .crash(let operation) where current.operations >= operation:
            if current.operations == operation {
                try base.write(data.prefix(data.count / 2), to: url)
            }
            throw SimulatedCrash()
        case .diskFull(let write) where current.writes >= write:
            throw StorageError.diskFull
        default:
            try base.write(data, to: url)
        }
    }

    func sync(_ file: URL) throws {
        try countOperation()
        try base.sync(file)
    }

    func flush(_ directory: URL) throws {
        try countOperation()
        try base.flush(directory)
    }

    func move(_ source: URL, to target: URL) throws {
        try countOperation()
        beforeMove.withLock { $0 }?()
        try base.move(source, to: target)
    }

    func clone(_ file: URL, to target: URL) throws -> Bool {
        try countOperation()
        let isCloned = try canClone && base.clone(file, to: target)
        let action = afterClone.withLock { action in
            defer { action = nil }
            return action
        }
        action?()
        return isCloned
    }

    func copy(_ file: URL, to target: URL) throws {
        try countOperation()
        try base.copy(file, to: target)
    }

    func remove(_ url: URL) throws {
        try countOperation()
        try base.remove(url)
    }

    func read(_ url: URL) throws -> Data {
        try countOperation()
        return try base.read(url)
    }

    func names(in directory: URL) throws -> [String] {
        try countOperation()
        return try base.names(in: directory)
    }

    func availableCapacity(at url: URL) throws -> Int64 {
        try countOperation()
        return try availableCapacity ?? base.availableCapacity(at: url)
    }

    private func countOperation() throws {
        let operation = counts.withLock {
            $0.operations += 1
            return $0.operations
        }
        if case .crash(let crash) = fault, operation >= crash { throw SimulatedCrash() }
    }
}
