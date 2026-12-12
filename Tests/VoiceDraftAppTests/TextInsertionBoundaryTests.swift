import AppKit
import Carbon
import Foundation
import VoiceDraftCore
import XCTest
@testable import VoiceDraft

private actor FakeAXBackend: AXInsertionBackend {
    var revalidationResult: AXRevalidationResult
    var directWriteResult: AXDirectWriteResult
    var undoResult: UndoInsertionResult = .undone
    var selectedTextResult: String? = "선택 텍스트"
    private(set) var revalidateCount = 0
    private(set) var directWriteCount = 0
    private(set) var lastUndoRecord: VerifiedInsertionRecord?

    init(
        revalidationResult: AXRevalidationResult,
        directWriteResult: AXDirectWriteResult = .verified(insertedRange: AXTextRange(location: 0, length: 4))
    ) {
        self.revalidationResult = revalidationResult
        self.directWriteResult = directWriteResult
    }

    func setRevalidation(_ result: AXRevalidationResult) { revalidationResult = result }
    func setDirectWrite(_ result: AXDirectWriteResult) { directWriteResult = result }
    func setUndoResult(_ result: UndoInsertionResult) { undoResult = result }

    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func readSelectedText(for target: AXTargetSnapshot) async -> String? { selectedTextResult }

    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult {
        revalidateCount += 1
        return revalidationResult
    }

    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult {
        directWriteCount += 1
        return directWriteResult
    }

    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult {
        lastUndoRecord = record
        return undoResult
    }
}

@MainActor
private final class FakePasteSession: PasteboardSession {
    var restoreCallCount = 0
    var result: InputPasteboardTransaction.RestoreResult = .restored
    func restore() -> InputPasteboardTransaction.RestoreResult {
        restoreCallCount += 1
        return result
    }
}

private final class FakePasteSessionFactory: PasteboardSessionFactory, @unchecked Sendable {
    @MainActor var createdTexts: [String] = []
    @MainActor var sessions: [FakePasteSession] = []
    @MainActor var errorToThrow: Error?

    @MainActor
    func beginTemporaryPaste(text: String) throws -> any PasteboardSession {
        if let errorToThrow { throw errorToThrow }
        createdTexts.append(text)
        let session = FakePasteSession()
        sessions.append(session)
        return session
    }
}

private final class FakeKeyPoster: KeyEventPoster, @unchecked Sendable {
    @MainActor var commandVCalls: [(CGKeyCode, pid_t)] = []
    @MainActor var unicodeCalls: [(String, pid_t)] = []
    @MainActor var succeed = true

    @MainActor
    func postCommandV(keyCode: CGKeyCode, toPid pid: pid_t) -> Bool {
        commandVCalls.append((keyCode, pid))
        return succeed
    }

    @MainActor
    func postUnicodeString(_ text: String, toPid pid: pid_t) -> Bool {
        unicodeCalls.append((text, pid))
        return succeed
    }
}

private struct FakeKeyCodeResolver: PasteKeyCodeResolving {
    let fixedKeyCode: CGKeyCode
    @MainActor func commandVKeyCode() -> CGKeyCode { fixedKeyCode }
}

private struct FakeInsertionPermissions: InsertionPermissionChecking {
    var axTrusted = true
    var postEvent = true
    var secureInput = false
    @MainActor func isAccessibilityTrusted() -> Bool { axTrusted }
    @MainActor func hasPostEventAccess() -> Bool { postEvent }
    @MainActor func isSecureInputEnabled() -> Bool { secureInput }
}

@MainActor
final class TextInsertionBoundaryTests: XCTestCase {
    private func makeTarget(
        pid: pid_t = 4242,
        bundleID: String? = "com.apple.TextEdit",
        appName: String = "TextEdit",
        selectionRange: AXTextRange? = AXTextRange(location: 0, length: 0),
        protectedReason: ProtectedAppBlockReason? = nil,
        isEditable: Bool = true,
        isSecure: Bool = false
    ) -> AXTargetSnapshot {
        AXTargetSnapshot(
            pid: pid,
            bundleIdentifier: bundleID,
            appName: appName,
            windowTitle: "Doc.txt",
            isEditable: isEditable,
            isSecure: isSecure,
            selectionRange: selectionRange,
            protectedReason: protectedReason
        )
    }

