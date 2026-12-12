import Foundation
@preconcurrency import Speech
import VoiceDraftCore

// Optional, explicitly selected on-device fallback; Groq remains the default.
public actor LocalSpeech {
    public static func transcribe(_ file: URL, language: String) async throws -> TranscriptionResult {
        let status = await withCheckedContinuation { continuation in
            SFSpeechRecognizer.requestAuthorization { continuation.resume(returning: $0) }
        }
        guard status == .authorized else { throw LocalSpeechError.permission }
        let locale = language == "ko" ? "ko-KR" : language
        guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: locale)),
              recognizer.isAvailable, recognizer.supportsOnDeviceRecognition else { throw LocalSpeechError.unavailable }
        let request = SFSpeechURLRecognitionRequest(url: file)
        request.requiresOnDeviceRecognition = true; request.shouldReportPartialResults = false
        let state = SpeechCompletion()
        let deadline = Task {
            do { try await Task.sleep(for: .seconds(120)) } catch { return }
            state.finish(.failure(URLError(.timedOut)))
        }
        defer { deadline.cancel() }
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                state.setContinuation(continuation)
                let task = recognizer.recognitionTask(with: request) { result, error in
                    if let error { state.finish(.failure(error)); return }
                    guard let result, result.isFinal else { return }
                    let segments = result.bestTranscription.segments.map {
                        TranscriptSegment(start: $0.timestamp, end: $0.timestamp + $0.duration, text: $0.substring)
                    }
                    state.finish(.success(TranscriptionResult(text: result.bestTranscription.formattedString,
                                                             segments: segments, language: language, duration: segments.last?.end ?? 0)))
                }
                state.setTask(task)
            }
        } onCancel: { state.cancel() }
    }
}
private final class SpeechCompletion: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<TranscriptionResult, Error>?
    private var task: SFSpeechRecognitionTask?
    private var completed = false
    func setContinuation(_ value: CheckedContinuation<TranscriptionResult, Error>) {
        lock.lock(); let cancelled = completed; if !cancelled { continuation = value }; lock.unlock()
        if cancelled { value.resume(throwing: CancellationError()) }
    }
    func setTask(_ value: SFSpeechRecognitionTask) { lock.lock(); task = value; let done = completed; lock.unlock(); if done { value.cancel() } }
    func finish(_ result: Result<TranscriptionResult, Error>) {
        lock.lock(); guard !completed else { lock.unlock(); return }; completed = true
        let continuation = continuation; self.continuation = nil; let task = task; self.task = nil; lock.unlock()
        continuation?.resume(with: result); task?.cancel()
    }
    func cancel() { finish(.failure(CancellationError())) }
}
private enum LocalSpeechError: LocalizedError {
    case permission, unavailable
    var errorDescription: String? { self == .permission ? "설정에서 음성 인식 권한을 허용해 주세요." : "이 기기에서 선택 언어의 온디바이스 음성 인식을 사용할 수 없습니다." }
}

public struct LocalSpeechSTTProvider: STTProvider {
    public let id: STTProviderID = .appleOnDevice
    public let capabilities = STTProviderCapabilities(
        supportsStreaming: false,
        supportsBatch: true,
        supportsInterim: false,
        supportsExplicitFinalize: false,
        emitsSessionFinalized: false,
        fragmentJoinRule: .spaceSeparated,
        defaultLanguage: "ko",
        sampleRate: 16_000,
        chunkDurationMs: 50
    )

    private let executor: @Sendable (URL, String) async throws -> TranscriptionResult

    public init(
        executor: @escaping @Sendable (URL, String) async throws -> TranscriptionResult = { file, language in
            try await LocalSpeech.transcribe(file, language: language)
        }
    ) {
        self.executor = executor
    }

    public func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        throw STTProviderError.streamingUnsupported
    }

    public func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        let lang = config.language.isEmpty ? "ko-KR" : config.language
        return try await executor(wavURL, lang)
    }
}
