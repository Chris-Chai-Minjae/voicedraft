import Foundation

public enum CartesiaDirectModelCatalog {
    public static let inkWhisper = "ink-whisper"
    public static let apiVersion = "2026-08-14"

    public static func validateModel(_ model: String) throws {
        let normalized = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalized.contains("ink-2") {
            throw STTProviderError.modelDenied(model)
        }
        guard normalized == inkWhisper else {
            throw STTProviderError.modelDenied(model)
        }
    }
}

public struct CartesiaDirectSTTTimings: Sendable {
    public var connectTimeoutSeconds: Double
    public var pingIntervalSeconds: Double
    public var finalizeTimeoutSeconds: Double
    public var postFinalDrainTimeoutSeconds: Double
    public var maxConnectBufferChunks: Int
    public var maxOutboundQueueDepth: Int

    public init(
        connectTimeoutSeconds: Double = 2.5,
        pingIntervalSeconds: Double = 12.0,
        finalizeTimeoutSeconds: Double = 3.0,
        postFinalDrainTimeoutSeconds: Double = 0.5,
        maxConnectBufferChunks: Int = 60,
        maxOutboundQueueDepth: Int = 120
    ) {
        self.connectTimeoutSeconds = connectTimeoutSeconds
        self.pingIntervalSeconds = pingIntervalSeconds
        self.finalizeTimeoutSeconds = finalizeTimeoutSeconds
        self.postFinalDrainTimeoutSeconds = postFinalDrainTimeoutSeconds
        self.maxConnectBufferChunks = maxConnectBufferChunks
        self.maxOutboundQueueDepth = maxOutboundQueueDepth
    }
}

public enum CartesiaDirectHostPolicy {
    public static let apiHost = "api.cartesia.ai"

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

public struct CartesiaDirectSTTAdapter: STTProvider {
    public let model: String
    public let id: STTProviderID = .cartesiaDirect
    public let capabilities: STTProviderCapabilities = .cartesiaDirect

    private let credentialStore: any CredentialStore
    private let wsTransport: any WebSocketTransport
    private let httpTransport: any HTTPDataTransport
    private let healthRegistry: STTProviderHealthRegistry
    private let timings: CartesiaDirectSTTTimings

    public init(
        model: String = CartesiaDirectModelCatalog.inkWhisper,
        credentialStore: any CredentialStore,
        wsTransport: any WebSocketTransport = URLSessionWebSocketTransport(),
        httpTransport: any HTTPDataTransport = URLSessionHTTPDataTransport(timeoutSeconds: 30.0),
        healthRegistry: STTProviderHealthRegistry = STTProviderHealthRegistry(),
        timings: CartesiaDirectSTTTimings = CartesiaDirectSTTTimings()
    ) {
        self.model = model
        self.credentialStore = credentialStore
        self.wsTransport = wsTransport
        self.httpTransport = httpTransport
        self.healthRegistry = healthRegistry
        self.timings = timings
    }

    public func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        try CloudRequestPolicy.ensureCloudAllowed()
        try CartesiaDirectModelCatalog.validateModel(model)
        if await healthRegistry.isDisabled(id) {
            throw STTProviderError.providerDisabled(id)
        }
        try CloudRequestPolicy.ensureCloudAllowed()
        let creds = try await credentialStore.load()
        try CloudRequestPolicy.ensureCloudAllowed()
        guard let apiKey = creds.cartesiaAPIKey, !apiKey.isEmpty else {
            throw STTProviderError.missingCredentials
        }
        let requestURL = try Self.makeWebSocketURL(model: model, config: config)
        try CartesiaDirectHostPolicy.validateURL(requestURL)
        try CloudRequestPolicy.ensureCloudAllowed()

        var request = URLRequest(url: requestURL)
        request.setValue(apiKey, forHTTPHeaderField: "X-API-Key")
        request.setValue(CartesiaDirectModelCatalog.apiVersion, forHTTPHeaderField: "Cartesia-Version")
        request.setValue("VoiceDraft/0.2.0 (macOS)", forHTTPHeaderField: "User-Agent")

