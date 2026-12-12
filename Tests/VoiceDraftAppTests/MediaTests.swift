@preconcurrency import AVFoundation
import XCTest
@testable import VoiceDraft

final class MediaTests: XCTestCase {
    func testTimelineRemovesMultiplePausesAndRejectsLatePausedBuffers() {
        var clock = MediaTimeline()
        clock.begin(at: 100)
        clock.setPaused(true, at: 110)
        clock.setPaused(false, at: 120)
        clock.setPaused(true, at: 125)
        clock.setPaused(false, at: 127)
        XCTAssertEqual(clock.offset(at: 129), 17)
        XCTAssertEqual(clock.duration(at: 129), 17)
        XCTAssertNil(clock.offset(at: 115))
        XCTAssertNil(clock.offset(at: 126))
        XCTAssertNil(clock.offset(at: 109.9, duration: 0.2))
        XCTAssertNil(clock.offset(at: 99))
    }

    func testRepeatedPauseAndStopWhilePaused() {
        var clock = MediaTimeline()
        clock.begin(at: 50)
        clock.setPaused(true, at: 55)
        clock.setPaused(true, at: 58)
        XCTAssertEqual(clock.duration(at: 90), 5)
        XCTAssertNil(clock.offset(at: 60))
        clock.setPaused(false, at: 95)
        clock.setPaused(false, at: 96)
        XCTAssertEqual(clock.offset(at: 100), 10)
    }

    func testWriterRotatesClosedWAVPartsWithoutSampleLoss() throws {
        let root = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-MediaTest-")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try MediaAudioWriter(directory: root, source: "microphone", seconds: 0.25)
        let samples = tone(frames: 10_000)
        try writer.append(samples)
        let master = try XCTUnwrap(writer.finish())
        XCTAssertEqual(writer.parts.map(\.duration), [0.25, 0.25, 0.125])
        XCTAssertEqual(writer.parts.map(\.offset), [0, 0.25, 0.5])
        var joined: [Float] = []
        for part in writer.parts { joined += try read(part.url) }
        let full = try read(master.url)
        XCTAssertEqual(joined.count, 10_000)
        XCTAssertEqual(full, joined)
        XCTAssertEqual(full[1], samples.floatChannelData![0][1], accuracy: 0.0001)
        XCTAssertTrue(master.master)
        XCTAssertFalse(writer.parts[0].master)
    }

    func testWriterAlignsSourcesWithSilenceAndTrimsOverlap() throws {
        let root = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-MediaTest-")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try MediaAudioWriter(directory: root, source: "system")
        try writer.append(tone(frames: 1600), at: 0.1)
        try writer.append(tone(frames: 1600), at: 0.15)
        let master = try XCTUnwrap(writer.finish(at: 0.3))
        let samples = try read(master.url)
        XCTAssertEqual(samples.count, 4800)
        XCTAssertTrue(samples[0..<1600].allSatisfy { $0 == 0 })
        XCTAssertNotEqual(samples[1601], 0)
        XCTAssertTrue(samples[4000..<4800].allSatisfy { $0 == 0 })
    }

    func testWriterPreservesOriginalImportOffset() throws {
        let root = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-MediaTest-")
        defer { try? FileManager.default.removeItem(at: root) }
        let writer = try MediaAudioWriter(directory: root, source: "file", seconds: 0.1, origin: 3, master: false)
        try writer.append(tone(frames: 3200), at: 3)
        XCTAssertNil(try writer.finish())
        XCTAssertEqual(writer.parts.map(\.offset), [3, 3.1])
    }

    func testImportDecodesStereo44100AndPreservesDuration() async throws {
        let root = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-MediaTest-")
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("stereo.wav")
        try stereoFile(input, seconds: 2.35)
        let parts = try await AudioFiles.split(input, seconds: 0.7)
        defer { if let first = parts.first { try? FileManager.default.removeItem(at: first.url.deletingLastPathComponent()) } }
        XCTAssertEqual(parts.count, 4)
        XCTAssertEqual(parts.map(\.offset), [0, 0.7, 1.4, 2.1])
        XCTAssertEqual(parts.reduce(0) { $0 + $1.duration }, 2.35, accuracy: 0.002)
        let measuredDuration = try await AudioFiles.duration(input)
        XCTAssertEqual(measuredDuration, 2.35, accuracy: 0.002)
        for part in parts {
            let file = try AVAudioFile(forReading: part.url)
            XCTAssertEqual(file.fileFormat.sampleRate, 16000)
            XCTAssertEqual(file.fileFormat.channelCount, 1)
            XCTAssertEqual(file.fileFormat.streamDescription.pointee.mBitsPerChannel, 16)
            XCTAssertEqual(part.source, "file")
            XCTAssertFalse(part.master)
            let samples = try read(part.url)
            XCTAssertTrue(samples.contains { abs($0) > 0.01 })
        }
    }

