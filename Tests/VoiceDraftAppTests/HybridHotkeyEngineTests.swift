import Carbon
import Foundation
import VoiceDraftCore
import XCTest
@testable import VoiceDraft

private final class FakeCarbonHotKeyBackend: CarbonHotKeyBackend {
    var installedHandler = false
    var nextRefAddress = 1
    var registeredIDs: [UInt32] = []
    var unregisteredCount = 0

    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? {
        installedHandler = true
        return OpaquePointer(bitPattern: 0x1234)
    }

    func removeHandler(_ handler: EventHandlerRef) {
        installedHandler = false
    }

    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? {
        registeredIDs.append(id.id)
        defer { nextRefAddress += 1 }
        return OpaquePointer(bitPattern: nextRefAddress)
    }

    func unregisterHotKey(_ ref: EventHotKeyRef) {
        unregisteredCount += 1
    }
}

private final class FakeEventTapHandle: EventTapHandle, @unchecked Sendable {
    let mode: EventTapSubscriptionMode
    var isInvalidated = false
    var reEnableCount = 0
    var invalidateCount = 0
    let handler: @Sendable (HotkeyEventInput) -> Bool

    init(mode: EventTapSubscriptionMode, handler: @escaping @Sendable (HotkeyEventInput) -> Bool) {
        self.mode = mode
        self.handler = handler
    }

    func reEnable() {
        reEnableCount += 1
    }

    func invalidate() {
        isInvalidated = true
        invalidateCount += 1
    }
}

private final class FakeEventTapFactory: EventTapFactory, @unchecked Sendable {
    var createdHandles: [FakeEventTapHandle] = []

    func createTap(
        mode: EventTapSubscriptionMode,
        handler: @escaping @Sendable (HotkeyEventInput) -> Bool
    ) -> (any EventTapHandle)? {
        let handle = FakeEventTapHandle(mode: mode, handler: handler)
        createdHandles.append(handle)
        return handle
    }
}

@MainActor
final class HybridHotkeyEngineTests: XCTestCase {
    func testCarbonDefaultModeCreatesZeroCGEventTapsWhenIdleAndTearsDownAfterSession() {
        let carbon = FakeCarbonHotKeyBackend()
        let controller = HotkeyController(backend: carbon)
        let tapFactory = FakeEventTapFactory()
        let engine = HybridHotkeyEngine(carbonController: controller, tapFactory: tapFactory, mode: .carbonChordOnly)

        XCTAssertTrue(engine.install())
        XCTAssertEqual(controller.registeredMainCount, 13)
        XCTAssertTrue(tapFactory.createdHandles.isEmpty, "Idle carbonChordOnly mode must create zero CGEventTaps")

        // Idle ESC is NEVER consumed.
        let idleESC = engine.processInput(.keyDown(keyCode: kVK_Escape, isEscape: true, isFunctionOrMedia: false, nowNs: 100))
        XCTAssertFalse(idleESC)

        // Key-down starts recording immediately and creates session-only ESC tap.
        var started = 0
        engine.onStartRecording = { started += 1 }
        _ = controller.dispatchHotKey(id: 1, kind: UInt32(kEventHotKeyPressed))
        XCTAssertEqual(started, 1)
        XCTAssertEqual(tapFactory.createdHandles.count, 1)
        XCTAssertEqual(tapFactory.createdHandles.first?.mode, .sessionEscapeOnly)

        // Active ESC IS consumed and cancels session + invalidates tap.
        var cancelled = 0
        engine.onCancelRecording = { cancelled += 1 }
        let activeESC = engine.processInput(.keyDown(keyCode: kVK_Escape, isEscape: true, isFunctionOrMedia: false, nowNs: 200))
        XCTAssertTrue(activeESC)
        XCTAssertEqual(cancelled, 1)
        XCTAssertEqual(tapFactory.createdHandles.first?.invalidateCount, 1)
    }

