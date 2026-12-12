import Foundation
import os

public final class CloudEgressGate: @unchecked Sendable {
    private struct State {
        var allowed: Bool
        var handlers: [UUID: @Sendable () -> Void] = [:]
    }

    private let lock: OSAllocatedUnfairLock<State>

    public init(allowed: Bool = true) {
        self.lock = OSAllocatedUnfairLock(initialState: State(allowed: allowed))
    }

    public var isAllowed: Bool {
        lock.withLock { $0.allowed }
    }

    public func block() {
        let pendingHandlers = lock.withLock { state -> [@Sendable () -> Void] in
            state.allowed = false
            let list = Array(state.handlers.values)
            state.handlers.removeAll(keepingCapacity: false)
            return list
        }
        for handler in pendingHandlers {
            handler()
        }
    }

    @discardableResult
    public func onBlock(_ handler: @escaping @Sendable () -> Void) -> UUID? {
        let token: UUID? = lock.withLock { state in
            guard state.allowed else { return nil }
            let id = UUID()
            state.handlers[id] = handler
            return id
        }
        if token == nil {
            handler()
        }
        return token
    }

    public func removeHandler(_ id: UUID) {
        _ = lock.withLock { $0.handlers.removeValue(forKey: id) }
    }
}

public struct CloudRequestGuards: Sendable {
    public let cloudGate: CloudEgressGate
    public let axContextGate: CloudEgressGate?
    public let hasAXContext: Bool
    public let axContextAllowedCheck: (@Sendable () async -> Bool)?

    public init(
        cloudGate: CloudEgressGate,
        axContextGate: CloudEgressGate? = nil,
        hasAXContext: Bool = false,
        axContextAllowedCheck: (@Sendable () async -> Bool)? = nil
    ) {
        self.cloudGate = cloudGate
        self.axContextGate = axContextGate
        self.hasAXContext = hasAXContext
        self.axContextAllowedCheck = axContextAllowedCheck
    }

    public var isAXContextGateAllowedNow: Bool {
        !hasAXContext || (axContextGate?.isAllowed ?? true)
    }

    public func isAXContextStillAllowed() async -> Bool {
        guard hasAXContext else { return true }
        guard axContextGate?.isAllowed ?? true else { return false }
        if let axContextAllowedCheck {
            let allowed = await axContextAllowedCheck()
            guard allowed else { return false }
        }
        return axContextGate?.isAllowed ?? true
    }
}

public enum CloudRequestPolicy {
    @TaskLocal public static var current: CloudRequestGuards?

    public static func isCloudAllowedNow() -> Bool {
        !Task.isCancelled && (current?.cloudGate.isAllowed ?? true)
    }

    /// Task inherits the request guards. Revoking the gate also cancels an in-flight transport.
    public static func runCancellableCloudOperation<T: Sendable>(
        blockedError: any Error = STTProviderError.localOnlyBlocked,
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try ensureCloudAllowed { blockedError }
        let gate = current?.cloudGate
        let child = Task {
            try ensureCloudAllowed { blockedError }
            return try await operation()
        }
        let token = gate?.onBlock { child.cancel() }
        defer { if let token { gate?.removeHandler(token) } }
        let result = await withTaskCancellationHandler {
            await child.result
        } onCancel: {
            child.cancel()
        }
        try ensureCloudAllowed { blockedError }
        return try result.get()
    }

    public static func ensureCloudAllowed(
        blockedError: () -> any Error = { STTProviderError.localOnlyBlocked }
    ) throws {
        try Task.checkCancellation()
        if let gate = current?.cloudGate, !gate.isAllowed {
            throw blockedError()
        }
    }
}

enum DeadlineRace {
    private final class RaceState<T: Sendable>: @unchecked Sendable {
        private struct Store {
            var settled = false
            var continuation: CheckedContinuation<T, any Error>?
            var pendingResult: Result<T, any Error>?
            var workTask: Task<Void, Never>?
            var timerTask: Task<Void, Never>?
            var cancelGate: CloudEgressGate?
            var cancelGateToken: UUID?
        }
        private let lock = OSAllocatedUnfairLock(initialState: Store())

        func installContinuation(_ cont: CheckedContinuation<T, any Error>) -> Result<T, any Error>? {
            lock.withLock { store in
                if let pending = store.pendingResult {
                    store.pendingResult = nil
                    store.settled = true
                    return pending
                }
                store.continuation = cont
                return nil
            }
        }

