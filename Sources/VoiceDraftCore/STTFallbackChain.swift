import Foundation

public actor STTProviderHealthRegistry {
    private var disabledReasons: [STTProviderID: String] = [:]

    public init() {}

    public func disable(_ provider: STTProviderID, reason: String) {
        disabledReasons[provider] = reason
    }

    public func isDisabled(_ provider: STTProviderID) -> Bool {
        disabledReasons[provider] != nil
    }

    public func disabledReason(_ provider: STTProviderID) -> String? {
        disabledReasons[provider]
    }

    public func reEnable(_ provider: STTProviderID) {
        disabledReasons.removeValue(forKey: provider)
    }

    public func reEnableAll() {
        disabledReasons.removeAll()
    }
}

public struct STTFallbackPolicy: Equatable, Sendable {
    public var primary: STTProviderID
    public var sameVendorFallback: STTProviderID?
    public var allowedCrossVendorFallbacks: Set<STTProviderID>
    public var confidentialLocalOnly: Bool

    public init(
        primary: STTProviderID = .livekitDeepgram,
        sameVendorFallback: STTProviderID? = .livekitCartesia,
        allowedCrossVendorFallbacks: Set<STTProviderID> = [],
        confidentialLocalOnly: Bool = false
    ) {
        self.primary = primary
        self.sameVendorFallback = sameVendorFallback
        self.allowedCrossVendorFallbacks = allowedCrossVendorFallbacks
        self.confidentialLocalOnly = confidentialLocalOnly
    }
}

public actor STTFallbackChain {
    private let policy: STTFallbackPolicy
    private let healthRegistry: STTProviderHealthRegistry

    public init(
        policy: STTFallbackPolicy = STTFallbackPolicy(),
        healthRegistry: STTProviderHealthRegistry = STTProviderHealthRegistry()
    ) {
        self.policy = policy
        self.healthRegistry = healthRegistry
    }

    public func resolvedPrimaryProvider() async -> STTProviderID {
        if policy.primary.isLocalProvider { return policy.primary }
        if policy.confidentialLocalOnly || !CloudRequestPolicy.isCloudAllowedNow() {
            return .appleOnDevice
        }
        let primaryDisabled = await healthRegistry.isDisabled(policy.primary)
        guard CloudRequestPolicy.isCloudAllowedNow() else { return .appleOnDevice }
        if !primaryDisabled {
            return policy.primary
        }
        if let sameVendor = policy.sameVendorFallback,
           sameVendor.vendorGroup == policy.primary.vendorGroup {
            let sameVendorDisabled = await healthRegistry.isDisabled(sameVendor)
            guard CloudRequestPolicy.isCloudAllowedNow() else { return .appleOnDevice }
            if !sameVendorDisabled {
                return sameVendor
            }
        }
        return policy.primary
    }

    /// Shared local-only route for imported audio and integrity-checked recovery WAVs.
    public static func transcribeLocalBatch(
        wavURL: URL, config: STTConfig, preferQwen: Bool,
        batchProviders: [STTProviderID: any STTProvider]
    ) async throws -> (provider: STTProviderID, result: TranscriptionResult) {
        try Task.checkCancellation()
        if preferQwen, let qwen = batchProviders[.qwen3LocalMLX],
           qwen.id == .qwen3LocalMLX, qwen.capabilities.supportsBatch {
            do {
                let result = try await qwen.transcribeBatch(wavURL: wavURL, config: config)
                try Task.checkCancellation()
                return (.qwen3LocalMLX, result)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                guard batchProviders[.appleOnDevice] != nil else { throw error }
            }
        }
        guard let local = batchProviders[.appleOnDevice], local.id == .appleOnDevice else {
            throw STTProviderError.localOnlyBlocked
        }
        let result = try await local.transcribeBatch(wavURL: wavURL, config: config)
        try Task.checkCancellation()
        return (.appleOnDevice, result)
    }

    /// Dual-Path local WAV single-shot recovery:
    /// Never merges streaming partial transcripts with batch output and never replays mid-utterance WS audio.
    public func recoverWithWAV(
        receipt: RecoveryWAVReceipt,
        config: STTConfig,
        recoveryStore: RecoveryAudioStore,
        batchProviders: [STTProviderID: any STTProvider],
        isLocalOnly: (@Sendable () async -> Bool)? = nil,
        beforeLocalBatch: (@Sendable (STTProviderID) async throws -> Void)? = nil
    ) async throws -> (provider: STTProviderID, result: TranscriptionResult) {
        try Task.checkCancellation()
        _ = try recoveryStore.verifyIntegrity(receipt: receipt)
        try Task.checkCancellation()

        func recoverLocally(preferQwen: Bool = false) async throws -> (STTProviderID, TranscriptionResult) {
            try await beforeLocalBatch?(preferQwen ? .qwen3LocalMLX : .appleOnDevice)
            return try await Self.transcribeLocalBatch(
                wavURL: receipt.url, config: config, preferQwen: preferQwen, batchProviders: batchProviders
            )
        }

        let liveLocalOnly = await isLocalOnly?() ?? false
        if policy.confidentialLocalOnly || policy.primary.isLocalProvider || liveLocalOnly || !CloudRequestPolicy.isCloudAllowedNow() {
            return try await recoverLocally(preferQwen: policy.primary == .qwen3LocalMLX)
        }

        let candidateOrder = await eligibleBatchCandidates(from: batchProviders)
        guard let selected = candidateOrder.first else {
            throw STTProviderError.batchUnsupported
        }

        try Task.checkCancellation()
        let postCandidateLocalOnly = await isLocalOnly?() ?? false
        if !CloudRequestPolicy.isCloudAllowedNow() || postCandidateLocalOnly {
            return try await recoverLocally()
        }
        if selected.id.isLocalProvider {
            return try await recoverLocally(preferQwen: selected.id == .qwen3LocalMLX)
        }

        do {
            let result = try await CloudRequestPolicy.runCancellableCloudOperation {
                try await selected.transcribeBatch(wavURL: receipt.url, config: config)
            }
            return (selected.id, result)
        } catch is CancellationError {
            if Task.isCancelled {
                throw CancellationError()
            }
            let liveNow = await isLocalOnly?() ?? false
            let becameLocalOnly = (CloudRequestPolicy.current?.cloudGate.isAllowed == false) || liveNow
            if becameLocalOnly {
                return try await recoverLocally()
            }
            throw CancellationError()
        } catch STTProviderError.localOnlyBlocked {
            return try await recoverLocally()
        } catch let error as STTProviderError {
            try Task.checkCancellation()
            if case .httpStatus(let code) = error, code == 401 || code == 403 || code == 404 {
                await healthRegistry.disable(selected.id, reason: "HTTP_\(code)")
            }
            throw error
        } catch VoiceDraftError.http(let code) {
            try Task.checkCancellation()
            if code == 401 || code == 403 || code == 404 {
                await healthRegistry.disable(selected.id, reason: "HTTP_\(code)")
                throw STTProviderError.httpStatus(code)
            }
            throw VoiceDraftError.http(code)
        }
    }

    private func eligibleBatchCandidates(from batchProviders: [STTProviderID: any STTProvider]) async -> [any STTProvider] {
        var candidates: [STTProviderID] = [policy.primary]
        if let same = policy.sameVendorFallback,
           same.vendorGroup == policy.primary.vendorGroup,
           !candidates.contains(same) {
            candidates.append(same)
        }
        let crossOrder: [STTProviderID] = [.elevenLabsScribe, .cartesiaDirect, .groqWhisperLegacy, .qwen3LocalMLX, .appleOnDevice]
        for providerID in crossOrder {
            if providerID == .appleOnDevice || policy.allowedCrossVendorFallbacks.contains(providerID) {
                if !candidates.contains(providerID) {
                    candidates.append(providerID)
                }
            }
        }
        var result: [any STTProvider] = []
        for id in candidates {
            if id.isCloudProvider {
                let disabled = await healthRegistry.isDisabled(id)
                if disabled { continue }
            }
            guard let provider = batchProviders[id], provider.id == id, provider.capabilities.supportsBatch else {
                continue
            }
            result.append(provider)
        }
        return result
    }
}

