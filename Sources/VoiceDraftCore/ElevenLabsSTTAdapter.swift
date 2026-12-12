import Foundation

public struct ElevenLabsSTTTimings: Sendable {
    public var connectTimeoutSeconds: Double
    public var sessionStartedTimeoutSeconds: Double
    public var pingIntervalSeconds: Double
    public var finalizeTimeoutSeconds: Double
    public var postCommitSettleTimeoutSeconds: Double
    public var postFinalDrainTimeoutSeconds: Double
    public var maxConnectBufferChunks: Int
    public var maxOutboundQueueDepth: Int

    public init(
        connectTimeoutSeconds: Double = 2.5,
        sessionStartedTimeoutSeconds: Double = 2.5,
        pingIntervalSeconds: Double = 12.0,
        finalizeTimeoutSeconds: Double = 3.0,
        postCommitSettleTimeoutSeconds: Double = 0.08,
        postFinalDrainTimeoutSeconds: Double = 0.5,
        maxConnectBufferChunks: Int = 60,
        maxOutboundQueueDepth: Int = 120
    ) {
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.sessionStartedTimeoutSeconds = sessionStartedTimeoutSeconds
        self.pingIntervalSeconds = pingIntervalSeconds
        self.finalizeTimeoutSeconds = finalizeTimeoutSeconds
        self.postCommitSettleTimeoutSeconds = postCommitSettleTimeoutSeconds
        self.postFinalDrainTimeoutSeconds = postFinalDrainTimeoutSeconds
        self.maxConnectBufferChunks = maxConnectBufferChunks
        self.maxOutboundQueueDepth = maxOutboundQueueDepth
    }
}

public enum ElevenLabsHostPolicy {
    public static let apiHost = "api.elevenlabs.io"

    public static func validateURL(_ url: URL) throws {
        guard let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              scheme == "wss" || scheme == "https",
              let host = components.host?.lowercased(),
              host == apiHost else {
            throw STTProviderError.invalidHost
        }
    }
}

public struct ElevenLabsSTTAdapter: STTProvider {
    public static let realtimeModelID = "scribe_v2_realtime"
    public static let batchModelID = "scribe_v2"

    public let id: STTProviderID = .elevenLabsScribe
    public let capabilities: STTProviderCapabilities = .elevenLabsScribe

    private let credentialStore: any CredentialStore
    private let wsTransport: any WebSocketTransport
    private let httpTransport: any HTTPDataTransport
    private let healthRegistry: STTProviderHealthRegistry
    private let timings: ElevenLabsSTTTimings

    public init(
        credentialStore: any CredentialStore,
        wsTransport: any WebSocketTransport = URLSessionWebSocketTransport(),
        httpTransport: any HTTPDataTransport = URLSessionHTTPDataTransport(timeoutSeconds: 30.0),
        healthRegistry: STTProviderHealthRegistry = STTProviderHealthRegistry(),
        timings: ElevenLabsSTTTimings = ElevenLabsSTTTimings()
    ) {
        self.credentialStore = credentialStore
        self.wsTransport = wsTransport
        self.httpTransport = httpTransport
        self.healthRegistry = healthRegistry
        self.timings = timings
    }

    public func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        try CloudRequestPolicy.ensureCloudAllowed()
        if await healthRegistry.isDisabled(id) {
            throw STTProviderError.providerDisabled(id)
        }
        try CloudRequestPolicy.ensureCloudAllowed()
        let creds = try await credentialStore.load()
        try CloudRequestPolicy.ensureCloudAllowed()
        guard let apiKey = creds.elevenLabsAPIKey, !apiKey.isEmpty else {
            throw STTProviderError.missingCredentials
        }
        let requestURL = try Self.makeWebSocketURL(config: config)
        try ElevenLabsHostPolicy.validateURL(requestURL)
        try CloudRequestPolicy.ensureCloudAllowed()

        var request = URLRequest(url: requestURL)
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("VoiceDraft/0.2.0 (macOS)", forHTTPHeaderField: "User-Agent")