    func testOptInFnHoldComboFailOpenTimeoutAndUserDisableGuards() {
        let carbon = FakeCarbonHotKeyBackend()
        let controller = HotkeyController(backend: carbon)
        let tapFactory = FakeEventTapFactory()
        let engine = HybridHotkeyEngine(carbonController: controller, tapFactory: tapFactory, mode: .carbonPlusFnHold)

        var starts = 0
        var stops = 0
        var cancels = 0
        var failOpenReasons: [String] = []
        engine.onStartRecording = { starts += 1 }
        engine.onStopRecording = { stops += 1 }
        engine.onCancelRecording = { cancels += 1 }
        engine.onFailOpen = { failOpenReasons.append($0) }

        XCTAssertTrue(engine.install())
        XCTAssertEqual(controller.registeredMainCount, 12) // Carbon id 1 disabled when Fn owns primary trigger.
        XCTAssertEqual(tapFactory.createdHandles.first?.mode, .fnHoldAndSessionEscape)

        // Fn down starts immediately.
        _ = engine.processInput(.flagsChanged(keyCode: kVK_Function, fnPressed: true, extraModifiersPressed: false, nowNs: 1_000))
        XCTAssertEqual(starts, 1)

        // Concurrent F12 while Fn held cancels candidate and passes event through (fail-open).
        let f12Consumed = engine.processInput(.keyDown(keyCode: kVK_F12, isEscape: false, isFunctionOrMedia: true, nowNs: 2_000))
        XCTAssertFalse(f12Consumed)
        XCTAssertEqual(cancels, 1)
        XCTAssertTrue(engine.stateMachine.isDirty)

        // Releasing Fn after dirty combo does not re-trigger stop/start; clears dirty.
        _ = engine.processInput(.keyUp(keyCode: kVK_F12, nowNs: 2_500))
        _ = engine.processInput(.flagsChanged(keyCode: kVK_Function, fnPressed: false, extraModifiersPressed: false, nowNs: 3_000))
        XCTAssertFalse(engine.stateMachine.isDirty)
        XCTAssertEqual(stops, 0)

        // Clean Fn press -> release fires start and stop.
        _ = engine.processInput(.flagsChanged(keyCode: kVK_Function, fnPressed: true, extraModifiersPressed: false, nowNs: 4_000))
        _ = engine.processInput(.flagsChanged(keyCode: kVK_Function, fnPressed: false, extraModifiersPressed: false, nowNs: 4_200))
        XCTAssertEqual(starts, 2)
        XCTAssertEqual(stops, 1)

        // Timeout re-enables tap without dropping keys.
        _ = engine.processInput(.tapDisabledByTimeout)
        XCTAssertEqual(tapFactory.createdHandles.first?.reEnableCount, 1)

        // User-disabled tap fails open without trapping keys.
        _ = engine.processInput(.tapDisabledByUserInput)
        XCTAssertEqual(engine.stateMachine.runtimeState, .failOpenTimeout)
        XCTAssertEqual(failOpenReasons, ["tap_disabled_by_user_input"])
    }

    func testShortUtteranceVADPassesWithout700msCutoff() {
        let shortKoreanUtterance = "네"
        XCTAssertTrue(HotkeyStateMachine.isValidUtterance(hasVADVoice: true, finalTranscript: shortKoreanUtterance))
        XCTAssertFalse(HotkeyStateMachine.isValidUtterance(hasVADVoice: false, finalTranscript: "   "))
    }

    func testTemporaryResultPopupCarbonShortcutsAndSystemConflictDetector() {
        let carbon = FakeCarbonHotKeyBackend()
        let controller = HotkeyController(backend: carbon)
        XCTAssertTrue(controller.install())

        var copied = 0
        var edited = 0
        var dismissed = 0
        let installedPopup = controller.installResultPopupShortcuts(
            onCopyAndClose: { copied += 1 },
            onFocusEdit: { edited += 1 },
            onDismiss: { dismissed += 1 }
        )
        XCTAssertTrue(installedPopup)
        XCTAssertTrue(controller.isResultPopupShortcutsActive)

        _ = controller.dispatchHotKey(id: HotkeyController.popupCopyID, kind: UInt32(kEventHotKeyPressed))
        _ = controller.dispatchHotKey(id: HotkeyController.popupEditID, kind: UInt32(kEventHotKeyPressed))
        _ = controller.dispatchHotKey(id: HotkeyController.popupDismissID, kind: UInt32(kEventHotKeyPressed))
        XCTAssertEqual(copied, 1)
        XCTAssertEqual(edited, 1)
        XCTAssertEqual(dismissed, 1)

        controller.removeResultPopupShortcuts()
        XCTAssertFalse(controller.isResultPopupShortcutsActive)

        let reservedConflict = SystemShortcutConflictDetector.conflictWarning(
            keyCode: kVK_ANSI_T,
            carbonModifiers: controlKey | optionKey,
            systemShortcuts: []
        )
        XCTAssertNotNil(reservedConflict)

        let osConflict = SystemShortcutConflictDetector.conflictWarning(
            keyCode: kVK_Space,
            carbonModifiers: cmdKey,
            systemShortcuts: [SystemShortcutEntry(keyCode: kVK_Space, carbonModifiers: cmdKey)]
        )
        XCTAssertNotNil(osConflict)
    }

    func testAccessibleShortcutRecorderCaptureStateKeyboardAndFnFlow() {
        var state = HotkeyShortcutCaptureState()
        XCTAssertTrue(state.handleActivationKey(keyCode: kVK_Space, flags: []))
        XCTAssertTrue(state.isListening)

        // Pressing key without modifier yields validation error.
        let invalid = state.handleKeyDown(keyCode: kVK_ANSI_A, modifierFlags: [])
        if case .validationError = invalid { } else { XCTFail("Expected validation error without modifier") }

        // ESC cancels cleanly.
        XCTAssertEqual(state.handleKeyDown(keyCode: kVK_Escape, modifierFlags: []), .cancelled)
        XCTAssertFalse(state.isListening)

        // Return enters listening, then Ctrl+Opt+K releases and commits.
        XCTAssertTrue(state.handleActivationKey(keyCode: kVK_Return, flags: []))
        _ = state.handleKeyDown(keyCode: kVK_ANSI_K, modifierFlags: [.control, .option], systemShortcuts: [])
        _ = state.handleKeyUp(keyCode: kVK_ANSI_K, modifierFlags: [.control, .option], systemShortcuts: [])
        let outcome = state.handleFlagsChanged(keyCode: 59, modifierFlags: [], allowFnOnly: false, systemShortcuts: [])
        XCTAssertEqual(outcome, .committed(keyCode: kVK_ANSI_K, carbonModifiers: controlKey | optionKey, usesFnOnly: false, conflictWarning: nil))
    }
}
