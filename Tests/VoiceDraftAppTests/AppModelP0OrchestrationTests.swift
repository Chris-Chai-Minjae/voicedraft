import AppKit
import Carbon
import Foundation
import VoiceDraftCore
import XCTest
import os
@testable import VoiceDraft

private final class OrchestrationCredentialStore: CredentialStore, @unchecked Sendable {
    var clearedCount = 0
    func load() async throws -> BYOKCredentials {
        BYOKCredentials(livekitURL: "wss://agent-gateway.livekit.cloud", livekitAPIKey: "lk", livekitAPISecret: "sec")
    }
    func save(_ credentials: BYOKCredentials) async throws {}
    func deleteAll() async throws {}
    func clearMemoryCache() async { clearedCount += 1 }
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { true }
}

private final class FakeStreamingSession: STTStreamingSession, @unchecked Sendable {
    let events: AsyncStream<STTEvent>
    private let continuation: AsyncStream<STTEvent>.Continuation
    private let failOnFinish: Bool
    private let finalText: String
    private let backgroundDrainDelaySeconds: Double

    init(finalText: String, failOnFinish: Bool = false, backgroundDrainDelaySeconds: Double = 1.5) {
        self.finalText = finalText
        self.failOnFinish = failOnFinish
        self.backgroundDrainDelaySeconds = backgroundDrainDelaySeconds
        var cont: AsyncStream<STTEvent>.Continuation!
        self.events = AsyncStream<STTEvent> { cont = $0 }
        self.continuation = cont
    }

    func sendAudio(_ pcm16le: Data) async throws {}

    func finishAudio() async throws {
        if failOnFinish {
            continuation.yield(.error(.transportDropped))
            continuation.finish()
            throw STTProviderError.transportDropped
        }
        continuation.yield(.transcriptFinalized(finalText))
        // Simulate Deepgram isolated socket drain continuing for 1.5s in the background!
        let cont = continuation
        let delay = backgroundDrainDelaySeconds
        Task {
            try? await Task.sleep(for: .seconds(delay))
            cont.yield(.closed)
            cont.finish()
        }
    }

    func cancel() async {
        continuation.finish()
    }
}

private final class BatchBehaviorBox: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var shouldFail = false
        var resultText = "배치 복구 텍스트"
        var callCount = 0
        var delay: Duration?
        var onBatchStart: (@Sendable () -> Void)?
    }

    var shouldFail: Bool {
        get { lock.withLock { $0.shouldFail } }
        set { lock.withLock { $0.shouldFail = newValue } }
    }

    var resultText: String {
        get { lock.withLock { $0.resultText } }
        set { lock.withLock { $0.resultText = newValue } }
    }

    var callCount: Int {
        lock.withLock { $0.callCount }
    }

    var delay: Duration? {
        get { lock.withLock { $0.delay } }
        set { lock.withLock { $0.delay = newValue } }
    }

    var onBatchStart: (@Sendable () -> Void)? {
        get { lock.withLock { $0.onBatchStart } }
        set { lock.withLock { $0.onBatchStart = newValue } }
    }

    func recordStartAndReadBehavior() -> (shouldFail: Bool, resultText: String, delay: Duration?, onStart: (@Sendable () -> Void)?) {
        lock.withLock { state in
            state.callCount += 1
            return (state.shouldFail, state.resultText, state.delay, state.onBatchStart)
        }
    }
}

private struct FakeOrchestrationSTTProvider: STTProvider {
    let id: STTProviderID
    let capabilities: STTProviderCapabilities
    let streamFinalText: String
    let failStreaming: Bool
    let batchBox: BatchBehaviorBox
    let startDelay: Duration?
    let customSessionFactory: (@Sendable () -> any STTStreamingSession)?

    init(
        id: STTProviderID,
        capabilities: STTProviderCapabilities,
        streamFinalText: String,
        failStreaming: Bool,
        batchBox: BatchBehaviorBox,
        startDelay: Duration? = nil,
        customSessionFactory: (@Sendable () -> any STTStreamingSession)? = nil
    ) {
        self.id = id
        self.capabilities = capabilities
        self.streamFinalText = streamFinalText
        self.failStreaming = failStreaming
        self.batchBox = batchBox
        self.startDelay = startDelay
        self.customSessionFactory = customSessionFactory
    }

    func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        if let startDelay {
            try await Task.sleep(for: startDelay)
        }
        if let customSessionFactory {
            return customSessionFactory()
        }
        return FakeStreamingSession(finalText: streamFinalText, failOnFinish: failStreaming, backgroundDrainDelaySeconds: 1.5)
    }

    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        let behavior = batchBox.recordStartAndReadBehavior()
        behavior.onStart?()
        if let delay = behavior.delay {
            try await Task.sleep(for: delay)
        }
        if behavior.shouldFail {
            throw STTProviderError.transportDropped
        }
        return TranscriptionResult(text: behavior.resultText, segments: [], language: "ko", duration: 0.3)
    }
}

private final class NeverFinalizingSession: STTStreamingSession, @unchecked Sendable {
    let events: AsyncStream<STTEvent>
    private let continuation: AsyncStream<STTEvent>.Continuation

    init() {
        var c: AsyncStream<STTEvent>.Continuation!
        self.events = AsyncStream<STTEvent> { c = $0 }
        self.continuation = c
    }

    func sendAudio(_ pcm16le: Data) async throws {}
    func finishAudio() async throws {} // Intentionally never emits .transcriptFinalized / .closed / .error
    func cancel() async { continuation.finish() }
}

private final class SegmentingStreamingSession: STTStreamingSession, @unchecked Sendable {
    enum Mode: Sendable {
        case deepgramTwoSegment
        case cartesiaLeadingSpaceTwoDelta
        case unconfirmedCloseAfterFirstSegment
    }

    let events: AsyncStream<STTEvent>
    private let continuation: AsyncStream<STTEvent>.Continuation
    private let mode: Mode
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var emittedFirstSegment = false
        var finishCalled = false
    }

    var finishCalled: Bool { lock.withLock { $0.finishCalled } }

    init(mode: Mode) {
        self.mode = mode
        var c: AsyncStream<STTEvent>.Continuation!
        self.events = AsyncStream<STTEvent> { c = $0 }
        self.continuation = c
    }

    func sendAudio(_ pcm16le: Data) async throws {
        let shouldEmit: Bool = lock.withLock { state in
            guard !state.emittedFirstSegment else { return false }
            state.emittedFirstSegment = true
            return true
        }
        guard shouldEmit else { return }
        switch mode {
        case .deepgramTwoSegment:
            continuation.yield(.final("첫 번째 문장입니다."))
        case .cartesiaLeadingSpaceTwoDelta:
            continuation.yield(.final(" 안녕하세요."))
        case .unconfirmedCloseAfterFirstSegment:
            continuation.yield(.final("잘린 첫 문장"))
        }
    }

    func finishAudio() async throws {
        lock.withLock { $0.finishCalled = true }
        switch mode {
        case .deepgramTwoSegment:
            continuation.yield(.final("두 번째 문장입니다."))
            continuation.yield(.transcriptFinalized("첫 번째 문장입니다. 두 번째 문장입니다."))
        case .cartesiaLeadingSpaceTwoDelta:
            let second = " API 테스트입니다."
            continuation.yield(.final(second))
            let joined = LiveKitSTTAdapter.joinFinalFragments(
                [" 안녕하세요.", second],
                rule: .preserveLeadingSpaceFragment
            )
            continuation.yield(.transcriptFinalized(joined))
        case .unconfirmedCloseAfterFirstSegment:
            continuation.yield(.closed)
            continuation.finish()
        }
    }

    func cancel() async {
        continuation.finish()
    }
}

