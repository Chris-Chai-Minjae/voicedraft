import Foundation
import Testing
@testable import VoiceDraftCore

private actor ElevenLabsMockCredStore: CredentialStore {
    var credentials: BYOKCredentials

    init(credentials: BYOKCredentials) {
        self.credentials = credentials
    }

    func load() async throws -> BYOKCredentials { credentials }
    func save(_ credentials: BYOKCredentials) async throws { self.credentials = credentials }
    func deleteAll() async throws { credentials = BYOKCredentials() }
    func clearMemoryCache() async {}
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { credentials.isConfigured(slot) }
}

private final class ElevenLabsMockSocket: WebSocketSession, @unchecked Sendable {
    private let lock = NSLock()
    private let incomingStream: AsyncStream<WebSocketMessage>
    private let incomingContinuation: AsyncStream<WebSocketMessage>.Continuation
    private var incomingIterator: AsyncStream<WebSocketMessage>.AsyncIterator?

    var sentMessages: [WebSocketMessage] = []
    var closeCount = 0
    var stallOnCommitSend = false
    var autoReplyOnCommit: [WebSocketMessage] = []
    private var firstCommitReplied = false

    init() {
        var cont: AsyncStream<WebSocketMessage>.Continuation!
        incomingStream = AsyncStream<WebSocketMessage> { cont = $0 }
        incomingContinuation = cont
    }

    func pushServer(_ message: WebSocketMessage) {
        incomingContinuation.yield(message)
    }

    func finishServer() {
        incomingContinuation.finish()
    }

    func send(_ message: WebSocketMessage) async throws {
        var isCommit = false
        var shouldStall = false
        var replies: [WebSocketMessage] = []

        lock.withLock {
            sentMessages.append(message)
            if case .text(let json) = message,
               let data = json.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["commit"] as? Bool) == true {
                isCommit = true
                shouldStall = stallOnCommitSend
                if !firstCommitReplied {
                    firstCommitReplied = true
                    replies = autoReplyOnCommit
                }
            }
        }

        if isCommit && shouldStall {
            try await Task.sleep(for: .seconds(5))
        }
        for reply in replies {
            incomingContinuation.yield(reply)
        }
    }

    func receive() async throws -> WebSocketMessage {
        if incomingIterator == nil {
            incomingIterator = incomingStream.makeAsyncIterator()
        }
        if let msg = await incomingIterator!.next() {
            return msg
        }
        throw STTProviderError.transportDropped
    }

    func sendPing() async throws {}

    func close(code: Int, reason: String?) async {
        lock.withLock {
            closeCount += 1
        }
        incomingContinuation.finish()
    }

    func snapshotSent() -> [WebSocketMessage] {
        lock.withLock { sentMessages }
    }

    func snapshotCloseCount() -> Int {
        lock.withLock { closeCount }
    }
}

private final class ElevenLabsMockWSTransport: WebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    var recordedRequests: [URLRequest] = []
    private let nextSocket: @Sendable (URLRequest) async throws -> ElevenLabsMockSocket

    init(nextSocket: @escaping @Sendable (URLRequest) async throws -> ElevenLabsMockSocket) {
        self.nextSocket = nextSocket
    }

    func connect(request: URLRequest) async throws -> any WebSocketSession {
        lock.withLock { recordedRequests.append(request) }
        return try await nextSocket(request)
    }

    func requests() -> [URLRequest] {
        lock.withLock { recordedRequests }
    }
}

private actor ElevenLabsMockHTTPTransport: HTTPDataTransport {
    var recordedRequests: [URLRequest] = []
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        recordedRequests.append(request)
        return try await handler(request)
    }

    func requests() -> [URLRequest] {
        recordedRequests
    }
}

private struct ElevenLabsStubStreamingOnlyProvider: STTProvider {
    let id: STTProviderID
    let capabilities: STTProviderCapabilities

    init(id: STTProviderID) {
        self.id = id
        self.capabilities = (id == .livekitCartesia) ? .livekitCartesia : .livekitDeepgram
    }

    func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        throw STTProviderError.connectionTimeout
    }

    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        throw STTProviderError.batchUnsupported
    }
}

private struct ElevenLabsStubLocalProvider: STTProvider {
    let id: STTProviderID = .appleOnDevice
    let capabilities = STTProviderCapabilities(
        supportsStreaming: false,
        supportsBatch: true,
        supportsInterim: false,
        supportsExplicitFinalize: false,
        emitsSessionFinalized: false,
        fragmentJoinRule: .spaceSeparated,
        defaultLanguage: "ko-KR"
    )

    func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        throw STTProviderError.streamingUnsupported
    }

    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        TranscriptionResult(text: "로컬 복구 텍스트", segments: [], language: "ko-KR", duration: 0.5)
    }
}

