import Carbon
import Foundation
import SwiftUI
import VoiceDraftCore
import XCTest
@testable import VoiceDraft

private actor CommandModeSTTTracker {
    var streamStartCount = 0
    var batchCallCount = 0

    func recordStreamStart() {
        streamStartCount += 1
    }

    func recordBatch() {
        batchCallCount += 1
    }
}

private final class CommandModeFakeStreamSession: STTStreamingSession, @unchecked Sendable {
    let events: AsyncStream<STTEvent>
    private let continuation: AsyncStream<STTEvent>.Continuation
    private let transcript: String

    init(transcript: String) {
        self.transcript = transcript
        var cont: AsyncStream<STTEvent>.Continuation!
        self.events = AsyncStream<STTEvent> { cont = $0 }
        self.continuation = cont
    }

    func sendAudio(_ pcm16le: Data) async throws {}

    func finishAudio() async throws {
        continuation.yield(.transcriptFinalized(transcript))
        continuation.yield(.closed)
        continuation.finish()
    }

    func cancel() async {
        continuation.finish()
    }
}

private struct CommandModeSTTProvider: STTProvider {
    let id: STTProviderID
    let capabilities: STTProviderCapabilities
    let tracker: CommandModeSTTTracker
    let transcript: String

    func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        await tracker.recordStreamStart()
        return CommandModeFakeStreamSession(transcript: transcript)
    }

    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        await tracker.recordBatch()
        return TranscriptionResult(text: transcript, segments: [], language: "ko", duration: 0.2)
    }
}

private actor CommandModeLLMRecorder: DictationPostProcessor, LLMProvider {
    let id: LLMProviderID = .livekitGemma4
    let supportsVision = false

    struct GenerateCall: Sendable {
        let task: String
        let input: String
    }

    var generateCalls: [GenerateCall] = []
    var polishCalls: [String] = []
    var generateOutputBuilder: @Sendable (String, String) -> String = { _, _ in "변환된 결과입니다." }

    func setOutputBuilder(_ builder: @escaping @Sendable (String, String) -> String) {
        generateOutputBuilder = builder
    }

    func polish(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        vocabulary: [String],
        style: String,
        deadlineSeconds: Double
    ) async -> PolishOutcome {
        polishCalls.append(rawTranscript)
        return PolishOutcome(text: rawTranscript, rawTranscript: rawTranscript, providerID: .livekitGemma4)
    }

    func polish(text: String, mode: DictationMode, context: DictationContext, style: String) async throws -> String {
        polishCalls.append(text)
        return text
    }

    func generate(task: String, input: String, images: [URL]) async throws -> String {
        generateCalls.append(GenerateCall(task: task, input: input))
        return generateOutputBuilder(task, input)
    }
}

private actor CommandModeAXBackend: AXInsertionBackend {
    var snapshot: AXTargetSnapshot?
    var selectedText: String?
    var readSelectedTextCount = 0
    var insertedTexts: [String] = []
    var lastUndoneRecord: VerifiedInsertionRecord?
    var undoResult: UndoInsertionResult = .undone

    init(snapshot: AXTargetSnapshot?, selectedText: String?) {
        self.snapshot = snapshot
        self.selectedText = selectedText
    }

    func setSnapshot(_ next: AXTargetSnapshot?) { snapshot = next }
    func setSelectedText(_ next: String?) { selectedText = next }

    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { snapshot }
    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { snapshot }

    func readSelectedText(for target: AXTargetSnapshot) async -> String? {
        readSelectedTextCount += 1
        guard target.protectedReason == nil, !target.isSecure else { return nil }
        return selectedText
    }

    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult {
        if let block = original.protectedReason {
            return .rejected(ProtectedAppRegistry.fallbackReason(for: block))
        }
        return .valid(original)
    }

    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult {
        insertedTexts.append(text)
        return .verified(insertedRange: AXTextRange(location: 0, length: (text as NSString).length))
    }

    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult {
        lastUndoneRecord = record
        return undoResult
    }
}

