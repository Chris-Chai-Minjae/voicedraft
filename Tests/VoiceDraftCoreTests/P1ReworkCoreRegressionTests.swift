import Darwin
import Foundation
import os
import Testing
@testable import VoiceDraftCore

// MARK: - Deterministic Mocks

private actor ReworkMockCredStore: CredentialStore {
    var credentials: BYOKCredentials
    var loadDelay: Duration?

    init(
        credentials: BYOKCredentials = BYOKCredentials(
            livekitURL: "wss://voicedraft.livekit.cloud",
            livekitAPIKey: "synthetic-lk-key",
            livekitAPISecret: "synthetic-lk-secret",
            elevenLabsAPIKey: "synthetic-el-token",
            cartesiaAPIKey: "synthetic-car-token"
        ),
        loadDelay: Duration? = nil
    ) {
        self.credentials = credentials
        self.loadDelay = loadDelay
    }

    func load() async throws -> BYOKCredentials {
        if let loadDelay {
            try await Task.sleep(for: loadDelay)
        }
        return credentials
    }

    func save(_ credentials: BYOKCredentials) async throws { self.credentials = credentials }
    func deleteAll() async throws { credentials = BYOKCredentials() }
    func clearMemoryCache() async {}
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { credentials.isConfigured(slot) }
}

private final class StallingMockWebSocket: WebSocketSession, @unchecked Sendable {
    enum WriteMode: Sendable {
        case normal
        case stallAudioIgnoringCancellation(Duration)
        case stallFinalizeIgnoringCancellation(Duration)
        case stallCloseIgnoringCancellation(Duration)
    }

    private let lock = NSLock()
    private let incomingStream: AsyncStream<WebSocketMessage>
    private let incomingContinuation: AsyncStream<WebSocketMessage>.Continuation
    private var incomingIterator: AsyncStream<WebSocketMessage>.AsyncIterator?

    private let writeMode: WriteMode
    private let closeDelay: Duration?
    private var sentMessages: [WebSocketMessage] = []
    private var postCloseAudioWrites = 0
    private var closeCount = 0
    private var closedFlag = false
    private var firstAudioStalled = false
    private var autoReplyOnFinalize: [WebSocketMessage] = []
    private var finalizedOnce = false

    init(
        writeMode: WriteMode = .normal,
        autoReplyOnFinalize: [WebSocketMessage] = [],
        closeDelay: Duration? = nil
    ) {
        self.writeMode = writeMode
        self.autoReplyOnFinalize = autoReplyOnFinalize
        self.closeDelay = closeDelay
        var cont: AsyncStream<WebSocketMessage>.Continuation!
        self.incomingStream = AsyncStream<WebSocketMessage> { cont = $0 }
        self.incomingContinuation = cont
    }

    func pushServer(_ message: WebSocketMessage) {
        incomingContinuation.yield(message)
    }

    func send(_ message: WebSocketMessage) async throws {
        var stallDuration: Duration?
        var replies: [WebSocketMessage] = []

        let isAudioFrame: Bool
        let isFinalizeFrame: Bool
        let isCloseFrame: Bool

        switch message {
        case .data:
            isAudioFrame = true
            isFinalizeFrame = false
            isCloseFrame = false
        case .text(let json):
            if let data = json.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                if (obj["commit"] as? Bool) == true {
                    isAudioFrame = false
                    isFinalizeFrame = true
                    isCloseFrame = false
                } else if (obj["message_type"] as? String) == "input_audio_chunk" {
                    isAudioFrame = true
                    isFinalizeFrame = false
                    isCloseFrame = false
                } else if let t = obj["type"] as? String {
                    isAudioFrame = false
                    isFinalizeFrame = (t == "finalize")
                    isCloseFrame = (t == "close")
                } else {
                    isAudioFrame = false
                    isFinalizeFrame = false
                    isCloseFrame = false
                }
            } else {
                isAudioFrame = false
                isFinalizeFrame = false
                isCloseFrame = false
            }
        }

        lock.withLock {
            if closedFlag && isAudioFrame {
                postCloseAudioWrites += 1
            }
            sentMessages.append(message)
            switch writeMode {
            case .normal:
                break
            case .stallAudioIgnoringCancellation(let dur):
                if isAudioFrame && !firstAudioStalled {
                    firstAudioStalled = true
                    stallDuration = dur
                }
            case .stallFinalizeIgnoringCancellation(let dur):
                if isFinalizeFrame {
                    stallDuration = dur
                }
            case .stallCloseIgnoringCancellation(let dur):
                if isCloseFrame {
                    stallDuration = dur
                }
            }
            if isFinalizeFrame && stallDuration == nil && !finalizedOnce {
                finalizedOnce = true
                replies = autoReplyOnFinalize
            }
        }

        if let stallDuration {
            // Deliberately ignore Task cancellation using a detached sleep bridged by unchecked continuation.
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                Task.detached {
                    try? await Task.sleep(for: stallDuration)
                    cont.resume()
                }
            }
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
            closedFlag = true
            closeCount += 1
        }
        incomingContinuation.finish()
        if let closeDelay {
            try? await Task.sleep(for: closeDelay)
        }
    }

    func snapshotSent() -> [WebSocketMessage] { lock.withLock { sentMessages } }
    func snapshotCloseCount() -> Int { lock.withLock { closeCount } }
    func snapshotPostCloseAudioWrites() -> Int { lock.withLock { postCloseAudioWrites } }
}

private final class ReworkMockWSTransport: WebSocketTransport, @unchecked Sendable {
    private let factory: @Sendable (URLRequest) async throws -> any WebSocketSession

    init(factory: @escaping @Sendable (URLRequest) async throws -> any WebSocketSession) {
        self.factory = factory
    }

    func connect(request: URLRequest) async throws -> any WebSocketSession {
        try await factory(request)
    }
}

private actor ReworkMockHTTPTransport: HTTPDataTransport {
    private(set) var requests: [URLRequest] = []
    private let handler: @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)

    init(handler: @escaping @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        return try await handler(request)
    }

    func snapshotRequests() -> [URLRequest] { requests }
}

private struct NoOpHTTPTransport: HTTPDataTransport {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        throw STTProviderError.transportDropped
    }
}

// MARK: - Core Regression Suite

@Suite struct P1ReworkCoreRegressionTests {

    // MARK: P1-M1: Bounded Transport / Finalize / Close Caps & 20-Trial FIFO Stress