    func testImportRejectsBadIntervalAndMissingFile() async throws {
        for seconds in [0, -1, Double.nan, Double.infinity, Double.greatestFiniteMagnitude] {
            do { _ = try await AudioFiles.split(URL(fileURLWithPath: "/nonexistent.wav"), seconds: seconds); XCTFail("Accepted invalid interval") }
            catch MediaError.invalidInterval { }
        }
        do { _ = try await AudioFiles.split(URL(fileURLWithPath: "/nonexistent.wav")); XCTFail("Accepted missing file") }
        catch { }
    }

    func testCancelledImportDoesNotStartWork() async throws {
        let operation = Task { () throws -> [CapturedChunk] in
            withUnsafeCurrentTask { $0?.cancel() }
            return try await AudioFiles.split(URL(fileURLWithPath: "/nonexistent.wav"))
        }
        do { _ = try await operation.value; XCTFail("Cancellation ignored") }
        catch is CancellationError { }
    }

    func testScreenVideoWriterCreatesRealMP4WithoutScreenCapture() async throws {
        let root = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-MediaTest-")
        defer { try? FileManager.default.removeItem(at: root) }
        let video = try MediaVideoWriter(url: root.appendingPathComponent("synthetic.mp4"), width: 64, height: 64)
        let sample = try pixelSample()
        try video.append(sample, at: 0)
        let chunk: CapturedChunk? = try await withCheckedThrowingContinuation { continuation in
            video.finish(duration: 1) { continuation.resume(with: $0) }
        }
        let result = try XCTUnwrap(chunk)
        let asset = AVURLAsset(url: result.url)
        let tracks = try await asset.loadTracks(withMediaType: .video)
        XCTAssertEqual(tracks.count, 1)
        let duration = try await asset.load(.duration).seconds
        XCTAssertEqual(duration, 1, accuracy: 0.04)
        XCTAssertEqual(result.source, "video")
        XCTAssertTrue(result.master)
        do { _ = try await AudioFiles.split(result.url); XCTFail("Accepted video-only track") }
        catch MediaError.noAudio { }
    }

    func testDiarizationMissingFileIsRejectedBeforeModelsLoad() async throws {
        let service = DiarizationService()
        do { _ = try await service.speakers(for: URL(fileURLWithPath: "/nonexistent.wav")); XCTFail("Accepted missing file") }
        catch MediaError.invalidFile { }
    }

    @MainActor func testIdleStopAndDiscardAreSafe() async throws {
        let capture = MediaCapture()
        let chunks = try await capture.stop()
        XCTAssertTrue(chunks.isEmpty)
        try capture.discard()
        XCTAssertFalse(capture.recording)
        XCTAssertFalse(capture.paused)
        XCTAssertNil(capture.videoURL)
    }

    func testImportDecodesAACContainer() async throws {
        let root = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-MediaTest-")
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("synthetic.m4a")
        do {
            let file = try AVAudioFile(forWriting: input, settings: [
                AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 32000
            ], commonFormat: .pcmFormatFloat32, interleaved: false)
            try file.write(from: tone(frames: 32000))
        }
        let parts = try await AudioFiles.split(input, seconds: 0.75)
        defer { if let first = parts.first { try? FileManager.default.removeItem(at: first.url.deletingLastPathComponent()) } }
        XCTAssertEqual(parts.count, 3)
        XCTAssertEqual(parts.map(\.offset), [0, 0.75, 1.5])
        XCTAssertEqual(parts.reduce(0) { $0 + $1.duration }, 2, accuracy: 0.08)
        XCTAssertTrue(try read(parts[0].url).contains { abs($0) > 0.01 })
    }

    func testImportRejectsSparseFileLargerThanOneGiB() async throws {
        let root = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-MediaTest-")
        defer { try? FileManager.default.removeItem(at: root) }
        let input = root.appendingPathComponent("oversized.wav")
        XCTAssertTrue(FileManager.default.createFile(atPath: input.path, contents: Data()))
        let file = try FileHandle(forWritingTo: input)
        try file.truncate(atOffset: 1_073_741_825)
        try file.close()
        do { _ = try await AudioFiles.split(input); XCTFail("Accepted oversized input") }
        catch MediaError.invalidFile { }
    }

    func testMicrophoneSessionFinalizesSyntheticInputAndEmitsFinalPart() async throws {
        let root = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-MediaTest-")
        defer { try? FileManager.default.removeItem(at: root) }
        let session = try MediaCaptureSession(directory: root, source: .microphone, video: nil)
        let delivered = expectation(description: "final part")
        session.setHandler { chunk in
            XCTAssertEqual(chunk.source, "microphone")
            XCTAssertFalse(chunk.master)
            XCTAssertTrue(FileManager.default.fileExists(atPath: chunk.url.path))
            delivered.fulfill()
        }
        session.begin()
        session.receiveMicrophone(tone(frames: 1600), time: AVAudioTime(hostTime: mach_absolute_time()))
        let masters = try await session.finish()
        await fulfillment(of: [delivered], timeout: 1)
        XCTAssertEqual(masters.count, 1)
        XCTAssertEqual(masters[0].source, "microphone")
        XCTAssertTrue(masters[0].master)
        XCTAssertEqual(try read(masters[0].url).count, Int((masters[0].duration * 16000).rounded()))
    }