        let session = ElevenLabsSTTStreamingSession(
            providerID: id,
            capabilities: capabilities,
            request: request,
            config: config,
            transport: wsTransport,
            healthRegistry: healthRegistry,
            timings: timings,
            cloudGate: CloudRequestPolicy.current?.cloudGate
        )
        await session.start()
        return session
    }

    public func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        try CloudRequestPolicy.ensureCloudAllowed()
        if await healthRegistry.isDisabled(id) {
            throw STTProviderError.providerDisabled(id)
        }
        try CloudRequestPolicy.ensureCloudAllowed()
        let creds = try await credentialStore.load()
        try CloudRequestPolicy.ensureCloudAllowed()
        guard let apiKey = creds.elevenLabsAPIKey, !apiKey.isEmpty else {
            throw STTProviderError.missingCredentials
        }
        let wavData = try PrivateAtomicFileIO.readRegularFileNoFollow(wavURL, maxBytes: 25_000_000)
        guard !wavData.isEmpty else {
            throw VoiceDraftError.emptyAudio
        }

        let boundary = "VoiceDraft-EL-\(UUID().uuidString)"
        let language = Self.resolvedLanguage(from: config)
        let body = try Self.makeBatchMultipartBody(wavData: wavData, language: language, boundary: boundary)
        let batchURL = try Self.makeBatchURL()
        try ElevenLabsHostPolicy.validateURL(batchURL)

        var request = URLRequest(url: batchURL)
        request.httpMethod = "POST"
        request.setValue(apiKey, forHTTPHeaderField: "xi-api-key")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.setValue("VoiceDraft/0.2.0 (macOS)", forHTTPHeaderField: "User-Agent")
        request.httpBody = body

        try CloudRequestPolicy.ensureCloudAllowed()
        let (data, http) = try await httpTransport.send(request)
        try Task.checkCancellation()
        if http.statusCode == 401 || http.statusCode == 403 || http.statusCode == 404 {
            await healthRegistry.disable(id, reason: "HTTP_\(http.statusCode)")
            throw STTProviderError.httpStatus(http.statusCode)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw STTProviderError.httpStatus(http.statusCode)
        }

        return try Self.decodeBatchResponse(data, fallbackLanguage: language)
    }

    // MARK: - Wire Helpers

    public static func resolvedLanguage(from config: STTConfig) -> String {
        let trimmed = config.language.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty || trimmed.lowercased() == "multi" {
            return "ko"
        }
        return trimmed
    }

    public static func makeWebSocketURL(config: STTConfig) throws -> URL {
        var components = URLComponents()
        components.scheme = "wss"
        components.host = ElevenLabsHostPolicy.apiHost
        components.path = "/v1/speech-to-text/realtime"
        components.queryItems = [
            URLQueryItem(name: "model_id", value: realtimeModelID),
            URLQueryItem(name: "audio_format", value: "pcm_\(config.sampleRate)"),
            URLQueryItem(name: "language_code", value: resolvedLanguage(from: config)),
            URLQueryItem(name: "commit_strategy", value: "manual"),
            URLQueryItem(name: "include_timestamps", value: "true"),
            URLQueryItem(name: "enable_logging", value: "false")
        ]
        guard let url = components.url else {
            throw STTProviderError.invalidHost
        }
        return url
    }

    public static func makeBatchURL() throws -> URL {
        guard let url = URL(string: "https://\(ElevenLabsHostPolicy.apiHost)/v1/speech-to-text") else {
            throw STTProviderError.invalidHost
        }
        return url
    }

    public static func makeInputAudioChunkJSON(
        _ pcmChunk: Data,
        commit: Bool,
        sampleRate: Int = 16_000
    ) throws -> String {
        let payload: [String: Any] = [
            "message_type": "input_audio_chunk",
            "audio_base_64": pcmChunk.base64EncodedString(),
            "commit": commit,
            "sample_rate": sampleRate
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    public static func makeBatchMultipartBody(
        wavData: Data,
        language: String,
        boundary: String
    ) throws -> Data {
        guard !wavData.isEmpty else {
            throw VoiceDraftError.emptyAudio
        }
        var form = Data()
        func appendField(_ name: String, _ value: String) {
            form.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        appendField("model_id", batchModelID)
        appendField("language_code", language)
        appendField("enable_logging", "false")
        form.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"file\"; filename=\"recording.wav\"\r\nContent-Type: audio/wav\r\n\r\n".utf8))
        guard form.count + wavData.count + boundary.utf8.count + 8 <= 25_000_000 else {
            throw VoiceDraftError.uploadTooLarge
        }
        form.append(wavData)
        form.append(Data("\r\n--\(boundary)--\r\n".utf8))
        return form
    }

    public static func decodeBatchResponse(_ data: Data, fallbackLanguage: String) throws -> TranscriptionResult {
        struct WordItem: Decodable {
            let text: String
            let start: Double?
            let end: Double?
            let type: String?
        }
        struct BatchResponse: Decodable {
            let language_code: String?
            let text: String
            let words: [WordItem]?
            let audio_duration_secs: Double?
        }

        guard let response = try? JSONDecoder().decode(BatchResponse.self, from: data) else {
            throw VoiceDraftError.invalidResponse
        }
        let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw STTProviderError.emptyTranscript
        }

        let segments: [TranscriptSegment] = (response.words ?? []).compactMap { word in
            guard word.type == nil || word.type == "word" else { return nil }
            let clean = word.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty,
                  let start = word.start, let end = word.end,
                  start.isFinite, end.isFinite, start >= 0, end >= start else {
                return nil
            }
            return TranscriptSegment(start: start, end: end, text: clean)
        }

        let normalizedLang: String
        if let rawLang = response.language_code?.lowercased(), !rawLang.isEmpty {
            normalizedLang = rawLang == "kor" ? "ko" : rawLang
        } else {
            normalizedLang = fallbackLanguage
        }
        let duration = response.audio_duration_secs.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            ?? segments.last?.end
            ?? 0
        return TranscriptionResult(
            text: text,
            segments: segments,
            language: normalizedLang,
            duration: duration
        )
    }
}

