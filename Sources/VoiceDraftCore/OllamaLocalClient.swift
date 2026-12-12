import Foundation

public struct OllamaLocalConfiguration: Codable, Equatable, Sendable {
    public var baseURLString: String
    public var modelName: String
    public var allowNonLoopback: Bool
    public var polishDeadlineSeconds: Double
    public var generateTimeoutSeconds: Double

    public init(
        baseURLString: String = "http://127.0.0.1:11434",
        modelName: String = "qwen3:8b",
        allowNonLoopback: Bool = false,
        polishDeadlineSeconds: Double = 8.0,
        generateTimeoutSeconds: Double = 120.0
    ) {
        self.baseURLString = baseURLString
        self.modelName = modelName
        self.allowNonLoopback = allowNonLoopback
        self.polishDeadlineSeconds = polishDeadlineSeconds
        self.generateTimeoutSeconds = generateTimeoutSeconds
    }
}

public enum OllamaEndpointValidator {
    public static func isLoopbackHost(_ host: String) -> Bool {
        if host.lowercased() == "localhost" || host == "::1" || host == "[::1]" { return true }
        let parts = host.split(separator: ".", omittingEmptySubsequences: false)
        return parts.count == 4 && parts.first == "127" && parts.allSatisfy { part in
            guard let octet = UInt8(part) else { return false }
            return String(octet) == part
        }
    }

    public static func isLocalModelName(_ name: String) -> Bool {
        let lower = name.lowercased()
        guard !lower.isEmpty, !lower.contains("://"), !lower.contains(where: \.isWhitespace) else { return false }
        // A cloud model may also have an explicit version tag, e.g. review-cloud:latest.
        let components = lower.split(separator: ":", omittingEmptySubsequences: false)
        return !components.dropFirst().contains("cloud") && !components.contains { $0.hasSuffix("-cloud") }
    }

    public static func validateBaseURL(_ raw: String, requireLoopback: Bool) throws -> URL {
        guard let components = URLComponents(string: raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              let scheme = components.scheme?.lowercased(), scheme == "http" || scheme == "https",
              components.user == nil, components.password == nil,
              let host = components.host, !host.isEmpty, let url = components.url else {
            throw LLMProviderError.invalidHost
        }
        if requireLoopback && !isLoopbackHost(host) {
            throw LLMProviderError.localOnlyBlocked
        }
        return url
    }
}

public struct OllamaLocalClient: DictationPostProcessor, LLMProvider {
    public let id: LLMProviderID = .ollamaLocal
    public let supportsVision = false

    private let configuration: OllamaLocalConfiguration
    private let configurationProvider: (@Sendable () async -> OllamaLocalConfiguration)?
    private let requireLoopbackProvider: (@Sendable () -> Bool)?
    private let transport: any HTTPDataTransport
    private let networkAllowed: Bool

    public init(
        configuration: OllamaLocalConfiguration = OllamaLocalConfiguration(),
        configurationProvider: (@Sendable () async -> OllamaLocalConfiguration)? = nil,
        requireLoopbackProvider: (@Sendable () -> Bool)? = nil,
        networkAllowed: Bool = true,
        // DeadlineRace bounds each operation. A 30 s resource cap would truncate slow generation.
        transport: any HTTPDataTransport = URLSessionHTTPDataTransport(timeoutSeconds: 30.0, resourceTimeoutSeconds: nil)
    ) {
        self.configuration = configuration
        self.configurationProvider = configurationProvider
        self.requireLoopbackProvider = requireLoopbackProvider
        self.transport = transport
        self.networkAllowed = networkAllowed
    }

    public func polish(
        text: String, mode: DictationMode, context: DictationContext, style: String
    ) async throws -> String {
        let outcome = try await checkedPolish(
            rawTranscript: text, mode: mode, language: context.language,
            spokenLanguages: context.spokenLanguages, vocabulary: context.vocabulary,
            recentText: context.recentText, style: style, customInstruction: nil,
            maskKoreanRRN: false, deadlineSeconds: .infinity, sttFinalInstant: nil
        )
        if outcome.usedFallback {
            throw LLMProviderError.guardRejected(outcome.fallbackReason, candidate: outcome.polishedCandidate ?? text)
        }
        return outcome.text
    }