        func setTasks(work: Task<Void, Never>, timer: Task<Void, Never>) {
            let shouldCancel = lock.withLock { store -> Bool in
                if store.settled {
                    return true
                }
                store.workTask = work
                store.timerTask = timer
                return false
            }
            if shouldCancel {
                work.cancel()
                timer.cancel()
            }
        }

        func setGate(_ gate: CloudEgressGate, token: UUID) -> Bool {
            lock.withLock { store in
                if store.settled {
                    return false
                }
                store.cancelGate = gate
                store.cancelGateToken = token
                return true
            }
        }

        enum SettleAction {
            case resume(CheckedContinuation<T, any Error>, Task<Void, Never>?, Task<Void, Never>?, CloudEgressGate?, UUID?)
            case storedPending(Task<Void, Never>?, Task<Void, Never>?, CloudEgressGate?, UUID?)
            case alreadySettled
        }

        func trySettle(_ result: Result<T, any Error>) -> SettleAction {
            lock.withLock { store in
                if store.settled {
                    return .alreadySettled
                }
                store.settled = true
                let w = store.workTask
                let t = store.timerTask
                let gate = store.cancelGate
                let token = store.cancelGateToken
                store.workTask = nil
                store.timerTask = nil
                store.cancelGate = nil
                store.cancelGateToken = nil
                if let cont = store.continuation {
                    store.continuation = nil
                    return .resume(cont, w, t, gate, token)
                } else {
                    store.pendingResult = result
                    return .storedPending(w, t, gate, token)
                }
            }
        }
    }

    static func remainingSeconds(until deadline: ContinuousClock.Instant) -> Double {
        let duration = ContinuousClock.now.duration(to: deadline)
        let (sec, atto) = duration.components
        return Double(sec) + Double(atto) / 1_000_000_000_000_000_000.0
    }

    static func runThrowing<T: Sendable>(
        seconds: Double,
        timeoutError: @escaping @Sendable () -> any Error,
        cancelGate: CloudEgressGate? = nil,
        cancelGateError: (@Sendable () -> any Error)? = nil,
        onLateSuccess: (@Sendable (T) async -> Void)? = nil,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let clamped = max(0.001, seconds)
        let state = RaceState<T>()

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(throwing: CancellationError())
                    return
                }
                if let cancelGate, !cancelGate.isAllowed {
                    continuation.resume(throwing: (cancelGateError ?? timeoutError)())
                    return
                }
                if let pending = state.installContinuation(continuation) {
                    continuation.resume(with: pending)
                    return
                }

                let gateToken = cancelGate?.onBlock {
                    let err = (cancelGateError ?? timeoutError)()
                    switch state.trySettle(.failure(err)) {
                    case .resume(let cont, let work, let timer, _, _):
                        work?.cancel()
                        timer?.cancel()
                        cont.resume(throwing: err)
                    case .storedPending(let work, let timer, _, _):
                        work?.cancel()
                        timer?.cancel()
                    case .alreadySettled:
                        break
                    }
                }
                if let cancelGate, let gateToken, !state.setGate(cancelGate, token: gateToken) {
                    cancelGate.removeHandler(gateToken)
                }

                let workTask = Task {
                    do {
                        let value = try await operation()
                        switch state.trySettle(.success(value)) {
                        case .resume(let cont, _, let timer, let gate, let token):
                            timer?.cancel()
                            if let gate, let token { gate.removeHandler(token) }
                            cont.resume(returning: value)
                        case .storedPending(_, let timer, let gate, let token):
                            timer?.cancel()
                            if let gate, let token { gate.removeHandler(token) }
                        case .alreadySettled:
                            if let onLateSuccess {
                                await onLateSuccess(value)
                            }
                        }
                    } catch {
                        switch state.trySettle(.failure(error)) {
                        case .resume(let cont, _, let timer, let gate, let token):
                            timer?.cancel()
                            if let gate, let token { gate.removeHandler(token) }
                            cont.resume(throwing: error)
                        case .storedPending(_, let timer, let gate, let token):
                            timer?.cancel()
                            if let gate, let token { gate.removeHandler(token) }
                        case .alreadySettled:
                            break
                        }
                    }
                }

                let timerTask = Task {
                    try? await Task.sleep(for: .seconds(clamped))
                    guard !Task.isCancelled else { return }
                    let err = timeoutError()
                    switch state.trySettle(.failure(err)) {
                    case .resume(let cont, let work, _, let gate, let token):
                        work?.cancel()
                        if let gate, let token { gate.removeHandler(token) }
                        cont.resume(throwing: err)
                    case .storedPending(let work, _, let gate, let token):
                        work?.cancel()
                        if let gate, let token { gate.removeHandler(token) }
                    case .alreadySettled:
                        break
                    }
                }

