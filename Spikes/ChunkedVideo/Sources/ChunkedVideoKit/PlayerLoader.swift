import AVFoundation
import UniformTypeIdentifiers

/// Serves AVPlayer with decrypted bytes from a `ChunkReader`. Nothing is written to disk.
public final class PlayerLoader: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    /// One data request of the player.
    public struct Request: Sendable {
        public let offset: Int
        public let length: Int
        public let toEnd: Bool
        public var delivered = 0
        public var outcome = "open"
    }

    private let reader: ChunkReader
    private let fileType: UTType
    private let chunksPerRequest: Int?
    private let lock = NSLock()
    private var requests: [Request] = []
    private var generation = 0
    private let delegateQueue = DispatchQueue(label: "loader.delegate")
    private let workQueue = DispatchQueue(label: "loader.work", attributes: .concurrent)

    /// `chunksPerRequest` ends every request after that many chunks, so that the player has to ask again and cannot
    /// wait for an endless request to reach a new position. Nil answers every request completely.
    public init(reader: ChunkReader, fileType: UTType, chunksPerRequest: Int?) {
        self.chunksPerRequest = chunksPerRequest
        self.reader = reader
        self.fileType = fileType
    }

    public var log: [Request] { lock.withLock { requests } }

    /// Ends all requests that are still open. The app calls it right after a seek: otherwise chunks for the old position
    /// keep using the connection, because the player cancels its requests late or not at all.
    public func abandonOpenRequests() { lock.withLock { generation += 1 } }

    /// The custom scheme makes AVFoundation ask the delegate instead of loading the URL itself.
    public func makeAsset() -> AVURLAsset {
        let suffix = fileType.preferredFilenameExtension ?? "mp4"
        let asset = AVURLAsset(url: URL(string: "sealed-spike://vault/video.\(suffix)")!)
        asset.resourceLoader.setDelegate(self, queue: delegateQueue)
        return asset
    }

    public func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let info = loadingRequest.contentInformationRequest {
            info.contentType = fileType.identifier
            info.contentLength = Int64(reader.store.plainSize)
            info.isByteRangeAccessSupported = true
        }
        guard let data = loadingRequest.dataRequest else {
            loadingRequest.finishLoading()
            return true
        }
        let offset = Int(data.requestedOffset)
        let toEnd = data.requestsAllDataToEndOfResource
        let length = toEnd ? reader.store.plainSize - offset : data.requestedLength
        let (slot, started) = lock.withLock {
            requests.append(Request(offset: offset, length: length, toEnd: toEnd))
            return (requests.count - 1, generation)
        }
        var end = offset + length
        if let chunksPerRequest {
            let size = reader.store.chunkSize
            end = min(end, (offset / size + chunksPerRequest) * size)
        }
        workQueue.async { [self] in serve(loadingRequest, data, offset..<end, slot, started) }
        return true
    }

    private func serve(
        _ request: AVAssetResourceLoadingRequest, _ data: AVAssetResourceLoadingDataRequest,
        _ range: Range<Int>, _ slot: Int, _ started: Int
    ) {
        // Ask the request itself. A set of cancelled object identifiers filled from `didCancel` is wrong: a late call
        // leaves the address of a finished request behind and a new request at that address is then never answered.
        let isCancelled = { [self] in request.isCancelled || lock.withLock { generation != started } }
        var outcome = "finished"
        do {
            try reader.read(range, isCancelled: isCancelled) { piece in
                data.respond(with: piece)
                lock.withLock { requests[slot].delivered += piece.count }
            }
            request.finishLoading()
        } catch ChunkError.cancelled {
            outcome = request.isCancelled ? "cancelled" : "abandoned"
            if !request.isCancelled { request.finishLoading() }
        } catch {
            outcome = "failed: \(error)"
            request.finishLoading(with: NSError(domain: NSURLErrorDomain, code: NSURLErrorCannotDecodeContentData))
        }
        lock.withLock { requests[slot].outcome = outcome }
    }
}
