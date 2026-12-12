import Foundation

public struct LiveKitSTTTimings: Sendable {
    public var connectTimeoutSeconds: Double
    public var sessionCreatedTimeoutSeconds: Double
    public var pingIntervalSeconds: Double
    public var preFinalizeGraceSeconds: Double
    public var postFinalDrainTimeoutSeconds: Double
    public var maxDrainCapSeconds: Double
    public var finalizeTimeoutSeconds: Double
    public var maxConnectBufferChunks: Int
    public var maxOutboundQueueDepth: Int

    public init(
        connectTimeoutSeconds: Double = 2.5,
        sessionCreatedTimeoutSeconds: Double = 2.5,
        pingIntervalSeconds: Double = 12.0,
        preFinalizeGraceSeconds: Double = 0.30,
        postFinalDrainTimeoutSeconds: Double = 1.2,
        maxDrainCapSeconds: Double = 3.0,
        finalizeTimeoutSeconds: Double = 3.0,
        maxConnectBufferChunks: Int = 60,
        maxOutboundQueueDepth: Int = 120
    ) {
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.sessionCreatedTimeoutSeconds = sessionCreatedTimeoutSeconds
        self.pingIntervalSeconds = pingIntervalSeconds
        self.preFinalizeGraceSeconds = preFinalizeGraceSeconds
        self.postFinalDrainTimeoutSeconds = postFinalDrainTimeoutSeconds
        self.maxDrainCapSeconds = maxDrainCapSeconds
        self.finalizeTimeoutSeconds = finalizeTimeoutSeconds
        self.maxConnectBufferChunks = maxConnectBufferChunks
        self.maxOutboundQueueDepth = maxOutboundQueueDepth
    }
}

public enum LiveKitSTTModelCatalog {
    public static let deepgramNova3 = "deepgram/nova-3"
    public static let cartesiaInkWhisper = "cartesia/ink-whisper"
    public static let deniedModels: Set<String> = ["cartesia/ink-2"]

    public static func validateModel(_ model: String) throws {
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if deniedModels.contains(normalized) || normalized.contains("ink-2") {
            throw STTProviderError.modelDenied(model)
        }
        guard normalized == deepgramNova3 || normalized == cartesiaInkWhisper else {
            throw STTProviderError.modelDenied(model)
        }
    }

    public static func providerID(for model: String) -> STTProviderID {
        model.lowercased().contains("cartesia") ? .livekitCartesia : .livekitDeepgram
    }

    public static func capabilities(for model: String) -> STTProviderCapabilities {
        model.lowercased().contains("cartesia") ? .livekitCartesia : .livekitDeepgram
    }
}

public struct LiveKitSTTAdapter: STTProvider {
    public let model: String
    public let id: STTProviderID
    public let capabilities: STTProviderCapabilities

    private let credentialStore: any CredentialStore
    private let transport: any WebSocketTransport
    private let healthRegistry: STTProviderHealthRegistry
    private let timings: LiveKitSTTTimings

    public init(
        model: String = LiveKitSTTModelCatalog.deepgramNova3,
        credentialStore: any CredentialStore,
        transport: any WebSocketTransport = URLSessionWebSocketTransport(),
        healthRegistry: STTProviderHealthRegistry = STTProviderHealthRegistry(),
        timings: LiveKitSTTTimings = LiveKitSTTTimings()
    ) {
        self.model = model
        self.id = LiveKitSTTModelCatalog.providerID(for: model)
        self.capabilities = LiveKitSTTModelCatalog.capabilities(for: model)
        self.credentialStore = credentialStore
        self.transport = transport
        self.healthRegistry = healthRegistry
        self.timings = timings
    }

    public func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        try CloudRequestPolicy.ensureCloudAllowed()
        try LiveKitSTTModelCatalog.validateModel(model)
        if await healthRegistry.isDisabled(id) {
            throw STTProviderError.providerDisabled(id)
        }
        try CloudRequestPolicy.ensureCloudAllowed()
        let creds = try await credentialStore.load()
        try CloudRequestPolicy.ensureCloudAllowed()
        guard let apiKey = creds.livekitAPIKey, let apiSecret = creds.livekitAPISecret else {
            throw STTProviderError.missingCredentials
        }
        let host = try LiveKitHostPolicy.gatewayHost(from: creds.livekitURL)
        let requestURL = try Self.makeWebSocketURL(host: host, model: model)
        try LiveKitHostPolicy.validateGatewayURL(requestURL)
        try CloudRequestPolicy.ensureCloudAllowed()