    public func polish(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        vocabulary: [String],
        style: String,
        deadlineSeconds: Double = .infinity
    ) async -> PolishOutcome {
        await polishDetailed(
            rawTranscript: rawTranscript, mode: mode, language: language,
            spokenLanguages: DictationContext(language: language).spokenLanguages,
            vocabulary: vocabulary, recentText: "", style: style, deadlineSeconds: deadlineSeconds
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
        deadlineSeconds: Double = .infinity,
        sttFinalInstant: ContinuousClock.Instant? = nil
    ) async -> PolishOutcome {
        do {
            return try await checkedPolish(
                rawTranscript: rawTranscript, mode: mode, language: language,
                spokenLanguages: spokenLanguages, vocabulary: vocabulary,
                recentText: recentText, style: style, customInstruction: customInstruction,
                maskKoreanRRN: maskKoreanRRN, deadlineSeconds: deadlineSeconds,
                sttFinalInstant: sttFinalInstant
            )
        } catch {
            let reason: FallbackReason
            switch error {
            case LLMProviderError.timedOut, URLError.timedOut, is CancellationError:
                reason = .llmTimeout
            case URLError.notConnectedToInternet, URLError.networkConnectionLost, URLError.cannotConnectToHost:
                reason = .networkOffline
            default:
                reason = .llmError
            }
            return PolishOutcome(
                text: rawTranscript, rawTranscript: rawTranscript, usedFallback: true,
                fallbackReason: reason, providerID: id
            )
        }
    }

    private func checkedPolish(
        rawTranscript: String, mode: DictationMode, language: String, spokenLanguages: [String],
        vocabulary: [String], recentText: String, style: String, customInstruction: String?,
        maskKoreanRRN: Bool, deadlineSeconds: Double, sttFinalInstant: ContinuousClock.Instant?
    ) async throws -> PolishOutcome {
        guard mode != .verbatim, !rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return PolishOutcome(text: rawTranscript, rawTranscript: rawTranscript, providerID: id)
        }
        let anchor = sttFinalInstant ?? ContinuousClock.now
        func timing(_ seconds: Double) throws -> (deadline: ContinuousClock.Instant, remaining: Double) {
            let limit = min(seconds, deadlineSeconds)
            guard limit > 0, limit.isFinite else { throw LLMProviderError.timedOut }
            let deadline = anchor.advanced(by: .seconds(limit))
            let time = DeadlineRace.remainingSeconds(until: deadline)
            guard time > 0 else { throw LLMProviderError.timedOut }
            return (deadline, time)
        }
        let config: OllamaLocalConfiguration
        if let configurationProvider {
            config = try await DeadlineRace.runThrowing(
                seconds: timing(configuration.polishDeadlineSeconds).remaining,
                timeoutError: { LLMProviderError.timedOut }, operation: configurationProvider
            )
        } else {
            config = configuration
        }
        let (deadline, budget) = try timing(config.polishDeadlineSeconds)
        return try await withEndpoint(config, timeout: budget) { base in
            let guards = CloudRequestPolicy.current
            if let guards, !(await guards.isAXContextStillAllowed()) {
                throw LLMProviderError.localOnlyBlocked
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
            let request = try chatRequest(base, config: config, prompt: polish.prompt, timeout: budget)
            guard try polish.allowsBody(request.httpBody) else {
                return PolishOutcome(
                    text: rawTranscript, rawTranscript: rawTranscript, usedFallback: true,
                    fallbackReason: .protectedTokenMismatch, providerID: id
                )
            }
            if let guards, !(await guards.isAXContextStillAllowed()) {
                throw LLMProviderError.localOnlyBlocked
            }
            guard ContinuousClock.now < deadline else { throw LLMProviderError.timedOut }
            let data = try await send(request, config: config)
            guard ContinuousClock.now < deadline else { throw LLMProviderError.timedOut }
            let content = try Self.cleanedContent(data)
            guard let candidate = Self.firstJSONText(content) else {
                throw LLMProviderError.invalidResponse
            }
            return polish.validate(candidate, providerID: id)
        }
    }

    public func generate(task: String, input: String, images: [URL] = []) async throws -> String {
        guard images.isEmpty else { throw LLMProviderError.visionUnsupported }
        guard !input.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw WorkspaceError.emptyInput
        }
        let config = await configurationProvider?() ?? configuration
        return try await withEndpoint(config, timeout: config.generateTimeoutSeconds) { base in
            let request = try chatRequest(
                base, config: config, prompt: .generate(trustedTask: task, untrustedInput: input),
                timeout: config.generateTimeoutSeconds
            )
            let content = try Self.cleanedContent(await send(request, config: config))
            return Self.firstJSONText(content) ?? content
        }
    }

