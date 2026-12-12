import Foundation

public enum LLMProviderID: String, Codable, CaseIterable, Sendable {
    case livekitGemma4 = "livekit_gemma4_31b"
    case codexCLI = "codex_cli"
    case ollamaLocal = "ollama_local"
    case localOnlyRaw = "local_only_raw"
    case none = "none"

    public var isLocalLoopbackProvider: Bool { self == .ollamaLocal }

    public var displayTitle: String {
        switch self {
        case .livekitGemma4: "LiveKit Gemma 4 31B"
        case .codexCLI: "Codex CLI (로컬)"
        case .ollamaLocal: "Ollama (로컬)"
        case .localOnlyRaw: "원문 유지 (로컬 전용)"
        case .none: "다듬기 끄기 (원문)"
        }
    }
}

public struct PolishOutcome: Equatable, Sendable {
    public let text: String
    public let rawTranscript: String
    public let polishedCandidate: String?
    public let usedFallback: Bool
    public let fallbackReason: FallbackReason
    public let providerID: LLMProviderID

    public init(
        text: String,
        rawTranscript: String,
        polishedCandidate: String? = nil,
        usedFallback: Bool = false,
        fallbackReason: FallbackReason = .none,
        providerID: LLMProviderID = .livekitGemma4
    ) {
        self.text = text
        self.rawTranscript = rawTranscript
        self.polishedCandidate = polishedCandidate
        self.usedFallback = usedFallback
        self.fallbackReason = fallbackReason
        self.providerID = providerID
    }
}

public protocol HTTPDataTransport: Sendable {
    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public final class URLSessionHTTPDataTransport: HTTPDataTransport, @unchecked Sendable {
    private let session: URLSession

    public convenience init(timeoutSeconds: Double = 10.0) {
        self.init(timeoutSeconds: timeoutSeconds, resourceTimeoutSeconds: 30.0)
    }

    public init(timeoutSeconds: Double, resourceTimeoutSeconds: Double?) {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForRequest = timeoutSeconds
        if let resourceTimeoutSeconds {
            config.timeoutIntervalForResource = max(timeoutSeconds, resourceTimeoutSeconds)
        }
        self.session = URLSession(configuration: config, delegate: NoRedirectDelegate(), delegateQueue: nil)
    }

    deinit {
        session.invalidateAndCancel()
    }

    public func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw VoiceDraftError.invalidResponse
        }
        return (data, http)
    }
}

private final class NoRedirectDelegate: NSObject, URLSessionTaskDelegate, Sendable {
    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        completionHandler(nil)
    }
}

public protocol DictationPostProcessor: Sendable {
    func polish(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        vocabulary: [String],
        style: String,
        deadlineSeconds: Double
    ) async -> PolishOutcome

    func polishDetailed(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        spokenLanguages: [String],
        vocabulary: [String],
        recentText: String,
        style: String,
        customInstruction: String?,
        maskKoreanRRN: Bool,
        deadlineSeconds: Double,
        sttFinalInstant: ContinuousClock.Instant?
    ) async -> PolishOutcome
}

public extension DictationPostProcessor {
    func polishDetailed(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        spokenLanguages: [String],
        vocabulary: [String],
        recentText: String,
        style: String,
        customInstruction: String?,
        maskKoreanRRN: Bool,
        deadlineSeconds: Double
    ) async -> PolishOutcome {
        await polishDetailed(
            rawTranscript: rawTranscript, mode: mode, language: language,
            spokenLanguages: spokenLanguages, vocabulary: vocabulary, recentText: recentText,
            style: style, customInstruction: customInstruction, maskKoreanRRN: maskKoreanRRN,
            deadlineSeconds: deadlineSeconds, sttFinalInstant: nil
        )
    }

    func polishDetailed(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        spokenLanguages: [String],
        vocabulary: [String],
        recentText: String,
        style: String,
        customInstruction: String?,
        maskKoreanRRN: Bool,
        deadlineSeconds: Double,
        sttFinalInstant: ContinuousClock.Instant?
    ) async -> PolishOutcome {
        let clampedBudget = max(0.0, deadlineSeconds)
        let remaining: Double
        if let sttFinalInstant {
            let deadline = sttFinalInstant.advanced(by: .seconds(clampedBudget))
            remaining = DeadlineRace.remainingSeconds(until: deadline)
        } else {
            remaining = clampedBudget
        }
        if remaining <= 0 {
            return PolishOutcome(
                text: rawTranscript,
                rawTranscript: rawTranscript,
                usedFallback: true,
                fallbackReason: .llmTimeout,
                providerID: .livekitGemma4
            )
        }
        return await polish(
            rawTranscript: rawTranscript, mode: mode, language: language,
            vocabulary: vocabulary, style: style, deadlineSeconds: remaining
        )
    }
}

