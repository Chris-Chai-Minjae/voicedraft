import Carbon
import Foundation
import SwiftUI
import VoiceDraftCore
import XCTest
import os
@testable import VoiceDraft

private final class ControllableClock: @unchecked Sendable {
    private let lock: OSAllocatedUnfairLock<UInt64>

    init(initialHostNs: UInt64 = 1_000_000_000_000) {
        self.lock = OSAllocatedUnfairLock(initialState: initialHostNs)
    }

    func now() -> UInt64 {
        lock.withLock { $0 }
    }

    func advance(nanoseconds: UInt64) {
        lock.withLock { $0 &+= nanoseconds }
    }

    func advance(seconds: Double) {
        advance(nanoseconds: UInt64((seconds * 1_000_000_000.0).rounded()))
    }

    func sleep(nanoseconds: UInt64) async {
        advance(nanoseconds: nanoseconds)
        await Task.yield()
    }
}

private final class ControllableEditObservationBackend: AXEditObservationBackend, @unchecked Sendable {
    struct Step {
        let delaySeconds: Double
        let snapshot: AXEditObservationSnapshot?
        let onObserve: (@Sendable () async -> Void)?
    }

    private let clock: ControllableClock
    private let lock = OSAllocatedUnfairLock<[Step]>(initialState: [])
    private let countLock = OSAllocatedUnfairLock<Int>(initialState: 0)

    init(clock: ControllableClock) {
        self.clock = clock
    }

    func enqueue(_ snapshot: AXEditObservationSnapshot?, delaySeconds: Double = 0, onObserve: (@Sendable () async -> Void)? = nil) {
        lock.withLock { $0.append(Step(delaySeconds: delaySeconds, snapshot: snapshot, onObserve: onObserve)) }
    }

    var observeCount: Int {
        countLock.withLock { $0 }
    }

    func observeEditSnapshot(for target: AXTargetSnapshot) async -> AXEditObservationSnapshot? {
        countLock.withLock { $0 += 1 }
        let step = lock.withLock { steps -> Step? in
            guard !steps.isEmpty else { return nil }
            if steps.count == 1 { return steps[0] }
            return steps.removeFirst()
        }
        guard let step else { return nil }
        if step.delaySeconds > 0 {
            clock.advance(seconds: step.delaySeconds)
        }
        if let onObserve = step.onObserve {
            await onObserve()
        }
        return step.snapshot
    }
}

private final class SequenceEditObservationBackend: AXEditObservationBackend, @unchecked Sendable {
    private let lock = NSLock()
    private var responses: [AXEditObservationSnapshot?] = []

    func enqueue(_ snapshot: AXEditObservationSnapshot?) {
        lock.withLock { responses.append(snapshot) }
    }

    func observeEditSnapshot(for target: AXTargetSnapshot) async -> AXEditObservationSnapshot? {
        lock.withLock {
            guard !responses.isEmpty else { return nil }
            if responses.count == 1 { return responses[0] }
            return responses.removeFirst()
        }
    }
}

private final class EditMonitorCredStore: CredentialStore, @unchecked Sendable {
    func load() async throws -> BYOKCredentials { BYOKCredentials() }
    func save(_ credentials: BYOKCredentials) async throws {}
    func deleteAll() async throws {}
    func clearMemoryCache() async {}
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { false }
}

private struct EditMonitorNoopSTT: STTProvider {
    let id: STTProviderID = .appleOnDevice
    let capabilities = STTProviderCapabilities(
        supportsStreaming: false, supportsBatch: true, supportsInterim: false,
        supportsExplicitFinalize: false, emitsSessionFinalized: false,
        fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko-KR"
    )
    func startStream(config: STTConfig) async throws -> any STTStreamingSession { throw STTProviderError.localOnlyBlocked }
    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        TranscriptionResult(text: "", segments: [], language: "ko", duration: 0.1)
    }
}

private struct EditMonitorNoopPolish: DictationPostProcessor {
    func polish(rawTranscript: String, mode: DictationMode, language: String, vocabulary: [String], style: String, deadlineSeconds: Double) async -> PolishOutcome {
        PolishOutcome(text: rawTranscript, rawTranscript: rawTranscript)
    }
}

private actor EditMonitorFakeAX: AXInsertionBackend {
    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func readSelectedText(for target: AXTargetSnapshot) async -> String? { nil }
    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult { .rejected(.focusChanged) }
    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult { .unsupportedForTarget }
    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult { .unsupported }
}

private struct EditMonitorKeyPoster: KeyEventPoster {
    func postCommandV(keyCode: CGKeyCode, toPid pid: pid_t) -> Bool { true }
    func postUnicodeString(_ text: String, toPid pid: pid_t) -> Bool { true }
}

private struct EditMonitorKeyCodeResolver: PasteKeyCodeResolving {
    func commandVKeyCode() -> CGKeyCode { 9 }
}

private struct EditMonitorPermissions: InsertionPermissionChecking {
    func isAccessibilityTrusted() -> Bool { true }
    func hasPostEventAccess() -> Bool { true }
    func isSecureInputEnabled() -> Bool { false }
}

private final class EditMonitorCarbon: CarbonHotKeyBackend {
    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? { nil }
    func removeHandler(_ handler: EventHandlerRef) {}
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? { nil }
    func unregisterHotKey(_ ref: EventHotKeyRef) {}
}

private final class EditMonitorTapFactory: EventTapFactory, @unchecked Sendable {
    func createTap(mode: EventTapSubscriptionMode, handler: @escaping @Sendable (HotkeyEventInput) -> Bool) -> (any EventTapHandle)? { nil }
}

@MainActor
final class EditMonitorTests: XCTestCase {
    private let prefKey = "editMonitorCandidateLearningEnabled"

