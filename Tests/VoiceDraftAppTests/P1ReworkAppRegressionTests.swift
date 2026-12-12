import AppKit
import Carbon
import Foundation
import os
import VoiceDraftCore
import XCTest
@testable import VoiceDraft

// MARK: - Deterministic App-Layer Mocks

private actor ReworkAppCredStore: CredentialStore {
    let credentials: BYOKCredentials

    init(credentials: BYOKCredentials = BYOKCredentials(
        livekitURL: "wss://voicedraft.livekit.cloud",
        livekitAPIKey: "synthetic-lk-key",
        livekitAPISecret: "synthetic-lk-secret",
        elevenLabsAPIKey: "synthetic-el-token",
        cartesiaAPIKey: "synthetic-car-token"
    )) {
        self.credentials = credentials
    }

    func load() async throws -> BYOKCredentials { credentials }
    func save(_ credentials: BYOKCredentials) async throws {}
    func deleteAll() async throws {}
    func clearMemoryCache() async {}
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { credentials.isConfigured(slot) }
}

private final class GatedAppCredStore: CredentialStore, @unchecked Sendable {
    private struct State {
        var paused = true
        var loadCallCount = 0
        var waiters: [CheckedContinuation<Void, Never>] = []
    }

    private let lock = OSAllocatedUnfairLock(initialState: State())
    private let credentials: BYOKCredentials

    init(
        paused: Bool = true,
        credentials: BYOKCredentials = BYOKCredentials(
            livekitURL: "wss://voicedraft.livekit.cloud",
            livekitAPIKey: "synthetic-lk-key",
            livekitAPISecret: "synthetic-lk-secret",
            elevenLabsAPIKey: "synthetic-el-token",
            cartesiaAPIKey: "synthetic-car-token"
        )
    ) {
        self.credentials = credentials
        self.lock.withLock { $0.paused = paused }
    }

    func load() async throws -> BYOKCredentials {
        let shouldWait = lock.withLock { state -> Bool in
            state.loadCallCount += 1
            return state.paused
        }
        if shouldWait {
            await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
                let resumeNow = lock.withLock { state -> Bool in
                    if !state.paused { return true }
                    state.waiters.append(cont)
                    return false
                }
                if resumeNow {
                    cont.resume()
                }
            }
        }
        return credentials
    }

    func waitUntilLoadEntered(minCalls: Int = 1, timeout: Duration = .seconds(3)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if lock.withLock({ $0.loadCallCount >= minCalls }) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return lock.withLock { $0.loadCallCount >= minCalls }
    }

    func release() {
        let list = lock.withLock { state -> [CheckedContinuation<Void, Never>] in
            state.paused = false
            let copy = state.waiters
            state.waiters.removeAll()
            return copy
        }
        for cont in list {
            cont.resume()
        }
    }

    func save(_ credentials: BYOKCredentials) async throws {}
    func deleteAll() async throws {}
    func clearMemoryCache() async {}
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { credentials.isConfigured(slot) }
}

private final class RecordingAppHTTPTransport: HTTPDataTransport, @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[URLRequest]>(initialState: [])
    private let handler: @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)

    init(handler: @escaping @Sendable (URLRequest) throws -> (Data, HTTPURLResponse)) {
        self.handler = handler
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        lock.withLock { $0.append(request) }
        return try handler(request)
    }

    func snapshotRequests() -> [URLRequest] { lock.withLock { $0 } }
    func reset() { lock.withLock { $0.removeAll() } }
}

private struct AppNoOpWSTransport: WebSocketTransport {
    func connect(request: URLRequest) async throws -> any WebSocketSession {
        throw STTProviderError.connectionTimeout
    }
}

private final class ReworkControlledStreamingSession: STTStreamingSession, @unchecked Sendable {
    nonisolated let events: AsyncStream<STTEvent>
    private let continuation: AsyncStream<STTEvent>.Continuation
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())
    private let streamFinalText: String?
    private let failOnFinish: Bool

    struct State: Sendable {
        var sentAudioChunks: [(date: ContinuousClock.Instant, bytes: Int)] = []
        var cancelled = false
    }

    init(streamFinalText: String?, failOnFinish: Bool = false) {
        self.streamFinalText = streamFinalText
        self.failOnFinish = failOnFinish
        var c: AsyncStream<STTEvent>.Continuation!
        self.events = AsyncStream<STTEvent> { c = $0 }
        self.continuation = c
    }

    func sendAudio(_ pcm16le: Data) async throws {
        lock.withLock {
            $0.sentAudioChunks.append((ContinuousClock.now, pcm16le.count))
        }
    }

    func finishAudio() async throws {
        if failOnFinish {
            continuation.yield(.error(.transportDropped))
            continuation.yield(.closed)
            continuation.finish()
            return
        }
        if let streamFinalText {
            continuation.yield(.final(streamFinalText))
            continuation.yield(.transcriptFinalized(streamFinalText))
        }
        continuation.yield(.closed)
        continuation.finish()
    }

    func cancel() async {
        lock.withLock { $0.cancelled = true }
        continuation.yield(.closed)
        continuation.finish()
    }

    func chunkCount() -> Int {
        lock.withLock { $0.sentAudioChunks.count }
    }

    func chunkCount(after instant: ContinuousClock.Instant) -> Int {
        lock.withLock { state in
            state.sentAudioChunks.filter { $0.date > instant }.count
        }
    }
}

private final class ReworkSTTController: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    struct BatchBehavior: Sendable {
        var result: Result<TranscriptionResult, Error>
        var suspendUntilReleased = false
    }

    private struct State {
        var streamConfigs: [(STTProviderID, STTConfig)] = []
        var batchCalls: [(STTProviderID, STTConfig)] = []
        var activeSessions: [STTProviderID: [ReworkControlledStreamingSession]] = [:]
        var streamFinalByProvider: [STTProviderID: String?] = [:]
        var failStreamOnFinish = false
        var batchBehavior: [STTProviderID: BatchBehavior] = [:]
        var batchEntered = false
        var pendingBatchContinuation: CheckedContinuation<Result<TranscriptionResult, Error>, Never>?
        var releasedBatchResult: Result<TranscriptionResult, Error>?
    }

    func setFailStreamOnFinish(_ value: Bool) {
        lock.withLock { $0.failStreamOnFinish = value }
    }

    func setStreamFinal(_ text: String?, for id: STTProviderID) {
        lock.withLock { $0.streamFinalByProvider[id] = text }
    }

    func setBatchBehavior(_ behavior: BatchBehavior, for id: STTProviderID) {
        lock.withLock { $0.batchBehavior[id] = behavior }
    }

    func recordStream(_ id: STTProviderID, config: STTConfig, session: ReworkControlledStreamingSession) {
        lock.withLock {
            $0.streamConfigs.append((id, config))
            $0.activeSessions[id, default: []].append(session)
        }
    }

    func makeSession(for id: STTProviderID, config: STTConfig) -> ReworkControlledStreamingSession {
        let (finalText, fail) = lock.withLock { state -> (String?, Bool) in
            let ft = state.streamFinalByProvider[id] ?? nil
            return (ft, state.failStreamOnFinish)
        }
        let session = ReworkControlledStreamingSession(streamFinalText: finalText, failOnFinish: fail)
        recordStream(id, config: config, session: session)
        return session
    }

    func executeBatch(for id: STTProviderID, config: STTConfig) async throws -> TranscriptionResult {
        let behavior = lock.withLock { state -> BatchBehavior in
            state.batchCalls.append((id, config))
            return state.batchBehavior[id] ?? BatchBehavior(
                result: .success(TranscriptionResult(text: "\(id.rawValue)-배치", segments: [], language: config.language, duration: 0.3)),
                suspendUntilReleased: false
            )
        }
        if behavior.suspendUntilReleased {
            let outcome = await withCheckedContinuation { (cont: CheckedContinuation<Result<TranscriptionResult, Error>, Never>) in
                let immediate = lock.withLock { state -> Result<TranscriptionResult, Error>? in
                    state.batchEntered = true
                    if let pre = state.releasedBatchResult {
                        state.releasedBatchResult = nil
                        return pre
                    }
                    state.pendingBatchContinuation = cont
                    return nil
                }
                if let immediate {
                    cont.resume(returning: immediate)
                }
            }
            return try outcome.get()
        }
        return try behavior.result.get()
    }

    func waitUntilBatchEntered(timeout: Duration = .seconds(3)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if lock.withLock({ $0.batchEntered }) { return true }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return lock.withLock { $0.batchEntered }
    }

    func releaseBatch(with result: Result<TranscriptionResult, Error>) {
        let cont = lock.withLock { state -> CheckedContinuation<Result<TranscriptionResult, Error>, Never>? in
            if let waiter = state.pendingBatchContinuation {
                state.pendingBatchContinuation = nil
                return waiter
            }
            state.releasedBatchResult = result
            return nil
        }
        cont?.resume(returning: result)
    }

    func snapshotStreamCalls() -> [(STTProviderID, STTConfig)] { lock.withLock { $0.streamConfigs } }
    func snapshotBatchCalls() -> [(STTProviderID, STTConfig)] { lock.withLock { $0.batchCalls } }
    func sessions(for id: STTProviderID) -> [ReworkControlledStreamingSession] { lock.withLock { $0.activeSessions[id] ?? [] } }
}

private struct ReworkMockSTTProvider: STTProvider {
    let id: STTProviderID
    let capabilities: STTProviderCapabilities
    let controller: ReworkSTTController

    func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        guard capabilities.supportsStreaming else {
            throw STTProviderError.streamingUnsupported
        }
        return controller.makeSession(for: id, config: config)
    }

    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        try await controller.executeBatch(for: id, config: config)
    }
}

private actor ReworkLLMRecorder: DictationPostProcessor, LLMProvider {
    let id: LLMProviderID = .livekitGemma4
    let supportsVision = false

    struct PolishRecord: Sendable {
        let rawTranscript: String
        let recentText: String
        let deadlineSeconds: Double
        let sttFinalInstant: ContinuousClock.Instant?
    }

    struct GenerateRecord: Sendable {
        let task: String
        let input: String
    }

    private(set) var polishRecords: [PolishRecord] = []
    private(set) var generateRecords: [GenerateRecord] = []
    var polishOutcomeBuilder: @Sendable (String) -> PolishOutcome

    init(
        polishOutcomeBuilder: @escaping @Sendable (String) -> PolishOutcome = { raw in
            PolishOutcome(text: "다듬기: \(raw)", rawTranscript: raw, polishedCandidate: "다듬기: \(raw)", providerID: .livekitGemma4)
        }
    ) {
        self.polishOutcomeBuilder = polishOutcomeBuilder
    }

    func setPolishOutcomeBuilder(_ builder: @escaping @Sendable (String) -> PolishOutcome) {
        self.polishOutcomeBuilder = builder
    }

    func polish(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        vocabulary: [String],
        style: String,
        deadlineSeconds: Double
    ) async -> PolishOutcome {
        await polishDetailed(
            rawTranscript: rawTranscript,
            mode: mode,
            language: language,
            spokenLanguages: [language],
            vocabulary: vocabulary,
            recentText: "",
            style: style,
            customInstruction: nil,
            maskKoreanRRN: false,
            deadlineSeconds: deadlineSeconds,
            sttFinalInstant: nil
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
        polishRecords.append(PolishRecord(
            rawTranscript: rawTranscript,
            recentText: recentText,
            deadlineSeconds: deadlineSeconds,
            sttFinalInstant: sttFinalInstant
        ))
        return polishOutcomeBuilder(rawTranscript)
    }

    func polish(text: String, mode: DictationMode, context: DictationContext, style: String) async throws -> String {
        polishRecords.append(PolishRecord(rawTranscript: text, recentText: context.recentText, deadlineSeconds: 2.2, sttFinalInstant: nil))
        return "다듬기: \(text)"
    }

    func generate(task: String, input: String, images: [URL]) async throws -> String {
        generateRecords.append(GenerateRecord(task: task, input: input))
        return "Studio 응답"
    }
}

private final class ReworkAXBackend: AXInsertionBackend, AXSurroundingTextBackend, @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<State>

    private struct State {
        var target: AXTargetSnapshot?
        var revalidationResult: AXRevalidationResult
        var surroundingReadCount = 0
        var surroundingResponse: (before: String, after: String)? = ("AX_BEFORE_CONTEXT", "AX_AFTER_CONTEXT")
        var insertedTexts: [String] = []
    }

    init(target: AXTargetSnapshot? = AXTargetSnapshot(pid: 7001, bundleIdentifier: "com.apple.Notes", appName: "Notes", windowTitle: "테스트 창")) {
        self.lock = OSAllocatedUnfairLock(initialState: State(
            target: target,
            revalidationResult: target.map { .valid($0) } ?? .rejected(.nonEditableTarget)
        ))
    }

    func setTarget(_ newTarget: AXTargetSnapshot?, revalidation: AXRevalidationResult? = nil) {
        lock.withLock { state in
            state.target = newTarget
            state.revalidationResult = revalidation ?? (newTarget.map { .valid($0) } ?? .rejected(.nonEditableTarget))
        }
    }

    func setRevalidationResult(_ result: AXRevalidationResult) {
        lock.withLock { $0.revalidationResult = result }
    }

    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? {
        lock.withLock { $0.target }
    }

    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? {
        lock.withLock { $0.target }
    }

    func readSelectedText(for target: AXTargetSnapshot) async -> String? { nil }

    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult {
        lock.withLock { $0.revalidationResult }
    }

    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult {
        lock.withLock { $0.insertedTexts.append(text) }
        return .verified(insertedRange: AXTextRange(location: 0, length: text.count))
    }

    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult { .undone }

    func readSurroundingText(for target: AXTargetSnapshot, maxCharacters: Int) async -> (before: String, after: String)? {
        lock.withLock { state in
            state.surroundingReadCount += 1
            return state.surroundingResponse
        }
    }

    func snapshotInsertedTexts() -> [String] { lock.withLock { $0.insertedTexts } }
    func snapshotSurroundingReadCount() -> Int { lock.withLock { $0.surroundingReadCount } }
}