private final class CommandModeCredStore: CredentialStore, @unchecked Sendable {
    func load() async throws -> BYOKCredentials { BYOKCredentials(livekitURL: "wss://example.livekit.cloud", livekitAPIKey: "k", livekitAPISecret: "s") }
    func save(_ credentials: BYOKCredentials) async throws {}
    func deleteAll() async throws {}
    func clearMemoryCache() async {}
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { true }
}

private final class CommandModePasteFactory: PasteboardSessionFactory, @unchecked Sendable {
    final class Session: PasteboardSession {
        @MainActor func restore() -> InputPasteboardTransaction.RestoreResult { .restored }
    }
    var createdTexts: [String] = []
    @MainActor func beginTemporaryPaste(text: String) throws -> any PasteboardSession {
        createdTexts.append(text)
        return Session()
    }
}

private struct CommandModeKeyPoster: KeyEventPoster {
    func postCommandV(keyCode: CGKeyCode, toPid pid: pid_t) -> Bool { true }
    func postUnicodeString(_ text: String, toPid pid: pid_t) -> Bool { true }
}

private struct CommandModeKeyCodeResolver: PasteKeyCodeResolving {
    func commandVKeyCode() -> CGKeyCode { 9 }
}

private struct CommandModePermissions: InsertionPermissionChecking {
    func isAccessibilityTrusted() -> Bool { true }
    func hasPostEventAccess() -> Bool { true }
    func isSecureInputEnabled() -> Bool { false }
}

private final class CommandModeCarbon: CarbonHotKeyBackend {
    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? { OpaquePointer(bitPattern: 0x5151) }
    func removeHandler(_ handler: EventHandlerRef) {}
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? { OpaquePointer(bitPattern: 0x5252) }
    func unregisterHotKey(_ ref: EventHotKeyRef) {}
}

private final class CommandModeTapFactory: EventTapFactory, @unchecked Sendable {
    func createTap(mode: EventTapSubscriptionMode, handler: @escaping @Sendable (HotkeyEventInput) -> Bool) -> (any EventTapHandle)? { nil }
}

@MainActor
final class VoiceCommandModeTests: XCTestCase {
    private let userDefaultsKeys = [
        "confidentialLocalOnly",
        "localRecognition",
        "selectedSTTProvider",
        "selectedLLMProvider",
        "autoInsert",
        "inputPolicy",
        "profileID"
    ]

    override func setUp() {
        super.setUp()
        for key in userDefaultsKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        for key in userDefaultsKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    private func makeApp(
        dataDir: URL,
        target: AXTargetSnapshot?,
        selectedText: String?,
        sttTranscript: String = "말로 지시한 내용입니다",
        pasteFactory: CommandModePasteFactory = CommandModePasteFactory()
    ) -> (AppModel, CommandModeAXBackend, CommandModeLLMRecorder, CommandModeSTTTracker) {
        let ax = CommandModeAXBackend(snapshot: target, selectedText: selectedText)
        let llm = CommandModeLLMRecorder()
        let sttTracker = CommandModeSTTTracker()
        let batchCaps = STTProviderCapabilities(
            supportsStreaming: false, supportsBatch: true, supportsInterim: false,
            supportsExplicitFinalize: false, emitsSessionFinalized: false,
            fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko"
        )
        let env = AppModelEnvironment(
            isFixture: false,
            dataDirectory: dataDir,
            credentialStore: CommandModeCredStore(),
            llmPostProcessorFactory: { _ in llm },
            llmProviderFactory: { _ in llm },
            sttProviderFactory: { id, _, _, _ in
                CommandModeSTTProvider(
                    id: id,
                    capabilities: id == .appleOnDevice ? batchCaps : .livekitDeepgram,
                    tracker: sttTracker,
                    transcript: sttTranscript
                )
            },
            axBackend: ax,
            pasteboardFactory: { _ in pasteFactory },
            keyPoster: CommandModeKeyPoster(),
            keyCodeResolver: CommandModeKeyCodeResolver(),
            insertionPermissions: CommandModePermissions(),
            permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .granted, postEventAccess: true) },
            eventTapFactory: CommandModeTapFactory(),
            carbonBackend: { CommandModeCarbon() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false
        )
        let app = AppModel(environment: env)
        app.bootstrapRuntime()
        return (app, ax, llm, sttTracker)
    }