    func testTier1AXDirectWriteAndTargetVerifiedUndo() async {
        let target = makeTarget()
        let ax = FakeAXBackend(
            revalidationResult: .valid(target),
            directWriteResult: .verified(insertedRange: AXTextRange(location: 0, length: 5))
        )
        let pasteFactory = FakePasteSessionFactory()
        let poster = FakeKeyPoster()
        let coordinator = TextInsertionCoordinator(
            axBackend: ax,
            pasteboardFactory: pasteFactory,
            keyPoster: poster,
            keyCodeResolver: FakeKeyCodeResolver(fixedKeyCode: 9),
            permissions: FakeInsertionPermissions()
        )

        let opID = UUID()
        let outcome = await coordinator.insert(text: "안녕하세요", operationID: opID, target: target)
        XCTAssertEqual(outcome.tier, .axDirect)
        XCTAssertFalse(outcome.routedToResultPopup)
        XCTAssertTrue(poster.commandVCalls.isEmpty)
        XCTAssertTrue(pasteFactory.createdTexts.isEmpty)

        let wrongOpUndo = await coordinator.undoLastInsertion(operationID: UUID())
        XCTAssertEqual(wrongOpUndo, .operationNotFound)

        await ax.setUndoResult(.contentModified)
        let modifiedUndo = await coordinator.undoLastInsertion(operationID: opID)
        XCTAssertEqual(modifiedUndo, .contentModified)

        await ax.setUndoResult(.undone)
        let validUndo = await coordinator.undoLastInsertion(operationID: opID)
        XCTAssertEqual(validUndo, .undone)
    }

    func testTier2ElectronFallbackUsesCurrentHostOnly3MarkersAndLayoutKeyCode() async throws {
        // Electron target without AXSelectedTextRange falls through from Tier 1 to Tier 2 Cmd+V.
        let electronTarget = makeTarget(
            pid: 5151,
            bundleID: "com.tinyspeck.slackmacgap",
            appName: "Slack",
            selectionRange: nil
        )
        let ax = FakeAXBackend(revalidationResult: .valid(electronTarget))
        let pasteFactory = FakePasteSessionFactory()
        let poster = FakeKeyPoster()
        let coordinator = TextInsertionCoordinator(
            axBackend: ax,
            pasteboardFactory: pasteFactory,
            keyPoster: poster,
            keyCodeResolver: FakeKeyCodeResolver(fixedKeyCode: 9),
            permissions: FakeInsertionPermissions(),
            clipboardRestoreDelayMs: 60
        )

        let outcome = await coordinator.insert(text: "전달 내용", operationID: UUID(), target: electronTarget)
        XCTAssertEqual(outcome.tier, .safePasteElectronWeb)
        XCTAssertEqual(pasteFactory.createdTexts, ["전달 내용"])
        XCTAssertEqual(poster.commandVCalls.count, 1)
        XCTAssertEqual(poster.commandVCalls.first?.0, 9)
        XCTAssertEqual(poster.commandVCalls.first?.1, 5151)

        // Wait for delayed restore.
        try await Task.sleep(for: .milliseconds(140))
        XCTAssertEqual(pasteFactory.sessions.first?.restoreCallCount, 1)
    }

