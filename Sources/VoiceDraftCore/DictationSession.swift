// Portions adapted from Muesli-HQ/muesli (native/MuesliNative/Sources/MuesliNativeApp/ShutdownDeadline.swift @ 51bf2884d7af522eb5e5906a6e92127153ea5c5c)
// Copyright (c) 2026 Pranav Hari
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: OSAllocatedUnfairLock single-shot guard, 1.5s quit deadline, and synchronous .committing latch.

import Foundation
import os

public enum ShutdownDeadline {
    @discardableResult
    public static func run(
        seconds: Double = 1.5,
        operation: @escaping @Sendable () async -> Void
    ) async -> Bool {
        let clampedSeconds = max(0.01, seconds)
        return await withCheckedContinuation { continuation in
            let settled = OSAllocatedUnfairLock(initialState: false)
            @Sendable func finish(_ completedInTime: Bool) {
                let shouldResume = settled.withLock { already -> Bool in
                    if already { return false }
                    already = true
                    return true
                }
                if shouldResume {
                    continuation.resume(returning: completedInTime)
                }
            }

            let workTask = Task {
                await operation()
                finish(true)
            }

            Task {
                try? await Task.sleep(for: .seconds(clampedSeconds))
                workTask.cancel()
                finish(false)
            }
        }
    }
}

public enum DictationSessionState: Equatable, Sendable {
    case idle
    case recording(operationID: UUID)
    case transcribing(operationID: UUID)
    case batchRecovering(operationID: UUID)
    case polishing(operationID: UUID)
    case committing(operationID: UUID)
    case resultPopup(operationID: UUID)
    case error(operationID: UUID, code: String)

    public var operationID: UUID? {
        switch self {
        case .idle:
            return nil
        case .recording(let id),
             .transcribing(let id),
             .batchRecovering(let id),
             .polishing(let id),
             .committing(let id),
             .resultPopup(let id),
             .error(let id, _):
            return id
        }
    }
}

public struct DictationCommitPayload: Equatable, Sendable {
    public let operationID: UUID
    public let text: String
    public let rawTranscript: String
    public let providerID: STTProviderID
    public let confidentialLocalOnly: Bool
    public let usedBatchRecovery: Bool

    public init(
        operationID: UUID,
        text: String,
        rawTranscript: String,
        providerID: STTProviderID,
        confidentialLocalOnly: Bool,
        usedBatchRecovery: Bool = false
    ) {
        self.operationID = operationID
        self.text = text
        self.rawTranscript = rawTranscript
        self.providerID = providerID
        self.confidentialLocalOnly = confidentialLocalOnly
        self.usedBatchRecovery = usedBatchRecovery
    }
}

public enum DictationCommitOutcome: Equatable, Sendable {
    case inserted
    case shownInResultPopup
    case duplicateIgnored
}

public protocol DictationCommitSink: Sendable {
    func commit(_ payload: DictationCommitPayload) async -> DictationCommitOutcome
}

@MainActor
public final class IdempotentCommitGuard {
    public private(set) var lastCommittedOperationID: UUID?
    private var committedIDs: [UUID] = []
    private var committedSet: Set<UUID> = []
    private let maxHistory: Int

    public init(maxHistory: Int = 256) {
        self.maxHistory = max(16, maxHistory)
    }

    public func tryAcquire(_ operationID: UUID) -> Bool {
        guard !committedSet.contains(operationID) else {
            return false
        }
        committedSet.insert(operationID)
        committedIDs.append(operationID)
        lastCommittedOperationID = operationID
        if committedIDs.count > maxHistory {
            let evicted = committedIDs.removeFirst()
            committedSet.remove(evicted)
        }
        return true
    }
}

public struct DictationTeardownHandlers: Sendable {
    public var closeWebSocket: (@Sendable () async -> Void)?
    public var cancelHTTP: (@Sendable () async -> Void)?
    public var closeWAV: (@Sendable () async -> Void)?
    public var stopAudio: (@Sendable () async -> Void)?
    public var resetHUD: (@Sendable () async -> Void)?

    public init(
        closeWebSocket: (@Sendable () async -> Void)? = nil,
        cancelHTTP: (@Sendable () async -> Void)? = nil,
        closeWAV: (@Sendable () async -> Void)? = nil,
        stopAudio: (@Sendable () async -> Void)? = nil,
        resetHUD: (@Sendable () async -> Void)? = nil
    ) {
        self.closeWebSocket = closeWebSocket
        self.cancelHTTP = cancelHTTP
        self.closeWAV = closeWAV
        self.stopAudio = stopAudio
        self.resetHUD = resetHUD
    }

