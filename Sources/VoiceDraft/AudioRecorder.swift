import AVFoundation
import Foundation

@MainActor final class AudioRecorder {
    private var recorder: AVAudioRecorder?
    private var directory: URL?
    private(set) var file: URL?

    func authorize() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default: return false
        }
    }
    func start() throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        self.directory = directory
        let url = directory.appendingPathComponent("recording.wav")
        file = url
        do {
            let recorder = try AVAudioRecorder(url: url, settings: [
                AVFormatIDKey: kAudioFormatLinearPCM, AVSampleRateKey: 16000,
                AVNumberOfChannelsKey: 1, AVLinearPCMBitDepthKey: 16,
                AVLinearPCMIsFloatKey: false, AVLinearPCMIsBigEndianKey: false
            ])
            guard recorder.record() else { throw RecordingError.startFailed }
            self.recorder = recorder
        } catch { discard(); throw error }
    }
    static func duration(_ file: URL) -> Double {
        guard let audio = try? AVAudioFile(forReading: file), audio.processingFormat.sampleRate > 0 else { return 0 }
        return Double(audio.length) / audio.processingFormat.sampleRate
    }
    func stop() -> URL? {
        recorder?.stop()
        recorder = nil
        return file
    }
    @discardableResult func discard() -> Bool {
        recorder?.stop()
        recorder = nil
        if let directory {
            do { try FileManager.default.removeItem(at: directory) }
            catch { return false } // Retain ownership and retry cleanup on the next discard.
        }
        file = nil
        directory = nil
        return true
    }
    enum RecordingError: LocalizedError {
        case startFailed
        var errorDescription: String? { "녹음을 시작하지 못했습니다. 마이크 입력 장치를 확인해 주세요." }
    }
}