                state.setTasks(work: workTask, timer: timerTask)
            }
        } onCancel: {
            switch state.trySettle(.failure(CancellationError())) {
            case .resume(let cont, let work, let timer, let gate, let token):
                work?.cancel()
                timer?.cancel()
                if let gate, let token { gate.removeHandler(token) }
                cont.resume(throwing: CancellationError())
            case .storedPending(let work, let timer, let gate, let token):
                work?.cancel()
                timer?.cancel()
                if let gate, let token { gate.removeHandler(token) }
            case .alreadySettled:
                break
            }
        }
    }
}

public enum STTVendorGroup: String, Equatable, Sendable {
    case livekit
    case elevenLabs
    case cartesiaDirect
    case groq
    case appleLocal
    case qwen3Local
}

public enum STTProviderID: String, Codable, CaseIterable, Sendable {
    case livekitDeepgram
    case livekitCartesia
    case elevenLabsScribe
    case cartesiaDirect
    case groqWhisperLegacy
    case appleOnDevice
    case qwen3LocalMLX

    public var isCloudProvider: Bool {
        self != .appleOnDevice && self != .qwen3LocalMLX
    }

    public var isLocalProvider: Bool { !isCloudProvider }

    public var isLiveKitInference: Bool {
        self == .livekitDeepgram || self == .livekitCartesia
    }

    public var vendorGroup: STTVendorGroup {
        switch self {
        case .livekitDeepgram, .livekitCartesia:
            return .livekit
        case .elevenLabsScribe:
            return .elevenLabs
        case .cartesiaDirect:
            return .cartesiaDirect
        case .groqWhisperLegacy:
            return .groq
        case .appleOnDevice:
            return .appleLocal
        case .qwen3LocalMLX:
            return .qwen3Local
        }
    }
}

public enum FragmentJoinRule: String, Codable, Sendable {
    case spaceSeparated
    case preserveLeadingSpaceFragment
}

public enum STTFragmentJoiner {
    public static func join(_ fragments: [String], rule: FragmentJoinRule) -> String {
        switch rule {
        case .spaceSeparated:
            return fragments
                .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                .filter { !$0.isEmpty }
                .joined(separator: " ")
        case .preserveLeadingSpaceFragment:
            // Cartesia ink-whisper encodes inter-chunk spacing as leading spaces on delta strings.
            return fragments.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }
    }
}

public struct STTProviderCapabilities: Equatable, Sendable {
    public let supportsStreaming: Bool
    public let supportsBatch: Bool
    public let supportsInterim: Bool
    public let supportsExplicitFinalize: Bool
    public let emitsSessionFinalized: Bool
    public let fragmentJoinRule: FragmentJoinRule
    public let defaultLanguage: String
    public let sampleRate: Int
    public let chunkDurationMs: Int

    public init(
        supportsStreaming: Bool,
        supportsBatch: Bool,
        supportsInterim: Bool,
        supportsExplicitFinalize: Bool,
        emitsSessionFinalized: Bool,
        fragmentJoinRule: FragmentJoinRule,
        defaultLanguage: String,
        sampleRate: Int = 16_000,
        chunkDurationMs: Int = 50
    ) {
        self.supportsStreaming = supportsStreaming
        self.supportsBatch = supportsBatch
        self.supportsInterim = supportsInterim
        self.supportsExplicitFinalize = supportsExplicitFinalize
        self.emitsSessionFinalized = emitsSessionFinalized
        self.fragmentJoinRule = fragmentJoinRule
        self.defaultLanguage = defaultLanguage
        self.sampleRate = sampleRate
        self.chunkDurationMs = chunkDurationMs
    }

    public static let livekitDeepgram = STTProviderCapabilities(
        supportsStreaming: true,
        supportsBatch: false,
        supportsInterim: true,
        supportsExplicitFinalize: true,
        emitsSessionFinalized: false,
        fragmentJoinRule: .spaceSeparated,
        defaultLanguage: "multi",
        sampleRate: 16_000,
        chunkDurationMs: 50
    )

    public static let livekitCartesia = STTProviderCapabilities(
        supportsStreaming: true,
        supportsBatch: false,
        supportsInterim: false,
        supportsExplicitFinalize: true,
        emitsSessionFinalized: true,
        fragmentJoinRule: .preserveLeadingSpaceFragment,
        defaultLanguage: "ko",
        sampleRate: 16_000,
        chunkDurationMs: 50
    )