public typealias LiveKitGemmaLLM = LiveKitGemmaClient

public struct LiveKitGemmaClient: DictationPostProcessor, LLMProvider {
    public static let modelID = "google/gemma-4-31b-it"
    public static let defaultDeadlineSeconds: Double = 2.2
    public static let defaultGenerateTimeoutSeconds: Double = 120.0

    public let id: LLMProviderID = .livekitGemma4
    public let supportsVision: Bool = false

    private let credentialStore: any CredentialStore
    private let transport: any HTTPDataTransport

    public init(
        credentialStore: any CredentialStore,
        transport: any HTTPDataTransport = URLSessionHTTPDataTransport()
    ) {
        self.credentialStore = credentialStore
        self.transport = transport
    }

    public func polish(
        text: String,
        mode: DictationMode,
        context: DictationContext,
        style: String
    ) async throws -> String {
        let outcome = await polish(
            rawTranscript: text,
            mode: mode,
            language: context.language,
            spokenLanguages: context.spokenLanguages,
            vocabulary: context.vocabulary,
            recentText: context.recentText,
            style: style,
            customInstruction: nil,
            maskKoreanRRN: false,
            deadlineSeconds: Self.defaultDeadlineSeconds
        )
        if outcome.providerID == .localOnlyRaw {
            throw LLMProviderError.localOnlyBlocked
        }
        if outcome.usedFallback {
            throw LLMProviderError.guardRejected(outcome.fallbackReason, candidate: outcome.polishedCandidate ?? outcome.text)
        }
        return outcome.text
    }

    public func polish(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        vocabulary: [String],
        style: String,
        deadlineSeconds: Double = defaultDeadlineSeconds
    ) async -> PolishOutcome {
        await polish(
            rawTranscript: rawTranscript,
            mode: mode,
            language: language,
            spokenLanguages: language == "ko" ? ["ko", "en"] : (language.isEmpty ? [] : [language]),
            vocabulary: vocabulary,
            recentText: "",
            style: style,
            customInstruction: nil,
            maskKoreanRRN: false,
            deadlineSeconds: deadlineSeconds
        )
    }

    public func polish(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        spokenLanguages: [String],
        vocabulary: [String],
        recentText: String,
        style: String,
        customInstruction: String? = nil,
        maskKoreanRRN: Bool = false,
        deadlineSeconds: Double = defaultDeadlineSeconds
    ) async -> PolishOutcome {
        await polishDetailed(
            rawTranscript: rawTranscript,
            mode: mode,
            language: language,
            spokenLanguages: spokenLanguages,
            vocabulary: vocabulary,
            recentText: recentText,
            style: style,
            customInstruction: customInstruction,
            maskKoreanRRN: maskKoreanRRN,
            deadlineSeconds: deadlineSeconds
        )
    }

    public func polishDetailed(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        spokenLanguages: [String],
        vocabulary: [String],
        recentText: String,
        style: String,
        customInstruction: String? = nil,
        maskKoreanRRN: Bool = false,
        deadlineSeconds: Double = defaultDeadlineSeconds
    ) async -> PolishOutcome {
        await polishDetailed(
            rawTranscript: rawTranscript,
            mode: mode,
            language: language,
            spokenLanguages: spokenLanguages,
            vocabulary: vocabulary,
            recentText: recentText,
            style: style,
            customInstruction: customInstruction,
            maskKoreanRRN: maskKoreanRRN,
            deadlineSeconds: deadlineSeconds,
            sttFinalInstant: nil
        )
    }