private final class ChunkRecordingStreamingSession: STTStreamingSession, @unchecked Sendable {
    let events: AsyncStream<STTEvent>
    private let continuation: AsyncStream<STTEvent>.Continuation
    private let sendDelay: Duration
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var recordedSequences: [Int] = []
        var finishCalledAfterAudioCount: Int?
        var cancelled = false
    }

    var recordedSequences: [Int] { lock.withLock { $0.recordedSequences } }
    var finishCalledAfterAudioCount: Int? { lock.withLock { $0.finishCalledAfterAudioCount } }

    init(sendDelay: Duration = .milliseconds(1)) {
        self.sendDelay = sendDelay
        var c: AsyncStream<STTEvent>.Continuation!
        self.events = AsyncStream<STTEvent> { c = $0 }
        self.continuation = c
    }

    static func decodeSampleSequence(_ pcm16le: Data) -> Int {
        guard pcm16le.count >= 2 else { return -1 }
        let low = UInt16(pcm16le[pcm16le.startIndex])
        let high = UInt16(pcm16le[pcm16le.startIndex + 1]) << 8
        let raw = Int16(bitPattern: low | high)
        let normalized = Double(raw) / 32767.0
        return Int((normalized / 0.02).rounded())
    }

    func sendAudio(_ pcm16le: Data) async throws {
        let seq = Self.decodeSampleSequence(pcm16le)
        let isCancelled = lock.withLock { state -> Bool in
            if state.cancelled { return true }
            state.recordedSequences.append(seq)
            return false
        }
        if isCancelled { return }
        try? await Task.sleep(for: sendDelay)
    }

    func finishAudio() async throws {
        lock.withLock { state in
            state.finishCalledAfterAudioCount = state.recordedSequences.count
        }
        continuation.yield(.transcriptFinalized("순서 확인"))
        continuation.yield(.closed)
        continuation.finish()
    }

    func cancel() async {
        lock.withLock { $0.cancelled = true }
        continuation.finish()
    }
}

private struct FakeOrchestrationPostProcessor: DictationPostProcessor {
    let outcomeBuilder: @Sendable (String) -> PolishOutcome
    func polish(rawTranscript: String, mode: DictationMode, language: String, vocabulary: [String], style: String, deadlineSeconds: Double) async -> PolishOutcome {
        outcomeBuilder(rawTranscript)
    }
}

private actor FakeOrchestrationAXBackend: AXInsertionBackend {
    let snapshot: AXTargetSnapshot
    var insertedTexts: [String] = []

    init(snapshot: AXTargetSnapshot) {
        self.snapshot = snapshot
    }

    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { snapshot }
    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { snapshot }
    func readSelectedText(for target: AXTargetSnapshot) async -> String? { nil }
    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult {
        if let block = snapshot.protectedReason {
            return .rejected(ProtectedAppRegistry.fallbackReason(for: block))
        }
        return .valid(snapshot)
    }
    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult {
        insertedTexts.append(text)
        return .verified(insertedRange: AXTextRange(location: 0, length: text.utf16.count))
    }
    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult { .undone }
}

private final class OrchestrationPasteFactory: PasteboardSessionFactory, @unchecked Sendable {
    final class Session: PasteboardSession {
        let onRestore: () -> Void
        init(onRestore: @escaping () -> Void) { self.onRestore = onRestore }
        @MainActor func restore() -> InputPasteboardTransaction.RestoreResult { onRestore(); return .restored }
    }
    var restoreCount = 0
    @MainActor func beginTemporaryPaste(text: String) throws -> any PasteboardSession {
        Session { self.restoreCount += 1 }
    }
}

private struct OrchestrationKeyPoster: KeyEventPoster {
    @MainActor func postCommandV(keyCode: CGKeyCode, toPid pid: pid_t) -> Bool { true }
    @MainActor func postUnicodeString(_ text: String, toPid pid: pid_t) -> Bool { true }
}

private struct OrchestrationPermissions: InsertionPermissionChecking {
    @MainActor func isAccessibilityTrusted() -> Bool { true }
    @MainActor func hasPostEventAccess() -> Bool { true }
    @MainActor func isSecureInputEnabled() -> Bool { false }
}

private final class OrchestrationCarbonBackend: CarbonHotKeyBackend {
    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? { OpaquePointer(bitPattern: 0x3333) }
    func removeHandler(_ handler: EventHandlerRef) {}
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? { OpaquePointer(bitPattern: 0x4444) }
    func unregisterHotKey(_ ref: EventHotKeyRef) {}
}

private final class OrchestrationTapFactory: EventTapFactory, @unchecked Sendable {
    final class Handle: EventTapHandle, @unchecked Sendable {
        let mode: EventTapSubscriptionMode
        var isInvalidated = false
        init(mode: EventTapSubscriptionMode) { self.mode = mode }
        func reEnable() {}
        func invalidate() { isInvalidated = true }
    }
    func createTap(mode: EventTapSubscriptionMode, handler: @escaping @Sendable (HotkeyEventInput) -> Bool) -> (any EventTapHandle)? {
        Handle(mode: mode)
    }
}

@MainActor
final class AppModelP0OrchestrationTests: XCTestCase {
    override func setUp() async throws {
        try await super.setUp()
        UserDefaults.standard.removeObject(forKey: "localRecognition")
        UserDefaults.standard.removeObject(forKey: "confidentialLocalOnly")
    }

    override func tearDown() async throws {
        UserDefaults.standard.removeObject(forKey: "localRecognition")
        UserDefaults.standard.removeObject(forKey: "confidentialLocalOnly")
        try await super.tearDown()
    }

    nonisolated private static let batchCapable = STTProviderCapabilities(
        supportsStreaming: false,
        supportsBatch: true,
        supportsInterim: false,
        supportsExplicitFinalize: false,
        emitsSessionFinalized: false,
        fragmentJoinRule: .spaceSeparated,
        defaultLanguage: "ko"
    )