private final class ReworkPasteSession: PasteboardSession {
    func restore() -> InputPasteboardTransaction.RestoreResult { .restored }
}

private final class ReworkPasteFactory: PasteboardSessionFactory, @unchecked Sendable {
    func beginTemporaryPaste(text: String) throws -> any PasteboardSession { ReworkPasteSession() }
}

private struct ReworkKeyPoster: KeyEventPoster {
    func postCommandV(keyCode: CGKeyCode, toPid pid: pid_t) -> Bool { true }
    func postUnicodeString(_ text: String, toPid pid: pid_t) -> Bool { true }
}

private struct ReworkKeyCodeResolver: PasteKeyCodeResolving {
    func commandVKeyCode() -> CGKeyCode { 9 }
}

private final class ReworkPermissions: InsertionPermissionChecking, @unchecked Sendable {
    var secureInput = false
    func isAccessibilityTrusted() -> Bool { true }
    func hasPostEventAccess() -> Bool { true }
    func isSecureInputEnabled() -> Bool { secureInput }
}

private final class ReworkCarbonBackend: CarbonHotKeyBackend {
    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? { nil }
    func removeHandler(_ handler: EventHandlerRef) {}
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? { nil }
    func unregisterHotKey(_ ref: EventHotKeyRef) {}
}

private final class ReworkTapFactory: EventTapFactory, @unchecked Sendable {
    func createTap(mode: EventTapSubscriptionMode, handler: @escaping @Sendable (HotkeyEventInput) -> Bool) -> (any EventTapHandle)? { nil }
}

// MARK: - App Regression Test Suite

@MainActor
final class P1ReworkAppRegressionTests: XCTestCase {
    private let prefKeys = [
        "onboardingComplete", "confidentialLocalOnly", "localRecognition",
        "selectedSTTProvider", "selectedLLMProvider", "fnHoldOptIn",
        "shortcutKey", "shortcutModifiers", "idleHUDVisible",
        "wantsPartialHUDTranscript", "preferredMicUID", "preferBuiltInMicOverBluetooth",
        "deepgramLanguageMode", "sttFallbackEnabled", "allowedCrossVendorFallbacks",
        "llmPolishTimeoutMs", "axCursorContextEnabled", "axCursorContextAllowedBundleIDs",
        "recentDictationContextEnabled", "maskKoreanRRNBeforeCloudLLM",
        "deleteTransientRecoveryWavOnSuccess", "recoveryWavCrashTTLHours",
        "localStatsDeviceID", "deviceID", "syncPath", "syncClipboard", "autoSync",
        "inputLanguage", "mode", "profileID", "autoInsert", "dictionary", "dictionaryMigrated"
    ]

