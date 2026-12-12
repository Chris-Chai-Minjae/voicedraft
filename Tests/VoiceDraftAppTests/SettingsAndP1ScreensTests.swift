import Carbon
import Security
import VoiceDraftCore
import XCTest
@testable import VoiceDraft

private actor WaveBSTTCallRecorder {
    var batchCalls: [(STTProviderID, STTConfig)] = []

    func recordBatch(_ id: STTProviderID, config: STTConfig) {
        batchCalls.append((id, config))
    }
}

private struct WaveBMockSTTProvider: STTProvider {
    let id: STTProviderID
    let capabilities: STTProviderCapabilities
    let recorder: WaveBSTTCallRecorder
    let transcript: String

    func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        throw STTProviderError.missingCredentials
    }

    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        await recorder.recordBatch(id, config: config)
        return TranscriptionResult(
            text: transcript,
            segments: [TranscriptSegment(start: 0, end: 1.0, text: transcript)],
            language: config.language,
            duration: 1.0
        )
    }
}

private final class WaveBMockLLM: DictationPostProcessor, LLMProvider, @unchecked Sendable {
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
        PolishOutcome(
            text: "정리됨: \(rawTranscript)",
            rawTranscript: rawTranscript,
            polishedCandidate: "정리됨: \(rawTranscript)",
            providerID: .livekitGemma4
        )
    }

    func polish(text: String, mode: DictationMode, context: DictationContext, style: String) async throws -> String {
        text
    }

    func generate(task: String, input: String, images: [URL]) async throws -> String {
        input
    }
}

private final class WaveBAXBackend: AXInsertionBackend {
    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func readSelectedText(for target: AXTargetSnapshot) async -> String? { nil }
    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult { .rejected(.focusChanged) }
    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult { .unsupportedForTarget }
    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult { .unsupported }
}

private struct WaveBKeyPoster: KeyEventPoster {
    func postCommandV(keyCode: CGKeyCode, toPid pid: pid_t) -> Bool { true }
    func postUnicodeString(_ text: String, toPid pid: pid_t) -> Bool { true }
}

private struct WaveBKeyCodeResolver: PasteKeyCodeResolving {
    func commandVKeyCode() -> CGKeyCode { 9 }
}

private struct WaveBPermissions: InsertionPermissionChecking {
    func isAccessibilityTrusted() -> Bool { true }
    func hasPostEventAccess() -> Bool { true }
    func isSecureInputEnabled() -> Bool { false }
}

private final class WaveBCarbonBackend: CarbonHotKeyBackend {
    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? { nil }
    func removeHandler(_ handler: EventHandlerRef) {}
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? { nil }
    func unregisterHotKey(_ ref: EventHotKeyRef) {}
}

private final class WaveBTapFactory: EventTapFactory, @unchecked Sendable {
    func createTap(mode: EventTapSubscriptionMode, handler: @escaping @Sendable (HotkeyEventInput) -> Bool) -> (any EventTapHandle)? { nil }
}

@MainActor
final class SettingsAndP1ScreensTests: XCTestCase {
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
        "inputLanguage", "mode", "profileID"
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
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-P1B-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeApp(
        dataDir: URL,
        keychainBackend: InMemoryKeychainBackend = InMemoryKeychainBackend(),
        sttRecorder: WaveBSTTCallRecorder = WaveBSTTCallRecorder()
    ) -> AppModel {
        let store = KeychainStore(backend: keychainBackend, isFixtureProvider: { false })
        let env = AppModelEnvironment(
            isFixture: false,
            dataDirectory: dataDir,
            credentialStore: store,
            llmPostProcessorFactory: { _ in WaveBMockLLM() },
            llmProviderFactory: { _ in WaveBMockLLM() },
            sttProviderFactory: { id, _, _, _ in
                switch id {
                case .appleOnDevice:
                    return WaveBMockSTTProvider(
                        id: .appleOnDevice,
                        capabilities: STTProviderCapabilities(
                            supportsStreaming: false, supportsBatch: true, supportsInterim: false,
                            supportsExplicitFinalize: false, emitsSessionFinalized: false,
                            fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko-KR"
                        ),
                        recorder: sttRecorder,
                        transcript: "로컬 복구 완료"
                    )
                case .elevenLabsScribe:
                    return WaveBMockSTTProvider(
                        id: .elevenLabsScribe,
                        capabilities: .elevenLabsScribe,
                        recorder: sttRecorder,
                        transcript: "클라우드 복구 완료"
                    )
                case .cartesiaDirect:
                    return WaveBMockSTTProvider(
                        id: .cartesiaDirect,
                        capabilities: .cartesiaDirect,
                        recorder: sttRecorder,
                        transcript: "클라우드 복구 완료"
                    )
                default:
                    return WaveBMockSTTProvider(
                        id: id,
                        capabilities: .livekitDeepgram,
                        recorder: sttRecorder,
                        transcript: "클라우드 복구 완료"
                    )
                }
            },
            axBackend: WaveBAXBackend(),
            keyPoster: WaveBKeyPoster(),
            keyCodeResolver: WaveBKeyCodeResolver(),
            insertionPermissions: WaveBPermissions(),
            permissionProbe: {
                PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true)
            },
            eventTapFactory: WaveBTapFactory(),
            carbonBackend: { WaveBCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false
        )
        let app = AppModel(environment: env)
        addTeardownBlock {
            await MainActor.run { app.shutdown() }
        }
        return app
    }