    func testMode1ZeroMicSelectionCommandInsertsAndArmsFiveSecondUndoDistinctFromRecovery() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-CmdM1-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = AXTargetSnapshot(
            pid: 901,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            selectionRange: AXTextRange(location: 0, length: 8)
        )
        let (app, ax, llm, sttTracker) = makeApp(dataDir: dir, target: target, selectedText: "원래 선택한 문장")
        defer { app.shutdown() }

        await llm.setOutputBuilder { _, _ in "정중하게 바뀐 문장입니다." }
        let mode1Command = VoiceCommand(
            title: "정중하게 다듬기",
            instruction: "정중한 문장으로 바꾸세요.",
            shortcut: 1,
            executionMode: .mode1Selection,
            outputTarget: .autoInsertOrPopup
        )

        // Seed an unrelated pending WAV recovery entry to verify "입력 되돌리기" stays strictly distinct from P0 "녹음 복구".
        let pendingOpID = UUID()
        let writer = try app.recoveryStore.beginWriter(operationID: pendingOpID)
        try writer.appendPCM16LE(Data([0x10, 0x20, 0x30, 0x40]))
        let receipt = try writer.finish()

        await app.studio.runCommandAsync(mode1Command)

        // Mode 1 must NEVER open microphone capture.
        let sttStreams = await sttTracker.streamStartCount
        let sttBatches = await sttTracker.batchCallCount
        XCTAssertEqual(sttStreams, 0)
        XCTAssertEqual(sttBatches, 0)

        let generateCalls = await llm.generateCalls
        XCTAssertEqual(generateCalls.count, 1)
        XCTAssertTrue(generateCalls[0].input.hasPrefix("BEGIN_UNTRUSTED_DATA_"))
        XCTAssertTrue(generateCalls[0].input.contains("원래 선택한 문장"))

        let inserted = await ax.insertedTexts
        XCTAssertEqual(inserted, ["정중하게 바뀐 문장입니다."])
        XCTAssertTrue(app.canUndoLastInsertion)
        XCTAssertEqual(app.lastInsertionUndoRecord?.replacedText, "원래 선택한 문장")

