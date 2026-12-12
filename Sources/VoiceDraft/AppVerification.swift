import AppKit
@preconcurrency import AVFoundation
import PDFKit
import VoiceDraftCore

@MainActor enum AppVerification {
    static func run(app: AppModel) async throws -> [String: String] {
        guard app.isFixture else { throw WorkspaceError.invalidArchive }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Verification-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        var document = FixtureData.workspace.documents[1]
        document.original = String(repeating: "한국어 문서 내보내기 검증입니다. 날짜와 숫자 300만 원을 보존합니다.\n", count: 300)
        document.segments = []
        let pdf = directory.appendingPathComponent("회의.pdf"), word = directory.appendingPathComponent("회의.docx")
        try DocumentExport.write(document, format: .pdf, to: pdf)
        try DocumentExport.write(document, format: .word, to: word)
        guard let file = PDFDocument(url: pdf), file.pageCount > 1,
              file.string?.contains("한국어 문서") == true else { throw ExportError.failed }
        let process = Process(); let output = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip"); process.arguments = ["-p", word.path, "word/document.xml"]
        process.standardOutput = output; process.standardError = FileHandle.nullDevice
        try process.run(); let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit()
        guard process.terminationStatus == 0, String(decoding: data, as: UTF8.self).contains("한국어 문서") else { throw ExportError.failed }
        guard LANShare.defaultEnabled == false else { throw ExportError.failed }
        do {
            _ = try LANShare(text: "기본 비활성 확인", loopbackOnly: true)
            throw ExportError.failed
        } catch LANShareError.disabledByDefault {
            // Expected fail-closed behavior when disabled by default.
        }
        let tlsIdentity = try EphemeralLANShareTLSIdentity.create(
            commonName: "localhost",
            additionalIPv4Addresses: ["127.0.0.1"]
        )
        let server = try LANShare(
            text: "합성 회의 공유 검증 <script>",
            loopbackOnly: true,
            enabled: true,
            requirePIN: true,
            tlsMode: .ephemeralIdentity(tlsIdentity.tlsOptions)
        )
        defer { server.stop() }
        let address = try await server.start()
        guard address.scheme == "https", let pin = server.oneTimePIN else { throw ExportError.failed }
        var components = URLComponents(url: address, resolvingAgainstBaseURL: false)!
        components.host = "127.0.0.1"
        let config = URLSessionConfiguration.ephemeral; config.timeoutIntervalForRequest = 5
        let session = URLSession(
            configuration: config,
            delegate: tlsIdentity.makePinnedURLSessionDelegate(),
            delegateQueue: nil
        )
        defer { session.invalidateAndCancel() }
        let (_, unauthenticatedResponse) = try await session.data(from: components.url!)
        guard (unauthenticatedResponse as? HTTPURLResponse)?.statusCode == 401 else { throw ExportError.failed }
        var authedRequest = URLRequest(url: components.url!)
        authedRequest.setValue(pin, forHTTPHeaderField: "X-VoiceDraft-PIN")
        let (body, response) = try await session.data(for: authedRequest)
        guard (response as? HTTPURLResponse)?.statusCode == 200,
              String(decoding: body, as: UTF8.self).contains("&lt;script&gt;") else { throw ExportError.failed }
        let (_, replayResponse) = try await session.data(for: authedRequest)
        guard (replayResponse as? HTTPURLResponse)?.statusCode == 410 else { throw ExportError.failed }
        components.path = "/wrong"
        let (_, missing) = try await session.data(from: components.url!)
        guard (missing as? HTTPURLResponse)?.statusCode == 404 else { throw ExportError.failed }
        try await verifyMovie(in: directory)
        return ["import recovery": "all four pending parts persisted before first transcription, remaining assets survived simulated interruption", "video": "synthetic MP4 + two PCM masters muxed; video/audio tracks verified", "PDF": "\(file.pageCount) pages; Korean text extraction passed", "DOCX": "actual ZIP OOXML content passed", "LAN": "real loopback HTTPS TLS + one-time PIN (401/200/410) + escaped text + 404 passed"]
    }
    private static func verifyMovie(in directory: URL) async throws {
        let videoURL = directory.appendingPathComponent("silent.mp4")
        let video = try MediaVideoWriter(url: videoURL, width: 64, height: 64)
        var image: CVPixelBuffer?
        guard CVPixelBufferCreate(kCFAllocatorDefault, 64, 64, kCVPixelFormatType_32BGRA,
                                  [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &image) == kCVReturnSuccess,
              let pixel = image else { throw MediaError.invalidFormat }
        CVPixelBufferLockBaseAddress(pixel, [])
        memset(CVPixelBufferGetBaseAddress(pixel), 0x70, CVPixelBufferGetDataSize(pixel))
        CVPixelBufferUnlockBaseAddress(pixel, [])
        var description: CMVideoFormatDescription?
        guard CMVideoFormatDescriptionCreateForImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescriptionOut: &description) == noErr,
              let description else { throw MediaError.invalidFormat }
        var timing = CMSampleTimingInfo(duration: CMTime(value: 1, timescale: 30), presentationTimeStamp: .zero, decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescription: description, sampleTiming: &timing, sampleBufferOut: &sample) == noErr, let sample else { throw MediaError.invalidFormat }
        try video.append(sample, at: 0)
        let _: CapturedChunk? = try await withCheckedThrowingContinuation { continuation in video.finish(duration: 1) { continuation.resume(with: $0) } }
        var audio: [URL] = []
        for source in ["microphone", "system"] {
            let writer = try MediaAudioWriter(directory: directory, source: source)
            guard let buffer = AVAudioPCMBuffer(pcmFormat: MediaPCM.format, frameCapacity: 16000) else { throw MediaError.invalidFormat }
            buffer.frameLength = 16000
            for index in 0..<16000 { buffer.floatChannelData![0][index] = Float(sin(Double(index) * 2 * .pi * 440 / 16000) * 0.2) }
            try writer.append(buffer)
            guard let master = try writer.finish() else { throw MediaError.noAudio }; audio.append(master.url)
        }
        let output = directory.appendingPathComponent("mixed.mp4")
        try await MovieMuxer.combine(video: videoURL, audio: audio, output: output)
        let movie = AVURLAsset(url: output)
        let videoTracks = try await movie.loadTracks(withMediaType: .video), audioTracks = try await movie.loadTracks(withMediaType: .audio)
        guard videoTracks.count == 1, !audioTracks.isEmpty, abs(try await movie.load(.duration).seconds - 1) < 0.1 else { throw MediaError.invalidFormat }
        let imported = WorkspaceStore(directory: directory.appendingPathComponent("imported"))
        let staged = try await StudioModel.stageImport(output, store: imported, seconds: 0.25)
        let parts = staged.audio.filter { !$0.master }
        guard parts.count >= 4, parts.allSatisfy({ !$0.transcribed }) else { throw MediaError.invalidFormat }
        try imported.editDocument(staged.id) { doc in
            doc.audio[1].transcribed = true
            doc.original = "첫 구간만 처리된 합성 전사"
        }
        guard imported.state.documents[0].audio.filter({ !$0.master && !$0.transcribed }).count == parts.count - 1,
              try parts.allSatisfy({ FileManager.default.fileExists(atPath: try imported.assetURL($0.asset).path) }) else { throw MediaError.invalidFormat }
    }
}
