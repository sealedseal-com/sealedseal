import Foundation
import ShareSpikeKit
import Synchronization
import Testing

@Suite struct FilePlaceTests {
    @Test(arguments: [
        ("/private/var/mobile/Containers/Data/PluginKitPlugin/A/tmp/x/secret.heic", FilePlace.ownTemporary),
        ("/var/mobile/Containers/Data/PluginKitPlugin/A/Library/secret.heic", .ownContainer),
        ("/var/mobile/Containers/Data/PluginKitPlugin/AB/tmp/secret.heic", .otherContainer),
        ("/private/var/mobile/Containers/Shared/AppGroup/G/secret.pdf", .otherContainer),
        ("/var/mobile/Media/DCIM/100APPLE/secret.mov", .photoLibrary),
        ("/var/mobile/Media/PhotoData/Mutations/secret.mov", .photoLibrary),
        ("/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs/secret/a.pdf", .iCloudDrive),
        ("/private/var/mobile/Containers/Shared/AppGroup/H/File Provider Storage/secret.pdf", .fileProvider),
        ("/var/mobile/Containers/Data/Application/B/tmp/secret.pdf", .otherContainer),
        ("/var/tmp/secret.pdf", .other),
    ])
    func placeIsRecognizedWithoutNames(path: String, expected: FilePlace) {
        let home = URL(filePath: "/var/mobile/Containers/Data/PluginKitPlugin/A", directoryHint: .isDirectory)
        let place = FilePlace(
            of: URL(filePath: path), home: home, temporary: home.appending(path: "tmp/"))
        #expect(place == expected)
        #expect(!place.rawValue.contains("secret"))
    }
}

@Suite struct RunJournalTests {
    @Test func everyLineIsSavedAtOnce() throws {
        let saved = Mutex(Data())
        let journal = RunJournal(title: "Sharing") { data in
            saved.withLock { $0 = data }
            return true
        }
        #expect(journal.isSaved)
        journal.add("thumbnail starts")
        // As if the system ended the process now.
        let stored = try #require(RunJournal.records(from: [saved.withLock { $0 }]).first)
        #expect(stored.lines.map(\.text) == ["thumbnail starts"])
        #expect(!stored.isFinished)
        #expect(stored.secondsAfterClosing == nil)
        journal.finish()
        journal.ran(afterClosing: 1.5)
        #expect(RunJournal.records(from: [saved.withLock { $0 }]) == [journal.record])
        #expect(journal.record.isFinished)
        #expect(journal.record.secondsAfterClosing == 1.5)
    }

    @Test func recordsAreSortedAndDamagedOnesSkipped() {
        let saved = Mutex([Data("{".utf8)])
        for (title, time) in [("second", 200.0), ("first", 100.0)] {
            _ = RunJournal(title: title, now: Date(timeIntervalSince1970: time)) { data in
                saved.withLock { $0.append(data) }
                return true
            }
        }
        #expect(RunJournal.records(from: saved.withLock { $0 }).map(\.title) == ["first", "second"])
    }

    @Test func failedSavingIsReported() {
        let journal = RunJournal(title: "Sharing") { _ in false }
        journal.add("still kept in memory")
        #expect(!journal.isSaved)
        #expect(journal.record.lines.count == 1)
    }
}

@Suite struct AliveTimeTests {
    @Test func suspensionKeepsTheTimeBeforeIt() {
        var time = AliveTime(longestGap: 2, limit: 10)
        #expect(time.beat(at: 0.1) == .running)
        #expect(time.beat(at: 1.9) == .running)
        #expect(time.beat(at: 60) == .wasSuspended)
        #expect(time.seconds == 1.9)
    }

    @Test func limitEndsTheMeasurement() {
        var time = AliveTime(longestGap: 2, limit: 3)
        #expect(time.beat(at: 1.5) == .running)
        #expect(time.beat(at: 3) == .limitReached)
        #expect(time.seconds == 3)
    }
}