    public func polishDetailed(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        spokenLanguages: [String],
        vocabulary: [String],
        recentText: String,
        style: String,
        customInstruction: String? = nil,
        maskKoreanRRN: Bool = false,
        deadlineSeconds: Double = defaultDeadlineSeconds,
        sttFinalInstant: ContinuousClock.Instant? = nil
    ) async -> PolishOutcome {
        let trimmedRaw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedRaw.isEmpty, mode != .verbatim else {
            return PolishOutcome(
                text: rawTranscript,
                rawTranscript: rawTranscript,
                usedFallback: false,
                fallbackReason: .none,
                providerID: mode == .verbatim ? .none : .livekitGemma4
            )
        }

        let guards = CloudRequestPolicy.current
        if guards?.cloudGate.isAllowed == false {
            return PolishOutcome(
                text: rawTranscript,
                rawTranscript: rawTranscript,
                polishedCandidate: nil,
                usedFallback: false,
                fallbackReason: .none,
                providerID: .localOnlyRaw
            )
        }

        let capSeconds = min(Self.defaultDeadlineSeconds, max(0.01, deadlineSeconds))
        let anchor = sttFinalInstant ?? ContinuousClock.now
        let hardDeadline = anchor.advanced(by: .seconds(capSeconds))
        let initialRemaining = DeadlineRace.remainingSeconds(until: hardDeadline)
        guard initialRemaining > 0 else {
            return PolishOutcome(
                text: rawTranscript,
                rawTranscript: rawTranscript,
                usedFallback: true,
                fallbackReason: .llmTimeout,
                providerID: .livekitGemma4
            )
        }

        do {
            return try await DeadlineRace.runThrowing(
                seconds: initialRemaining,
                timeoutError: { LLMProviderError.timedOut },
                cancelGate: guards?.cloudGate,
                cancelGateError: { LLMProviderError.localOnlyBlocked }
            ) { [self] in
                try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
                guard ContinuousClock.now < hardDeadline else {
                    throw LLMProviderError.timedOut
                }

                guard let polish = try GuardedPolish(
                    rawTranscript: rawTranscript, mode: mode, language: language,
                    spokenLanguages: spokenLanguages, vocabulary: vocabulary, recentText: recentText,
                    style: style, customInstruction: customInstruction, maskKoreanRRN: maskKoreanRRN
                ) else {
                    return PolishOutcome(
                        text: rawTranscript, rawTranscript: rawTranscript, usedFallback: true,
                        fallbackReason: .protectedTokenMismatch, providerID: id
                    )
                }

                try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
                guard ContinuousClock.now < hardDeadline else {
                    throw LLMProviderError.timedOut
                }

                if let guards, guards.hasAXContext {
                    let axAllowed = await guards.isAXContextStillAllowed()
                    try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
                    guard ContinuousClock.now < hardDeadline else {
                        throw LLMProviderError.timedOut
                    }
                    if !axAllowed || !guards.isAXContextGateAllowedNow {
                        return PolishOutcome(
                            text: rawTranscript,
                            rawTranscript: rawTranscript,
                            polishedCandidate: nil,
                            usedFallback: false,
                            fallbackReason: .none,
                            providerID: .none
                        )
                    }
                }

                let request = try await makeSignedChatRequest(polish.prompt)

                try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
                guard ContinuousClock.now < hardDeadline else {
                    throw LLMProviderError.timedOut
                }

                if let guards, guards.hasAXContext {
                    let axAllowed = await guards.isAXContextStillAllowed()
                    try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
                    guard ContinuousClock.now < hardDeadline else {
                        throw LLMProviderError.timedOut
                    }
                    if !axAllowed || !guards.isAXContextGateAllowedNow {
                        return PolishOutcome(
                            text: rawTranscript,
                            rawTranscript: rawTranscript,
                            polishedCandidate: nil,
                            usedFallback: false,
                            fallbackReason: .none,
                            providerID: .none
                        )
                    }
                }

                guard try polish.allowsBody(request.httpBody) else {
                    return PolishOutcome(
                        text: rawTranscript, rawTranscript: rawTranscript, usedFallback: true,
                        fallbackReason: .protectedTokenMismatch, providerID: id
                    )
                }

                try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
                if let guards, !guards.isAXContextGateAllowedNow {
                    return PolishOutcome(
                        text: rawTranscript,
                        rawTranscript: rawTranscript,
                        polishedCandidate: nil,
                        usedFallback: false,
                        fallbackReason: .none,
                        providerID: .none
                    )
                }
                guard ContinuousClock.now < hardDeadline else {
                    throw LLMProviderError.timedOut
                }

                let (data, http) = try await transport.send(request)
                try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
                if let guards, !guards.isAXContextGateAllowedNow {
                    return PolishOutcome(
                        text: rawTranscript,
                        rawTranscript: rawTranscript,
                        polishedCandidate: nil,
                        usedFallback: false,
                        fallbackReason: .none,
                        providerID: .none
                    )
                }
                guard ContinuousClock.now < hardDeadline else {
                    throw LLMProviderError.timedOut
                }

                guard (200..<300).contains(http.statusCode),
                      let maskedCandidate = Self.extractCandidateFromCompletionResponse(data) else {
                    return PolishOutcome(
                        text: rawTranscript,
                        rawTranscript: rawTranscript,
                        polishedCandidate: nil,
                        usedFallback: true,
                        fallbackReason: .llmError,
                        providerID: .livekitGemma4
                    )
                }

                return polish.validate(maskedCandidate, providerID: id)
            }
        } catch let error as LLMProviderError where error == .localOnlyBlocked {
            return PolishOutcome(
                text: rawTranscript,
                rawTranscript: rawTranscript,
                polishedCandidate: nil,
                usedFallback: false,
                fallbackReason: .none,
                providerID: .localOnlyRaw
            )
        } catch let sttErr as STTProviderError where sttErr == .localOnlyBlocked {
            return PolishOutcome(
                text: rawTranscript,
                rawTranscript: rawTranscript,
                polishedCandidate: nil,
                usedFallback: false,
                fallbackReason: .none,
                providerID: .localOnlyRaw
            )
        } catch let error as LLMProviderError where error == .timedOut {
            return PolishOutcome(
                text: rawTranscript,
                rawTranscript: rawTranscript,
                polishedCandidate: nil,
                usedFallback: true,
                fallbackReason: .llmTimeout,
                providerID: .livekitGemma4
            )
        } catch is CancellationError {
            if guards?.cloudGate.isAllowed == false {
                return PolishOutcome(
                    text: rawTranscript,
                    rawTranscript: rawTranscript,
                    polishedCandidate: nil,
                    usedFallback: false,
                    fallbackReason: .none,
                    providerID: .localOnlyRaw
                )
            }
            return PolishOutcome(
                text: rawTranscript,
                rawTranscript: rawTranscript,
                polishedCandidate: nil,
                usedFallback: true,
                fallbackReason: .llmTimeout,
                providerID: .livekitGemma4
            )
        } catch let urlErr as URLError where urlErr.code == .notConnectedToInternet || urlErr.code == .networkConnectionLost {
            return PolishOutcome(
                text: rawTranscript,
                rawTranscript: rawTranscript,
                polishedCandidate: nil,
                usedFallback: true,
                fallbackReason: .networkOffline,
                providerID: .livekitGemma4
            )
        } catch {
            return PolishOutcome(
                text: rawTranscript,
                rawTranscript: rawTranscript,
                polishedCandidate: nil,
                usedFallback: true,
                fallbackReason: .llmError,
                providerID: .livekitGemma4
            )
        }
    }

