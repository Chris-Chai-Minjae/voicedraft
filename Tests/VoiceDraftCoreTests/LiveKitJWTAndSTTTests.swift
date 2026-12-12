import Foundation
import Testing
import os
@testable import VoiceDraftCore

private actor MockCredentialStore: CredentialStore {
    var credentials: BYOKCredentials
    init(_ credentials: BYOKCredentials) { self.credentials = credentials }
    func load() async throws -> BYOKCredentials { credentials }
    func save(_ credentials: BYOKCredentials) async throws { self.credentials = credentials }
    func deleteAll() async throws { credentials = BYOKCredentials() }
    func clearMemoryCache() async {}
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { credentials.isConfigured(slot) }
}

private final class MockWebSocketSession: WebSocketSession, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private var inboundContinuation: AsyncStream<Result<WebSocketMessage, Error>>.Continuation!
    private var inboundIterator: AsyncStream<Result<WebSocketMessage, Error>>.AsyncIterator!

    private struct State {
        var sentMessages: [WebSocketMessage] = []
        var closedCode: Int?
        var closeCount = 0
        var pingCount = 0
        var sendDelay: Duration?
        var closeDelay: Duration?
        var onTextSent: (@Sendable (String, MockWebSocketSession) -> Void)?
    }

    init(
        sendDelay: Duration? = nil,
        closeDelay: Duration? = nil,
        onTextSent: (@Sendable (String, MockWebSocketSession) -> Void)? = nil
    ) {
        var cont: AsyncStream<Result<WebSocketMessage, Error>>.Continuation!
        let stream = AsyncStream<Result<WebSocketMessage, Error>> { cont = $0 }
        self.inboundContinuation = cont
        self.inboundIterator = stream.makeAsyncIterator()
        self.lock.withLock {
            $0.sendDelay = sendDelay
            $0.closeDelay = closeDelay
            $0.onTextSent = onTextSent
        }
    }

    func pushServerText(_ text: String) {
        inboundContinuation.yield(.success(.text(text)))
    }

    func pushServerError(_ error: Error) {
        inboundContinuation.yield(.failure(error))
    }

    func sentMessages() -> [WebSocketMessage] {
        lock.withLock { $0.sentMessages }
    }

    func sentTextFrames() -> [String] {
        sentMessages().compactMap {
            if case .text(let s) = $0 { return s }
            return nil
        }
    }

    func currentClosedCode() -> Int? {
        lock.withLock { $0.closedCode }
    }

    func currentCloseCount() -> Int {
        lock.withLock { $0.closeCount }
    }

    func send(_ message: WebSocketMessage) async throws {
        let (handler, delay) = lock.withLock { state -> ((@Sendable (String, MockWebSocketSession) -> Void)?, Duration?) in
            state.sentMessages.append(message)
            return (state.onTextSent, state.sendDelay)
        }
        if case .text(let s) = message {
            handler?(s, self)
        }
        if let delay {
            try? await Task.sleep(for: delay)
        }
    }

    func receive() async throws -> WebSocketMessage {
        guard let next = await inboundIterator.next() else {
            throw STTProviderError.transportDropped
        }
        return try next.get()
    }

    func sendPing() async throws {
        lock.withLock { $0.pingCount += 1 }
    }

    func close(code: Int, reason: String?) async {
        let closeDelay = lock.withLock { state -> Duration? in
            state.closedCode = code
            state.closeCount += 1
            return state.closeDelay
        }
        inboundContinuation.finish()
        if let closeDelay {
            try? await Task.sleep(for: closeDelay)
        }
    }
}

private final class MockWebSocketTransport: WebSocketTransport, @unchecked Sendable {
    private let handler: @Sendable (URLRequest) async throws -> MockWebSocketSession
    private let requestsLock = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])

    init(handler: @escaping @Sendable (URLRequest) async throws -> MockWebSocketSession) {
        self.handler = handler
    }

    func connect(request: URLRequest) async throws -> any WebSocketSession {
        requestsLock.withLock { $0.append(request) }
        return try await handler(request)
    }

    func capturedRequests() -> [URLRequest] {
        requestsLock.withLock { $0 }
    }
}

private struct StubBatchProvider: STTProvider {
    let id: STTProviderID
    let capabilities: STTProviderCapabilities
    let handler: @Sendable (URL, STTConfig) async throws -> TranscriptionResult

    init(
        id: STTProviderID,
        handler: @escaping @Sendable (URL, STTConfig) async throws -> TranscriptionResult
    ) {
        self.id = id
        self.capabilities = STTProviderCapabilities(
            supportsStreaming: false,
            supportsBatch: true,
            supportsInterim: false,
            supportsExplicitFinalize: false,
            emitsSessionFinalized: false,
            fragmentJoinRule: .spaceSeparated,
            defaultLanguage: "ko"
        )
        self.handler = handler
    }

    func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        throw STTProviderError.streamingUnsupported
    }

    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        try await handler(wavURL, config)
    }
}