        let session = CartesiaDirectSTTStreamingSession(
            providerID: id,
            capabilities: capabilities,
            request: request,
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
        try CartesiaDirectModelCatalog.validateModel(model)
        if await healthRegistry.isDisabled(id) {
            throw STTProviderError.providerDisabled(id)
        }
        try CloudRequestPolicy.ensureCloudAllowed()
        let creds = try await credentialStore.load()
        try CloudRequestPolicy.ensureCloudAllowed()
        guard let apiKey = creds.cartesiaAPIKey, !apiKey.isEmpty else {
            throw STTProviderError.missingCredentials
        }
        let wavData = try PrivateAtomicFileIO.readRegularFileNoFollow(wavURL, maxBytes: 25_000_000)
        guard !wavData.isEmpty else {
            throw VoiceDraftError.emptyAudio
        }

        let boundary = "VoiceDraft-Cartesia-\(UUID().uuidString)"
        let language = Self.resolvedLanguage(from: config)
        let body = try Self.makeBatchMultipartBody(
            wavData: wavData,
            model: model,
            language: language,
            boundary: boundary
        )
        let batchURL = try Self.makeBatchURL()
        try CartesiaDirectHostPolicy.validateURL(batchURL)

        var request = URLRequest(url: batchURL)
        request.httpMethod = "POST"
        request.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
        request.setValue(CartesiaDirectModelCatalog.apiVersion, forHTTPHeaderField: "Cartesia-Version")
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

    public static func makeWebSocketURL(model: String, config: STTConfig) throws -> URL {
        try CartesiaDirectModelCatalog.validateModel(model)
        var components = URLComponents()
        components.scheme = "wss"
        components.host = CartesiaDirectHostPolicy.apiHost
        components.path = "/stt/websocket"
        components.queryItems = [
            URLQueryItem(name: "model", value: model),
            URLQueryItem(name: "encoding", value: "pcm_s16le"),
            URLQueryItem(name: "sample_rate", value: "\(config.sampleRate)"),
            URLQueryItem(name: "language", value: resolvedLanguage(from: config)),
            URLQueryItem(name: "cartesia_version", value: CartesiaDirectModelCatalog.apiVersion)
        ]
        guard let url = components.url else {
            throw STTProviderError.invalidHost
        }
        return url
    }

    public static func makeBatchURL() throws -> URL {
        guard let url = URL(string: "https://\(CartesiaDirectHostPolicy.apiHost)/stt") else {
            throw STTProviderError.invalidHost
        }
        return url
    }

    /// Cartesia ink-whisper encodes inter-segment spacing as leading spaces on delta strings;
    /// callers must concatenate directly without stripping individual segments.
    public static func concatenateFinalDeltas(_ deltas: [String]) -> String {
        deltas.joined()
    }

    public static func finalizedTranscript(from deltas: [String]) -> String {
        STTFragmentJoiner.join(deltas, rule: .preserveLeadingSpaceFragment)
    }

    public static func makeBatchMultipartBody(
        wavData: Data,
        model: String,
        language: String,
        boundary: String
    ) throws -> Data {
        try CartesiaDirectModelCatalog.validateModel(model)
        guard !wavData.isEmpty else {
            throw VoiceDraftError.emptyAudio
        }
        var form = Data()
        func appendField(_ name: String, _ value: String) {
            form.append(Data("--\(boundary)\r\nContent-Disposition: form-data; name=\"\(name)\"\r\n\r\n\(value)\r\n".utf8))
        }
        appendField("model", model)
        appendField("language", language)
        appendField("timestamp_granularities[]", "word")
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
            let word: String
            let start: Double?
            let end: Double?
        }
        struct BatchResponse: Decodable {
            let text: String
            let language: String?
            let duration: Double?
            let words: [WordItem]?
        }

        guard let response = try? JSONDecoder().decode(BatchResponse.self, from: data) else {
            throw VoiceDraftError.invalidResponse
        }
        let text = response.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw STTProviderError.emptyTranscript
        }

        let segments: [TranscriptSegment] = (response.words ?? []).compactMap { item in
            let clean = item.word.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !clean.isEmpty,
                  let start = item.start, let end = item.end,
                  start.isFinite, end.isFinite, start >= 0, end >= start else {
                return nil
            }
            return TranscriptSegment(start: start, end: end, text: clean)
        }

        let duration = response.duration.flatMap { $0.isFinite && $0 >= 0 ? $0 : nil }
            ?? segments.last?.end
            ?? 0
        return TranscriptionResult(
            text: text,
            segments: segments,
            language: response.language ?? fallbackLanguage,
            duration: duration
        )
    }
}

private final class GatedCartesiaWebSocketSession: WebSocketSession, @unchecked Sendable {
    private let base: any WebSocketSession
    private let cloudGate: CloudEgressGate?

    init(base: any WebSocketSession, cloudGate: CloudEgressGate?) {
        self.base = base
        self.cloudGate = cloudGate
    }

    private func ensureAllowed() throws {
        if let cloudGate, !cloudGate.isAllowed {
            throw STTProviderError.localOnlyBlocked
        }
    }

    func send(_ message: WebSocketMessage) async throws {
        try ensureAllowed()
        try await base.send(message)
    }

    func receive() async throws -> WebSocketMessage {
        try await base.receive()
    }

    func sendPing() async throws {
        try ensureAllowed()
        try await base.sendPing()
    }

    func close(code: Int, reason: String?) async {
        await base.close(code: code, reason: reason)
    }
}