    public func generate(task: String, input: String, images: [URL] = []) async throws -> String {
        try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
        guard images.isEmpty else {
            throw LLMProviderError.visionUnsupported
        }
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceError.emptyInput
        }
        let guards = CloudRequestPolicy.current
        let (data, http) = try await DeadlineRace.runThrowing(
            seconds: Self.defaultGenerateTimeoutSeconds,
            timeoutError: { LLMProviderError.timedOut },
            cancelGate: guards?.cloudGate,
            cancelGateError: { LLMProviderError.localOnlyBlocked }
        ) { [self, transport, task, input] in
            try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
            let request = try await self.makeSignedChatRequest(.generate(trustedTask: task, untrustedInput: input))
            try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
            return try await transport.send(request)
        }
        guard (200..<300).contains(http.statusCode) else {
            throw LLMProviderError.httpStatus(http.statusCode)
        }
        guard let text = Self.extractCandidateFromCompletionResponse(data) else {
            throw LLMProviderError.invalidResponse
        }
        return text
    }

    // MARK: - Response Parsing

    public static func stripThoughtChannel(_ text: String) -> String {
        ChatCompletion.stripThoughtChannel(text)
    }

    public static func extractJSONText(from rawContent: String) -> String? {
        ChatCompletion.extractJSONText(from: rawContent)
    }

    public static func extractCandidateFromCompletionResponse(_ data: Data) -> String? {
        guard let content = ChatCompletion.messageContent(data) else { return nil }
        return extractJSONText(from: content)
    }

    // MARK: - Transport & Request Builders

    private func makeSignedChatRequest(_ prompt: ChatPrompt) async throws -> URLRequest {
        try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
        let creds = try await credentialStore.load()
        try CloudRequestPolicy.ensureCloudAllowed(blockedError: { LLMProviderError.localOnlyBlocked })
        guard let apiKey = creds.livekitAPIKey, let apiSecret = creds.livekitAPISecret else {
            throw LLMProviderError.missingCredentials
        }
        let host = try LiveKitHostPolicy.gatewayHost(from: creds.livekitURL)
        var components = URLComponents()
        components.scheme = "https"
        components.host = host
        components.path = "/v1/chat/completions"
        guard let url = components.url else {
            throw LLMProviderError.invalidHost
        }
        try LiveKitHostPolicy.validateGatewayURL(url)

        let jwt = try LiveKitJWT.sign(apiKey: apiKey, apiSecret: apiSecret, ttl: LiveKitJWT.defaultTTLSeconds)

        struct ResponseFormat: Encodable { let type: String }
        struct ChatBody: Encodable {
            let model: String
            let messages: [ChatPrompt.Message]
            let response_format: ResponseFormat
            let reasoning_effort: String
            let temperature: Double
        }

        let body = try JSONEncoder().encode(ChatBody(
            model: Self.modelID,
            messages: prompt.messages,
            response_format: ResponseFormat(type: "json_object"),
            reasoning_effort: "none",
            temperature: 0.1
        ))

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(jwt)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("VoiceDraft/0.2.0 (macOS)", forHTTPHeaderField: "User-Agent")
        request.httpBody = body
        return request
    }
}
