import Foundation
import Testing
@testable import VoiceDraftCore

private actor CartesiaMockCredStore: CredentialStore {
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

private final class CartesiaMockSocket: WebSocketSession, @unchecked Sendable {
    enum OutboundFrame: Equatable, Sendable {
        case message(WebSocketMessage)
        case ping
    }

    private let lock = NSLock()
    private let incomingStream: AsyncStream<WebSocketMessage>
    private let incomingContinuation: AsyncStream<WebSocketMessage>.Continuation
    private var incomingIterator: AsyncStream<WebSocketMessage>.AsyncIterator?

    var sentMessages: [WebSocketMessage] = []
    var sentFrames: [OutboundFrame] = []
    var pingCount = 0
    var cutoffIndex: Int?
    var closeCount = 0
    var stallOnFinalizeSend = false
    var stallOnCloseSend = false
    var autoReplyOnFinalize: [WebSocketMessage] = []
    private var finalizedOnce = false

    init() {
        var cont: AsyncStream<WebSocketMessage>.Continuation!
        incomingStream = AsyncStream<WebSocketMessage> { cont = $0 }
        incomingContinuation = cont
    }

    func pushServer(_ message: WebSocketMessage) {
        incomingContinuation.yield(message)
    }

    func markCutoff() {
        lock.withLock {
            cutoffIndex = sentFrames.count
        }
    }

    func framesSentAfterCutoff() -> [OutboundFrame] {
        lock.withLock {
            guard let cutoffIndex else { return [] }
            return Array(sentFrames.dropFirst(cutoffIndex))
        }
    }

    func send(_ message: WebSocketMessage) async throws {
        var isFinalize = false
        var isClose = false
        var shouldStallFinalize = false
        var shouldStallClose = false
        var replies: [WebSocketMessage] = []

        lock.withLock {
            sentMessages.append(message)
            sentFrames.append(.message(message))
            if case .text(let json) = message,
               let data = json.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let type = obj["type"] as? String {
                if type == "finalize" {
                    isFinalize = true
                    shouldStallFinalize = stallOnFinalizeSend
                    if !finalizedOnce {
                        finalizedOnce = true
                        replies = autoReplyOnFinalize
                    }
                } else if type == "close" {
                    isClose = true
                    shouldStallClose = stallOnCloseSend
                }
            }
        }

        if isFinalize && shouldStallFinalize {
            try await Task.sleep(for: .seconds(5))
        }
        if isClose && shouldStallClose {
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

    func sendPing() async throws {
        lock.withLock {
            pingCount += 1
            sentFrames.append(.ping)
        }
    }

    func snapshotPingCount() -> Int {
        lock.withLock { pingCount }
    }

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

private final class CartesiaMockWSTransport: WebSocketTransport, @unchecked Sendable {
    private let lock = NSLock()
    var recordedRequests: [URLRequest] = []
    private let nextSocket: @Sendable (URLRequest) async throws -> CartesiaMockSocket

    init(nextSocket: @escaping @Sendable (URLRequest) async throws -> CartesiaMockSocket) {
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

private actor CartesiaMockHTTPTransport: HTTPDataTransport {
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

@Suite struct CartesiaDirectSTTTests {
    @Test func wireProtocolSendsBinaryPCM16JSONFinalizeAndConcatenatesNonStrippedDeltas() async throws {
        let credStore = CartesiaMockCredStore(credentials: BYOKCredentials(cartesiaAPIKey: "car-secret"))
        let socket = CartesiaMockSocket()
        socket.autoReplyOnFinalize = [
            .text(#"{"type":"transcript","is_final":true,"text":" 안녕하세요."}"#),
            .text(#"{"type":"transcript","is_final":true,"text":" 보이스 드래프트 API 테스트입니다."}"#),
            .text(#"{"type":"flush_done","is_final":false}"#)
        ]
        let wsTransport = CartesiaMockWSTransport { _ in socket }
        let adapter = CartesiaDirectSTTAdapter(
            credentialStore: credStore,
            wsTransport: wsTransport,
            timings: CartesiaDirectSTTTimings(postFinalDrainTimeoutSeconds: 0.04)
        )

        let session = try await adapter.startStream(config: STTConfig(language: "multi"))
        let audio = Data(repeating: 0x22, count: 6_400)
        try await session.sendAudio(audio)
        try await session.finishAudio()

        var finalized: String?
        var rawFinals: [String] = []
        for await event in session.events {
            switch event {
            case .final(let seg): rawFinals.append(seg)
            case .transcriptFinalized(let finalText): finalized = finalText
            default: break
            }
        }

        let req = try #require(wsTransport.requests().first)
        let urlStr = try #require(req.url?.absoluteString)
        #expect(urlStr.contains("wss://api.cartesia.ai/stt/websocket"))
        #expect(urlStr.contains("model=ink-whisper"))
        #expect(urlStr.contains("encoding=pcm_s16le"))
        #expect(urlStr.contains("sample_rate=16000"))
        #expect(urlStr.contains("language=ko"))
        #expect(urlStr.contains("cartesia_version=2026-08-14"))
        #expect(req.value(forHTTPHeaderField: "X-API-Key") == "car-secret")
        #expect(req.value(forHTTPHeaderField: "Cartesia-Version") == "2026-08-14")

        #expect(rawFinals == [" 안녕하세요.", " 보이스 드래프트 API 테스트입니다."])
        #expect(CartesiaDirectSTTAdapter.concatenateFinalDeltas(rawFinals) == " 안녕하세요. 보이스 드래프트 API 테스트입니다.")
        #expect(finalized == "안녕하세요. 보이스 드래프트 API 테스트입니다.")

        let sent = socket.snapshotSent()
        let binaryFrames = sent.filter { if case .data = $0 { return true }; return false }
        let textFrames = sent.compactMap { msg -> String? in
            if case .text(let s) = msg { return s }
            return nil
        }
        #expect(binaryFrames.count == 2)
        #expect(textFrames.contains(#"{"type":"finalize"}"#))
        #expect(textFrames.contains(#"{"type":"close"}"#))
    }

    @Test func ink2ModelIsHardBlockedAcrossStreamBatchAndWireHelpers() async throws {
        let credStore = CartesiaMockCredStore(credentials: BYOKCredentials(cartesiaAPIKey: "car-secret"))
        let wsTransport = CartesiaMockWSTransport { _ in CartesiaMockSocket() }
        let httpTransport = CartesiaMockHTTPTransport { req in
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(), resp)
        }
        let adapter = CartesiaDirectSTTAdapter(
            model: "ink-2",
            credentialStore: credStore,
            wsTransport: wsTransport,
            httpTransport: httpTransport
        )

        do {
            _ = try await adapter.startStream(config: STTConfig())
            Issue.record("Expected modelDenied")
        } catch let error as STTProviderError {
            #expect(error == .modelDenied("ink-2"))
        }
        do {
            _ = try await adapter.transcribeBatch(
                wavURL: FileManager.default.temporaryDirectory.appendingPathComponent("missing.wav"),
                config: STTConfig()
            )
            Issue.record("Expected modelDenied")
        } catch let error as STTProviderError {
            #expect(error == .modelDenied("ink-2"))
        }
        #expect(wsTransport.requests().isEmpty)
        #expect(await httpTransport.requests().isEmpty)
    }

    @Test func batchMultipartAndErrorDisablementFor401_403_404AndModelNotFound() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Car-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RecoveryAudioStore(baseDirectory: dir)
        let writer = try store.beginWriter(operationID: UUID())
        let samples = [Float](repeating: 0.05, count: 320)
        _ = try samples.withUnsafeBufferPointer { try writer.appendFloat32Samples($0) }
        let receipt = try writer.finish()

        let credStore = CartesiaMockCredStore(credentials: BYOKCredentials(cartesiaAPIKey: "car-batch-key"))
        let okHTTP = CartesiaMockHTTPTransport { req in
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            let payload = #"{"type":"transcript","text":"카테시아 직접 배치 결과","language":"ko","duration":1.5,"words":[{"word":"카테시아","start":0.0,"end":0.4}]}"#
            return (Data(payload.utf8), resp)
        }
        let adapter = CartesiaDirectSTTAdapter(credentialStore: credStore, httpTransport: okHTTP)
        let result = try await adapter.transcribeBatch(wavURL: receipt.url, config: STTConfig(language: "ko"))
        #expect(result.text == "카테시아 직접 배치 결과")
        #expect(result.segments.count == 1)

        let req = try #require(await okHTTP.requests().first)
        #expect(req.url?.absoluteString == "https://api.cartesia.ai/stt")
        #expect(req.value(forHTTPHeaderField: "Authorization") == "Bearer car-batch-key")
        #expect(req.value(forHTTPHeaderField: "Cartesia-Version") == "2026-08-14")
        let bodyText = String(decoding: try #require(req.httpBody), as: UTF8.self)
        #expect(bodyText.contains("ink-whisper"))
        #expect(bodyText.contains("timestamp_granularities[]"))

        for status in [401, 403, 404] {
            let health = STTProviderHealthRegistry()
            let errHTTP = CartesiaMockHTTPTransport { r in
                (Data("err".utf8), HTTPURLResponse(url: try #require(r.url), statusCode: status, httpVersion: nil, headerFields: nil)!)
            }
            let errAdapter = CartesiaDirectSTTAdapter(credentialStore: credStore, httpTransport: errHTTP, healthRegistry: health)
            do {
                _ = try await errAdapter.transcribeBatch(wavURL: receipt.url, config: STTConfig())
                Issue.record("Expected HTTP \(status)")
            } catch let error as STTProviderError {
                #expect(error == .httpStatus(status))
            }
            #expect(await health.isDisabled(.cartesiaDirect) == true)
        }

        // WS model_not_found error disables cartesiaDirect.
        let wsHealth = STTProviderHealthRegistry()
        let errSocket = CartesiaMockSocket()
        let wsTransport = CartesiaMockWSTransport { _ in
            errSocket.pushServer(.text(#"{"type":"error","status_code":400,"error_code":"model_not_found","message":"Invalid model"}"#))
            return errSocket
        }
        let wsAdapter = CartesiaDirectSTTAdapter(credentialStore: credStore, wsTransport: wsTransport, healthRegistry: wsHealth)
        let session = try await wsAdapter.startStream(config: STTConfig())
        for await _ in session.events {}
        #expect(await wsHealth.isDisabled(.cartesiaDirect) == true)
    }

    @Test func singleCloseConnectFinalizeAndHangingCloseTimeoutAcross12AsyncTrials() async throws {
        let credStore = CartesiaMockCredStore(credentials: BYOKCredentials(cartesiaAPIKey: "car-stress"))
        for trial in 0..<12 {
            let socket = CartesiaMockSocket()
            socket.stallOnFinalizeSend = (trial % 3 == 1)
            socket.stallOnCloseSend = (trial % 3 == 2)
            let wsTransport = CartesiaMockWSTransport { _ in
                if trial % 4 == 0 {
                    try await Task.sleep(for: .milliseconds(250))
                }
                return socket
            }
            let adapter = CartesiaDirectSTTAdapter(
                credentialStore: credStore,
                wsTransport: wsTransport,
                timings: CartesiaDirectSTTTimings(
                    connectTimeoutSeconds: 0.08,
                    finalizeTimeoutSeconds: 0.08,
                    postFinalDrainTimeoutSeconds: 0.04
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            try? await session.sendAudio(Data(repeating: 0x09, count: 3_200))

            await withTaskGroup(of: Void.self) { group in
                group.addTask { try? await session.finishAudio() }
                group.addTask {
                    try? await Task.sleep(for: .milliseconds(trial % 2 == 0 ? 15 : 95))
                    await session.cancel()
                }
            }
            for await _ in session.events {}
            #expect(socket.snapshotCloseCount() <= 1)
        }
    }

    @Test func fifoBinaryAudioPrecedesFinalizeAcross15TrialsDuringConnecting() async throws {
        let credStore = CartesiaMockCredStore(credentials: BYOKCredentials(cartesiaAPIKey: "car-fifo"))
        for _ in 0..<15 {
            let socket = CartesiaMockSocket()
            socket.autoReplyOnFinalize = [
                .text(#"{"type":"transcript","is_final":true,"text":" 순차 완료"}"#),
                .text(#"{"type":"flush_done","is_final":false}"#)
            ]
            let gate = AsyncStream<Void>.makeStream()
            let wsTransport = CartesiaMockWSTransport { _ in
                for await _ in gate.stream { break }
                return socket
            }
            let adapter = CartesiaDirectSTTAdapter(
                credentialStore: credStore,
                wsTransport: wsTransport,
                timings: CartesiaDirectSTTTimings(
                    connectTimeoutSeconds: 0.5,
                    finalizeTimeoutSeconds: 0.3,
                    postFinalDrainTimeoutSeconds: 0.03
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            for idx in UInt8(1)...UInt8(4) {
                try await session.sendAudio(Data(repeating: idx, count: 3_200))
            }

            let finishTask = Task { try await session.finishAudio() }
            try await Task.sleep(for: .milliseconds(10))
            gate.continuation.yield(())
            gate.continuation.finish()
            try await finishTask.value
            for await _ in session.events {}

            let sent = socket.snapshotSent()
            let binaryIndex = sent.enumerated().compactMap { index, item -> (Int, Data)? in
                if case .data(let d) = item { return (index, d) }
                return nil
            }
            let finalizeIndex = sent.firstIndex {
                if case .text(let t) = $0 { return t == #"{"type":"finalize"}"# }
                return false
            }
            #expect(binaryIndex.count == 4)
            let finIdx = try #require(finalizeIndex)
            for idx in 0..<4 {
                #expect(binaryIndex[idx].1 == Data(repeating: UInt8(idx + 1), count: 3_200))
                #expect(binaryIndex[idx].0 < finIdx)
            }
        }
    }

    @Test func cartesiaInk2PrefixedStringAndWireHelpersAreHardBlocked() async throws {
        let credStore = CartesiaMockCredStore(credentials: BYOKCredentials(cartesiaAPIKey: "car-secret"))
        let wsTransport = CartesiaMockWSTransport { _ in CartesiaMockSocket() }
        let httpTransport = CartesiaMockHTTPTransport { req in
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(), resp)
        }
        let blockedModel = "cartesia/ink-2"
        let adapter = CartesiaDirectSTTAdapter(
            model: blockedModel,
            credentialStore: credStore,
            wsTransport: wsTransport,
            httpTransport: httpTransport
        )

        #expect(throws: STTProviderError.modelDenied(blockedModel)) {
            _ = try CartesiaDirectSTTAdapter.makeWebSocketURL(model: blockedModel, config: STTConfig())
        }
        #expect(throws: STTProviderError.modelDenied(blockedModel)) {
            _ = try CartesiaDirectSTTAdapter.makeBatchMultipartBody(
                wavData: Data([0x01, 0x02]),
                model: blockedModel,
                language: "ko",
                boundary: "b"
            )
        }
        do {
            _ = try await adapter.startStream(config: STTConfig())
            Issue.record("Expected modelDenied")
        } catch let error as STTProviderError {
            #expect(error == .modelDenied(blockedModel))
        }
        do {
            _ = try await adapter.transcribeBatch(
                wavURL: FileManager.default.temporaryDirectory.appendingPathComponent("missing.wav"),
                config: STTConfig()
            )
            Issue.record("Expected modelDenied")
        } catch let error as STTProviderError {
            #expect(error == .modelDenied(blockedModel))
        }
        #expect(wsTransport.requests().isEmpty)
        #expect(await httpTransport.requests().isEmpty)
    }

    @Test func localOnlyCutoffMissingCredentialsAndExplicitLanguageHandling() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-CarCutoff-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let emptyStore = CartesiaMockCredStore(credentials: BYOKCredentials())
        let wsTransport = CartesiaMockWSTransport { _ in CartesiaMockSocket() }
        let httpTransport = CartesiaMockHTTPTransport { req in
            (Data(), HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }

        // Missing BYOK credentials fail closed before any WS or HTTP call.
        let missingCredAdapter = CartesiaDirectSTTAdapter(
            credentialStore: emptyStore,
            wsTransport: wsTransport,
            httpTransport: httpTransport
        )
        do {
            _ = try await missingCredAdapter.startStream(config: STTConfig())
            Issue.record("Expected missingCredentials")
        } catch let error as STTProviderError {
            #expect(error == .missingCredentials)
        }
        do {
            _ = try await missingCredAdapter.transcribeBatch(wavURL: dir.appendingPathComponent("unused.wav"), config: STTConfig())
            Issue.record("Expected missingCredentials")
        } catch let error as STTProviderError {
            #expect(error == .missingCredentials)
        }

        // Blocked CloudEgressGate cuts off pre-stream, batch, and mid-stream sendAudio cleanly.
        let credStore = CartesiaMockCredStore(credentials: BYOKCredentials(cartesiaAPIKey: "car-key"))
        let adapter = CartesiaDirectSTTAdapter(
            credentialStore: credStore,
            wsTransport: wsTransport,
            httpTransport: httpTransport
        )
        let preBlockedGate = CloudEgressGate(allowed: false)
        try await CloudRequestPolicy.$current.withValue(CloudRequestGuards(cloudGate: preBlockedGate)) {
            do {
                _ = try await adapter.startStream(config: STTConfig())
                Issue.record("Expected localOnlyBlocked")
            } catch let error as STTProviderError {
                #expect(error == .localOnlyBlocked)
            }
            do {
                _ = try await adapter.transcribeBatch(wavURL: dir.appendingPathComponent("unused.wav"), config: STTConfig())
                Issue.record("Expected localOnlyBlocked")
            } catch let error as STTProviderError {
                #expect(error == .localOnlyBlocked)
            }
        }
        #expect(wsTransport.requests().isEmpty)
        #expect(await httpTransport.requests().isEmpty)

        // Mid-stream gate flip blocks subsequent sendAudio synchronously.
        let liveGate = CloudEgressGate(allowed: true)
        let midSocket = CartesiaMockSocket()
        let midWSTransport = CartesiaMockWSTransport { _ in midSocket }
        let midAdapter = CartesiaDirectSTTAdapter(credentialStore: credStore, wsTransport: midWSTransport)
        let session = try await CloudRequestPolicy.$current.withValue(CloudRequestGuards(cloudGate: liveGate)) {
            try await midAdapter.startStream(config: STTConfig(language: "en"))
        }
        for _ in 0..<20 where midWSTransport.requests().isEmpty {
            try await Task.sleep(for: .milliseconds(5))
        }
        let firstURL = try #require(midWSTransport.requests().first?.url?.absoluteString)
        #expect(firstURL.contains("language=en"))
        #expect(CartesiaDirectSTTAdapter.resolvedLanguage(from: STTConfig(language: "multi")) == "ko")

        liveGate.block()
        do {
            try await session.sendAudio(Data(repeating: 0x01, count: 3_200))
            Issue.record("Expected mid-stream localOnlyBlocked")
        } catch let error as STTProviderError {
            #expect(error == .localOnlyBlocked)
        }
        var terminalErrors: [STTProviderError] = []
        for await event in session.events {
            if case .error(let err) = event {
                terminalErrors.append(err)
            }
        }
        #expect(terminalErrors.contains(.localOnlyBlocked))
    }

    @Test func midSessionLocalOnlyCutoffEmitsZeroKeepaliveCloseOrQueuedFramesWhileClosingTransportLocally() async throws {
        let credStore = CartesiaMockCredStore(credentials: BYOKCredentials(cartesiaAPIKey: "car-cutoff-sync"))

        // 1. Open session -> flip liveGate -> immediate cancel() must send 0 {"type":"close"} frames while still closing socket locally.
        do {
            let liveGate = CloudEgressGate(allowed: true)
            let socket = CartesiaMockSocket()
            let wsTransport = CartesiaMockWSTransport { _ in socket }
            let adapter = CartesiaDirectSTTAdapter(
                credentialStore: credStore,
                wsTransport: wsTransport,
                timings: CartesiaDirectSTTTimings(pingIntervalSeconds: 0.02, postFinalDrainTimeoutSeconds: 0.03)
            )
            let session = try await CloudRequestPolicy.$current.withValue(CloudRequestGuards(cloudGate: liveGate)) {
                try await adapter.startStream(config: STTConfig())
            }
            var iterator = session.events.makeAsyncIterator()
            try await session.sendAudio(Data(repeating: 0x11, count: 3_200))
            // Wait until first audio chunk is drained so socket is actively open in ready state.
            while let event = await iterator.next() {
                if case .audioAccepted = event { break }
            }

            // Flip Local-Only gate and mark cutoff synchronously BEFORE cancel().
            liveGate.block()
            socket.markCutoff()
            await session.cancel()
            while await iterator.next() != nil {}

            #expect(socket.framesSentAfterCutoff().isEmpty, "Zero app-protocol frames (including close) may be sent after Local-Only cutoff")
            #expect(socket.snapshotCloseCount() == 1, "Local transport teardown must still close the socket")
        }

        // 2. Keepalive ping loop must obey the synchronous egress boundary (0 pings after block).
        do {
            let liveGate = CloudEgressGate(allowed: true)
            let socket = CartesiaMockSocket()
            let wsTransport = CartesiaMockWSTransport { _ in socket }
            let adapter = CartesiaDirectSTTAdapter(
                credentialStore: credStore,
                wsTransport: wsTransport,
                timings: CartesiaDirectSTTTimings(pingIntervalSeconds: 0.02, postFinalDrainTimeoutSeconds: 0.03)
            )
            let session = try await CloudRequestPolicy.$current.withValue(CloudRequestGuards(cloudGate: liveGate)) {
                try await adapter.startStream(config: STTConfig())
            }
            var iterator = session.events.makeAsyncIterator()
            try await session.sendAudio(Data(repeating: 0x22, count: 3_200))
            while let event = await iterator.next() {
                if case .audioAccepted = event { break }
            }

            // Allow at least one keepalive ping while gate is still allowed, then block and verify 0 pings afterwards.
            for _ in 0..<25 where socket.snapshotPingCount() == 0 {
                try await Task.sleep(for: .milliseconds(10))
            }
            #expect(socket.snapshotPingCount() >= 1, "Keepalive ping should fire on configured short interval before cutoff")

            liveGate.block()
            socket.markCutoff()
            try await Task.sleep(for: .milliseconds(80))
            while await iterator.next() != nil {}

            #expect(socket.framesSentAfterCutoff().isEmpty, "Keepalive ping loop must send 0 pings after Local-Only cutoff")
            #expect(socket.snapshotCloseCount() == 1)
        }

        // 3. flush_done / post-final drain transition after gate block must send 0 {"type":"close"} frames.
        do {
            let liveGate = CloudEgressGate(allowed: true)
            let socket = CartesiaMockSocket()
            let wsTransport = CartesiaMockWSTransport { _ in socket }
            let adapter = CartesiaDirectSTTAdapter(
                credentialStore: credStore,
                wsTransport: wsTransport,
                timings: CartesiaDirectSTTTimings(pingIntervalSeconds: 10.0, postFinalDrainTimeoutSeconds: 0.03)
            )
            let session = try await CloudRequestPolicy.$current.withValue(CloudRequestGuards(cloudGate: liveGate)) {
                try await adapter.startStream(config: STTConfig())
            }
            try await session.sendAudio(Data(repeating: 0x33, count: 3_200))
            try await session.finishAudio()
            for _ in 0..<40 {
                let sent = socket.snapshotSent()
                if sent.contains(.text(#"{"type":"finalize"}"#)) { break }
                try await Task.sleep(for: .milliseconds(5))
            }

            socket.pushServer(.text(#"{"type":"transcript","is_final":true,"text":" 완료"}"#))
            try await Task.sleep(for: .milliseconds(10))
            liveGate.block()
            socket.markCutoff()
            socket.pushServer(.text(#"{"type":"flush_done","is_final":false}"#))
            for await _ in session.events {}

            #expect(socket.framesSentAfterCutoff().isEmpty, "flush_done drain close must send 0 frames after Local-Only cutoff")
            #expect(socket.snapshotCloseCount() == 1)
        }

        // 4. Queued connecting audio & finishAudio must send 0 frames if gate blocks right as connect completes.
        do {
            let liveGate = CloudEgressGate(allowed: true)
            let socket = CartesiaMockSocket()
            let gate = AsyncStream<Void>.makeStream()
            let wsTransport = CartesiaMockWSTransport { _ in
                for await _ in gate.stream { break }
                return socket
            }
            let adapter = CartesiaDirectSTTAdapter(
                credentialStore: credStore,
                wsTransport: wsTransport,
                timings: CartesiaDirectSTTTimings(connectTimeoutSeconds: 0.5, pingIntervalSeconds: 0.02)
            )
            let session = try await CloudRequestPolicy.$current.withValue(CloudRequestGuards(cloudGate: liveGate)) {
                try await adapter.startStream(config: STTConfig())
            }
            try await session.sendAudio(Data(repeating: 0x44, count: 3_200))
            let finishTask = Task { try await session.finishAudio() }
            try await Task.sleep(for: .milliseconds(10))

            liveGate.block()
            socket.markCutoff()
            gate.continuation.yield(())
            gate.continuation.finish()
            try? await finishTask.value

            var errors: [STTProviderError] = []
            for await event in session.events {
                if case .error(let err) = event { errors.append(err) }
            }
            #expect(errors.contains(.localOnlyBlocked))
            #expect(socket.framesSentAfterCutoff().isEmpty)
            #expect(socket.snapshotCloseCount() == 1)
        }
    }
}