    func testProtectedAppFocusChangeAndPasteErrorRouteToTier3WithZeroTrailingReturn() async {
        let terminalTarget = makeTarget(
            bundleID: "com.apple.Terminal",
            appName: "Terminal",
            protectedReason: .terminalApp
        )
        let ax = FakeAXBackend(revalidationResult: .valid(terminalTarget))
        let pasteFactory = FakePasteSessionFactory()
        let poster = FakeKeyPoster()
        let coordinator = TextInsertionCoordinator(
            axBackend: ax,
            pasteboardFactory: pasteFactory,
            keyPoster: poster,
            keyCodeResolver: FakeKeyCodeResolver(fixedKeyCode: 9),
            permissions: FakeInsertionPermissions()
        )

        let terminalOutcome = await coordinator.insert(text: "rm -rf test", operationID: UUID(), target: terminalTarget)
        XCTAssertEqual(terminalOutcome.tier, .resultPopupManualCopy)
        XCTAssertEqual(terminalOutcome.fallbackReason, .terminalProtected)
        XCTAssertTrue(poster.commandVCalls.isEmpty)
        XCTAssertTrue(poster.unicodeCalls.isEmpty)
        XCTAssertTrue(pasteFactory.createdTexts.isEmpty)

        // Focus change mid-flight blocks Tier 2 and routes to Tier 3.
        let validTarget = makeTarget()
        let movedAX = FakeAXBackend(revalidationResult: .rejected(.focusChanged))
        let movedCoordinator = TextInsertionCoordinator(
            axBackend: movedAX,
            pasteboardFactory: pasteFactory,
            keyPoster: poster,
            keyCodeResolver: FakeKeyCodeResolver(fixedKeyCode: 9),
            permissions: FakeInsertionPermissions()
        )
        let movedOutcome = await movedCoordinator.insert(text: "변경됨", operationID: UUID(), target: validTarget)
        XCTAssertEqual(movedOutcome.tier, .resultPopupManualCopy)
        XCTAssertEqual(movedOutcome.fallbackReason, .focusChanged)
        XCTAssertTrue(poster.commandVCalls.isEmpty)

        // PasteError.snapshot escalates immediately to Tier 3 without leaving anything on pasteboard.
        let failingPasteFactory = FakePasteSessionFactory()
        failingPasteFactory.errorToThrow = InputPasteboardTransaction.PasteError.snapshot
        let electronTarget = makeTarget(bundleID: "com.microsoft.VSCode", appName: "VS Code", selectionRange: nil)
        let electronAX = FakeAXBackend(revalidationResult: .valid(electronTarget))
        let pasteErrCoordinator = TextInsertionCoordinator(
            axBackend: electronAX,
            pasteboardFactory: failingPasteFactory,
            keyPoster: poster,
            keyCodeResolver: FakeKeyCodeResolver(fixedKeyCode: 9),
            permissions: FakeInsertionPermissions()
        )
        let errOutcome = await pasteErrCoordinator.insert(text: "본문", operationID: UUID(), target: electronTarget)
        XCTAssertEqual(errOutcome.tier, .resultPopupManualCopy)
        XCTAssertTrue(poster.commandVCalls.isEmpty)
    }

    func testInputPasteboardTransactionWrites3MarkersAndPreservesSupersedingUserCopy() throws {
        let board = NSPasteboard.withUniqueName()
        defer { board.releaseGlobally() }

        board.clearContents()
        XCTAssertTrue(board.setString("기존 사용자 복사", forType: .string))

        var recordedChanges: [Int] = []
        let tx = try InputPasteboardTransaction(pasteboard: board, text: "임시 받아쓰기") { changeCount in
            recordedChanges.append(changeCount)
        }
        XCTAssertFalse(recordedChanges.isEmpty)

        let activeItem = try XCTUnwrap(board.pasteboardItems?.first)
        XCTAssertTrue(activeItem.types.contains(InputPasteboardTransaction.transientType))
        XCTAssertTrue(activeItem.types.contains(InputPasteboardTransaction.autoGeneratedType))
        XCTAssertTrue(activeItem.types.contains(InputPasteboardTransaction.concealedType))
        XCTAssertEqual(board.string(forType: .string), "임시 받아쓰기")

        XCTAssertEqual(tx.restore(), .restored)
        XCTAssertEqual(board.string(forType: .string), "기존 사용자 복사")

        // External user copy during temporary window must NEVER be overwritten on restore.
        let tx2 = try InputPasteboardTransaction(pasteboard: board, text: "두번째 임시")
        board.clearContents()
        XCTAssertTrue(board.setString("사용자가 새로 복사한 비밀", forType: .string))
        XCTAssertEqual(tx2.restore(), .superseded)
        XCTAssertEqual(board.string(forType: .string), "사용자가 새로 복사한 비밀")
    }

