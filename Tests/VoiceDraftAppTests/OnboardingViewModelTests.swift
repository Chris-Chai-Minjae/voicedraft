import AppKit
import Carbon
import Security
import VoiceDraftCore
import XCTest
import os
@testable import VoiceDraft

private final class DummyLLMProcessor: DictationPostProcessor, LLMProvider, @unchecked Sendable {
    let id: LLMProviderID = .livekitGemma4
    let supportsVision = false

    func polish(
        rawTranscript: String,
        mode: DictationMode,
        language: String,
        vocabulary: [String],
        style: String,
        deadlineSeconds: Double
    ) async -> PolishOutcome {
        PolishOutcome(text: rawTranscript, rawTranscript: rawTranscript, providerID: .livekitGemma4)
    }

    func polish(text: String, mode: DictationMode, context: DictationContext, style: String) async throws -> String {
        text
    }

    func generate(task: String, input: String, images: [URL]) async throws -> String {
        input
    }
}

private struct DummySTT: STTProvider {
    let id: STTProviderID = .appleOnDevice
    let capabilities = STTProviderCapabilities(
        supportsStreaming: false,
        supportsBatch: true,
        supportsInterim: false,
        supportsExplicitFinalize: false,
        emitsSessionFinalized: false,
        fragmentJoinRule: .spaceSeparated,
        defaultLanguage: "ko-KR"
    )
    func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        throw STTProviderError.missingCredentials
    }
    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        TranscriptionResult(text: "로컬", segments: [], language: config.language, duration: 0.2)
    }
}

private final class DummyAXBackend: AXInsertionBackend {
    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func readSelectedText(for target: AXTargetSnapshot) async -> String? { nil }
    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult { .rejected(.focusChanged) }
    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult { .unsupportedForTarget }
    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult { .unsupported }
}

private struct DummyKeyPoster: KeyEventPoster {
    func postCommandV(keyCode: CGKeyCode, toPid pid: pid_t) -> Bool { true }
    func postUnicodeString(_ text: String, toPid pid: pid_t) -> Bool { true }
}

private struct DummyKeyCodeResolver: PasteKeyCodeResolving {
    func commandVKeyCode() -> CGKeyCode { 9 }
}

private struct DummyInsertionPermissions: InsertionPermissionChecking {
    func isAccessibilityTrusted() -> Bool { true }
    func hasPostEventAccess() -> Bool { true }
    func isSecureInputEnabled() -> Bool { false }
}

private final class DummyCarbonBackend: CarbonHotKeyBackend {
    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? { nil }
    func removeHandler(_ handler: EventHandlerRef) {}
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? { nil }
    func unregisterHotKey(_ ref: EventHotKeyRef) {}
}

private final class DummyTapFactory: EventTapFactory, @unchecked Sendable {
    func createTap(mode: EventTapSubscriptionMode, handler: @escaping @Sendable (HotkeyEventInput) -> Bool) -> (any EventTapHandle)? { nil }
}

@MainActor
final class OnboardingViewModelTests: XCTestCase {
    private let prefKeys = [
        "onboardingComplete", "confidentialLocalOnly", "localRecognition",
        "selectedSTTProvider", "selectedLLMProvider", "fnHoldOptIn",
        "shortcutKey", "shortcutModifiers", "idleHUDVisible",
        "wantsPartialHUDTranscript", "preferredMicUID", "preferBuiltInMicOverBluetooth",
        "deepgramLanguageMode", "sttFallbackEnabled", "allowedCrossVendorFallbacks",
        "llmPolishTimeoutMs", "axCursorContextEnabled", "axCursorContextAllowedBundleIDs",
        "recentDictationContextEnabled", "maskKoreanRRNBeforeCloudLLM",
        "deleteTransientRecoveryWavOnSuccess", "recoveryWavCrashTTLHours",
        "localStatsDeviceID", "deviceID", "syncPath", "syncClipboard", "autoSync"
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

    private func makeApp(
        dataDir: URL,
        keychainBackend: InMemoryKeychainBackend = InMemoryKeychainBackend(),
        observeActivation: Bool = false,
        permissionProbe: @escaping @Sendable () -> PermissionSnapshot = {
            PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true)
        }
    ) -> AppModel {
        let store = KeychainStore(backend: keychainBackend, isFixtureProvider: { false })
        let env = AppModelEnvironment(
            isFixture: false,
            dataDirectory: dataDir,
            credentialStore: store,
            llmPostProcessorFactory: { _ in DummyLLMProcessor() },
            llmProviderFactory: { _ in DummyLLMProcessor() },
            sttProviderFactory: { _, _, _, _ in DummySTT() },
            axBackend: DummyAXBackend(),
            keyPoster: DummyKeyPoster(),
            keyCodeResolver: DummyKeyCodeResolver(),
            insertionPermissions: DummyInsertionPermissions(),
            permissionProbe: permissionProbe,
            eventTapFactory: DummyTapFactory(),
            carbonBackend: { DummyCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: observeActivation
        )
        let app = AppModel(environment: env)
        addTeardownBlock {
            await MainActor.run { app.shutdown() }
        }
        return app
    }

    private func tempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Onboarding-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testStepProgressionNavigationAndNonBlockingSkip() throws {
        let app = makeApp(dataDir: try tempDir("steps"))
        app.onboardingPresented = true
        var completions = 0
        let vm = OnboardingViewModel(
            app: app,
            observeActivation: false,
            systemShortcutsProvider: { [] },
            onComplete: { completions += 1 }
        )

        XCTAssertEqual(vm.step, .permissions)
        vm.nextStep()
        XCTAssertEqual(vm.step, .privacyAndKeys)
        vm.previousStep()
        XCTAssertEqual(vm.step, .permissions)
        vm.goToStep(.hotkey)
        XCTAssertEqual(vm.step, .hotkey)
        vm.nextStep()

        XCTAssertEqual(completions, 1)
        XCTAssertFalse(app.onboardingPresented)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "onboardingComplete"))