@Suite struct LiveKitJWTAndSTTTests {
    @Test func jwtSignProducesValidHS256ClaimsWith60sTTLAndRejectsSpoofedHosts() throws {
        let now = Date(timeIntervalSince1970: 1_796_907_000)
        let start = CFAbsoluteTimeGetCurrent()
        let token = try LiveKitJWT.sign(
            apiKey: "lk_api_key_test",
            apiSecret: "lk_api_secret_test",
            ttl: 60,
            now: now,
            jti: "jti-fixed-123"
        )
        let elapsedMs = (CFAbsoluteTimeGetCurrent() - start) * 1000.0
        #expect(elapsedMs < 50.0)

        let claims = try LiveKitJWT.verifyAndDecode(token, apiSecret: "lk_api_secret_test")
        #expect(claims.iss == "lk_api_key_test")
        #expect(claims.sub == "agent")
        #expect(claims.jti == "jti-fixed-123")
        #expect(claims.exp - claims.nbf == 60)
        #expect(claims.exp - claims.iat == 60)
        #expect(claims.inference.perform == true)

        // Header checks
        let headerPart = String(token.split(separator: ".")[0])
        let headerData = try #require(LiveKitJWT.base64URLDecode(headerPart))
        let headerJSON = try #require(try JSONSerialization.jsonObject(with: headerData) as? [String: String])
        #expect(headerJSON["alg"] == "HS256")
        #expect(headerJSON["typ"] == "JWT")

        // Wrong secret fails verification
        #expect(throws: STTProviderError.httpStatus(401)) {
            try LiveKitJWT.verifyAndDecode(token, apiSecret: "wrong_secret")
        }