    public static let elevenLabsScribe = STTProviderCapabilities(
        supportsStreaming: true,
        supportsBatch: true,
        supportsInterim: true,
        supportsExplicitFinalize: true,
        emitsSessionFinalized: true,
        fragmentJoinRule: .spaceSeparated,
        defaultLanguage: "ko",
        sampleRate: 16_000,
        chunkDurationMs: 100
    )

    public static let cartesiaDirect = STTProviderCapabilities(
        supportsStreaming: true,
        supportsBatch: true,
        supportsInterim: false,
        supportsExplicitFinalize: true,
        emitsSessionFinalized: true,
        fragmentJoinRule: .preserveLeadingSpaceFragment,
        defaultLanguage: "ko",
        sampleRate: 16_000,
        chunkDurationMs: 100
    )

    public static let qwen3LocalMLX = STTProviderCapabilities(
        supportsStreaming: false,
        supportsBatch: true,
        supportsInterim: false,
        supportsExplicitFinalize: false,
        emitsSessionFinalized: false,
        fragmentJoinRule: .spaceSeparated,
        defaultLanguage: "ko",
        sampleRate: 16_000,
        chunkDurationMs: 50
    )
}

public struct STTConfig: Equatable, Sendable {
    public let operationID: UUID
    public let language: String
    public let spokenLanguages: [String]
    public let vocabulary: [String]
    public let recentText: String
    public let wantsPartialResults: Bool
    public let sampleRate: Int
    public let channels: Int
    public let bitsPerSample: Int
    public let mipOptOut: Bool

    public init(
        operationID: UUID = UUID(),
        language: String = "",
        spokenLanguages: [String] = ["ko", "en"],
        vocabulary: [String] = [],
        recentText: String = "",
        wantsPartialResults: Bool = true,
        sampleRate: Int = 16_000,
        channels: Int = 1,
        bitsPerSample: Int = 16,
        mipOptOut: Bool = true
    ) {
        self.operationID = operationID
        self.language = language
        self.spokenLanguages = spokenLanguages
        self.vocabulary = vocabulary
        self.recentText = recentText
        self.wantsPartialResults = wantsPartialResults
        self.sampleRate = sampleRate
        self.channels = channels
        self.bitsPerSample = bitsPerSample
        self.mipOptOut = mipOptOut
    }
}

public enum STTProviderError: Error, Equatable, Sendable {
    case httpStatus(Int)
    case modelDenied(String)
    case invalidHost
    case missingCredentials
    case providerDisabled(STTProviderID)
    case protocolError(code: Int?, message: String)
    case localOnlyBlocked
    case localModelNotInstalled(String)
    case connectionTimeout
    case finalizeTimeout
    case sendQueueOverflow
    case transportDropped
    case emptyTranscript
    case invalidWAVIntegrity
    case batchUnsupported
    case streamingUnsupported
}

public enum STTEvent: Equatable, Sendable {
    case audioAccepted(bytes: Int)
    case partial(String)
    case final(String)
    case transcriptFinalized(String)
    case error(STTProviderError)
    case closed
}

public enum WebSocketMessage: Equatable, Sendable {
    case text(String)
    case data(Data)
}

public protocol WebSocketSession: Sendable {
    func send(_ message: WebSocketMessage) async throws
    func receive() async throws -> WebSocketMessage
    func sendPing() async throws
    func close(code: Int, reason: String?) async
}

public protocol WebSocketTransport: Sendable {
    func connect(request: URLRequest) async throws -> any WebSocketSession
}

public protocol STTStreamingSession: Sendable {
    var events: AsyncStream<STTEvent> { get }
    func sendAudio(_ pcm16le: Data) async throws
    func finishAudio() async throws
    func cancel() async
}

public protocol STTProvider: Sendable {
    var id: STTProviderID { get }
    var capabilities: STTProviderCapabilities { get }
    func startStream(config: STTConfig) async throws -> any STTStreamingSession
    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult
}

public final class URLSessionWebSocketTransport: WebSocketTransport, @unchecked Sendable {
    private let session: URLSession
    private let delegate = WebSocketHTTPStatusDelegate()

    public init() {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        config.timeoutIntervalForResource = 180
        self.session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func connect(request: URLRequest) async throws -> any WebSocketSession {
        let task = session.webSocketTask(with: request)
        delegate.register(taskID: task.taskIdentifier)
        defer { delegate.unregister(taskID: task.taskIdentifier) }
        task.resume()
        do {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                task.sendPing { error in
                    if let error {
                        continuation.resume(throwing: error)
                    } else {
                        continuation.resume()
                    }
                }
            }
            return URLSessionWebSocketSession(task: task)
        } catch {
            task.cancel(with: .goingAway, reason: nil)
            if let httpStatus = delegate.httpStatus(for: task.taskIdentifier) {
                throw STTProviderError.httpStatus(httpStatus)
            }
            throw error
        }
    }
}