    private func makeApp(
        dataDir: URL,
        target: AXTargetSnapshot,
        failStreaming: Bool = false,
        batchBox: BatchBehaviorBox = BatchBehaviorBox(),
        streamCapabilities: STTProviderCapabilities = .livekitDeepgram,
        streamStartDelay: Duration? = nil,
        customSessionFactory: (@Sendable () -> any STTStreamingSession)? = nil,
        polishOutcomeBuilder: (@Sendable (String) async -> PolishOutcome)? = nil
    ) -> (AppModel, FakeOrchestrationAXBackend, OrchestrationCredentialStore) {
        let creds = OrchestrationCredentialStore()
        let ax = FakeOrchestrationAXBackend(snapshot: target)
        let resolvedPolishBuilder: @Sendable (String) async -> PolishOutcome = polishOutcomeBuilder ?? { raw in
            PolishOutcome(text: "\(raw)!", rawTranscript: raw, polishedCandidate: "\(raw)!")
        }
        let env = AppModelEnvironment(
            isFixture: false,
            dataDirectory: dataDir,
            credentialStore: creds,
            llmPostProcessorFactory: { _ in AsyncOrchestrationPostProcessor(outcomeBuilder: resolvedPolishBuilder) },
            sttProviderFactory: { id, _, _, _ in
                let caps = id == .appleOnDevice ? Self.batchCapable : streamCapabilities
                return FakeOrchestrationSTTProvider(
                    id: id,
                    capabilities: caps,
                    streamFinalText: "회의 일정을 확인하세요",
                    failStreaming: failStreaming,
                    batchBox: batchBox,
                    startDelay: id == .appleOnDevice ? nil : streamStartDelay,
                    customSessionFactory: id == .appleOnDevice ? nil : customSessionFactory
                )
            },
            axBackend: ax,
            pasteboardFactory: { _ in OrchestrationPasteFactory() },
            keyPoster: OrchestrationKeyPoster(),
            keyCodeResolver: FakeKeyCodeResolverForOrch(),
            insertionPermissions: OrchestrationPermissions(),
            permissionProbe: {
                PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .granted, postEventAccess: true)
            },
            eventTapFactory: OrchestrationTapFactory(),
            carbonBackend: { OrchestrationCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false,
            clipboardRestoreDelayMs: 100
        )
        let app = AppModel(environment: env)
        app.bootstrapRuntime()
        return (app, ax, creds)
    }