private actor CartesiaDirectSTTStreamingSession: STTStreamingSession {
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
    private let transport: any WebSocketTransport
    private let healthRegistry: STTProviderHealthRegistry
    private let timings: CartesiaDirectSTTTimings
    private let cloudGate: CloudEgressGate?
    private var cloudGateToken: UUID?

    private var phase: ConnectionPhase = .connecting
    private var socket: (any WebSocketSession)?
    private var socketClosed = false
    private var connectTask: Task<Void, Never>?
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var connectWatchdogTask: Task<Void, Never>?
    private var finalizeWatchdogTask: Task<Void, Never>?
    private var drainTask: Task<Void, Never>?

    private var pendingChunks: [Data] = []
    private var pendingFinish = false
    private var finalizeFrameSent = false
    private var finishWaiters: [CheckedContinuation<Void, Never>] = []
    private var outboundDrainTask: Task<Void, Never>?
    private var accumulatedFinals: [String] = []
    private var emittedFinalTranscript = false

    init(
        providerID: STTProviderID,
        capabilities: STTProviderCapabilities,
        request: URLRequest,
        transport: any WebSocketTransport,
        healthRegistry: STTProviderHealthRegistry,
        timings: CartesiaDirectSTTTimings,
        cloudGate: CloudEgressGate? = nil
    ) {
        self.providerID = providerID
        self.capabilities = capabilities
        self.request = request
        self.transport = transport
        self.healthRegistry = healthRegistry
        self.timings = timings
        self.cloudGate = cloudGate

        var streamContinuation: AsyncStream<STTEvent>.Continuation!
        self.events = AsyncStream<STTEvent> { streamContinuation = $0 }
        self.continuation = streamContinuation
    }

    private var isCloudEgressAllowed: Bool {
        cloudGate?.isAllowed ?? true
    }

    func start() {
        guard isCloudEgressAllowed else {
            phase = .closed
            continuation.yield(.error(.localOnlyBlocked))
            continuation.yield(.closed)
            continuation.finish()
            return
        }
        cloudGateToken = cloudGate?.onBlock { [weak self] in
            Task { await self?.abortForLocalOnly() }
        }
        startConnectWatchdogIfNeeded()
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
            let gatedSocket = GatedCartesiaWebSocketSession(base: connectedSocket, cloudGate: cloudGate)
            self.socket = gatedSocket
            connectWatchdogTask?.cancel()
            connectWatchdogTask = nil
            phase = .flushing
            startPingLoop()
            receiveTask = Task { [weak self] in
                await self?.receiveLoop(socket: gatedSocket)
            }
            startOutboundDrainIfNeeded()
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
        guard cloudGate?.isAllowed ?? true else {
            await abortForLocalOnly()
            throw STTProviderError.localOnlyBlocked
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
        guard cloudGate?.isAllowed ?? true else {
            await abortForLocalOnly()
            throw STTProviderError.localOnlyBlocked
        }
        pendingFinish = true
        startFinalizeWatchdogIfNeeded()
        if phase == .connecting {
            startConnectWatchdogIfNeeded()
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

    private func startConnectWatchdogIfNeeded() {
        guard phase == .connecting, connectWatchdogTask == nil else { return }
        let timeout = max(0.05, timings.connectTimeoutSeconds)
        connectWatchdogTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(timeout))
            guard !Task.isCancelled else { return }
            await self?.handleConnectTimeout()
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

    private func handleConnectTimeout() async {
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
                    // Cartesia Direct requires raw binary WebSocket frames containing PCM16LE audio.
                    try await socket.send(.data(chunk))
                    guard !Task.isCancelled, phase == .flushing || phase == .ready else {
                        return
                    }
                    continuation.yield(.audioAccepted(bytes: chunk.count))
                } catch let error as STTProviderError where error == .localOnlyBlocked {
                    guard !Task.isCancelled, phase != .closed && phase != .completed else { return }
                    await handleFailure(.localOnlyBlocked)
                    return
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
        phase = .finalizing
        startFinalizeWatchdogIfNeeded()

        do {
            try await socket.send(.text(#"{"type":"finalize"}"#))
            guard !Task.isCancelled, phase == .finalizing else { return }
            finalizeFrameSent = true
            resumeFinishWaiters()
        } catch let error as STTProviderError where error == .localOnlyBlocked {
            guard !Task.isCancelled, phase != .closed && phase != .completed else { return }
            await handleFailure(.localOnlyBlocked)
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
        detachCloudGateHandler()
        cancelTimers()
        outboundDrainTask?.cancel()
        outboundDrainTask = nil
        connectTask?.cancel()
        receiveTask?.cancel()
        drainTask?.cancel()
        resumeFinishWaiters()
        let ownedSocket = takeStoredSocketForClose()
        await closeOwnedSocket(ownedSocket, code: 1000, reason: "cancelled", sendCloseFrame: isCloudEgressAllowed)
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
              let type = object["type"] as? String else {
            return
        }

        switch type {
        case "transcript":
            let isFinal = (object["is_final"] as? Bool) ?? false
            guard isFinal, let text = object["text"] as? String, !text.isEmpty else {
                return
            }
            // Append raw non-stripped delta string so leading inter-segment spacing is preserved.
            accumulatedFinals.append(text)
            continuation.yield(.final(text))

        case "flush_done":
            let allowCloseFrame = isCloudEgressAllowed
            if !emittedFinalTranscript {
                let joined = CartesiaDirectSTTAdapter.finalizedTranscript(from: accumulatedFinals)
                if joined.isEmpty {
                    await handleFailure(.emptyTranscript)
                    return
                }
                await emitFinalAndDetachDrain(sendCloseFrame: allowCloseFrame)
            } else {
                await finishDrainAndClose(sendCloseFrame: allowCloseFrame)
            }

        case "done":
            if !emittedFinalTranscript && !accumulatedFinals.isEmpty {
                await emitFinalAndDetachDrain(sendCloseFrame: false)
            }
            await finishDrainAndClose(sendCloseFrame: false)

        case "error":
            let statusCode = object["status_code"] as? Int
            let errorCode = (object["error_code"] as? String)?.lowercased()
            let message = (object["message"] as? String) ?? (object["title"] as? String) ?? "Protocol error"
            if let statusCode, statusCode == 401 || statusCode == 403 || statusCode == 404 {
                await handleFailure(.httpStatus(statusCode), disableHealthReason: "HTTP_\(statusCode)")
                return
            }
            let disableReason = (errorCode == "model_not_found") ? "HTTP_404" : nil
            await handleFailure(
                .protocolError(code: statusCode, message: ErrorSanitizer.sanitize(message)),
                disableHealthReason: disableReason
            )

        default:
            break
        }
    }

    private func emitFinalAndDetachDrain(sendCloseFrame: Bool) async {
        guard !emittedFinalTranscript else { return }
        let joined = CartesiaDirectSTTAdapter.finalizedTranscript(from: accumulatedFinals)
        guard !joined.isEmpty else { return }
        emittedFinalTranscript = true
        phase = .completed
        cancelTimers()
        resumeFinishWaiters()
        continuation.yield(.transcriptFinalized(joined))
        startIsolatedDrainTask(sendCloseFrame: sendCloseFrame)
    }

    private func handleFinalizeTimeout() async {
        guard phase != .closed && phase != .completed else { return }
        await handleFailure(.finalizeTimeout)
    }

    private func startIsolatedDrainTask(sendCloseFrame: Bool) {
        guard drainTask == nil else { return }
        let drainTimeout = max(0.02, timings.postFinalDrainTimeoutSeconds)
        drainTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(drainTimeout))
            await self?.finishDrainAndClose(sendCloseFrame: sendCloseFrame)
        }
    }

    private func finishDrainAndClose(sendCloseFrame: Bool) async {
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
        resumeFinishWaiters()
        let ownedSocket = takeStoredSocketForClose()
        await closeOwnedSocket(ownedSocket, code: 1000, reason: nil, sendCloseFrame: sendCloseFrame && isCloudEgressAllowed)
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
        resumeFinishWaiters()
        if let healthReason {
            await healthRegistry.disable(providerID, reason: healthReason)
        }
        // Emit terminal error before awaiting physical socket close so slow close handshakes never delay app recovery.
        continuation.yield(.error(error))
        let ownedSocket = takeStoredSocketForClose()
        await closeOwnedSocket(ownedSocket, code: 1000, reason: nil, sendCloseFrame: false)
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
        if sendCloseFrame && isCloudEgressAllowed {
            _ = try? await DeadlineRace.runThrowing(
                seconds: 0.2,
                timeoutError: { STTProviderError.connectionTimeout },
                cancelGate: cloudGate,
                cancelGateError: { STTProviderError.localOnlyBlocked }
            ) {
                try await ownedSocket.send(.text(#"{"type":"close"}"#))
            }
        }
        await ownedSocket.close(code: code, reason: reason)
    }

    private func startPingLoop() {
        let interval = max(0.01, timings.pingIntervalSeconds)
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
        guard isCloudEgressAllowed else {
            await abortForLocalOnly()
            return false
        }
        do {
            try await socket.sendPing()
            return true
        } catch let error as STTProviderError where error == .localOnlyBlocked {
            await abortForLocalOnly()
            return false
        } catch {
            return false
        }
    }

    private func cancelTimers() {
        pingTask?.cancel()
        pingTask = nil
        connectWatchdogTask?.cancel()
        connectWatchdogTask = nil
        finalizeWatchdogTask?.cancel()
        finalizeWatchdogTask = nil
    }
}