    private func writeRecoveryWAV(
        operationID: UUID,
        in store: RecoveryAudioStore
    ) throws -> RecoveryWAVReceipt {
        let writer = try store.beginWriter(operationID: operationID)
        let pcm = Data([0x10, 0x20, 0x30, 0x40, 0x50, 0x60, 0x70, 0x08])
        try writer.appendPCM16LE(pcm)
        return try writer.finish()
    }

    func testSettingsControllerKeychainCRUDMigrationReEnableAndSanitizedDiagnostics() async throws {
        let dir = try tempDir("keychain")
        let backend = InMemoryKeychainBackend()
        let app = makeApp(dataDir: dir, keychainBackend: backend)

        await app.sttHealthRegistry.disable(.livekitDeepgram, reason: "http_401")
        await app.sttHealthRegistry.disable(.elevenLabsScribe, reason: "http_403")

        app.settings.livekitURLDraft = "wss://voicedraft.livekit.cloud"
        app.settings.livekitAPIKeyDraft = "lk_test_key"
        app.settings.livekitAPISecretDraft = "lk_test_secret"
        let lkSaved = await app.settings.saveLiveKitCredentials(
            url: app.settings.livekitURLDraft,
            apiKey: app.settings.livekitAPIKeyDraft,
            apiSecret: app.settings.livekitAPISecretDraft
        )
        XCTAssertTrue(lkSaved)
        XCTAssertTrue(app.settings.livekitURLDraft.isEmpty)
        XCTAssertTrue(app.settings.livekitAPIKeyDraft.isEmpty)
        XCTAssertTrue(app.settings.livekitAPISecretDraft.isEmpty)
        XCTAssertEqual(app.settings.keychainStatus[.livekit], true)
        let deepgramDisabled = await app.sttHealthRegistry.isDisabled(.livekitDeepgram)
        XCTAssertFalse(deepgramDisabled)

        let elSaved = await app.settings.saveSingleAPIKey(slot: .elevenLabs, value: "el_synthetic_secret_999")
        XCTAssertTrue(elSaved)
        XCTAssertEqual(app.settings.keychainStatus[.elevenLabs], true)
        let elDisabled = await app.sttHealthRegistry.isDisabled(.elevenLabsScribe)
        XCTAssertFalse(elDisabled)

        let envFile = dir.appendingPathComponent("voicedraft-test.env")
        try Data("GROQ_API_KEY=gsk_migrated_token_xyz\n".utf8).write(to: envFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: envFile.path)
        let migrated = await app.settings.migrateGroqEnvToKeychain(from: envFile.path)
        XCTAssertTrue(migrated)
        XCTAssertEqual(app.settings.keychainStatus[.groq], true)

        try app.library.update { state in
            state.documents.append(LibraryDocument(
                kind: .dictation,
                title: "비밀 회의",
                original: "민감한 원문 텍스트는 진단에 나오면 안 됩니다.",
                result: "정리된 민감 텍스트"
            ))
        }

        let report = app.settings.buildDiagnosticsReport()
        XCTAssertTrue(report.contains(STTProviderID.livekitDeepgram.rawValue))
        XCTAssertTrue(report.contains(LLMProviderID.livekitGemma4.rawValue))
        XCTAssertFalse(report.contains("lk_test_key"))
        XCTAssertFalse(report.contains("lk_test_secret"))
        XCTAssertFalse(report.contains("el_synthetic_secret_999"))
        XCTAssertFalse(report.contains("gsk_migrated_token_xyz"))
        XCTAssertFalse(report.contains("민감한 원문 텍스트"))

        let defaultsDump = UserDefaults.standard.dictionaryRepresentation().description
        XCTAssertFalse(defaultsDump.contains("lk_test_secret"))
        XCTAssertFalse(defaultsDump.contains("el_synthetic_secret_999"))
        XCTAssertFalse(defaultsDump.contains("gsk_migrated_token_xyz"))

        await app.settings.clearCredentialSlot(.livekit)
        XCTAssertEqual(app.settings.keychainStatus[.livekit], false)
        XCTAssertEqual(app.settings.keychainStatus[.elevenLabs], true)

        await app.settings.clearCredentialSlot(.elevenLabs)
        await app.settings.clearCredentialSlot(.groq)
        let remaining = try await app.credentialStore.load()
        XCTAssertTrue(remaining.isEmpty)
    }