        let jwt = try LiveKitJWT.sign(apiKey: apiKey, apiSecret: apiSecret, ttl: LiveKitJWT.defaultTTLSeconds)
        var request = URLRequest(url: requestURL)
        request.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
        request.setValue("VoiceDraft/0.2.0 (macOS)", forHTTPHeaderField: "User-Agent")

        let session = LiveKitSTTStreamingSession(
            model: model,
            providerID: id,
            capabilities: capabilities,
            request: request,
            config: config,
            transport: transport,
            healthRegistry: healthRegistry,
            timings: timings,
            cloudGate: CloudRequestPolicy.current?.cloudGate
        )
        await session.start()
        return session
    }

    public func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        throw STTProviderError.batchUnsupported
    }

    public static func makeWebSocketURL(host: String, model: String) throws -> URL {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "/&=?+")
        guard let encodedModel = model.addingPercentEncoding(withAllowedCharacters: allowed),
              let url = URL(string: "wss://\(host)/v1/stt?model=\(encodedModel)") else {
            throw STTProviderError.invalidHost
        }
        return url
    }

    public static func resolvedLanguage(for model: String, config: STTConfig) -> String {
        let trimmed = config.language.trimmingCharacters(in: .whitespacesAndNewlines)
        if model.lowercased().contains("cartesia") {
            if !trimmed.isEmpty && trimmed.lowercased() != "multi" {
                return trimmed
            }
            return "ko"
        }
        return trimmed.isEmpty ? "multi" : trimmed
    }

    public static func makeSessionCreateJSON(model: String, config: STTConfig) throws -> String {
        let payload: [String: Any] = [
            "type": "session.create",
            "handoff_protocol": 2,
            "model": model,
            "settings": [
                "sample_rate": "\(config.sampleRate)",
                "encoding": "pcm_s16le",
                "language": resolvedLanguage(for: model, config: config),
                "extra": [
                    "mip_opt_out": true
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    public static func makeInputAudioJSON(_ pcmChunk: Data) throws -> String {
        let payload: [String: Any] = [
            "type": "input_audio",
            "audio": pcmChunk.base64EncodedString()
        ]
        let data = try JSONSerialization.data(withJSONObject: payload, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    public static func joinFinalFragments(_ fragments: [String], rule: FragmentJoinRule) -> String {
        STTFragmentJoiner.join(fragments, rule: rule)
    }
}

private actor LiveKitSTTStreamingSession: STTStreamingSession {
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

    private let model: String
    private let providerID: STTProviderID
    private let capabilities: STTProviderCapabilities
    private let request: URLRequest
    private let config: STTConfig
    private let transport: any WebSocketTransport
    private let healthRegistry: STTProviderHealthRegistry
    private let timings: LiveKitSTTTimings
    private let cloudGate: CloudEgressGate?
    private var cloudGateToken: UUID?

    private var phase: ConnectionPhase = .connecting
    private var socket: (any WebSocketSession)?
    private var socketClosed = false
    private var connectTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var sessionCreatedWatchdogTask: Task<Void, Never>?
    private var finalizeWatchdogTask: Task<Void, Never>?
    private var preFinalizeGraceTask: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?

    private var pendingChunks: [Data] = []
    private var pendingFinish = false
    private var outboundDrainTask: Task<Void, Never>?
    private var accumulatedFinals: [String] = []
    private var hasPendingInterim = false
    private var pcmBytesSentSinceLastFinal = 0
    private var emittedFinalTranscript = false

    init(
        model: String,
        providerID: STTProviderID,
        capabilities: STTProviderCapabilities,
        request: URLRequest,
        config: STTConfig,
        transport: any WebSocketTransport,
        healthRegistry: STTProviderHealthRegistry,
        timings: LiveKitSTTTimings,
        cloudGate: CloudEgressGate? = nil
    ) {
        self.model = model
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
            // Arm the handshake deadline before awaiting socket send so stalled session.create writes still time out promptly.
            startSessionCreatedWatchdogIfNeeded()
            let createJSON = try LiveKitSTTAdapter.makeSessionCreateJSON(model: model, config: config)
            try await connectedSocket.send(.text(createJSON))
            guard !Task.isCancelled, phase != .closed else {
                await closeOwnedSocket(
                    takeStoredSocketForClose(),
                    code: 1000,
                    reason: nil,
                    sendCloseFrame: false
                )
                return
            }

            startPingLoop()
            receiveTask = Task { [weak self] in
                await self?.receiveLoop(socket: connectedSocket)
            }
        } catch let error as STTProviderError {
            await handleFailure(error)
        } catch {
            await handleFailure(.connectionTimeout)
        }
    }

    func sendAudio(_ pcm16le: Data) async throws {
        guard phase != .closed && phase != .completed && phase != .finalizing && !pendingFinish else {
            return
        }
        guard !pcm16le.isEmpty else { return }

        let chunkSize = max(160, capabilities.sampleRate * 2 * capabilities.chunkDurationMs / 1000) // 1,600 B for 50ms @ 16kHz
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
        guard phase != .closed && phase != .completed && phase != .finalizing else { return }
        pendingFinish = true
        if phase == .connecting {
            startSessionCreatedWatchdogIfNeeded()
            return
        }
        startOutboundDrainIfNeeded()
        if let drain = outboundDrainTask {
            await drain.value
        }
    }

    private func startSessionCreatedWatchdogIfNeeded() {
        guard phase == .connecting, sessionCreatedWatchdogTask == nil else { return }
        let timeout = max(0.05, timings.sessionCreatedTimeoutSeconds)
        sessionCreatedWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.handleSessionCreatedTimeout()
        }
    }

    private func handleSessionCreatedTimeout() async {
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
                    let frame = try LiveKitSTTAdapter.makeInputAudioJSON(chunk)
                    guard cloudGate?.isAllowed ?? true else {
                        await handleFailure(.localOnlyBlocked)
                        return
                    }
                    try await socket.send(.text(frame))
                    pcmBytesSentSinceLastFinal += chunk.count
                    continuation.yield(.audioAccepted(bytes: chunk.count))
                } catch {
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
        phase = .finalizing

        do {
            try await socket.send(.text(#"{"type":"session.finalize"}"#))
        } catch {
            await handleFailure(.transportDropped)
            return
        }

        // Deepgram pre-finalize isolation: if final_transcript already arrived before pause and no interim is pending,
        // emit transcriptFinalized after a short grace window without hanging for 3.0s.
        if !capabilities.emitsSessionFinalized &&
            !hasPendingInterim &&
            pcmBytesSentSinceLastFinal < 6_400 &&
            !accumulatedFinals.isEmpty {
            let grace = timings.preFinalizeGraceSeconds
            preFinalizeGraceTask = Task { [weak self] in
                try? await Task.sleep(for: .seconds(grace))
                guard !Task.isCancelled else { return }
                await self?.emitFinalAndDetachDrain()
            }
        }

        let finalizeCap = timings.finalizeTimeoutSeconds
        finalizeWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(finalizeCap))
            guard !Task.isCancelled else { return }
            await self?.handleFinalizeTimeout()
        }
    }

    func cancel() async {
        guard phase != .closed else { return }
        phase = .closed
        pendingChunks.removeAll(keepingCapacity: false)
        pendingFinish = false
        detachCloudGateHandler()
        cancelTimers()
        outboundDrainTask?.cancel()
        outboundDrainTask = nil
        connectTask?.cancel()
        receiveTask?.cancel()
        drainTask?.cancel()
        let ownedSocket = takeStoredSocketForClose()
        await closeOwnedSocket(
            ownedSocket,
            code: 1000,
            reason: "cancelled",
            sendCloseFrame: true
        )
        continuation.yield(.closed)
        continuation.finish()
    }

    private func receiveLoop(socket: any WebSocketSession) async {
        do {
            while !Task.isCancelled && phase != .closed {
                let message = try await socket.receive()
                guard case .text(let jsonText) = message else { continue }
                await handleServerMessage(jsonText)
                if phase == .closed { break }
            }
        } catch {
            if phase != .closed && phase != .completed {
                await handleFailure(.transportDropped)
            }
        }
    }

    private func handleServerMessage(_ jsonText: String) async {
        guard !Task.isCancelled, phase != .closed else { return }
        guard let data = jsonText.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let type = object["type"] as? String else {
            return
        }

        switch type {
        case "session.created":
            guard phase == .connecting else { return }
            sessionCreatedWatchdogTask?.cancel()
            sessionCreatedWatchdogTask = nil
            phase = .flushing
            startOutboundDrainIfNeeded()

        case "interim_transcript":
            guard capabilities.supportsInterim,
                  let text = object["transcript"] as? String else {
                return
            }
            hasPendingInterim = true
            continuation.yield(.partial(text))

        case "final_transcript":
            guard let text = object["transcript"] as? String else { return }
            hasPendingInterim = false
            pcmBytesSentSinceLastFinal = 0
            if !text.isEmpty {
                accumulatedFinals.append(text)
                continuation.yield(.final(text))
            }
            // For Deepgram (which omits `session.finalized`), emit downstream immediately once finalized after finishAudio().
            if phase == .finalizing && !capabilities.emitsSessionFinalized && !accumulatedFinals.isEmpty {
                await emitFinalAndDetachDrain()
            }

        case "session.finalized":
            if !emittedFinalTranscript {
                await emitFinalAndDetachDrain()
            }
            await finishDrainAndClose()

        case "session.closed":
            await finishDrainAndClose()

        case "error":
            let code = object["code"] as? Int
            let message = (object["message"] as? String) ?? "Protocol error"
            let disableReason = (code == 401 || code == 403 || code == 404 || code == 2004)
                ? "HTTP_\(code ?? 400)"
                : nil
            await handleFailure(
                .protocolError(code: code, message: ErrorSanitizer.sanitize(message)),
                disableHealthReason: disableReason
            )

        default:
            break
        }
    }

    private func emitFinalAndDetachDrain() async {
        guard !emittedFinalTranscript else { return }
        let joined = LiveKitSTTAdapter.joinFinalFragments(
            accumulatedFinals,
            rule: capabilities.fragmentJoinRule
        )
        guard !joined.isEmpty else { return }
        emittedFinalTranscript = true
        phase = .completed
        cancelTimers()
        continuation.yield(.transcriptFinalized(joined))
        startIsolatedDrainTask()
    }

    private func handleFinalizeTimeout() async {
        guard phase == .finalizing else { return }
        if !accumulatedFinals.isEmpty && !emittedFinalTranscript {
            await emitFinalAndDetachDrain()
            return
        }
        await handleFailure(.finalizeTimeout)
    }

    private func startIsolatedDrainTask() {
        guard drainTask == nil else { return }
        let drainTimeout = min(timings.postFinalDrainTimeoutSeconds, timings.maxDrainCapSeconds)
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
        detachCloudGateHandler()
        cancelTimers()
        outboundDrainTask?.cancel()
        outboundDrainTask = nil
        connectTask?.cancel()
        receiveTask?.cancel()
        let ownedSocket = takeStoredSocketForClose()
        await closeOwnedSocket(
            ownedSocket,
            code: 1000,
            reason: nil,
            sendCloseFrame: true
        )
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
        detachCloudGateHandler()
        cancelTimers()
        outboundDrainTask?.cancel()
        outboundDrainTask = nil
        connectTask?.cancel()
        receiveTask?.cancel()
        drainTask?.cancel()
        if let healthReason {
            await healthRegistry.disable(providerID, reason: healthReason)
        }
        // Emit terminal error before awaiting physical socket close so slow close handshakes never delay app recovery.
        continuation.yield(.error(error))
        let ownedSocket = takeStoredSocketForClose()
        await closeOwnedSocket(
            ownedSocket,
            code: 1000,
            reason: nil,
            sendCloseFrame: false
        )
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
        reason: String?,
        sendCloseFrame: Bool
    ) async {
        guard let ownedSocket else { return }
        if sendCloseFrame {
            try? await ownedSocket.send(.text(#"{"type":"session.close"}"#))
        }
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
        sessionCreatedWatchdogTask?.cancel()
        sessionCreatedWatchdogTask = nil
        finalizeWatchdogTask?.cancel()
        finalizeWatchdogTask = nil
        preFinalizeGraceTask?.cancel()
        preFinalizeGraceTask = nil
    }

    private func runWithTimeout<T: Sendable>(
        seconds: Double,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await operation() }
            group.addTask {
                try await Task.sleep(for: .seconds(max(0.05, seconds)))
                throw STTProviderError.connectionTimeout
            }
            guard let first = try await group.next() else {
                throw STTProviderError.connectionTimeout
            }
            group.cancelAll()
            return first
        }
    }
}
