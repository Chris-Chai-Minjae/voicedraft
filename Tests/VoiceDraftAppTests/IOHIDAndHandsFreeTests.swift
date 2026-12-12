import Carbon
import Foundation
import IOKit.hid
import VoiceDraftCore
import XCTest
@testable import VoiceDraft

private final class HIDTestCarbonBackend: CarbonHotKeyBackend {
    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? { OpaquePointer(bitPattern: 0x6161) }
    func removeHandler(_ handler: EventHandlerRef) {}
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? { OpaquePointer(bitPattern: 0x6262) }
    func unregisterHotKey(_ ref: EventHotKeyRef) {}
}

private final class HIDTestTapHandle: EventTapHandle, @unchecked Sendable {
    let mode: EventTapSubscriptionMode
    var isInvalidated = false
    init(mode: EventTapSubscriptionMode) { self.mode = mode }
    func reEnable() {}
    func invalidate() { isInvalidated = true }
}

private final class HIDTestTapFactory: EventTapFactory, @unchecked Sendable {
    var createdHandles: [HIDTestTapHandle] = []
    func createTap(mode: EventTapSubscriptionMode, handler: @escaping @Sendable (HotkeyEventInput) -> Bool) -> (any EventTapHandle)? {
        let h = HIDTestTapHandle(mode: mode)
        createdHandles.append(h)
        return h
    }
}

private final class FakeExternalHIDHandle: ExternalKeyboardHIDHandle, @unchecked Sendable {
    var isClosed = false
    var closeCount = 0
    let eventHandler: @Sendable (HotkeyEventInput) -> Void
    let onFailOpen: @Sendable (String) -> Void

    init(
        eventHandler: @escaping @Sendable (HotkeyEventInput) -> Void,
        onFailOpen: @escaping @Sendable (String) -> Void
    ) {
        self.eventHandler = eventHandler
        self.onFailOpen = onFailOpen
    }

    func close() {
        isClosed = true
        closeCount += 1
    }
}

private final class FakeExternalHIDFactory: ExternalKeyboardHIDFactory, @unchecked Sendable {
    var simulateNotPermitted = false
    var createCount = 0
    var createdHandles: [FakeExternalHIDHandle] = []

    func createMonitor(
        handler: @escaping @Sendable (HotkeyEventInput) -> Void,
        onFailOpen: @escaping @Sendable (String) -> Void
    ) -> (any ExternalKeyboardHIDHandle)? {
        createCount += 1
        if simulateNotPermitted {
            onFailOpen("hid_not_permitted")
            return nil
        }
        let handle = FakeExternalHIDHandle(eventHandler: handler, onFailOpen: onFailOpen)
        createdHandles.append(handle)
        return handle
    }
}

private final class HIDTestCredStore: CredentialStore, @unchecked Sendable {
    func load() async throws -> BYOKCredentials { BYOKCredentials() }
    func save(_ credentials: BYOKCredentials) async throws {}
    func deleteAll() async throws {}
    func clearMemoryCache() async {}
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { false }
}

private struct HIDTestSTT: STTProvider {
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

private struct HIDTestPolish: DictationPostProcessor {
    func polish(rawTranscript: String, mode: DictationMode, language: String, vocabulary: [String], style: String, deadlineSeconds: Double) async -> PolishOutcome {
        PolishOutcome(text: rawTranscript, rawTranscript: rawTranscript)
    }
}

private actor HIDTestAX: AXInsertionBackend {
    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func readSelectedText(for target: AXTargetSnapshot) async -> String? { nil }
    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult { .rejected(.focusChanged) }
    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult { .unsupportedForTarget }
    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult { .unsupported }
}

private struct HIDTestKeyPoster: KeyEventPoster {
    func postCommandV(keyCode: CGKeyCode, toPid pid: pid_t) -> Bool { true }
    func postUnicodeString(_ text: String, toPid pid: pid_t) -> Bool { true }
}

private struct HIDTestKeyCodeResolver: PasteKeyCodeResolving {
    func commandVKeyCode() -> CGKeyCode { 9 }
}

private struct HIDTestPermissions: InsertionPermissionChecking {
    func isAccessibilityTrusted() -> Bool { true }
    func hasPostEventAccess() -> Bool { true }
    func isSecureInputEnabled() -> Bool { false }
}

@MainActor
final class IOHIDAndHandsFreeTests: XCTestCase {
    private let forbiddenShortcutUDKeys = ["shortcutKey", "shortcutModifiers", "fnHoldOptIn", "doubleTapOptIn", "handsFreeOptIn"]