    func testSauceKeyCodeResolverProducesValidCommandVKeyCode() {
        let resolver = SaucePasteKeyCodeResolver()
        let code = resolver.commandVKeyCode()
        XCTAssertGreaterThanOrEqual(code, 0)
    }

    func testStopTimeKeyboardRebaselineAllowsHoldAutoRepeatAndBlocksMouseOrPostStopTyping() {
        let startCounters = InputActivityCounters(keyDown: 10, leftMouseDown: 2, rightMouseDown: 0, otherMouseDown: 0)
        let original = AXTargetSnapshot(
            pid: 4242,
            bundleIdentifier: "com.apple.TextEdit",
            appName: "TextEdit",
            windowTitle: "Doc.txt",
            windowDocument: "file:///tmp/Doc.txt",
            isEditable: true,
            isSecure: false,
            selectionRange: AXTextRange(location: 4, length: 0),
            inputCounterSnapshot: startCounters
        )

        // During hold-to-talk, OS key auto-repeat advances keyDown without pointer activity or target changes.
        let stopCounters = InputActivityCounters(keyDown: 35, leftMouseDown: 2, rightMouseDown: 0, otherMouseDown: 0)
        let rebaseline = AXWorker.evaluateStopTimeKeyboardRebaseline(
            original: original,
            currentCounters: stopCounters,
            currentSnapshot: original.withInputCounterSnapshot(stopCounters),
            sameElement: true,
            sameWindow: true
        )
        guard case .valid(let refreshed) = rebaseline else {
            return XCTFail("Expected hold auto-repeat keyboard rebaseline to succeed, got \(rebaseline)")
        }
        XCTAssertEqual(refreshed.inputCounterSnapshot, stopCounters)

        // At insertion time with unchanged counters since stop, Tier 1/2 revalidation succeeds.
        let insertValid = AXWorker.evaluateRevalidation(
            original: refreshed,
            currentCounters: stopCounters,
            currentSnapshot: refreshed,
            sameElement: true,
            sameWindow: true
        )
        XCTAssertEqual(insertValid, .valid(refreshed))

        // Post-stop typing during transcribing/polishing MUST fail closed to .focusChanged.
        let postStopTypingCounters = InputActivityCounters(keyDown: 36, leftMouseDown: 2, rightMouseDown: 0, otherMouseDown: 0)
        let postStopTypingResult = AXWorker.evaluateRevalidation(
            original: refreshed,
            currentCounters: postStopTypingCounters,
            currentSnapshot: refreshed.withInputCounterSnapshot(postStopTypingCounters),
            sameElement: true,
            sameWindow: true
        )
        XCTAssertEqual(postStopTypingResult, .rejected(.focusChanged))

        // Mid-recording mouse click MUST still fail closed at stop-time rebaseline.
        let mouseClickCounters = InputActivityCounters(keyDown: 12, leftMouseDown: 3, rightMouseDown: 0, otherMouseDown: 0)
        let mouseClickResult = AXWorker.evaluateStopTimeKeyboardRebaseline(
            original: original,
            currentCounters: mouseClickCounters,
            currentSnapshot: original.withInputCounterSnapshot(mouseClickCounters),
            sameElement: true,
            sameWindow: true
        )
        XCTAssertEqual(mouseClickResult, .rejected(.focusChanged))

        // Selection or window change during recording MUST fail closed even if only keyDown changed.
        let movedSelectionSnapshot = AXTargetSnapshot(
            pid: 4242,
            bundleIdentifier: "com.apple.TextEdit",
            appName: "TextEdit",
            windowTitle: "Doc.txt",
            windowDocument: "file:///tmp/Doc.txt",
            isEditable: true,
            isSecure: false,
            selectionRange: AXTextRange(location: 9, length: 0),
            inputCounterSnapshot: stopCounters
        )
        let movedResult = AXWorker.evaluateStopTimeKeyboardRebaseline(
            original: original,
            currentCounters: stopCounters,
            currentSnapshot: movedSelectionSnapshot,
            sameElement: true,
            sameWindow: true
        )
        XCTAssertEqual(movedResult, .rejected(.focusChanged))
    }
}