    func testAXContextOptInDefaultOffAndProtectedAppLockout() throws {
        let app = makeApp(dataDir: try tempDir("ax"))
        XCTAssertFalse(app.idleHUDVisible)
        XCTAssertFalse(app.axCursorContextEnabled)
        XCTAssertTrue(app.axCursorContextAllowedBundleIDs.isEmpty)

        XCTAssertFalse(app.settings.addAXAllowedApp(InstalledAppCandidate(bundleID: "com.apple.Terminal", displayName: "Terminal")))
        XCTAssertFalse(app.settings.addAXAllowedApp(InstalledAppCandidate(bundleID: "com.1password.1password", displayName: "1Password")))
        XCTAssertFalse(app.settings.addAXAllowedApp(InstalledAppCandidate(bundleID: "com.googlecode.iterm2", displayName: "iTerm2")))
        XCTAssertTrue(app.axCursorContextAllowedBundleIDs.isEmpty)

        XCTAssertTrue(app.settings.addAXAllowedApp(InstalledAppCandidate(bundleID: "com.apple.TextEdit", displayName: "TextEdit")))
        XCTAssertTrue(app.axCursorContextAllowedBundleIDs.contains("com.apple.textedit"))

        app.settings.removeAXAllowedApp(bundleID: "com.apple.TextEdit")
        XCTAssertFalse(app.axCursorContextAllowedBundleIDs.contains("com.apple.textedit"))
    }

    func testStoragePurgeRecoveryStatsAndProductivityStatsReset() throws {
        let dir = try tempDir("storage")
        let syncDir = try tempDir("sync")
        let app = makeApp(dataDir: dir)
        app.settings.syncPath = syncDir.path

        let opID = UUID()
        _ = try writeRecoveryWAV(operationID: opID, in: app.recoveryStore)
        app.settings.refreshRecoveryStats()
        XCTAssertEqual(app.settings.recoveryEntryCount, 1)
        XCTAssertGreaterThan(app.settings.recoveryTotalBytes, 0)

        let removedWAVs = app.settings.purgeRecoveryAudioOnly()
        XCTAssertEqual(removedWAVs, 1)
        XCTAssertEqual(app.settings.recoveryEntryCount, 0)

        // Prepare v1 backup + sync orphan + recovery WAV for purgeDeletedNow test
        let v1Backup = dir.appendingPathComponent("library.v1-backup.json")
        try Data("{}".utf8).write(to: v1Backup)
        let remoteAssets = syncDir.appendingPathComponent("VoiceDraft/assets", isDirectory: true)
        try FileManager.default.createDirectory(at: remoteAssets, withIntermediateDirectories: true)
        let orphanRemoteAsset = remoteAssets.appendingPathComponent("asset-\(UUID().uuidString).wav")
        try Data("orphan".utf8).write(to: orphanRemoteAsset)
        _ = try writeRecoveryWAV(operationID: UUID(), in: app.recoveryStore)

        // Default unchecked: preserves v1 backup, remote orphan, and recovery WAVs
        XCTAssertFalse(app.settings.purgeIncludeBackupsAndSync)
        _ = app.settings.purgeDeletedNow(includeBackupsAndSync: false)
        XCTAssertTrue(FileManager.default.fileExists(atPath: v1Backup.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: orphanRemoteAsset.path))
        XCTAssertEqual(app.recoveryStore.listEntries().count, 1)

        // Opt-in checked: removes v1 backup, remote orphan, and recovery WAVs
        _ = app.settings.purgeDeletedNow(includeBackupsAndSync: true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: v1Backup.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphanRemoteAsset.path))
        XCTAssertEqual(app.recoveryStore.listEntries().count, 0)

