@preconcurrency import AVFoundation
import Foundation

enum MediaTemporaryDirectory {
    static func create(prefix: String) throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(prefix + UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        return url
    }
}

enum MediaPCM {
    static let rate = 16000.0
    static var format: AVAudioFormat { AVAudioFormat(standardFormatWithSampleRate: rate, channels: 1)! }
    static var settings: [String: Any] {
        [AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: rate, AVNumberOfChannelsKey: 1,
         AVLinearPCMBitDepthKey: 16, AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false]
    }

    static func buffer(_ sample: CMSampleBuffer) throws -> AVAudioPCMBuffer {
        guard let description = sample.formatDescription,
              sample.numSamples > 0, sample.numSamples <= Int(Int32.max) else { throw MediaError.invalidFormat }
        let format = AVAudioFormat(cmAudioFormatDescription: description)
        guard
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(sample.numSamples)) else {
            throw MediaError.invalidFormat
        }
        buffer.frameLength = buffer.frameCapacity
        let status = CMSampleBufferCopyPCMDataIntoAudioBufferList(sample, at: 0, frameCount: Int32(sample.numSamples), into: buffer.mutableAudioBufferList)
        guard status == noErr else { throw MediaError.invalidFormat }
        return buffer
    }

    static func slice(_ input: AVAudioPCMBuffer, start: Int, count: Int) throws -> AVAudioPCMBuffer {
        guard let output = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(count)),
              let source = input.floatChannelData?[0], let destination = output.floatChannelData?[0] else {
            throw MediaError.invalidFormat
        }
        output.frameLength = AVAudioFrameCount(count)
        destination.update(from: source.advanced(by: start), count: count)
        return output
    }
}

/// All access is confined to the owning capture queue or import task.
final class MediaPCMConverter {
    private var converter: AVAudioConverter?
    func convert(_ input: AVAudioPCMBuffer) throws -> AVAudioPCMBuffer {
        if input.format == MediaPCM.format { return input }
        if converter?.inputFormat != input.format {
            converter = AVAudioConverter(from: input.format, to: MediaPCM.format)
            converter?.primeMethod = .none
        }
        guard let converter,
              let output = AVAudioPCMBuffer(pcmFormat: MediaPCM.format,
                  frameCapacity: AVAudioFrameCount(ceil(Double(input.frameLength) * MediaPCM.rate / input.format.sampleRate)) + 64) else {
            throw MediaError.invalidFormat
        }
        var supplied = false
        var error: NSError?
        let status = converter.convert(to: output, error: &error) { _, state in
            if supplied { state.pointee = .noDataNow; return nil }
            supplied = true; state.pointee = .haveData; return input
        }
        if let error { throw error }
        guard status != .error else { throw MediaError.invalidFormat }
        return output
    }
}

/// Writes bounded, closed WAV parts plus an optional continuous master; never holds a whole recording in memory.
final class MediaAudioWriter {
    private let directory: URL
    private let source: String
    private let framesPerPart: Int64
    private let origin: Double
    private var masterFile: AVAudioFile?
    private var partFile: AVAudioFile?
    private var partFrames: Int64 = 0
    private var totalFrames: Int64 = 0
    private var partIndex = 0
    private var hadInput = false
    private(set) var parts: [CapturedChunk] = []
    var onChunk: (@Sendable (CapturedChunk) -> Void)?

    init(directory: URL, source: String, seconds: Double = 15, origin: Double = 0, master: Bool = true) throws {
        self.directory = directory; self.source = source; self.origin = origin
        framesPerPart = max(1, Int64((seconds * MediaPCM.rate).rounded()))
        if master { masterFile = try Self.file(directory.appendingPathComponent(source + "-master.wav")) }
    }

    private static func file(_ url: URL) throws -> AVAudioFile {
        try AVAudioFile(forWriting: url, settings: MediaPCM.settings, commonFormat: .pcmFormatFloat32, interleaved: false)
    }

    func append(_ input: AVAudioPCMBuffer, at offset: Double? = nil) throws {
        guard input.frameLength > 0 else { return }
        hadInput = true
        var skip = 0
        if let offset {
            let target = max(0, Int64(((offset - origin) * MediaPCM.rate).rounded()))
            try pad(to: target)
            skip = Int(min(Int64(input.frameLength), max(0, totalFrames - target)))
        }
        try write(input, skipping: skip)
    }

    func pad(to target: Int64) throws {
        while totalFrames < target {
            let count = Int(min(4096, target - totalFrames))
            guard let silence = AVAudioPCMBuffer(pcmFormat: MediaPCM.format, frameCapacity: AVAudioFrameCount(count)),
                  let samples = silence.floatChannelData?[0] else { throw MediaError.invalidFormat }
            silence.frameLength = AVAudioFrameCount(count)
            samples.update(repeating: 0, count: count)
            try write(silence, skipping: 0)
        }
    }

    private func write(_ input: AVAudioPCMBuffer, skipping: Int) throws {
        var position = skipping
        while position < Int(input.frameLength) {
            if partFile == nil {
                partFile = try Self.file(directory.appendingPathComponent("\(source)-part-\(partIndex).wav"))
            }
            let count = min(Int(input.frameLength) - position, Int(framesPerPart - partFrames))
            let slice = try MediaPCM.slice(input, start: position, count: count)
            try masterFile?.write(from: slice)
            try partFile?.write(from: slice)
            totalFrames += Int64(count); partFrames += Int64(count); position += count
            if partFrames == framesPerPart { closePart() }
        }
    }

    private func closePart() {
        guard let url = partFile?.url, partFrames > 0 else { partFile = nil; return }
        partFile = nil // AVAudioFile closes and finalizes the WAV header before delivery.
        let chunk = CapturedChunk(url: url, source: source, offset: origin + Double(totalFrames - partFrames) / MediaPCM.rate,
                                  duration: Double(partFrames) / MediaPCM.rate, master: false)
        parts.append(chunk); onChunk?(chunk)
        partFrames = 0; partIndex += 1
    }

    func finish(at duration: Double? = nil) throws -> CapturedChunk? {
        if let duration, hadInput { try pad(to: max(totalFrames, Int64(((duration - origin) * MediaPCM.rate).rounded()))) }
        closePart()
        let url = masterFile?.url
        masterFile = nil
        guard hadInput, totalFrames > 0, let url else { return nil }
        return CapturedChunk(url: url, source: source, offset: origin, duration: Double(totalFrames) / MediaPCM.rate, master: true)
    }
}