    override func setUp() {
        super.setUp()
        for key in forbiddenShortcutUDKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    override func tearDown() {
        for key in forbiddenShortcutUDKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
        super.tearDown()
    }

    func testOptInDefaultsAreOffZeroIdleCGEventTapAndZeroIOHIDManagerAndZeroUserDefaultsWrites() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-HIDDefault-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let tapFactory = HIDTestTapFactory()
        let hidFactory = FakeExternalHIDFactory()
        let env = AppModelEnvironment(
            isFixture: false,
            dataDirectory: dir,
            credentialStore: HIDTestCredStore(),
            llmPostProcessorFactory: { _ in HIDTestPolish() },
            sttProviderFactory: { _, _, _, _ in HIDTestSTT() },
            axBackend: HIDTestAX(),
            keyPoster: HIDTestKeyPoster(),
            keyCodeResolver: HIDTestKeyCodeResolver(),
            insertionPermissions: HIDTestPermissions(),
            permissionProbe: { PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true) },
            eventTapFactory: tapFactory,
            externalHIDFactory: hidFactory,
            carbonBackend: { HIDTestCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false
        )
        let app = AppModel(environment: env)
        defer { app.shutdown() }
        app.bootstrapRuntime()

        XCTAssertFalse(app.fnHoldOptIn)
        XCTAssertFalse(app.doubleTapOptIn)
        XCTAssertFalse(app.handsFreeOptIn)
        XCTAssertEqual(app.effectiveHotkeyMode, .carbonChordOnly)
        XCTAssertTrue(tapFactory.createdHandles.isEmpty, "Default idle state must create zero CGEventTaps")
        XCTAssertEqual(hidFactory.createCount, 0, "Default idle state must create zero IOHIDManagers")

        // Enabling opt-ins persists ONLY in shortcut-preferences.json, never UserDefaults.standard.
        app.doubleTapOptIn = true
        XCTAssertEqual(app.effectiveHotkeyMode, .doubleTapOptIn)
        XCTAssertEqual(hidFactory.createCount, 1)

        // Enabling handsFreeOptIn mutually excludes doubleTapOptIn cleanly.
        app.handsFreeOptIn = true
        XCTAssertFalse(app.doubleTapOptIn)
        XCTAssertEqual(app.effectiveHotkeyMode, .handsFreeToggleOptIn)

        for key in forbiddenShortcutUDKeys {
            XCTAssertNil(UserDefaults.standard.object(forKey: key), "Must NEVER write shortcut setting \(key) to UserDefaults.standard")
        }

        let loaded = ShortcutPreferencesStore.load(directory: dir, isFixture: false)
        XCTAssertTrue(loaded.handsFreeOptIn)
        XCTAssertFalse(loaded.doubleTapOptIn)

        // Turning off returns to Carbon-only & closes HID monitor deterministically.
        app.handsFreeOptIn = false
        XCTAssertEqual(app.effectiveHotkeyMode, .carbonChordOnly)
        XCTAssertTrue(hidFactory.createdHandles.allSatisfy(\.isClosed))
    }