    override func setUp() {
        super.setUp()
        UserDefaults.standard.removeObject(forKey: prefKey)
    }

    override func tearDown() {
        UserDefaults.standard.removeObject(forKey: prefKey)
        super.tearDown()
    }

    func testAllEightSafetyGuardsMustPassAndFailuresRejectEachBoundaryIndividually() {
        let allowedApps: Set<String> = ["com.apple.notes"]
        let beforePrefix = "오늘 오전 미팅에서 " // UTF-16 length = 12
        let inserted = "지방법언에 방문했습니다."
        let afterSuffix = " 감사합니다."
        let range = AXTextRange(location: (beforePrefix as NSString).length, length: (inserted as NSString).length)

        let baseline = AXEditObservationSnapshot(
            pid: 100,
            bundleIdentifier: "com.apple.Notes",
            windowTitle: "메모",
            windowDocument: "note-1",
            fullText: beforePrefix + inserted + afterSuffix,
            selectionRange: AXTextRange(location: range.location + range.length, length: 0),
            selectionCount: 1
        )

        // Passing edit: "지방법언에 방문했습니다." -> "지방법원에 방문했습니다."
        let validCurrent = AXEditObservationSnapshot(
            pid: 100,
            bundleIdentifier: "com.apple.Notes",
            windowTitle: "메모",
            windowDocument: "note-1",
            fullText: beforePrefix + "지방법원에 방문했습니다." + afterSuffix,
            selectionRange: AXTextRange(location: range.location + 4, length: 0),
            selectionCount: 1
        )
        let validEval = EditMonitor.evaluateEdit(
            baseline: baseline,
            current: validCurrent,
            insertedRange: range,
            insertedText: inserted,
            rawTranscript: "지방법언에 방문했습니다.",
            polishedText: inserted,
            confidentialLocalOnly: false,
            allowedBundleIDs: allowedApps
        )
        XCTAssertEqual(validEval.guardMask, .allPassed)
        XCTAssertTrue(validEval.allGuardsPassed)
        XCTAssertEqual(validEval.polishedSpan, "지방법언")
        XCTAssertEqual(validEval.replacement, "지방법원")

        // Guard 1 failure: Protected app / not opt-in / confidentialLocalOnly.
        let localOnlyEval = EditMonitor.evaluateEdit(
            baseline: baseline, current: validCurrent, insertedRange: range, insertedText: inserted,
            rawTranscript: inserted, polishedText: inserted, confidentialLocalOnly: true, allowedBundleIDs: allowedApps
        )
        XCTAssertFalse(localOnlyEval.guardMask.contains(.sameContextAndAllowedApp))

        let terminalSnapshot = AXEditObservationSnapshot(
            pid: 100, bundleIdentifier: "com.apple.Terminal", windowTitle: "메모", windowDocument: "note-1",
            fullText: beforePrefix + "지방법원에 방문했습니다." + afterSuffix
        )
        let terminalEval = EditMonitor.evaluateEdit(
            baseline: baseline, current: terminalSnapshot, insertedRange: range, insertedText: inserted,
            rawTranscript: inserted, polishedText: inserted, confidentialLocalOnly: false, allowedBundleIDs: ["com.apple.terminal"]
        )
        XCTAssertFalse(terminalEval.guardMask.contains(.sameContextAndAllowedApp))

        // Guard 2 & 4 failure: Anchor mutated immediately before inserted text.
        let mutatedAnchorCurrent = AXEditObservationSnapshot(
            pid: 100, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", windowDocument: "note-1",
            fullText: "오늘 오후 미팅에서 " + "지방법원에 방문했습니다." + afterSuffix
        )
        let anchorEval = EditMonitor.evaluateEdit(
            baseline: baseline, current: mutatedAnchorCurrent, insertedRange: range, insertedText: inserted,
            rawTranscript: inserted, polishedText: inserted, confidentialLocalOnly: false, allowedBundleIDs: allowedApps
        )
        XCTAssertFalse(anchorEval.guardMask.contains(.anchorsIntact))
        XCTAssertFalse(anchorEval.guardMask.contains(.noOutsideTyping))

        // Guard 4 failure (far prefix modified while 24-char beforeAnchor remains intact).
        let longPrefixBaselineText = "아주 먼 앞쪽의 문서 내용이 여기에 길게 있습니다 1234567890" + inserted + afterSuffix
        let longPrefixLen = ("아주 먼 앞쪽의 문서 내용이 여기에 길게 있습니다 1234567890" as NSString).length
        let longRange = AXTextRange(location: longPrefixLen, length: (inserted as NSString).length)
        let longBaseline = AXEditObservationSnapshot(
            pid: 100, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", windowDocument: "note-1",
            fullText: longPrefixBaselineText
        )
        let farOutsideCurrent = AXEditObservationSnapshot(
            pid: 100, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", windowDocument: "note-1",
            fullText: "다른 먼 앞쪽의 문서 내용이 여기에 길게 있습니다 1234567890" + "지방법원에 방문했습니다." + afterSuffix
        )
        let outsideEval = EditMonitor.evaluateEdit(
            baseline: longBaseline, current: farOutsideCurrent, insertedRange: longRange, insertedText: inserted,
            rawTranscript: inserted, polishedText: inserted, confidentialLocalOnly: false, allowedBundleIDs: allowedApps
        )
        XCTAssertTrue(outsideEval.guardMask.contains(.anchorsIntact))
        XCTAssertFalse(outsideEval.guardMask.contains(.noOutsideTyping))

        // Guard 3 failure: Multiple disjoint edits inside same insertion.
        let multiBaseline = AXEditObservationSnapshot(
            pid: 100, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", windowDocument: "note-1",
            fullText: "첫째 오타 그리고 둘째 오타"
        )
        let multiCurrent = AXEditObservationSnapshot(
            pid: 100, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", windowDocument: "note-1",
            fullText: "첫째 수정 그리고 둘째 수정"
        )
        let multiEval = EditMonitor.evaluateEdit(
            baseline: multiBaseline, current: multiCurrent,
            insertedRange: AXTextRange(location: 0, length: ("첫째 오타 그리고 둘째 오타" as NSString).length),
            insertedText: "첫째 오타 그리고 둘째 오타",
            rawTranscript: "첫째 오타 그리고 둘째 오타", polishedText: "첫째 오타 그리고 둘째 오타",
            confidentialLocalOnly: false, allowedBundleIDs: allowedApps
        )
        XCTAssertFalse(multiEval.guardMask.contains(.singleContiguousReplacement))

        // Guard 5 failure: Active IME composition.
        let imeCurrent = AXEditObservationSnapshot(
            pid: 100, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", windowDocument: "note-1",
            isIMEComposing: true,
            fullText: beforePrefix + "지방법원에 방문했습니다." + afterSuffix
        )
        let imeEval = EditMonitor.evaluateEdit(
            baseline: baseline, current: imeCurrent, insertedRange: range, insertedText: inserted,
            rawTranscript: inserted, polishedText: inserted, confidentialLocalOnly: false, allowedBundleIDs: allowedApps
        )
        XCTAssertFalse(imeEval.guardMask.contains(.imeCompositionFinished))

        // Guard 6 failure: Multi-cursor or full wipe.
        let multiCursorCurrent = AXEditObservationSnapshot(
            pid: 100, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", windowDocument: "note-1",
            fullText: beforePrefix + "지방법원에 방문했습니다." + afterSuffix,
            selectionCount: 2
        )
        let cursorEval = EditMonitor.evaluateEdit(
            baseline: baseline, current: multiCursorCurrent, insertedRange: range, insertedText: inserted,
            rawTranscript: inserted, polishedText: inserted, confidentialLocalOnly: false, allowedBundleIDs: allowedApps
        )
        XCTAssertFalse(cursorEval.guardMask.contains(.notFullDeleteMoveOrMultiCursor))

        // Guard 7 failure: Phrase exceeds 3 words / 30 chars.
        let longPhraseCurrent = AXEditObservationSnapshot(
            pid: 100, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", windowDocument: "note-1",
            fullText: beforePrefix + "매우 긴 네 개 이상의 단어 대체 문구 방문했습니다." + afterSuffix
        )
        let longEval = EditMonitor.evaluateEdit(
            baseline: baseline, current: longPhraseCurrent, insertedRange: range, insertedText: inserted,
            rawTranscript: inserted, polishedText: inserted, confidentialLocalOnly: false, allowedBundleIDs: allowedApps
        )
        XCTAssertFalse(longEval.guardMask.contains(.cleanPhraseBoundaryAndAlignment))

        // Guard 8 failure: URLs, emails, paths, code identifiers, currency/numbers, secrets, RRN, case numbers, statutes.
        let excludedReplacements = [
            "https://example.com",
            "user@example.com",
            "/tmp/voicedraft-test/file",
            "getUserName",
            "snake_case",
            "password",
            ["sk", "demo", "value"].joined(separator: "_"),
            "900101-1234567",
            "2026고단1234",
            "제307조",
            "300만원"
        ]
        for token in excludedReplacements {
            let sensitiveCurrent = AXEditObservationSnapshot(
                pid: 100, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", windowDocument: "note-1",
                fullText: beforePrefix + "\(token)에 방문했습니다." + afterSuffix
            )
            let sensitiveEval = EditMonitor.evaluateEdit(
                baseline: baseline, current: sensitiveCurrent, insertedRange: range, insertedText: inserted,
                rawTranscript: inserted, polishedText: inserted, confidentialLocalOnly: false, allowedBundleIDs: allowedApps
            )
            XCTAssertFalse(sensitiveEval.guardMask.contains(.noSensitiveOrExcludedToken), "Expected Guard 8 to reject \(token)")
        }
    }