    func testEndToEndStreamingFinalTriggersImmediatePostProcessingAndCleansUpRecoveryWAV() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Orch1-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = AXTargetSnapshot(pid: 999, bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", selectionRange: AXTextRange(location: 0, length: 0))
        let (app, ax, creds) = makeApp(dataDir: dir, target: target)
        defer { app.shutdown() }

        let startTime = ContinuousClock.now
        app.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(app.phase, .recording)

        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        app.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))

        // Recovery WAV exists during recording.
        XCTAssertFalse(app.recoveryStore.listEntries().isEmpty)

        app.stop()
        for _ in 0..<80 {
            if app.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let elapsed = startTime.duration(to: ContinuousClock.now)
        XCTAssertEqual(app.phase, .idle)
        // Must complete WITHOUT waiting for the 1.5s Deepgram background socket drain!
        XCTAssertLessThan(elapsed, .seconds(1.2))
        XCTAssertEqual(app.result, "회의 일정을 확인하세요!")
        let inserted = await ax.insertedTexts
        XCTAssertEqual(inserted, ["회의 일정을 확인하세요!"])
        // Recovery WAV MUST be deleted after verified insertion.
        XCTAssertTrue(app.recoveryStore.listEntries().isEmpty)

        await app.prepareForTermination()
        XCTAssertGreaterThanOrEqual(creds.clearedCount, 1)
    }

    func testEndToEndProtectedTerminalAndBatchFallbackLifecycle() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Orch2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let terminal = AXTargetSnapshot(
            pid: 888,
            bundleIdentifier: "com.apple.Terminal",
            appName: "Terminal",
            protectedReason: .terminalApp
        )
        let (app, ax, _) = makeApp(dataDir: dir, target: terminal, failStreaming: true)
        defer { app.shutdown() }

        app.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        app.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))

        app.stop()
        for _ in 0..<80 {
            if app.phase == .resultPopup { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(app.phase, .resultPopup)
        XCTAssertTrue(app.resultPopup.isVisible)
        // Apple recovery must bypass the mock cloud polisher that appends "!".
        XCTAssertEqual(app.resultPopup.viewModel.state?.activeText, "배치 복구 텍스트")
        XCTAssertEqual(app.library.state.documents.last?.sttProvider, STTProviderID.appleOnDevice.rawValue)
        XCTAssertEqual(app.library.state.documents.last?.llmProvider, LLMProviderID.localOnlyRaw.rawValue)
        XCTAssertEqual(app.library.state.documents.last?.confidentialLocalOnly, true)
        XCTAssertEqual(app.resultPopup.viewModel.state?.fallbackReason, .terminalProtected)
        let inserted = await ax.insertedTexts
        XCTAssertTrue(inserted.isEmpty)
        XCTAssertTrue(app.recoveryStore.listEntries().isEmpty)
    }

    func testRecoveryWAVRetainedOnBatchFailureAndDeletedAfterManualRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Orch3-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let batchBox = BatchBehaviorBox()
        batchBox.shouldFail = true
        let target = AXTargetSnapshot(pid: 777, bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", selectionRange: AXTextRange(location: 0, length: 0))
        let (app, _, _) = makeApp(dataDir: dir, target: target, failStreaming: true, batchBox: batchBox)
        defer { app.shutdown() }

        app.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        app.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))

        app.stop()
        for _ in 0..<80 {
            if app.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertEqual(app.phase, .idle)
        XCTAssertNotNil(app.errorMessage)
        XCTAssertTrue(app.canRecoverLatestAudio)
        XCTAssertEqual(app.recoveryStore.listEntries().count, 1)

        // Manual retry succeeds and cleans up the recovery WAV.
        batchBox.shouldFail = false
        app.recoverPendingAudio()
        for _ in 0..<80 {
            if app.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        // Apple recovery must bypass the mock cloud polisher that appends "!".
        XCTAssertEqual(app.result, "배치 복구 텍스트")
        XCTAssertEqual(app.library.state.documents.last?.sttProvider, STTProviderID.appleOnDevice.rawValue)
        XCTAssertEqual(app.library.state.documents.last?.llmProvider, LLMProviderID.localOnlyRaw.rawValue)
        XCTAssertEqual(app.library.state.documents.last?.confidentialLocalOnly, true)
        XCTAssertFalse(app.canRecoverLatestAudio)
        XCTAssertTrue(app.recoveryStore.listEntries().isEmpty)
    }

    func testOperationIDSingleOwnerRejectsDuplicateCommit() async {
        let session = DictationSession()
        let token = await session.startRecording(confidentialLocalOnly: false)
        let sink = CountingCommitSink()

        let first = DictationCommitPayload(
            operationID: token.operationID,
            text: "첫번째",
            rawTranscript: "첫번째",
            providerID: .livekitDeepgram,
            confidentialLocalOnly: false
        )
        let second = DictationCommitPayload(
            operationID: token.operationID,
            text: "두번째",
            rawTranscript: "두번째",
            providerID: .livekitDeepgram,
            confidentialLocalOnly: false,
            usedBatchRecovery: true
        )

        async let a = session.commitOnce(token: token, payload: first, sink: sink)
        async let b = session.commitOnce(token: token, payload: second, sink: sink)
        let results = await [a, b]
        XCTAssertEqual(results.filter { $0 == .inserted }.count, 1)
        XCTAssertEqual(results.filter { $0 == .duplicateIgnored }.count, 1)
        let count = await sink.commitCount
        XCTAssertEqual(count, 1)
    }

    func testMultiSentenceDeepgramSegmentsAlwaysCallFinishAudioAndCommitFullTranscript() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-OrchC1a-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = AXTargetSnapshot(pid: 999, bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", selectionRange: AXTextRange(location: 0, length: 0))
        let session = SegmentingStreamingSession(mode: .deepgramTwoSegment)
        let (app, ax, _) = makeApp(
            dataDir: dir,
            target: target,
            customSessionFactory: { session },
            polishOutcomeBuilder: { raw in PolishOutcome(text: raw, rawTranscript: raw) }
        )
        defer { app.shutdown() }

        app.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(app.phase, .recording)

        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        app.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(150))

        app.stop()
        for _ in 0..<80 {
            if app.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertTrue(session.finishCalled)
        XCTAssertEqual(app.result, "첫 번째 문장입니다. 두 번째 문장입니다.")
        let inserted = await ax.insertedTexts
        XCTAssertEqual(inserted, ["첫 번째 문장입니다. 두 번째 문장입니다."])
        XCTAssertTrue(app.recoveryStore.listEntries().isEmpty)
    }

    func testCartesiaLeadingSpaceFinalDeltasAlwaysCallFinishAudioAndPreserveSpacing() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-OrchC1b-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = AXTargetSnapshot(pid: 999, bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", selectionRange: AXTextRange(location: 0, length: 0))
        let session = SegmentingStreamingSession(mode: .cartesiaLeadingSpaceTwoDelta)
        let (app, ax, _) = makeApp(
            dataDir: dir,
            target: target,
            streamCapabilities: .livekitCartesia,
            customSessionFactory: { session },
            polishOutcomeBuilder: { raw in PolishOutcome(text: raw, rawTranscript: raw) }
        )
        defer { app.shutdown() }

        app.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        app.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(150))

        app.stop()
        for _ in 0..<80 {
            if app.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertTrue(session.finishCalled)
        XCTAssertEqual(app.result, "안녕하세요. API 테스트입니다.")
        let inserted = await ax.insertedTexts
        XCTAssertEqual(inserted, ["안녕하세요. API 테스트입니다."])
        XCTAssertTrue(app.recoveryStore.listEntries().isEmpty)
    }

    func testUnconfirmedStreamCloseAfterPartialFinalFallsBackToBatchAndRetainsWAVOnBatchError() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-OrchC1c-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let batchBox = BatchBehaviorBox()
        batchBox.shouldFail = true
        let target = AXTargetSnapshot(pid: 999, bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", selectionRange: AXTextRange(location: 0, length: 0))
        let session = SegmentingStreamingSession(mode: .unconfirmedCloseAfterFirstSegment)
        let (app, ax, _) = makeApp(
            dataDir: dir,
            target: target,
            batchBox: batchBox,
            customSessionFactory: { session },
            polishOutcomeBuilder: { raw in PolishOutcome(text: raw, rawTranscript: raw) }
        )
        defer { app.shutdown() }

        app.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(20))
        }

        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        app.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(150))

        app.stop()
        for _ in 0..<80 {
            if app.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        XCTAssertTrue(session.finishCalled)
        let inserted = await ax.insertedTexts
        XCTAssertTrue(inserted.isEmpty)
        XCTAssertNotNil(app.errorMessage)
        XCTAssertEqual(app.recoveryStore.listEntries().count, 1)

        batchBox.shouldFail = false
        batchBox.resultText = "복구된 전체 문장"
        app.recoverPendingAudio()
        for _ in 0..<80 {
            if app.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(app.result, "복구된 전체 문장")
        XCTAssertTrue(app.recoveryStore.listEntries().isEmpty)
    }

    private static func makeTaggedAudioBlock(seq1: Int, seq2: Int) -> [Float] {
        var block = [Float](repeating: 0, count: 1600)
        for i in 0..<800 {
            block[i] = i == 0 ? Float(seq1) * 0.02 : Float(sin(Double(i) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25)
        }
        for i in 0..<800 {
            block[800 + i] = i == 0 ? Float(seq2) * 0.02 : Float(sin(Double(i) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25)
        }
        return block
    }

    private static func makeTaggedRemainderBlock(seq: Int) -> [Float] {
        var block = [Float](repeating: 0, count: 400)
        for i in 0..<400 {
            block[i] = i == 0 ? Float(seq) * 0.02 : Float(sin(Double(i) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25)
        }
        return block
    }

    func testAppModel50msAudioChunkPipelinePreservesOrderAndFinalizeBarrierAcross25Trials() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-OrchM2-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = AXTargetSnapshot(pid: 999, bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", selectionRange: AXTextRange(location: 0, length: 0))
        let sessionBox = OSAllocatedUnfairLock<ChunkRecordingStreamingSession?>(initialState: nil)
        let (app, _, _) = makeApp(
            dataDir: dir,
            target: target,
            customSessionFactory: {
                let s = ChunkRecordingStreamingSession(sendDelay: .milliseconds(1))
                sessionBox.withLock { $0 = s }
                return s
            },
            polishOutcomeBuilder: { raw in PolishOutcome(text: raw, rawTranscript: raw) }
        )
        defer { app.shutdown() }

        for _ in 0..<25 {
            app.begin(fromShortcut: true)
            for _ in 0..<50 {
                if app.phase == .recording { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(app.phase, .recording)

            // Enqueue 6 x 1600-sample blocks (12 chunks, emitted 2 chunks per drain) + 1 remainder chunk (seq 13)
            for blockIndex in 0..<6 {
                let block = Self.makeTaggedAudioBlock(seq1: blockIndex * 2 + 1, seq2: blockIndex * 2 + 2)
                app.dictationAudioEngine.enqueueSyntheticSamples(block)
                try await Task.sleep(for: .milliseconds(2))
            }
            app.dictationAudioEngine.enqueueSyntheticSamples(Self.makeTaggedRemainderBlock(seq: 13))

            app.stop()
            for _ in 0..<100 {
                if app.phase == .idle { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(app.phase, .idle)

            let currentSession = try XCTUnwrap(sessionBox.withLock { $0 })
            XCTAssertEqual(currentSession.recordedSequences, Array(1...13))
            XCTAssertEqual(currentSession.finishCalledAfterAudioCount, 13)
        }

        // Verify cancellation immediately stops sending queued chunks and never calls finishAudio.
        let slowSession = ChunkRecordingStreamingSession(sendDelay: .milliseconds(25))
        sessionBox.withLock { $0 = slowSession }
        let dir2 = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-OrchM2Cancel-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir2) }
        let (cancelApp, _, _) = makeApp(
            dataDir: dir2,
            target: target,
            customSessionFactory: { slowSession }
        )
        defer { cancelApp.shutdown() }

        cancelApp.begin(fromShortcut: true)
        for _ in 0..<50 {
            if cancelApp.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        for blockIndex in 0..<4 {
            cancelApp.dictationAudioEngine.enqueueSyntheticSamples(Self.makeTaggedAudioBlock(seq1: blockIndex * 2 + 1, seq2: blockIndex * 2 + 2))
        }
        try await Task.sleep(for: .milliseconds(5))
        cancelApp.cancel()
        let countAtCancel = slowSession.recordedSequences.count
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertLessThan(countAtCancel, 8)
        XCTAssertLessThanOrEqual(slowSession.recordedSequences.count, countAtCancel + 1)
        XCTAssertNil(slowSession.finishCalledAfterAudioCount)
    }

    func testHoldToTalkKeyAutoRepeatRebaselineInsertsWhilePostStopTypingRoutesToResultPopup() async throws {
        let baseTarget = AXTargetSnapshot(
            pid: 999,
            bundleIdentifier: "com.apple.TextEdit",
            appName: "TextEdit",
            windowTitle: "Notes.txt",
            isEditable: true,
            isSecure: false,
            selectionRange: AXTextRange(location: 0, length: 0)
        )

        func makeCounterEnv(
            dataDir: URL,
            axBackend: CounterDrivenAXBackend,
            onPolishStart: (@Sendable () async -> Void)? = nil
        ) -> AppModel {
            let env = AppModelEnvironment(
                isFixture: false,
                dataDirectory: dataDir,
                credentialStore: OrchestrationCredentialStore(),
                llmPostProcessorFactory: { _ in
                    AsyncHookPostProcessor(onPolishStart: onPolishStart)
                },
                sttProviderFactory: { id, _, _, _ in
                    let caps = id == .appleOnDevice ? Self.batchCapable : .livekitDeepgram
                    return FakeOrchestrationSTTProvider(
                        id: id,
                        capabilities: caps,
                        streamFinalText: "재기준선 테스트",
                        failStreaming: false,
                        batchBox: BatchBehaviorBox()
                    )
                },
                axBackend: axBackend,
                pasteboardFactory: { _ in OrchestrationPasteFactory() },
                keyPoster: OrchestrationKeyPoster(),
                keyCodeResolver: FakeKeyCodeResolverForOrch(),
                insertionPermissions: OrchestrationPermissions(),
                permissionProbe: {
                    PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .granted, postEventAccess: true)
                },
                eventTapFactory: OrchestrationTapFactory(),
                carbonBackend: { OrchestrationCarbonBackend() },
                useSyntheticAudio: true,
                observeSystemDevicesAndActivation: false,
                clipboardRestoreDelayMs: 100
            )
            let model = AppModel(environment: env)
            model.bootstrapRuntime()
            return model
        }

        // Case 1: Hold-to-talk key auto-repeat increments keyDown during recording -> rebaseline allows Tier 1 insert.
        let dir1 = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-R1-Hold-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir1) }
        let ax1 = CounterDrivenAXBackend(baseTarget: baseTarget)
        let app1 = makeCounterEnv(dataDir: dir1, axBackend: ax1)
        defer { app1.shutdown() }

        app1.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app1.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await ax1.bumpKeyDown(20)
        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        app1.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))
        app1.stop()
        for _ in 0..<80 {
            if app1.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(app1.phase, .idle)
        let inserted1 = await ax1.insertedTexts
        XCTAssertEqual(inserted1, ["재기준선 테스트"])

        // Case 2: Post-stop typing during polishing MUST still fail closed to ResultPopup.
        let dir2 = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-R1-PostKey-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir2) }
        let ax2 = CounterDrivenAXBackend(baseTarget: baseTarget)
        let app2 = makeCounterEnv(dataDir: dir2, axBackend: ax2) {
            await ax2.bumpKeyDown(1)
        }
        defer { app2.shutdown() }

        app2.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app2.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await ax2.bumpKeyDown(10)
        app2.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))
        app2.stop()
        for _ in 0..<80 {
            if app2.phase == .resultPopup { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(app2.phase, .resultPopup)
        XCTAssertEqual(app2.resultPopup.viewModel.state?.fallbackReason, .focusChanged)
        let inserted2 = await ax2.insertedTexts
        XCTAssertTrue(inserted2.isEmpty)

        // Case 3: Mid-recording mouse click MUST still fail closed to ResultPopup.
        let dir3 = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-R1-Click-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir3) }
        let ax3 = CounterDrivenAXBackend(baseTarget: baseTarget)
        let app3 = makeCounterEnv(dataDir: dir3, axBackend: ax3)
        defer { app3.shutdown() }

        app3.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app3.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        await ax3.bumpLeftMouseDown(1)
        app3.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))
        app3.stop()
        for _ in 0..<80 {
            if app3.phase == .resultPopup { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(app3.phase, .resultPopup)
        XCTAssertEqual(app3.resultPopup.viewModel.state?.fallbackReason, .focusChanged)
        let inserted3 = await ax3.insertedTexts
        XCTAssertTrue(inserted3.isEmpty)
    }

    func testRefineCurrentRespectsLocalRecognitionFlagWithoutCloudEgress() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Orch-m4-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = AXTargetSnapshot(pid: 999, bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", selectionRange: AXTextRange(location: 0, length: 0))
        let llmCallCount = OSAllocatedUnfairLock<Int>(initialState: 0)
        let (app, _, _) = makeApp(
            dataDir: dir,
            target: target,
            polishOutcomeBuilder: { raw in
                llmCallCount.withLock { $0 += 1 }
                return PolishOutcome(text: "\(raw)-CLOUD", rawTranscript: raw)
            }
        )
        defer { app.shutdown() }

        // Explicitly exercise the divergence where localRecognition is true while confidentialLocalOnly is false.
        app.localRecognition = true
        app.confidentialLocalOnly = false
        app.mode = .professional
        app.rawTranscript = "로컬 전용 원문"

        app.refineCurrent()
        for _ in 0..<50 {
            if app.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertEqual(app.phase, .idle)
        XCTAssertEqual(llmCallCount.withLock { $0 }, 0)
        XCTAssertEqual(app.result, "로컬 전용 원문")
    }

    func testCancelWhileWaitingForFinalAcross25TrialsReturnsIdleAndAllowsFreshRecording() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Orch-M3-WaitFinal-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = AXTargetSnapshot(pid: 999, bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", selectionRange: AXTextRange(location: 0, length: 0))
        let batchBox = BatchBehaviorBox()
        let useNormalSession = OSAllocatedUnfairLock<Bool>(initialState: false)
        let (app, ax, _) = makeApp(
            dataDir: dir,
            target: target,
            batchBox: batchBox,
            customSessionFactory: {
                if useNormalSession.withLock({ $0 }) {
                    return FakeStreamingSession(finalText: "취소 후 새 녹음", backgroundDrainDelaySeconds: 0.05)
                }
                return NeverFinalizingSession()
            }
        )
        defer { app.shutdown() }

        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }

        for trial in 0..<25 {
            useNormalSession.withLock { $0 = false }
            app.begin(fromShortcut: true)
            for _ in 0..<50 {
                if app.phase == .recording { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(app.phase, .recording)

            app.dictationAudioEngine.enqueueSyntheticSamples(tone)
            try await Task.sleep(for: .milliseconds(30))
            app.stop()
            for _ in 0..<50 {
                if app.phase == .transcribing { break }
                try await Task.sleep(for: .milliseconds(5))
            }
            try await Task.sleep(for: .milliseconds(25))

            app.cancel()
            // Wait long enough for deferred tasks to attempt any wedging transitions.
            try await Task.sleep(for: .milliseconds((trial == 0 || trial == 24) ? 200 : 40))

            XCTAssertEqual(app.phase, .idle)
            XCTAssertEqual(batchBox.callCount, 0)
            let insertedBeforeRetry = await ax.insertedTexts
            XCTAssertTrue(insertedBeforeRetry.isEmpty)
            XCTAssertGreaterThanOrEqual(app.recoveryStore.listEntries().count, 1)

            // Calling begin() immediately after cancel() must NEVER be blocked or overwritten by old cancel teardown.
            if trial == 24 {
                useNormalSession.withLock { $0 = true }
            }
            app.begin(fromShortcut: true)
            XCTAssertTrue(app.phase == .authorizing || app.phase == .recording)

            for _ in 0..<50 {
                if app.phase == .recording { break }
                try await Task.sleep(for: .milliseconds(10))
            }
            XCTAssertEqual(app.phase, .recording)

            if trial < 24 {
                app.cancel()
                XCTAssertEqual(app.phase, .idle)
            } else {
                app.dictationAudioEngine.enqueueSyntheticSamples(tone)
                try await Task.sleep(for: .milliseconds(40))
                app.stop()
                for _ in 0..<80 {
                    if app.phase == .idle { break }
                    try await Task.sleep(for: .milliseconds(20))
                }
                XCTAssertEqual(app.phase, .idle)
                let insertedAfter = await ax.insertedTexts
                XCTAssertEqual(insertedAfter, ["취소 후 새 녹음!"])
                XCTAssertEqual(batchBox.callCount, 0)
            }
        }
    }

    func testCancelDuringPolishingReturnsIdlePreservesWAVAndAllowsFreshRecording() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Orch-M3-Polish-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = AXTargetSnapshot(pid: 999, bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", selectionRange: AXTextRange(location: 0, length: 0))
        let batchBox = BatchBehaviorBox()
        let shouldDelayPolish = OSAllocatedUnfairLock<Bool>(initialState: true)
        let enteredPolish = OSAllocatedUnfairLock<Bool>(initialState: false)
        let (app, ax, _) = makeApp(
            dataDir: dir,
            target: target,
            batchBox: batchBox,
            polishOutcomeBuilder: { raw in
                if shouldDelayPolish.withLock({ $0 }) {
                    enteredPolish.withLock { $0 = true }
                    try? await Task.sleep(for: .milliseconds(250))
                }
                return PolishOutcome(text: "\(raw)!", rawTranscript: raw)
            }
        )
        defer { app.shutdown() }

        app.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        app.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))

        app.stop()
        for _ in 0..<80 {
            if enteredPolish.withLock({ $0 }) && app.phase == .polishing { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(app.phase, .polishing)

        app.cancel()
        try await Task.sleep(for: .milliseconds(320))

        XCTAssertEqual(app.phase, .idle)
        XCTAssertEqual(batchBox.callCount, 0)
        let insertedDuringCancelled = await ax.insertedTexts
        XCTAssertTrue(insertedDuringCancelled.isEmpty)
        XCTAssertEqual(app.recoveryStore.listEntries().count, 1)

        // Immediately start and complete a fresh recording.
        shouldDelayPolish.withLock { $0 = false }
        app.begin(fromShortcut: true)
        for _ in 0..<50 {
            if app.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(app.phase, .recording)
        app.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))
        app.stop()
        for _ in 0..<80 {
            if app.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(app.phase, .idle)
        let insertedAfter = await ax.insertedTexts
        XCTAssertEqual(insertedAfter, ["회의 일정을 확인하세요!"])
        XCTAssertEqual(app.recoveryStore.listEntries().count, 1) // Cancelled recording WAV still preserved, fresh WAV cleaned
    }

    func testCancelDuringConnectingAndBatchRecoveringReturnsIdleAndPermitsFreshRecording() async throws {
        let target = AXTargetSnapshot(pid: 999, bundleIdentifier: "com.apple.TextEdit", appName: "TextEdit", selectionRange: AXTextRange(location: 0, length: 0))

        // Case A: Cancel while connecting/starting stream (.authorizing).
        let dirA = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Orch-M3-Conn-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dirA) }
        let startDelayLock = OSAllocatedUnfairLock<Duration?>(initialState: .milliseconds(200))
        let creds = OrchestrationCredentialStore()
        let axA = FakeOrchestrationAXBackend(snapshot: target)
        let batchA = BatchBehaviorBox()
        let envA = AppModelEnvironment(
            isFixture: false,
            dataDirectory: dirA,
            credentialStore: creds,
            llmPostProcessorFactory: { _ in AsyncOrchestrationPostProcessor { PolishOutcome(text: $0, rawTranscript: $0) } },
            sttProviderFactory: { id, _, _, _ in
                let caps = id == .appleOnDevice ? Self.batchCapable : .livekitDeepgram
                return FakeOrchestrationSTTProvider(
                    id: id,
                    capabilities: caps,
                    streamFinalText: "연결 취소 후 녹음",
                    failStreaming: false,
                    batchBox: batchA,
                    startDelay: id == .appleOnDevice ? nil : startDelayLock.withLock { $0 }
                )
            },
            axBackend: axA,
            pasteboardFactory: { _ in OrchestrationPasteFactory() },
            keyPoster: OrchestrationKeyPoster(),
            keyCodeResolver: FakeKeyCodeResolverForOrch(),
            insertionPermissions: OrchestrationPermissions(),
            permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .granted, postEventAccess: true) },
            eventTapFactory: OrchestrationTapFactory(),
            carbonBackend: { OrchestrationCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false,
            clipboardRestoreDelayMs: 100
        )
        let appA = AppModel(environment: envA)
        appA.bootstrapRuntime()
        defer { appA.shutdown() }

        appA.begin(fromShortcut: true)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(appA.phase, .authorizing)
        appA.cancel()
        XCTAssertEqual(appA.phase, .idle)

        startDelayLock.withLock { $0 = nil }
        appA.begin(fromShortcut: true)
        try await Task.sleep(for: .milliseconds(260))
        XCTAssertEqual(appA.phase, .recording)
        appA.cancel()
        XCTAssertEqual(appA.phase, .idle)

        // Case B: Cancel while .batchRecovering.
        let dirB = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Orch-M3-Batch-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dirB) }
        let batchB = BatchBehaviorBox()
        let failStreaming = OSAllocatedUnfairLock<Bool>(initialState: true)
        let batchEntered = OSAllocatedUnfairLock<Bool>(initialState: false)
        batchB.delay = .milliseconds(250)
        batchB.onBatchStart = { batchEntered.withLock { $0 = true } }
        let axB = FakeOrchestrationAXBackend(snapshot: target)
        let envB = AppModelEnvironment(
            isFixture: false,
            dataDirectory: dirB,
            credentialStore: creds,
            llmPostProcessorFactory: { _ in AsyncOrchestrationPostProcessor { PolishOutcome(text: $0, rawTranscript: $0) } },
            sttProviderFactory: { id, _, _, _ in
                let caps = id == .appleOnDevice ? Self.batchCapable : .livekitDeepgram
                return FakeOrchestrationSTTProvider(
                    id: id,
                    capabilities: caps,
                    streamFinalText: "배치 취소 후 재녹음",
                    failStreaming: failStreaming.withLock { $0 },
                    batchBox: batchB
                )
            },
            axBackend: axB,
            pasteboardFactory: { _ in OrchestrationPasteFactory() },
            keyPoster: OrchestrationKeyPoster(),
            keyCodeResolver: FakeKeyCodeResolverForOrch(),
            insertionPermissions: OrchestrationPermissions(),
            permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .granted, postEventAccess: true) },
            eventTapFactory: OrchestrationTapFactory(),
            carbonBackend: { OrchestrationCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false,
            clipboardRestoreDelayMs: 100
        )
        let appB = AppModel(environment: envB)
        appB.bootstrapRuntime()
        defer { appB.shutdown() }

        appB.begin(fromShortcut: true)
        for _ in 0..<50 {
            if appB.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        appB.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))
        appB.stop()
        for _ in 0..<80 {
            if batchEntered.withLock({ $0 }) && appB.phase == .batchRecovering { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(appB.phase, .batchRecovering)

        appB.cancel()
        try await Task.sleep(for: .milliseconds(320))
        XCTAssertEqual(appB.phase, .idle)
        let insertedB = await axB.insertedTexts
        XCTAssertTrue(insertedB.isEmpty)
        XCTAssertEqual(appB.recoveryStore.listEntries().count, 1)

        failStreaming.withLock { $0 = false }
        appB.begin(fromShortcut: true)
        for _ in 0..<50 {
            if appB.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(appB.phase, .recording)
        appB.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))
        appB.stop()
        for _ in 0..<80 {
            if appB.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(appB.phase, .idle)
        let insertedBAfter = await axB.insertedTexts
        XCTAssertEqual(insertedBAfter, ["배치 취소 후 재녹음"])
    }

    func testLateCancelledSessionFinishAudioErrorDoesNotHijackFreshSessionAcross12Trials() async throws {
        let target = AXTargetSnapshot(
            pid: 999,
            bundleIdentifier: "com.apple.TextEdit",
            appName: "TextEdit",
            selectionRange: AXTextRange(location: 0, length: 0)
        )
        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }

        func runScenario(throwLateErrorFromA: Error?, trials: Int) async throws {
            for trial in 0..<trials {
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Orch-M3Late-\(trial)-\(UUID().uuidString)")
                defer { try? FileManager.default.removeItem(at: dir) }

                let batchBox = BatchBehaviorBox()
                batchBox.resultText = "UNEXPECTED BATCH!"
                let sessionA = ControllableFinishStreamingSession()
                let sessionB = ControllableFinishStreamingSession()
                let nextSession = OSAllocatedUnfairLock<ControllableFinishStreamingSession>(initialState: sessionA)
                defer {
                    sessionA.releaseFinish(throwing: nil)
                    sessionB.releaseFinish(throwing: nil)
                }

                let (app, ax, _) = makeApp(
                    dataDir: dir,
                    target: target,
                    batchBox: batchBox,
                    customSessionFactory: { nextSession.withLock { $0 } },
                    polishOutcomeBuilder: { raw in PolishOutcome(text: raw, rawTranscript: raw) }
                )
                defer { app.shutdown() }

                // Session A: record -> stop -> suspend inside finishAudio -> cancel A.
                app.begin(fromShortcut: true)
                for _ in 0..<50 {
                    if app.phase == .recording { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(app.phase, .recording)
                app.dictationAudioEngine.enqueueSyntheticSamples(tone)
                try await Task.sleep(for: .milliseconds(30))
                app.stop()

                let aEntered = await sessionA.waitUntilFinishEntered()
                XCTAssertTrue(aEntered)
                app.cancel()
                XCTAssertEqual(app.phase, .idle)

                // Session B: immediately start -> record -> stop -> enter B's finishAudio wait.
                nextSession.withLock { $0 = sessionB }
                app.begin(fromShortcut: true)
                for _ in 0..<50 {
                    if app.phase == .recording { break }
                    try await Task.sleep(for: .milliseconds(10))
                }
                XCTAssertEqual(app.phase, .recording)
                app.dictationAudioEngine.enqueueSyntheticSamples(tone)
                try await Task.sleep(for: .milliseconds(30))
                app.stop()

                let bEntered = await sessionB.waitUntilFinishEntered()
                XCTAssertTrue(bEntered)

                // Inject late completion/error from cancelled session A while B is waiting on finishAudio.
                sessionA.releaseFinish(throwing: throwLateErrorFromA)
                try await Task.sleep(for: .milliseconds(100))

                // Deliver B's finish completion and real streaming finalization cleanly without leaking B's continuation.
                sessionB.releaseFinish(throwing: nil)
                sessionB.emitFinalized("FRESH STREAM!")
                for _ in 0..<80 {
                    if app.phase == .idle && sessionB.finishCompleted { break }
                    try await Task.sleep(for: .milliseconds(15))
                }

                XCTAssertEqual(app.phase, .idle)
                XCTAssertTrue(sessionB.finishCompleted)
                XCTAssertEqual(batchBox.callCount, 0)
                let inserted = await ax.insertedTexts
                XCTAssertEqual(inserted, ["FRESH STREAM!"])
                XCTAssertEqual(sessionB.cancelCount, 0)
                XCTAssertEqual(app.recoveryStore.listEntries().count, 1)
            }
        }

        // Control: cancelled session A returns cleanly (3 trials).
        try await runScenario(throwLateErrorFromA: nil, trials: 3)
        // Late-error stress: cancelled session A throws transportDropped (12 trials).
        try await runScenario(throwLateErrorFromA: STTProviderError.transportDropped, trials: 12)
    }
}

private final class ControllableFinishStreamingSession: STTStreamingSession, @unchecked Sendable {
    let events: AsyncStream<STTEvent>
    private let continuation: AsyncStream<STTEvent>.Continuation
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct State {
        var finishEntered = false
        var finishCompleted = false
        var pendingReleaseResult: Result<Void, Error>?
        var finishReleaseWaiter: CheckedContinuation<Void, Error>?
        var cancelCount = 0
    }

    var cancelCount: Int { lock.withLock { $0.cancelCount } }
    var finishCompleted: Bool { lock.withLock { $0.finishCompleted } }

    init() {
        var c: AsyncStream<STTEvent>.Continuation!
        self.events = AsyncStream<STTEvent> { c = $0 }
        self.continuation = c
    }

    func sendAudio(_ pcm16le: Data) async throws {}

    func finishAudio() async throws {
        defer { lock.withLock { $0.finishCompleted = true } }
        try await withCheckedThrowingContinuation { (cont: CheckedContinuation<Void, Error>) in
            let immediateResult: Result<Void, Error>? = lock.withLock { state in
                state.finishEntered = true
                if let result = state.pendingReleaseResult {
                    state.pendingReleaseResult = nil
                    return result
                }
                state.finishReleaseWaiter = cont
                return nil
            }
            if let immediateResult {
                cont.resume(with: immediateResult)
            }
        }
    }

    func waitUntilFinishEntered(timeout: Duration = .seconds(3)) async -> Bool {
        let deadline = ContinuousClock.now + timeout
        while ContinuousClock.now < deadline {
            if lock.withLock({ $0.finishEntered }) {
                return true
            }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return lock.withLock { $0.finishEntered }
    }

    func releaseFinish(throwing error: Error? = nil) {
        let result: Result<Void, Error> = error.map { .failure($0) } ?? .success(())
        let waiter: CheckedContinuation<Void, Error>? = lock.withLock { state in
            if let active = state.finishReleaseWaiter {
                state.finishReleaseWaiter = nil
                return active
            }
            state.pendingReleaseResult = result
            return nil
        }
        waiter?.resume(with: result)
    }

    func emitFinalized(_ text: String) {
        continuation.yield(.transcriptFinalized(text))
        continuation.yield(.closed)
        continuation.finish()
    }

    func cancel() async {
        lock.withLock { $0.cancelCount += 1 }
        continuation.finish()
    }
}

private struct AsyncOrchestrationPostProcessor: DictationPostProcessor {
    let outcomeBuilder: @Sendable (String) async -> PolishOutcome
    func polish(rawTranscript: String, mode: DictationMode, language: String, vocabulary: [String], style: String, deadlineSeconds: Double) async -> PolishOutcome {
        await outcomeBuilder(rawTranscript)
    }
}

private actor CounterDrivenAXBackend: AXInsertionBackend {
    let baseTarget: AXTargetSnapshot
    var counters = InputActivityCounters(keyDown: 1, leftMouseDown: 1, rightMouseDown: 0, otherMouseDown: 0)
    var insertedTexts: [String] = []

    init(baseTarget: AXTargetSnapshot) {
        self.baseTarget = baseTarget
    }

    func bumpKeyDown(_ delta: UInt32 = 1) {
        counters = InputActivityCounters(
            keyDown: counters.keyDown &+ delta,
            leftMouseDown: counters.leftMouseDown,
            rightMouseDown: counters.rightMouseDown,
            otherMouseDown: counters.otherMouseDown
        )
    }

    func bumpLeftMouseDown(_ delta: UInt32 = 1) {
        counters = InputActivityCounters(
            keyDown: counters.keyDown,
            leftMouseDown: counters.leftMouseDown &+ delta,
            rightMouseDown: counters.rightMouseDown,
            otherMouseDown: counters.otherMouseDown
        )
    }

    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? {
        baseTarget.withInputCounterSnapshot(counters)
    }

    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? {
        baseTarget.withInputCounterSnapshot(counters)
    }

    func readSelectedText(for target: AXTargetSnapshot) async -> String? { nil }

    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult {
        AXWorker.evaluateRevalidation(
            original: original,
            currentCounters: counters,
            currentSnapshot: baseTarget.withInputCounterSnapshot(counters),
            sameElement: true,
            sameWindow: true
        )
    }

    func rebaselineKeyboardCounterAfterStop(original: AXTargetSnapshot) async -> AXRevalidationResult {
        AXWorker.evaluateStopTimeKeyboardRebaseline(
            original: original,
            currentCounters: counters,
            currentSnapshot: baseTarget.withInputCounterSnapshot(counters),
            sameElement: true,
            sameWindow: true
        )
    }

    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult {
        insertedTexts.append(text)
        return .verified(insertedRange: AXTextRange(location: 0, length: text.utf16.count))
    }

    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult { .undone }
}

private struct AsyncHookPostProcessor: DictationPostProcessor {
    let onPolishStart: (@Sendable () async -> Void)?

    func polish(rawTranscript: String, mode: DictationMode, language: String, vocabulary: [String], style: String, deadlineSeconds: Double) async -> PolishOutcome {
        if let onPolishStart {
            await onPolishStart()
        }
        return PolishOutcome(text: rawTranscript, rawTranscript: rawTranscript)
    }
}

private actor CountingCommitSink: DictationCommitSink {
    private(set) var commitCount = 0
    func commit(_ payload: DictationCommitPayload) async -> DictationCommitOutcome {
        try? await Task.sleep(for: .milliseconds(20))
        commitCount += 1
        return .inserted
    }
}

private struct FakeKeyCodeResolverForOrch: PasteKeyCodeResolving {
    @MainActor func commandVKeyCode() -> CGKeyCode { 9 }
}