        // Host allowlist exact validation
        #expect(try LiveKitHostPolicy.gatewayHost(from: nil) == "agent-gateway.livekit.cloud")
        #expect(try LiveKitHostPolicy.gatewayHost(from: "wss://my-org.staging.livekit.cloud") == "agent-gateway.staging.livekit.cloud")
        #expect(throws: STTProviderError.invalidHost) {
            try LiveKitHostPolicy.gatewayHost(from: "wss://evil.agent-gateway.livekit.cloud.attacker.tld")
        }
        #expect(throws: STTProviderError.invalidHost) {
            try LiveKitHostPolicy.validateGatewayURL(URL(string: "wss://evil.agent-gateway.livekit.cloud.attacker.tld/v1/stt")!)
        }
    }

    @Test func deepgramNova3UsesMultiDefaultJsonFramesAndEmitsFinalImmediatelyWithoutWaitingForDrain() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))
        let registry = STTProviderHealthRegistry()

        let mockSocket = MockWebSocketSession { text, session in
            guard let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { return }
            if type == "session.create" {
                session.pushServerText(#"{"type":"session.created","session_id":"s1"}"#)
            } else if type == "session.finalize" {
                // Intentionally emit final_transcript WITHOUT session.finalized, matching Deepgram LiveKit gateway behavior
                session.pushServerText(#"{"type":"final_transcript","transcript":"안녕하세요. API 연결입니다."}"#)
            }
        }

        let transport = MockWebSocketTransport { _ in mockSocket }
        let timings = LiveKitSTTTimings(
            connectTimeoutSeconds: 1.0,
            pingIntervalSeconds: 10.0,
            preFinalizeGraceSeconds: 0.05,
            postFinalDrainTimeoutSeconds: 1.2,
            maxDrainCapSeconds: 3.0,
            finalizeTimeoutSeconds: 2.0
        )
        let adapter = LiveKitSTTAdapter(
            model: "deepgram/nova-3",
            credentialStore: creds,
            transport: transport,
            healthRegistry: registry,
            timings: timings
        )
        #expect(adapter.capabilities.supportsInterim == true)
        #expect(adapter.capabilities.defaultLanguage == "multi")

        let stream = try await adapter.startStream(config: STTConfig())
        // Send 3200 bytes -> sliced into two 1600B (50ms) JSON input_audio text frames
        try await stream.sendAudio(Data(repeating: 0x01, count: 3200))
        let start = CFAbsoluteTimeGetCurrent()
        try await stream.finishAudio()

        var finalizedText: String?
        var finalizeLatencySeconds: Double = 999
        for await event in stream.events {
            if case .transcriptFinalized(let text) = event {
                finalizedText = text
                finalizeLatencySeconds = CFAbsoluteTimeGetCurrent() - start
                break
            }
        }
        #expect(finalizedText == "안녕하세요. API 연결입니다.")
        // Must NOT wait for the 1.2s socket drain timeout before emitting transcriptFinalized!
        #expect(finalizeLatencySeconds < 0.5)

        let requests = transport.capturedRequests()
        #expect(requests.count == 1)
        #expect(requests.first?.url?.absoluteString == "wss://agent-gateway.livekit.cloud/v1/stt?model=deepgram%2Fnova-3")
        #expect(requests.first?.value(forHTTPHeaderField: "Authorization")?.hasPrefix("Bearer ") == true)

        let sentTexts = mockSocket.sentTextFrames()
        let createFrame = try #require(sentTexts.first)
        #expect(createFrame.contains(#""handoff_protocol":2"#))
        #expect(createFrame.contains(#""sample_rate":"16000""#))
        #expect(createFrame.contains(#""encoding":"pcm_s16le""#))
        #expect(createFrame.contains(#""language":"multi""#))
        #expect(createFrame.contains(#""mip_opt_out":true"#))

        let audioFrames = sentTexts.filter { $0.contains(#""type":"input_audio""#) }
        #expect(audioFrames.count == 2)
    }

    @Test func connectingShortUtteranceFlushesViaPendingFinishUponSessionCreated() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))
        let socket = MockWebSocketSession { text, session in
            guard let data = text.data(using: .utf8),
                  let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = obj["type"] as? String else { return }
            if type == "session.finalize" {
                session.pushServerText(#"{"type":"final_transcript","transcript":"응"}"#)
            }
        }
        let transport = MockWebSocketTransport { _ in
            try? await Task.sleep(for: .milliseconds(80))
            return socket
        }
        let adapter = LiveKitSTTAdapter(
            model: "deepgram/nova-3",
            credentialStore: creds,
            transport: transport,
            timings: LiveKitSTTTimings(preFinalizeGraceSeconds: 0.05, postFinalDrainTimeoutSeconds: 0.05)
        )
        let stream = try await adapter.startStream(config: STTConfig(language: "ko"))

        // Stop immediately while still `.connecting` before `session.created` arrives
        try await stream.sendAudio(Data(repeating: 0x05, count: 1600))
        try await stream.finishAudio()

        // Wait until session.create is sent, then push session.created
        try await Task.sleep(for: .milliseconds(120))
        socket.pushServerText(#"{"type":"session.created","session_id":"short-1"}"#)

        var finalResult: String?
        for await event in stream.events {
            if case .transcriptFinalized(let text) = event {
                finalResult = text
                break
            }
        }
        #expect(finalResult == "응")
        let sentTexts = socket.sentTextFrames()
        #expect(sentTexts.contains { $0.contains(#""language":"ko""#) })
        #expect(sentTexts.contains { $0.contains(#""type":"input_audio""#) })
        #expect(sentTexts.contains { $0.contains(#""type":"session.finalize""#) })
    }

    @Test func deepgramPreFinalizeEarlyReturnAvoids3sHang() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))
        let socket = MockWebSocketSession { text, session in
            if text.contains("session.create") {
                session.pushServerText(#"{"type":"session.created","session_id":"pre-1"}"#)
                // Emit final transcript mid-utterance before `session.finalize`
                session.pushServerText(#"{"type":"final_transcript","transcript":"먼저 확정된 문장"}"#)
            }
        }
        let transport = MockWebSocketTransport { _ in socket }
        let adapter = LiveKitSTTAdapter(
            model: "deepgram/nova-3",
            credentialStore: creds,
            transport: transport,
            timings: LiveKitSTTTimings(preFinalizeGraceSeconds: 0.05, postFinalDrainTimeoutSeconds: 0.1, finalizeTimeoutSeconds: 3.0)
        )
        let stream = try await adapter.startStream(config: STTConfig())
        try await Task.sleep(for: .milliseconds(50))

        let start = CFAbsoluteTimeGetCurrent()
        try await stream.finishAudio()

        var finalized: String?
        var elapsed: Double = 999
        for await event in stream.events {
            if case .transcriptFinalized(let text) = event {
                finalized = text
                elapsed = CFAbsoluteTimeGetCurrent() - start
                break
            }
        }
        #expect(finalized == "먼저 확정된 문장")
        #expect(elapsed < 0.5)
    }

    @Test func cartesiaInkWhisperPreservesLeadingSpacesAndReportsZeroInterims() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))
        let socket = MockWebSocketSession { text, session in
            if text.contains("session.create") {
                session.pushServerText(#"{"type":"session.created","session_id":"c1"}"#)
            } else if text.contains("session.finalize") {
                session.pushServerText(#"{"type":"final_transcript","transcript":" 안녕하세요."}"#)
                session.pushServerText(#"{"type":"final_transcript","transcript":" API 테스트입니다."}"#)
                session.pushServerText(#"{"type":"session.finalized","session_id":"c1"}"#)
            }
        }
        let transport = MockWebSocketTransport { _ in socket }
        let adapter = LiveKitSTTAdapter(
            model: "cartesia/ink-whisper",
            credentialStore: creds,
            transport: transport,
            timings: LiveKitSTTTimings(postFinalDrainTimeoutSeconds: 0.05)
        )
        #expect(adapter.capabilities.supportsInterim == false)
        #expect(adapter.capabilities.emitsSessionFinalized == true)
        #expect(adapter.capabilities.fragmentJoinRule == .preserveLeadingSpaceFragment)

        let stream = try await adapter.startStream(config: STTConfig())
        try await Task.sleep(for: .milliseconds(30))
        try await stream.finishAudio()

        var partials: [String] = []
        var finalized: String?
        for await event in stream.events {
            if case .partial(let p) = event { partials.append(p) }
            if case .transcriptFinalized(let text) = event {
                finalized = text
                break
            }
        }
        #expect(partials.isEmpty)
        #expect(finalized == "안녕하세요. API 테스트입니다.")
        #expect(socket.sentTextFrames().first?.contains(#""language":"ko""#) == true)
    }

    @Test func cartesiaInk2IsRejectedAndHttp401DisablesProviderWithoutRetries() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))
        let deniedAdapter = LiveKitSTTAdapter(model: "cartesia/ink-2", credentialStore: creds)
        await #expect(throws: STTProviderError.modelDenied("cartesia/ink-2")) {
            _ = try await deniedAdapter.startStream(config: STTConfig())
        }

        let registry = STTProviderHealthRegistry()
        let failingTransport = MockWebSocketTransport { _ in
            throw STTProviderError.httpStatus(401)
        }
        let adapter = LiveKitSTTAdapter(
            model: "deepgram/nova-3",
            credentialStore: creds,
            transport: failingTransport,
            healthRegistry: registry
        )
        let stream = try await adapter.startStream(config: STTConfig())
        var receivedError: STTProviderError?
        for await event in stream.events {
            if case .error(let err) = event { receivedError = err }
        }
        #expect(receivedError == .httpStatus(401))
        #expect(await registry.isDisabled(.livekitDeepgram))
        // Subsequent start rejects immediately without calling transport again
        await #expect(throws: STTProviderError.providerDisabled(.livekitDeepgram)) {
            _ = try await adapter.startStream(config: STTConfig())
        }
        #expect(failingTransport.capturedRequests().count == 1)

        // Verify 403 and 404 also disable providers cleanly, and reEnableAll restores availability.
        for status in [403, 404] {
            let statusRegistry = STTProviderHealthRegistry()
            let statusTransport = MockWebSocketTransport { _ in throw STTProviderError.httpStatus(status) }
            let statusAdapter = LiveKitSTTAdapter(
                model: "deepgram/nova-3",
                credentialStore: creds,
                transport: statusTransport,
                healthRegistry: statusRegistry
            )
            let s = try await statusAdapter.startStream(config: STTConfig())
            var err: STTProviderError?
            for await event in s.events {
                if case .error(let e) = event { err = e }
            }
            #expect(err == .httpStatus(status))
            #expect(await statusRegistry.isDisabled(.livekitDeepgram))
            await statusRegistry.reEnableAll()
            #expect(await !statusRegistry.isDisabled(.livekitDeepgram))
        }

        // Verify server JSON error frame (`code: 2004`) disables provider and sanitizes message
        let errRegistry = STTProviderHealthRegistry()
        let errSocket = MockWebSocketSession { text, session in
            if text.contains("session.create") {
                session.pushServerText(#"{"type":"error","code":2004,"message":"STT model not found for /tmp/voicedraft-test/path"}"#)
            }
        }
        let errAdapter = LiveKitSTTAdapter(
            model: "deepgram/nova-3",
            credentialStore: creds,
            transport: MockWebSocketTransport { _ in errSocket },
            healthRegistry: errRegistry
        )
        let errStream = try await errAdapter.startStream(config: STTConfig())
        var protoErr: STTProviderError?
        for await event in errStream.events {
            if case .error(let e) = event { protoErr = e }
        }
        if case .protocolError(let code, let message) = protoErr {
            #expect(code == 2004)
            #expect(!message.contains("/tmp/voicedraft-test"))
        } else {
            Issue.record("Expected protocolError(2004)")
        }
        #expect(await errRegistry.isDisabled(.livekitDeepgram))
    }

    @Test func fallbackChainVerifiesWAVBlocksUnauthorizedCrossVendorAndEnforcesLocalOnly() async throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Fallback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = RecoveryAudioStore(baseDirectory: base)
        let opID = UUID()
        let writer = try store.beginWriter(operationID: opID)
        let samples = (0..<1600).map { Float(sin(Double($0) * 0.1) * 0.2) }
        _ = try samples.withUnsafeBufferPointer { try writer.appendFloat32Samples($0) }
        let receipt = try writer.finish()

        actor CallTracker {
            var count = 0
            func bump() { count += 1 }
        }
        let groqCalls = CallTracker()
        let localCalls = CallTracker()

        let groqStub = StubBatchProvider(id: .groqWhisperLegacy) { _, _ in
            await groqCalls.bump()
            return TranscriptionResult(text: "그록 복구", segments: [], language: "ko", duration: 0.1)
        }
        let localStub = StubBatchProvider(id: .appleOnDevice) { _, _ in
            await localCalls.bump()
            return TranscriptionResult(text: "로컬 복구", segments: [], language: "ko", duration: 0.1)
        }

        // When cross-vendor fallbacks are empty, groqWhisperLegacy must NOT be called; appleOnDevice runs if present.
        let strictChain = STTFallbackChain(
            policy: STTFallbackPolicy(primary: .livekitDeepgram, sameVendorFallback: .livekitCartesia, allowedCrossVendorFallbacks: [], confidentialLocalOnly: false)
        )
        let strictResult = try await strictChain.recoverWithWAV(
            receipt: receipt,
            config: STTConfig(operationID: opID),
            recoveryStore: store,
            batchProviders: [.groqWhisperLegacy: groqStub, .appleOnDevice: localStub]
        )
        #expect(strictResult.provider == .appleOnDevice)
        #expect(await groqCalls.count == 0)
        #expect(await localCalls.count == 1)

        // When explicitly allowed, cross-vendor batch recovery succeeds once.
        let allowedChain = STTFallbackChain(
            policy: STTFallbackPolicy(primary: .livekitDeepgram, allowedCrossVendorFallbacks: [.groqWhisperLegacy], confidentialLocalOnly: false)
        )
        let allowedResult = try await allowedChain.recoverWithWAV(
            receipt: receipt,
            config: STTConfig(operationID: opID),
            recoveryStore: store,
            batchProviders: [.groqWhisperLegacy: groqStub]
        )
        #expect(allowedResult.provider == .groqWhisperLegacy)
        #expect(allowedResult.result.text == "그록 복구")
        #expect(await groqCalls.count == 1)

        // Local-Only blocks ALL cloud batch calls even when cross-vendor fallback is listed!
        let localOnlyChain = STTFallbackChain(
            policy: STTFallbackPolicy(primary: .livekitDeepgram, allowedCrossVendorFallbacks: [.groqWhisperLegacy], confidentialLocalOnly: true)
        )
        #expect(await localOnlyChain.resolvedPrimaryProvider() == .appleOnDevice)
        let localOnlyResult = try await localOnlyChain.recoverWithWAV(
            receipt: receipt,
            config: STTConfig(operationID: opID),
            recoveryStore: store,
            batchProviders: [.groqWhisperLegacy: groqStub, .appleOnDevice: localStub]
        )
        #expect(localOnlyResult.provider == .appleOnDevice)
        #expect(await groqCalls.count == 1) // unchanged — zero cloud egress
        #expect(await localCalls.count == 2)
    }

    private static func makeSequencedPCMChunk(_ seq: Int, byteCount: Int = 1600) -> Data {
        var data = Data(repeating: 0x01, count: byteCount)
        let val = UInt16(seq).littleEndian
        withUnsafeBytes(of: val) { bytes in
            data.replaceSubrange(0..<2, with: bytes)
        }
        return data
    }

    private static func decodeAudioSequenceNumber(from frameJSON: String) -> Int? {
        guard let jsonData = frameJSON.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
              (object["type"] as? String) == "input_audio",
              let base64 = object["audio"] as? String,
              let pcm = Data(base64Encoded: base64),
              pcm.count >= 2 else {
            return nil
        }
        let low = UInt16(pcm[pcm.startIndex])
        let high = UInt16(pcm[pcm.startIndex + 1]) << 8
        return Int(low | high)
    }

    @Test func connectingBufferFlushPreservesStrictFIFOOrderAcross25Trials() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))

        for trial in 0..<25 {
            let createSent = OSAllocatedUnfairLock(initialState: false)
            let socket = MockWebSocketSession(sendDelay: .milliseconds(2)) { text, session in
                if text.contains("session.create") {
                    createSent.withLock { $0 = true }
                } else if text.contains("session.finalize") {
                    session.pushServerText(#"{"type":"final_transcript","transcript":"순서 완료"}"#)
                }
            }
            let transport = MockWebSocketTransport { _ in
                try? await Task.sleep(for: .milliseconds(15))
                return socket
            }
            let adapter = LiveKitSTTAdapter(
                model: "deepgram/nova-3",
                credentialStore: creds,
                transport: transport,
                timings: LiveKitSTTTimings(preFinalizeGraceSeconds: 0.02, postFinalDrainTimeoutSeconds: 0.05)
            )
            let stream = try await adapter.startStream(config: STTConfig(language: "ko"))

            for seq in 0..<10 {
                try await stream.sendAudio(Self.makeSequencedPCMChunk(seq))
            }

            for _ in 0..<50 {
                if createSent.withLock({ $0 }) { break }
                try? await Task.sleep(for: .milliseconds(2))
            }
            #expect(createSent.withLock { $0 })

            socket.pushServerText(#"{"type":"session.created","session_id":"fifo-\#(trial)"}"#)
            try? await Task.sleep(for: .milliseconds(1))

            for seq in 10..<30 {
                try await stream.sendAudio(Self.makeSequencedPCMChunk(seq))
                try? await Task.sleep(for: .milliseconds(1))
            }
            try await stream.finishAudio()

            var finalized: String?
            for await event in stream.events {
                if case .transcriptFinalized(let text) = event {
                    finalized = text
                    break
                }
            }
            #expect(finalized == "순서 완료")

            let sentFrames = socket.sentTextFrames()
            let decodedSeqs = sentFrames.compactMap { Self.decodeAudioSequenceNumber(from: $0) }
            #expect(decodedSeqs.count == 30)
            #expect(decodedSeqs == Array(0..<30))

            let lastAudioIdx = sentFrames.lastIndex { $0.contains(#""type":"input_audio""#) }
            let finalizeIdx = sentFrames.firstIndex { $0.contains(#""type":"session.finalize""#) }
            #expect(lastAudioIdx != nil)
            #expect(finalizeIdx != nil)
            if let lastAudioIdx, let finalizeIdx {
                #expect(finalizeIdx > lastAudioIdx)
            }
        }
    }

    @Test func connectingFlushNeverAllowsFinalizeToOvertakeBufferedAudioAcross25Trials() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))

        for trial in 0..<25 {
            let createSent = OSAllocatedUnfairLock(initialState: false)
            let socket = MockWebSocketSession(sendDelay: .milliseconds(3)) { text, session in
                if text.contains("session.create") {
                    createSent.withLock { $0 = true }
                } else if text.contains("session.finalize") {
                    session.pushServerText(#"{"type":"final_transcript","transcript":"응"}"#)
                }
            }
            let transport = MockWebSocketTransport { _ in
                try? await Task.sleep(for: .milliseconds(10))
                return socket
            }
            let adapter = LiveKitSTTAdapter(
                model: "deepgram/nova-3",
                credentialStore: creds,
                transport: transport,
                timings: LiveKitSTTTimings(preFinalizeGraceSeconds: 0.02, postFinalDrainTimeoutSeconds: 0.05)
            )
            let stream = try await adapter.startStream(config: STTConfig(language: "ko"))

            for seq in 0..<10 {
                try await stream.sendAudio(Self.makeSequencedPCMChunk(seq))
            }

            for _ in 0..<50 {
                if createSent.withLock({ $0 }) { break }
                try? await Task.sleep(for: .milliseconds(2))
            }
            #expect(createSent.withLock { $0 })

            socket.pushServerText(#"{"type":"session.created","session_id":"short-\#(trial)"}"#)
            // Trigger finishAudio right in the middle of flushing the 10 buffered chunks (~30ms total flush time)
            try? await Task.sleep(for: .milliseconds(6))
            try await stream.finishAudio()

            var finalized: String?
            for await event in stream.events {
                if case .transcriptFinalized(let text) = event {
                    finalized = text
                    break
                }
            }
            #expect(finalized == "응")

            let sentFrames = socket.sentTextFrames()
            let decodedSeqs = sentFrames.compactMap { Self.decodeAudioSequenceNumber(from: $0) }
            #expect(decodedSeqs == Array(0..<10))

            let lastAudioIdx = sentFrames.lastIndex { $0.contains(#""type":"input_audio""#) }
            let finalizeIdx = sentFrames.firstIndex { $0.contains(#""type":"session.finalize""#) }
            #expect(lastAudioIdx != nil)
            #expect(finalizeIdx != nil)
            if let lastAudioIdx, let finalizeIdx {
                #expect(finalizeIdx > lastAudioIdx)
            }
        }
    }

    @Test func missingSessionCreatedAfterFinishAudioTimesOutCleanlyWithoutHanging() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))
        // Server accepts session.create but never responds with session.created.
        let socket = MockWebSocketSession()
        let transport = MockWebSocketTransport { _ in socket }
        let adapter = LiveKitSTTAdapter(
            model: "deepgram/nova-3",
            credentialStore: creds,
            transport: transport,
            timings: LiveKitSTTTimings(
                connectTimeoutSeconds: 1.0,
                sessionCreatedTimeoutSeconds: 0.15,
                finalizeTimeoutSeconds: 2.0
            )
        )

        let stream = try await adapter.startStream(config: STTConfig(language: "ko"))
        for seq in 0..<5 {
            try await stream.sendAudio(Self.makeSequencedPCMChunk(seq))
        }
        let finishStart = CFAbsoluteTimeGetCurrent()
        try await stream.finishAudio()

        var observedEvents: [STTEvent] = []
        for await event in stream.events {
            observedEvents.append(event)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - finishStart

        #expect(elapsed < 1.0)
        #expect(observedEvents.contains(.error(.connectionTimeout)))
        #expect(observedEvents.last == .closed)
        #expect(socket.currentClosedCode() == 1000)

        // Subsequent operations on the timed-out stream must remain safe no-ops.
        try await stream.sendAudio(Self.makeSequencedPCMChunk(99))
        try await stream.finishAudio()
    }

    @Test func missingSessionCreatedDuringStreamingTimesOutCleanlyWithoutFinishAudio() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))
        let socket = MockWebSocketSession()
        let transport = MockWebSocketTransport { _ in socket }
        let adapter = LiveKitSTTAdapter(
            model: "deepgram/nova-3",
            credentialStore: creds,
            transport: transport,
            timings: LiveKitSTTTimings(
                connectTimeoutSeconds: 1.0,
                sessionCreatedTimeoutSeconds: 0.15,
                finalizeTimeoutSeconds: 2.0
            )
        )

        let start = CFAbsoluteTimeGetCurrent()
        let stream = try await adapter.startStream(config: STTConfig(language: "ko"))
        try await stream.sendAudio(Self.makeSequencedPCMChunk(0))
        try await stream.sendAudio(Self.makeSequencedPCMChunk(1))

        var observedEvents: [STTEvent] = []
        for await event in stream.events {
            observedEvents.append(event)
        }
        let elapsed = CFAbsoluteTimeGetCurrent() - start

        #expect(elapsed < 1.0)
        #expect(observedEvents.contains(.error(.connectionTimeout)))
        #expect(observedEvents.last == .closed)
        #expect(socket.currentClosedCode() == 1000)
    }

    @Test func stalledSessionCreateSendTimesOutNearHandshakeDeadlineWithAndWithoutFinishAudio() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))

        // Subcase 1: Stalled session.create send (700ms) WITHOUT finishAudio() still times out near 0.15s (never 0.900s).
        do {
            let socket = MockWebSocketSession(sendDelay: .milliseconds(700))
            let transport = MockWebSocketTransport { _ in socket }
            let adapter = LiveKitSTTAdapter(
                model: "deepgram/nova-3",
                credentialStore: creds,
                transport: transport,
                timings: LiveKitSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionCreatedTimeoutSeconds: 0.15,
                    finalizeTimeoutSeconds: 2.0
                )
            )
            let start = CFAbsoluteTimeGetCurrent()
            let stream = try await adapter.startStream(config: STTConfig(language: "ko"))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(0))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(1))

            var events: [STTEvent] = []
            for await event in stream.events {
                events.append(event)
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - start

            #expect(elapsed < 0.45)
            #expect(events.count(where: { $0 == .error(.connectionTimeout) }) == 1)
            #expect(events.count(where: { $0 == .closed }) == 1)
            #expect(events.last == .closed)
            #expect(socket.currentClosedCode() == 1000)
            #expect(socket.currentCloseCount() == 1)

            // Wait past the stalled 700ms send window and ensure no trailing audio/finalize frames appear.
            try? await Task.sleep(for: .milliseconds(650))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(99))
            try await stream.finishAudio()
            let sent = socket.sentTextFrames()
            #expect(socket.currentCloseCount() == 1)
            #expect(sent.filter { $0.contains(#""type":"input_audio""#) }.isEmpty)
            #expect(sent.filter { $0.contains(#""type":"session.finalize""#) }.isEmpty)
        }

        // Subcase 2: Stalled session.create send (700ms) WITH finishAudio() times out near 0.15s cleanly.
        do {
            let socket = MockWebSocketSession(sendDelay: .milliseconds(700))
            let transport = MockWebSocketTransport { _ in socket }
            let adapter = LiveKitSTTAdapter(
                model: "deepgram/nova-3",
                credentialStore: creds,
                transport: transport,
                timings: LiveKitSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionCreatedTimeoutSeconds: 0.15,
                    finalizeTimeoutSeconds: 2.0
                )
            )
            let start = CFAbsoluteTimeGetCurrent()
            let stream = try await adapter.startStream(config: STTConfig(language: "ko"))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(0))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(1))
            try await stream.finishAudio()

            var events: [STTEvent] = []
            for await event in stream.events {
                events.append(event)
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - start

            #expect(elapsed < 0.45)
            #expect(events.count(where: { $0 == .error(.connectionTimeout) }) == 1)
            #expect(events.count(where: { $0 == .closed }) == 1)
            #expect(events.last == .closed)
            #expect(socket.currentClosedCode() == 1000)
            #expect(socket.currentCloseCount() == 1)
            let sent = socket.sentTextFrames()
            #expect(sent.filter { $0.contains(#""type":"input_audio""#) }.isEmpty)
            #expect(sent.filter { $0.contains(#""type":"session.finalize""#) }.isEmpty)
        }

        // Subcase 3: Healthy session.created arrives before 0.15s deadline -> transcription past 0.22s completes normally.
        do {
            let socket = MockWebSocketSession { text, session in
                if text.contains("session.create") {
                    session.pushServerText(#"{"type":"session.created","session_id":"ok-1"}"#)
                } else if text.contains("session.finalize") {
                    session.pushServerText(#"{"type":"final_transcript","transcript":"정상 전사"}"#)
                }
            }
            let transport = MockWebSocketTransport { _ in socket }
            let adapter = LiveKitSTTAdapter(
                model: "deepgram/nova-3",
                credentialStore: creds,
                transport: transport,
                timings: LiveKitSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionCreatedTimeoutSeconds: 0.15,
                    preFinalizeGraceSeconds: 0.02,
                    postFinalDrainTimeoutSeconds: 0.05,
                    finalizeTimeoutSeconds: 2.0
                )
            )
            let stream = try await adapter.startStream(config: STTConfig(language: "ko"))
            // Wait well beyond the 0.15s session.created watchdog before speaking and finalizing.
            try? await Task.sleep(for: .milliseconds(220))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(0))
            try await stream.finishAudio()

            var events: [STTEvent] = []
            for await event in stream.events {
                events.append(event)
            }
            #expect(events.contains(.transcriptFinalized("정상 전사")))
            #expect(events.last == .closed)
            #expect(events.filter {
                if case .error = $0 { return true }
                return false
            }.isEmpty)
        }
    }

    @Test func handshakeTimeoutAndCancelCloseSocketExactlyOnceUnderAsyncCloseAcross12Trials() async throws {
        let creds = MockCredentialStore(BYOKCredentials(livekitAPIKey: "lk_key", livekitAPISecret: "lk_secret"))

        // 12 timeout trials (6 without finishAudio, 6 with finishAudio) under async close suspension.
        for trial in 0..<12 {
            let callFinishAudio = trial >= 6
            let socket = MockWebSocketSession(
                sendDelay: .milliseconds(700),
                closeDelay: .milliseconds(100)
            )
            let transport = MockWebSocketTransport { _ in socket }
            let adapter = LiveKitSTTAdapter(
                model: "deepgram/nova-3",
                credentialStore: creds,
                transport: transport,
                timings: LiveKitSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionCreatedTimeoutSeconds: 0.15,
                    finalizeTimeoutSeconds: 2.0
                )
            )

            let start = CFAbsoluteTimeGetCurrent()
            let stream = try await adapter.startStream(config: STTConfig(language: "ko"))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(0))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(1))
            if callFinishAudio {
                try await stream.finishAudio()
            }

            var events: [STTEvent] = []
            for await event in stream.events {
                events.append(event)
            }
            let elapsed = CFAbsoluteTimeGetCurrent() - start

            #expect(elapsed < 0.50)
            #expect(events.count(where: { $0 == .error(.connectionTimeout) }) == 1)
            #expect(events.count(where: { $0 == .closed }) == 1)
            #expect(events.last == .closed)
            #expect(socket.currentClosedCode() == 1000)
            #expect(socket.currentCloseCount() == 1)

            try? await Task.sleep(for: .milliseconds(150))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(99))
            try await stream.finishAudio()
            let sent = socket.sentTextFrames()
            #expect(socket.currentCloseCount() == 1)
            #expect(sent.filter { $0.contains(#""type":"input_audio""#) }.isEmpty)
            #expect(sent.filter { $0.contains(#""type":"session.finalize""#) }.isEmpty)
        }

        // 2 explicit cancel() trials while session.create send and close() both suspend.
        for _ in 0..<2 {
            let socket = MockWebSocketSession(
                sendDelay: .milliseconds(700),
                closeDelay: .milliseconds(100)
            )
            let transport = MockWebSocketTransport { _ in socket }
            let adapter = LiveKitSTTAdapter(
                model: "deepgram/nova-3",
                credentialStore: creds,
                transport: transport,
                timings: LiveKitSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionCreatedTimeoutSeconds: 1.0,
                    finalizeTimeoutSeconds: 2.0
                )
            )

            let stream = try await adapter.startStream(config: STTConfig(language: "ko"))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(0))
            try? await Task.sleep(for: .milliseconds(20))
            await stream.cancel()

            var events: [STTEvent] = []
            for await event in stream.events {
                events.append(event)
            }

            #expect(socket.currentCloseCount() == 1)
            #expect(events.count(where: { $0 == .closed }) == 1)
            #expect(events.last == .closed)
            #expect(events.filter {
                if case .error = $0 { return true }
                return false
            }.isEmpty)

            try? await Task.sleep(for: .milliseconds(150))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(99))
            try await stream.finishAudio()
            let sent = socket.sentTextFrames()
            #expect(socket.currentCloseCount() == 1)
            #expect(sent.filter { $0.contains(#""type":"input_audio""#) }.isEmpty)
            #expect(sent.filter { $0.contains(#""type":"session.finalize""#) }.isEmpty)
        }

        // Healthy handshake control with async close delay completes cleanly with a single close.
        do {
            let socket = MockWebSocketSession(closeDelay: .milliseconds(50)) { text, session in
                if text.contains("session.create") {
                    session.pushServerText(#"{"type":"session.created","session_id":"ok-async-close"}"#)
                } else if text.contains("session.finalize") {
                    session.pushServerText(#"{"type":"final_transcript","transcript":"정상 완료"}"#)
                }
            }
            let transport = MockWebSocketTransport { _ in socket }
            let adapter = LiveKitSTTAdapter(
                model: "deepgram/nova-3",
                credentialStore: creds,
                transport: transport,
                timings: LiveKitSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionCreatedTimeoutSeconds: 0.15,
                    preFinalizeGraceSeconds: 0.02,
                    postFinalDrainTimeoutSeconds: 0.05,
                    finalizeTimeoutSeconds: 2.0
                )
            )
            let stream = try await adapter.startStream(config: STTConfig(language: "ko"))
            try? await Task.sleep(for: .milliseconds(220))
            try await stream.sendAudio(Self.makeSequencedPCMChunk(0))
            try await stream.finishAudio()

            var events: [STTEvent] = []
            for await event in stream.events {
                events.append(event)
            }
            #expect(events.contains(.transcriptFinalized("정상 완료")))
            #expect(events.last == .closed)
            #expect(events.filter {
                if case .error = $0 { return true }
                return false
            }.isEmpty)
            #expect(socket.currentCloseCount() == 1)
        }
    }
}