    func testRawAndPolishedSpanAlignmentPreservesBothTokens() {
        let aligned = EditMonitor.alignRawSpan(
            polishedSpan: "보이스 드래프트",
            insertedText: "오늘은 보이스 드래프트를 사용했습니다.",
            rawTranscript: "오늘은 보이스드래프트를 사용했습니다"
        )
        // Particle stripped prior to alignment -> check clean aligned stem.
        XCTAssertTrue(["보이스드래프트", "보이스드래프트를"].contains(aligned))

        let baseline = AXEditObservationSnapshot(
            pid: 200, bundleIdentifier: "com.apple.Notes", windowTitle: "문서",
            fullText: "오늘 보이스 드래프트 테스트"
        )
        let current = AXEditObservationSnapshot(
            pid: 200, bundleIdentifier: "com.apple.Notes", windowTitle: "문서",
            fullText: "오늘 VoiceDraft 테스트"
        )
        let inserted = "오늘 보이스 드래프트 테스트"
        let eval = EditMonitor.evaluateEdit(
            baseline: baseline,
            current: current,
            insertedRange: AXTextRange(location: 0, length: (inserted as NSString).length),
            insertedText: inserted,
            rawTranscript: "오늘 보이스드래프트 테스트",
            polishedText: inserted,
            confidentialLocalOnly: false,
            allowedBundleIDs: ["com.apple.notes"]
        )
        XCTAssertTrue(eval.allGuardsPassed)
        XCTAssertEqual(eval.rawSpan, "보이스드래프트")
        XCTAssertEqual(eval.polishedSpan, "보이스 드래프트")
        XCTAssertEqual(eval.replacement, "VoiceDraft")
    }

