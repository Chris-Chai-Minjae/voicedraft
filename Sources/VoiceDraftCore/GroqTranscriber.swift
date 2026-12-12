import Foundation

public protocol HTTPTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct SessionTransport: HTTPTransport {
    private let session: URLSession
    public init() {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.timeoutIntervalForRequest = 120
        configuration.timeoutIntervalForResource = 180
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        session = URLSession(configuration: configuration, delegate: RedirectGuard(), delegateQueue: nil)
    }
    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let response = response as? HTTPURLResponse else { throw VoiceDraftError.invalidResponse }
        return (data, response)
    }
}

private final class RedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

public struct GroqTranscriber: Sendable {
    private let transport: any HTTPTransport
    public init(transport: any HTTPTransport = SessionTransport()) { self.transport = transport }

    public func transcribe(audio: Data, key: String, context: DictationContext = DictationContext()) async throws -> String {
        try await transcribeDetailed(audio: audio, key: key, context: context).text
    }

    public func transcribeDetailed(audio: Data, key: String, context: DictationContext = DictationContext()) async throws -> TranscriptionResult {
        guard !audio.isEmpty else { throw VoiceDraftError.emptyAudio }
        guard audio.count < 25_000_000 else { throw VoiceDraftError.uploadTooLarge }
        let boundary = "VoiceDraft-\(UUID().uuidString)"
        var form = Data()
        func field(_ name: String, _ value: String) {
            form.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        field("model", "whisper-large-v3")
        if !context.language.isEmpty { field("language", context.language) }
        field("response_format", "verbose_json")
        field("timestamp_granularities[]", "segment")
        let prompt = context.asrPrompt
        if !prompt.isEmpty { field("prompt", prompt) }
        form.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"recording.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        guard form.count + audio.count + boundary.utf8.count + 8 <= 25_000_000 else {
            throw VoiceDraftError.uploadTooLarge
        }
        form.append(audio)
        form.append(Data("\r\n--\(boundary)--\r\n".utf8))
        let request = try request(path: "audio/transcriptions", key: key,
                                  contentType: "multipart/form-data; boundary=\(boundary)", body: form)
        let data = try await send(request)
        struct Segment: Decodable { let start: Double; let end: Double; let text: String }
        struct Transcript: Decodable { let text: String; let segments: [Segment]?; let language: String?; let duration: Double? }
        guard let response = try? JSONDecoder().decode(Transcript.self, from: data) else {
            throw VoiceDraftError.invalidResponse
        }
        let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { throw VoiceDraftError.emptyTranscript }
        let segments = try (response.segments ?? []).map { segment -> TranscriptSegment in
            guard segment.start.isFinite, segment.end.isFinite, segment.start >= 0, segment.end >= segment.start else {
                throw VoiceDraftError.invalidResponse
            }
            return TranscriptSegment(start: segment.start, end: segment.end, text: segment.text)
        }
        guard response.duration.map({ $0.isFinite && $0 >= 0 && $0 < Double(Int.max / 1000) }) ?? true else { throw VoiceDraftError.invalidResponse }
        return TranscriptionResult(text: text, segments: segments, language: response.language ?? context.language,
                                   duration: response.duration ?? segments.last?.end ?? 0)
    }

    private func request(path: String, key: String, contentType: String, body: Data) throws -> URLRequest {
        guard let url = URL(string: "https://api.groq.com/openai/v1/" + path) else {
            throw VoiceDraftError.invalidResponse
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer " + key, forHTTPHeaderField: "Authorization")
        request.setValue(contentType, forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        return request
    }

    private func send(_ request: URLRequest) async throws -> Data {
        try CloudRequestPolicy.ensureCloudAllowed()
        let (data, response) = try await transport.send(request)
        try Task.checkCancellation()
        guard (200..<300).contains(response.statusCode) else { throw VoiceDraftError.http(response.statusCode) }
        return data
    }
}

public struct TranscriptionResult: Sendable {
    public let text: String
    public let segments: [TranscriptSegment]
    public let language: String
    public let duration: Double
    public init(text: String, segments: [TranscriptSegment], language: String, duration: Double) {
        self.text = text; self.segments = segments; self.language = language; self.duration = duration
    }
}