private actor ElevenLabsSTTStreamingSession: STTStreamingSession {
    nonisolated let events: AsyncStream<STTEvent>
    private let continuation: AsyncStream<STTEvent>.Continuation

    private enum ConnectionPhase {
        case connecting
        case flushing
        case ready
        case finalizing
        case completed
        case closed
    }

    private let providerID: STTProviderID
    private let capabilities: STTProviderCapabilities
    private let request: URLRequest
    private let config: STTConfig
    private let transport: any WebSocketTransport
    private let healthRegistry: STTProviderHealthRegistry
    private let timings: ElevenLabsSTTTimings
    private let cloudGate: CloudEgressGate?
    private var cloudGateToken: UUID?

    private var phase: ConnectionPhase = .connecting
    private var socket: (any WebSocketSession)?
    private var socketClosed = false
    private var connectTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var sessionStartedWatchdogTask: Task<Void, Never>?
    private var finalizeWatchdogTask: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?

    private var pendingChunks: [Data] = []
    private var pendingFinish = false
    private var finalizeFrameSent = false
    private var receivedPostCommitTimestamped = false
    private var unpairedPreCommitPlains: [String] = []
    private var unpairedPostCommitPlains: [String] = []
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var outboundDrainTask: Task<Void, Never>?
    private var accumulatedFinals: [String] = []
    private var emittedFinalTranscript = false

    init(
        providerID: STTProviderID,
        capabilities: STTProviderCapabilities,
        request: URLRequest,
        config: STTConfig,
        transport: any WebSocketTransport,
        healthRegistry: STTProviderHealthRegistry,
        timings: ElevenLabsSTTTimings,
        cloudGate: CloudEgressGate? = nil
    ) {
        self.providerID = providerID
        self.capabilities = capabilities
        self.request = request
        self.config = config
        self.transport = transport
        self.healthRegistry = healthRegistry
        self.timings = timings
        self.cloudGate = cloudGate

        var streamContinuation: AsyncStream<STTEvent>.Continuation!
        self.events = AsyncStream<STTEvent> { streamContinuation = $0 }
        self.continuation = streamContinuation
    }

    func start() {
        cloudGateToken = cloudGate?.onBlock { [weak self] in
            Task { await self?.abortForLocalOnly() }
        }
        startSessionStartedWatchdogIfNeeded()
        connectTask = Task { [weak self] in
            await self?.establishConnection()
        }
    }

    private func abortForLocalOnly() async {
        guard phase != .closed && phase != .completed else { return }
        await handleFailure(.localOnlyBlocked)
    }

    private func establishConnection() async {
        guard cloudGate?.isAllowed ?? true else {
            await handleFailure(.localOnlyBlocked)
            return
        }
        do {
            let connectedSocket = try await DeadlineRace.runThrowing(
                seconds: timings.connectTimeoutSeconds,
                timeoutError: { STTProviderError.connectionTimeout },
                cancelGate: cloudGate,
                cancelGateError: { STTProviderError.localOnlyBlocked },
                onLateSuccess: { lateSocket in
                    await lateSocket.close(code: 1000, reason: nil)
                }
            ) { [transport, request] in
                try await transport.connect(request: request)
            }
            guard !Task.isCancelled, phase != .closed else {
                await connectedSocket.close(code: 1000, reason: nil)
                return
            }
            guard cloudGate?.isAllowed ?? true else {
                await connectedSocket.close(code: 1000, reason: nil)
                await handleFailure(.localOnlyBlocked)
                return
            }
            self.socket = connectedSocket
            startSessionStartedWatchdogIfNeeded()
            startPingLoop()
            receiveTask = Task { [weak self] in
                await self?.receiveLoop(socket: connectedSocket)
            }
        } catch let error as STTProviderError {
            guard !Task.isCancelled, phase != .closed else { return }
            await handleFailure(error)
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, phase != .closed else { return }
            await handleFailure(.connectionTimeout)
        }
    }

    func sendAudio(_ pcm16le: Data) async throws {
        guard phase != .closed && phase != .completed && phase != .finalizing && !pendingFinish else {
            return
        }
        guard !pcm16le.isEmpty else { return }

        let chunkSize = max(160, capabilities.sampleRate * 2 * capabilities.chunkDurationMs / 1000) // 3,200 B for 100ms @ 16kHz
        var slices: [Data] = []
        slices.reserveCapacity((pcm16le.count + chunkSize - 1) / chunkSize)
        var offset = pcm16le.startIndex
        while offset < pcm16le.endIndex {
            let end = min(pcm16le.endIndex, offset + chunkSize)
            slices.append(Data(pcm16le[offset..<end]))
            offset = end
        }

        let limit = (phase == .connecting) ? timings.maxConnectBufferChunks : timings.maxOutboundQueueDepth
        guard pendingChunks.count + slices.count <= limit else {
            await handleFailure(.sendQueueOverflow)
            throw STTProviderError.sendQueueOverflow
        }

        pendingChunks.append(contentsOf: slices)
        if phase == .connecting {
            return
        }
        startOutboundDrainIfNeeded()
    }

    func finishAudio() async throws {
        guard phase != .closed && phase != .completed && phase != .finalizing && !pendingFinish else { return }
        pendingFinish = true
        // Arm finalize deadline immediately on finishAudio() entry so stalled audio writes or handshake delays cannot exceed cap.
        startFinalizeWatchdogIfNeeded()
        if phase == .connecting {
            startSessionStartedWatchdogIfNeeded()
        } else {
            startOutboundDrainIfNeeded()
        }
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled || phase == .closed || phase == .completed || (phase == .finalizing && !pendingFinish) {
                    continuation.resume()
                    return
                }
                finishWaiters.append(continuation)
            }
        } onCancel: {
            Task { await self.resumeFinishWaiters() }
        }
    }

    private func resumeFinishWaiters() {
        let waiters = finishWaiters
        finishWaiters.removeAll(keepingCapacity: false)
        for waiter in waiters {
            waiter.resume()
        }
    }

    private func startSessionStartedWatchdogIfNeeded() {
        guard phase == .connecting, sessionStartedWatchdogTask == nil else { return }
        let timeout = max(0.05, timings.sessionStartedTimeoutSeconds)
        sessionStartedWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.handleSessionStartedTimeout()
        }
    }

    private func startFinalizeWatchdogIfNeeded() {
        guard finalizeWatchdogTask == nil, phase != .closed && phase != .completed else { return }
        let finalizeCap = max(0.05, timings.finalizeTimeoutSeconds)
        finalizeWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(finalizeCap))
            guard !Task.isCancelled else { return }
            await self?.handleFinalizeTimeout()
        }
    }

    private func handleSessionStartedTimeout() async {
        guard phase == .connecting else { return }
        await handleFailure(.connectionTimeout)
    }

    private func startOutboundDrainIfNeeded() {
        guard outboundDrainTask == nil else { return }
        outboundDrainTask = Task { [weak self] in
            await self?.drainOutboundLoop()
        }
    }

    private func drainOutboundLoop() async {
        defer { outboundDrainTask = nil }
        while !Task.isCancelled {
            guard phase == .flushing || phase == .ready, let socket else {
                return
            }
            if !pendingChunks.isEmpty {
                guard cloudGate?.isAllowed ?? true else {
                    await handleFailure(.localOnlyBlocked)
                    return
                }
                let chunk = pendingChunks.removeFirst()
                do {
                    let frame = try ElevenLabsSTTAdapter.makeInputAudioChunkJSON(
                        chunk,
                        commit: false,
                        sampleRate: config.sampleRate
                    )
                    guard cloudGate?.isAllowed ?? true else {
                        await handleFailure(.localOnlyBlocked)
                        return
                    }
                    try await socket.send(.text(frame))
                    guard !Task.isCancelled, phase == .flushing || phase == .ready else {
                        return
                    }
                    continuation.yield(.audioAccepted(bytes: chunk.count))
                } catch {
                    guard !Task.isCancelled, phase != .closed && phase != .completed else { return }
                    await handleFailure(.transportDropped)
                    return
                }
                continue
            }
            if phase == .flushing {
                phase = .ready
            }
            if pendingFinish {
                pendingFinish = false
                await performFinalize()
                return
            }
            return
        }
    }

    private func performFinalize() async {
        guard phase == .ready, let socket else { return }
        guard cloudGate?.isAllowed ?? true else {
            await handleFailure(.localOnlyBlocked)
            return
        }
        startFinalizeWatchdogIfNeeded()

        do {
            let commitFrame = try ElevenLabsSTTAdapter.makeInputAudioChunkJSON(
                Data(),
                commit: true,
                sampleRate: config.sampleRate
            )
            // Allow already-buffered pre-commit receive frames to process while still in `.ready`.
            await Task.yield()
            guard !Task.isCancelled, phase == .ready else { return }
            guard cloudGate?.isAllowed ?? true else {
                await handleFailure(.localOnlyBlocked)
                return
            }
            phase = .finalizing
            receivedPostCommitTimestamped = false
            unpairedPostCommitPlains.removeAll(keepingCapacity: false)
            try await socket.send(.text(commitFrame))
            guard !Task.isCancelled, phase == .finalizing else { return }
            finalizeFrameSent = true
            resumeFinishWaiters()
            if receivedPostCommitTimestamped {
                await settleConfirmedCommit()
            }
        } catch {
            guard !Task.isCancelled, phase != .closed && phase != .completed else { return }
            await handleFailure(.transportDropped)
        }
    }

    func cancel() async {
        guard phase != .closed else { return }
        phase = .closed
        pendingChunks.removeAll(keepingCapacity: false)
        pendingFinish = false
        unpairedPreCommitPlains.removeAll(keepingCapacity: false)
        unpairedPostCommitPlains.removeAll(keepingCapacity: false)
        detachCloudGateHandler()
        cancelTimers()
        outboundDrainTask?.cancel()
        outboundDrainTask = nil
        connectTask?.cancel()
        receiveTask?.cancel()
        drainTask?.cancel()
        resumeFinishWaiters()
        let ownedSocket = takeStoredSocketForClose()
        await closeOwnedSocket(ownedSocket, code: 1000, reason: "cancelled")
        continuation.yield(.closed)
        continuation.finish()
    }

    private func receiveLoop(socket: any WebSocketSession) async {
        do {
            while !Task.isCancelled && phase != .closed {
                let message = try await socket.receive()
                guard !Task.isCancelled && phase != .closed else { break }
                guard case .text(let jsonText) = message else { continue }
                await handleServerMessage(jsonText)
                if phase == .closed { break }
            }
        } catch {
            if !Task.isCancelled && phase != .closed && phase != .completed {
                await handleFailure(.transportDropped)
            }
        }
    }

    private func handleServerMessage(_ jsonText: String) async {
        guard !Task.isCancelled, phase != .closed else { return }
        guard let data = jsonText.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let messageType = object["message_type"] as? String else {
            return
        }

        switch messageType {
        case "session_started":
            guard phase == .connecting else { return }
            sessionStartedWatchdogTask?.cancel()
            sessionStartedWatchdogTask = nil
            phase = .flushing
            startOutboundDrainIfNeeded()

        case "partial_transcript":
            guard config.wantsPartialResults,
                  let text = object["text"] as? String,
                  !text.isEmpty else {
                return
            }
            continuation.yield(.partial(text))

        case "committed_transcript":
            let text = (object["text"] as? String) ?? ""
            if !text.isEmpty {
                accumulatedFinals.append(text)
                if phase == .finalizing {
                    unpairedPostCommitPlains.append(text)
                } else {
                    unpairedPreCommitPlains.append(text)
                }
                continuation.yield(.final(text))
            }

        case "committed_transcript_with_timestamps":
            let text = (object["text"] as? String) ?? ""
            if !text.isEmpty, let preIdx = unpairedPreCommitPlains.firstIndex(of: text) {
                unpairedPreCommitPlains.removeSubrange(0...preIdx)
                // Delayed companion for an earlier pre-commit plain segment:
                // deduplicate that segment without confirming post-commit finalization.
                return
            }

            let isPostCommitPairedDuplicate: Bool
            var hasNewerUnpairedPostCommitPlain = false
            if phase == .finalizing,
               !text.isEmpty,
               let postIdx = unpairedPostCommitPlains.firstIndex(of: text) {
                hasNewerUnpairedPostCommitPlain = postIdx < (unpairedPostCommitPlains.count - 1)
                unpairedPostCommitPlains.removeSubrange(0...postIdx)
                isPostCommitPairedDuplicate = true
            } else {
                isPostCommitPairedDuplicate = false
            }

            if !text.isEmpty && !isPostCommitPairedDuplicate {
                accumulatedFinals.append(text)
                continuation.yield(.final(text))
            }

            if phase == .finalizing && !hasNewerUnpairedPostCommitPlain {
                unpairedPostCommitPlains.removeAll(keepingCapacity: false)
                receivedPostCommitTimestamped = true
                if finalizeFrameSent {
                    await settleConfirmedCommit()
                }
            }

        case "auth_error":
            await handleFailure(.httpStatus(401), disableHealthReason: "HTTP_401")

        case "invalid_request", "error", "input_error", "transcriber_error", "quota_exceeded", "rate_limited":
            let rawMessage = (object["error"] as? String)
                ?? (object["message"] as? String)
                ?? messageType
            let statusCode = object["status_code"] as? Int
            if let statusCode, statusCode == 401 || statusCode == 403 || statusCode == 404 {
                await handleFailure(.httpStatus(statusCode), disableHealthReason: "HTTP_\(statusCode)")
                return
            }
            let code = object["code"] as? Int ?? 1008
            await handleFailure(.protocolError(code: code, message: ErrorSanitizer.sanitize(rawMessage)))

        default:
            break
        }
    }

    private func settleConfirmedCommit() async {
        guard phase == .finalizing, finalizeFrameSent, !emittedFinalTranscript else { return }
        let joined = STTFragmentJoiner.join(accumulatedFinals, rule: capabilities.fragmentJoinRule)
        if joined.isEmpty {
            await handleFailure(.emptyTranscript)
        } else {
            await emitFinalAndDetachDrain()
        }
    }

    private func emitFinalAndDetachDrain() async {
        guard !emittedFinalTranscript else { return }
        let joined = STTFragmentJoiner.join(accumulatedFinals, rule: capabilities.fragmentJoinRule)
        guard !joined.isEmpty else { return }
        emittedFinalTranscript = true
        phase = .completed
        cancelTimers()
        resumeFinishWaiters()
        continuation.yield(.transcriptFinalized(joined))
        startIsolatedDrainTask()
    }

    private func handleFinalizeTimeout() async {
        guard phase != .closed && phase != .completed else { return }
        await handleFailure(.finalizeTimeout)
    }

    private func startIsolatedDrainTask() {
        guard drainTask == nil else { return }
        let drainTimeout = max(0.02, timings.postFinalDrainTimeoutSeconds)
        drainTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(drainTimeout))
            await self?.finishDrainAndClose()
        }
    }

    private func finishDrainAndClose() async {
        guard phase != .closed else { return }
        phase = .closed
        pendingChunks.removeAll(keepingCapacity: false)
        pendingFinish = false
        unpairedPreCommitPlains.removeAll(keepingCapacity: false)
        unpairedPostCommitPlains.removeAll(keepingCapacity: false)
        detachCloudGateHandler()
        cancelTimers()
        outboundDrainTask?.cancel()
        outboundDrainTask = nil
        connectTask?.cancel()
        receiveTask?.cancel()
        resumeFinishWaiters()
        let ownedSocket = takeStoredSocketForClose()
        await closeOwnedSocket(ownedSocket, code: 1000, reason: nil)
        continuation.yield(.closed)
        continuation.finish()
    }

    private func handleFailure(_ error: STTProviderError, disableHealthReason: String? = nil) async {
        guard !Task.isCancelled, phase != .closed else { return }
        let healthReason: String?
        if let disableHealthReason {
            healthReason = disableHealthReason
        } else if case .httpStatus(let code) = error, code == 401 || code == 403 || code == 404 {
            healthReason = "HTTP_\(code)"
        } else {
            healthReason = nil
        }
        phase = .closed
        pendingChunks.removeAll(keepingCapacity: false)
        pendingFinish = false
        unpairedPreCommitPlains.removeAll(keepingCapacity: false)
        unpairedPostCommitPlains.removeAll(keepingCapacity: false)
        detachCloudGateHandler()
        cancelTimers()
        outboundDrainTask?.cancel()
        outboundDrainTask = nil
        connectTask?.cancel()
        receiveTask?.cancel()
        drainTask?.cancel()
        resumeFinishWaiters()
        if let healthReason {
            await healthRegistry.disable(providerID, reason: healthReason)
        }
        // Emit terminal error before awaiting physical socket close so slow close handshakes never delay app recovery.
        continuation.yield(.error(error))
        let ownedSocket = takeStoredSocketForClose()
        await closeOwnedSocket(ownedSocket, code: 1000, reason: nil)
        continuation.yield(.closed)
        continuation.finish()
    }

    private func detachCloudGateHandler() {
        if let token = cloudGateToken {
            cloudGateToken = nil
            cloudGate?.removeHandler(token)
        }
    }

    /// Synchronously detaches stored socket ownership before any suspension point so close() runs at most once.
    private func takeStoredSocketForClose() -> (any WebSocketSession)? {
        guard !socketClosed, let ownedSocket = socket else {
            return nil
        }
        socketClosed = true
        socket = nil
        return ownedSocket
    }

    private func closeOwnedSocket(
        _ ownedSocket: (any WebSocketSession)?,
        code: Int,
        reason: String?
    ) async {
        guard let ownedSocket else { return }
        await ownedSocket.close(code: code, reason: reason)
    }

    private func startPingLoop() {
        let interval = max(1.0, timings.pingIntervalSeconds)
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .seconds(interval))
                guard !Task.isCancelled, let self else { break }
                let stillActive = await self.sendKeepalivePing()
                if !stillActive { break }
            }
        }
    }

    private func sendKeepalivePing() async -> Bool {
        guard phase == .flushing || phase == .ready || phase == .finalizing, let socket else { return false }
        do {
            try await socket.sendPing()
            return true
        } catch {
            return false
        }
    }

    private func cancelTimers() {
        pingTask?.cancel()
        pingTask = nil
        sessionStartedWatchdogTask?.cancel()
        sessionStartedWatchdogTask = nil
        finalizeWatchdogTask?.cancel()
        finalizeWatchdogTask = nil
    }
}