        // Retention & Stats Reset
        let policy = RetentionPolicy(dictationWindow: .days90, clipboardWindow: .days7, clipboardMaxBytes: 500_000)
        app.settings.applyRetentionPolicy(policy)
        XCTAssertEqual(app.library.state.retention, policy)

        let devID = UUID()
        try app.library.update { state in
            state.stats.dailyByDevice[devID] = [
                "2026-12-10": DailyStats(dayKey: "2026-12-10", sessions: 3, words: 120, characters: 480, durationSeconds: 60)
            ]
            state.stats.recomputeFromBuckets()
        }
        XCTAssertEqual(app.library.state.stats.totalCharacters, 480)

        let resetTime = Date(timeIntervalSince1970: 1_800_000_000)
        app.settings.resetProductivityStats(now: resetTime)
        XCTAssertEqual(app.library.state.stats.totalCharacters, 0)
        XCTAssertEqual(app.library.state.stats.totalSessions, 0)
        XCTAssertEqual(app.library.state.stats.currentStreakDays, 0)
        XCTAssertEqual(app.library.state.stats.bestStreakDays, 0)
        XCTAssertEqual(app.library.state.stats.resetAt, resetTime)
    }

    func testAppDiscoveryFilterAndPersonalizationStoreActions() throws {
        let candidates = [
            InstalledAppCandidate(bundleID: "com.tinyspeck.slackmacgap", displayName: "Slack", isRunning: true),
            InstalledAppCandidate(bundleID: "com.apple.Terminal", displayName: "Terminal", protectedReason: .terminalApp),
            InstalledAppCandidate(bundleID: "com.apple.Notes", displayName: "Notes")
        ]
        let filtered = AppDiscoveryCatalog.filter(candidates, query: "sla", excludeBundleIDs: ["com.apple.Notes"])
        XCTAssertEqual(filtered.map(\.displayName), ["Slack"])
        XCTAssertFalse(AppDiscoveryCatalog.canOptInForAXContext(bundleID: "com.apple.Terminal"))
        XCTAssertTrue(AppDiscoveryCatalog.canOptInForAXContext(bundleID: "com.tinyspeck.slackmacgap"))

        let store = WorkspaceStore(directory: try tempDir("personalization"), memoryOnly: true)
        let profileA = WritingProfile(name: "A", instruction: "A 문체", isDefault: false)
        let profileB = WritingProfile(name: "B", instruction: "B 문체", isDefault: true)
        try store.update { state in
            state.profiles = [profileA, profileB]
            state.memories = [MemoryEntry(text: "메모리 1", enabled: true, cloudEgressAllowed: false)]
        }

        try PersonalizationStoreActions.setDefaultProfile(profileA.id, in: store)
        XCTAssertEqual(store.state.profiles.first(where: { $0.id == profileA.id })?.isDefault, true)
        XCTAssertEqual(store.state.profiles.first(where: { $0.id == profileB.id })?.isDefault, false)

        let snippet = try PersonalizationStoreActions.upsertSnippetNormalized(
            SnippetRule(trigger: "  계좌번호 안내. ", expansion: "국민 123"),
            in: store
        )
        XCTAssertEqual(snippet.normalizedTrigger, "계좌번호 안내")
        XCTAssertEqual(store.state.snippets.count, 1)

        _ = try PersonalizationStoreActions.bindAppStyleRule(
            bundleID: "com.tinyspeck.slackmacgap",
            appName: "Slack",
            preset: .casualWithEmoji,
            in: store
        )
        XCTAssertEqual(store.state.appStyles.first?.preset, .casualWithEmoji)

        let memID = try XCTUnwrap(store.state.memories.first?.id)
        try PersonalizationStoreActions.setMemoryCloudEgress(memID, allowed: true, in: store)
        XCTAssertEqual(store.state.memories.first?.cloudEgressAllowed, true)
    }

    func testRetryDocumentRecoveryUpdatesInPlaceAndEnforcesConfidentialLocalOnly() async throws {
        let sttRecorder = WaveBSTTCallRecorder()
        let app = makeApp(dataDir: try tempDir("retry"), sttRecorder: sttRecorder)

        // Case A: Cloud recovery for failed document
        let opA = UUID()
        let receiptA = try writeRecoveryWAV(operationID: opA, in: app.recoveryStore)
        var docA = LibraryDocument(
            kind: .dictation,
            title: "실패 문서 A",
            original: "",
            result: "",
            sttProvider: STTProviderID.elevenLabsScribe.rawValue,
            llmProvider: "",
            status: .error,
            confidentialLocalOnly: false,
            lastOperationID: opA
        )
        docA.language = "ko"
        try app.library.update { $0.documents.append(docA) }
        try app.recoveryStore.saveRetryRecord(RecoveryRetryRecord(
            receipt: receiptA,
            documentID: docA.id,
            providerID: STTProviderID.elevenLabsScribe.rawValue,
            language: "ko",
            confidentialLocalOnly: false,
            lastErrorCode: "network_timeout",
            ttlHours: 24
        ))

        let retriedA = await app.retryDocumentRecovery(documentID: docA.id)
        XCTAssertTrue(retriedA)
        let updatedA = try XCTUnwrap(app.library.state.documents.first(where: { $0.id == docA.id }))
        XCTAssertEqual(updatedA.status, .completed)
        XCTAssertEqual(updatedA.sttProvider, STTProviderID.elevenLabsScribe.rawValue)
        XCTAssertEqual(updatedA.original, "클라우드 복구 완료")
        XCTAssertEqual(updatedA.result, "정리됨: 클라우드 복구 완료")
        XCTAssertNil(updatedA.lastOperationID)
        XCTAssertNil(app.recoveryRecord(for: updatedA))
        XCTAssertEqual(app.recoveryStore.listEntries().count, 0)

        // Case B: Confidential document forces appleOnDevice + localOnlyRaw even when global confidentialLocalOnly is false
        // and even when the record originally named a cloud batch-capable provider.
        XCTAssertFalse(app.confidentialLocalOnly)
        let opB = UUID()
        let receiptB = try writeRecoveryWAV(operationID: opB, in: app.recoveryStore)
        let docB = LibraryDocument(
            kind: .dictation,
            title: "기밀 문서 B",
            original: "",
            result: "",
            sttProvider: STTProviderID.elevenLabsScribe.rawValue,
            llmProvider: "",
            status: .error,
            confidentialLocalOnly: true,
            lastOperationID: opB
        )
        try app.library.update { $0.documents.append(docB) }
        try app.recoveryStore.saveRetryRecord(RecoveryRetryRecord(
            receipt: receiptB,
            documentID: docB.id,
            providerID: STTProviderID.elevenLabsScribe.rawValue,
            language: "ko-KR",
            confidentialLocalOnly: true,
            lastErrorCode: "offline",
            ttlHours: 24
        ))

        let callsBeforeB = await sttRecorder.batchCalls.count
        let retriedB = await app.retryDocumentRecovery(documentID: docB.id)
        XCTAssertTrue(retriedB)

        let batchCalls = await sttRecorder.batchCalls
        let callsForB = Array(batchCalls.dropFirst(callsBeforeB))
        XCTAssertEqual(callsForB.map(\.0), [.appleOnDevice])

        let updatedB = try XCTUnwrap(app.library.state.documents.first(where: { $0.id == docB.id }))
        XCTAssertEqual(updatedB.status, .completed)
        XCTAssertTrue(updatedB.confidentialLocalOnly)
        XCTAssertEqual(updatedB.sttProvider, STTProviderID.appleOnDevice.rawValue)
        XCTAssertEqual(updatedB.llmProvider, LLMProviderID.localOnlyRaw.rawValue)
        XCTAssertEqual(updatedB.result, "로컬 복구 완료")
    }

    func testPreservedWorkspaceCoverageAndFixtureDataValidity() throws {
        let pages = Set(WorkspacePage.allCases)
        let expected: Set<WorkspacePage> = [
            .dictation, .history, .dictionary, .snippets, .commands,
            .meetings, .translation, .clipboard, .capture, .assistant, .memory, .settings
        ]
        XCTAssertEqual(pages, expected)
        XCTAssertEqual(WorkspacePage.snippets.title, "스니펫")
        XCTAssertEqual(WorkspacePage.memory.title, "문체와 메모리")

        let fixture = FixtureData.workspace
        try fixture.validate()
        XCTAssertFalse(fixture.snippets.isEmpty)
        XCTAssertFalse(fixture.appStyles.isEmpty)
        XCTAssertGreaterThan(fixture.stats.totalCharacters, 0)
    }
}
