import AVFoundation
import SealedSealCore
import UniformTypeIdentifiers

/// Gives AVFoundation the content of a video, decrypted on demand. Nothing is written to disk.
///
/// Unchecked: the state is behind a lock and every request is used only by the task that serves it.
final class VideoLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// The player often asks for everything to the end of the file and keeps in memory what it gets. A request ends
    /// after this many chunks, and the player asks again when it needs more. Found by the spike of issue #6.
    private static let chunksPerRequest: Int64 = 2

    private let reader: any ContentReader
    private let onDamage: @Sendable (Int) -> Void
    private let onFailure: @Sendable (any Error) -> Void
    private let queue = DispatchQueue(label: "com.sealedseal.video-loader")
    private let lock = NSLock()
    private var isClosed = false
    /// Instead of a damaged first chunk; made only when it is needed.
    private var newBeginning: Task<Data?, Never>?
    private struct Serving {
        /// Kept, so that no new request can have its address, which is the key.
        let request: AVAssetResourceLoadingRequest
        let task: Task<Void, Never>
        var hasGivenData = false
        /// See `endRequests()`.
        var endsAfterChunk = false
    }
    /// Requests being served, also those the player has already given up.
    private var running: [ObjectIdentifier: Serving] = [:]

    /// Both closures are called on any thread, before the player learns that a read failed. `onDamage` gets the
    /// index of a damaged chunk, also repeatedly; the rest of the video can still be read.
    init(
        reader: any ContentReader, onDamage: @escaping @Sendable (Int) -> Void,
        onFailure: @escaping @Sendable (any Error) -> Void
    ) {
        self.reader = reader
        self.onDamage = onDamage
        self.onFailure = onFailure
    }

    private var isQuickTime: Bool { (reader.entry.name as NSString).pathExtension.lowercased() == "mov" }

    /// The caller keeps the loader, because the asset does not. The address contains no name.
    func makeAsset() -> AVURLAsset {
        guard let url = URL(string: "sealedseal-content://video") else { preconditionFailure("A constant address") }
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    /// Ends all requests; nothing is decrypted afterwards.
    func close() {
        let tasks = lock.withLock {
            isClosed = true
            return running.values.map(\.task)
        }
        for task in tasks { task.cancel() }
    }

    /// Ends the requests of this moment with what they already gave. To be called right after a seek, because the player
    /// cancels them late or not at all, and chunks for the old position would hold up the new one. The player asks again
    /// for what it still needs.
    ///
    /// One that gave nothing yet may already be for the new position. The player would take its empty end for the end of
    /// the seek, without the picture. So it goes on until its first chunk, unless the player cancels it.
    func endRequests() {
        let tasks = lock.withLock {
            for id in running.keys where running[id]?.hasGivenData == false { running[id]?.endsAfterChunk = true }
            return running.values.filter(\.hasGivenData).map(\.task)
        }
        for task in tasks { task.cancel() }
    }

    var isReading: Bool { lock.withLock { !running.isEmpty } }

    /// Returns when the requests of this moment are served.
    func finishReading() async {
        for task in lock.withLock({ running.values.map(\.task) }) { await task.value }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let information = loadingRequest.contentInformationRequest {
            information.contentType = (isQuickTime ? UTType.quickTimeMovie : .mpeg4Movie).identifier
            information.contentLength = reader.length
            information.isByteRangeAccessSupported = true
        }
        guard loadingRequest.dataRequest != nil else {
            loadingRequest.finishLoading()
            return true
        }
        let id = ObjectIdentifier(loadingRequest)
        lock.withLock {
            running[id] = Serving(
                request: loadingRequest,
                task: Task {
                    await self.serve(loadingRequest)
                    self.lock.withLock { self.running[id] = nil }
                })
        }
        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader, didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        lock.withLock { running[ObjectIdentifier(loadingRequest)]?.task }?.cancel()
    }

    /// Returns whether the request may go on with its next chunk.
    private func hasGivenData(_ request: AVAssetResourceLoadingRequest) -> Bool {
        lock.withLock {
            let id = ObjectIdentifier(request)
            running[id]?.hasGivenData = true
            return running[id]?.endsAfterChunk == false
        }
    }

    private func serve(_ request: AVAssetResourceLoadingRequest) async {
        guard let data = request.dataRequest else { return }
        let chunkSize = Int64(reader.entry.layout?.chunkSize ?? 1)
        var offset = data.requestedOffset
        let limit = (offset / chunkSize + Self.chunksPerRequest) * chunkSize
        let requestedEnd =
            data.requestsAllDataToEndOfResource ? reader.length : offset + Int64(data.requestedLength)
        let end = min(requestedEnd, limit, reader.length)
        do {
            // The request itself knows that it was cancelled; the delegate method may be called too late.
            while offset < end, !request.isCancelled, !Task.isCancelled {
                guard !lock.withLock({ isClosed }) else { throw CancellationError() }
                // Whole chunks, so that none is decrypted twice for one request.
                let next = min((offset / chunkSize + 1) * chunkSize, end)
                data.respond(with: try await reader.read(offset..<next))
                offset = next
                guard hasGivenData(request) else { break }
            }
            if !request.isCancelled { request.finishLoading() }
        } catch VaultError.contentDamaged {
            onDamage(Int(offset / chunkSize))
            let beginning = offset < chunkSize ? await makeNewBeginning() : nil
            guard !request.isCancelled else { return }
            guard let beginning, offset < beginning.count, !lock.withLock({ isClosed }) else {
                return request.finishLoading(with: URLError(.cannotDecodeContentData))
            }
            data.respond(with: beginning[Int(offset)..<min(beginning.count, Int(end))])
            request.finishLoading()
        } catch is CancellationError where !lock.withLock({ isClosed }) {
            if !request.isCancelled { request.finishLoading() }
        } catch {
            if !(error is CancellationError) { onFailure(error) }
            // The original error stays here; the system logs errors of the player.
            request.finishLoading(with: URLError(.cannotDecodeContentData))
        }
    }

    private func makeNewBeginning() async -> Data? {
        let making = lock.withLock {
            let making =
                newBeginning
                ?? Task { [reader, isQuickTime] in
                    await VideoDamage.newBeginning(for: reader, isQuickTime: isQuickTime)
                }
            newBeginning = making
            return making
        }
        return await making.value
    }
}