private final class URLSessionWebSocketSession: WebSocketSession, @unchecked Sendable {
    private let task: URLSessionWebSocketTask

    init(task: URLSessionWebSocketTask) {
        self.task = task
    }

    func send(_ message: WebSocketMessage) async throws {
        switch message {
        case .text(let text):
            try await task.send(.string(text))
        case .data(let data):
            try await task.send(.data(data))
        }
    }

    func receive() async throws -> WebSocketMessage {
        let msg = try await task.receive()
        switch msg {
        case .string(let text):
            return .text(text)
        case .data(let data):
            return .data(data)
        @unknown default:
            return .data(Data())
        }
    }

    func sendPing() async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            task.sendPing { error in
                if let error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    func close(code: Int, reason: String?) async {
        let closeCode = URLSessionWebSocketTask.CloseCode(rawValue: code) ?? .normalClosure
        task.cancel(with: closeCode, reason: reason.map { Data($0.utf8) })
    }
}

private final class WebSocketHTTPStatusDelegate: NSObject, URLSessionWebSocketDelegate, URLSessionTaskDelegate, @unchecked Sendable {
    private let statuses = OSAllocatedUnfairLock<[Int: Int]>(initialState: [:])

    func register(taskID: Int) {
        _ = statuses.withLock { $0.removeValue(forKey: taskID) }
    }

    func unregister(taskID: Int) {
        _ = statuses.withLock { $0.removeValue(forKey: taskID) }
    }

    func httpStatus(for taskID: Int) -> Int? {
        statuses.withLock { $0[taskID] }
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        statuses.withLock { $0[task.taskIdentifier] = response.statusCode }
        completionHandler(nil)
    }

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        didCompleteWithError error: (any Error)?
    ) {
        if let http = task.response as? HTTPURLResponse {
            statuses.withLock { $0[task.taskIdentifier] = http.statusCode }
        }
    }
}

public struct GroqBatchSTTAdapter: STTProvider {
    public let id: STTProviderID = .groqWhisperLegacy
    public let capabilities = STTProviderCapabilities(
        supportsStreaming: false,
        supportsBatch: true,
        supportsInterim: false,
        supportsExplicitFinalize: false,
        emitsSessionFinalized: false,
        fragmentJoinRule: .spaceSeparated,
        defaultLanguage: "ko",
        sampleRate: 16_000,
        chunkDurationMs: 50
    )

    private let transcriber: GroqTranscriber
    private let healthRegistry: STTProviderHealthRegistry?
    private let apiKeyProvider: @Sendable () async throws -> String

    public init(
        transcriber: GroqTranscriber = GroqTranscriber(),
        healthRegistry: STTProviderHealthRegistry? = nil,
        apiKeyProvider: @escaping @Sendable () async throws -> String
    ) {
        self.transcriber = transcriber
        self.healthRegistry = healthRegistry
        self.apiKeyProvider = apiKeyProvider
    }

    public func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        throw STTProviderError.streamingUnsupported
    }

    public func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        try CloudRequestPolicy.ensureCloudAllowed()
        if let healthRegistry, await healthRegistry.isDisabled(id) {
            throw STTProviderError.providerDisabled(id)
        }
        try CloudRequestPolicy.ensureCloudAllowed()
        let key = try await apiKeyProvider()
        try CloudRequestPolicy.ensureCloudAllowed()
        let audio = try PrivateAtomicFileIO.readRegularFileNoFollow(wavURL, maxBytes: 25_000_000)
        let context = DictationContext(
            language: config.language.isEmpty ? "ko" : config.language,
            vocabulary: config.vocabulary,
            recentText: config.recentText
        )
        try CloudRequestPolicy.ensureCloudAllowed()
        do {
            let result = try await transcriber.transcribeDetailed(audio: audio, key: key, context: context)
            try Task.checkCancellation()
            return result
        } catch is CancellationError {
            throw CancellationError()
        } catch VoiceDraftError.http(let code) {
            try Task.checkCancellation()
            if code == 401 || code == 403 || code == 404 {
                await healthRegistry?.disable(id, reason: "HTTP_\(code)")
                throw STTProviderError.httpStatus(code)
            }
            throw VoiceDraftError.http(code)
        }
    }
}