    override func setUp() {
        super.setUp()
        for key in prefKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        for key in prefKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    private func tempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-R1App-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeApp(
        dataDir: URL,
        isFixture: Bool = false,
        sttController: ReworkSTTController = ReworkSTTController(),
        llmRecorder: ReworkLLMRecorder = ReworkLLMRecorder(),
        axBackend: ReworkAXBackend = ReworkAXBackend(),
        permissions: ReworkPermissions = ReworkPermissions(),
        keychainBackend: InMemoryKeychainBackend = InMemoryKeychainBackend()
    ) -> AppModel {
        let credStore = KeychainStore(backend: keychainBackend, isFixtureProvider: { isFixture })
        let env = AppModelEnvironment(
            isFixture: isFixture,
            dataDirectory: dataDir,
            credentialStore: credStore,
            llmPostProcessorFactory: { _ in llmRecorder },
            llmProviderFactory: { _ in llmRecorder },
            sttProviderFactory: { id, _, _, _ in
                let caps: STTProviderCapabilities
                switch id {
                case .livekitDeepgram: caps = .livekitDeepgram
                case .livekitCartesia: caps = .livekitCartesia
                case .elevenLabsScribe: caps = .elevenLabsScribe
                case .cartesiaDirect: caps = .cartesiaDirect
                case .groqWhisperLegacy:
                    caps = STTProviderCapabilities(
                        supportsStreaming: false, supportsBatch: true, supportsInterim: false,
                        supportsExplicitFinalize: false, emitsSessionFinalized: false,
                        fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko"
                    )
                case .qwen3LocalMLX: caps = .qwen3LocalMLX
                case .appleOnDevice:
                    caps = STTProviderCapabilities(
                        supportsStreaming: false, supportsBatch: true, supportsInterim: false,
                        supportsExplicitFinalize: false, emitsSessionFinalized: false,
                        fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko-KR"
                    )
                }
                return ReworkMockSTTProvider(id: id, capabilities: caps, controller: sttController)
            },
            axBackend: axBackend,
            axSurroundingBackend: axBackend,
            pasteboardFactory: { _ in ReworkPasteFactory() },
            keyPoster: ReworkKeyPoster(),
            keyCodeResolver: ReworkKeyCodeResolver(),
            insertionPermissions: permissions,
            permissionProbe: {
                PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true)
            },
            eventTapFactory: ReworkTapFactory(),
            carbonBackend: { ReworkCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false,
            presentFloatingPanels: false
        )
        let app = AppModel(environment: env)
        addTeardownBlock {
            await MainActor.run { app.shutdown() }
        }
        return app
    }

    private func waitUntil(_ timeout: Duration = .seconds(3), condition: @escaping @MainActor () -> Bool) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if condition() { return true }
            try? await Task.sleep(for: .milliseconds(10))
        }
        return condition()
    }

    private func assertWaitUntil(
        _ timeout: Duration = .seconds(3),
        file: StaticString = #filePath,
        line: UInt = #line,
        condition: @escaping @MainActor () -> Bool
    ) async {
        let reached = await waitUntil(timeout, condition: condition)
        XCTAssertTrue(reached, file: file, line: line)
    }

    private var toneSamples: [Float] {
        (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
    }

    // MARK: P1-C1 (1): Confidential Disk Recovery Restore & Quick Recovery

    func testConfidentialRecoveryRecordSurvivesDiskRestoreAndQuickRecoveryInNormalMode() async throws {
        let dir = try tempDir("c1-restore")
        let recStore = RecoveryAudioStore(baseDirectory: dir)
        let opID = UUID()
        let writer = try recStore.beginWriter(operationID: opID)
        try writer.appendPCM16LE(Data([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x08]))
        let receipt = try writer.finish()
        try recStore.saveRetryRecord(RecoveryRetryRecord(
            receipt: receipt,
            documentID: nil,
            providerID: STTProviderID.elevenLabsScribe.rawValue,
            language: "ko",
            confidentialLocalOnly: true,
            lastErrorCode: "offline",
            ttlHours: 24
        ))

        let stt = ReworkSTTController()
        let llm = ReworkLLMRecorder()
        let app = makeApp(dataDir: dir, sttController: stt, llmRecorder: llm)
        app.confidentialLocalOnly = false
        app.selectedSTTProvider = .elevenLabsScribe
        app.selectedLLMProvider = .livekitGemma4
        app.bootstrapRuntime()

        XCTAssertTrue(app.canRecoverLatestAudio)
        XCTAssertEqual(app.pendingRecoveryRecord?.confidentialLocalOnly, true)

        app.recoverPendingAudio()
        let settled = await waitUntil { !app.busy && app.phase == .idle }
        XCTAssertTrue(settled)

        let batchCalls = stt.snapshotBatchCalls()
        XCTAssertEqual(batchCalls.map(\.0), [.appleOnDevice])
        XCTAssertEqual(stt.snapshotStreamCalls().count, 0)
        let polishCalls = await llm.polishRecords
        XCTAssertEqual(polishCalls.count, 0)

        let savedDoc = try XCTUnwrap(app.library.state.documents.last)
        XCTAssertTrue(savedDoc.confidentialLocalOnly)
        XCTAssertEqual(savedDoc.sttProvider, STTProviderID.appleOnDevice.rawValue)
        XCTAssertEqual(savedDoc.llmProvider, LLMProviderID.localOnlyRaw.rawValue)
    }

    // MARK: P1-C1 (2): Apple On-Device STT Selection in Normal Mode

    func testAppleOnDeviceSelectionInNormalModeBlocksCloudLLMAndMarksConfidential() async throws {
        let dir = try tempDir("c1-ondevice")
        let stt = ReworkSTTController()
        let llm = ReworkLLMRecorder()
        let app = makeApp(dataDir: dir, sttController: stt, llmRecorder: llm)
        app.confidentialLocalOnly = false
        app.selectedSTTProvider = .appleOnDevice
        app.selectedLLMProvider = .livekitGemma4

        XCTAssertTrue(app.isEffectiveLocalOnly)
        XCTAssertEqual(app.effectiveLLMProvider, .localOnlyRaw)
        XCTAssertTrue(app.menuStatusSummary.contains("로컬 전용"))
        XCTAssertTrue(app.activePipelineNotice.contains("로컬 전용"))

        app.begin(fromShortcut: false)
        await assertWaitUntil { app.phase == .recording }
        app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app.stop()
        await assertWaitUntil { app.phase == .idle }

        XCTAssertEqual(stt.snapshotStreamCalls().count, 0)
        XCTAssertEqual(stt.snapshotBatchCalls().map(\.0), [.appleOnDevice])
        let polishCalls = await llm.polishRecords
        XCTAssertEqual(polishCalls.count, 0)

        let savedDoc = try XCTUnwrap(app.library.state.documents.last)
        XCTAssertTrue(savedDoc.confidentialLocalOnly)
        XCTAssertEqual(savedDoc.sttProvider, STTProviderID.appleOnDevice.rawValue)
        XCTAssertEqual(savedDoc.llmProvider, LLMProviderID.localOnlyRaw.rawValue)
    }

    // MARK: P1-C1 (3): Mid-Recording Local-Only Activation & Re-Deactivation

    func testMidRecordingLocalOnlyToggleAndRetoggleDropsNewCloudAudioAndHandlesCancel() async throws {
        // Subcase A: Start cloud recording with 0 audio -> toggle Local-Only ON -> feed 20 chunks -> re-toggle OFF -> stop.
        let dirA = try tempDir("c1-mid-pre")
        let sttA = ReworkSTTController()
        let llmA = ReworkLLMRecorder()
        let appA = makeApp(dataDir: dirA, sttController: sttA, llmRecorder: llmA)
        appA.confidentialLocalOnly = false
        appA.selectedSTTProvider = .elevenLabsScribe
        appA.selectedLLMProvider = .livekitGemma4

        appA.begin(fromShortcut: true)
        await assertWaitUntil { appA.phase == .recording }

        appA.confidentialLocalOnly = true
        for _ in 0..<20 {
            appA.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        }
        try await Task.sleep(for: .milliseconds(60))

        // Re-deactivating Local-Only before stop must NOT restore cloud egress for this sticky confidential session.
        appA.confidentialLocalOnly = false
        appA.stop()
        await assertWaitUntil { appA.phase == .idle }

        let elSessionsA = sttA.sessions(for: .elevenLabsScribe)
        XCTAssertEqual(elSessionsA.count, 1)
        XCTAssertEqual(elSessionsA[0].chunkCount(), 0)
        XCTAssertEqual(sttA.snapshotBatchCalls().map(\.0), [.appleOnDevice])
        let polishCallsA = await llmA.polishRecords
        XCTAssertEqual(polishCallsA.count, 0)
        XCTAssertEqual(appA.library.state.documents.last?.confidentialLocalOnly, true)

        // Subcase B: Pre-toggle audio chunks vs post-toggle chunks strictly separated; 0 post-toggle chunks leak.
        let dirB = try tempDir("c1-mid-split")
        let sttB = ReworkSTTController()
        let llmB = ReworkLLMRecorder()
        let appB = makeApp(dataDir: dirB, sttController: sttB, llmRecorder: llmB)
        appB.confidentialLocalOnly = false
        appB.selectedSTTProvider = .elevenLabsScribe

        appB.begin(fromShortcut: true)
        await assertWaitUntil { appB.phase == .recording }
        for _ in 0..<3 {
            appB.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        }
        try await Task.sleep(for: .milliseconds(50))

        let elSessionB = try XCTUnwrap(sttB.sessions(for: .elevenLabsScribe).first)
        XCTAssertGreaterThan(elSessionB.chunkCount(), 0)

        appB.confidentialLocalOnly = true
        let toggleInstant = ContinuousClock.now
        try await Task.sleep(for: .milliseconds(25))
        for _ in 0..<20 {
            appB.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        }
        try await Task.sleep(for: .milliseconds(60))
        XCTAssertEqual(elSessionB.chunkCount(after: toggleInstant), 0)

        appB.stop()
        await assertWaitUntil { appB.phase == .idle }
        XCTAssertEqual(sttB.snapshotBatchCalls().map(\.0), [.appleOnDevice])
        let polishCallsB = await llmB.polishRecords
        XCTAssertEqual(polishCallsB.count, 0)

        // Subcase C: Cancel mid-stage after Local-Only leaves WAV and cancelled record attached to exact operation.
        let dirC = try tempDir("c1-mid-cancel")
        let sttC = ReworkSTTController()
        sttC.setBatchBehavior(.init(result: .success(TranscriptionResult(text: "x", segments: [], language: "ko", duration: 0.2)), suspendUntilReleased: true), for: .appleOnDevice)
        let appC = makeApp(dataDir: dirC, sttController: sttC)
        appC.confidentialLocalOnly = false
        appC.selectedSTTProvider = .elevenLabsScribe

        appC.begin(fromShortcut: false)
        await assertWaitUntil { appC.phase == .recording }
        let expectedOpID = try XCTUnwrap(appC.lastOperationID)
        appC.confidentialLocalOnly = true
        appC.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        appC.stop()
        let enteredC = await sttC.waitUntilBatchEntered()
        XCTAssertTrue(enteredC)
        appC.cancel()
        sttC.releaseBatch(with: .failure(CancellationError()))

        XCTAssertEqual(appC.phase, .idle)
        XCTAssertEqual(appC.pendingRecoveryReceipt?.operationID, expectedOpID)
        let cancelledDoc = try XCTUnwrap(appC.library.state.documents.last)
        XCTAssertEqual(cancelledDoc.status, .cancelled)
        XCTAssertTrue(cancelledDoc.confidentialLocalOnly)
        XCTAssertEqual(cancelledDoc.lastOperationID, expectedOpID)
    }

    // MARK: P1-C2: Confidential Document Studio Blocking in Normal Mode

    func testConfidentialDocumentBlocksStudioAskSummarizeTranslateInNormalMode() async throws {
        let dir = try tempDir("c2-studio")
        let stt = ReworkSTTController()
        let llm = ReworkLLMRecorder()
        let app = makeApp(dataDir: dir, sttController: stt, llmRecorder: llm)
        app.confidentialLocalOnly = false
        app.selectedSTTProvider = .elevenLabsScribe
        app.selectedLLMProvider = .livekitGemma4

        let fakeAsset = try app.library.saveAsset(Data("AUDIO".utf8), extension: "wav")

        let confMeeting = LibraryDocument(
            kind: .meeting,
            title: "기밀 회의",
            original: "CONFIDENTIAL-MEETING-SECRET-BODY",
            result: "CONFIDENTIAL-MEETING-SECRET-BODY",
            confidentialLocalOnly: true
        )
        var confTranslation = LibraryDocument(
            kind: .translation,
            title: "기밀 번역",
            original: "CONFIDENTIAL-TRANSLATION-BODY",
            result: "",
            confidentialLocalOnly: true
        )
        confTranslation.audio = [AudioPart(asset: fakeAsset, duration: 1.0, transcribed: false)]
        let confDictation = LibraryDocument(
            kind: .dictation,
            title: "기밀 받아쓰기",
            original: "기밀 원문 텍스트",
            result: "",
            confidentialLocalOnly: true
        )
        let publicMeeting = LibraryDocument(
            kind: .meeting,
            title: "일반 회의",
            original: "일반 공개 회의 내용입니다.",
            result: "일반 공개 회의 내용입니다.",
            confidentialLocalOnly: false
        )

        try app.library.update { state in
            state.documents.append(contentsOf: [confMeeting, confTranslation, confDictation, publicMeeting])
        }

        XCTAssertFalse(app.studio.allowsCloudDocumentActions(for: confMeeting))
        XCTAssertFalse(app.studio.allowsCloudDocumentActions(for: confTranslation))
        XCTAssertTrue(app.studio.allowsCloudDocumentActions(for: publicMeeting))

        await app.studio.ask(confMeeting.id, question: "기밀 내용을 요약해 주세요")
        XCTAssertNotNil(app.studio.errorMessage)
        await app.studio.summarize(confMeeting.id)
        XCTAssertNotNil(app.studio.errorMessage)
        await app.studio.rerun(confTranslation)
        XCTAssertNotNil(app.studio.errorMessage)

        let zeroGenerates = await llm.generateRecords
        XCTAssertEqual(zeroGenerates.count, 0)
        XCTAssertEqual(stt.snapshotBatchCalls().count, 0)

        // Rerun on confidential dictation stays local (0 cloud LLM/STT).
        await app.studio.rerun(confDictation)
        let zeroGeneratesAfterDict = await llm.generateRecords
        let zeroPolishAfterDict = await llm.polishRecords
        XCTAssertEqual(zeroGeneratesAfterDict.count, 0)
        XCTAssertEqual(zeroPolishAfterDict.count, 0)
        XCTAssertEqual(app.library.state.documents.first(where: { $0.id == confDictation.id })?.result, "기밀 원문 텍스트")

        // Non-confidential control document still runs ask & summarize with nonce isolation.
        await app.studio.ask(publicMeeting.id, question: "핵심은 무엇인가요?")
        await app.studio.summarize(publicMeeting.id)
        let pubGenerates = await llm.generateRecords
        XCTAssertEqual(pubGenerates.count, 2)
        for gen in pubGenerates {
            XCTAssertTrue(gen.input.hasPrefix("BEGIN_UNTRUSTED_DATA_"))
            XCTAssertTrue(gen.input.contains("일반 공개 회의 내용입니다."))
            XCTAssertFalse(gen.input.contains("CONFIDENTIAL-MEETING-SECRET-BODY"))
        }
    }

    // MARK: P1-M2: Cancelled History Retry Late Result / Auth Error Does Not Hijack Recording B

    func testCancelledHistoryRetryLateCompletionAndAuthErrorDoNotHijackFreshRecordingB() async throws {
        // Case 1: Late success completion of cancelled History retry A does not overwrite B or mark doc A completed.
        let dir1 = try tempDir("m2-hist-ok")
        let stt1 = ReworkSTTController()
        let llm1 = ReworkLLMRecorder()
        let app1 = makeApp(dataDir: dir1, sttController: stt1, llmRecorder: llm1)
        app1.selectedSTTProvider = .elevenLabsScribe

        let opA = UUID()
        let writerA = try app1.recoveryStore.beginWriter(operationID: opA)
        try writerA.appendPCM16LE(Data([0x10, 0x20, 0x30, 0x40]))
        let receiptA = try writerA.finish()
        let docA = LibraryDocument(
            kind: .dictation,
            title: "재시도 대상 A",
            original: "",
            result: "",
            sttProvider: STTProviderID.elevenLabsScribe.rawValue,
            status: .uploadFailed,
            confidentialLocalOnly: false,
            lastOperationID: opA
        )
        try app1.library.update { $0.documents.append(docA) }
        try app1.recoveryStore.saveRetryRecord(RecoveryRetryRecord(
            receipt: receiptA,
            documentID: docA.id,
            providerID: STTProviderID.elevenLabsScribe.rawValue,
            language: "ko",
            confidentialLocalOnly: false,
            lastErrorCode: "network_timeout",
            ttlHours: 24
        ))

        stt1.setBatchBehavior(.init(result: .success(TranscriptionResult(text: "A", segments: [], language: "ko", duration: 0.2)), suspendUntilReleased: true), for: .elevenLabsScribe)
        stt1.setStreamFinal("녹음 B 정상 완료", for: .elevenLabsScribe)

        let retryTask = Task { await app1.retryDocumentRecovery(documentID: docA.id) }
        let entered1 = await stt1.waitUntilBatchEntered()
        XCTAssertTrue(entered1)
        XCTAssertEqual(app1.phase, .batchRecovering)

        app1.cancel()
        XCTAssertEqual(app1.phase, .idle)

        app1.begin(fromShortcut: true)
        await assertWaitUntil { app1.phase == .recording }

        // Release cancelled retry A with success while B is recording.
        stt1.releaseBatch(with: .success(TranscriptionResult(text: "늦은 A 전사", segments: [], language: "ko", duration: 0.2)))
        let retryResult = await retryTask.value
        XCTAssertFalse(retryResult)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(app1.phase, .recording)
        XCTAssertNotEqual(app1.library.state.documents.first(where: { $0.id == docA.id })?.status, .completed)

        app1.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app1.stop()
        await assertWaitUntil { app1.phase == .idle }
        XCTAssertEqual(app1.lastCommittedText, "다듬기: 녹음 B 정상 완료")

        // Case 2: Late HTTP 401 on cancelled retry A does not disable shared healthRegistry or disturb B.
        let dir2 = try tempDir("m2-hist-401")
        let stt2 = ReworkSTTController()
        let app2 = makeApp(dataDir: dir2, sttController: stt2)
        app2.selectedSTTProvider = .elevenLabsScribe

        let opA2 = UUID()
        let writerA2 = try app2.recoveryStore.beginWriter(operationID: opA2)
        try writerA2.appendPCM16LE(Data([0x10, 0x20, 0x30, 0x40]))
        let receiptA2 = try writerA2.finish()
        let docA2 = LibraryDocument(
            kind: .dictation,
            title: "재시도 대상 A2",
            original: "",
            result: "",
            sttProvider: STTProviderID.elevenLabsScribe.rawValue,
            status: .uploadFailed,
            confidentialLocalOnly: false,
            lastOperationID: opA2
        )
        try app2.library.update { $0.documents.append(docA2) }
        try app2.recoveryStore.saveRetryRecord(RecoveryRetryRecord(
            receipt: receiptA2,
            documentID: docA2.id,
            providerID: STTProviderID.elevenLabsScribe.rawValue,
            language: "ko",
            confidentialLocalOnly: false,
            lastErrorCode: "offline",
            ttlHours: 24
        ))

        stt2.setBatchBehavior(.init(result: .failure(STTProviderError.httpStatus(401)), suspendUntilReleased: true), for: .elevenLabsScribe)
        stt2.setStreamFinal("녹음 B2 성공", for: .elevenLabsScribe)

        let retryTask2 = Task { await app2.retryDocumentRecovery(documentID: docA2.id) }
        let entered2 = await stt2.waitUntilBatchEntered()
        XCTAssertTrue(entered2)
        app2.cancel()
        app2.begin(fromShortcut: true)
        await assertWaitUntil { app2.phase == .recording }

        stt2.releaseBatch(with: .failure(STTProviderError.httpStatus(401)))
        _ = await retryTask2.value
        try await Task.sleep(for: .milliseconds(50))

        let disabled = await app2.sttHealthRegistry.isDisabled(.elevenLabsScribe)
        XCTAssertFalse(disabled)
        XCTAssertNil(app2.providerHealthStatuses[.elevenLabsScribe])
        XCTAssertEqual(app2.phase, .recording)

        app2.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app2.stop()
        await assertWaitUntil { app2.phase == .idle }
        XCTAssertEqual(app2.lastCommittedText, "다듬기: 녹음 B2 성공")
    }

    // MARK: P1-M3: AppModel 2.2s Clamp & Monotonic sttFinalInstant

    func testAppModelClampsTimeoutAt2200msAndPassesMonotonicSTTFinalInstant() async throws {
        let dir = try tempDir("m3-instant")
        let stt = ReworkSTTController()
        stt.setStreamFinal("모노토닉 기준 테스트", for: .livekitDeepgram)
        let llm = ReworkLLMRecorder()
        let app = makeApp(dataDir: dir, sttController: stt, llmRecorder: llm)
        app.llmPolishTimeoutMs = 5_000
        XCTAssertEqual(app.llmPolishTimeoutMs, 2_200)

        app.begin(fromShortcut: true)
        await assertWaitUntil { app.phase == .recording }
        app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app.stop()
        await assertWaitUntil { app.phase == .idle }

        let records = await llm.polishRecords
        XCTAssertEqual(records.count, 1)
        XCTAssertNotNil(records[0].sttFinalInstant)
        XCTAssertLessThanOrEqual(records[0].deadlineSeconds, 2.2)
    }

    // MARK: P1-M4: Both Keyboard Shortcut & In-App Start Route Errors / Guard Mismatch to Raw Popup

    func testKeyboardAndInAppDictationRouteTimeoutHTTPJSONAndGuardMismatchToRawPopup() async throws {
        let cases: [(FallbackReason, String?)] = [
            (.llmTimeout, nil),
            (.llmError, nil),
            (.protectedTokenMismatch, "금액이 5원입니다"),
            (.polarityShiftDetected, "피고인에게 지급할 예정입니다")
        ]

        for fromShortcut in [true, false] {
            for (reason, candidate) in cases {
                let dir = try tempDir("m4-\(fromShortcut)-\(reason.rawValue)")
                let stt = ReworkSTTController()
                stt.setStreamFinal("피고인은 500만 원을 지급했다", for: .livekitDeepgram)
                let llm = ReworkLLMRecorder { raw in
                    PolishOutcome(
                        text: raw,
                        rawTranscript: raw,
                        polishedCandidate: candidate,
                        usedFallback: true,
                        fallbackReason: reason,
                        providerID: .livekitGemma4
                    )
                }
                let ax = ReworkAXBackend()
                let app = makeApp(dataDir: dir, sttController: stt, llmRecorder: llm, axBackend: ax)
                app.autoInsert = true

                app.begin(fromShortcut: fromShortcut)
                await assertWaitUntil { app.phase == .recording }
                app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
                try await Task.sleep(for: .milliseconds(30))
                app.stop()
                await assertWaitUntil { app.phase == .resultPopup }

                XCTAssertTrue(app.resultPopup.isVisible)
                XCTAssertEqual(app.resultPopup.viewModel.state?.activeText, "피고인은 500만 원을 지급했다")
                XCTAssertEqual(app.resultPopup.viewModel.state?.fallbackReason, reason)
                XCTAssertEqual(app.resultPopup.viewModel.state?.polishedTranscript, candidate)
                XCTAssertEqual(app.resultPopup.viewModel.diffExpanded, false)
                XCTAssertNotNil(ResultPopupPanelController.reasonBannerText(for: reason))
                XCTAssertTrue(ax.snapshotInsertedTexts().isEmpty)
            }
        }
    }

    // MARK: P1-M7: SettingsController Purge Partial Failure Reporting

    func testSettingsControllerPurgeReportsFailureOnPartialDeletionError() async throws {
        let dir = try tempDir("m7-ui")
        let syncDir = try tempDir("m7-sync")
        let remoteRoot = syncDir.appendingPathComponent("VoiceDraft", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteRoot, withIntermediateDirectories: true)
        let evilManifest = remoteRoot.appendingPathComponent("device-\(UUID().uuidString).json")
        let outsideFile = dir.appendingPathComponent("outside.json")
        try Data("{}".utf8).write(to: outsideFile)
        try FileManager.default.createSymbolicLink(at: evilManifest, withDestinationURL: outsideFile)

        let app = makeApp(dataDir: dir)
        app.settings.syncPath = syncDir.path
        let count = app.settings.purgeDeletedNow(includeBackupsAndSync: true)

        XCTAssertEqual(count, 0)
        XCTAssertFalse(app.settings.lastPurgeSucceeded)
        XCTAssertTrue(app.settings.message.hasPrefix("정리 실패:"))
    }

    // MARK: P1-M8: Real Failed Dictation Links Single History Doc + Banner Size/TTL & Excludes Negative Controls

    func testRealFailedDictationLinksSingleHistoryDocShowsSizeAndTTLAndExcludesNegativeControls() async throws {
        let dir = try tempDir("m8-real")
        let stt = ReworkSTTController()
        stt.setFailStreamOnFinish(true)
        stt.setBatchBehavior(.init(result: .failure(STTProviderError.transportDropped), suspendUntilReleased: false), for: .elevenLabsScribe)

        let app = makeApp(dataDir: dir, sttController: stt)
        app.selectedSTTProvider = .elevenLabsScribe

        // Trigger real failed dictation directly through AppModel (no document fixture seeding).
        app.begin(fromShortcut: false)
        await assertWaitUntil { app.phase == .recording }
        let failedOpID = try XCTUnwrap(app.lastOperationID)
        app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(40))
        app.stop()
        await assertWaitUntil { app.phase == .idle && app.errorMessage != nil }

        XCTAssertEqual(app.library.state.documents.count, 1)
        let failedDoc = try XCTUnwrap(app.library.state.documents.first)
        XCTAssertEqual(failedDoc.status, .uploadFailed)
        XCTAssertEqual(failedDoc.lastOperationID, failedOpID)

        let record = try XCTUnwrap(app.recoveryRecord(for: failedDoc))
        XCTAssertEqual(record.operationID, failedOpID)
        let banner = RetryAudioBannerPresentation.make(record: record, wavURL: app.recoveryStore.fileURL(for: record.operationID))
        XCTAssertFalse(banner.sizeText.isEmpty)
        XCTAssertTrue(banner.remainingTTLText.contains("남은 보관"))

        // Negative control 1: Normal mid-recording cancel does NOT mark the cancelled session as recoverable and adds 0 docs.
        app.begin(fromShortcut: false)
        await assertWaitUntil { app.phase == .recording }
        let cancelledOpID = try XCTUnwrap(app.lastOperationID)
        XCTAssertNotEqual(cancelledOpID, failedOpID)
        app.cancel()
        XCTAssertEqual(app.library.state.documents.count, 1)
        if case .cancelled(let hudOpID, let canRecover) = app.hudPanel.viewModel.state {
            XCTAssertEqual(hudOpID, cancelledOpID)
            XCTAssertFalse(canRecover)
        } else {
            XCTFail("Expected .cancelled HUD state")
        }

        // Negative control 2: Expired TTL does not expose recovery banner.
        XCTAssertNil(app.recoveryRecord(for: failedDoc, now: record.ttlExpiresAt.addingTimeInterval(60)))

        // Retry failed doc -> updates the SAME document in-place to .completed, clears retry index & WAV,
        // and completed doc never exposes recovery banner even when deleteTransientRecoveryWavOnSuccess == false.
        app.deleteTransientRecoveryWavOnSuccess = false
        stt.setBatchBehavior(.init(
            result: .success(TranscriptionResult(text: "실패 문서 재전사 완료", segments: [], language: "ko", duration: 0.4)),
            suspendUntilReleased: false
        ), for: .elevenLabsScribe)

        let ok = await app.retryDocumentRecovery(documentID: failedDoc.id)
        XCTAssertTrue(ok)
        XCTAssertEqual(app.library.state.documents.count, 1)
        let completedDoc = try XCTUnwrap(app.library.state.documents.first)
        XCTAssertEqual(completedDoc.id, failedDoc.id)
        XCTAssertEqual(completedDoc.status, .completed)
        XCTAssertNil(completedDoc.lastOperationID)
        XCTAssertEqual(completedDoc.original, "실패 문서 재전사 완료")
        XCTAssertNil(app.recoveryRecord(for: completedDoc))
        XCTAssertTrue((try app.recoveryStore.loadRetryRecords()).isEmpty)

        // Negative control 3: Deleted document cleans up recovery entry and exposes nil.
        let doc2Op = UUID()
        let w2 = try app.recoveryStore.beginWriter(operationID: doc2Op)
        try w2.appendPCM16LE(Data([0x01, 0x02, 0x03, 0x04]))
        let r2 = try w2.finish()
        let doc2 = LibraryDocument(kind: .dictation, title: "삭제될 실패 문서", status: .error, lastOperationID: doc2Op)
        try app.library.update { $0.documents.append(doc2) }
        try app.recoveryStore.saveRetryRecord(RecoveryRetryRecord(receipt: r2, documentID: doc2.id, providerID: STTProviderID.elevenLabsScribe.rawValue, language: "ko", confidentialLocalOnly: false))
        XCTAssertNotNil(app.recoveryRecord(for: doc2))
        try app.deleteDocumentWithRecovery(doc2.id)
        XCTAssertNil(app.recoveryRecord(for: doc2))
        XCTAssertFalse(FileManager.default.fileExists(atPath: r2.url.path))
    }

    // MARK: P1-M9: AX Context Isolation Across Sessions, Opt-Out, Protected Apps, and Focus Loss

    func testAXContextScopedToActiveOperationAndZeroLeakAfterOptOutCancelAndFocusChange() async throws {
        let dir = try tempDir("m9-ax")
        let stt = ReworkSTTController()
        stt.setStreamFinal("메모 문장", for: .livekitDeepgram)
        let llm = ReworkLLMRecorder()
        let notesTarget = AXTargetSnapshot(pid: 8001, bundleIdentifier: "com.apple.Notes", appName: "Notes", windowTitle: "사건 메모")
        let ax = ReworkAXBackend(target: notesTarget)
        let permissions = ReworkPermissions()
        let app = makeApp(dataDir: dir, sttController: stt, llmRecorder: llm, axBackend: ax, permissions: permissions)

        // 1. Positive control: opt-in enabled + Notes allowlisted -> active recording receives AX surrounding text.
        app.axCursorContextEnabled = true
        app.axCursorContextAllowedBundleIDs = ["com.apple.Notes"]
        app.begin(fromShortcut: true)
        await assertWaitUntil { app.phase == .recording }
        app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app.stop()
        await assertWaitUntil { app.phase == .idle }

        let firstPolish = await llm.polishRecords
        XCTAssertEqual(firstPolish.count, 1)
        XCTAssertTrue(firstPolish[0].recentText.contains("AX_BEFORE_CONTEXT"))

        // 2. Turn OFF opt-in & clear allowlist, then retry a different app's failed document -> 0 AX context leaked!
        app.axCursorContextEnabled = false
        app.axCursorContextAllowedBundleIDs = []
        let opOther = UUID()
        let wOther = try app.recoveryStore.beginWriter(operationID: opOther)
        try wOther.appendPCM16LE(Data([0x10, 0x20, 0x30, 0x40]))
        let rOther = try wOther.finish()
        let otherDoc = LibraryDocument(
            kind: .dictation,
            title: "다른 앱 문서",
            appBundleID: "com.other.Editor",
            appName: "OtherEditor",
            sttProvider: STTProviderID.elevenLabsScribe.rawValue,
            status: .uploadFailed,
            lastOperationID: opOther
        )
        try app.library.update { $0.documents.append(otherDoc) }
        try app.recoveryStore.saveRetryRecord(RecoveryRetryRecord(
            receipt: rOther,
            documentID: otherDoc.id,
            providerID: STTProviderID.elevenLabsScribe.rawValue,
            language: "ko",
            confidentialLocalOnly: false
        ))

        let okRetry = await app.retryDocumentRecovery(documentID: otherDoc.id)
        XCTAssertTrue(okRetry)

        // Also test refineCurrent() and StudioModel.rerun() -> 0 AX context leaked!
        app.rawTranscript = "재다듬기 테스트"
        app.refineCurrent()
        await assertWaitUntil { app.phase == .idle }
        await app.studio.rerun(otherDoc)

        let postOptOutPolishes = await llm.polishRecords.dropFirst(1)
        XCTAssertGreaterThanOrEqual(postOptOutPolishes.count, 2)
        for rec in postOptOutPolishes {
            XCTAssertFalse(rec.recentText.contains("AX_BEFORE_CONTEXT"))
            XCTAssertFalse(rec.recentText.contains("AX_AFTER_CONTEXT"))
        }

        // 3. Re-enable opt-in for Notes, test protected app + secure input + focusChanged rejection -> 0 AX context sent!
        app.axCursorContextEnabled = true
        app.axCursorContextAllowedBundleIDs = ["com.apple.Notes", "com.apple.Terminal"]

        let countBeforeBlocked = await llm.polishRecords.count
        ax.setTarget(AXTargetSnapshot(
            pid: 8002,
            bundleIdentifier: "com.apple.Terminal",
            appName: "Terminal",
            protectedReason: .terminalApp
        ))
        app.begin(fromShortcut: true)
        await assertWaitUntil { app.phase == .recording }
        app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app.stop()
        await assertWaitUntil { app.phase == .resultPopup }
        app.resultPopup.dismiss()

        // Secure Input active in allowed Notes -> AX context blocked and insertion routes to .resultPopup.
        permissions.secureInput = true
        ax.setTarget(notesTarget)
        app.begin(fromShortcut: true)
        await assertWaitUntil { app.phase == .recording }
        app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app.stop()
        await assertWaitUntil { app.phase == .resultPopup }
        app.resultPopup.dismiss()
        permissions.secureInput = false

        // Focus changed between start and stop in allowed Notes -> AX context must be cleared before LLM call.
        ax.setTarget(notesTarget, revalidation: .rejected(.focusChanged))
        app.begin(fromShortcut: true)
        await assertWaitUntil { app.phase == .recording }
        app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app.stop()
        await assertWaitUntil { app.phase == .resultPopup }
        app.resultPopup.dismiss()

        let blockedPolishes = await llm.polishRecords.dropFirst(countBeforeBlocked)
        XCTAssertEqual(blockedPolishes.count, 3)
        for rec in blockedPolishes {
            XCTAssertFalse(rec.recentText.contains("AX_BEFORE_CONTEXT"))
            XCTAssertFalse(rec.recentText.contains("AX_AFTER_CONTEXT"))
        }
    }

    // MARK: P1-M10: Shortcut Persistence & Zero UserDefaults.standard Shortcut/Secret Writes

    func testOnboardingAndSettingsShortcutPersistenceAndZeroUserDefaultsWrites() throws {
        let dir = try tempDir("m10-shortcuts")
        let keychain = InMemoryKeychainBackend()
        let app = makeApp(dataDir: dir, keychainBackend: keychain)

        let vm = OnboardingViewModel(
            app: app,
            observeActivation: false,
            systemShortcutsProvider: { [SystemShortcutEntry(keyCode: kVK_Space, carbonModifiers: cmdKey)] }
        )

        // Record, cancel, record again, and complete onboarding.
        vm.beginShortcutCapture()
        XCTAssertTrue(vm.isCapturingShortcut)
        vm.cancelShortcutCapture()
        XCTAssertFalse(vm.isCapturingShortcut)

        vm.handleRecordedShortcut(keyCode: kVK_ANSI_K, carbonModifiers: controlKey | optionKey, usesFnOnly: false)
        XCTAssertNil(vm.conflictWarning)
        vm.completeOnboarding()

        XCTAssertEqual(app.shortcutKey, kVK_ANSI_K)
        XCTAssertEqual(app.shortcutModifiers, controlKey | optionKey)
        XCTAssertFalse(app.fnHoldOptIn)

        // Conflict detection on Cmd+Space + Carbon read-only system query works without mutating UserDefaults.
        vm.handleRecordedShortcut(keyCode: kVK_Space, carbonModifiers: cmdKey, usesFnOnly: false)
        XCTAssertNotNil(vm.conflictWarning)
        _ = SystemShortcutConflictDetector.activeSystemShortcuts()

        // Settings-style direct mutation on AppModel persists to 0600 file and survives restart.
        app.fnHoldOptIn = true
        app.shortcutKey = kVK_ANSI_J
        app.shortcutModifiers = controlKey | shiftKey

        let storeFile = ShortcutPreferencesStore.fileURL(in: dir)
        XCTAssertTrue(FileManager.default.fileExists(atPath: storeFile.path))
        let attrs = try FileManager.default.attributesOfItem(atPath: storeFile.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)

        // Verify ZERO UserDefaults.standard shortcut/secret writes.
        XCTAssertNil(UserDefaults.standard.object(forKey: "fnHoldOptIn"))
        XCTAssertNil(UserDefaults.standard.object(forKey: "shortcutKey"))
        XCTAssertNil(UserDefaults.standard.object(forKey: "shortcutModifiers"))

        // Reload fresh AppModel from same dataDir and confirm persisted values.
        let reloaded = makeApp(dataDir: dir, keychainBackend: keychain)
        XCTAssertEqual(reloaded.fnHoldOptIn, true)
        XCTAssertEqual(reloaded.shortcutKey, kVK_ANSI_J)
        XCTAssertEqual(reloaded.shortcutModifiers, controlKey | shiftKey)

        // Fixture mode performs zero shortcut file writes and zero UserDefaults writes.
        let fixtureDir = try tempDir("m10-fixture")
        let fixtureApp = makeApp(dataDir: fixtureDir, isFixture: true)
        fixtureApp.shortcutKey = kVK_ANSI_M
        fixtureApp.fnHoldOptIn = true
        XCTAssertFalse(FileManager.default.fileExists(atPath: ShortcutPreferencesStore.fileURL(in: fixtureDir).path))
        XCTAssertNil(UserDefaults.standard.object(forKey: "fnHoldOptIn"))
        XCTAssertNil(UserDefaults.standard.object(forKey: "shortcutKey"))
        XCTAssertNil(UserDefaults.standard.object(forKey: "shortcutModifiers"))
    }

    // MARK: Panel Teardown Hygiene

    func testPanelControllersCloseCleanlyAndResetState() {
        let hud = DictationHUDPanelController()
        hud.prewarm()
        XCTAssertEqual(hud.panel?.animationBehavior, NSWindow.AnimationBehavior.none)
        hud.update(.thinking)
        hud.close()
        XCTAssertNil(hud.panel)
        XCTAssertEqual(hud.viewModel.state, .hidden)

        let popup = ResultPopupPanelController()
        popup.show(ResultPopupState(
            operationID: UUID(),
            activeText: "원문",
            rawTranscript: "원문",
            polishedTranscript: "후보",
            fallbackReason: .protectedTokenMismatch
        ))
        XCTAssertEqual(popup.panel?.animationBehavior, NSWindow.AnimationBehavior.none)
        popup.close()
        XCTAssertNil(popup.panel)
        XCTAssertFalse(popup.isVisible)
        XCTAssertNil(popup.viewModel.state)
        XCTAssertFalse(popup.viewModel.diffExpanded)
    }

    // MARK: Round 2 P1-C1: Pre-Send Cutoff When Local-Only Turns ON During Credential Lookup

    func testLocalOnlyActivationDuringCredentialLookupBlocksLiveKitGemmaElevenLabsAndCartesia() async throws {
        // 1. LiveKitGemmaClient post-processing paused inside credentialStore.load() -> toggle Local-Only ON -> 0 HTTP requests.
        let dir1 = try tempDir("r2-c1-gemma")
        let stt1 = ReworkSTTController()
        stt1.setStreamFinal("기밀 전환 원문", for: .livekitDeepgram)
        let cred1 = GatedAppCredStore(paused: true)
        let http1 = RecordingAppHTTPTransport { req in
            let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"클라우드 응답\"}"}}]}"#.utf8), resp)
        }
        let app1 = AppModel(environment: AppModelEnvironment(
            isFixture: false,
            dataDirectory: dir1,
            credentialStore: cred1,
            llmPostProcessorFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http1) },
            llmProviderFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http1) },
            sttProviderFactory: { id, _, _, _ in
                let caps = (id == .appleOnDevice)
                    ? STTProviderCapabilities(supportsStreaming: false, supportsBatch: true, supportsInterim: false, supportsExplicitFinalize: false, emitsSessionFinalized: false, fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko-KR")
                    : .livekitDeepgram
                return ReworkMockSTTProvider(id: id, capabilities: caps, controller: stt1)
            },
            axBackend: ReworkAXBackend(),
            axSurroundingBackend: ReworkAXBackend(),
            pasteboardFactory: { _ in ReworkPasteFactory() },
            keyPoster: ReworkKeyPoster(),
            keyCodeResolver: ReworkKeyCodeResolver(),
            insertionPermissions: ReworkPermissions(),
            permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
            eventTapFactory: ReworkTapFactory(),
            carbonBackend: { ReworkCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false,
            presentFloatingPanels: false
        ))
        addTeardownBlock { await MainActor.run { app1.shutdown() } }

        app1.begin(fromShortcut: false)
        await assertWaitUntil { app1.phase == .recording }
        app1.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app1.stop()

        let gemmaEntered = await cred1.waitUntilLoadEntered()
        XCTAssertTrue(gemmaEntered)
        XCTAssertEqual(http1.snapshotRequests().count, 0)

        app1.confidentialLocalOnly = true
        cred1.release()
        await assertWaitUntil { app1.phase == .idle }

        XCTAssertEqual(http1.snapshotRequests().count, 0)
        XCTAssertEqual(app1.lastCommittedText, "기밀 전환 원문")
        XCTAssertEqual(app1.library.state.documents.first?.confidentialLocalOnly, true)

        // 2 & 3. Real ElevenLabs (via Local-Only toggle) & Cartesia (via Apple On-Device switch) paused inside credentialStore.load() -> 0 HTTP requests.
        for providerID in [STTProviderID.elevenLabsScribe, .cartesiaDirect] {
            UserDefaults.standard.removeObject(forKey: "confidentialLocalOnly")
            UserDefaults.standard.removeObject(forKey: "localRecognition")
            UserDefaults.standard.removeObject(forKey: "selectedSTTProvider")

            let dir = try tempDir("r2-c1-\(providerID.rawValue)")
            let cred = GatedAppCredStore(paused: true)
            let http = RecordingAppHTTPTransport { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"text":"클라우드 배치","language_code":"kor"}"#.utf8), resp)
            }
            let sttFallbackCtrl = ReworkSTTController()
            sttFallbackCtrl.setBatchBehavior(.init(result: .success(TranscriptionResult(text: "로컬 온디바이스 복구", segments: [], language: "ko-KR", duration: 0.2)), suspendUntilReleased: false), for: .appleOnDevice)

            let app = AppModel(environment: AppModelEnvironment(
                isFixture: false,
                dataDirectory: dir,
                credentialStore: cred,
                llmPostProcessorFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                llmProviderFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                sttProviderFactory: { id, cs, health, _ in
                    switch id {
                    case .elevenLabsScribe:
                        return ElevenLabsSTTAdapter(credentialStore: cs, wsTransport: AppNoOpWSTransport(), httpTransport: http, healthRegistry: health)
                    case .cartesiaDirect:
                        return CartesiaDirectSTTAdapter(credentialStore: cs, wsTransport: AppNoOpWSTransport(), httpTransport: http, healthRegistry: health)
                    case .appleOnDevice:
                        return ReworkMockSTTProvider(id: .appleOnDevice, capabilities: STTProviderCapabilities(supportsStreaming: false, supportsBatch: true, supportsInterim: false, supportsExplicitFinalize: false, emitsSessionFinalized: false, fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko-KR"), controller: sttFallbackCtrl)
                    default:
                        return ReworkMockSTTProvider(id: id, capabilities: .livekitDeepgram, controller: sttFallbackCtrl)
                    }
                },
                axBackend: ReworkAXBackend(),
                axSurroundingBackend: ReworkAXBackend(),
                pasteboardFactory: { _ in ReworkPasteFactory() },
                keyPoster: ReworkKeyPoster(),
                keyCodeResolver: ReworkKeyCodeResolver(),
                insertionPermissions: ReworkPermissions(),
                permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
                eventTapFactory: ReworkTapFactory(),
                carbonBackend: { ReworkCarbonBackend() },
                useSyntheticAudio: true,
                observeSystemDevicesAndActivation: false,
                presentFloatingPanels: false
            ))
            addTeardownBlock { await MainActor.run { app.shutdown() } }

            XCTAssertFalse(app.isEffectiveLocalOnly)
            app.selectedSTTProvider = providerID
            let opID = UUID()
            let w = try app.recoveryStore.beginWriter(operationID: opID)
            try w.appendPCM16LE(Data([0x10, 0x20, 0x30, 0x40]))
            let r = try w.finish()
            try app.recoveryStore.saveRetryRecord(RecoveryRetryRecord(receipt: r, documentID: nil, providerID: providerID.rawValue, language: "ko", confidentialLocalOnly: false, ttlHours: 24))
            app.restorePendingRecoveryFromDisk()

            app.recoverPendingAudio()
            let entered = await cred.waitUntilLoadEntered()
            XCTAssertTrue(entered)
            XCTAssertEqual(http.snapshotRequests().count, 0)

            if providerID == .elevenLabsScribe {
                app.confidentialLocalOnly = true
            } else {
                app.selectedSTTProvider = .appleOnDevice
            }
            cred.release()
            await assertWaitUntil { app.phase == .idle }

            XCTAssertEqual(http.snapshotRequests().count, 0)
            XCTAssertEqual(app.lastCommittedText, "로컬 온디바이스 복구")
            XCTAssertEqual(app.library.state.documents.first?.confidentialLocalOnly, true)
        }
    }

    // MARK: Round 2 P1-M2: Cancelled History Retry Mid-Credential-Lookup Sends 0 HTTP & Keeps Recording B Clean

    func testCancelledHistoryRetryDuringCredentialLookupSendsZeroHTTPAndPreservesSessionB() async throws {
        for providerID in [STTProviderID.elevenLabsScribe, .cartesiaDirect] {
            let dir = try tempDir("r2-m2-\(providerID.rawValue)")
            let cred = GatedAppCredStore(paused: true)
            let http = RecordingAppHTTPTransport { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"text":"늦은 클라우드 응답","language_code":"kor"}"#.utf8), resp)
            }
            let sttStreamCtrl = ReworkSTTController()
            sttStreamCtrl.setStreamFinal("새 세션 B 결과", for: .appleOnDevice)
            let llmRecorder = ReworkLLMRecorder()

            let app = AppModel(environment: AppModelEnvironment(
                isFixture: false,
                dataDirectory: dir,
                credentialStore: cred,
                llmPostProcessorFactory: { _ in llmRecorder },
                llmProviderFactory: { _ in llmRecorder },
                sttProviderFactory: { id, cs, health, _ in
                    switch id {
                    case .elevenLabsScribe:
                        return ElevenLabsSTTAdapter(credentialStore: cs, wsTransport: AppNoOpWSTransport(), httpTransport: http, healthRegistry: health)
                    case .cartesiaDirect:
                        return CartesiaDirectSTTAdapter(credentialStore: cs, wsTransport: AppNoOpWSTransport(), httpTransport: http, healthRegistry: health)
                    case .appleOnDevice:
                        return ReworkMockSTTProvider(id: .appleOnDevice, capabilities: STTProviderCapabilities(supportsStreaming: false, supportsBatch: true, supportsInterim: false, supportsExplicitFinalize: false, emitsSessionFinalized: false, fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko-KR"), controller: ReworkSTTController())
                    default:
                        return ReworkMockSTTProvider(id: id, capabilities: .livekitDeepgram, controller: sttStreamCtrl)
                    }
                },
                axBackend: ReworkAXBackend(),
                axSurroundingBackend: ReworkAXBackend(),
                pasteboardFactory: { _ in ReworkPasteFactory() },
                keyPoster: ReworkKeyPoster(),
                keyCodeResolver: ReworkKeyCodeResolver(),
                insertionPermissions: ReworkPermissions(),
                permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
                eventTapFactory: ReworkTapFactory(),
                carbonBackend: { ReworkCarbonBackend() },
                useSyntheticAudio: true,
                observeSystemDevicesAndActivation: false,
                presentFloatingPanels: false
            ))
            addTeardownBlock { await MainActor.run { app.shutdown() } }

            let opA = UUID()
            let wA = try app.recoveryStore.beginWriter(operationID: opA)
            try wA.appendPCM16LE(Data([0x10, 0x20, 0x30, 0x40]))
            let rA = try wA.finish()
            let docA = LibraryDocument(
                kind: .dictation,
                title: "대기 재시도 A",
                sttProvider: providerID.rawValue,
                status: .uploadFailed,
                lastOperationID: opA
            )
            try app.library.update { $0.documents.append(docA) }
            try app.recoveryStore.saveRetryRecord(RecoveryRetryRecord(
                receipt: rA,
                documentID: docA.id,
                providerID: providerID.rawValue,
                language: "ko",
                confidentialLocalOnly: false,
                ttlHours: 24
            ))

            app.selectedSTTProvider = providerID
            let retryTask = Task { await app.retryDocumentRecovery(documentID: docA.id) }
            let entered = await cred.waitUntilLoadEntered()
            XCTAssertTrue(entered)
            XCTAssertEqual(http.snapshotRequests().count, 0)

            app.cancel()
            XCTAssertEqual(app.phase, .idle)

            // Begin fresh Session B (appleOnDevice batch) while A's cred lookup finishes.
            let bCtrl = sttStreamCtrl
            bCtrl.setStreamFinal("세션 B 전사 완료", for: .livekitDeepgram)
            app.selectedSTTProvider = .livekitDeepgram
            app.begin(fromShortcut: true)
            await assertWaitUntil { app.phase == .recording }

            cred.release()
            let retryResult = await retryTask.value
            XCTAssertFalse(retryResult)

            XCTAssertEqual(http.snapshotRequests().count, 0)
            let disabled = await app.sttHealthRegistry.isDisabled(providerID)
            XCTAssertFalse(disabled)
            XCTAssertEqual(try app.recoveryStore.loadRetryRecords().count, 1)
            XCTAssertEqual(app.phase, .recording)

            app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
            try await Task.sleep(for: .milliseconds(30))
            app.stop()
            await assertWaitUntil { app.phase == .idle }
            XCTAssertEqual(app.lastCommittedText, "다듬기: 세션 B 전사 완료")
            XCTAssertNotEqual(app.library.state.documents.first(where: { $0.id == docA.id })?.status, .completed)
        }
    }

    // MARK: Round 2 P1-M7: SettingsController Purge Reports Failure on Inaccessible Mirror & Unmounted Path

    func testSettingsControllerPurgeReportsFailureOnInaccessibleMirrorAndUnmountedPath() async throws {
        let dir = try tempDir("r2-m7-ui")
        let mirrorRootParent = try tempDir("r2-m7-parent")
        addTeardownBlock {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mirrorRootParent.path)
        }
        let mirrorDir = mirrorRootParent.appendingPathComponent("mirror", isDirectory: true)
        let app = makeApp(dataDir: dir)
        let deviceID = UUID()
        let secretPhrase = "인앱-권한거부-미러잔존-771"
        let doc = LibraryDocument(kind: .dictation, title: "미러 테스트", original: secretPhrase, result: secretPhrase)
        try app.library.update { $0.documents.append(doc) }
        _ = try await FolderSync().synchronize(state: app.library.state, localAssets: app.library.assets, folder: mirrorDir, deviceID: deviceID)
        try app.library.deleteDocument(doc.id)

        // 1. Inaccessible ancestor (chmod 000) -> fails explicitly without claiming success.
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: mirrorRootParent.path)
        app.settings.syncPath = mirrorDir.path
        let deniedCount = app.settings.purgeDeletedNow(includeBackupsAndSync: true)
        XCTAssertEqual(deniedCount, 0)
        XCTAssertFalse(app.settings.lastPurgeSucceeded)
        XCTAssertTrue(app.settings.message.hasPrefix("정리 실패:"))

        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: mirrorRootParent.path)
        let manifestURL = mirrorDir.appendingPathComponent("VoiceDraft/device-\(deviceID.uuidString).json")
        XCTAssertTrue((try String(contentsOf: manifestURL, encoding: .utf8)).contains(secretPhrase))

        // 2. Non-existent / unmounted configured mirror path -> fails explicitly.
        app.settings.syncPath = mirrorRootParent.appendingPathComponent("unmounted-drive").path
        let missingCount = app.settings.purgeDeletedNow(includeBackupsAndSync: true)
        XCTAssertEqual(missingCount, 0)
        XCTAssertFalse(app.settings.lastPurgeSucceeded)
        XCTAssertTrue(app.settings.message.hasPrefix("정리 실패:"))

        // 3. Restored accessible mirror succeeds and purges manifest.
        app.settings.syncPath = mirrorDir.path
        let okCount = app.settings.purgeDeletedNow(includeBackupsAndSync: true)
        XCTAssertGreaterThan(okCount, 0)
        XCTAssertTrue(app.settings.lastPurgeSucceeded)
        XCTAssertFalse((try String(contentsOf: manifestURL, encoding: .utf8)).contains(secretPhrase))
    }

    // MARK: Round 2 P1-M8: Expired Pending Recovery In Same Run Blocks Home/Menu/HUD/History Retry

    func testExpiredPendingRecoveryInSameRunBlocksHomeMenuHUDAndHistoryRetry() async throws {
        let dir = try tempDir("r2-m8-exp")
        let stt = ReworkSTTController()
        let llm = ReworkLLMRecorder()
        let app = makeApp(dataDir: dir, sttController: stt, llmRecorder: llm)
        app.selectedSTTProvider = .elevenLabsScribe

        let opID = UUID()
        let w = try app.recoveryStore.beginWriter(operationID: opID)
        try w.appendPCM16LE(Data([0x10, 0x20, 0x30, 0x40]))
        let r = try w.finish()
        let doc = LibraryDocument(kind: .dictation, title: "만료 테스트", sttProvider: STTProviderID.elevenLabsScribe.rawValue, status: .uploadFailed, lastOperationID: opID)
        try app.library.update { $0.documents.append(doc) }
        try app.recoveryStore.saveRetryRecord(RecoveryRetryRecord(
            receipt: r,
            documentID: doc.id,
            providerID: STTProviderID.elevenLabsScribe.rawValue,
            language: "ko",
            confidentialLocalOnly: false,
            ttlHours: 0.15 / 3600.0
        ))

        app.restorePendingRecoveryFromDisk()
        XCTAssertTrue(app.canRecoverLatestAudio)
        XCTAssertTrue(app.hasPendingAudio)
        XCTAssertNotNil(app.recoveryRecord(for: doc))

        // Wait past short TTL WITHOUT restarting AppModel.
        try await Task.sleep(for: .milliseconds(250))

        XCTAssertFalse(app.canRecoverLatestAudio)
        XCTAssertFalse(app.hasPendingAudio)
        XCTAssertNil(app.recoveryRecord(for: doc))

        // Invoking Home retry(), Menu recoverPendingAudio(), and History retryDocumentRecovery() yields 0 provider calls.
        app.retry()
        app.recoverPendingAudio()
        let histOK = await app.retryDocumentRecovery(documentID: doc.id)
        XCTAssertFalse(histOK)
        XCTAssertTrue(stt.snapshotBatchCalls().isEmpty)
        let expiredPolishes = await llm.polishRecords.count
        XCTAssertEqual(expiredPolishes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: r.url.path))
    }

    // MARK: Round 2 P1-M9: Live AX Opt-Out / Allowlist Removal / Secure Input Mid-Preparation

    func testAXOptOutAllowlistRemovalAndSecureInputDuringGemmaCredentialLookupPreventAXEgress() async throws {
        enum Mutation { case optOut, removeAllowlist, secureInput, none }

        for mutation in [Mutation.optOut, .removeAllowlist, .secureInput, .none] {
            let dir = try tempDir("r2-m9-\(String(describing: mutation))")
            let stt = ReworkSTTController()
            stt.setStreamFinal("회의 내용", for: .livekitDeepgram)
            let cred = GatedAppCredStore(paused: true)
            let http = RecordingAppHTTPTransport { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"회의 내용입니다.\"}"}}]}"#.utf8), resp)
            }
            let notesTarget = AXTargetSnapshot(pid: 9001, bundleIdentifier: "com.apple.Notes", appName: "Notes", windowTitle: "로컬 메모")
            let ax = ReworkAXBackend(target: notesTarget)
            let perms = ReworkPermissions()

            let app = AppModel(environment: AppModelEnvironment(
                isFixture: false,
                dataDirectory: dir,
                credentialStore: cred,
                llmPostProcessorFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                llmProviderFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                sttProviderFactory: { id, _, _, _ in
                    ReworkMockSTTProvider(id: id, capabilities: .livekitDeepgram, controller: stt)
                },
                axBackend: ax,
                axSurroundingBackend: ax,
                pasteboardFactory: { _ in ReworkPasteFactory() },
                keyPoster: ReworkKeyPoster(),
                keyCodeResolver: ReworkKeyCodeResolver(),
                insertionPermissions: perms,
                permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
                eventTapFactory: ReworkTapFactory(),
                carbonBackend: { ReworkCarbonBackend() },
                useSyntheticAudio: true,
                observeSystemDevicesAndActivation: false,
                presentFloatingPanels: false
            ))
            addTeardownBlock { await MainActor.run { app.shutdown() } }

            app.axCursorContextEnabled = true
            app.axCursorContextAllowedBundleIDs = ["com.apple.Notes"]

            app.begin(fromShortcut: true)
            await assertWaitUntil { app.phase == .recording }
            app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
            try await Task.sleep(for: .milliseconds(30))
            app.stop()

            let entered = await cred.waitUntilLoadEntered()
            XCTAssertTrue(entered)
            XCTAssertEqual(http.snapshotRequests().count, 0)

            switch mutation {
            case .optOut:
                app.axCursorContextEnabled = false
            case .removeAllowlist:
                app.axCursorContextAllowedBundleIDs = []
            case .secureInput:
                perms.secureInput = true
            case .none:
                break
            }

            cred.release()
            if mutation == .secureInput {
                await assertWaitUntil { app.phase == .resultPopup }
                app.resultPopup.dismiss()
            } else {
                await assertWaitUntil { app.phase == .idle }
            }

            let reqs = http.snapshotRequests()
            if mutation == .none {
                XCTAssertEqual(reqs.count, 1)
                let body = String(decoding: try XCTUnwrap(reqs.first?.httpBody), as: UTF8.self)
                XCTAssertTrue(body.contains("AX_BEFORE_CONTEXT"))
            } else {
                for req in reqs {
                    let body = String(decoding: try XCTUnwrap(req.httpBody), as: UTF8.self)
                    XCTAssertFalse(body.contains("AX_BEFORE_CONTEXT"))
                    XCTAssertFalse(body.contains("AX_AFTER_CONTEXT"))
                }
            }
        }
    }

    // MARK: Round 3 P1-C1: StudioModel.rerun & Workspace Entrypoints Live Local-Only / Apple On-Device Cutoff

    func testStudioRerunAndWorkspaceEntrypointsLiveLocalOnlyAndAppleOnDeviceCutoff() async throws {
        enum CutoffAction { case toggleLocalOnly, selectAppleOnDevice, repeatedToggle, alreadyConfidential, positiveControl }

        for action in [
            CutoffAction.toggleLocalOnly,
            .selectAppleOnDevice,
            .repeatedToggle,
            .alreadyConfidential,
            .positiveControl
        ] {
            for key in prefKeys {
                UserDefaults.standard.removeObject(forKey: key)
            }
            let dir = try tempDir("r3-c1-rerun-\(String(describing: action))")
            let pauseLookup = (action != .alreadyConfidential && action != .positiveControl)
            let cred = GatedAppCredStore(paused: pauseLookup)
            let http = RecordingAppHTTPTransport { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"재실행 다듬기 결과\"}"}}]}"#.utf8), resp)
            }

            let app = AppModel(environment: AppModelEnvironment(
                isFixture: false,
                dataDirectory: dir,
                credentialStore: cred,
                llmPostProcessorFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                llmProviderFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                sttProviderFactory: { id, _, _, _ in
                    ReworkMockSTTProvider(id: id, capabilities: .livekitDeepgram, controller: ReworkSTTController())
                },
                axBackend: ReworkAXBackend(),
                axSurroundingBackend: ReworkAXBackend(),
                pasteboardFactory: { _ in ReworkPasteFactory() },
                keyPoster: ReworkKeyPoster(),
                keyCodeResolver: ReworkKeyCodeResolver(),
                insertionPermissions: ReworkPermissions(),
                permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
                eventTapFactory: ReworkTapFactory(),
                carbonBackend: { ReworkCarbonBackend() },
                useSyntheticAudio: true,
                observeSystemDevicesAndActivation: false,
                presentFloatingPanels: false
            ))
            addTeardownBlock { await MainActor.run { app.shutdown() } }

            let doc = LibraryDocument(
                kind: .dictation,
                title: "재실행 문서",
                original: "재실행 원문",
                result: "이전 결과",
                confidentialLocalOnly: action == .alreadyConfidential
            )
            try app.library.update { $0.documents.append(doc) }

            let rerunTask = Task { @MainActor in
                await app.studio.rerun(doc)
            }

            if pauseLookup {
                let entered = await cred.waitUntilLoadEntered()
                XCTAssertTrue(entered)
                XCTAssertEqual(http.snapshotRequests().count, 0)

                switch action {
                case .toggleLocalOnly:
                    app.confidentialLocalOnly = true
                case .selectAppleOnDevice:
                    app.selectedSTTProvider = .appleOnDevice
                case .repeatedToggle:
                    app.confidentialLocalOnly = true
                    app.confidentialLocalOnly = false
                case .alreadyConfidential, .positiveControl:
                    break
                }
                cred.release()
            }

            await rerunTask.value

            let reqs = http.snapshotRequests()
            let saved = app.library.state.documents.first(where: { $0.id == doc.id })
            if action == .positiveControl {
                XCTAssertEqual(reqs.count, 1)
                XCTAssertEqual(saved?.result, "재실행 다듬기 결과")
                XCTAssertEqual(saved?.confidentialLocalOnly, false)
            } else {
                XCTAssertEqual(reqs.count, 0)
                let totalBytes = reqs.reduce(0) { $0 + ($1.httpBody?.count ?? 0) }
                XCTAssertEqual(totalBytes, 0)
                XCTAssertEqual(saved?.result, "재실행 원문")
                XCTAssertEqual(saved?.confidentialLocalOnly, true)
                XCTAssertEqual(saved?.llmProvider, LLMProviderID.localOnlyRaw.rawValue)
            }
        }

        // Other Workspace / App provider entrypoints obey live Local-Only / Apple On-Device mid-lookup cutoff too:
        // 1) AppModel.refineCurrent mid-lookup Local-Only toggle -> 0 HTTP, preserves local classification.
        do {
            for key in prefKeys { UserDefaults.standard.removeObject(forKey: key) }
            let dir = try tempDir("r3-c1-refine")
            let cred = GatedAppCredStore(paused: true)
            let http = RecordingAppHTTPTransport { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"다듬기 유출\"}"}}]}"#.utf8), resp)
            }
            let app = AppModel(environment: AppModelEnvironment(
                isFixture: false,
                dataDirectory: dir,
                credentialStore: cred,
                llmPostProcessorFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                llmProviderFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                sttProviderFactory: { id, _, _, _ in ReworkMockSTTProvider(id: id, capabilities: .livekitDeepgram, controller: ReworkSTTController()) },
                axBackend: ReworkAXBackend(),
                axSurroundingBackend: ReworkAXBackend(),
                pasteboardFactory: { _ in ReworkPasteFactory() },
                keyPoster: ReworkKeyPoster(),
                keyCodeResolver: ReworkKeyCodeResolver(),
                insertionPermissions: ReworkPermissions(),
                permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
                eventTapFactory: ReworkTapFactory(),
                carbonBackend: { ReworkCarbonBackend() },
                useSyntheticAudio: true,
                observeSystemDevicesAndActivation: false,
                presentFloatingPanels: false
            ))
            addTeardownBlock { await MainActor.run { app.shutdown() } }

            let doc = LibraryDocument(kind: .dictation, title: "홈 재다듬기", original: "홈 원문", result: "홈 원문", confidentialLocalOnly: false)
            try app.library.update { $0.documents.append(doc) }
            app.currentDocumentID = doc.id
            app.rawTranscript = "홈 원문"

            app.refineCurrent()
            let refineEntered = await cred.waitUntilLoadEntered()
            XCTAssertTrue(refineEntered)
            XCTAssertEqual(http.snapshotRequests().count, 0)
            app.confidentialLocalOnly = true
            cred.release()
            await assertWaitUntil { app.phase == .idle }

            XCTAssertEqual(http.snapshotRequests().count, 0)
            XCTAssertEqual(app.result, "홈 원문")
            XCTAssertEqual(app.library.state.documents.first(where: { $0.id == doc.id })?.confidentialLocalOnly, true)
        }

        // 2) StudioModel.ask & StudioModel.summarize mid-lookup switch to Apple On-Device -> 0 HTTP.
        do {
            for key in prefKeys { UserDefaults.standard.removeObject(forKey: key) }
            let dir = try tempDir("r3-c1-ask-sum")
            let cred = GatedAppCredStore(paused: true)
            let http = RecordingAppHTTPTransport { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"유출 응답\"}"}}]}"#.utf8), resp)
            }
            let app = AppModel(environment: AppModelEnvironment(
                isFixture: false,
                dataDirectory: dir,
                credentialStore: cred,
                llmPostProcessorFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                llmProviderFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                sttProviderFactory: { id, _, _, _ in ReworkMockSTTProvider(id: id, capabilities: .livekitDeepgram, controller: ReworkSTTController()) },
                axBackend: ReworkAXBackend(),
                axSurroundingBackend: ReworkAXBackend(),
                pasteboardFactory: { _ in ReworkPasteFactory() },
                keyPoster: ReworkKeyPoster(),
                keyCodeResolver: ReworkKeyCodeResolver(),
                insertionPermissions: ReworkPermissions(),
                permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
                eventTapFactory: ReworkTapFactory(),
                carbonBackend: { ReworkCarbonBackend() },
                useSyntheticAudio: true,
                observeSystemDevicesAndActivation: false,
                presentFloatingPanels: false
            ))
            addTeardownBlock { await MainActor.run { app.shutdown() } }

            let doc = LibraryDocument(kind: .meeting, title: "회의", original: "안건 정리 원문", result: "안건 정리 원문", confidentialLocalOnly: false)
            try app.library.update { $0.documents.append(doc) }

            let askTask = Task { @MainActor in await app.studio.ask(doc.id, question: "핵심이 뭔가요?") }
            let askEntered = await cred.waitUntilLoadEntered()
            XCTAssertTrue(askEntered)
            app.selectedSTTProvider = .appleOnDevice
            cred.release()
            await askTask.value
            XCTAssertEqual(http.snapshotRequests().count, 0)
            XCTAssertTrue(app.library.state.documents.first?.chat.isEmpty == true)
        }

        do {
            for key in prefKeys { UserDefaults.standard.removeObject(forKey: key) }
            let dir = try tempDir("r3-c1-summarize")
            let cred = GatedAppCredStore(paused: true)
            let http = RecordingAppHTTPTransport { req in
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"choices":[{"message":{"content":"{\"text\":\"유출 요약\"}"}}]}"#.utf8), resp)
            }
            let app = AppModel(environment: AppModelEnvironment(
                isFixture: false,
                dataDirectory: dir,
                credentialStore: cred,
                llmPostProcessorFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                llmProviderFactory: { cs in LiveKitGemmaClient(credentialStore: cs, transport: http) },
                sttProviderFactory: { id, _, _, _ in ReworkMockSTTProvider(id: id, capabilities: .livekitDeepgram, controller: ReworkSTTController()) },
                axBackend: ReworkAXBackend(),
                axSurroundingBackend: ReworkAXBackend(),
                pasteboardFactory: { _ in ReworkPasteFactory() },
                keyPoster: ReworkKeyPoster(),
                keyCodeResolver: ReworkKeyCodeResolver(),
                insertionPermissions: ReworkPermissions(),
                permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
                eventTapFactory: ReworkTapFactory(),
                carbonBackend: { ReworkCarbonBackend() },
                useSyntheticAudio: true,
                observeSystemDevicesAndActivation: false,
                presentFloatingPanels: false
            ))
            addTeardownBlock { await MainActor.run { app.shutdown() } }

            let doc = LibraryDocument(kind: .meeting, title: "요약 회의", original: "요약 원문", result: "요약 원문", confidentialLocalOnly: false)
            try app.library.update { $0.documents.append(doc) }

            let sumTask = Task { @MainActor in await app.studio.summarize(doc.id) }
            let sumEntered = await cred.waitUntilLoadEntered()
            XCTAssertTrue(sumEntered)
            app.confidentialLocalOnly = true
            cred.release()
            await sumTask.value
            XCTAssertEqual(http.snapshotRequests().count, 0)
            XCTAssertTrue(app.library.state.documents.first?.summary.isEmpty == true)
        }
    }

    // MARK: Round 3 P1-M1: Unconfirmed ElevenLabs Timeout Falls Back to Verified WAV Batch Recovery (Never Commits Prefix)

    func testElevenLabsUnconfirmedCommitFallsBackToVerifiedWAVRecoveryWithoutTruncatedPrefix() async throws {
        let dir = try tempDir("r3-m1-app-recovery")
        let cred = ReworkAppCredStore()
        let sttCtrl = ReworkSTTController()
        sttCtrl.setBatchBehavior(
            .init(
                result: .success(TranscriptionResult(text: "완전한 로컬 복구 문장", segments: [], language: "ko-KR", duration: 0.3)),
                suspendUntilReleased: false
            ),
            for: .appleOnDevice
        )
        let http = RecordingAppHTTPTransport { req in
            let url = req.url!
            if url.path.contains("/v1/speech-to-text") {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"text":"완전한 배치 복구 문장","language_code":"kor"}"#.utf8), resp)
            }
            let resp = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data(), resp)
        }
        let llm = ReworkLLMRecorder()

        let socket = PreCommitOnlyElevenLabsSocket()
        let app = AppModel(environment: AppModelEnvironment(
            isFixture: false,
            dataDirectory: dir,
            credentialStore: cred,
            llmPostProcessorFactory: { _ in llm },
            llmProviderFactory: { _ in llm },
            sttProviderFactory: { id, cs, health, _ in
                switch id {
                case .elevenLabsScribe:
                    return ElevenLabsSTTAdapter(
                        credentialStore: cs,
                        wsTransport: PreCommitOnlyWSTransport(socket: socket),
                        httpTransport: http,
                        healthRegistry: health,
                        timings: ElevenLabsSTTTimings(
                            connectTimeoutSeconds: 0.5,
                            sessionStartedTimeoutSeconds: 0.5,
                            finalizeTimeoutSeconds: 0.12,
                            postFinalDrainTimeoutSeconds: 0.03
                        )
                    )
                case .appleOnDevice:
                    return ReworkMockSTTProvider(
                        id: .appleOnDevice,
                        capabilities: STTProviderCapabilities(
                            supportsStreaming: false, supportsBatch: true, supportsInterim: false,
                            supportsExplicitFinalize: false, emitsSessionFinalized: false,
                            fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko-KR"
                        ),
                        controller: sttCtrl
                    )
                default:
                    return ReworkMockSTTProvider(id: id, capabilities: .livekitDeepgram, controller: sttCtrl)
                }
            },
            axBackend: ReworkAXBackend(),
            axSurroundingBackend: ReworkAXBackend(),
            pasteboardFactory: { _ in ReworkPasteFactory() },
            keyPoster: ReworkKeyPoster(),
            keyCodeResolver: ReworkKeyCodeResolver(),
            insertionPermissions: ReworkPermissions(),
            permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
            eventTapFactory: ReworkTapFactory(),
            carbonBackend: { ReworkCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false,
            presentFloatingPanels: false
        ))
        addTeardownBlock { await MainActor.run { app.shutdown() } }

        app.selectedSTTProvider = .elevenLabsScribe
        app.begin(fromShortcut: false)
        await assertWaitUntil { app.phase == .recording }
        app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app.stop()

        await assertWaitUntil { app.phase == .idle }
        XCTAssertEqual(app.lastCommittedText, "다듬기: 완전한 배치 복구 문장")
        XCTAssertFalse(app.lastCommittedText.contains("잘린 앞부분만"))
        XCTAssertEqual(app.library.state.documents.first?.original, "완전한 배치 복구 문장")
    }

    // MARK: Round 4 P1-M1: Queued Plain committed_transcript After Commit Without Final Boundary Falls Back to WAV Recovery

    func testElevenLabsQueuedPlainPrefixAfterCommitFallsBackToVerifiedWAVRecoveryNotTruncatedHistory() async throws {
        let dir = try tempDir("r4-m1-plain-postcommit-wav-recovery")
        let cred = ReworkAppCredStore()
        let sttCtrl = ReworkSTTController()
        let http = RecordingAppHTTPTransport { req in
            let url = req.url!
            if url.path.contains("/v1/speech-to-text") {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"text":"검증된 WAV 전체 복구 문장","language_code":"kor"}"#.utf8), resp)
            }
            let resp = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data(), resp)
        }
        let llm = ReworkLLMRecorder()

        let socket = PostCommitPlainPrefixOnlyElevenLabsSocket()
        let app = AppModel(environment: AppModelEnvironment(
            isFixture: false,
            dataDirectory: dir,
            credentialStore: cred,
            llmPostProcessorFactory: { _ in llm },
            llmProviderFactory: { _ in llm },
            sttProviderFactory: { id, cs, health, _ in
                switch id {
                case .elevenLabsScribe:
                    return ElevenLabsSTTAdapter(
                        credentialStore: cs,
                        wsTransport: PostCommitPlainPrefixOnlyWSTransport(socket: socket),
                        httpTransport: http,
                        healthRegistry: health,
                        timings: ElevenLabsSTTTimings(
                            connectTimeoutSeconds: 0.5,
                            sessionStartedTimeoutSeconds: 0.5,
                            finalizeTimeoutSeconds: 0.18,
                            postFinalDrainTimeoutSeconds: 0.03
                        )
                    )
                case .appleOnDevice:
                    return ReworkMockSTTProvider(
                        id: .appleOnDevice,
                        capabilities: STTProviderCapabilities(
                            supportsStreaming: false, supportsBatch: true, supportsInterim: false,
                            supportsExplicitFinalize: false, emitsSessionFinalized: false,
                            fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko-KR"
                        ),
                        controller: sttCtrl
                    )
                default:
                    return ReworkMockSTTProvider(id: id, capabilities: .livekitDeepgram, controller: sttCtrl)
                }
            },
            axBackend: ReworkAXBackend(),
            axSurroundingBackend: ReworkAXBackend(),
            pasteboardFactory: { _ in ReworkPasteFactory() },
            keyPoster: ReworkKeyPoster(),
            keyCodeResolver: ReworkKeyCodeResolver(),
            insertionPermissions: ReworkPermissions(),
            permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
            eventTapFactory: ReworkTapFactory(),
            carbonBackend: { ReworkCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false,
            presentFloatingPanels: false
        ))
        addTeardownBlock { await MainActor.run { app.shutdown() } }

        app.selectedSTTProvider = .elevenLabsScribe
        app.begin(fromShortcut: false)
        await assertWaitUntil { app.phase == .recording }
        app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app.stop()

        await assertWaitUntil { app.phase == .idle }
        XCTAssertEqual(http.snapshotRequests().count, 1)
        XCTAssertEqual(app.lastCommittedText, "다듬기: 검증된 WAV 전체 복구 문장")
        XCTAssertFalse(app.lastCommittedText.contains("앞부분 첫째"))
        XCTAssertFalse(app.lastCommittedText.contains("앞부분 둘째"))
        XCTAssertEqual(app.library.state.documents.first?.original, "검증된 WAV 전체 복구 문장")
        XCTAssertFalse(app.library.state.documents.contains {
            $0.original.contains("앞부분 첫째") || $0.result.contains("앞부분 첫째")
        })
    }

    // MARK: Round 5 P1-M1: Delayed Older Timestamp Companion After Commit Without Final Boundary Falls Back to WAV Recovery

    func testElevenLabsDelayedPriorTimestampCompanionFallsBackToVerifiedWAVRecoveryNotTruncatedPrefix() async throws {
        let dir = try tempDir("r5-m1-prior-companion-wav-recovery")
        let cred = ReworkAppCredStore()
        let sttCtrl = ReworkSTTController()
        let http = RecordingAppHTTPTransport { req in
            let url = req.url!
            if url.path.contains("/v1/speech-to-text") {
                let resp = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
                return (Data(#"{"text":"검증된 전체 WAV 복구 텍스트","language_code":"kor"}"#.utf8), resp)
            }
            let resp = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: nil)!
            return (Data(), resp)
        }
        let llm = ReworkLLMRecorder()

        let socket = DelayedPriorCompanionAppSocket()
        let app = AppModel(environment: AppModelEnvironment(
            isFixture: false,
            dataDirectory: dir,
            credentialStore: cred,
            llmPostProcessorFactory: { _ in llm },
            llmProviderFactory: { _ in llm },
            sttProviderFactory: { id, cs, health, _ in
                switch id {
                case .elevenLabsScribe:
                    return ElevenLabsSTTAdapter(
                        credentialStore: cs,
                        wsTransport: DelayedPriorCompanionAppWSTransport(socket: socket),
                        httpTransport: http,
                        healthRegistry: health,
                        timings: ElevenLabsSTTTimings(
                            connectTimeoutSeconds: 0.5,
                            sessionStartedTimeoutSeconds: 0.5,
                            finalizeTimeoutSeconds: 0.30,
                            postFinalDrainTimeoutSeconds: 0.03
                        )
                    )
                case .appleOnDevice:
                    return ReworkMockSTTProvider(
                        id: .appleOnDevice,
                        capabilities: STTProviderCapabilities(
                            supportsStreaming: false, supportsBatch: true, supportsInterim: false,
                            supportsExplicitFinalize: false, emitsSessionFinalized: false,
                            fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko-KR"
                        ),
                        controller: sttCtrl
                    )
                default:
                    return ReworkMockSTTProvider(id: id, capabilities: .livekitDeepgram, controller: sttCtrl)
                }
            },
            axBackend: ReworkAXBackend(),
            axSurroundingBackend: ReworkAXBackend(),
            pasteboardFactory: { _ in ReworkPasteFactory() },
            keyPoster: ReworkKeyPoster(),
            keyCodeResolver: ReworkKeyCodeResolver(),
            insertionPermissions: ReworkPermissions(),
            permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
            eventTapFactory: ReworkTapFactory(),
            carbonBackend: { ReworkCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false,
            presentFloatingPanels: false
        ))
        addTeardownBlock { await MainActor.run { app.shutdown() } }

        app.selectedSTTProvider = .elevenLabsScribe
        app.begin(fromShortcut: false)
        await assertWaitUntil { app.phase == .recording }
        let handledPreCommit = await socket.waitUntilPreCommitHandled()
        XCTAssertTrue(handledPreCommit)
        app.dictationAudioEngine.enqueueSyntheticSamples(toneSamples)
        try await Task.sleep(for: .milliseconds(30))
        app.stop()

        await assertWaitUntil { app.phase == .idle }
        XCTAssertEqual(http.snapshotRequests().count, 1)
        XCTAssertEqual(app.lastCommittedText, "다듬기: 검증된 전체 WAV 복구 텍스트")
        XCTAssertFalse(app.lastCommittedText.contains("잘린 앞세그먼트"))
        XCTAssertEqual(app.library.state.documents.count, 1)
        XCTAssertEqual(app.library.state.documents.first?.original, "검증된 전체 WAV 복구 텍스트")
        XCTAssertFalse(app.library.state.documents.contains {
            $0.original.contains("잘린 앞세그먼트") || $0.result.contains("잘린 앞세그먼트")
        })
    }
}

private final class PreCommitOnlyWSTransport: WebSocketTransport, @unchecked Sendable {
    private let socket: PreCommitOnlyElevenLabsSocket

    init(socket: PreCommitOnlyElevenLabsSocket) {
        self.socket = socket
    }

    func connect(request: URLRequest) async throws -> any WebSocketSession {
        socket.pushServer(.text(#"{"message_type":"session_started"}"#))
        socket.pushServer(.text(#"{"message_type":"committed_transcript","text":"잘린 앞부분만"}"#))
        return socket
    }
}

private final class PreCommitOnlyElevenLabsSocket: WebSocketSession, @unchecked Sendable {
    private let stream: AsyncStream<WebSocketMessage>
    private let cont: AsyncStream<WebSocketMessage>.Continuation
    private let lock = NSLock()
    private var it: AsyncStream<WebSocketMessage>.AsyncIterator?
    private var closeCount = 0

    init() {
        var c: AsyncStream<WebSocketMessage>.Continuation!
        self.stream = AsyncStream<WebSocketMessage> { c = $0 }
        self.cont = c
    }

    func pushServer(_ message: WebSocketMessage) {
        cont.yield(message)
    }

    func send(_ message: WebSocketMessage) async throws {}

    func receive() async throws -> WebSocketMessage {
        if it == nil { it = stream.makeAsyncIterator() }
        if let msg = await it!.next() { return msg }
        throw STTProviderError.transportDropped
    }

    func sendPing() async throws {}

    func close(code: Int, reason: String?) async {
        lock.withLock { closeCount += 1 }
        cont.finish()
    }
}

private final class PostCommitPlainPrefixOnlyWSTransport: WebSocketTransport, @unchecked Sendable {
    private let socket: PostCommitPlainPrefixOnlyElevenLabsSocket

    init(socket: PostCommitPlainPrefixOnlyElevenLabsSocket) {
        self.socket = socket
    }

    func connect(request: URLRequest) async throws -> any WebSocketSession {
        socket.pushServer(.text(#"{"message_type":"session_started"}"#))
        return socket
    }
}

private final class PostCommitPlainPrefixOnlyElevenLabsSocket: WebSocketSession, @unchecked Sendable {
    private let stream: AsyncStream<WebSocketMessage>
    private let cont: AsyncStream<WebSocketMessage>.Continuation
    private let lock = NSLock()
    private var it: AsyncStream<WebSocketMessage>.AsyncIterator?
    private var sentCommit = false
    private var closeCount = 0

    init() {
        var c: AsyncStream<WebSocketMessage>.Continuation!
        self.stream = AsyncStream<WebSocketMessage> { c = $0 }
        self.cont = c
    }

    func pushServer(_ message: WebSocketMessage) {
        cont.yield(message)
    }

    func send(_ message: WebSocketMessage) async throws {
        if case .text(let json) = message,
           let data = json.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["commit"] as? Bool) == true {
            let shouldPush = lock.withLock { () -> Bool in
                guard !sentCommit else { return false }
                sentCommit = true
                return true
            }
            if shouldPush {
                cont.yield(.text(#"{"message_type":"committed_transcript","text":"앞부분 첫째"}"#))
                cont.yield(.text(#"{"message_type":"committed_transcript","text":"앞부분 둘째"}"#))
            }
        }
    }

    func receive() async throws -> WebSocketMessage {
        if it == nil { it = stream.makeAsyncIterator() }
        if let msg = await it!.next() { return msg }
        throw STTProviderError.transportDropped
    }

    func sendPing() async throws {}

    func close(code: Int, reason: String?) async {
        lock.withLock { closeCount += 1 }
        cont.finish()
    }
}

private final class DelayedPriorCompanionAppWSTransport: WebSocketTransport, @unchecked Sendable {
    private let socket: DelayedPriorCompanionAppSocket

    init(socket: DelayedPriorCompanionAppSocket) {
        self.socket = socket
    }

    func connect(request: URLRequest) async throws -> any WebSocketSession {
        socket.pushServer(.text(#"{"message_type":"session_started"}"#))
        socket.pushServer(.text(#"{"message_type":"committed_transcript","text":"잘린 앞세그먼트"}"#))
        return socket
    }
}

private final class DelayedPriorCompanionAppSocket: WebSocketSession, @unchecked Sendable {
    private let stream: AsyncStream<WebSocketMessage>
    private let cont: AsyncStream<WebSocketMessage>.Continuation
    private let lock = NSLock()
    private var it: AsyncStream<WebSocketMessage>.AsyncIterator?
    private var sentCommit = false
    private var closeCount = 0
    private var receiveCallCount = 0
    private var waiters: [CheckedContinuation<Bool, Never>] = []

    init() {
        var c: AsyncStream<WebSocketMessage>.Continuation!
        self.stream = AsyncStream<WebSocketMessage> { c = $0 }
        self.cont = c
    }

    func pushServer(_ message: WebSocketMessage) {
        cont.yield(message)
    }

    func waitUntilPreCommitHandled(timeout: Duration = .seconds(2)) async -> Bool {
        if lock.withLock({ receiveCallCount >= 3 }) { return true }
        return await withCheckedContinuation { (waiter: CheckedContinuation<Bool, Never>) in
            let immediate = lock.withLock { () -> Bool in
                if receiveCallCount >= 3 { return true }
                waiters.append(waiter)
                return false
            }
            if immediate {
                waiter.resume(returning: true)
            } else {
                Task.detached { [weak self] in
                    try? await Task.sleep(for: timeout)
                    guard let self else { return }
                    let pending = self.lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
                        let copy = self.waiters
                        self.waiters.removeAll()
                        return copy
                    }
                    for w in pending { w.resume(returning: false) }
                }
            }
        }
    }

    func send(_ message: WebSocketMessage) async throws {
        if case .text(let json) = message,
           let data = json.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           (obj["commit"] as? Bool) == true {
            let shouldSchedule = lock.withLock { () -> Bool in
                guard !sentCommit else { return false }
                sentCommit = true
                return true
            }
            if shouldSchedule {
                Task { [cont] in
                    try? await Task.sleep(for: .milliseconds(45))
                    cont.yield(.text(#"{"message_type":"committed_transcript_with_timestamps","text":"잘린 앞세그먼트","words":[{"text":"잘린 앞세그먼트","start":0.0,"end":0.3}]}"#))
                }
            }
        }
    }

    func receive() async throws -> WebSocketMessage {
        let toResume = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            receiveCallCount += 1
            if receiveCallCount >= 3 && !waiters.isEmpty {
                let copy = waiters
                waiters.removeAll()
                return copy
            }
            return []
        }
        for w in toResume { w.resume(returning: true) }
        if it == nil { it = stream.makeAsyncIterator() }
        if let msg = await it!.next() { return msg }
        throw STTProviderError.transportDropped
    }

    func sendPing() async throws {}

    func close(code: Int, reason: String?) async {
        let pending = lock.withLock { () -> [CheckedContinuation<Bool, Never>] in
            closeCount += 1
            let copy = waiters
            waiters.removeAll()
            return copy
        }
        for w in pending { w.resume(returning: false) }
        cont.finish()
    }
}