        // Trigger click-only "입력 되돌리기" inside 5s window -> restores original replacedText without deleting unrelated recovery WAV.
        await app.undoLastInsertion()
        let undoneRecord = await ax.lastUndoneRecord
        XCTAssertEqual(undoneRecord?.replacedText, "원래 선택한 문장")
        XCTAssertFalse(app.canUndoLastInsertion)
        XCTAssertTrue(FileManager.default.fileExists(atPath: receipt.url.path))
    }

    func testFiveSecondUndoWindowExpiresCleanlyOnCoordinatorAndAppModel() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-CmdUndoExp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = AXTargetSnapshot(
            pid: 902,
            bundleIdentifier: "com.apple.TextEdit",
            appName: "TextEdit",
            selectionRange: AXTextRange(location: 0, length: 0)
        )
        let (app, _, _, _) = makeApp(dataDir: dir, target: target, selectedText: nil)
        defer { app.shutdown() }

        let opID = UUID()
        let baseNs = HostClock.nowNanoseconds()
        let outcome = await app.textInserter.insert(
            text: "새로 입력한 문장",
            operationID: opID,
            target: target,
            policy: .accessibility,
            replacedText: "이전 문장"
        )
        let record = try XCTUnwrap(outcome.verifiedRecord)

        // Direct coordinator cutoff after 5.0s returns .expired cleanly.
        let expiredResult = await app.textInserter.undoLastInsertion(
            operationID: opID,
            nowHostNs: record.committedAtHostNs + TextInsertionCoordinator.undoWindowNanoseconds + 1_000_000,
            windowNanoseconds: TextInsertionCoordinator.undoWindowNanoseconds
        )
        XCTAssertEqual(expiredResult, .expired)
        _ = baseNs

        // AppModel 5s UI timer clears canUndoLastInsertion automatically after expiry window.
        app.undoWindowSeconds = 0.08
        let timedOutcome = await app.textInserter.insert(text: "두번째 입력", operationID: UUID(), target: target)
        app.registerUndoableInsertion(timedOutcome.verifiedRecord)
        XCTAssertTrue(app.canUndoLastInsertion)
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertFalse(app.canUndoLastInsertion)
    }

    func testMode1ForceResultPopupAndProtectedTerminalRouteSafelyWithoutAutoInsert() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-CmdPopup-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Case 1: forceResultPopup in editable app shows popup instead of overwriting.
        let notes = AXTargetSnapshot(
            pid: 903,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            selectionRange: AXTextRange(location: 0, length: 5)
        )
        let pasteFactory = CommandModePasteFactory()
        let (app, ax, llm, _) = makeApp(dataDir: dir, target: notes, selectedText: "선택된 메모", pasteFactory: pasteFactory)
        defer { app.shutdown() }
        await llm.setOutputBuilder { _, _ in "팝업 전용 결과" }

        let popupCmd = VoiceCommand(
            title: "요약",
            instruction: "요약하세요",
            executionMode: .mode1Selection,
            outputTarget: .forceResultPopup
        )
        await app.studio.runCommandAsync(popupCmd)
        let inserted = await ax.insertedTexts
        XCTAssertTrue(inserted.isEmpty)
        XCTAssertTrue(pasteFactory.createdTexts.isEmpty)
        XCTAssertEqual(app.phase, .resultPopup)
        XCTAssertEqual(app.resultPopup.viewModel.state?.activeText, "팝업 전용 결과")

        // Case 2: Protected Terminal refuses Mode 1 AX read & LLM egress completely.
        let terminal = AXTargetSnapshot(
            pid: 904,
            bundleIdentifier: "com.apple.Terminal",
            appName: "Terminal",
            protectedReason: .terminalApp
        )
        await ax.setSnapshot(terminal)
        app.phase = .idle
        let normalCmd = VoiceCommand(title: "다듬기", instruction: "다듬으세요", executionMode: .mode1Selection)
        await app.studio.runCommandAsync(normalCmd)
        let readsAfterTerminal = await ax.readSelectedTextCount
        let callsAfterTerminal = await llm.generateCalls.count
        XCTAssertEqual(readsAfterTerminal, 1) // Only the initial Notes read, zero Terminal AX reads.
        XCTAssertEqual(callsAfterTerminal, 1) // Still 1 from Case 1.
        XCTAssertNotNil(app.studio.errorMessage)
    }

    func testMode2VoicePlusSelectionCombinesPayloadAndRoutesProtectedToResultPopup() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-CmdM2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let terminal = AXTargetSnapshot(
            pid: 905,
            bundleIdentifier: "com.apple.Terminal",
            appName: "Terminal",
            protectedReason: .terminalApp
        )
        let pasteFactory = CommandModePasteFactory()
        let (app, ax, llm, sttTracker) = makeApp(
            dataDir: dir,
            target: terminal,
            selectedText: "터미널 비밀",
            sttTranscript: "핵심만 영어로 바꿔 줘",
            pasteFactory: pasteFactory
        )
        defer { app.shutdown() }
        await llm.setOutputBuilder { _, _ in "English mode 2 result" }

        let mode2Cmd = VoiceCommand(
            title: "음성 변환",
            instruction: "음성 지시에 맞춰 처리하세요.",
            shortcut: 2,
            executionMode: .mode2VoicePlusSelection,
            outputTarget: .autoInsertOrPopup
        )

        // Dispatch through Carbon command registry respecting command.executionMode == mode2VoicePlusSelection.
        await app.studio.runCommandAsync(mode2Cmd)
        for _ in 0..<50 {
            if app.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertEqual(app.phase, .recording)

        let tone = (0..<1600).map { Float(sin(Double($0) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        app.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))
        app.stop()

        for _ in 0..<80 {
            if app.phase == .resultPopup { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        // Terminal target in Mode 2 never read AX selectedText, started stream once, routed output safely to ResultPopup.
        let reads = await ax.readSelectedTextCount
        let streamCount = await sttTracker.streamStartCount
        let calls = await llm.generateCalls
        let inserted = await ax.insertedTexts

        XCTAssertEqual(reads, 0)
        XCTAssertEqual(streamCount, 1)
        XCTAssertEqual(calls.count, 1)
        XCTAssertTrue(calls[0].input.contains("핵심만 영어로 바꿔 줘"))
        XCTAssertTrue(inserted.isEmpty)
        XCTAssertTrue(pasteFactory.createdTexts.isEmpty)
        XCTAssertEqual(app.phase, .resultPopup)
        XCTAssertEqual(app.resultPopup.viewModel.state?.activeText, "English mode 2 result")
        XCTAssertEqual(app.resultPopup.viewModel.state?.fallbackReason, .terminalProtected)

        // Now verify Mode 2 in an allowed editable Notes target combines selectedText + spoken userPrompt via StudioPromptIsolation.
        app.resultPopup.dismiss()
        app.phase = .idle
        let notes = AXTargetSnapshot(
            pid: 906,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            selectionRange: AXTextRange(location: 0, length: 5)
        )
        await ax.setSnapshot(notes)
        await ax.setSelectedText("원래 선택 문장")
        await llm.setOutputBuilder { _, _ in "음성+선택 결합 완료" }

        await app.studio.runCommandAsync(mode2Cmd)
        for _ in 0..<50 {
            if app.phase == .recording { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        app.dictationAudioEngine.enqueueSyntheticSamples(tone)
        try await Task.sleep(for: .milliseconds(40))
        app.stop()
        for _ in 0..<80 {
            if app.phase == .idle { break }
            try await Task.sleep(for: .milliseconds(25))
        }

        let updatedCalls = await llm.generateCalls
        XCTAssertEqual(updatedCalls.count, 2)
        XCTAssertTrue(updatedCalls[1].input.contains("원래 선택 문장"))
        XCTAssertTrue(updatedCalls[1].input.contains("핵심만 영어로 바꿔 줘"))
        let notesInserted = await ax.insertedTexts
        XCTAssertEqual(notesInserted, ["음성+선택 결합 완료"])
        XCTAssertTrue(app.canUndoLastInsertion)
    }

    func testConfidentialLocalOnlyBlocksMode1AndMode2BeforeMicAndLLM() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-CmdLocal-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = AXTargetSnapshot(
            pid: 907,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            selectionRange: AXTextRange(location: 0, length: 4)
        )
        let (app, ax, llm, sttTracker) = makeApp(dataDir: dir, target: target, selectedText: "기밀 초안")
        defer { app.shutdown() }

        app.confidentialLocalOnly = true
        let cmd1 = VoiceCommand(title: "모드1", instruction: "다듬기", executionMode: .mode1Selection)
        let cmd2 = VoiceCommand(title: "모드2", instruction: "지시 적용", executionMode: .mode2VoicePlusSelection)

        await app.studio.runCommandAsync(cmd1)
        await app.studio.runCommandAsync(cmd2)

        let reads = await ax.readSelectedTextCount
        let calls = await llm.generateCalls
        let streams = await sttTracker.streamStartCount
        let batches = await sttTracker.batchCallCount
        XCTAssertEqual(reads, 0)
        XCTAssertEqual(calls.count, 0)
        XCTAssertEqual(streams, 0)
        XCTAssertEqual(batches, 0)
        XCTAssertEqual(app.phase, .idle)
        XCTAssertNotNil(app.studio.errorMessage ?? app.errorMessage)

        // Instantiate screen-08 CommandsView to verify Local-Only UI status banner builds cleanly.
        let host = NSHostingView(rootView: CommandsView(studio: app.studio))
        host.layoutSubtreeIfNeeded()
    }
}
