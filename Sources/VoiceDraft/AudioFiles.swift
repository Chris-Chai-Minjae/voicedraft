@preconcurrency import AVFoundation
import Foundation

enum AudioFiles {
    static func duration(_ url: URL) async throws -> Double {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let value = try await AVURLAsset(url: url).load(.duration).seconds
        guard value.isFinite, value >= 0 else { throw MediaError.invalidFormat }
        return value
    }

    static func split(_ input: URL, seconds: Double = 120) async throws -> [CapturedChunk] {
        guard seconds.isFinite, seconds > 0, seconds * MediaPCM.rate < Double(Int64.max) else { throw MediaError.invalidInterval }
        try Task.checkCancellation()
        let job = Task.detached(priority: .userInitiated) { try await read(input, seconds: seconds) }
        return try await withTaskCancellationHandler {
            try await job.value
        } onCancel: { job.cancel() }
    }

    private static func read(_ input: URL, seconds: Double) async throws -> [CapturedChunk] {
        let access = input.startAccessingSecurityScopedResource()
        defer { if access { input.stopAccessingSecurityScopedResource() } }
        guard input.isFileURL else { throw MediaError.invalidFile }
        let info = try input.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
        guard info.isRegularFile == true, let size = info.fileSize, size <= 1_073_741_824 else { throw MediaError.invalidFile }
        let asset = AVURLAsset(url: input)
        guard let track = try await asset.loadTracks(withMediaType: .audio).first else { throw MediaError.noAudio }
        let segments = try await track.load(.segments).filter { !$0.isEmpty }
        guard let first = segments.first, let last = segments.last else { throw MediaError.noAudio }
        let range = CMTimeRange(start: first.timeMapping.target.start, end: last.timeMapping.target.end)
        guard range.isValid, range.start.seconds.isFinite, range.end.seconds.isFinite,
              range.duration.seconds > 0, range.duration.seconds * MediaPCM.rate < Double(Int64.max) else { throw MediaError.noAudio }
        let reader = try AVAssetReader(asset: asset)
        // Empty leading edits are otherwise decoded as silence beginning at zero, losing the first media offset.
        reader.timeRange = range
        let output = AVAssetReaderTrackOutput(track: track, outputSettings: [
            AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: MediaPCM.rate, AVNumberOfChannelsKey: 1,
            AVLinearPCMBitDepthKey: 32, AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false, AVLinearPCMIsNonInterleaved: false
        ])
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw MediaError.invalidFormat }
        reader.add(output)
        let directory = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-Import-")
        do {
            guard reader.startReading() else { throw reader.error ?? MediaError.invalidFormat }
            defer { if reader.status == .reading { reader.cancelReading() } }
            var writer: MediaAudioWriter?
            let converter = MediaPCMConverter()
            while let sample = output.copyNextSampleBuffer() {
                try Task.checkCancellation()
                try autoreleasepool {
                    let pts = sample.presentationTimeStamp.seconds
                    guard pts.isFinite, pts >= 0 else { throw MediaError.invalidFormat }
                    if writer == nil { writer = try MediaAudioWriter(directory: directory, source: "file", seconds: seconds, origin: pts, master: false) }
                    // AVAssetReader decodes only the selected first audio track, including media-container inputs.
                    let pcm = try MediaPCM.buffer(sample)
                    let mono = try converter.convert(pcm)
                    // Resampling may round one frame past the selected track's end.
                    let remaining = max(0, (range.end.seconds - pts) * MediaPCM.rate)
                    let count = remaining >= Double(mono.frameLength) ? Int(mono.frameLength) : Int(remaining.rounded())
                    if count > 0 {
                        let bounded = count == Int(mono.frameLength) ? mono : try MediaPCM.slice(mono, start: 0, count: count)
                        try writer?.append(bounded, at: pts)
                    }
                }
            }
            try Task.checkCancellation()
            guard reader.status == .completed else { throw reader.error ?? MediaError.invalidFormat }
            _ = try writer?.finish()
            guard let parts = writer?.parts, !parts.isEmpty else { throw MediaError.noAudio }
            return parts
        } catch {
            reader.cancelReading()
            try? FileManager.default.removeItem(at: directory) // Never returned to the caller.
            throw error
        }
    }
}