    func testWindowCutoffIgnoresEditsAfterDeadlineAndLifecycleExcludesSyncAndBackup() async throws {
        XCTAssertEqual(EditMonitor.observationWindowSeconds, 5.0, accuracy: 0.001)

        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-EditMon-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = WorkspaceStore(directory: dir)
        let backend = SequenceEditObservationBackend()
        var captured: [(UUID, String, EditMonitorEvaluation)] = []

        let target = AXTargetSnapshot(
            pid: 301,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            windowTitle: "메모",
            selectionRange: AXTextRange(location: 0, length: 0)
        )
        let record = VerifiedInsertionRecord(
            operationID: UUID(),
            target: target,
            insertedRange: AXTextRange(location: 0, length: ("오늘 지방법언에 방문했습니다." as NSString).length),
            insertedText: "오늘 지방법언에 방문했습니다.",
            tier: .axDirect
        )

        // First verify an in-window edit DOES capture a passing 0xFF candidate.
        let inWindowMonitor = EditMonitor(backend: backend, windowSeconds: 0.08, pollIntervalMs: 20) { opID, app, eval in
            captured.append((opID, app, eval))
        }
        backend.enqueue(AXEditObservationSnapshot(pid: 301, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", fullText: "오늘 지방법언에 방문했습니다."))
        backend.enqueue(AXEditObservationSnapshot(pid: 301, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", fullText: "오늘 지방법원에 방문했습니다."))
        inWindowMonitor.beginMonitoring(
            record: record,
            rawTranscript: "오늘 지방법언에 방문했습니다.",
            polishedText: "오늘 지방법언에 방문했습니다.",
            confidentialLocalOnly: false,
            allowedBundleIDs: ["com.apple.notes"]
        )
        try await Task.sleep(for: .milliseconds(120))
        XCTAssertEqual(captured.count, 1)
        XCTAssertEqual(captured.first?.2.guardMask, .allPassed)
        XCTAssertEqual(captured.first?.2.replacement, "지방법원")

        captured.removeAll()
        // Monitor with short test window; enqueue unchanged snapshots during the window, then late edit afterwards.
        backend.enqueue(AXEditObservationSnapshot(pid: 301, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", fullText: "오늘 지방법언에 방문했습니다."))
        let shortMonitor = EditMonitor(backend: backend, windowSeconds: 0.08, pollIntervalMs: 25) { opID, app, eval in
            captured.append((opID, app, eval))
        }
        shortMonitor.beginMonitoring(
            record: record,
            rawTranscript: "오늘 지방법언에 방문했습니다.",
            polishedText: "오늘 지방법언에 방문했습니다.",
            confidentialLocalOnly: false,
            allowedBundleIDs: ["com.apple.notes"]
        )
        try await Task.sleep(for: .milliseconds(140))
        // Edit pushed after cutoff never enters.
        backend.enqueue(AXEditObservationSnapshot(pid: 301, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", fullText: "오늘 지방법원에 방문했습니다."))
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertTrue(captured.isEmpty, "Edits occurring after the cutoff window must be ignored")

        // Accumulation -> readyForReview at >= 2, never writes terms automatically.
        let now = Date()
        let c1 = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "지방법언", polishedSpan: "지방법언", replacement: "지방법원",
            guardPassedMask: EditMonitorGuardMask.allPassed.rawValue, now: now
        )
        XCTAssertEqual(c1?.status, .accumulating)
        XCTAssertEqual(c1?.occurrences, 1)
        XCTAssertTrue(store.state.terms.isEmpty)
        XCTAssertTrue(store.pendingDictionaryCandidates.isEmpty)

        let c2 = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "지방법언", polishedSpan: "지방법언", replacement: "지방법원",
            guardPassedMask: EditMonitorGuardMask.allPassed.rawValue, now: now.addingTimeInterval(10)
        )
        XCTAssertEqual(c2?.status, .readyForReview)
        XCTAssertEqual(c2?.occurrences, 2)
        XCTAssertTrue(store.state.terms.isEmpty, "Ready candidate must NEVER auto-insert into dictionary terms")
        XCTAssertEqual(store.pendingDictionaryCandidates.count, 1)

        // Backup export AND FolderSync must exclude device-local dictionaryCandidates.
        let exportedData = try store.exportData()
        let exportedState = try WorkspaceStore.decode(exportedData)
        XCTAssertTrue(exportedState.dictionaryCandidates.isEmpty)

        let syncFolder = dir.appendingPathComponent("sync")
        let deviceID = UUID()
        _ = try await FolderSync().synchronize(state: store.state, localAssets: store.assets, folder: syncFolder, deviceID: deviceID)
        let remoteFile = syncFolder.appendingPathComponent("VoiceDraft/device-\(deviceID.uuidString).json")
        let syncedState = try WorkspaceStore.decode(try Data(contentsOf: remoteFile))
        XCTAssertTrue(syncedState.dictionaryCandidates.isEmpty)

        // Click-only promotion adds DictionaryTerm(source: .auto).
        let candidateID = try XCTUnwrap(c2?.id)
        let promoted = try store.approveEditMonitorCandidate(id: candidateID)
        XCTAssertEqual(promoted?.term, "지방법언")
        XCTAssertEqual(promoted?.replacement, "지방법원")
        XCTAssertEqual(promoted?.source, .auto)
        XCTAssertEqual(store.state.terms.count, 1)
        XCTAssertTrue(store.pendingDictionaryCandidates.isEmpty)

        // Dismissed candidate stays permanently blocked from resurrection; 14-day TTL prunes stale accumulating candidates.
        let dismissTarget = try XCTUnwrap(try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "오타테스트", polishedSpan: "오타테스트", replacement: "수정완료",
            guardPassedMask: EditMonitorGuardMask.allPassed.rawValue, now: now
        ))
        try store.dismissEditMonitorCandidate(id: dismissTarget.id, now: now)
        let resurrected = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "오타테스트", polishedSpan: "오타테스트", replacement: "수정완료",
            guardPassedMask: EditMonitorGuardMask.allPassed.rawValue, now: now.addingTimeInterval(60)
        )
        XCTAssertNil(resurrected)

        _ = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "낡은후보", polishedSpan: "낡은후보", replacement: "만료단어",
            guardPassedMask: EditMonitorGuardMask.allPassed.rawValue, now: now.addingTimeInterval(-15 * 86_400)
        )
        let pruned = try store.pruneExpiredEditMonitorCandidates(ttlDays: 14, now: now)
        XCTAssertEqual(pruned, 1)
    }

    func testOptInDefaultOffAndLiveDictionaryViewClickActions() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-EditApp-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let env = AppModelEnvironment(
            isFixture: false,
            dataDirectory: dir,
            credentialStore: EditMonitorCredStore(),
            llmPostProcessorFactory: { _ in EditMonitorNoopPolish() },
            sttProviderFactory: { _, _, _, _ in EditMonitorNoopSTT() },
            axBackend: EditMonitorFakeAX(),
            keyPoster: EditMonitorKeyPoster(),
            keyCodeResolver: EditMonitorKeyCodeResolver(),
            insertionPermissions: EditMonitorPermissions(),
            permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
            eventTapFactory: EditMonitorTapFactory(),
            carbonBackend: { EditMonitorCarbon() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false
        )
        let app = AppModel(environment: env)
        defer { app.shutdown() }

        XCTAssertFalse(app.editMonitorCandidateLearningEnabled)
        XCTAssertFalse(app.axCursorContextEnabled)

        // Instantiate screen-07 DictionaryView over ready candidate queue to confirm view builds cleanly.
        _ = try app.library.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "지방법언", polishedSpan: "지방법언", replacement: "지방법원",
            guardPassedMask: 0xFF
        )
        let ready = try app.library.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "지방법언", polishedSpan: "지방법언", replacement: "지방법원",
            guardPassedMask: 0xFF
        )
        XCTAssertEqual(ready?.status, .readyForReview)

        let host = NSHostingView(rootView: DictionaryView(store: app.library))
        host.layoutSubtreeIfNeeded()
        XCTAssertTrue(app.library.state.terms.isEmpty)
    }

    func testControllableClockEnforces5sFromInsertionTimestampAtObservationAndCollectionBoundaries() async throws {
        let insertedText = "오늘 지방법언에 방문했습니다."
        let editedText = "오늘 지방법원에 방문했습니다."
        let target = AXTargetSnapshot(
            pid: 401,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            windowTitle: "메모",
            selectionRange: AXTextRange(location: 0, length: 0)
        )
        let baseline = AXEditObservationSnapshot(
            pid: 401, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", fullText: insertedText
        )
        let edited = AXEditObservationSnapshot(
            pid: 401, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", fullText: editedText
        )

        // 1. Observation boundary: clock is already past committedAtHostNs + 5.0s before monitoring begins -> 0 AX reads.
        do {
            let clock = ControllableClock(initialHostNs: 1_000_000_000_000)
            let committedAt = clock.now()
            clock.advance(seconds: 5.05)
            let backend = ControllableEditObservationBackend(clock: clock)
            backend.enqueue(baseline)
            backend.enqueue(edited)
            var captured: [(UUID, String, EditMonitorEvaluation)] = []
            let monitor = EditMonitor(
                backend: backend,
                windowSeconds: 5.0,
                pollIntervalMs: 400,
                nowHostNs: { clock.now() },
                sleepNanoseconds: { ns in await clock.sleep(nanoseconds: ns) }
            ) { opID, appID, eval in
                captured.append((opID, appID, eval))
            }
            let record = VerifiedInsertionRecord(
                operationID: UUID(), target: target,
                insertedRange: AXTextRange(location: 0, length: (insertedText as NSString).length),
                insertedText: insertedText, tier: .axDirect,
                committedAtHostNs: committedAt
            )
            monitor.beginMonitoring(
                record: record, rawTranscript: insertedText, polishedText: insertedText,
                confidentialLocalOnly: false, allowedBundleIDs: ["com.apple.notes"]
            )
            for _ in 0..<10 { await Task.yield() }
            XCTAssertEqual(backend.observeCount, 0, "Observation must not query AX once 5s from insertion has elapsed")
            XCTAssertTrue(captured.isEmpty)
        }

        // 2. Observation boundary: baseline AX call itself stalls > 5.0s (5.2s) -> stops immediately, 0 collection polls.
        do {
            let clock = ControllableClock(initialHostNs: 2_000_000_000_000)
            let committedAt = clock.now()
            let backend = ControllableEditObservationBackend(clock: clock)
            backend.enqueue(baseline, delaySeconds: 5.2)
            backend.enqueue(edited)
            var captured: [(UUID, String, EditMonitorEvaluation)] = []
            let monitor = EditMonitor(
                backend: backend,
                windowSeconds: 5.0,
                pollIntervalMs: 400,
                nowHostNs: { clock.now() },
                sleepNanoseconds: { ns in await clock.sleep(nanoseconds: ns) }
            ) { opID, appID, eval in
                captured.append((opID, appID, eval))
            }
            let record = VerifiedInsertionRecord(
                operationID: UUID(), target: target,
                insertedRange: AXTextRange(location: 0, length: (insertedText as NSString).length),
                insertedText: insertedText, tier: .axDirect,
                committedAtHostNs: committedAt
            )
            monitor.beginMonitoring(
                record: record, rawTranscript: insertedText, polishedText: insertedText,
                confidentialLocalOnly: false, allowedBundleIDs: ["com.apple.notes"]
            )
            for _ in 0..<20 { await Task.yield() }
            XCTAssertEqual(backend.observeCount, 1, "Baseline delayed beyond 5s from insertion must terminate before polling")
            XCTAssertTrue(captured.isEmpty)
        }

        // 3. Collection boundary: baseline arrives at +4.5s, poll at +4.9s receives valid edit only at +5.1s -> discarded!
        do {
            let clock = ControllableClock(initialHostNs: 3_000_000_000_000)
            let committedAt = clock.now()
            let backend = ControllableEditObservationBackend(clock: clock)
            backend.enqueue(baseline, delaySeconds: 4.5)
            // Poll fires after 400ms (at +4.9s), AX reply takes 0.25s -> arrives at +5.15s (> 5.0s deadline).
            backend.enqueue(edited, delaySeconds: 0.25)
            var captured: [(UUID, String, EditMonitorEvaluation)] = []
            let monitor = EditMonitor(
                backend: backend,
                windowSeconds: 5.0,
                pollIntervalMs: 400,
                nowHostNs: { clock.now() },
                sleepNanoseconds: { ns in await clock.sleep(nanoseconds: ns) }
            ) { opID, appID, eval in
                captured.append((opID, appID, eval))
            }
            let record = VerifiedInsertionRecord(
                operationID: UUID(), target: target,
                insertedRange: AXTextRange(location: 0, length: (insertedText as NSString).length),
                insertedText: insertedText, tier: .axDirect,
                committedAtHostNs: committedAt
            )
            monitor.beginMonitoring(
                record: record, rawTranscript: insertedText, polishedText: insertedText,
                confidentialLocalOnly: false, allowedBundleIDs: ["com.apple.notes"]
            )
            for _ in 0..<30 { await Task.yield() }
            XCTAssertTrue(captured.isEmpty, "AX response arriving after committedAtHostNs + 5s must be discarded")
        }

        // 4. Positive control: baseline at +0.5s, valid edit arriving at +4.8s (< 5.0s) succeeds with all 8 guards.
        do {
            let clock = ControllableClock(initialHostNs: 4_000_000_000_000)
            let committedAt = clock.now()
            let backend = ControllableEditObservationBackend(clock: clock)
            backend.enqueue(baseline, delaySeconds: 0.5)
            backend.enqueue(edited, delaySeconds: 3.9) // 0.5 + 0.4 + 3.9 = 4.8s < 5.0s
            var captured: [(UUID, String, EditMonitorEvaluation)] = []
            let monitor = EditMonitor(
                backend: backend,
                windowSeconds: 5.0,
                pollIntervalMs: 400,
                nowHostNs: { clock.now() },
                sleepNanoseconds: { ns in await clock.sleep(nanoseconds: ns) }
            ) { opID, appID, eval in
                captured.append((opID, appID, eval))
            }
            let record = VerifiedInsertionRecord(
                operationID: UUID(), target: target,
                insertedRange: AXTextRange(location: 0, length: (insertedText as NSString).length),
                insertedText: insertedText, tier: .axDirect,
                committedAtHostNs: committedAt
            )
            monitor.beginMonitoring(
                record: record, rawTranscript: insertedText, polishedText: insertedText,
                confidentialLocalOnly: false, allowedBundleIDs: ["com.apple.notes"]
            )
            for _ in 0..<30 { await Task.yield() }
            XCTAssertEqual(captured.count, 1)
            XCTAssertEqual(captured.first?.2.guardMask, .allPassed)
            XCTAssertEqual(captured.first?.2.replacement, "지방법원")
        }
    }

    func testConsentRevocationDuringObservationCollectionAndStorageBlocksCandidateCreation() async throws {
        let insertedText = "오늘 지방법언에 방문했습니다."
        let editedText = "오늘 지방법원에 방문했습니다."
        let target = AXTargetSnapshot(
            pid: 501,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            windowTitle: "메모",
            selectionRange: AXTextRange(location: 0, length: 0)
        )
        let baseline = AXEditObservationSnapshot(
            pid: 501, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", fullText: insertedText
        )
        let edited = AXEditObservationSnapshot(
            pid: 501, bundleIdentifier: "com.apple.Notes", windowTitle: "메모", fullText: editedText
        )

        enum RevocationKind: CaseIterable {
            case removeAllowedBundleID
            case enableConfidentialLocalOnly
            case disableEditMonitorLearning
        }

        for revocation in RevocationKind.allCases {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-EditRevoke-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let clock = ControllableClock(initialHostNs: 5_000_000_000_000)
            let backend = ControllableEditObservationBackend(clock: clock)
            let env = AppModelEnvironment(
                isFixture: false,
                dataDirectory: dir,
                credentialStore: EditMonitorCredStore(),
                llmPostProcessorFactory: { _ in EditMonitorNoopPolish() },
                sttProviderFactory: { _, _, _, _ in EditMonitorNoopSTT() },
                axBackend: EditMonitorFakeAX(),
                axEditObservationBackend: backend,
                keyPoster: EditMonitorKeyPoster(),
                keyCodeResolver: EditMonitorKeyCodeResolver(),
                insertionPermissions: EditMonitorPermissions(),
                permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
                eventTapFactory: EditMonitorTapFactory(),
                carbonBackend: { EditMonitorCarbon() },
                useSyntheticAudio: true,
                observeSystemDevicesAndActivation: false,
                editMonitorWindowSeconds: 5.0,
                editMonitorPollIntervalMs: 400,
                editMonitorNowHostNs: { clock.now() },
                editMonitorSleepNanoseconds: { ns in await clock.sleep(nanoseconds: ns) }
            )
            let app = AppModel(environment: env)
            defer { app.shutdown() }
            app.editMonitorCandidateLearningEnabled = true
            app.axCursorContextAllowedBundleIDs = ["com.apple.notes"]
            app.confidentialLocalOnly = false

            backend.enqueue(baseline, delaySeconds: 0.2)
            backend.enqueue(edited, delaySeconds: 0.2) {
                await MainActor.run {
                    switch revocation {
                    case .removeAllowedBundleID:
                        app.axCursorContextAllowedBundleIDs = []
                    case .enableConfidentialLocalOnly:
                        app.confidentialLocalOnly = true
                    case .disableEditMonitorLearning:
                        app.editMonitorCandidateLearningEnabled = false
                    }
                }
            }

            let record = VerifiedInsertionRecord(
                operationID: UUID(),
                target: target,
                insertedRange: AXTextRange(location: 0, length: (insertedText as NSString).length),
                insertedText: insertedText,
                tier: .axDirect,
                committedAtHostNs: clock.now()
            )
            app.editMonitor.beginMonitoring(
                record: record,
                rawTranscript: insertedText,
                polishedText: insertedText,
                confidentialLocalOnly: false,
                allowedBundleIDs: app.axCursorContextAllowedBundleIDs
            )
            for _ in 0..<40 { await Task.yield() }
            XCTAssertTrue(
                app.library.state.dictionaryCandidates.isEmpty,
                "Consent revocation (\(revocation)) mid-monitoring must prevent storing any candidate"
            )
        }

        // Direct storage-boundary enforcement: even with a valid EditMonitorEvaluation, storage rejects revoked consent.
        do {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-EditStoreGate-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: dir) }

            let env = AppModelEnvironment(
                isFixture: false,
                dataDirectory: dir,
                credentialStore: EditMonitorCredStore(),
                llmPostProcessorFactory: { _ in EditMonitorNoopPolish() },
                sttProviderFactory: { _, _, _, _ in EditMonitorNoopSTT() },
                axBackend: EditMonitorFakeAX(),
                keyPoster: EditMonitorKeyPoster(),
                keyCodeResolver: EditMonitorKeyCodeResolver(),
                insertionPermissions: EditMonitorPermissions(),
                permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
                eventTapFactory: EditMonitorTapFactory(),
                carbonBackend: { EditMonitorCarbon() },
                useSyntheticAudio: true,
                observeSystemDevicesAndActivation: false
            )
            let app = AppModel(environment: env)
            defer { app.shutdown() }
            let eval = EditMonitorEvaluation(
                guardMask: .allPassed,
                rawSpan: "지방법언",
                polishedSpan: "지방법언",
                replacement: "지방법원"
            )

            // Unconsented bundle -> rejected at storage gate.
            app.editMonitorCandidateLearningEnabled = true
            app.axCursorContextAllowedBundleIDs = []
            XCTAssertNil(app.recordEditMonitorCandidateIfConsented(operationID: UUID(), appBundleID: "com.apple.notes", evaluation: eval))

            // Local-Only active -> rejected at storage gate.
            app.axCursorContextAllowedBundleIDs = ["com.apple.notes"]
            app.confidentialLocalOnly = true
            XCTAssertNil(app.recordEditMonitorCandidateIfConsented(operationID: UUID(), appBundleID: "com.apple.notes", evaluation: eval))

            // Learning disabled -> rejected at storage gate.
            app.confidentialLocalOnly = false
            app.editMonitorCandidateLearningEnabled = false
            XCTAssertNil(app.recordEditMonitorCandidateIfConsented(operationID: UUID(), appBundleID: "com.apple.notes", evaluation: eval))

            // Protected ancestor chain -> rejected at storage gate.
            app.editMonitorCandidateLearningEnabled = true
            XCTAssertNil(app.recordEditMonitorCandidateIfConsented(
                operationID: UUID(),
                appBundleID: "com.apple.notes",
                evaluation: eval,
                ancestorChain: [AXNodeMetadata(role: "AXGroup", subrole: "AXTerminal", title: "zsh", domClassList: ["xterm"])]
            ))
            XCTAssertTrue(app.library.state.dictionaryCandidates.isEmpty)
        }
    }

    func testLocalBackupsNeverCopyCandidatesAndLongRunning14DayTTLExpiresUnapprovedQueueItems() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-EditM3-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = WorkspaceStore(directory: dir)
        let now = Date()

        // 1. Record an approved dictionary term, a dismissed candidate, an accumulating candidate, and a ready-for-review candidate.
        let approvedCandidate = try XCTUnwrap(try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "오타승인", polishedSpan: "오타승인", replacement: "승인용어",
            guardPassedMask: 0xFF, now: now
        ))
        _ = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "오타승인", polishedSpan: "오타승인", replacement: "승인용어",
            guardPassedMask: 0xFF, now: now.addingTimeInterval(5)
        )
        let promoted = try store.approveEditMonitorCandidate(id: approvedCandidate.id, now: now.addingTimeInterval(10))
        XCTAssertNotNil(promoted)

        let dismissedCandidate = try XCTUnwrap(try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "거부용어", polishedSpan: "거부용어", replacement: "다시보지않음",
            guardPassedMask: 0xFF, now: now.addingTimeInterval(15)
        ))
        try store.dismissEditMonitorCandidate(id: dismissedCandidate.id, now: now.addingTimeInterval(20))

        _ = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "누적중후보", polishedSpan: "누적중후보", replacement: "대기단어",
            guardPassedMask: 0xFF, now: now.addingTimeInterval(25)
        )
        _ = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "노출후보", polishedSpan: "노출후보", replacement: "승인대기",
            guardPassedMask: 0xFF, now: now.addingTimeInterval(30)
        )
        _ = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "노출후보", polishedSpan: "노출후보", replacement: "승인대기",
            guardPassedMask: 0xFF, now: now.addingTimeInterval(35)
        )

        // Trigger a subsequent workspace write so library.backup.json is rotated from live state.
        try store.update { state in
            state.documents.append(LibraryDocument(kind: .dictation, title: "일반 문서", original: "원문", result: "결과"))
        }

        let backupFile = dir.appendingPathComponent("library.backup.json")
        let backupState = try WorkspaceStore.decode(try Data(contentsOf: backupFile))
        XCTAssertTrue(
            backupState.dictionaryCandidates.isEmpty,
            "Local rollback backup library.backup.json must strip dictionaryCandidates"
        )
        XCTAssertEqual(backupState.terms.count, 1, "Approved dictionary terms remain in backup")

        // purgeDeletedNow() must also write a candidate-free library.backup.json.
        try store.purgeDeletedNow()
        let purgedBackupState = try WorkspaceStore.decode(try Data(contentsOf: backupFile))
        XCTAssertTrue(
            purgedBackupState.dictionaryCandidates.isEmpty,
            "purgeDeletedNow must not write dictionaryCandidates into library.backup.json"
        )

        // restoreBackup() must write a candidate-free library-before-restore-*.json and preserve approved terms & dismissed suppression.
        try store.restoreBackup()
        let entries = try FileManager.default.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil)
        let beforeRestoreFiles = entries.filter {
            let name = $0.lastPathComponent
            return name.hasPrefix("library-before-restore-") && name.hasSuffix(".json")
        }
        XCTAssertEqual(beforeRestoreFiles.count, 1)
        for snapshotFile in beforeRestoreFiles {
            let snapshotState = try WorkspaceStore.decode(try Data(contentsOf: snapshotFile))
            XCTAssertTrue(
                snapshotState.dictionaryCandidates.isEmpty,
                "Pre-restore backup \(snapshotFile.lastPathComponent) must strip dictionaryCandidates"
            )
        }
        XCTAssertEqual(store.state.terms.count, 1, "Approved term survives restoreBackup")
        XCTAssertTrue(store.pendingDictionaryCandidates.isEmpty, "Unapproved queue candidates are not resurrected from backup")
        let reProposedDismissed = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "거부용어", polishedSpan: "거부용어", replacement: "다시보지않음",
            guardPassedMask: 0xFF, now: now.addingTimeInterval(60)
        )
        XCTAssertNil(reProposedDismissed, "Dismissed candidate suppression must remain intact after restoreBackup")

        // 2. Long-running process without restart or manual prune: >14-day-old candidates expire across view, approval, and re-recording.
        let staleNow = now.addingTimeInterval(-15 * 86_400)
        _ = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "만료대기", polishedSpan: "만료대기", replacement: "오래된제안",
            guardPassedMask: 0xFF, now: staleNow
        )
        let staleReady = try XCTUnwrap(try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "만료대기", polishedSpan: "만료대기", replacement: "오래된제안",
            guardPassedMask: 0xFF, now: staleNow.addingTimeInterval(10)
        ))
        XCTAssertTrue(
            store.pendingDictionaryCandidates.isEmpty,
            "Pending candidate queue must filter out candidates older than 14 days during a long-running session"
        )
        let approvedExpired = try store.approveEditMonitorCandidate(id: staleReady.id, now: now)
        XCTAssertNil(approvedExpired, "Approving a >14-day-old candidate must fail closed and return nil")
        XCTAssertEqual(store.state.terms.count, 1, "Expired candidate approval must not add a dictionary term")

        // An expired accumulating candidate (seen 15 days ago) restarts at occurrences == 1 instead of jumping to readyForReview.
        _ = try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "만료누적", polishedSpan: "만료누적", replacement: "신규수정",
            guardPassedMask: 0xFF, now: staleNow
        )
        let freshAfterExpiry = try XCTUnwrap(try store.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "만료누적", polishedSpan: "만료누적", replacement: "신규수정",
            guardPassedMask: 0xFF, now: now
        ))
        XCTAssertEqual(freshAfterExpiry.occurrences, 1)
        XCTAssertEqual(freshAfterExpiry.status, .accumulating)

        // 3. Long-running WorkspaceStore driven exclusively by nowProvider clock (zero manual prune or explicit now args).
        let longDir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-LongTTL-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: longDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: longDir) }

        let clockLock = OSAllocatedUnfairLock<Date>(initialState: now)
        let longStore = WorkspaceStore(directory: longDir, nowProvider: { clockLock.withLock { $0 } })
        let cA = try XCTUnwrap(try longStore.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "장기만료", polishedSpan: "장기만료", replacement: "대체어",
            guardPassedMask: 0xFF
        ))
        _ = try longStore.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "장기만료", polishedSpan: "장기만료", replacement: "대체어",
            guardPassedMask: 0xFF
        )
        let dismissedLong = try XCTUnwrap(try longStore.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "영구차단", polishedSpan: "영구차단", replacement: "금지어",
            guardPassedMask: 0xFF
        ))
        try longStore.dismissEditMonitorCandidate(id: dismissedLong.id)
        XCTAssertEqual(longStore.pendingDictionaryCandidates.count, 1)

        // Advance clock by 14 days + 60 seconds without restarting store or calling pruneExpiredEditMonitorCandidates.
        clockLock.withLock { $0 = $0.addingTimeInterval(14 * 86_400 + 60) }
        XCTAssertTrue(longStore.pendingDictionaryCandidates.isEmpty)
        XCTAssertNil(try longStore.approveEditMonitorCandidate(id: cA.id))
        XCTAssertTrue(longStore.state.terms.isEmpty)

        // Dismissed suppression survives beyond 14 days too.
        XCTAssertNil(try longStore.recordEditMonitorCandidate(
            operationID: UUID(), appBundleID: "com.apple.notes",
            rawSpan: "영구차단", polishedSpan: "영구차단", replacement: "금지어",
            guardPassedMask: 0xFF
        ))
    }
}
