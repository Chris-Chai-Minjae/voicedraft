@preconcurrency import AVFoundation
import Foundation

/// Mutations occur only on the capture queue. finishWriting's callback reads final status after all writes end.
/// Output contains screen video, with audio masters stored separately.
final class MediaVideoWriter: @unchecked Sendable {
    let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let adaptor: AVAssetWriterInputPixelBufferAdaptor
    private var lastImage: CVPixelBuffer?
    private var lastTime = CMTime.invalid

    init(url: URL, width: Int, height: Int) throws {
        self.url = url
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [AVVideoAverageBitRateKey: 6_000_000, AVVideoMaxKeyFrameIntervalKey: 60]
        ])
        input.expectsMediaDataInRealTime = true
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height
        ])
        guard writer.canAdd(input) else { throw MediaError.invalidFormat }
        writer.add(input)
    }

    func append(_ sample: CMSampleBuffer, at offset: Double) throws {
        guard sample.isValid, let image = sample.imageBuffer else { return }
        try append(image, at: CMTime(seconds: offset, preferredTimescale: 60000))
    }

    private func append(_ image: CVPixelBuffer, at time: CMTime) throws {
        if writer.status == .unknown {
            guard writer.startWriting() else { throw writer.error ?? MediaError.invalidFormat }
            writer.startSession(atSourceTime: .zero)
        }
        guard writer.status == .writing else { throw writer.error ?? MediaError.invalidFormat }
        // Backpressure drops video frames only. Audio and the common timeline continue independently.
        guard input.isReadyForMoreMediaData, !lastTime.isValid || CMTimeCompare(time, lastTime) > 0 else { return }
        guard adaptor.append(image, withPresentationTime: time) else { throw writer.error ?? MediaError.invalidFormat }
        lastImage = image; lastTime = time
    }

    func finish(duration: Double, completion: @escaping @Sendable (Result<CapturedChunk?, Error>) -> Void) {
        guard writer.status != .unknown else { writer.cancelWriting(); completion(.success(nil)); return }
        do {
            // Extend a static final screen through the last active instant.
            if let lastImage {
                try append(lastImage, at: CMTime(seconds: max(0, duration - 1.0 / 30), preferredTimescale: 60000))
            }
            guard writer.status == .writing else { throw writer.error ?? MediaError.invalidFormat }
            writer.endSession(atSourceTime: CMTime(seconds: duration, preferredTimescale: 60000))
            input.markAsFinished()
            writer.finishWriting { [self] in
                if writer.status == .completed {
                    completion(.success(CapturedChunk(url: url, source: "video", offset: 0, duration: duration, master: true)))
                } else { completion(.failure(writer.error ?? MediaError.invalidFormat)) }
            }
        } catch { input.markAsFinished(); writer.cancelWriting(); completion(.failure(error)) }
    }
}