    func testDoubleTapLockTransitionsLongHoldPTTAndEscapeCancel() {
        var sm = HotkeyStateMachine(
            mode: .doubleTapOptIn,
            toggleBehavior: false,
            fnTriggerEnabled: false,
            doubleTapWindowNs: 300_000_000
        )

        // Tap 1 press & quick release within 300ms -> start -> cancel & record tap timestamp.
        let d1 = sm.handle(.carbonPrimaryDown(nowNs: 1_000_000_000))
        XCTAssertEqual(d1.actions, [.startRecording])
        let u1 = sm.handle(.carbonPrimaryUp(nowNs: 1_100_000_000))
        XCTAssertEqual(u1.actions, [.cancelRecording])
        XCTAssertNotNil(sm.lastTapReleaseAtNs)

        // Tap 2 within 300ms locks hands-free mode! Release does NOT stop.
        let d2 = sm.handle(.carbonPrimaryDown(nowNs: 1_250_000_000))
        XCTAssertEqual(d2.actions, [.startRecording])
        XCTAssertTrue(sm.doubleTapLocked)
        let u2 = sm.handle(.carbonPrimaryUp(nowNs: 1_320_000_000))
        XCTAssertTrue(u2.actions.isEmpty)
        XCTAssertTrue(sm.sessionActive)

        // 30s watchdog does NOT stop a double-tap locked session.
        let tick = sm.handle(.watchdogTick(nowNs: 50_000_000_000))
        XCTAssertTrue(tick.actions.isEmpty)

        // Press 3 unlocks & stops recording.
        let d3 = sm.handle(.carbonPrimaryDown(nowNs: 51_000_000_000))
        XCTAssertEqual(d3.actions, [.stopRecording])
        XCTAssertFalse(sm.doubleTapLocked)
        _ = sm.handle(.carbonPrimaryUp(nowNs: 51_050_000_000))

        // Holding > 300ms behaves as push-to-talk (stops cleanly on release).
        let longPress = sm.handle(.carbonPrimaryDown(nowNs: 60_000_000_000))
        XCTAssertEqual(longPress.actions, [.startRecording])
        XCTAssertFalse(sm.doubleTapLocked)
        let longRelease = sm.handle(.carbonPrimaryUp(nowNs: 61_000_000_000))
        XCTAssertEqual(longRelease.actions, [.stopRecording])

        // Double-tap lock can be cancelled with ESC.
        _ = sm.handle(.carbonPrimaryDown(nowNs: 70_000_000_000))
        _ = sm.handle(.carbonPrimaryUp(nowNs: 70_100_000_000))
        _ = sm.handle(.carbonPrimaryDown(nowNs: 70_200_000_000))
        XCTAssertTrue(sm.doubleTapLocked)
        let esc = sm.handle(.keyDown(keyCode: kVK_Escape, isEscape: true, isFunctionOrMedia: false, nowNs: 71_000_000_000))
        XCTAssertEqual(esc.actions, [.cancelRecording])
        XCTAssertTrue(esc.consumeEvent)
        XCTAssertFalse(sm.doubleTapLocked)
        XCTAssertFalse(sm.sessionActive)
    }

