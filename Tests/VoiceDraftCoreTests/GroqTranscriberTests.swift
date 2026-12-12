import Foundation
import Testing
@testable import VoiceDraftCore

private actor RecordingTransport: HTTPTransport {
    var requests: [URLRequest] = []
    let data: Data
    let status: Int
    init(_ json: String, status: Int = 200) { data = Data(json.utf8); self.status = status }
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        let response = try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil))
        return (data, response)
    }
}

@Suite struct GroqTranscriberTests {
    @Test func longVocabularyCannotOverflowWhispersPromptWindow() async throws {
        let transport = RecordingTransport(#"{"text":"J컷을 확인해 주세요."}"#)
        _ = try await GroqTranscriber(transport: transport)
            .transcribe(audio: Data([1]), key: "test-only-placeholder",
                        context: DictationContext(vocabulary: ["J컷", "P컷"] + (0..<100).map { "긴한국어전문용어와EnglishSpelling\($0)" }))
        let requests = await transport.requests
        let body = String(decoding: try #require(requests.first?.httpBody), as: UTF8.self)
        let prompt = try #require(body.components(separatedBy: "name=\"prompt\"\r\n\r\n").dropFirst().first?.components(separatedBy: "\r\n--").first)
        #expect(prompt.utf8.count <= 200)
        #expect(prompt.contains("J컷") && prompt.contains("P컷"))
    }

    @Test(arguments: ["", "en", "ja"])
    func mixedContextDoesNotOverrideCallerLanguage(language: String) async throws {
        let transport = RecordingTransport(#"{"text":"J-cut and API"}"#)
        _ = try await GroqTranscriber(transport: transport)
            .transcribeDetailed(audio: Data([1]), key: "test-only-placeholder", context: DictationContext(language: language, vocabulary: ["J-cut", "API"]))
        let requests = await transport.requests
        let body = try #require(requests.first?.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        #expect(!text.contains("한국어와 English"))
        if language.isEmpty { #expect(!text.contains("name=\"language\"")) }
        else { #expect(text.contains("name=\"language\"\r\n\r\n\(language)\r\n")) }
        #expect(text.contains("J-cut, API"))
    }

    @Test func koreanSpeechGetsMixedScriptContextEvenWithoutDictionary() async throws {
        let transport = RecordingTransport(#"{"text":"English 표현도 함께 씁니다."}"#)
        _ = try await GroqTranscriber(transport: transport)
            .transcribe(audio: Data([1]), key: "test-only-placeholder")
        let requests = await transport.requests
        let body = try #require(requests.first?.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains("name=\"prompt\""))
        #expect(text.contains("한국어와 English"))
    }

    @Test @MainActor func correctedEnglishSpellingsReachWhisper() async throws {
        var seed = WorkspaceState()
        seed.terms = [DictionaryTerm(term: "제이컷", replacement: "J컷"),
                      DictionaryTerm(term: "픽컷", replacement: "P컷"),
                      DictionaryTerm(term: "OpenAI")]
        let store = WorkspaceStore(directory: FileManager.default.temporaryDirectory,
                                   memoryOnly: true, seed: seed)
        let transport = RecordingTransport(#"{"text":"J컷인가 P컷인가 있잖아"}"#)
        _ = try await GroqTranscriber(transport: transport)
            .transcribe(audio: Data([1]), key: "test-only-placeholder", context: store.dictationContext(language: "ko"))
        let requests = await transport.requests
        let body = try #require(requests.first?.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains("J컷, P컷, OpenAI"))
        #expect(!text.contains("제이컷, 픽컷"))
    }

    @Test func koreanMultipartTargetsTheRequestedGroqModel() async throws {
        let transport = RecordingTransport(#"{"text":"계약서 검토 부탁드립니다."}"#)
        let result = try await GroqTranscriber(transport: transport)
            .transcribe(audio: Data([1, 2, 3]), key: "test-only-placeholder", context: DictationContext(vocabulary: ["API", "데이터베이스"]))
        #expect(result == "계약서 검토 부탁드립니다.")
        let requests = await transport.requests
        let request = try #require(requests.first)
        #expect(request.url?.absoluteString == "https://api.groq.com/openai/v1/audio/transcriptions")
        #expect(request.httpMethod == "POST")
        let body = try #require(request.httpBody)
        let text = String(decoding: body, as: UTF8.self)
        #expect(text.contains("name=\"model\"\r\n\r\nwhisper-large-v3\r\n"))
        #expect(text.contains("name=\"language\"\r\n\r\nko\r\n"))
        #expect(text.contains("filename=\"recording.wav\""))
        #expect(text.contains("API, 데이터베이스"))
        #expect(body.range(of: Data([1, 2, 3])) != nil)
    }

    @Test(arguments: [401, 429, 500, 302])
    func httpErrorsKeepStatusWithoutExposingBody(status: Int) async throws {
        let client = GroqTranscriber(transport: RecordingTransport("provider diagnostics", status: status))
        await #expect(throws: VoiceDraftError.http(status)) {
            try await client.transcribe(audio: Data([1]), key: "test-only-placeholder")
        }
    }

    @Test func emptyAndOversizeAudioNeverReachTransport() async throws {
        let transport = RecordingTransport(#"{"text":"잘못된 입력"}"#)
        let client = GroqTranscriber(transport: transport)
        await #expect(throws: VoiceDraftError.emptyAudio) {
            try await client.transcribe(audio: Data(), key: "test-only-placeholder")
        }
        await #expect(throws: VoiceDraftError.uploadTooLarge) {
            try await client.transcribe(audio: Data(count: 25_000_000), key: "test-only-placeholder")
        }
        #expect(await transport.requests.isEmpty)
    }

    @Test(arguments: [#"{"text":"  "}"#, #"{"unexpected":"value"}"#, "invalid JSON"])
    func malformedOrBlankTranscriptIsAnError(json: String) async {
        let client = GroqTranscriber(transport: RecordingTransport(json))
        await #expect(throws: (any Error).self) {
            try await client.transcribe(audio: Data([1]), key: "test-only-placeholder")
        }
    }

    @Test func cancellationPreventsDispatch() async throws {
        let transport = RecordingTransport(#"{"text":"취소됨"}"#)
        let task = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await GroqTranscriber(transport: transport)
                .transcribe(audio: Data([1]), key: "test-only-placeholder")
        }
        await #expect(throws: CancellationError.self) { try await task.value }
        #expect(await transport.requests.isEmpty)
    }

    @Test @MainActor func recentPreferredSpellingsReachTheActualWhisperRequest() async throws {
        var state = WorkspaceState()
        state.terms = [DictionaryTerm(term: "제이컷", replacement: "J컷")]
        state.documents = [LibraryDocument(kind: .dictation, title: "previous", result: "이번에는 PrismFlow의 P컷을 확인해요.")]
        let store = WorkspaceStore(directory: FileManager.default.temporaryDirectory, memoryOnly: true, seed: state)
        let transport = RecordingTransport(#"{"text":"J컷과 P컷을 확인해요."}"#)
        _ = try await GroqTranscriber(transport: transport).transcribe(audio: Data([1]), key: "test-only-placeholder",
                                                                    context: store.dictationContext(language: "ko"))
        let requests = await transport.requests
        let body = String(decoding: try #require(requests.first?.httpBody), as: UTF8.self)
        #expect(body.contains("J컷"))
        #expect(body.contains("PrismFlow") && body.contains("P컷"))
        #expect(!body.contains("spoken_languages")) // This is not a Groq request parameter.
    }
}