    func executeAll() async {
        await stopAudio?()
        await closeWebSocket?()
        await cancelHTTP?()
        await closeWAV?()
        await resetHUD?()
    }
}

public struct DictationSessionToken: Equatable, Sendable {
    public let sessionID: UUID
    public let generation: UInt64
    public let operationID: UUID

    public init(sessionID: UUID, generation: UInt64, operationID: UUID) {
        self.sessionID = sessionID
        self.generation = generation
        self.operationID = operationID
    }
}

public actor DictationSession {
    public private(set) var state: DictationSessionState = .idle
    public private(set) var sessionID: UUID = UUID()
    public private(set) var generation: UInt64 = 0
    public private(set) var activeOperationID: UUID?
    public private(set) var confidentialLocalOnly: Bool = false
    private var committedOperations: Set<UUID> = []
    private var teardown: DictationTeardownHandlers = .init()

    public init() {}

    public func startRecording(
        confidentialLocalOnly: Bool,
        teardown: DictationTeardownHandlers = .init()
    ) -> DictationSessionToken {
        generation &+= 1
        sessionID = UUID()
        let operationID = UUID()
        activeOperationID = operationID
        self.confidentialLocalOnly = confidentialLocalOnly
        self.teardown = teardown
        state = .recording(operationID: operationID)
        return DictationSessionToken(sessionID: sessionID, generation: generation, operationID: operationID)
    }

    public func setConfidentialLocalOnly(_ value: Bool) {
        if activeOperationID != nil {
            if value {
                confidentialLocalOnly = true
            }
            return
        }
        confidentialLocalOnly = value
    }

    public func isCurrent(_ token: DictationSessionToken) -> Bool {
        sessionID == token.sessionID &&
            generation == token.generation &&
            activeOperationID == token.operationID
    }

    public func beginTranscribing(token: DictationSessionToken) -> Bool {
        guard isCurrent(token) else { return false }
        state = .transcribing(operationID: token.operationID)
        return true
    }

    public func beginBatchRecovering(token: DictationSessionToken) -> Bool {
        guard isCurrent(token) else { return false }
        state = .batchRecovering(operationID: token.operationID)
        return true
    }

    public func beginPolishing(token: DictationSessionToken) -> Bool {
        guard isCurrent(token) else { return false }
        state = .polishing(operationID: token.operationID)
        return true
    }

    public func markError(token: DictationSessionToken, code: String) -> Bool {
        guard isCurrent(token), !committedOperations.contains(token.operationID) else {
            return false
        }
        state = .error(operationID: token.operationID, code: code)
        return true
    }

    public func enforceCloudEgressAllowed() throws {
        if confidentialLocalOnly {
            throw STTProviderError.localOnlyBlocked
        }
    }

    public func hasCommitted(_ operationID: UUID) -> Bool {
        committedOperations.contains(operationID)
    }

    /// Synchronously latches `.committing(operationID)` BEFORE awaiting `sink.commit(payload)`.
    /// Prevents concurrent streaming `final`, timeout, and batch WAV recovery events from double-inserting.
    public func commitOnce(
        token: DictationSessionToken,
        payload: DictationCommitPayload,
        sink: any DictationCommitSink
    ) async -> DictationCommitOutcome {
        guard isCurrent(token),
              payload.operationID == token.operationID,
              !committedOperations.contains(payload.operationID) else {
            return .duplicateIgnored
        }

        // Synchronous latch before actor suspension.
        committedOperations.insert(payload.operationID)
        state = .committing(operationID: payload.operationID)

        let outcome = await sink.commit(payload)

        // Re-validate sessionID + generation after suspension before mutating terminal state.
        guard sessionID == token.sessionID, generation == token.generation else {
            return outcome
        }

        switch outcome {
        case .inserted:
            state = .idle
            activeOperationID = nil
        case .shownInResultPopup:
            state = .resultPopup(operationID: payload.operationID)
        case .duplicateIgnored:
            break
        }
        return outcome
    }

    public func cancel(matching token: DictationSessionToken) async {
        guard isCurrent(token) else { return }
        await cancel()
    }

    public func cancel() async {
        generation &+= 1
        activeOperationID = nil
        state = .idle
        let handlers = teardown
        teardown = .init()
        await handlers.executeAll()
    }

    @discardableResult
    public func terminateForAppQuit(timeoutSeconds: Double = 1.5) async -> Bool {
        generation &+= 1
        activeOperationID = nil
        state = .idle
        let handlers = teardown
        teardown = .init()
        return await ShutdownDeadline.run(seconds: timeoutSeconds) {
            await handlers.executeAll()
        }
    }
}