@Suite struct ElevenLabsSTTTests {
    @Test func wireProtocolBuildsRealtimeURLHeadersJSONFramesAndAccumulatesSegments() async throws {
        let credStore = ElevenLabsMockCredStore(credentials: BYOKCredentials(elevenLabsAPIKey: "el-test-key"))
        let socket = ElevenLabsMockSocket()
        socket.autoReplyOnCommit = [
            .text(#"{"message_type":"committed_transcript_with_timestamps","text":"두 번째 문장."}"#)
        ]
        let wsTransport = ElevenLabsMockWSTransport { _ in
            socket.pushServer(.text(#"{"message_type":"session_started","session_id":"s1"}"#))
            socket.pushServer(.text(#"{"message_type":"partial_transcript","text":"부분 자막"}"#))
            return socket
        }

        let adapter = ElevenLabsSTTAdapter(
            credentialStore: credStore,
            wsTransport: wsTransport,
            timings: ElevenLabsSTTTimings(postFinalDrainTimeoutSeconds: 0.05)
        )
        let session = try await adapter.startStream(config: STTConfig(language: "multi", wantsPartialResults: true))

        // 100ms chunk @ 16kHz PCM16LE = 3,200 bytes.
        let pcm = Data(repeating: 0x11, count: 6_400)
        try await session.sendAudio(pcm)
        try await Task.sleep(for: .milliseconds(20))
        socket.pushServer(.text(#"{"message_type":"committed_transcript","text":"첫 번째 문장."}"#))
        try await Task.sleep(for: .milliseconds(20))
        try await session.finishAudio()

        var partials: [String] = []
        var finalized: String?
        for await event in session.events {
            switch event {
            case .partial(let p): partials.append(p)
            case .transcriptFinalized(let f): finalized = f
            default: break
            }
        }

        let requests = wsTransport.requests()
        let req = try #require(requests.first)
        let urlStr = try #require(req.url?.absoluteString)
        #expect(urlStr.contains("wss://api.elevenlabs.io/v1/speech-to-text/realtime"))
        #expect(urlStr.contains("model_id=scribe_v2_realtime"))
        #expect(urlStr.contains("audio_format=pcm_16000"))
        #expect(urlStr.contains("language_code=ko"))
        #expect(urlStr.contains("commit_strategy=manual"))
        #expect(urlStr.contains("enable_logging=false"))
        #expect(req.value(forHTTPHeaderField: "xi-api-key") == "el-test-key")
        #expect(partials == ["부분 자막"])
        #expect(finalized == "첫 번째 문장. 두 번째 문장.")

        let sent = socket.snapshotSent()
        let textFrames = sent.compactMap { msg -> [String: Any]? in
            guard case .text(let s) = msg,
                  let data = s.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
            return obj
        }
        // Two 3,200B chunks + final commit: true frame.
        #expect(textFrames.count == 3)
        #expect((textFrames[0]["commit"] as? Bool) == false)
        #expect((textFrames[1]["commit"] as? Bool) == false)
        #expect((textFrames[2]["commit"] as? Bool) == true)
        #expect((textFrames[2]["audio_base_64"] as? String) == "")
        #expect((textFrames[0]["message_type"] as? String) == "input_audio_chunk")
    }

    @Test func batchUploadUsesEnableLoggingFalseNormalizesKorAndDisablesOn401_403_404() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-EL-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RecoveryAudioStore(baseDirectory: dir)
        let writer = try store.beginWriter(operationID: UUID())
        let samples = [Float](repeating: 0.05, count: 320)
        _ = try samples.withUnsafeBufferPointer { try writer.appendFloat32Samples($0) }
        let receipt = try writer.finish()

        let credStore = ElevenLabsMockCredStore(credentials: BYOKCredentials(elevenLabsAPIKey: "el-secret"))
        let okHTTP = ElevenLabsMockHTTPTransport { req in
            let url = try #require(req.url)
            let json = #"{"language_code":"kor","text":"배치 전사 결과입니다.","audio_duration_secs":1.2,"words":[{"text":"배치","start":0.0,"end":0.3,"type":"word"},{"text":" ","start":0.3,"end":0.4,"type":"spacing"}]}"#
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
        }
        let okAdapter = ElevenLabsSTTAdapter(credentialStore: credStore, httpTransport: okHTTP)
        let batchResult = try await okAdapter.transcribeBatch(wavURL: receipt.url, config: STTConfig(language: "ko"))
        #expect(batchResult.text == "배치 전사 결과입니다.")
        #expect(batchResult.language == "ko")
        #expect(batchResult.segments.count == 1)

        let sentReq = try #require(await okHTTP.requests().first)
        #expect(sentReq.url?.absoluteString == "https://api.elevenlabs.io/v1/speech-to-text")
        #expect(sentReq.value(forHTTPHeaderField: "xi-api-key") == "el-secret")
        let bodyString = String(decoding: try #require(sentReq.httpBody), as: UTF8.self)
        #expect(bodyString.contains("scribe_v2"))
        #expect(bodyString.contains("enable_logging"))
        #expect(bodyString.contains("\r\nfalse\r\n"))

        for code in [401, 403, 404] {
            let health = STTProviderHealthRegistry()
            let errHTTP = ElevenLabsMockHTTPTransport { req in
                let resp = HTTPURLResponse(url: try #require(req.url), statusCode: code, httpVersion: nil, headerFields: nil)!
                return (Data("denied".utf8), resp)
            }
            let adapter = ElevenLabsSTTAdapter(credentialStore: credStore, httpTransport: errHTTP, healthRegistry: health)
            do {
                _ = try await adapter.transcribeBatch(wavURL: receipt.url, config: STTConfig())
                Issue.record("Expected HTTP \(code)")
            } catch let error as STTProviderError {
                #expect(error == .httpStatus(code))
            }
            #expect(await health.isDisabled(.elevenLabsScribe) == true)
            do {
                _ = try await adapter.transcribeBatch(wavURL: receipt.url, config: STTConfig())
                Issue.record("Expected disabled error")
            } catch let error as STTProviderError {
                #expect(error == .providerDisabled(.elevenLabsScribe))
            }
            #expect(await errHTTP.requests().count == 1)
        }
    }

    @Test func serverAuthErrorAndProtocol1008ErrorMapCleanly() async throws {
        let health = STTProviderHealthRegistry()
        let credStore = ElevenLabsMockCredStore(credentials: BYOKCredentials(elevenLabsAPIKey: "el-test"))
        let socket = ElevenLabsMockSocket()
        let wsTransport = ElevenLabsMockWSTransport { _ in
            socket.pushServer(.text(#"{"message_type":"invalid_request","error":"Invalid format","code":1008}"#))
            return socket
        }
        let adapter = ElevenLabsSTTAdapter(credentialStore: credStore, wsTransport: wsTransport, healthRegistry: health)
        let session = try await adapter.startStream(config: STTConfig())

        var capturedError: STTProviderError?
        for await ev in session.events {
            if case .error(let err) = ev { capturedError = err }
        }
        #expect(capturedError == .protocolError(code: 1008, message: "Invalid format"))
        #expect(await health.isDisabled(.elevenLabsScribe) == false)

        let authSocket = ElevenLabsMockSocket()
        let authTransport = ElevenLabsMockWSTransport { _ in
            authSocket.pushServer(.text(#"{"message_type":"auth_error","error":"Unauthorized"}"#))
            return authSocket
        }
        let authAdapter = ElevenLabsSTTAdapter(credentialStore: credStore, wsTransport: authTransport, healthRegistry: health)
        let authSession = try await authAdapter.startStream(config: STTConfig())
        for await _ in authSession.events {}
        #expect(await health.isDisabled(.elevenLabsScribe) == true)
    }

    @Test func singleCloseAndWatchdogAcross12AsyncTrials() async throws {
        let credStore = ElevenLabsMockCredStore(credentials: BYOKCredentials(elevenLabsAPIKey: "el-stress"))
        for trial in 0..<12 {
            let socket = ElevenLabsMockSocket()
            socket.stallOnCommitSend = (trial % 3 == 2)
            let wsTransport = ElevenLabsMockWSTransport { _ in
                if trial % 3 != 0 {
                    socket.pushServer(.text(#"{"message_type":"session_started"}"#))
                }
                return socket
            }
            let adapter = ElevenLabsSTTAdapter(
                credentialStore: credStore,
                wsTransport: wsTransport,
                timings: ElevenLabsSTTTimings(
                    connectTimeoutSeconds: 0.08,
                    sessionStartedTimeoutSeconds: 0.08,
                    finalizeTimeoutSeconds: 0.08,
                    postFinalDrainTimeoutSeconds: 0.04
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            try? await session.sendAudio(Data(repeating: 0x05, count: 3_200))

            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await session.finishAudio() }
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(trial % 2 == 0 ? 15 : 95))
                    await session.cancel()
                }
            }
            for await _ in session.events {}
            #expect(socket.snapshotCloseCount() <= 1)
            if trial % 3 != 0 {
                #expect(socket.snapshotCloseCount() == 1)
            }
        }
    }

    @Test func fifoOutboundFramingAcross15TrialsDuringConnecting() async throws {
        let credStore = ElevenLabsMockCredStore(credentials: BYOKCredentials(elevenLabsAPIKey: "el-fifo"))
        for _ in 0..<15 {
            let socket = ElevenLabsMockSocket()
            let wsTransport = ElevenLabsMockWSTransport { _ in
                socket
            }
            let adapter = ElevenLabsSTTAdapter(
                credentialStore: credStore,
                wsTransport: wsTransport,
                timings: ElevenLabsSTTTimings(
                    sessionStartedTimeoutSeconds: 0.5,
                    finalizeTimeoutSeconds: 0.3,
                    postFinalDrainTimeoutSeconds: 0.03
                )
            )
            let session = try await adapter.startStream(config: STTConfig())

            // Queue 4 distinct chunks while connecting, BEFORE session_started arrives.
            for idx in UInt8(1)...UInt8(4) {
                try await session.sendAudio(Data(repeating: idx, count: 3_200))
            }

            let finishTask = Task { try await session.finishAudio() }
            try await Task.sleep(for: .milliseconds(15))
            socket.autoReplyOnCommit = [
                .text(#"{"message_type":"committed_transcript","text":"완료"}"#)
            ]
            socket.pushServer(.text(#"{"message_type":"session_started"}"#))
            try await finishTask.value
            for await _ in session.events {}

            let sent = socket.snapshotSent()
            let payloads = sent.compactMap { msg -> (String, Bool)? in
                guard case .text(let str) = msg,
                      let data = str.data(using: .utf8),
                      let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                      let b64 = obj["audio_base_64"] as? String,
                      let commit = obj["commit"] as? Bool else { return nil }
                return (b64, commit)
            }
            #expect(payloads.count == 5)
            for idx in 0..<4 {
                #expect(payloads[idx].0 == Data(repeating: UInt8(idx + 1), count: 3_200).base64EncodedString())
                #expect(payloads[idx].1 == false)
            }
            #expect(payloads[4].0 == "")
            #expect(payloads[4].1 == true)
        }
    }

    @Test func crossVendorFailoverAndLocalOnlyGating() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-EL-Chain-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RecoveryAudioStore(baseDirectory: dir)
        let writer = try store.beginWriter(operationID: UUID())
        let samples = [Float](repeating: 0.05, count: 320)
        _ = try samples.withUnsafeBufferPointer { try writer.appendFloat32Samples($0) }
        let receipt = try writer.finish()

        let credStore = ElevenLabsMockCredStore(credentials: BYOKCredentials(elevenLabsAPIKey: "el-key"))
        let http = ElevenLabsMockHTTPTransport { req in
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"language_code":"kor","text":"일레븐랩스 복구 성공"}"#.utf8), resp)
        }
        let elAdapter = ElevenLabsSTTAdapter(credentialStore: credStore, httpTransport: http)
        let router = MultiSTTProviderRouter()

        let providerResolver: @Sendable (STTProviderID) -> any STTProvider = { id in
            switch id {
            case .elevenLabsScribe:
                return elAdapter
            case .livekitDeepgram, .livekitCartesia:
                return ElevenLabsStubStreamingOnlyProvider(id: id)
            default:
                return ElevenLabsStubLocalProvider()
            }
        }

        // 1. Cross-vendor disabled by default -> routes to local fallback, 0 ElevenLabs calls.
        let blocked = try await router.recoverWithWAV(
            receipt: receipt,
            config: STTConfig(language: "ko"),
            policy: STTFallbackPolicy(primary: .livekitDeepgram, sameVendorFallback: .livekitCartesia, allowedCrossVendorFallbacks: [], confidentialLocalOnly: false),
            recoveryStore: store,
            providerFactory: providerResolver
        )
        #expect(blocked.provider == .appleOnDevice)
        #expect(await http.requests().isEmpty)

        // 2. Local-Only blocks ElevenLabs even if present in allowlist.
        let localOnly = try await router.recoverWithWAV(
            receipt: receipt,
            config: STTConfig(language: "ko"),
            policy: STTFallbackPolicy(primary: .livekitDeepgram, sameVendorFallback: .livekitCartesia, allowedCrossVendorFallbacks: [.elevenLabsScribe], confidentialLocalOnly: true),
            recoveryStore: store,
            providerFactory: providerResolver
        )
        #expect(localOnly.provider == .appleOnDevice)
        #expect(await http.requests().isEmpty)

        // 3. Explicit allowlist + non-confidential -> 1-shot ElevenLabs recovery.
        let allowed = try await router.recoverWithWAV(
            receipt: receipt,
            config: STTConfig(language: "ko"),
            policy: STTFallbackPolicy(primary: .livekitDeepgram, sameVendorFallback: .livekitCartesia, allowedCrossVendorFallbacks: [.elevenLabsScribe], confidentialLocalOnly: false),
            recoveryStore: store,
            providerFactory: providerResolver
        )
        #expect(allowed.provider == .elevenLabsScribe)
        #expect(allowed.result.text == "일레븐랩스 복구 성공")
        #expect(await http.requests().count == 1)
    }
}