    private struct Model {
        let name: String
        let isLocalCandidate: Bool
        let needsDetails: Bool

        init(_ entry: [String: Any]) throws {
            guard let name = entry["name"] as? String else { throw LLMProviderError.invalidResponse }
            self.name = name
            let model = entry["model"] as? String ?? ""
            if let value = entry["model"], !(value is String || value is NSNull) {
                throw LLMProviderError.invalidResponse
            }
            isLocalCandidate = !Self.hasRemoteMetadata(entry) && OllamaEndpointValidator.isLocalModelName(name)
                && (model.isEmpty || OllamaEndpointValidator.isLocalModelName(model))
            needsDetails = model != name
        }

        // Check both top-level fields (including null) and nested or dotted model_info keys.
        static func hasRemoteMetadata(_ value: Any) -> Bool {
            if let array = value as? [Any] { return array.contains(where: hasRemoteMetadata) }
            guard let object = value as? [String: Any] else { return false }
            return object.contains { key, field in
                let key = key.lowercased()
                return key.contains("remote") || key.contains("proxy") || key.contains("cloud")
                    || hasRemoteMetadata(field)
            }
        }
    }

    private func installedModels(_ base: URL, config: OllamaLocalConfiguration) async throws -> [Model] {
        var request = URLRequest(url: base.appendingPathComponent("api/tags"))
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        let data = try await transmit(request, config: config)
        guard let tags = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let models = tags["models"] as? [[String: Any]] else {
            throw LLMProviderError.invalidResponse
        }
        return try models.map(Model.init)
    }

    private func verifiedLocal(_ model: Model, at base: URL, config: OllamaLocalConfiguration) async -> Bool {
        guard model.isLocalCandidate else { return false }
        guard model.needsDetails else { return true }

        // Never reuse the chat request here. Only the installed name may leave the editor.
        var request = URLRequest(url: base.appendingPathComponent("api/show"))
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        guard let body = try? JSONEncoder().encode(["model": model.name]) else { return false }
        request.httpBody = body
        guard let data = try? await transmit(request, config: config),
              let show = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              show["error"] == nil, !Model.hasRemoteMetadata(show) else { return false }
        for key in ["name", "model"] where show[key] != nil {
            guard show[key] as? String == model.name else { return false }
        }
        if let capabilities = show["capabilities"] {
            guard (capabilities as? [String])?.contains("completion") == true else { return false }
        }
        for key in ["details", "model_info", "modelinfo"] where show[key] != nil {
            guard show[key] is [String: Any] else { return false }
        }
        let details = show["details"] as? [String: Any]
        var hasArchitecture = false
        for key in ["model_info", "modelinfo"] {
            guard let info = show[key] as? [String: Any], let value = info["general.architecture"] else { continue }
            guard let architecture = value as? String, OllamaEndpointValidator.isLocalModelName(architecture),
                  !["remote", "proxy", "cloud"].contains(architecture.lowercased()) else { return false }
            hasArchitecture = true
        }
        if let format = details?["format"] {
            return ["gguf", "safetensors"].contains(format as? String ?? "")
        }
        return hasArchitecture
    }

    public func listInstalledModels() async throws -> [String] {
        let config = await configurationProvider?() ?? configuration
        return try await withEndpoint(config, timeout: 30) { base in
            let models = try await installedModels(base, config: config)
            guard requiresLoopback(config) else { return models.map(\.name) }
            var names: [String] = []
            for model in models {
                try Task.checkCancellation()
                if await verifiedLocal(model, at: base, config: config) { names.append(model.name) }
            }
            return names
        }
    }

    private func requiresLoopback(_ config: OllamaLocalConfiguration) -> Bool {
        !config.allowNonLoopback || (requireLoopbackProvider?() ?? false)
            || CloudRequestPolicy.current?.cloudGate.isAllowed == false
    }

