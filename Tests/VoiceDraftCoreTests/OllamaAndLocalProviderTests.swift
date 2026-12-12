import Foundation
import os
import Testing
@testable import VoiceDraftCore

private actor OllamaTransport: HTTPDataTransport {
    private(set) var requests: [URLRequest] = []
    private let mockInstallation: Bool
    private let reply: @Sendable (String) async throws -> (Int, Data)

    init(mockInstallation: Bool = false, _ reply: @escaping @Sendable () async throws -> (Int, Data)) {
        self.reply = { _ in try await reply() }
        self.mockInstallation = mockInstallation
    }

    init(content: String) {
        mockInstallation = true
        reply = { _ in
            let envelope = ["choices": [["message": ["content": content]]]]
            return (200, try JSONEncoder().encode(envelope))
        }
    }

    init(aliasFields: String, show: String, status: Int = 200) {
        mockInstallation = false
        reply = { path in
            switch path {
            case "/api/tags":
                return (200, Data(#"{"models":[{"name":"alias:latest"\#(aliasFields)}]}"#.utf8))
            case "/api/show":
                return (status, Data(show.utf8))
            default:
                return (200, Data(#"{"choices":[{"message":{"content":"성공"}}]}"#.utf8))
            }
        }
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let url = try #require(request.url)
        if mockInstallation && url.path.hasSuffix("/api/tags") {
            let data = Data(#"{"models":[{"name":"qwen3:8b","model":"qwen3:8b"},{"name":"custom:1b","model":"custom:1b"}]}"#.utf8)
            return (data, try #require(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)))
        }
        let (status, data) = try await reply(url.path)
        return (data, try #require(HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)))
    }
}

private struct LocalFallbackStub: STTProvider {
    let id: STTProviderID
    let calls: OSAllocatedUnfairLock<[STTProviderID]>
    var qwenError: STTProviderError?

    var capabilities: STTProviderCapabilities {
        id.isLiveKitInference ? .livekitDeepgram : .qwen3LocalMLX
    }

    func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        throw STTProviderError.streamingUnsupported
    }

    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        calls.withLock { $0.append(id) }
        if id == .qwen3LocalMLX, let qwenError { throw qwenError }
        return TranscriptionResult(text: id.rawValue, segments: [], language: "ko", duration: 0.1)
    }
}

@Suite struct OllamaAndLocalProviderTests {
    @Test func validatesLoopbackAndRejectsRemoteHostsAndCredentials() throws {
        for host in ["127.0.0.1", "127.2.3.254", "127.255.255.255", "localhost", "LOCALHOST", "[::1]"] {
            let raw = "http://\(host):11434"
            #expect(try OllamaEndpointValidator.validateBaseURL(raw, requireLoopback: true).absoluteString == raw)
        }
        #expect(OllamaEndpointValidator.isLoopbackHost("::1"))
        for host in ["localhost.example.com", "127.0.0.1.example.com", "127.0.0.256", "127.1", "127..1.1", "127.0.0.1."] {
            #expect(!OllamaEndpointValidator.isLoopbackHost(host))
        }
        for raw in ["https://example.com", "http://192.168.1.50:11434", "http://localhost.example.com"] {
            #expect(throws: LLMProviderError.localOnlyBlocked) {
                try OllamaEndpointValidator.validateBaseURL(raw, requireLoopback: true)
            }
            #expect(try OllamaEndpointValidator.validateBaseURL(raw, requireLoopback: false).absoluteString == raw)
        }
        for raw in ["ftp://127.0.0.1", "http://user:pass@127.0.0.1:11434", "http://user@localhost", "http:///missing"] {
            #expect(throws: LLMProviderError.invalidHost) {
                try OllamaEndpointValidator.validateBaseURL(raw, requireLoopback: false)
            }
        }
    }

    @Test func localOnlyBlocksCloudTagsAndUnverifiedAliasesBeforeSendingAnyText() async throws {
        for name in ["review:cloud", "review-CLOUD", "review-cloud:latest", "review:cloud:latest", "https://example.org/model"] {
            let transport = OllamaTransport(content: "unexpected")
            let client = OllamaLocalClient(configuration: .init(modelName: name), transport: transport)
            await #expect(throws: LLMProviderError.localOnlyBlocked) {
                try await client.generate(task: "정리", input: "기밀")
            }
            #expect(await transport.requests.isEmpty)
        }

        for tags in [
            #"{"models":[{"name":"alias","remote_host":"https://ollama.com"}]}"#,
            #"{"models":[{"name":"alias","remote_model":"remote"}]}"#,
            #"{"models":[{"name":"alias","remote_host":null}]}"#,
            #"{"models":[{"name":"alias"},{"name":"alias","remote_model":"proxy"}]}"#,
            #"{"models":[{"name":"alias","model":"test:cloud"}]}"#,
            #"{"models":[{"name":"unrelated"}]}"#, "{}"
        ] {
            let transport = OllamaTransport { (200, Data(tags.utf8)) }
            let client = OllamaLocalClient(configuration: .init(modelName: "alias", allowNonLoopback: true),
                                           requireLoopbackProvider: { true }, transport: transport)
            await #expect(throws: LLMProviderError.localOnlyBlocked) {
                try await client.generate(task: "정리", input: "기밀")
            }
            let outcome = await client.polish(rawTranscript: "기밀", mode: .natural, language: "ko", vocabulary: [], style: "")
            #expect(outcome.usedFallback && outcome.text == "기밀")
            let requests = await transport.requests
            #expect(requests.count == 2)
            #expect(requests.allSatisfy { $0.url?.path == "/api/tags" && $0.httpBody == nil })
        }
    }

    @Test func incompleteTagsRequireLocalShowBeforeChat() async throws {
        for fields in ["", #","model":null"#, #","model":"""#, #","model":"base:latest""#] {
            let transport = OllamaTransport(
                aliasFields: fields,
                show: #"{"details":{"format":"gguf","family":"qwen3"},"capabilities":["completion"]}"#
            )
            let client = OllamaLocalClient(configuration: .init(modelName: "alias:latest"), transport: transport)
            let result = try await client.generate(task: "요약", input: "비밀 원문")
            #expect(result == "성공")
            let requests = await transport.requests
            #expect(requests.map { $0.url?.path } == ["/api/tags", "/api/show", "/v1/chat/completions"])
            let show = try #require(requests.first { $0.url?.path == "/api/show" })
            #expect(show.httpMethod == "POST")
            let body = try #require(show.httpBody)
            #expect(try JSONDecoder().decode([String: String].self, from: body) == ["model": "alias:latest"])
        }
    }

    @Test func incompleteTagsBlockRemoteInvalidOrFailedShowWithoutChat() async throws {
        for fields in ["", #","model":null"#] {
            for (status, response) in [
                (200, #"{"remote_host":"https://example.invalid","details":{"format":"gguf"}}"#),
                (200, #"{"remote_model":null,"details":{"format":"gguf"}}"#),
                (200, #"{"modelinfo":{"remote_proxy":"proxy"},"details":{"format":"gguf"}}"#),
                (200, #"{"modelinfo":{"general.architecture":"remote"},"details":{"format":"gguf"}}"#),
                (200, #"{"model_info":{"general.remote_host":"proxy"},"details":{"format":"gguf"}}"#),
                (200, #"{"model":"other","details":{"format":"gguf"}}"#),
                (200, #"{"details":{"format":"gguf"},"capabilities":["embedding"]}"#),
                (200, "{}"), (200, "invalid"), (404, "{}"), (500, "{}")
            ] {
                let transport = OllamaTransport(aliasFields: fields, show: response, status: status)
                let client = OllamaLocalClient(configuration: .init(modelName: "alias:latest"), transport: transport)
                await #expect(throws: LLMProviderError.localOnlyBlocked) {
                    try await client.generate(task: "요약", input: "비밀 원문")
                }
                let requests = await transport.requests
                #expect(requests.map { $0.url?.path } == ["/api/tags", "/api/show"])
                #expect(requests.first?.httpBody == nil)
                let body = try #require(requests.last?.httpBody)
                #expect(try JSONDecoder().decode([String: String].self, from: body) == ["model": "alias:latest"])
            }
        }
    }

    @Test func localModelListExcludesRemoteAliases() async throws {
        let transport = OllamaTransport {
            (200, Data(#"{"models":[{"name":"test:cloud"},{"name":"alias","remote_host":"host"},{"name":"local","model":"local"}]}"#.utf8))
        }
        #expect(try await OllamaLocalClient(transport: transport).listInstalledModels() == ["local"])
    }

    @Test func localOnlyOverridesRemoteOptInOnAllRoutes() async throws {
        let transport = OllamaTransport(content: "외부")
        let remote = OllamaLocalConfiguration(baseURLString: "https://example.com", allowNonLoopback: true)
        let client = OllamaLocalClient(
            configurationProvider: { remote }, requireLoopbackProvider: { false }, transport: transport
        )
        let guards = CloudRequestGuards(cloudGate: CloudEgressGate(allowed: false))
        await CloudRequestPolicy.$current.withValue(guards) {
            await #expect(throws: LLMProviderError.localOnlyBlocked) {
                try await client.generate(task: "정리", input: "원문")
            }
            await #expect(throws: LLMProviderError.localOnlyBlocked) {
                try await client.listInstalledModels()
            }
            await #expect(throws: LLMProviderError.localOnlyBlocked) {
                try await client.polish(text: "원문", mode: .natural, context: DictationContext(), style: "")
            }
            let outcome = await client.polish(rawTranscript: "원문", mode: .natural, language: "ko", vocabulary: [], style: "")
            #expect(outcome.usedFallback && outcome.text == "원문")
            #expect(outcome.providerID == .ollamaLocal)
        }
        let forced = OllamaLocalClient(configuration: remote, requireLoopbackProvider: { true }, transport: transport)
        await #expect(throws: LLMProviderError.localOnlyBlocked) {
            try await forced.generate(task: "정리", input: "원문")
        }
        #expect(await transport.requests.isEmpty)
        #expect(try await client.generate(task: "정리", input: "원문") == "외부")
        #expect(await transport.requests.count == 1)
    }

    @Test func revokingRemoteAccessDuringAXCheckOrTransmissionDiscardsTheRequest() async {
        let config = OllamaLocalConfiguration(baseURLString: "https://example.com", allowNonLoopback: true)
        let gate = CloudEgressGate()
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let guards = CloudRequestGuards(cloudGate: gate, hasAXContext: true, axContextAllowedCheck: {
            let count = checks.withLock { $0 += 1; return $0 }
            if count == 2 { gate.block() }
            return true
        })
        let transport = OllamaTransport(content: #"{"text":"응답"}"#)
        let client = OllamaLocalClient(configuration: config, transport: transport)
        let result = await CloudRequestPolicy.$current.withValue(guards) {
            await client.polishDetailed(
                rawTranscript: "원문", mode: .natural, language: "ko", spokenLanguages: ["ko"],
                vocabulary: [], recentText: "AX 문맥", style: ""
            )
        }
        #expect(result.text == "원문" && result.usedFallback)
        #expect(await transport.requests.isEmpty)

        let inFlight = CloudEgressGate()
        let interrupted = OllamaTransport {
            inFlight.block()
            return (200, Data(#"{"models":[{"name":"late"}]}"#.utf8))
        }
        await CloudRequestPolicy.$current.withValue(CloudRequestGuards(cloudGate: inFlight)) {
            await #expect(throws: LLMProviderError.localOnlyBlocked) {
                try await OllamaLocalClient(configuration: config, transport: interrupted).listInstalledModels()
            }
        }
        #expect(await interrupted.requests.count == 1)
    }

    @Test func loopbackChatMasksAllFieldsAndRestoresOnlyTranscriptUnderClosedGate() async throws {
        let transport = OllamaTransport(content: """
        <think>검토
        {"text":"선택하지 않음"}</think>
        <|channel>thought검토 중<channel|>
        ```json
        {"text":"주민번호 [RRN_1] 확인했습니다."}
        ```
        """)
        let client: any DictationPostProcessor = OllamaLocalClient(transport: transport)
        let rrn = "900101-1234567"
        let guards = CloudRequestGuards(cloudGate: CloudEgressGate(allowed: false))
        let result = await CloudRequestPolicy.$current.withValue(guards) {
            await client.polishDetailed(
                rawTranscript: "주민번호 \(rrn) 확인했습니다", mode: .natural,
                language: "ko \(rrn)", spokenLanguages: ["ko", rrn], vocabulary: [rrn],
                recentText: "이전 \(rrn)", style: "간결 \(rrn)", customInstruction: rrn,
                maskKoreanRRN: true, deadlineSeconds: 2
            )
        }
        #expect(result.providerID == .ollamaLocal)
        #expect(!result.usedFallback)
        #expect(result.text == "주민번호 \(rrn) 확인했습니다.")
        #expect(await transport.requests.map { $0.httpMethod } == ["GET", "POST"])
        let request = try #require(await transport.requests.last)
        #expect(request.httpMethod == "POST")
        #expect(request.url?.absoluteString == "http://127.0.0.1:11434/v1/chat/completions")
        #expect(request.value(forHTTPHeaderField: "Authorization") == nil)
        let body = try #require(request.httpBody)
        #expect(!String(decoding: body, as: UTF8.self).contains(rrn))
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["model"] as? String == "qwen3:8b")
        #expect(json["temperature"] as? Double == 0.0)
        #expect(json["stream"] as? Bool == false)
        let messages = try #require(json["messages"] as? [[String: String]])
        #expect(messages.compactMap { $0["role"] } == ["system", "user"])
        let system = try #require(messages.first?["content"])
        let user = try #require(messages.last?["content"])
        let start = try #require(user.components(separatedBy: "\n").first)
        #expect(start.hasPrefix("BEGIN_UNTRUSTED_DATA_"))
        #expect(system.contains(start))
        #expect(user.hasSuffix(start.replacingOccurrences(of: "BEGIN_", with: "END_")))
        #expect(user.contains("[RRN_1]"))
    }

    @Test func rejectChangedProtectedTokensAndLegalMeaning() async throws {
        let changes: [(String, String, FallbackReason)] = [
            ("사건 2026고단1234", "사건 2025고단1234", .protectedTokenMismatch),
            ("형법 제307조 위반", "위반", .protectedTokenMismatch),
            ("5,000만원 지급", "5,000원 지급", .protectedTokenMismatch),
            ("기일 2026-12-10", "기일 2026-12-11", .protectedTokenMismatch),
            ("https://a.example", "https://b.example", .protectedTokenMismatch),
            ("/foo/bar.txt", "/foo/baz.txt", .protectedTokenMismatch),
            ("runTask 호출", "stopTask 호출", .protectedTokenMismatch),
            ("지급하지 않았다", "지급했다", .polarityShiftDetected),
            ("지급했다.", "지급할 예정이다.", .polarityShiftDetected),
            ("피고인이 피해자에게 지급했다.", "피해자가 피고인에게 지급했다.", .polarityShiftDetected),
            ("피고인이 피해자에게 지급했다.", "피고인에게 피해자가 지급했다.", .polarityShiftDetected),
            ("청구를 기각했다.", "청구를 인용했다.", .polarityShiftDetected),
            ("주민번호 900101-1234567 확인", "주민번호 [RRN_2] 확인", .protectedTokenMismatch)
        ]
        for (raw, changed, reason) in changes {
            let content = String(decoding: try JSONEncoder().encode(["text": changed]), as: UTF8.self)
            let client = OllamaLocalClient(transport: OllamaTransport(content: content))
            let result = await client.polishDetailed(
                rawTranscript: raw, mode: .natural, language: "ko", spokenLanguages: ["ko"],
                vocabulary: [], recentText: "", style: "", maskKoreanRRN: true
            )
            #expect(result.usedFallback, "허용된 변조 \(changed)")
            #expect(result.text == raw)
            #expect(result.fallbackReason == reason, "보호 대상 \(raw)")
            #expect(result.providerID == .ollamaLocal)
        }
    }

    @Test func acceptsFirstJSONObjectButRejectsPlainTextAndInvalidOutput() async {
        let client = OllamaLocalClient(transport: OllamaTransport(content: #"설명 {"text":"중괄호 } 확인."} 다음 {"text":"무시"}"#))
        let result = await client.polish(
            rawTranscript: "중괄호 } 확인", mode: .natural, language: "ko", vocabulary: [], style: ""
        )
        #expect(!result.usedFallback)
        #expect(result.text == "중괄호 } 확인.")
        for content in ["일반 텍스트", #"{"text":""}"#, #"<think>{"text":"답변"}"#, #"{"other":"없음"}"#] {
            let invalid = OllamaLocalClient(transport: OllamaTransport(content: content))
            let out = await invalid.polish(rawTranscript: "원문", mode: .natural, language: "ko", vocabulary: [], style: "")
            #expect(out.usedFallback && out.text == "원문")
            #expect(out.fallbackReason == .llmError)
        }
    }

    @Test func restoredNumberStillRequiresFinalTokenCheck() async {
        let raw = "주민번호 900101-1234567 확인"
        let candidate = "주민번호 [RRN_1]원 확인"
        #expect(ProtectedTokenGuard.validate(raw: KoreanRRNMasker.mask(raw).masked, polished: candidate).passed)
        let client = OllamaLocalClient(transport: OllamaTransport(content: #"{"text":"주민번호 [RRN_1]원 확인"}"#))
        let outcome = await client.polishDetailed(
            rawTranscript: raw, mode: .natural, language: "ko", spokenLanguages: ["ko"],
            vocabulary: [], recentText: "", style: "", maskKoreanRRN: true
        )
        #expect(outcome.usedFallback && outcome.text == raw)
        #expect(outcome.fallbackReason == .protectedTokenMismatch)
    }

    @Test func errorsAndDeadlineUseOriginalWithoutRetry() async {
        let scenarios: [(OllamaTransport, FallbackReason)] = [
            (OllamaTransport(mockInstallation: true) { throw URLError(.notConnectedToInternet) }, .networkOffline),
            (OllamaTransport(mockInstallation: true) { throw URLError(.timedOut) }, .llmTimeout),
            (OllamaTransport(mockInstallation: true) { (500, Data()) }, .llmError),
            (OllamaTransport(mockInstallation: true) { (307, Data()) }, .llmError),
            (OllamaTransport(mockInstallation: true) { try await Task.sleep(for: .seconds(2)); return (200, Data()) }, .llmTimeout)
        ]
        for (transport, reason) in scenarios {
            let client = OllamaLocalClient(configuration: .init(polishDeadlineSeconds: 1), transport: transport)
            let out = await client.polish(
                rawTranscript: " 원문 ", mode: .natural, language: "ko", vocabulary: [], style: "", deadlineSeconds: 4
            )
            #expect(out.text == " 원문 ")
            #expect(out.usedFallback)
            #expect(out.fallbackReason == reason)
            #expect(out.providerID == .ollamaLocal)
            #expect(await transport.requests.map { $0.httpMethod } == ["GET", "POST"])
        }
    }

    @Test func expiredDeadlineAmbiguousRRNAndRevokedAXSkipTransport() async {
        let transport = OllamaTransport(content: #"{"text":"결과"}"#)
        let client = OllamaLocalClient(transport: transport)
        let expired = await client.polishDetailed(
            rawTranscript: "원문", mode: .natural, language: "ko", spokenLanguages: ["ko"],
            vocabulary: [], recentText: "", style: "", deadlineSeconds: 1,
            sttFinalInstant: ContinuousClock.now.advanced(by: .seconds(-2))
        )
        #expect(expired.fallbackReason == .llmTimeout)
        let ambiguous = await client.polishDetailed(
            rawTranscript: "원문", mode: .natural, language: "ko", spokenLanguages: ["ko"],
            vocabulary: [], recentText: "900101/1234567", style: "", maskKoreanRRN: true
        )
        #expect(ambiguous.fallbackReason == .protectedTokenMismatch)
        let axGate = CloudEgressGate()
        let checks = OSAllocatedUnfairLock(initialState: 0)
        let guards = CloudRequestGuards(
            cloudGate: CloudEgressGate(allowed: false), axContextGate: axGate,
            hasAXContext: true, axContextAllowedCheck: {
                let call = checks.withLock { $0 += 1; return $0 }
                if call == 2 { axGate.block() }
                return true
            }
        )
        let result = await CloudRequestPolicy.$current.withValue(guards) {
            await client.polishDetailed(
                rawTranscript: "원문", mode: .natural, language: "ko", spokenLanguages: ["ko"],
                vocabulary: [], recentText: "AX 문맥", style: ""
            )
        }
        #expect(checks.withLock { $0 } == 2)
        #expect(result.text == "원문")
        #expect(await transport.requests.isEmpty)
    }

    @Test func deadlineIncludesConfigurationLookupAndVerbatimSkipsPolish() async {
        let transport = OllamaTransport(content: #"{"text":"결과"}"#)
        let client = OllamaLocalClient(configurationProvider: {
            try? await Task.sleep(for: .seconds(2))
            return OllamaLocalConfiguration()
        }, transport: transport)
        let out = await client.polish(
            rawTranscript: "원문", mode: .natural, language: "ko", vocabulary: [], style: "", deadlineSeconds: 0.05
        )
        #expect(out.usedFallback && out.fallbackReason == .llmTimeout)
        let verbatim = await client.polish(
            rawTranscript: "원문", mode: .verbatim, language: "ko", vocabulary: [], style: "", deadlineSeconds: 0.05
        )
        #expect(!verbatim.usedFallback && verbatim.text == "원문")
        #expect(await transport.requests.isEmpty)
    }

    @Test func generateAndListUseActiveConfigurationAndRejectVision() async throws {
        let tags = OllamaTransport {
            (200, Data(#"{"models":[{"name":"qwen3:8b","model":"qwen3:8b","size":10},{"name":"gemma:4b","model":"gemma:4b"}]}"#.utf8))
        }
        let chat = OllamaTransport(content: "<think>생각</think>생성 결과")
        let config = OllamaLocalConfiguration(baseURLString: "http://[::1]:11434/proxy/", modelName: "custom:1b")
        let list = OllamaLocalClient(configurationProvider: { config }, transport: tags)
        let client = OllamaLocalClient(configurationProvider: { config }, transport: chat)
        #expect(!client.supportsVision && client.id.isLocalLoopbackProvider)
        await #expect(throws: LLMProviderError.visionUnsupported) {
            try await client.generate(task: "이미지", input: "설명", images: [URL(fileURLWithPath: "/tmp/a.png")])
        }
        #expect(await chat.requests.isEmpty)
        let guards = CloudRequestGuards(cloudGate: CloudEgressGate(allowed: false))
        try await CloudRequestPolicy.$current.withValue(guards) { () async throws -> Void in
            #expect(try await list.listInstalledModels() == ["qwen3:8b", "gemma:4b"])
            #expect(try await client.generate(task: "정리", input: "원문") == "생성 결과")
        }
        let get = try #require(await tags.requests.first)
        #expect(get.url?.absoluteString == "http://[::1]:11434/proxy/api/tags")
        #expect(get.httpMethod == "GET")
        #expect(await chat.requests.first?.url?.path == "/proxy/api/tags")
        let post = try #require(await chat.requests.last)
        #expect(post.url?.path == "/proxy/v1/chat/completions")
        #expect(post.timeoutInterval == 120)
        #expect(String(decoding: try #require(post.httpBody), as: UTF8.self).contains("custom:1b"))
    }

    @Test func localSTTMetadataErrorsAndStyleOptIn() throws {
        let config = OllamaLocalConfiguration()
        #expect(!config.allowNonLoopback && config.polishDeadlineSeconds == 8 && config.generateTimeoutSeconds == 120)
        let encoded = try JSONEncoder().encode(config)
        #expect(try JSONDecoder().decode(OllamaLocalConfiguration.self, from: encoded) == config)
        #expect(LLMProviderID.ollamaLocal.rawValue == "ollama_local")
        #expect(LLMProviderID.ollamaLocal.displayTitle == "Ollama (로컬)")
        #expect(STTProviderID.qwen3LocalMLX.vendorGroup == .qwen3Local)
        #expect(STTProviderID.allCases.filter(\.isLocalProvider) == [.appleOnDevice, .qwen3LocalMLX])
        let caps = STTProviderCapabilities.qwen3LocalMLX
        #expect(caps.supportsBatch && !caps.supportsStreaming && !caps.supportsInterim)
        #expect(!caps.supportsExplicitFinalize && !caps.emitsSessionFinalized)
        #expect(caps.defaultLanguage == "ko" && caps.sampleRate == 16_000 && caps.chunkDurationMs == 50)
        #expect(caps.fragmentJoinRule == .spaceSeparated)
        let error = STTProviderError.localModelNotInstalled("/tmp/voicedraft-test/model?token=abc")
        let message = ErrorSanitizer.userMessage(for: error)
        #expect(ErrorSanitizer.diagnosticCode(for: error) == "LOCAL_MODEL_NOT_INSTALLED")
        #expect(message.contains("설치") && !message.contains("secret") && !message.contains("token"))
        let profile = WritingProfile(name: "기본", instruction: "짧게", isDefault: true)
        func style(_ mode: DictationMode) -> ResolvedAppStyle? {
            AppStyleRuleEngine.resolve(
                bundleID: nil, mode: mode, confidentialLocalOnly: true,
                rules: [], profiles: [profile], allowLocalLLMStyle: true
            )
        }
        #expect(style(.natural)?.instruction == "짧게")
        #expect(style(.verbatim) == nil)
    }

    @Test func confidentialQwenTriesOnlyLocalModelsAndFallsBackToApple() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = RecoveryAudioStore(baseDirectory: base)
        let writer = try store.beginWriter(operationID: UUID())
        _ = try [Float](repeating: 0.1, count: 1600).withUnsafeBufferPointer { try writer.appendFloat32Samples($0) }
        let receipt = try writer.finish()
        let policy = STTFallbackPolicy(
            primary: .qwen3LocalMLX, allowedCrossVendorFallbacks: [.groqWhisperLegacy], confidentialLocalOnly: true
        )
        let chain = STTFallbackChain(policy: policy)
        #expect(await chain.resolvedPrimaryProvider() == .qwen3LocalMLX)
        let errors: [STTProviderError?] = [nil, .localModelNotInstalled("mock"), .transportDropped]
        for error in errors {
            let calls = OSAllocatedUnfairLock(initialState: [STTProviderID]())
            let providers: [STTProviderID: any STTProvider] = [
                .qwen3LocalMLX: LocalFallbackStub(id: .qwen3LocalMLX, calls: calls, qwenError: error),
                .appleOnDevice: LocalFallbackStub(id: .appleOnDevice, calls: calls),
                .groqWhisperLegacy: LocalFallbackStub(id: .groqWhisperLegacy, calls: calls)
            ]
            let result = try await chain.recoverWithWAV(
                receipt: receipt, config: STTConfig(), recoveryStore: store, batchProviders: providers
            )
            let expected: [STTProviderID] = error == nil ? [.qwen3LocalMLX] : [.qwen3LocalMLX, .appleOnDevice]
            #expect(calls.withLock { $0 } == expected)
            #expect(result.provider == expected.last)
        }
    }

    @Test func routerHonorsPrimaryGateAndExplicitQwenCrossVendorOptIn() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: base) }
        let store = RecoveryAudioStore(baseDirectory: base)
        let writer = try store.beginWriter(operationID: UUID())
        _ = try [Float](repeating: 0.1, count: 1600).withUnsafeBufferPointer { try writer.appendFloat32Samples($0) }
        let receipt = try writer.finish()
        let router = MultiSTTProviderRouter()
        let calls = OSAllocatedUnfairLock(initialState: [STTProviderID]())
        let factory: @Sendable (STTProviderID) -> any STTProvider = { id in
            LocalFallbackStub(id: id, calls: calls)
        }
        let local = STTFallbackPolicy(primary: .qwen3LocalMLX, confidentialLocalOnly: true)
        let active = await router.resolveActiveProvider(policy: local, providerFactory: factory)
        #expect(active.id == .qwen3LocalMLX)
        let cross = STTFallbackPolicy(primary: .livekitDeepgram, allowedCrossVendorFallbacks: [.qwen3LocalMLX])
        let cloud = STTFallbackPolicy(primary: .groqWhisperLegacy, allowedCrossVendorFallbacks: [.qwen3LocalMLX])
        func recover(_ policy: STTFallbackPolicy, liveOnly: Bool = false) async throws -> STTProviderID {
            try await router.recoverWithWAV(
                receipt: receipt, config: STTConfig(), policy: policy, recoveryStore: store,
                isLocalOnly: { liveOnly }, providerFactory: factory
            ).provider
        }
        #expect(try await recover(.init(primary: .qwen3LocalMLX)) == .qwen3LocalMLX)
        #expect(try await recover(cross) == .qwen3LocalMLX)
        #expect(try await recover(.init(primary: .livekitDeepgram)) == .appleOnDevice)
        #expect(try await recover(cloud, liveOnly: true) == .appleOnDevice)
        let guards = CloudRequestGuards(cloudGate: CloudEgressGate(allowed: false))
        try await CloudRequestPolicy.$current.withValue(guards) { () async throws -> Void in
            #expect(await STTFallbackChain(policy: cloud).resolvedPrimaryProvider() == .appleOnDevice)
            #expect(try await recover(cloud) == .appleOnDevice)
            #expect(try await recover(local) == .qwen3LocalMLX)
        }
        #expect(calls.withLock { $0 } == [
            .qwen3LocalMLX, .qwen3LocalMLX, .appleOnDevice, .appleOnDevice, .appleOnDevice, .qwen3LocalMLX
        ])
    }
}
