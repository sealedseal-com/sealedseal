import AVFoundation

/// Generates made-up video: 4K HEVC noise with the frame number as a bar code, plus a quiet AAC tone.
public enum TestVideo {
    public static let framesPerSecond: Int32 = 30
    public static let bitRate = 24_000_000
    static let width = 3840
    static let height = 2160
    /// 16 black or white blocks in the top rows, lowest bit on the left.
    static let codeBits = 16
    static let codeRows = 64
    static let pixelFormat = kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange

    /// Encodes a short MP4 segment, about `megabytes` large, and returns its length in seconds.
    public static func generate(at url: URL, megabytes: Int) throws -> Double {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        writer.shouldOptimizeForNetworkUse = false
        let video = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.hevc, AVVideoWidthKey: width, AVVideoHeightKey: height,
                AVVideoCompressionPropertiesKey: [
                    AVVideoAverageBitRateKey: bitRate, AVVideoMaxKeyFrameIntervalKey: framesPerSecond,
                    AVVideoExpectedSourceFrameRateKey: framesPerSecond,
                ],
            ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: video,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: pixelFormat,
                kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ])
        let audio = AVAssetWriterInput(
            mediaType: .audio,
            outputSettings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000, AVNumberOfChannelsKey: 1,
                AVEncoderBitRateKey: 96_000,
            ])
        writer.add(video)
        writer.add(audio)
        guard writer.startWriting() else { throw writer.error! }
        writer.startSession(atSourceTime: .zero)

        let seconds = max(10, megabytes * 8_000_000 / bitRate)
        let frames = seconds * Int(framesPerSecond)
        let noise = (0..<(4 << 20)).map { _ in UInt8.random(in: 96...160) }
        var frame = 0
        var second = 0
        while frame < frames || second < seconds {
            guard writer.status == .writing else { throw writer.error! }
            var idle = true
            if second < seconds, second <= frame / Int(framesPerSecond) + 1, audio.isReadyForMoreMediaData {
                audio.append(try tone(second: second))
                second += 1
                if second == seconds { audio.markAsFinished() }
                idle = false
            }
            if frame < frames, video.isReadyForMoreMediaData, let pool = adaptor.pixelBufferPool {
                autoreleasepool {
                    var buffer: CVPixelBuffer?
                    CVPixelBufferPoolCreatePixelBuffer(nil, pool, &buffer)
                    draw(frame, noise, into: buffer!)
                    adaptor.append(
                        buffer!, withPresentationTime: CMTime(value: Int64(frame), timescale: framesPerSecond))
                }
                frame += 1
                if frame == frames { video.markAsFinished() }
                idle = false
            }
            if idle { usleep(500) }
        }
        let done = DispatchSemaphore(value: 0)
        writer.finishWriting { done.signal() }
        done.wait()
        guard writer.status == .completed else { throw writer.error! }
        return Double(seconds)
    }

    /// Repeats the segment into one long file without encoding it again. `indexFirst` puts `moov` before the data.
    public static func assemble(
        _ segment: URL, times: Int, to url: URL, type: AVFileType, indexFirst: Bool
    ) async throws {
        let source = AVURLAsset(url: segment)
        let range = CMTimeRange(start: .zero, duration: try await source.load(.duration))
        let long = AVMutableComposition()
        for _ in 0..<times { try await long.insertTimeRange(range, of: source, at: long.duration) }
        let session = AVAssetExportSession(asset: long, presetName: AVAssetExportPresetPassthrough)!
        session.shouldOptimizeForNetworkUse = indexFirst
        try await session.export(to: url, as: type)
    }

    /// Top-level boxes of an MP4 or MOV file as `type(size)`, to prove where the index is.
    public static func layout(of url: URL) throws -> [String] {
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let end = try file.seekToEnd()
        var offset: UInt64 = 0
        var boxes: [String] = []
        while offset + 8 <= end {
            try file.seek(toOffset: offset)
            let header = [UInt8](try file.read(upToCount: 16) ?? Data())
            var size = header[0..<4].reduce(UInt64(0)) { $0 << 8 | UInt64($1) }
            if size == 1, header.count == 16 { size = header[8..<16].reduce(UInt64(0)) { $0 << 8 | UInt64($1) } }
            if size == 0 { size = end - offset }
            boxes.append("\(String(bytes: header[4..<8], encoding: .ascii) ?? "?")(\(size))")
            guard size >= 8 else { break }
            offset += size
        }
        return boxes
    }

    /// Reads the frame number back from a decoded picture.
    public static func frameNumber(in buffer: CVPixelBuffer) -> Int {
        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!.assumingMemoryBound(to: UInt8.self)
        let row = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0) * codeRows / 2
        let block = width / codeBits
        return (0..<codeBits).reduce(0) { $0 | (luma[row + $1 * block + block / 2] > 128 ? 1 << $1 : 0) }
    }

    private static func draw(_ number: Int, _ noise: [UInt8], into buffer: CVPixelBuffer) {
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        let luma = CVPixelBufferGetBaseAddressOfPlane(buffer, 0)!
        let stride = CVPixelBufferGetBytesPerRowOfPlane(buffer, 0)
        noise.withUnsafeBytes { source in
            for row in 0..<height {
                let start = Int.random(in: 0..<(source.count - width))
                memcpy(luma + row * stride, source.baseAddress! + start, width)
            }
        }
        let block = width / codeBits
        for row in 0..<codeRows {
            for bit in 0..<codeBits {
                memset(luma + row * stride + bit * block, number >> bit & 1 == 1 ? 235 : 16, block)
            }
        }
        let chroma = CVPixelBufferGetBaseAddressOfPlane(buffer, 1)!
        memset(chroma, 128, CVPixelBufferGetBytesPerRowOfPlane(buffer, 1) * height / 2)
    }

    private static func tone(second: Int) throws -> CMSampleBuffer {
        let samples = (0..<48_000).map { Int16(300 * sin(Double($0) * 2 * .pi * 440 / 48_000)) }
        let description = AudioStreamBasicDescription(
            mSampleRate: 48_000, mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsSignedInteger | kAudioFormatFlagIsPacked, mBytesPerPacket: 2,
            mFramesPerPacket: 1, mBytesPerFrame: 2, mChannelsPerFrame: 1, mBitsPerChannel: 16, mReserved: 0)
        let format = try CMAudioFormatDescription(audioStreamBasicDescription: description)
        let block = try CMBlockBuffer(length: samples.count * 2, flags: .assureMemoryNow)
        try samples.withUnsafeBytes { try block.replaceDataBytes(with: $0) }
        return try CMSampleBuffer(
            dataBuffer: block, formatDescription: format, numSamples: samples.count,
            presentationTimeStamp: CMTime(value: Int64(second), timescale: 1), packetDescriptions: [])
    }
}