    private func validatedBaseURL(_ config: OllamaLocalConfiguration) throws -> URL {
        try Task.checkCancellation()
        guard networkAllowed else { throw LLMProviderError.localOnlyBlocked }
        return try OllamaEndpointValidator.validateBaseURL(config.baseURLString, requireLoopback: requiresLoopback(config))
    }

    private func withEndpoint<T: Sendable>(
        _ config: OllamaLocalConfiguration, timeout: Double,
        operation: @escaping @Sendable (URL) async throws -> T
    ) async throws -> T {
        let base = try validatedBaseURL(config)
        guard timeout.isFinite, timeout > 0 else { throw LLMProviderError.timedOut }
        let local = requiresLoopback(config)
        return try await DeadlineRace.runThrowing(
            seconds: timeout,
            timeoutError: { LLMProviderError.timedOut },
            cancelGate: local ? nil : CloudRequestPolicy.current?.cloudGate,
            cancelGateError: { LLMProviderError.localOnlyBlocked }
        ) {
            try await operation(base)
        }
    }

    private func chatRequest(
        _ base: URL, config: OllamaLocalConfiguration, prompt: ChatPrompt, timeout: Double
    ) throws -> URLRequest {
        struct Body: Encodable {
            let model: String
            let temperature = 0.0
            let stream = false
            let messages: [ChatPrompt.Message]
        }
        var request = URLRequest(url: base.appendingPathComponent("v1/chat/completions"), timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONEncoder().encode(Body(model: config.modelName, messages: prompt.messages))
        return request
    }

    private func send(_ request: URLRequest, config: OllamaLocalConfiguration) async throws -> Data {
        let base = try validatedBaseURL(config)
        if requiresLoopback(config) {
            // A loopback daemon may proxy a cloud alias. Only send a body after a fresh,
            // unambiguous local installation check against the same daemon.
            guard OllamaEndpointValidator.isLocalModelName(config.modelName),
                  let matches = try? await installedModels(base, config: config).filter({ $0.name == config.modelName }),
                  matches.count == 1, let model = matches.first,
                  await verifiedLocal(model, at: base, config: config) else {
                throw LLMProviderError.localOnlyBlocked
            }
        }
        return try await transmit(request, config: config)
    }

    private func transmit(_ request: URLRequest, config: OllamaLocalConfiguration) async throws -> Data {
        // Recheck after asynchronous context resolution and immediately before transport.
        _ = try validatedBaseURL(config)
        guard CloudRequestPolicy.current?.isAXContextGateAllowedNow != false else {
            throw LLMProviderError.localOnlyBlocked
        }
        let (data, response) = try await transport.send(request)
        _ = try validatedBaseURL(config)
        guard CloudRequestPolicy.current?.isAXContextGateAllowedNow != false else {
            throw LLMProviderError.localOnlyBlocked
        }
        guard (200..<300).contains(response.statusCode) else {
            throw LLMProviderError.httpStatus(response.statusCode)
        }
        return data
    }

    private static func cleanedContent(_ data: Data) throws -> String {
        guard let raw = ChatCompletion.messageContent(data) else { throw LLMProviderError.invalidResponse }
        let cleaned = ChatCompletion.stripThoughtChannel(
            raw.replacingOccurrences(of: #"<think>[\s\S]*?</think>"#, with: "", options: .regularExpression)
        )
        guard !cleaned.isEmpty, !cleaned.contains("<think>"), !cleaned.contains("<|channel>thought") else {
            throw LLMProviderError.invalidResponse
        }
        return cleaned
    }

    /// Ignore explanatory prose around the first object, but never accept plain text as a polish.
    private static func firstJSONText(_ content: String) -> String? {
        guard let start = content.firstIndex(of: "{") else { return nil }
        var depth = 0
        var quoted = false
        var escaped = false
        for index in content.indices[start...] {
            let char = content[index]
            if escaped {
                escaped = false
            } else if quoted && char == "\\" {
                escaped = true
            } else if char == "\"" {
                quoted.toggle()
            } else if !quoted && char == "{" {
                depth += 1
            } else if !quoted && char == "}" {
                depth -= 1
                if depth == 0 {
                    return ChatCompletion.extractJSONText(from: String(content[start...index]))
                }
            }
        }
        return nil
    }
}
