@preconcurrency import AVFoundation
import Foundation

// Capture masters already share a pause-compacted timeline, starting at zero.
@MainActor enum MovieMuxer {
    static func combine(video: URL, audio: [URL], output: URL) async throws {
        try Task.checkCancellation()
        let asset = AVURLAsset(url: video), composition = AVMutableComposition()
        guard let sourceVideo = try await asset.loadTracks(withMediaType: .video).first,
              let videoTrack = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw MediaError.invalidFormat }
        let videoRange = try await sourceVideo.load(.timeRange)
        try videoTrack.insertTimeRange(videoRange, of: sourceVideo, at: videoRange.start)
        videoTrack.preferredTransform = try await sourceVideo.load(.preferredTransform)
        var parameters: [AVAudioMixInputParameters] = []
        for file in audio {
            let source = AVURLAsset(url: file)
            guard let track = try await source.loadTracks(withMediaType: .audio).first,
                  let target = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) else { throw MediaError.noAudio }
            let range = try await track.load(.timeRange)
            try target.insertTimeRange(range, of: track, at: range.start)
            let input = AVMutableAudioMixInputParameters(track: target)
            input.setVolume(audio.count > 1 ? 0.5 : 1, at: .zero); parameters.append(input)
        }
        let mix = AVMutableAudioMix(); mix.inputParameters = parameters
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else { throw MediaError.invalidFormat }
        exporter.audioMix = mix; exporter.timeRange = CMTimeRange(start: .zero, duration: composition.duration)
        let owned = MovieExport(exporter)
        do {
            if #available(macOS 15, *) {
                try await withTaskCancellationHandler { try await exporter.export(to: output, as: .mp4) } onCancel: { owned.cancel() }
            } else {
                exporter.outputURL = output; exporter.outputFileType = .mp4
                await withTaskCancellationHandler {
                    await withCheckedContinuation { continuation in exporter.exportAsynchronously { continuation.resume() } }
                } onCancel: { owned.cancel() }
                guard exporter.status == .completed else { throw exporter.error ?? MediaError.invalidFormat }
            }
            try Task.checkCancellation()
        } catch { try? FileManager.default.removeItem(at: output); throw error }
    }
}
private final class MovieExport: @unchecked Sendable {
    let session: AVAssetExportSession
    init(_ session: AVAssetExportSession) { self.session = session }
    func cancel() { session.cancelExport() }
}