    @Test func elevenLabsStalledFirstAudioAndFinalizeRespectCapAndSingleClose() async throws {
        let credStore = ReworkMockCredStore()

        // 1. Stalled first audio write (650ms cancellation-ignoring) with 100ms finalize cap;
        //    must also refuse to emit pre-existing committed text when finalize frame was never sent.
        let socket1 = StallingMockWebSocket(writeMode: .stallAudioIgnoringCancellation(.milliseconds(650)))
        let transport1 = ReworkMockWSTransport { _ in
            socket1.pushServer(.text(#"{"message_type":"session_started"}"#))
            socket1.pushServer(.text(#"{"message_type":"committed_transcript","text":"불완전 선행문"}"#))
            return socket1
        }
        let adapter1 = ElevenLabsSTTAdapter(
            credentialStore: credStore,
            wsTransport: transport1,
            httpTransport: NoOpHTTPTransport(),
            timings: ElevenLabsSTTTimings(
                connectTimeoutSeconds: 0.5,
                sessionStartedTimeoutSeconds: 0.5,
                finalizeTimeoutSeconds: 0.1,
                postFinalDrainTimeoutSeconds: 0.03
            )
        )
        let session1 = try await adapter1.startStream(config: STTConfig())
        try await Task.sleep(for: .milliseconds(20))
        try await session1.sendAudio(Data(repeating: 0x11, count: 3_200))

        let start1 = ContinuousClock.now
        try await session1.finishAudio()
        var events1: [STTEvent] = []
        for await ev in session1.events {
            events1.append(ev)
        }
        let elapsed1 = ContinuousClock.now - start1

        #expect(elapsed1 < .milliseconds(450))
        #expect(events1.contains(.error(.finalizeTimeout)))
        #expect(!events1.contains(where: { if case .transcriptFinalized = $0 { return true }; return false }))
        #expect(socket1.snapshotCloseCount() == 1)
        #expect(socket1.snapshotPostCloseAudioWrites() == 0)

        // 2. Stalled finalize write (650ms cancellation-ignoring) with 100ms finalize cap.
        let socket2 = StallingMockWebSocket(writeMode: .stallFinalizeIgnoringCancellation(.milliseconds(650)))
        let transport2 = ReworkMockWSTransport { _ in
            socket2.pushServer(.text(#"{"message_type":"session_started"}"#))
            return socket2
        }
        let adapter2 = ElevenLabsSTTAdapter(
            credentialStore: credStore,
            wsTransport: transport2,
            httpTransport: NoOpHTTPTransport(),
            timings: ElevenLabsSTTTimings(
                finalizeTimeoutSeconds: 0.1,
                postFinalDrainTimeoutSeconds: 0.03
            )
        )
        let session2 = try await adapter2.startStream(config: STTConfig())
        try await Task.sleep(for: .milliseconds(20))
        try await session2.sendAudio(Data(repeating: 0x22, count: 3_200))
        try await Task.sleep(for: .milliseconds(20))

        let start2 = ContinuousClock.now
        try await session2.finishAudio()
        var events2: [STTEvent] = []
        for await ev in session2.events {
            events2.append(ev)
        }
        let elapsed2 = ContinuousClock.now - start2

        #expect(elapsed2 < .milliseconds(450))
        #expect(events2.contains(.error(.finalizeTimeout)))
        #expect(socket2.snapshotCloseCount() == 1)
        #expect(socket2.snapshotPostCloseAudioWrites() == 0)
    }

    @Test func cartesiaStalledAudioFinalizeAndCloseFrameRespectBoundsAndSingleClose() async throws {
        let credStore = ReworkMockCredStore()

        // 1. Stalled first audio write (650ms) with 100ms finalize cap.
        let socketAudio = StallingMockWebSocket(writeMode: .stallAudioIgnoringCancellation(.milliseconds(650)))
        let adapterAudio = CartesiaDirectSTTAdapter(
            credentialStore: credStore,
            wsTransport: ReworkMockWSTransport { _ in socketAudio },
            httpTransport: NoOpHTTPTransport(),
            timings: CartesiaDirectSTTTimings(
                connectTimeoutSeconds: 0.5,
                finalizeTimeoutSeconds: 0.1,
                postFinalDrainTimeoutSeconds: 0.03
            )
        )
        let sessionAudio = try await adapterAudio.startStream(config: STTConfig())
        try await Task.sleep(for: .milliseconds(20))
        try await sessionAudio.sendAudio(Data(repeating: 0x33, count: 3_200))

        let startAudio = ContinuousClock.now
        try await sessionAudio.finishAudio()
        var audioEvents: [STTEvent] = []
        for await ev in sessionAudio.events {
            audioEvents.append(ev)
        }
        let elapsedAudio = ContinuousClock.now - startAudio

        #expect(elapsedAudio < .milliseconds(450))
        #expect(audioEvents.contains(.error(.finalizeTimeout)))
        #expect(socketAudio.snapshotCloseCount() == 1)
        #expect(socketAudio.snapshotPostCloseAudioWrites() == 0)

        // 2. Stalled close-frame write (650ms cancellation-ignoring) bounded by 200ms close cap.
        let socketClose = StallingMockWebSocket(
            writeMode: .stallCloseIgnoringCancellation(.milliseconds(650)),
            autoReplyOnFinalize: [
                .text(#"{"type":"transcript","is_final":true,"text":" 닫기 상한"}"#),
                .text(#"{"type":"flush_done","is_final":false}"#)
            ]
        )
        let adapterClose = CartesiaDirectSTTAdapter(
            credentialStore: credStore,
            wsTransport: ReworkMockWSTransport { _ in socketClose },
            httpTransport: NoOpHTTPTransport(),
            timings: CartesiaDirectSTTTimings(
                connectTimeoutSeconds: 0.5,
                finalizeTimeoutSeconds: 0.5,
                postFinalDrainTimeoutSeconds: 0.03
            )
        )
        let sessionClose = try await adapterClose.startStream(config: STTConfig())
        try await sessionClose.sendAudio(Data(repeating: 0x44, count: 3_200))
        let startClose = ContinuousClock.now
        try await sessionClose.finishAudio()
        var finalized: String?
        for await ev in sessionClose.events {
            if case .transcriptFinalized(let t) = ev { finalized = t }
        }
        let elapsedClose = ContinuousClock.now - startClose

        #expect(finalized == "닫기 상한")
        #expect(elapsedClose < .milliseconds(500))
        #expect(socketClose.snapshotCloseCount() == 1)
    }

    @Test func directSTTAdapters20TrialFIFOFinalizeBarrierAndMultiDeltaPreservation() async throws {
        let credStore = ReworkMockCredStore()

        // 20 trials ElevenLabs (pre-commit segments + commit reply)
        for trial in 0..<20 {
            let socket = StallingMockWebSocket(
                autoReplyOnFinalize: [
                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"셋째"}"#)
                ]
            )
            let gate = AsyncStream<Void>.makeStream()
            let transport = ReworkMockWSTransport { _ in
                for await _ in gate.stream { break }
                socket.pushServer(.text(#"{"message_type":"session_started"}"#))
                return socket
            }
            let adapter = ElevenLabsSTTAdapter(
                credentialStore: credStore,
                wsTransport: transport,
                httpTransport: NoOpHTTPTransport(),
                timings: ElevenLabsSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionStartedTimeoutSeconds: 1.0,
                    finalizeTimeoutSeconds: 0.8,
                    postCommitSettleTimeoutSeconds: 0.025,
                    postFinalDrainTimeoutSeconds: 0.02
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            for idx in UInt8(1)...UInt8(4) {
                try await session.sendAudio(Data(repeating: idx, count: 3_200))
            }
            gate.continuation.yield(())
            gate.continuation.finish()
            socket.pushServer(.text(#"{"message_type":"committed_transcript","text":"첫째-\#(trial)"}"#))
            socket.pushServer(.text(#"{"message_type":"committed_transcript","text":"둘째"}"#))
            for idx in UInt8(5)...UInt8(6) {
                try await session.sendAudio(Data(repeating: idx, count: 3_200))
            }
            try await session.finishAudio()
            var finalizedEvents: [String] = []
            for await ev in session.events {
                if case .transcriptFinalized(let t) = ev { finalizedEvents.append(t) }
            }
            #expect(finalizedEvents == ["첫째-\(trial) 둘째 셋째"])

            let sent = socket.snapshotSent()
            var audioSeqs: [UInt8] = []
            var commitIndex: Int?
            for (i, msg) in sent.enumerated() {
                if case .text(let s) = msg,
                   let data = s.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let commit = obj["commit"] as? Bool {
                    if commit {
                        commitIndex = i
                    } else if let b64 = obj["audio_base_64"] as? String, let decoded = Data(base64Encoded: b64) {
                        #expect(commitIndex == nil)
                        audioSeqs.append(decoded[0])
                    }
                }
            }
            #expect(audioSeqs == [1, 2, 3, 4, 5, 6])
            #expect(commitIndex != nil)
            #expect(socket.snapshotCloseCount() == 1)
            #expect(socket.snapshotPostCloseAudioWrites() == 0)
        }

        // 20 trials ElevenLabs (all 3 committed segments delivered back-to-back AFTER commit: true arrives)
        for trial in 0..<20 {
            let socket = StallingMockWebSocket(
                autoReplyOnFinalize: [
                    .text(#"{"message_type":"committed_transcript","text":"첫째-\#(trial)"}"#),
                    .text(#"{"message_type":"committed_transcript","text":"둘째"}"#),
                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"셋째"}"#)
                ]
            )
            let gate = AsyncStream<Void>.makeStream()
            let transport = ReworkMockWSTransport { _ in
                for await _ in gate.stream { break }
                socket.pushServer(.text(#"{"message_type":"session_started"}"#))
                return socket
            }
            let adapter = ElevenLabsSTTAdapter(
                credentialStore: credStore,
                wsTransport: transport,
                httpTransport: NoOpHTTPTransport(),
                timings: ElevenLabsSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionStartedTimeoutSeconds: 1.0,
                    finalizeTimeoutSeconds: 0.8,
                    postCommitSettleTimeoutSeconds: 0.03,
                    postFinalDrainTimeoutSeconds: 0.02
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            for idx in UInt8(1)...UInt8(4) {
                try await session.sendAudio(Data(repeating: idx, count: 3_200))
            }
            gate.continuation.yield(())
            gate.continuation.finish()
            for idx in UInt8(5)...UInt8(6) {
                try await session.sendAudio(Data(repeating: idx, count: 3_200))
            }
            try await session.finishAudio()
            var finalizedEvents: [String] = []
            for await ev in session.events {
                if case .transcriptFinalized(let t) = ev { finalizedEvents.append(t) }
            }
            #expect(finalizedEvents == ["첫째-\(trial) 둘째 셋째"])

            let sent = socket.snapshotSent()
            var audioSeqs: [UInt8] = []
            var commitIndex: Int?
            for (i, msg) in sent.enumerated() {
                if case .text(let s) = msg,
                   let data = s.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let commit = obj["commit"] as? Bool {
                    if commit {
                        commitIndex = i
                    } else if let b64 = obj["audio_base_64"] as? String, let decoded = Data(base64Encoded: b64) {
                        #expect(commitIndex == nil)
                        audioSeqs.append(decoded[0])
                    }
                }
            }
            #expect(audioSeqs == [1, 2, 3, 4, 5, 6])
            #expect(commitIndex != nil)
            #expect(socket.snapshotCloseCount() == 1)
            #expect(socket.snapshotPostCloseAudioWrites() == 0)
        }

        // 20 trials Cartesia Direct with leading spaces
        for trial in 0..<20 {
            let socket = StallingMockWebSocket(
                autoReplyOnFinalize: [
                    .text(#"{"type":"transcript","is_final":true,"text":" 첫째-\#(trial)"}"#),
                    .text(#"{"type":"transcript","is_final":true,"text":" 둘째"}"#),
                    .text(#"{"type":"transcript","is_final":true,"text":" 셋째"}"#),
                    .text(#"{"type":"flush_done","is_final":false}"#)
                ]
            )
            let gate = AsyncStream<Void>.makeStream()
            let transport = ReworkMockWSTransport { _ in
                for await _ in gate.stream { break }
                return socket
            }
            let adapter = CartesiaDirectSTTAdapter(
                credentialStore: credStore,
                wsTransport: transport,
                httpTransport: NoOpHTTPTransport(),
                timings: CartesiaDirectSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    finalizeTimeoutSeconds: 0.8,
                    postFinalDrainTimeoutSeconds: 0.02
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            for idx in UInt8(1)...UInt8(4) {
                try await session.sendAudio(Data(repeating: idx, count: 3_200))
            }
            gate.continuation.yield(())
            gate.continuation.finish()
            for idx in UInt8(5)...UInt8(6) {
                try await session.sendAudio(Data(repeating: idx, count: 3_200))
            }
            try await session.finishAudio()
            var finalizedEvents: [String] = []
            for await ev in session.events {
                if case .transcriptFinalized(let t) = ev { finalizedEvents.append(t) }
            }
            #expect(finalizedEvents == ["첫째-\(trial) 둘째 셋째"])

            let sent = socket.snapshotSent()
            var audioSeqs: [UInt8] = []
            var finalizeIndex: Int?
            for (i, msg) in sent.enumerated() {
                switch msg {
                case .data(let d):
                    #expect(finalizeIndex == nil)
                    audioSeqs.append(d[0])
                case .text(let s) where s == #"{"type":"finalize"}"#:
                    finalizeIndex = i
                default:
                    break
                }
            }
            #expect(audioSeqs == [1, 2, 3, 4, 5, 6])
            #expect(finalizeIndex != nil)
            #expect(socket.snapshotCloseCount() == 1)
            #expect(socket.snapshotPostCloseAudioWrites() == 0)
        }
    }

    @Test func directSTTAdaptersDelayedPhysicalCloseDoesNotDelayFinalizeTimeoutEvent() async throws {
        let credStore = ReworkMockCredStore()

        // 1. ElevenLabs: 650ms audio write stall + 450ms physical socket.close delay, 100ms finalize cap.
        let elSocket = StallingMockWebSocket(
            writeMode: .stallAudioIgnoringCancellation(.milliseconds(650)),
            closeDelay: .milliseconds(450)
        )
        let elTransport = ReworkMockWSTransport { _ in
            elSocket.pushServer(.text(#"{"message_type":"session_started"}"#))
            return elSocket
        }
        let elAdapter = ElevenLabsSTTAdapter(
            credentialStore: credStore,
            wsTransport: elTransport,
            httpTransport: NoOpHTTPTransport(),
            timings: ElevenLabsSTTTimings(
                connectTimeoutSeconds: 1.0,
                sessionStartedTimeoutSeconds: 1.0,
                finalizeTimeoutSeconds: 0.10,
                postFinalDrainTimeoutSeconds: 0.02
            )
        )
        let elSession = try await elAdapter.startStream(config: STTConfig())
        try await elSession.sendAudio(Data(repeating: 0x05, count: 3_200))

        let elStart = ContinuousClock.now
        try await elSession.finishAudio()
        let elFinishElapsed = ContinuousClock.now - elStart
        var elErrorElapsed: Duration?
        var elReceivedError: STTProviderError?
        for await ev in elSession.events {
            if case .error(let err) = ev {
                elReceivedError = err
                elErrorElapsed = ContinuousClock.now - elStart
            }
        }
        #expect(elFinishElapsed < .milliseconds(350))
        #expect(elReceivedError == .finalizeTimeout)
        #expect((elErrorElapsed ?? .seconds(5)) < .milliseconds(350))
        #expect(elSocket.snapshotCloseCount() == 1)
        #expect(elSocket.snapshotPostCloseAudioWrites() == 0)

        // 2. Cartesia Direct: 650ms audio write stall + 450ms physical socket.close delay, 100ms finalize cap.
        let carSocket = StallingMockWebSocket(
            writeMode: .stallAudioIgnoringCancellation(.milliseconds(650)),
            closeDelay: .milliseconds(450)
        )
        let carAdapter = CartesiaDirectSTTAdapter(
            credentialStore: credStore,
            wsTransport: ReworkMockWSTransport { _ in carSocket },
            httpTransport: NoOpHTTPTransport(),
            timings: CartesiaDirectSTTTimings(
                connectTimeoutSeconds: 1.0,
                finalizeTimeoutSeconds: 0.10,
                postFinalDrainTimeoutSeconds: 0.02
            )
        )
        let carSession = try await carAdapter.startStream(config: STTConfig())
        try await carSession.sendAudio(Data(repeating: 0x06, count: 3_200))

        let carStart = ContinuousClock.now
        try await carSession.finishAudio()
        let carFinishElapsed = ContinuousClock.now - carStart
        var carErrorElapsed: Duration?
        var carReceivedError: STTProviderError?
        for await ev in carSession.events {
            if case .error(let err) = ev {
                carReceivedError = err
                carErrorElapsed = ContinuousClock.now - carStart
            }
        }
        #expect(carFinishElapsed < .milliseconds(350))
        #expect(carReceivedError == .finalizeTimeout)
        #expect((carErrorElapsed ?? .seconds(5)) < .milliseconds(350))
        #expect(carSocket.snapshotCloseCount() == 1)
        #expect(carSocket.snapshotPostCloseAudioWrites() == 0)
    }

    // MARK: P1-M2: Cancelled Direct Streams & Batch Late Auth Error Isolation

    @Test func cancelledDirectSessionsLateAuthErrorDoesNotDisableRegistryWhileLiveSessionDisables() async throws {
        let credStore = ReworkMockCredStore()

        // 1. ElevenLabs: cancel while receiving -> inject delayed auth_error -> health stays enabled & B starts.
        let elRegistry = STTProviderHealthRegistry()
        let elSocketA = StallingMockWebSocket()
        let elSocketB = StallingMockWebSocket()
        let elUseB = OSAllocatedUnfairLock(initialState: false)
        let elTransport = ReworkMockWSTransport { _ in
            let b = elUseB.withLock { val in
                let cur = val
                val = true
                return cur
            }
            let s = b ? elSocketB : elSocketA
            s.pushServer(.text(#"{"message_type":"session_started"}"#))
            return s
        }
        let elAdapter = ElevenLabsSTTAdapter(credentialStore: credStore, wsTransport: elTransport, healthRegistry: elRegistry)
        let elSessionA = try await elAdapter.startStream(config: STTConfig())
        try await Task.sleep(for: .milliseconds(20))
        await elSessionA.cancel()
        elSocketA.pushServer(.text(#"{"message_type":"auth_error","error":"Unauthorized"}"#))
        try await Task.sleep(for: .milliseconds(30))

        #expect(await elRegistry.isDisabled(.elevenLabsScribe) == false)
        #expect(elSocketA.snapshotCloseCount() == 1)

        let elSessionB = try await elAdapter.startStream(config: STTConfig())
        await elSessionB.cancel()

        // Control: live uncancelled ElevenLabs session receiving 401 disables registry and closes once.
        elSocketB.pushServer(.text(#"{"message_type":"session_started"}"#))
        let elLiveSocket = StallingMockWebSocket()
        let elLiveAdapter = ElevenLabsSTTAdapter(
            credentialStore: credStore,
            wsTransport: ReworkMockWSTransport { _ in
                elLiveSocket.pushServer(.text(#"{"message_type":"auth_error","error":"Unauthorized"}"#))
                return elLiveSocket
            },
            healthRegistry: elRegistry
        )
        let elLiveSession = try await elLiveAdapter.startStream(config: STTConfig())
        for await _ in elLiveSession.events {}
        #expect(await elRegistry.isDisabled(.elevenLabsScribe) == true)
        #expect(elLiveSocket.snapshotCloseCount() == 1)

        // 2. Cartesia Direct: cancel while receiving -> inject delayed 401 -> health stays enabled & B starts.
        let carRegistry = STTProviderHealthRegistry()
        let carSocketA = StallingMockWebSocket()
        let carSocketB = StallingMockWebSocket()
        let carUseB = OSAllocatedUnfairLock(initialState: false)
        let carTransport = ReworkMockWSTransport { _ in
            let b = carUseB.withLock { val in
                let cur = val
                val = true
                return cur
            }
            return b ? carSocketB : carSocketA
        }
        let carAdapter = CartesiaDirectSTTAdapter(credentialStore: credStore, wsTransport: carTransport, healthRegistry: carRegistry)
        let carSessionA = try await carAdapter.startStream(config: STTConfig())
        try await Task.sleep(for: .milliseconds(20))
        await carSessionA.cancel()
        carSocketA.pushServer(.text(#"{"type":"error","status_code":401,"message":"Unauthorized"}"#))
        try await Task.sleep(for: .milliseconds(30))

        #expect(await carRegistry.isDisabled(.cartesiaDirect) == false)
        #expect(carSocketA.snapshotCloseCount() == 1)

        let carSessionB = try await carAdapter.startStream(config: STTConfig())
        await carSessionB.cancel()

        // Control: live uncancelled Cartesia session receiving 403 disables registry.
        let carLiveSocket = StallingMockWebSocket()
        let carLiveAdapter = CartesiaDirectSTTAdapter(
            credentialStore: credStore,
            wsTransport: ReworkMockWSTransport { _ in
                carLiveSocket.pushServer(.text(#"{"type":"error","status_code":403,"message":"Forbidden"}"#))
                return carLiveSocket
            },
            healthRegistry: carRegistry
        )
        let carLive = try await carLiveAdapter.startStream(config: STTConfig())
        for await _ in carLive.events {}
        #expect(await carRegistry.isDisabled(.cartesiaDirect) == true)
        #expect(carLiveSocket.snapshotCloseCount() == 1)

        // 3. Cancelled direct batch upload with delayed HTTP 401 never disables healthRegistry.
        let tempDir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-CancelBatch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tempDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tempDir) }
        let store = RecoveryAudioStore(baseDirectory: tempDir)
        let writer = try store.beginWriter(operationID: UUID())
        try writer.appendPCM16LE(Data([0x10, 0x20, 0x30, 0x40]))
        let receipt = try writer.finish()

        let batchRegistry = STTProviderHealthRegistry()
        let delayed401HTTP = ReworkMockHTTPTransport { req in
            try? await Task.sleep(for: .milliseconds(120))
            return (Data("err".utf8), HTTPURLResponse(url: try #require(req.url), statusCode: 401, httpVersion: nil, headerFields: nil)!)
        }
        let batchAdapter = ElevenLabsSTTAdapter(credentialStore: credStore, httpTransport: delayed401HTTP, healthRegistry: batchRegistry)
        let batchTask = Task {
            try await batchAdapter.transcribeBatch(wavURL: receipt.url, config: STTConfig())
        }
        try await Task.sleep(for: .milliseconds(25))
        batchTask.cancel()
        _ = try? await batchTask.value
        #expect(await batchRegistry.isDisabled(.elevenLabsScribe) == false)
    }

    // MARK: P1-M3: Gemma Monotonic Deadline from STT Final

    @Test func gemmaDeadlineEnforcedFromSTTFinalAcrossCredentialLookupAndNonCancellableHTTP() async throws {
        // 1. Non-cancellable 2.4s mock HTTP with 0.25s cap returns Raw .llmTimeout at cap, 0 retries.
        let slowHTTP = ReworkMockHTTPTransport { req in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                Task.detached {
                    try? await Task.sleep(for: .seconds(2.4))
                    cont.resume()
                }
            }
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"늦은 치환\"}"}}]}"#.utf8), resp)
        }
        let client1 = LiveKitGemmaClient(credentialStore: ReworkMockCredStore(), transport: slowHTTP)
        let start1 = ContinuousClock.now
        let out1 = await client1.polishDetailed(
            rawTranscript: "원문 유지",
            mode: .natural,
            language: "ko",
            spokenLanguages: ["ko"],
            vocabulary: [],
            recentText: "",
            style: "",
            customInstruction: nil,
            maskKoreanRRN: false,
            deadlineSeconds: 0.25,
            sttFinalInstant: start1
        )
        let elapsed1 = ContinuousClock.now - start1
        #expect(elapsed1 < .milliseconds(600))
        #expect(out1.usedFallback == true)
        #expect(out1.fallbackReason == .llmTimeout)
        #expect(out1.text == "원문 유지")
        #expect(out1.polishedCandidate == nil)
        #expect(await slowHTTP.snapshotRequests().count == 1)

        // 2. Slow credential lookup exceeding deadline sends 0 HTTP requests and times out cleanly.
        let zeroHitHTTP = ReworkMockHTTPTransport { req in
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"불가\"}"}}]}"#.utf8), resp)
        }
        let slowCredClient = LiveKitGemmaClient(credentialStore: ReworkMockCredStore(loadDelay: .milliseconds(350)), transport: zeroHitHTTP)
        let start2 = ContinuousClock.now
        let out2 = await slowCredClient.polishDetailed(
            rawTranscript: "자격조회 초과",
            mode: .natural,
            language: "ko",
            spokenLanguages: ["ko"],
            vocabulary: [],
            recentText: "",
            style: "",
            customInstruction: nil,
            maskKoreanRRN: false,
            deadlineSeconds: 0.15,
            sttFinalInstant: start2
        )
        let elapsed2 = ContinuousClock.now - start2
        #expect(elapsed2 < .milliseconds(320))
        #expect(out2.usedFallback == true)
        #expect(out2.fallbackReason == .llmTimeout)
        #expect(out2.text == "자격조회 초과")
        #expect(await zeroHitHTTP.snapshotRequests().isEmpty)

        // 3. Monotonic sttFinalInstant already near 2.2s clamps caller's 5.0s override down to 2.2s.
        let clampedClient = LiveKitGemmaClient(credentialStore: ReworkMockCredStore(), transport: slowHTTP)
        let staleFinal = ContinuousClock.now - .milliseconds(2120)
        let clampStart = ContinuousClock.now
        let out3 = await clampedClient.polishDetailed(
            rawTranscript: "클램프 검증",
            mode: .natural,
            language: "ko",
            spokenLanguages: ["ko"],
            vocabulary: [],
            recentText: "",
            style: "",
            customInstruction: nil,
            maskKoreanRRN: false,
            deadlineSeconds: 5.0,
            sttFinalInstant: staleFinal
        )
        #expect(ContinuousClock.now - clampStart < .milliseconds(450))
        #expect(out3.fallbackReason == .llmTimeout)
        #expect(out3.text == "클램프 검증")

        // 4. Pre-expired sttFinalInstant performs 0 HTTP requests.
        let preExpiredOut = await clampedClient.polishDetailed(
            rawTranscript: "이미 만료",
            mode: .natural,
            language: "ko",
            spokenLanguages: ["ko"],
            vocabulary: [],
            recentText: "",
            style: "",
            customInstruction: nil,
            maskKoreanRRN: false,
            deadlineSeconds: 2.2,
            sttFinalInstant: ContinuousClock.now - .seconds(2.3)
        )
        #expect(preExpiredOut.fallbackReason == .llmTimeout)
        #expect(await zeroHitHTTP.snapshotRequests().isEmpty)

        // 5. HTTP 500 and corrupted JSON immediately return .llmError without waiting for 2.2s.
        let err500HTTP = ReworkMockHTTPTransport { req in
            (Data("err".utf8), HTTPURLResponse(url: try #require(req.url), statusCode: 500, httpVersion: nil, headerFields: nil)!)
        }
        let t500 = ContinuousClock.now
        let out500 = await LiveKitGemmaClient(credentialStore: ReworkMockCredStore(), transport: err500HTTP).polishDetailed(
            rawTranscript: "서버 오류",
            mode: .natural,
            language: "ko",
            spokenLanguages: ["ko"],
            vocabulary: [],
            recentText: "",
            style: "",
            customInstruction: nil,
            maskKoreanRRN: false,
            deadlineSeconds: 2.2,
            sttFinalInstant: t500
        )
        #expect(ContinuousClock.now - t500 < .milliseconds(500))
        #expect(out500.usedFallback == true)
        #expect(out500.fallbackReason == .llmError)
        #expect(out500.text == "서버 오류")
        #expect(await err500HTTP.snapshotRequests().count == 1)

        let badJsonHTTP = ReworkMockHTTPTransport { req in
            (Data("{broken".utf8), HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
        let tJson = ContinuousClock.now
        let outJson = await LiveKitGemmaClient(credentialStore: ReworkMockCredStore(), transport: badJsonHTTP).polishDetailed(
            rawTranscript: "손상 JSON",
            mode: .natural,
            language: "ko",
            spokenLanguages: ["ko"],
            vocabulary: [],
            recentText: "",
            style: "",
            customInstruction: nil,
            maskKoreanRRN: false,
            deadlineSeconds: 2.2,
            sttFinalInstant: tJson
        )
        #expect(ContinuousClock.now - tJson < .milliseconds(500))
        #expect(outJson.usedFallback == true)
        #expect(outJson.fallbackReason == .llmError)
        #expect(outJson.text == "손상 JSON")
    }

    @Test func gemmaDeadlineCoversLargeMaskingPreparationWithinSTTFinalCap() async throws {
        // 8,000 synthetic fixtures in auxiliary context must stay inside the 2.2s STT-final deadline.
        let syntheticLargeRecent = (0..<8_000).map { idx in
            String(format: "8805%02d-1234567", (idx % 28) + 1)
        }.joined(separator: " ")

        let okHTTP = ReworkMockHTTPTransport { req in
            let body = String(decoding: try #require(req.httpBody), as: UTF8.self)
            #expect(!body.contains("880501-1234567"))
            #expect(body.contains("[RRN_REDACTED]"))
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"대량 마스킹 완료\"}"}}]}"#.utf8), resp)
        }
        let fastStart = ContinuousClock.now
        let fastClient = LiveKitGemmaClient(credentialStore: ReworkMockCredStore(), transport: okHTTP)
        let fastOut = await fastClient.polishDetailed(
            rawTranscript: "대량 마스킹 완료",
            mode: .natural,
            language: "ko",
            spokenLanguages: ["ko"],
            vocabulary: [],
            recentText: syntheticLargeRecent,
            style: "",
            customInstruction: nil,
            maskKoreanRRN: true,
            deadlineSeconds: 2.2,
            sttFinalInstant: fastStart
        )
        let fastElapsed = ContinuousClock.now - fastStart
        #expect(fastElapsed < .milliseconds(1_200))
        #expect(fastOut.usedFallback == false)
        #expect(fastOut.text == "대량 마스킹 완료")
        #expect(await okHTTP.snapshotRequests().count == 1)

        // With stalled transport, total elapsed from STT final including large masking still respects 2.2s cap.
        let stalledHTTP = ReworkMockHTTPTransport { req in
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                Task.detached {
                    try? await Task.sleep(for: .milliseconds(2_600))
                    cont.resume()
                }
            }
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"늦은 응답\"}"}}]}"#.utf8), resp)
        }
        let capStart = ContinuousClock.now
        let capClient = LiveKitGemmaClient(credentialStore: ReworkMockCredStore(), transport: stalledHTTP)
        let capOut = await capClient.polishDetailed(
            rawTranscript: "상한 원문",
            mode: .natural,
            language: "ko",
            spokenLanguages: ["ko"],
            vocabulary: [],
            recentText: syntheticLargeRecent,
            style: "",
            customInstruction: nil,
            maskKoreanRRN: true,
            deadlineSeconds: 2.2,
            sttFinalInstant: capStart
        )
        let capElapsed = ContinuousClock.now - capStart
        #expect(capElapsed >= .milliseconds(2_100))
        #expect(capElapsed < .milliseconds(2_450))
        #expect(capOut.usedFallback == true)
        #expect(capOut.fallbackReason == .llmTimeout)
        #expect(capOut.text == "상한 원문")
    }

    // MARK: P1-M4: Legal Meaning Preservation Guard

    @Test func protectedTokenGuardRejectsTenseNegationScopeAndPartyParticleSwapsWhileAllowingNormalization() {
        // 1. Past completed -> future
        let tensePairs: [(String, String)] = [
            ("피고인은 대여금 500만원을 지급했다.", "피고인은 대여금 500만원을 지급할 예정이다."),
            ("원고가 서류를 제출했습니다.", "원고가 서류를 제출하기로 한다."),
            ("대금 100만원 지급 완료.", "대금 100만원 지급 예정입니다."),
            ("계약금을 반환하였다.", "계약금을 반환하겠습니다.")
        ]
        for (raw, pol) in tensePairs {
            let res = ProtectedTokenGuard.validate(raw: raw, polished: pol)
            #expect(res.passed == false)
            #expect(res.fallbackReason == .polarityShiftDetected)
            #expect(res.polarDiffDetected == true)
        }

        // 2. Two-clause negation scope swap
        let negationSwapPairs: [(String, String)] = [
            ("원고는 대금을 지급하지 않았고 피고는 서류를 제출했습니다.", "원고는 대금을 지급했고 피고는 서류를 제출하지 않았습니다."),
            ("서류를 받지 않고 돈을 냈다.", "서류를 받고 돈을 내지 않았다."),
            ("대금을 지급하지 않고 서류를 제출했다.", "서류를 제출하지 않고 대금을 지급했다."),
            ("이유가 없고 사실이 맞다.", "이유가 있고 사실이 아니다.")
        ]
        for (raw, pol) in negationSwapPairs {
            let res = ProtectedTokenGuard.validate(raw: raw, polished: pol)
            #expect(res.passed == false)
            #expect(res.fallbackReason == .polarityShiftDetected)
            #expect(res.polarDiffDetected == true)
        }

        // 3. Party noun order preserved, particles swapped (actor <-> recipient flipped)
        let roleParticleSwapPairs: [(String, String)] = [
            ("원고가 피고에게 1,000만 원을 지급했다.", "원고에게 피고가 1,000만 원을 지급했다."),
            ("원고 A씨가 피고 B씨에게 손해배상을 청구했다.", "원고 A씨에게 피고 B씨가 손해배상을 청구했다."),
            ("갑이 을에게 보증금을 반환하였다.", "갑에게 을이 보증금을 반환하였다."),
            ("임대인이 임차인을 상대로 통지했다.", "임대인을 임차인이 상대로 통지했다."),
            ("피해자에 의해 피고인이 고소되었다.", "피해자가 피고인에 의해 고소되었다.")
        ]
        for (raw, pol) in roleParticleSwapPairs {
            let res = ProtectedTokenGuard.validate(raw: raw, polished: pol)
            #expect(res.passed == false)
            #expect(res.fallbackReason == .polarityShiftDetected)
            #expect(res.polarDiffDetected == true)
        }

        // 4. Positive controls: valid Korean numeral/date/polite normalization passes
        let validPairs: [(String, String)] = [
            ("2026년 12월 10일 사건 2026고단1234 대여금 삼백만 원 오후 세 시에 지급했어요.",
             "2026-12-10 사건 2026고단1234 대여금 300만 원 오후 3시에 지급했습니다."),
            ("피고인은 대여금을 지급하지 않았고 원고는 서류를 제출했습니다.",
             "피고인은 대여금을 지급하지 않았으며 원고는 서류를 제출했습니다."),
            ("피고인은 서류를 확인.", "피고인은 서류를 확인했습니다."),
            ("원고는 대금을 지급 안 했다.", "원고는 대금을 지급하지 않았습니다."),
            ("갑이 을에게 계약금 200만원을 송금하였다.", "갑이 을에게 계약금 2,000,000원을 송금했습니다.")
        ]
        for (raw, pol) in validPairs {
            let res = ProtectedTokenGuard.validate(raw: raw, polished: pol)
            #expect(res.passed == true)
        }
    }

    // MARK: P1-M5: Optional KoreanRRNMasker Formats, Controls, Order & Outbound Redaction

    @Test func koreanRRNMaskerFormatsCollisionsControlsOrderAndOutboundFieldRedaction() async throws {
        // 1. Formats (hyphen, space, compact) + pre-existing placeholder collision avoidance
        let sample = "[RRN_1] 기재: 900101-1234567 및 920315 2345678 그리고 8807071234567 확인"
        let analysis = KoreanRRNMasker.analyzeAndMask(sample)
        #expect(analysis.ambiguousMatches.isEmpty)
        #expect(analysis.replacements.count == 3)
        #expect(analysis.replacements.map(\.placeholder) == ["[RRN_2]", "[RRN_3]", "[RRN_4]"])
        #expect(analysis.replacements.map(\.original) == ["900101-1234567", "920315 2345678", "8807071234567"])
        #expect(!analysis.masked.contains("900101-1234567"))
        #expect(!analysis.masked.contains("920315 2345678"))
        #expect(!analysis.masked.contains("8807071234567"))

        let restored = KoreanRRNMasker.restore(analysis.masked, replacements: analysis.replacements)
        #expect(restored == sample)

        // Order/count tampering in restore must fail closed (nil)
        #expect(KoreanRRNMasker.restore("[RRN_1] 기재: [RRN_3] 및 [RRN_2] 그리고 [RRN_4] 확인", replacements: analysis.replacements) == nil)
        #expect(KoreanRRNMasker.restore("[RRN_1] 기재: [RRN_2] 및 [RRN_3] 확인", replacements: analysis.replacements) == nil)
        #expect(KoreanRRNMasker.restore("[RRN_1] 기재: [RRN_2] [RRN_2] [RRN_3] [RRN_4]", replacements: analysis.replacements) == nil)

        // 2. Non-RRN controls untouched
        let controls = "날짜 2026-05-01 및 20260501 사건 2026고단1234 금액 9001011234567원, 9001011234567만 원, ₩9001011234567, 9001011234567.50, 5,000만원"
        let controlRes = KoreanRRNMasker.analyzeAndMask(controls)
        #expect(controlRes.masked == controls)
        #expect(controlRes.replacements.isEmpty)
        #expect(controlRes.ambiguousMatches.isEmpty)

        // 3. Ambiguous RRN inputs detected & force conservative fallback with 0 HTTP calls
        let httpTransport = ReworkMockHTTPTransport { req in
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"정리\"}"}}]}"#.utf8), resp)
        }
        let client = LiveKitGemmaClient(credentialStore: ReworkMockCredStore(), transport: httpTransport)

        for ambiguous in ["번호 900101 / 1234567 확인", "번호 900101.1234567 확인", "번호 900101-9234567 확인"] {
            let check = KoreanRRNMasker.analyzeAndMask(ambiguous)
            #expect(!check.ambiguousMatches.isEmpty)

            let outcome = await client.polishDetailed(
                rawTranscript: ambiguous,
                mode: .natural,
                language: "ko",
                spokenLanguages: ["ko"],
                vocabulary: [],
                recentText: "",
                style: "",
                customInstruction: nil,
                maskKoreanRRN: true,
                deadlineSeconds: 2.2
            )
            #expect(outcome.usedFallback == true)
            #expect(outcome.fallbackReason == .protectedTokenMismatch)
            #expect(outcome.text == ambiguous)
        }
        #expect(await httpTransport.snapshotRequests().isEmpty)

        // 4. All outbound fields (transcript, recentText, style, customInstruction, vocabulary) have 0 raw RRN literals
        let rrnInTranscript = "900101 1234567"
        let rrnInRecent = "910202-1234567"
        let rrnInStyle = "920303-2234567"
        let rrnInCustom = "930404 1234567"
        let rrnInVocab = "9405051234567"

        let captureTransport = ReworkMockHTTPTransport { req in
            let body = String(decoding: try #require(req.httpBody), as: UTF8.self)
            for forbidden in [rrnInTranscript, rrnInRecent, rrnInStyle, rrnInCustom, rrnInVocab] {
                #expect(!body.contains(forbidden))
            }
            #expect(body.contains("[RRN_1]"))
            #expect(body.contains("[RRN_REDACTED]"))
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"확인: [RRN_1] 처리했습니다.\"}"}}]}"#.utf8), resp)
        }
        let redactingClient = LiveKitGemmaClient(credentialStore: ReworkMockCredStore(), transport: captureTransport)
        let out = await redactingClient.polishDetailed(
            rawTranscript: "확인: \(rrnInTranscript) 처리",
            mode: .natural,
            language: "ko",
            spokenLanguages: ["ko"],
            vocabulary: [rrnInVocab],
            recentText: "이전 \(rrnInRecent)",
            style: "스타일 \(rrnInStyle)",
            customInstruction: "지시 \(rrnInCustom)",
            maskKoreanRRN: true,
            deadlineSeconds: 2.2
        )
        #expect(out.usedFallback == false)
        #expect(out.text == "확인: \(rrnInTranscript) 처리했습니다.")

        // 5. Outbound language and spokenLanguages metadata MUST also redact synthetic RRN fixtures cleanly.
        let rrnInLanguage = "950606-1234567"
        let rrnInSpokenLang = "960707 2234567"
        let langCaptureTransport = ReworkMockHTTPTransport { req in
            let body = String(decoding: try #require(req.httpBody), as: UTF8.self)
            #expect(!body.contains(rrnInLanguage))
            #expect(!body.contains(rrnInSpokenLang))
            #expect(body.contains("[RRN_REDACTED]"))
            let resp = HTTPURLResponse(url: try #require(req.url), statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"일반 문장 다듬기\"}"}}]}"#.utf8), resp)
        }
        let langClient = LiveKitGemmaClient(credentialStore: ReworkMockCredStore(), transport: langCaptureTransport)
        let langOnlyOut = await langClient.polishDetailed(
            rawTranscript: "일반 문장",
            mode: .natural,
            language: rrnInLanguage,
            spokenLanguages: ["ko"],
            vocabulary: [],
            recentText: "",
            style: "",
            customInstruction: nil,
            maskKoreanRRN: true,
            deadlineSeconds: 2.2
        )
        #expect(langOnlyOut.usedFallback == false)

        let spokenLangOut = await langClient.polishDetailed(
            rawTranscript: "일반 문장",
            mode: .natural,
            language: "ko",
            spokenLanguages: ["en", rrnInSpokenLang],
            vocabulary: [],
            recentText: "",
            style: "",
            customInstruction: nil,
            maskKoreanRRN: true,
            deadlineSeconds: 2.2
        )
        #expect(spokenLangOut.usedFallback == false)
        #expect(await langCaptureTransport.snapshotRequests().count == 2)
    }

    // MARK: P1-M6: Atomic Private I/O Trusted Base & Recovery Path Boundaries

    @Test func atomicFileIOAndRecoveryStoreRejectSymlinksAncestorsAndToctouSwap() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-M6-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let trusted = root.appendingPathComponent("trusted", isDirectory: true)
        let outside = root.appendingPathComponent("outside", isDirectory: true)
        try PrivateAtomicFileIO.ensurePrivateDirectory(trusted, permissions: 0o700)
        try PrivateAtomicFileIO.ensurePrivateDirectory(outside, permissions: 0o700)

        // 1. Reject intermediate ancestor symlink within trustedBase
        let linkAncestor = trusted.appendingPathComponent("ancestor-link", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: linkAncestor, withDestinationURL: outside)
        let nestedUnderLink = linkAncestor.appendingPathComponent("sub/secret.dat")
        #expect(throws: WorkspaceError.invalidAsset) {
            try PrivateAtomicFileIO.writeAtomicPrivateFile(Data([1, 2, 3]), to: nestedUnderLink, trustedBase: trusted)
        }
        #expect((try FileManager.default.contentsOfDirectory(at: outside, includingPropertiesForKeys: nil)).isEmpty)

        // 2. Reject direct parent symlink
        let outsideTarget = outside.appendingPathComponent("escaped.txt")
        #expect(throws: WorkspaceError.invalidAsset) {
            try PrivateAtomicFileIO.writeAtomicPrivateFile(Data([4, 5, 6]), to: linkAncestor.appendingPathComponent("escaped.txt"), trustedBase: trusted)
        }
        #expect(!FileManager.default.fileExists(atPath: outsideTarget.path))

        // 3. Reject leaf symlink while keeping target bytes untouched
        let existingOutside = outside.appendingPathComponent("keep.txt")
        try Data("SAFE".utf8).write(to: existingOutside)
        let leafLink = trusted.appendingPathComponent("leaf-link.txt")
        try FileManager.default.createSymbolicLink(at: leafLink, withDestinationURL: existingOutside)
        #expect(throws: WorkspaceError.invalidAsset) {
            try PrivateAtomicFileIO.writeAtomicPrivateFile(Data("OVERWRITE".utf8), to: leafLink, trustedBase: trusted)
        }
        #expect(try Data(contentsOf: existingOutside) == Data("SAFE".utf8))

        // 4. Reject TOCTOU parent directory swap during beforeCommitHook
        let outsideSwap = root.appendingPathComponent("outside-swap", isDirectory: true)
        try PrivateAtomicFileIO.ensurePrivateDirectory(outsideSwap, permissions: 0o700)
        let swappableParent = trusted.appendingPathComponent("swap-parent", isDirectory: true)
        let realChild = swappableParent.appendingPathComponent("target.txt")
        try PrivateAtomicFileIO.ensurePrivateDirectory(swappableParent, trustedBase: trusted, permissions: 0o700)
        try Data("ORIG".utf8).write(to: realChild)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: realChild.path)

        let movedAside = root.appendingPathComponent("moved-aside", isDirectory: true)
        #expect(throws: WorkspaceError.invalidAsset) {
            try PrivateAtomicFileIO.writeAtomicPrivateFile(
                Data("NEW".utf8),
                to: realChild,
                permissions: 0o600,
                trustedBase: trusted
            ) {
                try FileManager.default.moveItem(at: swappableParent, to: movedAside)
                try FileManager.default.createSymbolicLink(at: swappableParent, withDestinationURL: outsideSwap)
            }
        }
        #expect(try Data(contentsOf: movedAside.appendingPathComponent("target.txt")) == Data("ORIG".utf8))
        #expect((try FileManager.default.contentsOfDirectory(at: outsideSwap, includingPropertiesForKeys: nil)).isEmpty)
        #expect(try Data(contentsOf: existingOutside) == Data("SAFE".utf8))

        // 5. Reject RecoveryAudioStore when recovery/ itself is a symlink to sibling dir
        let recBase = root.appendingPathComponent("rec-base", isDirectory: true)
        let recOutside = root.appendingPathComponent("rec-outside", isDirectory: true)
        try PrivateAtomicFileIO.ensurePrivateDirectory(recBase, permissions: 0o700)
        try PrivateAtomicFileIO.ensurePrivateDirectory(recOutside, permissions: 0o700)
        let recLink = recBase.appendingPathComponent("recovery", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: recLink, withDestinationURL: recOutside)
        let badRecStore = RecoveryAudioStore(baseDirectory: recBase)
        #expect(throws: WorkspaceError.invalidAsset) {
            _ = try badRecStore.beginWriter(operationID: UUID())
        }
        #expect((try FileManager.default.contentsOfDirectory(at: recOutside, includingPropertiesForKeys: nil)).isEmpty)

        // 5b. Reject StreamingWAVWriter.finish() when recovery directory swaps between open and finish (TOCTOU)
        let toctouRecBase = root.appendingPathComponent("toctou-rec-base", isDirectory: true)
        let toctouSwappedTarget = root.appendingPathComponent("toctou-swapped-target", isDirectory: true)
        let toctouMovedAside = root.appendingPathComponent("toctou-moved-aside", isDirectory: true)
        try PrivateAtomicFileIO.ensurePrivateDirectory(toctouRecBase, permissions: 0o700)
        try PrivateAtomicFileIO.ensurePrivateDirectory(toctouSwappedTarget, permissions: 0o700)
        let toctouStore = RecoveryAudioStore(baseDirectory: toctouRecBase)
        let toctouOpID = UUID()
        let toctouWriter = try toctouStore.beginWriter(operationID: toctouOpID)
        try toctouWriter.appendPCM16LE(Data([0x11, 0x22, 0x33, 0x44]))
        try FileManager.default.moveItem(at: toctouStore.directory, to: toctouMovedAside)
        try FileManager.default.createSymbolicLink(at: toctouStore.directory, withDestinationURL: toctouSwappedTarget)
        #expect(throws: WorkspaceError.invalidAsset) {
            _ = try toctouWriter.finish()
        }
        #expect((try FileManager.default.contentsOfDirectory(at: toctouSwappedTarget, includingPropertiesForKeys: nil)).isEmpty)
        #expect(FileManager.default.fileExists(atPath: toctouMovedAside.appendingPathComponent("\(toctouOpID.uuidString).wav").path))

        // 5c. Reject StreamingWAVWriter.finish() when recovery directory swaps to a DIFFERENT real directory (inode swap TOCTOU)
        let inodeRecBase = root.appendingPathComponent("inode-rec-base", isDirectory: true)
        let inodeMovedAside = root.appendingPathComponent("inode-moved-aside", isDirectory: true)
        try PrivateAtomicFileIO.ensurePrivateDirectory(inodeRecBase, permissions: 0o700)
        let inodeStore = RecoveryAudioStore(baseDirectory: inodeRecBase)
        let inodeOpID = UUID()
        let inodeWriter = try inodeStore.beginWriter(operationID: inodeOpID)
        try inodeWriter.appendPCM16LE(Data([0x55, 0x66, 0x77, 0x88]))
        try FileManager.default.moveItem(at: inodeStore.directory, to: inodeMovedAside)
        try PrivateAtomicFileIO.ensurePrivateDirectory(inodeStore.directory, trustedBase: inodeRecBase, permissions: 0o700)
        #expect(throws: WorkspaceError.invalidAsset) {
            _ = try inodeWriter.finish()
        }
        #expect((try FileManager.default.contentsOfDirectory(at: inodeStore.directory, includingPropertiesForKeys: nil)).isEmpty)
        #expect(FileManager.default.fileExists(atPath: inodeMovedAside.appendingPathComponent("\(inodeOpID.uuidString).wav").path))

        // 6. Positive control: normal 0600/0700 write, copy, and TTL sweep
        let goodFile = trusted.appendingPathComponent("good.bin")
        try PrivateAtomicFileIO.writeAtomicPrivateFile(Data("HELLO".utf8), to: goodFile, permissions: 0o600, trustedBase: trusted)
        let copiedFile = trusted.appendingPathComponent("copied.bin")
        try PrivateAtomicFileIO.copyOwnedRegularFile(from: goodFile, to: copiedFile, permissions: 0o600, trustedSourceBase: trusted, trustedDestBase: trusted)
        #expect(try PrivateAtomicFileIO.readRegularFileNoFollow(copiedFile, maxBytes: 1024, trustedBase: trusted) == Data("HELLO".utf8))
        let attrs = try FileManager.default.attributesOfItem(atPath: copiedFile.path)
        #expect((attrs[.posixPermissions] as? NSNumber)?.intValue == 0o600)

        let goodRecStore = RecoveryAudioStore(baseDirectory: root.appendingPathComponent("good-rec", isDirectory: true))
        let op = UUID()
        let writer = try goodRecStore.beginWriter(operationID: op)
        try writer.appendPCM16LE(Data([0x10, 0x20, 0x30, 0x40]))
        let receipt = try writer.finish()
        try goodRecStore.saveRetryRecord(RecoveryRetryRecord(receipt: receipt, providerID: STTProviderID.elevenLabsScribe.rawValue, language: "ko", confidentialLocalOnly: false, ttlHours: 24))
        #expect(try goodRecStore.loadRetryRecords().count == 1)
        _ = try goodRecStore.sweepExpired(ttlHours: 24, now: Date().addingTimeInterval(25 * 3600))
        #expect(try goodRecStore.loadRetryRecords(now: Date().addingTimeInterval(25 * 3600)).isEmpty)
    }

    // MARK: P1-M7: Complete Purge Erases Mirror Manifests, Backups, Assets, and Honors Peer Tombstones

    @Test @MainActor func purgeDeletedNowErasesSyncManifestsBackupsAssetsAndHonorsPeerTombstones() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-M7-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let dataDir = root.appendingPathComponent("data", isDirectory: true)
        let syncDir = root.appendingPathComponent("sync", isDirectory: true)
        let store = WorkspaceStore(directory: dataDir)
        let recStore = RecoveryAudioStore(baseDirectory: dataDir)

        // Seed v1-backup and before-restore files to ensure full backup erasure.
        try PrivateAtomicFileIO.writeAtomicPrivateFile(Data("{\"version\":1}".utf8), to: store.v1BackupFile, permissions: 0o600, trustedBase: dataDir)
        let restoreCopy = dataDir.appendingPathComponent("library-before-restore-\(UUID().uuidString).json")
        try PrivateAtomicFileIO.writeAtomicPrivateFile(Data("{\"version\":2}".utf8), to: restoreCopy, permissions: 0o600, trustedBase: dataDir)

        let deletedAsset = try store.saveAsset(Data("DELETED_AUDIO".utf8), extension: "wav")
        let keptAsset = try store.saveAsset(Data("KEPT_AUDIO".utf8), extension: "wav")
        let deletedSecretPhrase = "기밀삭제문장-PURGE-TOKEN-ALPHA"
        let keptPhrase = "보존문서-KEEP-TOKEN-BETA"

        let now = Date()
        var deletedDoc = LibraryDocument(
            kind: .dictation,
            title: "삭제 대상",
            original: deletedSecretPhrase,
            result: deletedSecretPhrase
        )
        deletedDoc.audio = [AudioPart(asset: deletedAsset, duration: 1.0)]
        deletedDoc.createdAt = now.addingTimeInterval(-100)
        deletedDoc.updatedAt = now.addingTimeInterval(-100)

        var keptDoc = LibraryDocument(
            kind: .dictation,
            title: "유지 대상",
            original: keptPhrase,
            result: keptPhrase
        )
        keptDoc.audio = [AudioPart(asset: keptAsset, duration: 1.0)]
        keptDoc.createdAt = now.addingTimeInterval(-100)
        keptDoc.updatedAt = now.addingTimeInterval(-100)

        var stalePeerDoc = LibraryDocument(
            kind: .dictation,
            title: "피어 삭제 대상",
            original: "피어삭제원문-PEER-OLD",
            result: "피어삭제원문-PEER-OLD"
        )
        stalePeerDoc.createdAt = now.addingTimeInterval(-200)
        stalePeerDoc.updatedAt = now.addingTimeInterval(-200)

        var newerPeerConflictDoc = LibraryDocument(
            kind: .dictation,
            title: "피어 최신 수정",
            original: "피어최신원문-PEER-NEW",
            result: "피어최신원문-PEER-NEW"
        )
        newerPeerConflictDoc.createdAt = now.addingTimeInterval(-200)
        newerPeerConflictDoc.updatedAt = now.addingTimeInterval(300)

        try store.update { state in
            state.documents.append(contentsOf: [deletedDoc, keptDoc])
        }

        let deviceA = UUID()
        let devicePeer = UUID()
        let sync = FolderSync()
        _ = try await sync.synchronize(state: store.state, localAssets: store.assets, folder: syncDir, deviceID: deviceA)

        // Write a peer manifest containing both stale tombstone candidate and newer conflicting peer edit.
        var peerState = WorkspaceState()
        peerState.documents = [deletedDoc, stalePeerDoc, newerPeerConflictDoc]
        peerState.deleted[stalePeerDoc.id] = now.addingTimeInterval(-50)
        peerState.deleted[newerPeerConflictDoc.id] = now.addingTimeInterval(-50)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let peerManifestURL = syncDir.appendingPathComponent("VoiceDraft/device-\(devicePeer.uuidString).json")
        try PrivateAtomicFileIO.writeAtomicPrivateFile(try encoder.encode(peerState), to: peerManifestURL, permissions: 0o600, trustedBase: syncDir)

        // Create a recovery WAV as well.
        let writer = try recStore.beginWriter(operationID: UUID())
        try writer.appendPCM16LE(Data([0x01, 0x02, 0x03, 0x04]))
        _ = try writer.finish()

        // Delete target doc and run full purge.
        try store.deleteDocument(deletedDoc.id)
        let purged = try store.purgeDeletedNow(includeBackupsAndSync: true, syncFolder: syncDir)
        let purgedRec = try recStore.purgeAll()
        #expect(purged > 0)
        #expect(purgedRec == 1)

        // Assert zero bytes of deleted transcript/asset in active data, backups, and every sync manifest/asset!
        #expect(!FileManager.default.fileExists(atPath: store.v1BackupFile.path))
        #expect(!FileManager.default.fileExists(atPath: restoreCopy.path))
        #expect(!FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("assets/\(deletedAsset)").path))
        #expect(FileManager.default.fileExists(atPath: dataDir.appendingPathComponent("assets/\(keptAsset)").path))

        let localManifest = try String(contentsOf: store.file, encoding: .utf8)
        let localBackup = try String(contentsOf: dataDir.appendingPathComponent("library.backup.json"), encoding: .utf8)
        #expect(!localManifest.contains(deletedSecretPhrase))
        #expect(!localBackup.contains(deletedSecretPhrase))
        #expect(localManifest.contains(keptPhrase))

        let remoteRoot = syncDir.appendingPathComponent("VoiceDraft", isDirectory: true)
        #expect(!FileManager.default.fileExists(atPath: remoteRoot.appendingPathComponent("assets/\(deletedAsset)").path))
        #expect(FileManager.default.fileExists(atPath: remoteRoot.appendingPathComponent("assets/\(keptAsset)").path))

        let deviceAText = try String(contentsOf: remoteRoot.appendingPathComponent("device-\(deviceA.uuidString).json"), encoding: .utf8)
        #expect(!deviceAText.contains(deletedSecretPhrase))
        #expect(deviceAText.contains(keptPhrase))

        let peerAfter = try WorkspaceStore.decode(try Data(contentsOf: peerManifestURL))
        let peerIDs = Set(peerAfter.documents.map(\.id))
        #expect(!peerIDs.contains(deletedDoc.id))
        #expect(!peerIDs.contains(stalePeerDoc.id))
        #expect(peerIDs.contains(newerPeerConflictDoc.id))
        #expect(recStore.listEntries().isEmpty)

        // Partial failure test 1: symlinked manifest inside syncFolder must throw instead of succeeding.
        let outsideFile = root.appendingPathComponent("outside.json")
        try Data("{}".utf8).write(to: outsideFile)
        let evilManifest = remoteRoot.appendingPathComponent("device-\(UUID().uuidString).json")
        try FileManager.default.createSymbolicLink(at: evilManifest, withDestinationURL: outsideFile)
        #expect(throws: WorkspaceError.invalidAsset) {
            try store.purgeDeletedNow(includeBackupsAndSync: true, syncFolder: syncDir)
        }
        try FileManager.default.removeItem(at: evilManifest)

        // Partial failure test 2: missing / unmounted mirror root throws storageUnavailable instead of false success.
        let unmountedMirror = root.appendingPathComponent("unmounted-mirror", isDirectory: true)
        #expect(throws: WorkspaceError.storageUnavailable) {
            try store.purgeDeletedNow(includeBackupsAndSync: true, syncFolder: unmountedMirror)
        }

        // Partial failure test 3: inaccessible mirror ancestor (chmod 000) throws storageUnavailable while mirror still holds pending deletion.
        let restrictedParent = root.appendingPathComponent("restricted-parent", isDirectory: true)
        try PrivateAtomicFileIO.ensurePrivateDirectory(restrictedParent, permissions: 0o700)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restrictedParent.path) }
        let restrictedMirror = restrictedParent.appendingPathComponent("mirror", isDirectory: true)
        let secretPendingPhrase = "비인가접근-미러잔존-VERIFY-991"
        let docForRestricted = LibraryDocument(
            kind: .dictation,
            title: "제한 미러 테스트",
            original: secretPendingPhrase,
            result: secretPendingPhrase
        )
        try store.update { $0.documents.append(docForRestricted) }
        _ = try await sync.synchronize(state: store.state, localAssets: store.assets, folder: restrictedMirror, deviceID: deviceA)
        try store.deleteDocument(docForRestricted.id)

        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: restrictedParent.path)
        #expect(throws: WorkspaceError.storageUnavailable) {
            try store.purgeDeletedNow(includeBackupsAndSync: true, syncFolder: restrictedMirror)
        }

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: restrictedParent.path)
        let restrictedManifestPath = restrictedMirror.appendingPathComponent("VoiceDraft/device-\(deviceA.uuidString).json")
        #expect(try String(contentsOf: restrictedManifestPath, encoding: .utf8).contains(secretPendingPhrase))

        // After permissions return, purge removes the deleted transcript cleanly.
        _ = try store.purgeDeletedNow(includeBackupsAndSync: true, syncFolder: restrictedMirror)
        #expect(!(try String(contentsOf: restrictedManifestPath, encoding: .utf8)).contains(secretPendingPhrase))
    }

    // MARK: Round 3 P1-M1: ElevenLabs Delayed Final Segments (>80ms Within Cap) & Unconfirmed Prefix Rejection

    @Test func elevenLabsDelayedCommitReplyPast80msWithinCapAndUnconfirmedPrefixRejection() async throws {
        let credStore = ReworkMockCredStore()
        let wsURL = try ElevenLabsSTTAdapter.makeWebSocketURL(config: STTConfig())
        #expect(wsURL.absoluteString.contains("include_timestamps=true"))

        // 1. After-commit queued plain finals + late confirmed timestamped commit reply delayed 10ms, 170ms, and 350ms
        //    (testing both <80ms and >80ms within 800ms finalize cap).
        for delayMs in [10, 170, 350] {
            for trial in 0..<2 {
                let socket = StallingMockWebSocket()
                let delayTransport = DelayedCommitReplyWSTransport(
                    socket: socket,
                    immediatePostCommitFrames: [
                        .text(#"{"message_type":"committed_transcript","text":"첫째-\#(delayMs)-\#(trial)"}"#),
                        .text(#"{"message_type":"committed_transcript","text":"둘째"}"#)
                    ],
                    delayedFinalFrame: .text(#"{"message_type":"committed_transcript_with_timestamps","text":"셋째"}"#),
                    delay: .milliseconds(delayMs)
                )
                let adapter = ElevenLabsSTTAdapter(
                    credentialStore: credStore,
                    wsTransport: delayTransport,
                    httpTransport: NoOpHTTPTransport(),
                    timings: ElevenLabsSTTTimings(
                        connectTimeoutSeconds: 1.0,
                        sessionStartedTimeoutSeconds: 1.0,
                        finalizeTimeoutSeconds: 0.8,
                        postFinalDrainTimeoutSeconds: 0.22
                    )
                )
                let session = try await adapter.startStream(config: STTConfig())
                for idx in UInt8(1)...UInt8(3) {
                    try await session.sendAudio(Data(repeating: idx, count: 3_200))
                }
                try await session.finishAudio()

                var finalized: [String] = []
                var errors: [STTProviderError] = []
                for await ev in session.events {
                    switch ev {
                    case .transcriptFinalized(let t): finalized.append(t)
                    case .error(let e): errors.append(e)
                    default: break
                    }
                }
                #expect(errors.isEmpty)
                #expect(finalized == ["첫째-\(delayMs)-\(trial) 둘째 셋째"])
                #expect(socket.snapshotCloseCount() == 1)
                #expect(socket.snapshotPostCloseAudioWrites() == 0)

                let sent = socket.snapshotSent()
                var audioSeqs: [UInt8] = []
                var sawCommit = false
                for msg in sent {
                    if case .text(let s) = msg,
                       let data = s.data(using: .utf8),
                       let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                       let commit = obj["commit"] as? Bool {
                        if commit {
                            sawCommit = true
                        } else if let b64 = obj["audio_base_64"] as? String, let raw = Data(base64Encoded: b64) {
                            #expect(!sawCommit)
                            audioSeqs.append(raw[0])
                        }
                    }
                }
                #expect(audioSeqs == [1, 2, 3])
                #expect(sawCommit)
            }
        }

        // 2. Real ElevenLabs include_timestamps=true paired tail (committed_transcript + committed_transcript_with_timestamps with words)
        //    delayed 170ms past 80ms inside 600ms finalize cap -> deduplicated once without duplicate tail.
        do {
            let socket = StallingMockWebSocket()
            let pairedDelayTransport = DelayedCommitReplyWSTransport(
                socket: socket,
                immediatePostCommitFrames: [
                    .text(#"{"message_type":"committed_transcript","text":"가"}"#),
                    .text(#"{"message_type":"committed_transcript","text":"나"}"#)
                ],
                delayedFinalFrames: [
                    .text(#"{"message_type":"committed_transcript","text":"다"}"#),
                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"다","words":[{"text":"다","start":0.4,"end":0.7}]}"#)
                ],
                delay: .milliseconds(170)
            )
            let adapter = ElevenLabsSTTAdapter(
                credentialStore: credStore,
                wsTransport: pairedDelayTransport,
                httpTransport: NoOpHTTPTransport(),
                timings: ElevenLabsSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionStartedTimeoutSeconds: 1.0,
                    finalizeTimeoutSeconds: 0.6,
                    postFinalDrainTimeoutSeconds: 0.04
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            try await session.sendAudio(Data(repeating: 0x0A, count: 3_200))
            try await session.finishAudio()
            var finalized: [String] = []
            for await ev in session.events {
                if case .transcriptFinalized(let t) = ev { finalized.append(t) }
            }
            #expect(finalized == ["가 나 다"])
            #expect(socket.snapshotCloseCount() == 1)
        }

        // 2b. Earlier timestamped segment before finishAudio() followed by delayed 170ms post-commit timestamped tail -> complete result once.
        do {
            let socket = StallingMockWebSocket()
            let earlierTimestampTransport = DelayedCommitReplyWSTransport(
                socket: socket,
                initialFrames: [
                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"선행-타임스탬프","words":[{"text":"선행-타임스탬프","start":0.0,"end":0.2}]}"#)
                ],
                immediatePostCommitFrames: [],
                delayedFinalFrames: [
                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"후행-타임스탬프","words":[{"text":"후행-타임스탬프","start":0.3,"end":0.5}]}"#)
                ],
                delay: .milliseconds(170)
            )
            let adapter = ElevenLabsSTTAdapter(
                credentialStore: credStore,
                wsTransport: earlierTimestampTransport,
                httpTransport: NoOpHTTPTransport(),
                timings: ElevenLabsSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionStartedTimeoutSeconds: 1.0,
                    finalizeTimeoutSeconds: 0.6,
                    postFinalDrainTimeoutSeconds: 0.04
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            try await session.sendAudio(Data(repeating: 0x0B, count: 3_200))
            try await Task.sleep(for: .milliseconds(25))
            try await session.finishAudio()
            var finalized: [String] = []
            for await ev in session.events {
                if case .transcriptFinalized(let t) = ev { finalized.append(t) }
            }
            #expect(finalized == ["선행-타임스탬프 후행-타임스탬프"])
            #expect(socket.snapshotCloseCount() == 1)
        }

        // 3a. Pre-commit segments ONLY (no post-commit reply before finalize cap) -> .finalizeTimeout, NEVER saves prefix.
        do {
            let socket = StallingMockWebSocket()
            let transport = ReworkMockWSTransport { _ in
                socket.pushServer(.text(#"{"message_type":"session_started"}"#))
                socket.pushServer(.text(#"{"message_type":"committed_transcript","text":"잘린-앞부분"}"#))
                return socket
            }
            let adapter = ElevenLabsSTTAdapter(
                credentialStore: credStore,
                wsTransport: transport,
                httpTransport: NoOpHTTPTransport(),
                timings: ElevenLabsSTTTimings(
                    connectTimeoutSeconds: 0.5,
                    sessionStartedTimeoutSeconds: 0.5,
                    finalizeTimeoutSeconds: 0.12,
                    postFinalDrainTimeoutSeconds: 0.03
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            try await session.sendAudio(Data(repeating: 0x11, count: 3_200))
            try await Task.sleep(for: .milliseconds(25))
            try await session.finishAudio()
            var events: [STTEvent] = []
            for await ev in session.events { events.append(ev) }
            #expect(events.contains(.error(.finalizeTimeout)))
            #expect(!events.contains(where: { if case .transcriptFinalized = $0 { return true }; return false }))
            #expect(socket.snapshotCloseCount() == 1)
        }

        // 3b. Uncommitted partial_transcript pending at finalize cap -> .finalizeTimeout, NEVER saves prefix.
        do {
            let socket = StallingMockWebSocket()
            let transport = DelayedCommitReplyWSTransport(
                socket: socket,
                immediatePostCommitFrames: [
                    .text(#"{"message_type":"committed_transcript","text":"확정 앞부분"}"#),
                    .text(#"{"message_type":"partial_transcript","text":"미완료 뒷부분"}"#)
                ],
                delayedFinalFrame: nil,
                delay: .milliseconds(0)
            )
            let adapter = ElevenLabsSTTAdapter(
                credentialStore: credStore,
                wsTransport: transport,
                httpTransport: NoOpHTTPTransport(),
                timings: ElevenLabsSTTTimings(
                    connectTimeoutSeconds: 0.5,
                    sessionStartedTimeoutSeconds: 0.5,
                    finalizeTimeoutSeconds: 0.12,
                    postFinalDrainTimeoutSeconds: 0.03
                )
            )
            let session = try await adapter.startStream(config: STTConfig(wantsPartialResults: true))
            try await session.sendAudio(Data(repeating: 0x12, count: 3_200))
            try await session.finishAudio()
            var events: [STTEvent] = []
            for await ev in session.events { events.append(ev) }
            #expect(events.contains(.error(.finalizeTimeout)))
            #expect(!events.contains(where: { if case .transcriptFinalized = $0 { return true }; return false }))
            #expect(socket.snapshotCloseCount() == 1)
        }

        // 3c. Transport drop during finalize with delayed 450ms physical close -> .transportDropped promptly, NEVER saves prefix.
        do {
            let socket = StallingMockWebSocket(closeDelay: .milliseconds(450))
            let transport = DelayedCommitReplyWSTransport(
                socket: socket,
                immediatePostCommitFrames: [
                    .text(#"{"message_type":"committed_transcript","text":"끊긴 앞부분"}"#)
                ],
                delayedFinalFrame: nil,
                delay: .milliseconds(25),
                dropAfterCommitImmediate: true
            )
            let adapter = ElevenLabsSTTAdapter(
                credentialStore: credStore,
                wsTransport: transport,
                httpTransport: NoOpHTTPTransport(),
                timings: ElevenLabsSTTTimings(
                    connectTimeoutSeconds: 0.5,
                    sessionStartedTimeoutSeconds: 0.5,
                    finalizeTimeoutSeconds: 0.8,
                    postFinalDrainTimeoutSeconds: 0.03
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            try await session.sendAudio(Data(repeating: 0x13, count: 3_200))
            let start = ContinuousClock.now
            try await session.finishAudio()
            var dropErrElapsed: Duration?
            var events: [STTEvent] = []
            for await ev in session.events {
                events.append(ev)
                if case .error(.transportDropped) = ev {
                    dropErrElapsed = ContinuousClock.now - start
                }
            }
            #expect(events.contains(.error(.transportDropped)))
            #expect((dropErrElapsed ?? .seconds(5)) < .milliseconds(250))
            #expect(!events.contains(where: { if case .transcriptFinalized = $0 { return true }; return false }))
            #expect(socket.snapshotCloseCount() == 1)
        }

        // 3d. Cartesia Direct finalize timeout without flush_done -> .finalizeTimeout, NEVER saves unconfirmed prefix.
        do {
            let socket = StallingMockWebSocket(
                autoReplyOnFinalize: [
                    .text(#"{"type":"transcript","is_final":true,"text":" 미확인 앞부분"}"#)
                ]
            )
            let adapter = CartesiaDirectSTTAdapter(
                credentialStore: credStore,
                wsTransport: ReworkMockWSTransport { _ in socket },
                httpTransport: NoOpHTTPTransport(),
                timings: CartesiaDirectSTTTimings(
                    connectTimeoutSeconds: 0.5,
                    finalizeTimeoutSeconds: 0.12,
                    postFinalDrainTimeoutSeconds: 0.03
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            try await session.sendAudio(Data(repeating: 0x14, count: 3_200))
            try await session.finishAudio()
            var events: [STTEvent] = []
            for await ev in session.events { events.append(ev) }
            #expect(events.contains(.error(.finalizeTimeout)))
            #expect(!events.contains(where: { if case .transcriptFinalized = $0 { return true }; return false }))
            #expect(socket.snapshotCloseCount() == 1)
        }
    }

    // MARK: Round 3 P1-M9: Async AX Revocation Race Between Allowed Check Evaluation & Return / Send

    @Test func gemmaAsyncAXCheckRevocationRaceAndPreSendGateBlocksRevokedContext() async throws {
        let credStore = ReworkMockCredStore()

        // 1. Exact async callback revocation race:
        //    2nd isAXContextStillAllowed() decides `true` first, suspends before returning,
        //    axContextGate.block() fires at HTTP == 0, then stale `true` returns -> 0 HTTP & Raw!
        let axGateRevoked = CloudEgressGate(allowed: true)
        let secondCheckEntered = AsyncStream<Void>.makeStream()
        let releaseSecondCheck = AsyncStream<Bool>.makeStream()
        let callCounter = OSAllocatedUnfairLock(initialState: 0)

        let guardsRevoked = CloudRequestGuards(
            cloudGate: CloudEgressGate(allowed: true),
            axContextGate: axGateRevoked,
            hasAXContext: true,
            axContextAllowedCheck: {
                let callNum = callCounter.withLock { c -> Int in
                    c += 1
                    return c
                }
                if callNum == 1 {
                    return true
                }
                let decided = true
                secondCheckEntered.continuation.yield(())
                var it = releaseSecondCheck.stream.makeAsyncIterator()
                _ = await it.next()
                return decided
            }
        )

        let httpRevoked = ReworkMockHTTPTransport { req in
            let url = try #require(req.url)
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"유출됨\"}"}}]}"#.utf8), resp)
        }
        let clientRevoked = LiveKitGemmaClient(credentialStore: credStore, transport: httpRevoked)

        let taskRevoked = Task {
            await CloudRequestPolicy.$current.withValue(guardsRevoked) {
                await clientRevoked.polishDetailed(
                    rawTranscript: "원문 발화",
                    mode: .natural,
                    language: "ko",
                    spokenLanguages: ["ko"],
                    vocabulary: [],
                    recentText: "AX_BEFORE_CONTEXT: REVOKED_SECRET_CONTEXT",
                    style: "",
                    customInstruction: nil,
                    maskKoreanRRN: false,
                    deadlineSeconds: 2.2
                )
            }
        }

        var enteredIt = secondCheckEntered.stream.makeAsyncIterator()
        _ = await enteredIt.next()
        #expect(await httpRevoked.snapshotRequests().isEmpty)

        // Revoke AX gate AFTER callback decided true and BEFORE it finishes returning!
        axGateRevoked.block()
        releaseSecondCheck.continuation.yield(true)
        releaseSecondCheck.continuation.finish()

        let outcomeRevoked = await taskRevoked.value
        #expect(await httpRevoked.snapshotRequests().isEmpty)
        #expect(outcomeRevoked.text == "원문 발화")
        #expect(outcomeRevoked.providerID == .none)
        #expect(outcomeRevoked.usedFallback == false)

        // 2. Positive control: identical async callback setup without blocking axContextGate -> 1 HTTP with AX context included.
        let positiveGate = CloudEgressGate(allowed: true)
        let guardsAllowed = CloudRequestGuards(
            cloudGate: CloudEgressGate(allowed: true),
            axContextGate: positiveGate,
            hasAXContext: true,
            axContextAllowedCheck: {
                await Task.yield()
                return true
            }
        )
        let httpAllowed = ReworkMockHTTPTransport { req in
            let url = try #require(req.url)
            let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"다듬은 발화\"}"}}]}"#.utf8), resp)
        }
        let clientAllowed = LiveKitGemmaClient(credentialStore: credStore, transport: httpAllowed)
        let outcomeAllowed = await CloudRequestPolicy.$current.withValue(guardsAllowed) {
            await clientAllowed.polishDetailed(
                rawTranscript: "원문 발화",
                mode: .natural,
                language: "ko",
                spokenLanguages: ["ko"],
                vocabulary: [],
                recentText: "AX_BEFORE_CONTEXT: ALLOWED_SYNTHETIC_CONTEXT",
                style: "",
                customInstruction: nil,
                maskKoreanRRN: false,
                deadlineSeconds: 2.2
            )
        }
        let sentReqs = await httpAllowed.snapshotRequests()
        #expect(sentReqs.count == 1)
        let body = String(decoding: try #require(sentReqs.first?.httpBody), as: UTF8.self)
        #expect(body.contains("ALLOWED_SYNTHETIC_CONTEXT"))
        #expect(outcomeAllowed.text == "다듬은 발화")
        #expect(outcomeAllowed.providerID == .livekitGemma4)
    }

    @Test func elevenLabsUnconfirmedPlainPostCommitPrefixTimesOutAcross12Trials() async throws {
        let credStore = ReworkMockCredStore()
        for trial in 0..<12 {
            var backing = Data(repeating: 0x00, count: 1_600)
            let payload = Data(repeating: UInt8(0x20 + trial), count: 6_400)
            backing.append(payload)
            let sliced = backing.dropFirst(1_600)
            #expect(sliced.startIndex == 1_600)

            let socket = StallingMockWebSocket()
            let transport = DelayedCommitReplyWSTransport(
                socket: socket,
                immediatePostCommitFrames: [
                    .text(#"{"message_type":"committed_transcript","text":"큐앞부분1-\#(trial)"}"#),
                    .text(#"{"message_type":"committed_transcript","text":"큐앞부분2"}"#)
                ],
                delayedFinalFrames: [],
                delay: .milliseconds(0)
            )
            let adapter = ElevenLabsSTTAdapter(
                credentialStore: credStore,
                wsTransport: transport,
                httpTransport: NoOpHTTPTransport(),
                timings: ElevenLabsSTTTimings(
                    connectTimeoutSeconds: 1.0,
                    sessionStartedTimeoutSeconds: 1.0,
                    finalizeTimeoutSeconds: 0.25,
                    postFinalDrainTimeoutSeconds: 0.03
                )
            )
            let session = try await adapter.startStream(config: STTConfig())
            try await session.sendAudio(sliced)
            try await session.finishAudio()

            var events: [STTEvent] = []
            for await ev in session.events {
                events.append(ev)
            }
            #expect(events.contains(.error(.finalizeTimeout)))
            #expect(!events.contains(where: { if case .transcriptFinalized = $0 { return true }; return false }))
            #expect(socket.snapshotCloseCount() == 1)
            #expect(socket.snapshotPostCloseAudioWrites() == 0)

            let sent = socket.snapshotSent()
            var decodedAudio = Data()
            var sawCommit = false
            for msg in sent {
                if case .text(let s) = msg,
                   let data = s.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                   let commit = obj["commit"] as? Bool {
                    if commit {
                        sawCommit = true
                    } else if let b64 = obj["audio_base_64"] as? String, let raw = Data(base64Encoded: b64) {
                        #expect(!sawCommit)
                        decodedAudio.append(raw)
                    }
                }
            }
            #expect(sawCommit)
            #expect(decodedAudio == payload)
        }
    }

    @Test func nonZeroStartIndexDataSlicesAcceptedAcrossStreamingAdaptersAndVAD() async throws {
        var backing = Data(repeating: 0x00, count: 1_600)
        // Append loud 16kHz PCM16LE bytes so VAD detects speech on the non-zero-start slice.
        let loudSamples = [Int16](repeating: 4_000, count: 2_400)
        loudSamples.withUnsafeBytes { backing.append(contentsOf: $0) }
        let sliced = backing.dropFirst(1_600)
        #expect(sliced.startIndex == 1_600)
        #expect(AudioRMSMetrics.detectSpeech(in: sliced))

        let credStore = ReworkMockCredStore()

        // ElevenLabs slice test
        let elSocket = StallingMockWebSocket()
        let elTransport = ReworkMockWSTransport { _ in
            elSocket.pushServer(.text(#"{"message_type":"session_started"}"#))
            return elSocket
        }
        let elAdapter = ElevenLabsSTTAdapter(
            credentialStore: credStore,
            wsTransport: elTransport,
            httpTransport: NoOpHTTPTransport(),
            timings: ElevenLabsSTTTimings(finalizeTimeoutSeconds: 0.2, postFinalDrainTimeoutSeconds: 0.02)
        )
        let elSession = try await elAdapter.startStream(config: STTConfig())
        try await elSession.sendAudio(sliced)
        await elSession.cancel()
        for await _ in elSession.events {}

        // Cartesia Direct slice test
        let carSocket = StallingMockWebSocket()
        let carAdapter = CartesiaDirectSTTAdapter(
            credentialStore: credStore,
            wsTransport: ReworkMockWSTransport { _ in carSocket },
            httpTransport: NoOpHTTPTransport(),
            timings: CartesiaDirectSTTTimings(finalizeTimeoutSeconds: 0.2, postFinalDrainTimeoutSeconds: 0.02)
        )
        let carSession = try await carAdapter.startStream(config: STTConfig())
        try await carSession.sendAudio(sliced)
        await carSession.cancel()
        for await _ in carSession.events {}

        // LiveKit slice test
        let lkSocket = StallingMockWebSocket()
        let lkTransport = ReworkMockWSTransport { _ in
            lkSocket.pushServer(.text(#"{"type":"session.created"}"#))
            return lkSocket
        }
        let lkAdapter = LiveKitSTTAdapter(
            model: LiveKitSTTModelCatalog.deepgramNova3,
            credentialStore: credStore,
            transport: lkTransport,
            timings: LiveKitSTTTimings(postFinalDrainTimeoutSeconds: 0.02, finalizeTimeoutSeconds: 0.2)
        )
        let lkSession = try await lkAdapter.startStream(config: STTConfig())
        try await lkSession.sendAudio(sliced)
        await lkSession.cancel()
        for await _ in lkSession.events {}
    }

    // MARK: Round 5 P1-M1: Six-Scenario Delayed Older Timestamp Companion & Late Tail Stress (6 x 12 = 72 Trials)

    @Test func elevenLabsSixScenarioDelayedCompanionAndLateTailStressAcross12Trials() async throws {
        enum Scenario: String, CaseIterable, Sendable {
            case unconfirmedPlain
            case adjacentPairFast
            case adjacentPairLate
            case timestampOnlyNearCap
            case priorPairUnconfirmed
            case priorPairThenLateTail
        }

        let credStore = ReworkMockCredStore()

        for scenario in Scenario.allCases {
            try await withThrowingTaskGroup(of: Void.self) { group in
                for trial in 0..<12 {
                    group.addTask {
                        var backing = Data(repeating: 0x00, count: 1_600)
                        let payload = Data(repeating: UInt8(0x30 + trial), count: 6_400)
                        backing.append(payload)
                        let sliced = backing.dropFirst(1_600)
                        #expect(sliced.startIndex == 1_600)

                        let initialFrames: [WebSocketMessage]
                        let postCommitSchedule: [(Duration, [WebSocketMessage])]
                        let expectedFinal: String?
                        let consumePreCommitCount: Int

                        switch scenario {
                        case .unconfirmedPlain:
                            initialFrames = []
                            postCommitSchedule = [
                                (.milliseconds(0), [
                                    .text(#"{"message_type":"committed_transcript","text":"미확정1-\#(trial)"}"#),
                                    .text(#"{"message_type":"committed_transcript","text":"미확정2-\#(trial)"}"#)
                                ])
                            ]
                            expectedFinal = nil
                            consumePreCommitCount = 0

                        case .adjacentPairFast:
                            // Includes identical spoken text across distinct segments (pre-commit paired + post-commit paired at 20ms).
                            initialFrames = [
                                .text(#"{"message_type":"committed_transcript","text":"동일발화-\#(trial)"}"#),
                                .text(#"{"message_type":"committed_transcript_with_timestamps","text":"동일발화-\#(trial)","words":[{"text":"동일발화-\#(trial)","start":0.0,"end":0.2}]}"#)
                            ]
                            postCommitSchedule = [
                                (.milliseconds(20), [
                                    .text(#"{"message_type":"committed_transcript","text":"동일발화-\#(trial)"}"#),
                                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"동일발화-\#(trial)","words":[{"text":"동일발화-\#(trial)","start":0.3,"end":0.5}]}"#)
                                ])
                            ]
                            expectedFinal = "동일발화-\(trial) 동일발화-\(trial)"
                            consumePreCommitCount = 1

                        case .adjacentPairLate:
                            initialFrames = [
                                .text(#"{"message_type":"committed_transcript","text":"앞구간-\#(trial)"}"#),
                                .text(#"{"message_type":"committed_transcript_with_timestamps","text":"앞구간-\#(trial)","words":[{"text":"앞구간-\#(trial)","start":0.0,"end":0.2}]}"#)
                            ]
                            postCommitSchedule = [
                                (.milliseconds(185), [
                                    .text(#"{"message_type":"committed_transcript","text":"뒤구간-\#(trial)"}"#),
                                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"뒤구간-\#(trial)","words":[{"text":"뒤구간-\#(trial)","start":0.3,"end":0.6}]}"#)
                                ])
                            ]
                            expectedFinal = "앞구간-\(trial) 뒤구간-\(trial)"
                            consumePreCommitCount = 1

                        case .timestampOnlyNearCap:
                            initialFrames = [
                                .text(#"{"message_type":"committed_transcript","text":"앞부분-\#(trial)"}"#),
                                .text(#"{"message_type":"committed_transcript_with_timestamps","text":"앞부분-\#(trial)","words":[{"text":"앞부분-\#(trial)","start":0.0,"end":0.2}]}"#)
                            ]
                            postCommitSchedule = [
                                (.milliseconds(390), [
                                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"늦은꼬리-\#(trial)","words":[{"text":"늦은꼬리-\#(trial)","start":0.4,"end":0.7}]}"#)
                                ])
                            ]
                            expectedFinal = "앞부분-\(trial) 늦은꼬리-\(trial)"
                            consumePreCommitCount = 1

                        case .priorPairUnconfirmed:
                            initialFrames = [
                                .text(#"{"message_type":"committed_transcript","text":"앞세그먼트-\#(trial)"}"#)
                            ]
                            postCommitSchedule = [
                                (.milliseconds(45), [
                                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"앞세그먼트-\#(trial)","words":[{"text":"앞세그먼트-\#(trial)","start":0.0,"end":0.2}]}"#)
                                ])
                            ]
                            expectedFinal = nil
                            consumePreCommitCount = 1

                        case .priorPairThenLateTail:
                            initialFrames = [
                                .text(#"{"message_type":"committed_transcript","text":"앞세그먼트-\#(trial)"}"#)
                            ]
                            let tailText = (trial % 2 == 0) ? "뒤꼬리-\(trial)" : "앞세그먼트-\(trial)"
                            let tailFrames: [WebSocketMessage] = (trial % 2 == 0)
                                ? [
                                    .text(#"{"message_type":"committed_transcript","text":"\#(tailText)"}"#),
                                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"\#(tailText)","words":[{"text":"\#(tailText)","start":0.3,"end":0.6}]}"#)
                                ]
                                : [
                                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"\#(tailText)","words":[{"text":"\#(tailText)","start":0.3,"end":0.6}]}"#)
                                ]
                            postCommitSchedule = [
                                (.milliseconds(45), [
                                    .text(#"{"message_type":"committed_transcript_with_timestamps","text":"앞세그먼트-\#(trial)","words":[{"text":"앞세그먼트-\#(trial)","start":0.0,"end":0.2}]}"#)
                                ]),
                                (.milliseconds(280), tailFrames)
                            ]
                            expectedFinal = "앞세그먼트-\(trial) \(tailText)"
                            consumePreCommitCount = 1
                        }

                        let socket = ScheduledCompanionElevenLabsSocket(
                            initialFrames: initialFrames,
                            postCommitSchedule: postCommitSchedule
                        )
                        let transport = ScheduledCompanionElevenLabsWSTransport(socket: socket)
                        let adapter = ElevenLabsSTTAdapter(
                            credentialStore: credStore,
                            wsTransport: transport,
                            httpTransport: NoOpHTTPTransport(),
                            timings: ElevenLabsSTTTimings(
                                connectTimeoutSeconds: 1.0,
                                sessionStartedTimeoutSeconds: 1.0,
                                finalizeTimeoutSeconds: 0.61,
                                postFinalDrainTimeoutSeconds: 0.03
                            )
                        )
                        let session = try await adapter.startStream(config: STTConfig())
                        let collector = ScheduledEventCollector(stream: session.events)

                        try await session.sendAudio(sliced)
                        if consumePreCommitCount > 0 {
                            let handledInitial = await socket.waitUntilInitialFramesHandled()
                            #expect(handledInitial, "Initial pre-commit frames were not handled in \(scenario.rawValue)-\(trial)")
                            let consumedFinals = await collector.waitUntilFinalsCount(atLeast: consumePreCommitCount)
                            #expect(consumedFinals, "Expected pre-commit .final event to be consumed in \(scenario.rawValue)-\(trial)")
                        }
                        try await session.finishAudio()

                        let events = await collector.waitAll()
                        let finalized = events.compactMap { ev -> String? in
                            if case .transcriptFinalized(let t) = ev { return t }
                            return nil
                        }
                        let errors = events.compactMap { ev -> STTProviderError? in
                            if case .error(let e) = ev { return e }
                            return nil
                        }

                        if let expectedFinal {
                            #expect(errors.isEmpty, "\(scenario.rawValue)-\(trial) unexpected errors: \(errors)")
                            #expect(finalized == [expectedFinal], "\(scenario.rawValue)-\(trial) expected \(expectedFinal), got \(finalized)")
                        } else {
                            #expect(finalized.isEmpty, "\(scenario.rawValue)-\(trial) unexpectedly finalized prefix: \(finalized)")
                            #expect(errors == [.finalizeTimeout], "\(scenario.rawValue)-\(trial) expected finalizeTimeout, got \(errors)")
                        }

                        let requests = transport.snapshotRequests()
                        #expect(requests.count == 1)
                        let reqURL = requests.first?.url?.absoluteString ?? ""
                        #expect(reqURL.contains("include_timestamps=true"))
                        #expect(reqURL.contains("commit_strategy=manual"))

                        #expect(socket.snapshotCommitCount() == 1)
                        #expect(socket.snapshotCloseCount() == 1)
                        #expect(socket.snapshotPostCloseAudioWrites() == 0)

                        var decodedAudio = Data()
                        var sawCommit = false
                        for msg in socket.snapshotSent() {
                            if case .text(let s) = msg,
                               let data = s.data(using: .utf8),
                               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                               let commit = obj["commit"] as? Bool {
                                if commit {
                                    sawCommit = true
                                } else if let b64 = obj["audio_base_64"] as? String,
                                          let raw = Data(base64Encoded: b64) {
                                    #expect(!sawCommit)
                                    decodedAudio.append(raw)
                                }
                            }
                        }
                        #expect(sawCommit)
                        #expect(decodedAudio == payload)
                    }
                }
                try await group.waitForAll()
            }
        }
    }
}

private final class DelayedCommitReplyWSTransport: WebSocketTransport, @unchecked Sendable {
    private let socket: StallingMockWebSocket
    private let initialFrames: [WebSocketMessage]
    private let immediatePostCommitFrames: [WebSocketMessage]
    private let delayedFinalFrames: [WebSocketMessage]
    private let delay: Duration
    private let dropAfterCommitImmediate: Bool

    init(
        socket: StallingMockWebSocket,
        initialFrames: [WebSocketMessage] = [],
        immediatePostCommitFrames: [WebSocketMessage],
        delayedFinalFrame: WebSocketMessage?,
        delay: Duration,
        dropAfterCommitImmediate: Bool = false
    ) {
        self.socket = socket
        self.initialFrames = initialFrames
        self.immediatePostCommitFrames = immediatePostCommitFrames
        self.delayedFinalFrames = delayedFinalFrame.map { [$0] } ?? []
        self.delay = delay
        self.dropAfterCommitImmediate = dropAfterCommitImmediate
    }

    init(
        socket: StallingMockWebSocket,
        initialFrames: [WebSocketMessage] = [],
        immediatePostCommitFrames: [WebSocketMessage],
        delayedFinalFrames: [WebSocketMessage],
        delay: Duration,
        dropAfterCommitImmediate: Bool = false
    ) {
        self.socket = socket
        self.initialFrames = initialFrames
        self.immediatePostCommitFrames = immediatePostCommitFrames
        self.delayedFinalFrames = delayedFinalFrames
        self.delay = delay
        self.dropAfterCommitImmediate = dropAfterCommitImmediate
    }

    func connect(request: URLRequest) async throws -> any WebSocketSession {
        socket.pushServer(.text(#"{"message_type":"session_started"}"#))
        for frame in initialFrames {
            socket.pushServer(frame)
        }
        return WrappedDelayedCommitSocket(
            inner: socket,
            immediatePostCommitFrames: immediatePostCommitFrames,
            delayedFinalFrames: delayedFinalFrames,
            delay: delay,
            dropAfterCommitImmediate: dropAfterCommitImmediate
        )
    }

    private final class WrappedDelayedCommitSocket: WebSocketSession, @unchecked Sendable {
        private let inner: StallingMockWebSocket
        private let immediatePostCommitFrames: [WebSocketMessage]
        private let delayedFinalFrames: [WebSocketMessage]
        private let delay: Duration
        private let dropAfterCommitImmediate: Bool
        private let replyLock = OSAllocatedUnfairLock(initialState: false)
        private let dropStream = AsyncStream<Void>.makeStream()

        init(
            inner: StallingMockWebSocket,
            immediatePostCommitFrames: [WebSocketMessage],
            delayedFinalFrames: [WebSocketMessage],
            delay: Duration,
            dropAfterCommitImmediate: Bool
        ) {
            self.inner = inner
            self.immediatePostCommitFrames = immediatePostCommitFrames
            self.delayedFinalFrames = delayedFinalFrames
            self.delay = delay
            self.dropAfterCommitImmediate = dropAfterCommitImmediate
        }

        func send(_ message: WebSocketMessage) async throws {
            try await inner.send(message)
            if case .text(let json) = message,
               let data = json.data(using: .utf8),
               let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               (obj["commit"] as? Bool) == true {
                let first = replyLock.withLock { sent -> Bool in
                    if sent { return false }
                    sent = true
                    return true
                }
                if first {
                    for frame in immediatePostCommitFrames {
                        inner.pushServer(frame)
                    }
                    if dropAfterCommitImmediate {
                        Task { [delay, dropStream, inner] in
                            try? await Task.sleep(for: delay)
                            dropStream.continuation.yield(())
                            dropStream.continuation.finish()
                            _ = inner
                        }
                    } else if !delayedFinalFrames.isEmpty {
                        Task { [delay, inner, delayedFinalFrames] in
                            try? await Task.sleep(for: delay)
                            for frame in delayedFinalFrames {
                                inner.pushServer(frame)
                            }
                        }
                    }
                }
            }
        }

        func receive() async throws -> WebSocketMessage {
            if dropAfterCommitImmediate {
                return try await withThrowingTaskGroup(of: WebSocketMessage.self) { group in
                    group.addTask { [inner] in try await inner.receive() }
                    group.addTask { [dropStream] in
                        var it = dropStream.stream.makeAsyncIterator()
                        _ = await it.next()
                        throw STTProviderError.transportDropped
                    }
                    guard let msg = try await group.next() else {
                        throw STTProviderError.transportDropped
                    }
                    group.cancelAll()
                    return msg
                }
            }
            return try await inner.receive()
        }

        func sendPing() async throws { try await inner.sendPing() }
        func close(code: Int, reason: String?) async { await inner.close(code: code, reason: reason) }
    }
}

private final class ScheduledCompanionElevenLabsWSTransport: WebSocketTransport, @unchecked Sendable {
    private let socket: ScheduledCompanionElevenLabsSocket
    private let lock = NSLock()
    private var requests: [URLRequest] = []

    init(socket: ScheduledCompanionElevenLabsSocket) {
        self.socket = socket
    }

    func connect(request: URLRequest) async throws -> any WebSocketSession {
        lock.withLock { requests.append(request) }
        socket.enqueueSessionStartedAndInitialFrames()
        return socket
    }

    func snapshotRequests() -> [URLRequest] {
        lock.withLock { requests }
    }
}

private final class ScheduledCompanionElevenLabsSocket: WebSocketSession, @unchecked Sendable {
    private let initialFrames: [WebSocketMessage]
    private let postCommitSchedule: [(Duration, [WebSocketMessage])]
    private let stream: AsyncStream<WebSocketMessage>
    private let cont: AsyncStream<WebSocketMessage>.Continuation
    private let lock = NSLock()
    private var it: AsyncStream<WebSocketMessage>.AsyncIterator?

    private var sentMessages: [WebSocketMessage] = []
    private var commitCount = 0
    private var closeCount = 0
    private var closedFlag = false
    private var postCloseAudioWrites = 0
    private var receiveCallCount = 0
    private var initialHandledWaiters: [CheckedContinuation<Bool, Never>] = []

    init(
        initialFrames: [WebSocketMessage],
        postCommitSchedule: [(Duration, [WebSocketMessage])]
    ) {
        self.initialFrames = initialFrames
        self.postCommitSchedule = postCommitSchedule
        var c: AsyncStream<WebSocketMessage>.Continuation!
        self.stream = AsyncStream<WebSocketMessage> { c = $0 }
        self.cont = c
    }

    func enqueueSessionStartedAndInitialFrames() {
        cont.yield(.text(#"{"message_type":"session_started"}"#))
        for frame in initialFrames {
            cont.yield(frame)
        }
    }

    func waitUntilInitialFramesHandled(timeout: Duration = .seconds(2)) async -> Bool {
        let targetReceiveCount = 2 + initialFrames.count
        let immediate = lock.withLock { receiveCallCount >= targetReceiveCount }
        if immediate { return true }
        return await withCheckedContinuation { (waiter: CheckedContinuation<Bool, Never>) in
            let resumeNow = lock.withLock { () -> Bool in
                if receiveCallCount >= targetReceiveCount {
                    return true
                }
                initialHandledWaiters.append(waiter)
                return false
            }
            if resumeNow {
                waiter.resume(returning: true)
            } else {
                Task.detached { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard let self else { return }
                    let timedOutWaiters = self.lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
                        let pending = self.initialHandledWaiters
                        self.initialHandledWaiters.removeAll()
                        return pending
                    }
                    for w in timedOutWaiters {
                        w.resume(returning: false)
                    }
                }
            }
        }
    }

    func send(_ message: WebSocketMessage) async throws {
        var triggerSchedule = false
        lock.withLock {
            sentMessages.append(message)
            switch message {
            case .data:
                if closedFlag { postCloseAudioWrites += 1 }
            case .text(let json):
                if let data = json.data(using: .utf8),
                   let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    if (obj["commit"] as? Bool) == true {
                        commitCount += 1
                        if commitCount == 1 {
                            triggerSchedule = true
                        }
                    } else if (obj["message_type"] as? String) == "input_audio_chunk", closedFlag {
                        postCloseAudioWrites += 1
                    }
                }
            }
        }
        if triggerSchedule {
            for (delay, frames) in postCommitSchedule {
                if delay == .zero {
                    for frame in frames {
                        cont.yield(frame)
                    }
                } else {
                    Task { [cont] in
                        try? await Task.sleep(for: delay)
                        for frame in frames {
                            cont.yield(frame)
                        }
                    }
                }
            }
        }
    }

    func receive() async throws -> WebSocketMessage {
        let targetReceiveCount = 2 + initialFrames.count
        let waitersToResume = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            receiveCallCount += 1
            if receiveCallCount >= targetReceiveCount && !initialHandledWaiters.isEmpty {
                let copy = initialHandledWaiters
                initialHandledWaiters.removeAll()
                return copy
            }
            return []
        }
        for w in waitersToResume {
            w.resume(returning: true)
        }
        if it == nil { it = stream.makeAsyncIterator() }
        if let msg = await it!.next() { return msg }
        throw STTProviderError.transportDropped
    }

    func sendPing() async throws {}

    func close(code: Int, reason: String?) async {
        let leftovers = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            closedFlag = true
            closeCount += 1
            let copy = initialHandledWaiters
            initialHandledWaiters.removeAll()
            return copy
        }
        for w in leftovers {
            w.resume(returning: false)
        }
        cont.finish()
    }

    func snapshotSent() -> [WebSocketMessage] { lock.withLock { sentMessages } }
    func snapshotCommitCount() -> Int { lock.withLock { commitCount } }
    func snapshotCloseCount() -> Int { lock.withLock { closeCount } }
    func snapshotPostCloseAudioWrites() -> Int { lock.withLock { postCloseAudioWrites } }
}

private final class ScheduledEventCollector: @unchecked Sendable {
    private struct State {
        var collected: [STTEvent] = []
        var finalsCount = 0
        var finished = false
        var finalWaiters: [(target: Int, continuation: CheckedContinuation<Bool, Never>)] = []
        var completionWaiters: [CheckedContinuation<[STTEvent], Never>] = []
    }

    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let readerTask: Task<Void, Never>

    init(stream: AsyncStream<STTEvent>) {
        let lock = self.lock
        self.readerTask = Task {
            for await event in stream {
                let toResume = lock.withLock { state -> [CheckedContinuation<Bool, Never>] in
                    state.collected.append(event)
                    guard case .final = event else { return [] }
                    state.finalsCount += 1
                    var ready: [CheckedContinuation<Bool, Never>] = []
                    var remaining: [(target: Int, continuation: CheckedContinuation<Bool, Never>)] = []
                    for entry in state.finalWaiters {
                        if state.finalsCount >= entry.target {
                            ready.append(entry.continuation)
                        } else {
                            remaining.append(entry)
                        }
                    }
                    state.finalWaiters = remaining
                    return ready
                }
                for w in toResume { w.resume(returning: true) }
            }
            let (finalWaiters, completionWaiters, snapshot) = lock.withLock { state -> ([(target: Int, continuation: CheckedContinuation<Bool, Never>)], [CheckedContinuation<[STTEvent], Never>], [STTEvent]) in
                state.finished = true
                let fw = state.finalWaiters
                let cw = state.completionWaiters
                state.finalWaiters.removeAll()
                state.completionWaiters.removeAll()
                return (fw, cw, state.collected)
            }
            let currentFinals = lock.withLock { $0.finalsCount }
            for entry in finalWaiters {
                entry.continuation.resume(returning: currentFinals >= entry.target)
            }
            for w in completionWaiters {
                w.resume(returning: snapshot)
            }
        }
    }

    deinit {
        readerTask.cancel()
    }

    func waitUntilFinalsCount(atLeast target: Int) async -> Bool {
        await withCheckedContinuation { (cont: CheckedContinuation<Bool, Never>) in
            let immediate: Bool? = lock.withLock { state in
                if state.finalsCount >= target { return true }
                if state.finished { return false }
                state.finalWaiters.append((target: target, continuation: cont))
                return nil
            }
            if let immediate {
                cont.resume(returning: immediate)
            }
        }
    }

    func waitAll() async -> [STTEvent] {
        await withCheckedContinuation { (cont: CheckedContinuation<[STTEvent], Never>) in
            let immediate: [STTEvent]? = lock.withLock { state in
                if state.finished { return state.collected }
                state.completionWaiters.append(cont)
                return nil
            }
            if let immediate {
                cont.resume(returning: immediate)
            }
        }
    }
}
