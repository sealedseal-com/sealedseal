public struct SyncConfiguration: Sendable {
    public var parallelUploads = 6
    public var parallelDownloads = 3
    /// Where the system goes on with uploads without the app: how many chunks one operation carries and how many
    /// operations are handed over at once. Together 4 GiB.
    public var handedChunks = 16
    public var handedOperations = 64
    /// How many of them are left for files that need not wait for Wi-Fi.
    public var reservedOperations = 8
    /// Content of more bytes is large.
    public var largeFile: Int64 = 50_000_000
    /// At the start, see `SyncEngine.setLargeFilesWaitForWiFi`.
    public var largeFilesWaitForWiFi = false
    public var maxBatchRecords = 200
    public var maxBatchBytes = 1_000_000
    /// Seconds from a local change to the cycle that sends it. Later changes do not move it.
    public var changeDelay = 1.0
    /// Seconds between the questions whether the catalog has changed, while the user can see the open vault.
    public var watchInterval = 10.0
    /// Seconds to the next attempt after something failed. Doubles up to `interval`.
    public var retryDelay = 5.0
    /// Seconds between cycles when nothing happens.
    public var interval = 900.0
    /// Seconds after which a full storage is tried again without the user.
    public var fullStorageRetry = 3600.0
    /// Seconds without progress of any chunk in the same direction after which one is given up and transferred again. More
    /// than the 60 seconds after which CloudKit itself should report a dead connection, so that its reason comes first.
    public var stallLimit = 120.0
    /// Seconds without an answer after which any other request is given up and repeated.
    public var answerLimit = 300.0
    /// The same for the requests of the catalog, which are small. Doubles with each attempt, so a slow line gets through.
    public var catalogAnswerLimit = 30.0
    /// Bytes that downloads leave free on this device.
    public var freeSpaceReserve: Int64 = 100_000_000
    /// Seconds between the questions about what other devices are uploading, and how many requests of `maxBatchRecords`
    /// chunks one question may take.
    public var elsewhereInterval = 20.0
    public var elsewhereRequests = 3
    /// Seconds without a new chunk after which such an upload is shown as standing. An iPhone hands over 64 MB at once and
    /// their records may appear together, which takes three minutes at 3 Mbit/s.
    public var elsewherePatience = 180.0

    public init() {}
}