        UserDefaults.standard.removeObject(forKey: "onboardingComplete")
        app.onboardingPresented = true
        var skipped = 0
        let skipVM = OnboardingViewModel(
            app: app,
            observeActivation: false,
            systemShortcutsProvider: { [] },
            onComplete: { skipped += 1 }
        )
        skipVM.skipOnboarding()
        XCTAssertEqual(skipped, 1)
        XCTAssertFalse(app.onboardingPresented)
        XCTAssertTrue(UserDefaults.standard.bool(forKey: "onboardingComplete"))
    }

    func testDidBecomeActiveNotificationRefreshesPermissionsAndCarbonOnlyInputMonitoringState() async throws {
        let probeState = OSAllocatedUnfairLock(initialState: PermissionSnapshot(
            microphone: .denied,
            accessibility: .denied,
            inputMonitoring: .denied,
            postEventAccess: false
        ))
        let openedURLs = OSAllocatedUnfairLock(initialState: [URL]())

        let app = makeApp(
            dataDir: try tempDir("permissions"),
            observeActivation: true,
            permissionProbe: { probeState.withLock { $0 } }
        )
        let vm = OnboardingViewModel(
            app: app,
            observeActivation: true,
            urlOpener: { url in
                openedURLs.withLock { $0.append(url) }
                return true
            },
            systemShortcutsProvider: { [] }
        )

        XCTAssertEqual(vm.permissions.microphone, .denied)
        XCTAssertFalse(vm.canStartImmediately)
        XCTAssertFalse(vm.fnHoldOptIn)
        XCTAssertEqual(vm.effectiveInputMonitoringState, .notNeededCarbonOnly)

        probeState.withLock {
            $0 = PermissionSnapshot(
                microphone: .granted,
                accessibility: .granted,
                inputMonitoring: .granted,
                postEventAccess: true
            )
        }
        NotificationCenter.default.post(name: NSApplication.didBecomeActiveNotification, object: nil)
        try await Task.sleep(for: .milliseconds(50))

        XCTAssertEqual(vm.permissions.microphone, .granted)
        XCTAssertEqual(vm.permissions.accessibility, .granted)
        XCTAssertTrue(vm.canStartImmediately)
        XCTAssertEqual(vm.effectiveInputMonitoringState, .notNeededCarbonOnly)

        vm.handleRecordedShortcut(keyCode: kVK_Function, carbonModifiers: 0, usesFnOnly: true)
        XCTAssertTrue(vm.fnHoldOptIn)
        XCTAssertEqual(vm.effectiveInputMonitoringState, .granted)
        XCTAssertNotNil(vm.conflictWarning)

        XCTAssertTrue(vm.openPermissionSettings(.inputMonitoring))
        XCTAssertTrue(vm.openGlobeKeySettings())
        let recorded = openedURLs.withLock { $0 }
        XCTAssertEqual(recorded, [
            PermissionsMonitor.settingsURL(for: .inputMonitoring)!,
            PermissionsMonitor.globeSettingsURL!
        ])
    }

    func testSymmetricPrivacyChoicesAndBYOKKeychainSaveNeverWritesSecretsToUserDefaults() async throws {
        let backend = InMemoryKeychainBackend()
        let app = makeApp(dataDir: try tempDir("privacy"), keychainBackend: backend)
        let vm = OnboardingViewModel(
            app: app,
            observeActivation: false,
            systemShortcutsProvider: { [] }
        )

        vm.selectPrivacyChoice(.localOnly)
        XCTAssertTrue(app.confidentialLocalOnly)
        XCTAssertTrue(app.localRecognition)
        XCTAssertEqual(backend.counts().writes, 0)

        vm.selectPrivacyChoice(.cloudZDR)
        XCTAssertFalse(app.confidentialLocalOnly)
        XCTAssertFalse(app.localRecognition)

        // Invalid LiveKit URL rejected without Keychain write.
        vm.livekitURLInput = "http://insecure.local"
        vm.livekitAPIKeyInput = "lk_key_synthetic"
        vm.livekitAPISecretInput = "lk_secret_synthetic"
        let rejected = await vm.saveCredentials()
        XCTAssertFalse(rejected)
        XCTAssertNotNil(vm.errorMessage)
        XCTAssertEqual(backend.counts().writes, 0)

        vm.livekitURLInput = "wss://voicedraft.livekit.cloud"
        vm.livekitAPIKeyInput = "lk_test_a"
        vm.livekitAPISecretInput = "lk_test_b"
        vm.elevenLabsAPIKeyInput = "el_test_c"
        vm.cartesiaAPIKeyInput = "car_test_d"
        let saved = await vm.saveCredentials()

        XCTAssertTrue(saved)
        XCTAssertTrue(vm.livekitConfigured)
        XCTAssertTrue(vm.elevenLabsConfigured)
        XCTAssertTrue(vm.cartesiaConfigured)
        XCTAssertTrue(vm.livekitURLInput.isEmpty)
        XCTAssertTrue(vm.livekitAPIKeyInput.isEmpty)
        XCTAssertTrue(vm.livekitAPISecretInput.isEmpty)
        XCTAssertTrue(vm.elevenLabsAPIKeyInput.isEmpty)
        XCTAssertTrue(vm.cartesiaAPIKeyInput.isEmpty)

        let stored = try XCTUnwrap(backend.storedItem(service: KeychainStore.service, account: KeychainStore.account))
        XCTAssertEqual(stored.accessibility, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertFalse(stored.synchronizable)

        let defaultsDump = UserDefaults.standard.dictionaryRepresentation().description
        XCTAssertFalse(defaultsDump.contains("lk_test_a"))
        XCTAssertFalse(defaultsDump.contains("lk_test_b"))
        XCTAssertFalse(defaultsDump.contains("el_test_c"))
        XCTAssertFalse(defaultsDump.contains("car_test_d"))
    }

    func testInteractiveShortcutCaptureConflictDetectionAndSauceTitle() throws {
        let app = makeApp(dataDir: try tempDir("hotkey"))
        let vm = OnboardingViewModel(
            app: app,
            observeActivation: false,
            systemShortcutsProvider: {
                [SystemShortcutEntry(keyCode: kVK_Space, carbonModifiers: cmdKey)]
            }
        )

        vm.beginShortcutCapture()
        XCTAssertTrue(vm.isCapturingShortcut)

        // Pressing a letter without modifier fails validation cleanly.
        let invalid = vm.handleCaptureKeyDown(keyCode: kVK_ANSI_K, modifierFlags: [])
        if case .validationError = invalid {} else {
            XCTFail("Expected validationError when modifier is missing")
        }

        // Ctrl+Opt+K commits on release and updates AppModel + Clipy/Sauce title.
        _ = vm.handleCaptureKeyDown(keyCode: kVK_ANSI_K, modifierFlags: [.control, .option])
        _ = vm.handleCaptureKeyUp(keyCode: kVK_ANSI_K, modifierFlags: [.control, .option])
        let committed = vm.handleCaptureFlagsChanged(keyCode: 59, modifierFlags: [], allowFnOnly: true)
        XCTAssertEqual(
            committed,
            .committed(keyCode: kVK_ANSI_K, carbonModifiers: controlKey | optionKey, usesFnOnly: false, conflictWarning: nil)
        )
        XCTAssertFalse(vm.isCapturingShortcut)
        XCTAssertEqual(app.shortcutKey, kVK_ANSI_K)
        XCTAssertEqual(app.shortcutModifiers, controlKey | optionKey)
        XCTAssertNil(vm.conflictWarning)
        XCTAssertTrue(vm.shortcutTitle.contains("⌃⌥"))

        // Conflicting Cmd+Space triggers system conflict warning.
        vm.handleRecordedShortcut(keyCode: kVK_Space, carbonModifiers: cmdKey, usesFnOnly: false)
        XCTAssertNotNil(vm.conflictWarning)
    }
}