public struct MultiSTTProviderRouter: Sendable {
    public let healthRegistry: STTProviderHealthRegistry

    public init(healthRegistry: STTProviderHealthRegistry = STTProviderHealthRegistry()) {
        self.healthRegistry = healthRegistry
    }

    public func resolveActiveProvider(
        policy: STTFallbackPolicy,
        providerFactory: @Sendable (STTProviderID) -> any STTProvider
    ) async -> any STTProvider {
        let chain = STTFallbackChain(policy: policy, healthRegistry: healthRegistry)
        let resolvedID = await chain.resolvedPrimaryProvider()
        if resolvedID.isCloudProvider && !CloudRequestPolicy.isCloudAllowedNow() {
            return providerFactory(.appleOnDevice)
        }
        return providerFactory(resolvedID)
    }

    public func recoverWithWAV(
        receipt: RecoveryWAVReceipt,
        config: STTConfig,
        policy: STTFallbackPolicy,
        recoveryStore: RecoveryAudioStore,
        isLocalOnly: (@Sendable () async -> Bool)? = nil,
        beforeLocalBatch: (@Sendable (STTProviderID) async throws -> Void)? = nil,
        providerFactory: @Sendable (STTProviderID) -> any STTProvider
    ) async throws -> (provider: STTProviderID, result: TranscriptionResult) {
        let chain = STTFallbackChain(policy: policy, healthRegistry: healthRegistry)
        var batchProviders: [STTProviderID: any STTProvider] = [
            .appleOnDevice: providerFactory(.appleOnDevice)
        ]
        let liveLocalOnly = await isLocalOnly?() ?? false
        let localOnly = policy.confidentialLocalOnly || policy.primary.isLocalProvider || liveLocalOnly || !CloudRequestPolicy.isCloudAllowedNow()
        if policy.primary == .qwen3LocalMLX || (!localOnly && policy.allowedCrossVendorFallbacks.contains(.qwen3LocalMLX)) {
            let qwen = providerFactory(.qwen3LocalMLX)
            if qwen.id == .qwen3LocalMLX && qwen.capabilities.supportsBatch {
                batchProviders[.qwen3LocalMLX] = qwen
            }
        }
        if !localOnly {
            var candidateIDs: [STTProviderID] = [policy.primary]
            if let sameVendor = policy.sameVendorFallback,
               sameVendor.vendorGroup == policy.primary.vendorGroup,
               !candidateIDs.contains(sameVendor) {
                candidateIDs.append(sameVendor)
            }
            for cross in policy.allowedCrossVendorFallbacks where cross.isCloudProvider && !candidateIDs.contains(cross) {
                candidateIDs.append(cross)
            }
            for id in candidateIDs {
                let provider = providerFactory(id)
                if provider.capabilities.supportsBatch {
                    batchProviders[id] = provider
                }
            }
        }
        return try await chain.recoverWithWAV(
            receipt: receipt,
            config: config,
            recoveryStore: recoveryStore,
            batchProviders: batchProviders,
            isLocalOnly: isLocalOnly,
            beforeLocalBatch: beforeLocalBatch
        )
    }
}