    func testHandsFreeToggleAndExternalHIDCarbonPriorityFailOpenAndTeardown() async throws {
        let carbon = HIDTestCarbonBackend()
        let controller = HotkeyController(backend: carbon)
        let tapFactory = HIDTestTapFactory()
        let hidFactory = FakeExternalHIDFactory()
        let engine = HybridHotkeyEngine(
            carbonController: controller,
            tapFactory: tapFactory,
            hidFactory: hidFactory,
            mode: .handsFreeToggleOptIn,
            fnTriggerEnabled: true
        )
        defer { engine.shutdown() }

        var starts = 0
        var stops = 0
        var cancels = 0
        var failOpens: [String] = []
        engine.onStartRecording = { starts += 1 }
        engine.onStopRecording = { stops += 1 }
        engine.onCancelRecording = { cancels += 1 }
        engine.onFailOpen = { failOpens.append($0) }

        XCTAssertTrue(engine.install())
        XCTAssertEqual(hidFactory.createdHandles.count, 1)

        // Hands-free toggle start/stop without holding.
        _ = engine.processInput(.carbonPrimaryDown(nowNs: 10_000_000_000))
        _ = engine.processInput(.carbonPrimaryUp(nowNs: 10_100_000_000))
        XCTAssertEqual(starts, 1)
        XCTAssertEqual(stops, 0)
        _ = engine.processInput(.carbonPrimaryDown(nowNs: 12_000_000_000))
        _ = engine.processInput(.carbonPrimaryUp(nowNs: 12_100_000_000))
        XCTAssertEqual(stops, 1)

        // External HID Globe/Fn key starts in hands-free mode when not held by Carbon.
        _ = engine.processInput(.externalHIDKeyEvent(usagePage: 0x0C, usage: 0x029D, pressed: true, isFunctionOrMedia: false, nowNs: 20_000_000_000))
        XCTAssertEqual(starts, 2)

        // External F12 fail-open does not consume event and resets cleanly.
        let consumedMedia = engine.processInput(.externalHIDKeyEvent(
            usagePage: UInt32(kHIDPage_KeyboardOrKeypad),
            usage: UInt32(kHIDUsage_KeyboardF12),
            pressed: true,
            isFunctionOrMedia: true,
            nowNs: 20_100_000_000
        ))
        XCTAssertFalse(consumedMedia)
        XCTAssertEqual(cancels, 1)
        XCTAssertTrue(engine.stateMachine.isDirty)
        _ = engine.processInput(.externalHIDKeyEvent(usagePage: UInt32(kHIDPage_KeyboardOrKeypad), usage: UInt32(kHIDUsage_KeyboardF12), pressed: false, isFunctionOrMedia: true, nowNs: 20_200_000_000))
        _ = engine.processInput(.externalHIDKeyEvent(usagePage: 0x0C, usage: 0x029D, pressed: false, isFunctionOrMedia: false, nowNs: 20_300_000_000))
        XCTAssertFalse(engine.stateMachine.isDirty)

        // Carbon single-owner priority ignores simultaneous external HID trigger.
        _ = engine.processInput(.carbonPrimaryDown(nowNs: 30_000_000_000))
        XCTAssertEqual(starts, 3)
        _ = engine.processInput(.externalHIDKeyEvent(usagePage: 0x0C, usage: 0x029D, pressed: true, isFunctionOrMedia: false, nowNs: 30_050_000_000))
        XCTAssertEqual(stops, 1) // Did not toggle off due to Carbon ownership!
        _ = engine.processInput(.externalHIDKeyEvent(usagePage: 0x0C, usage: 0x029D, pressed: false, isFunctionOrMedia: false, nowNs: 30_080_000_000))
        _ = engine.processInput(.carbonPrimaryUp(nowNs: 30_100_000_000))
        _ = engine.processInput(.keyDown(keyCode: kVK_Escape, isEscape: true, isFunctionOrMedia: false, nowNs: 30_200_000_000))
        XCTAssertEqual(cancels, 2)

        // Shutdown deterministically closes HID monitor & invalidates event taps.
        engine.shutdown()
        XCTAssertTrue(hidFactory.createdHandles.allSatisfy(\.isClosed))
        XCTAssertTrue(tapFactory.createdHandles.allSatisfy(\.isInvalidated))

        // Simulated kIOReturnNotPermitted fails open cleanly.
        hidFactory.simulateNotPermitted = true
        let blockedEngine = HybridHotkeyEngine(
            carbonController: HotkeyController(backend: HIDTestCarbonBackend()),
            tapFactory: tapFactory,
            hidFactory: hidFactory,
            mode: .doubleTapOptIn,
            fnTriggerEnabled: false
        )
        defer { blockedEngine.shutdown() }
        var blockedReasons: [String] = []
        blockedEngine.onFailOpen = { blockedReasons.append($0) }
        XCTAssertTrue(blockedEngine.install())
        XCTAssertNil(blockedEngine.activeHIDMonitor)
        for _ in 0..<30 where blockedReasons.isEmpty {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(blockedReasons, ["hid_not_permitted"])
    }
}
