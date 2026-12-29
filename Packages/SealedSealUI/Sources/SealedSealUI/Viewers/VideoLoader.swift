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
    private let onFailure: @Sendable (any Error) -> Void
    private let queue = DispatchQueue(label: "com.sealedseal.video-loader")
    private let lock = NSLock()
    private var isClosed = false

    /// `onFailure` is called, on any thread, before the player learns that a read failed.
    init(reader: any ContentReader, onFailure: @escaping @Sendable (any Error) -> Void) {
        self.reader = reader
        self.onFailure = onFailure
    }

    private var type: UTType {
        (reader.entry.name as NSString).pathExtension.lowercased() == "mov" ? .quickTimeMovie : .mpeg4Movie
    }

    /// The caller keeps the loader, because the asset does not. The address contains no name.
    func makeAsset() -> AVURLAsset {
        guard let url = URL(string: "sealedseal-content://video") else { preconditionFailure("A constant address") }
        let asset = AVURLAsset(url: url)
        asset.resourceLoader.setDelegate(self, queue: queue)
        return asset
    }

    /// Ends all requests; nothing is decrypted afterwards.
    func close() {
        lock.withLock { isClosed = true }
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        if let information = loadingRequest.contentInformationRequest {
            information.contentType = type.identifier
            information.contentLength = reader.length
            information.isByteRangeAccessSupported = true
        }
        guard loadingRequest.dataRequest != nil else {
            loadingRequest.finishLoading()
            return true
        }
        nonisolated(unsafe) let request = loadingRequest
        Task { await self.serve(request) }
        return true
    }

    private func serve(_ request: sending AVAssetResourceLoadingRequest) async {
        guard let data = request.dataRequest else { return }
        let chunkSize = Int64(reader.entry.layout?.chunkSize ?? 1)
        var offset = data.requestedOffset
        let limit = (offset / chunkSize + Self.chunksPerRequest) * chunkSize
        let requestedEnd =
            data.requestsAllDataToEndOfResource ? reader.length : offset + Int64(data.requestedLength)
        let end = min(requestedEnd, limit, reader.length)
        do {
            // The request itself knows that it was cancelled; the delegate method may be called too late.
            while offset < end, !request.isCancelled {
                guard !lock.withLock({ isClosed }) else { throw CancellationError() }
                // Whole chunks, so that none is decrypted twice for one request.
                let next = min((offset / chunkSize + 1) * chunkSize, end)
                data.respond(with: try await reader.read(offset..<next))
                offset = next
            }
            if !request.isCancelled { request.finishLoading() }
        } catch {
            if !(error is CancellationError) { onFailure(error) }
            // The original error stays here; the system logs errors of the player.
            request.finishLoading(with: URLError(.cannotDecodeContentData))
        }
    }
}