    func testCancelledPrepareDoesNotDownloadModels() async throws {
        let operation = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            try await DiarizationService().prepare()
        }
        do { try await operation.value; XCTFail("Cancellation ignored") }
        catch is CancellationError { }
    }

    func testImportUsesFirstTrackOriginalContainerOffset() async throws {
        let root = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-MediaTest-")
        defer { try? FileManager.default.removeItem(at: root) }
        let wav = root.appendingPathComponent("source.wav")
        try stereoFile(wav, seconds: 0.5)
        let asset = AVURLAsset(url: wav)
        let sourceTracks = try await asset.loadTracks(withMediaType: .audio)
        let source = try XCTUnwrap(sourceTracks.first)
        let composition = AVMutableComposition()
        let first = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try first.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 0.5, preferredTimescale: 44100)),
                                  of: source, at: CMTime(seconds: 3, preferredTimescale: 44100))
        let second = try XCTUnwrap(composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid))
        try second.insertTimeRange(CMTimeRange(start: .zero, duration: CMTime(seconds: 0.5, preferredTimescale: 44100)),
                                   of: source, at: .zero)
        let output = root.appendingPathComponent("two-tracks.mov")
        let exporter = try XCTUnwrap(AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough))
        exporter.outputURL = output; exporter.outputFileType = .mov
        await exporter.export()
        guard exporter.status == .completed else { throw exporter.error ?? MediaError.invalidFormat }
        let parts = try await AudioFiles.split(output, seconds: 0.25)
        defer { if let first = parts.first { try? FileManager.default.removeItem(at: first.url.deletingLastPathComponent()) } }
        XCTAssertEqual(parts.count, 2)
        XCTAssertEqual(parts.map(\.offset), [3, 3.25])
        XCTAssertEqual(parts.reduce(0) { $0 + $1.duration }, 0.5, accuracy: 0.002)
    }

    @MainActor func testCancelledCaptureStartDoesNotRequestHardware() async throws {
        let capture = MediaCapture()
        let operation = Task { @MainActor in
            withUnsafeCurrentTask { $0?.cancel() }
            try await capture.start(source: .microphone)
        }
        do { try await operation.value; XCTFail("Cancellation ignored") }
        catch is CancellationError { }
        XCTAssertFalse(capture.recording)
        XCTAssertNil(capture.videoURL)
        try capture.discard()
    }

    private func tone(frames: Int) -> AVAudioPCMBuffer {
        let buffer = AVAudioPCMBuffer(pcmFormat: MediaPCM.format, frameCapacity: UInt32(frames))!
        buffer.frameLength = UInt32(frames)
        for index in 0..<frames { buffer.floatChannelData![0][index] = Float(sin(Double(index) * 2 * .pi * 440 / 16000) * 0.25) }
        return buffer
    }

    private func read(_ url: URL) throws -> [Float] {
        let file = try AVAudioFile(forReading: url)
        let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: UInt32(file.length))!
        try file.read(into: buffer)
        return Array(UnsafeBufferPointer(start: buffer.floatChannelData![0], count: Int(buffer.frameLength)))
    }

    private func stereoFile(_ url: URL, seconds: Double) throws {
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: UInt32(44100 * seconds))!
        buffer.frameLength = buffer.frameCapacity
        for index in 0..<Int(buffer.frameLength) {
            buffer.floatChannelData![0][index] = Float(sin(Double(index) * 2 * .pi * 440 / 44100) * 0.4)
            buffer.floatChannelData![1][index] = Float(sin(Double(index) * 2 * .pi * 220 / 44100) * 0.2)
        }
        var settings = format.settings
        settings[AVLinearPCMIsNonInterleaved] = false
        let file = try AVAudioFile(forWriting: url, settings: settings)
        try file.write(from: buffer)
    }

    private func pixelSample() throws -> CMSampleBuffer {
        var image: CVPixelBuffer?
        XCTAssertEqual(CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA,
            [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image), kCVReturnSuccess)
        let pixel = try XCTUnwrap(image)
        CVPixelBufferLockBaseAddress(pixel, [])
        memset(CVPixelBufferGetBaseAddress(pixel), 0x70, CVPixelBufferGetDataSize(pixel))
        CVPixelBufferUnlockBaseAddress(pixel, [])
        var description: CMVideoFormatDescription?
        XCTAssertEqual(CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescriptionOut: &description), noErr)
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        XCTAssertEqual(CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel,
            formatDescription: try XCTUnwrap(description), sampleTiming: &timing, sampleBufferOut: &sample), noErr)
        return try XCTUnwrap(sample)
    }
}
