import Carbon
import CryptoKit
import Foundation
import Security
import VoiceDraftCore
import XCTest
@testable import VoiceDraft

private struct QAAuditMockLLM: DictationPostProcessor, LLMProvider, @unchecked Sendable {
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
            text: rawTranscript,
            rawTranscript: rawTranscript,
            polishedCandidate: rawTranscript,
            providerID: .livekitGemma4
        )
    }

    func polish(text: String, mode: DictationMode, context: DictationContext, style: String) async throws -> String {
        text
    }

    func generate(task: String, input: String, images: [URL]) async throws -> String { "" }
}

private struct QAAuditMockSTT: STTProvider {
    let id: STTProviderID = .appleOnDevice
    let capabilities = STTProviderCapabilities(
        supportsStreaming: false, supportsBatch: true, supportsInterim: false,
        supportsExplicitFinalize: false, emitsSessionFinalized: false,
        fragmentJoinRule: .spaceSeparated, defaultLanguage: "ko-KR"
    )
    func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        throw STTProviderError.missingCredentials
    }
    func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> TranscriptionResult {
        TranscriptionResult(text: "", segments: [], language: config.language, duration: 0)
    }
}

private final class QAAuditAXBackend: AXInsertionBackend {
    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func readSelectedText(for target: AXTargetSnapshot) async -> String? { nil }
    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult { .rejected(.focusChanged) }
    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult { .unsupportedForTarget }
    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult { .unsupported }
}

private struct QAAuditKeyPoster: KeyEventPoster {
    func postCommandV(keyCode: CGKeyCode, toPid pid: pid_t) -> Bool { true }
    func postUnicodeString(_ text: String, toPid pid: pid_t) -> Bool { true }
}

private struct QAAuditKeyCodeResolver: PasteKeyCodeResolving {
    func commandVKeyCode() -> CGKeyCode { 9 }
}

private struct QAAuditPermissions: InsertionPermissionChecking {
    func isAccessibilityTrusted() -> Bool { true }
    func hasPostEventAccess() -> Bool { true }
    func isSecureInputEnabled() -> Bool { false }
}

private final class QAAuditCarbonBackend: CarbonHotKeyBackend {
    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? { nil }
    func removeHandler(_ handler: EventHandlerRef) {}
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? { nil }
    func unregisterHotKey(_ ref: EventHotKeyRef) {}
}

private final class QAAuditTapFactory: EventTapFactory, @unchecked Sendable {
    func createTap(mode: EventTapSubscriptionMode, handler: @escaping @Sendable (HotkeyEventInput) -> Bool) -> (any EventTapHandle)? { nil }
}

@MainActor
final class QACaptureAuditTests: XCTestCase {
    private func makeTempDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-P2B-\(name)-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func makeFixtureApp(dataDir: URL, keychainBackend: InMemoryKeychainBackend = InMemoryKeychainBackend()) -> AppModel {
        let store = KeychainStore(backend: keychainBackend, isFixtureProvider: { true })
        let env = AppModelEnvironment(
            isFixture: true,
            dataDirectory: dataDir,
            credentialStore: store,
            llmPostProcessorFactory: { _ in QAAuditMockLLM() },
            llmProviderFactory: { _ in QAAuditMockLLM() },
            sttProviderFactory: { _, _, _, _ in QAAuditMockSTT() },
            axBackend: QAAuditAXBackend(),
            keyPoster: QAAuditKeyPoster(),
            keyCodeResolver: QAAuditKeyCodeResolver(),
            insertionPermissions: QAAuditPermissions(),
            permissionProbe: {
                PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true)
            },
            eventTapFactory: QAAuditTapFactory(),
            carbonBackend: { QAAuditCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false
        )
        let app = AppModel(environment: env)
        addTeardownBlock {
            await MainActor.run { app.shutdown() }
        }
        return app
    }

    private func makeLiveTestApp(dataDir: URL, keychainBackend: InMemoryKeychainBackend) -> AppModel {
        let store = KeychainStore(backend: keychainBackend, isFixtureProvider: { false })
        let env = AppModelEnvironment(
            isFixture: false,
            dataDirectory: dataDir,
            credentialStore: store,
            llmPostProcessorFactory: { _ in QAAuditMockLLM() },
            llmProviderFactory: { _ in QAAuditMockLLM() },
            sttProviderFactory: { _, _, _, _ in QAAuditMockSTT() },
            axBackend: QAAuditAXBackend(),
            keyPoster: QAAuditKeyPoster(),
            keyCodeResolver: QAAuditKeyCodeResolver(),
            insertionPermissions: QAAuditPermissions(),
            permissionProbe: {
                PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true)
            },
            eventTapFactory: QAAuditTapFactory(),
            carbonBackend: { QAAuditCarbonBackend() },
            useSyntheticAudio: true,
            observeSystemDevicesAndActivation: false
        )
        let app = AppModel(environment: env)
        addTeardownBlock {
            await MainActor.run { app.shutdown() }
        }
        return app
    }

    func testHomeMetricStripPresentationPrioritizesKoreanCPMAndEstimatesSavedTime() {
        let devID = UUID()
        var stats = ProductivityStats()
        stats.recordSession(
            deviceID: devID,
            characters: 900,
            words: 180,
            durationSeconds: 120,
            at: Date(timeIntervalSince1970: 1_765_500_000)
        )
        let presentation = HomeMetricStripPresentation(stats: stats, documentCount: 7)
        XCTAssertEqual(presentation.tiles.count, 3)
        XCTAssertEqual(presentation.cpmValue, 450)
        XCTAssertEqual(presentation.wpmValue, 90)
        XCTAssertTrue(presentation.speedPrimaryText.contains("자/분"))
        XCTAssertTrue(presentation.speedSecondaryText.contains("WPM"))
        XCTAssertEqual(presentation.savedMinutes, 3)
        XCTAssertTrue(presentation.inlineSummaryText.contains("연속 1일"))
        XCTAssertTrue(presentation.inlineSummaryText.contains("약 3분 절약"))
    }

    func testSettingsControllerEncryptedBackupUsesWhenUnlockedKeychainAndRejectsWrongKeyFailClosed() async throws {
        let dir = try makeTempDir("vault-backup")
        let destRoot = try makeTempDir("vault-dest")
        let importDir = try makeTempDir("vault-import")
        let keychainBackend = InMemoryKeychainBackend()
        let app = makeLiveTestApp(dataDir: dir, keychainBackend: keychainBackend)

        let audioName = "asset-\(UUID().uuidString).wav"
        try Data("synthetic-audio".utf8).write(to: app.library.assets.appendingPathComponent(audioName))
        let devID = UUID()
        try app.library.update { state in
            var doc = LibraryDocument(
                kind: .dictation,
                title: "금고 백업 검증",
                original: "원본",
                result: "정리"
            )
            doc.audio = [AudioPart(asset: audioName, duration: 5.0)]
            state.documents = [doc]
            state.dictionaryCandidates = [
                DictionaryCandidate(operationID: UUID(), appBundleID: "com.apple.Notes", rawSpan: "로컬후보", polishedSpan: "로컬후보", replacement: "수정후보", occurrences: 2)
            ]
            state.stats.recordSession(deviceID: devID, characters: 360, words: 80, durationSeconds: 60)
        }

        let keyStore = try XCTUnwrap(app.credentialStore as? any VaultKeyStore)
        let vaultKey = try await keyStore.loadOrCreateVaultBackupKey()
        let stored = try XCTUnwrap(keychainBackend.storedItem(service: KeychainStore.service, account: KeychainStore.account))
        XCTAssertEqual(stored.accessibility, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertFalse(stored.synchronizable)

        let backupDir = try app.settings.exportBackup(to: destRoot, encrypted: true, vaultKey: vaultKey)
        XCTAssertTrue(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("library.vdvault").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("library.json").path))

        let targetBackend = InMemoryKeychainBackend()
        let targetApp = makeLiveTestApp(dataDir: importDir, keychainBackend: targetBackend)
        let wrongKey = VaultBackupCrypto.generateKeyData()
        XCTAssertThrowsError(try targetApp.settings.importBackup(from: backupDir, vaultKey: wrongKey)) { error in
            XCTAssertEqual(error as? VaultCryptoError, .authenticationFailed)
        }

        try targetApp.settings.importBackup(from: backupDir, vaultKey: vaultKey)
        XCTAssertEqual(targetApp.library.state.documents.count, 1)
        XCTAssertEqual(targetApp.library.state.documents.first?.title, "금고 백업 검증")
        XCTAssertTrue(targetApp.library.state.dictionaryCandidates.isEmpty)
        XCTAssertEqual(targetApp.library.state.stats.totalCharacters, 360)
        XCTAssertEqual(targetApp.library.state.stats.totalSessions, 1)
    }

    func testSettingsControllerImportBackupIsTransactionalFailClosed() async throws {
        let sourceDir = try makeTempDir("vault-src-tx")
        let destRoot = try makeTempDir("vault-dest-tx")
        let targetDir1 = try makeTempDir("vault-target1-tx")
        let targetDir2 = try makeTempDir("vault-target2-tx")

        let sourceApp = makeLiveTestApp(dataDir: sourceDir, keychainBackend: InMemoryKeychainBackend())
        let audioA = "asset-a-\(UUID().uuidString).wav"
        let audioB = "asset-b-\(UUID().uuidString).wav"
        try Data("audio-a".utf8).write(to: sourceApp.library.assets.appendingPathComponent(audioA))
        try Data("audio-b".utf8).write(to: sourceApp.library.assets.appendingPathComponent(audioB))

        try sourceApp.library.update { state in
            var doc = LibraryDocument(kind: .meeting, title: "트랜잭션 백업", original: "원문", result: "정리")
            doc.audio = [
                AudioPart(asset: audioA, duration: 3.0),
                AudioPart(asset: audioB, duration: 4.0)
            ]
            state.documents = [doc]
        }

        let keyStore = try XCTUnwrap(sourceApp.credentialStore as? any VaultKeyStore)
        let vaultKey = try await keyStore.loadOrCreateVaultBackupKey()
        let backupDir = try sourceApp.settings.exportBackup(to: destRoot, encrypted: true, vaultKey: vaultKey)

        // 1. Tamper second asset -> import throws authenticationFailed with ZERO assets copied or state changed.
        let encryptedBURL = backupDir.appendingPathComponent("assets/\(audioB).vdvault")
        let validB = try Data(contentsOf: encryptedBURL)
        var tamperedB = validB
        tamperedB[tamperedB.count - 2] ^= 0xFF
        try tamperedB.write(to: encryptedBURL)

        let targetApp1 = makeLiveTestApp(dataDir: targetDir1, keychainBackend: InMemoryKeychainBackend())
        XCTAssertThrowsError(try targetApp1.settings.importBackup(from: backupDir, vaultKey: vaultKey)) { error in
            XCTAssertEqual(error as? VaultCryptoError, .authenticationFailed)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: targetApp1.library.assets.path), [])
        XCTAssertTrue(targetApp1.library.state.documents.isEmpty)

        // Restore valid asset B, then verify corrupt target store (loadError != nil) blocks BEFORE copying assets.
        try validB.write(to: encryptedBURL)
        try Data("corrupted-json".utf8).write(to: targetDir2.appendingPathComponent("library.json"))
        let targetApp2 = makeLiveTestApp(dataDir: targetDir2, keychainBackend: InMemoryKeychainBackend())
        XCTAssertNotNil(targetApp2.library.loadError)
        XCTAssertThrowsError(try targetApp2.settings.importBackup(from: backupDir, vaultKey: vaultKey)) { error in
            XCTAssertEqual(error as? WorkspaceError, .storageUnavailable)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: targetApp2.library.assets.path), [])

        // Clean target succeeds atomically with both assets.
        try targetApp1.settings.importBackup(from: backupDir, vaultKey: vaultKey)
        XCTAssertEqual(Set(try FileManager.default.contentsOfDirectory(atPath: targetApp1.library.assets.path)), [audioA, audioB])
        XCTAssertEqual(targetApp1.library.state.documents.count, 1)
    }

    func testEphemeralTLSHttpsLoopbackPinAndZeroKeychainModification() async throws {
        let keychainDB = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Keychains/login.keychain-db")
        let beforeHash: Data? = FileManager.default.fileExists(atPath: keychainDB.path)
            ? try Data(SHA256.hash(data: Data(contentsOf: keychainDB)))
            : nil

        let identity = try EphemeralLANShareTLSIdentity.create(
            commonName: "localhost",
            additionalIPv4Addresses: ["127.0.0.1"],
            lifetime: 600
        )
        let server = try LANShare(
            text: "TLS+PIN 공유 검증 <script>",
            loopbackOnly: true,
            enabled: true,
            requirePIN: true,
            tlsMode: .ephemeralIdentity(identity.tlsOptions)
        )
        defer { server.stop() }
        let url = try await server.start()
        XCTAssertEqual(url.scheme, "https")
        let pin = try XCTUnwrap(server.oneTimePIN)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let pinnedSession = URLSession(configuration: config, delegate: identity.makePinnedURLSessionDelegate(), delegateQueue: nil)
        defer { pinnedSession.invalidateAndCancel() }

        // Missing PIN -> 401
        let (_, missingResp) = try await pinnedSession.data(from: url)
        XCTAssertEqual((missingResp as? HTTPURLResponse)?.statusCode, 401)

        // Valid one-time PIN -> 200 with HTML-escaped script
        var authedReq = URLRequest(url: url)
        authedReq.setValue(pin, forHTTPHeaderField: "X-VoiceDraft-PIN")
        let (body, okResp) = try await pinnedSession.data(for: authedReq)
        XCTAssertEqual((okResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue(String(decoding: body, as: UTF8.self).contains("&lt;script&gt;"))

        // Replay -> 410 Gone
        let (_, replayResp) = try await pinnedSession.data(for: authedReq)
        XCTAssertEqual((replayResp as? HTTPURLResponse)?.statusCode, 410)

        // Wrong path -> 404
        var wrongComponents = URLComponents(url: url, resolvingAgainstBaseURL: false)!
        wrongComponents.path = "/wrong"
        let (_, missingPathResp) = try await pinnedSession.data(from: wrongComponents.url!)
        XCTAssertEqual((missingPathResp as? HTTPURLResponse)?.statusCode, 404)

        // Mismatched certificate pinning rejects TLS connection.
        let otherIdentity = try EphemeralLANShareTLSIdentity.create(commonName: "localhost")
        let unpinnedSession = URLSession(configuration: config, delegate: otherIdentity.makePinnedURLSessionDelegate(), delegateQueue: nil)
        defer { unpinnedSession.invalidateAndCancel() }
        do {
            _ = try await unpinnedSession.data(from: url)
            XCTFail("Expected mismatched certificate pinning to fail")
        } catch {
            // Expected TLS/cancelled rejection.
        }

        server.stop()
        if let beforeHash {
            let afterHash = try Data(SHA256.hash(data: Data(contentsOf: keychainDB)))
            XCTAssertEqual(beforeHash, afterHash, "Login Keychain must remain byte-for-byte unchanged")
        }
    }

    func testThemeContrastRatiosMeetWCAGAA() {
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.textOnNavy, over: .navy), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.hudErrorAccent, over: .navy), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.hudErrorText, over: .navy), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.muted, over: .white), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.mutedOnInset, over: .surface), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.accentBlueWCAG, over: .white), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.error, over: .errorSurface), 4.5)

        // Dark Mode & Increase Contrast pairs.
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.textOnNavy, over: .darkCard), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.darkMutedText, over: .darkCard), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.darkMutedText, over: .darkSurface), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.hudErrorAccent, over: .darkCard), 4.5)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.highContrastMutedLight, over: .white), 7.0)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.highContrastMutedLight, over: .surface), 7.0)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.highContrastDividerLight, over: .white), 3.0)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.highContrastDividerLight, over: .surface), 3.0)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.highContrastBorderDark, over: .navy), 3.0)
        let blendedTranslucentHUD = Theme.alphaBlend(.navy, alpha: 0.88, over: .selected)
        XCTAssertGreaterThanOrEqual(Theme.contrastRatio(.textOnNavy, over: blendedTranslucentHUD), 4.5)
    }

    private func snapshotPersistentDomains(_ domainNames: [String]) throws -> [String: Data?] {
        var result: [String: Data?] = [:]
        for name in domainNames {
            if let domain = UserDefaults.standard.persistentDomain(forName: name) {
                let data = try PropertyListSerialization.data(fromPropertyList: domain, format: .xml, options: 0)
                result[name] = data
            } else {
                result[name] = .some(nil)
            }
        }
        return result
    }

    func testOffscreenElevenScreenCaptureDoesNotMutateUserDefaultsOrKeychain() async throws {
        let dataDir = try makeTempDir("qa-data")
        let captureDir = try makeTempDir("qa-capture")
        let backend = InMemoryKeychainBackend()
        let app = makeFixtureApp(dataDir: dataDir, keychainBackend: backend)

        let trackedDomains = Array(Set([
            Bundle.main.bundleIdentifier,
            ProcessInfo.processInfo.processName,
            "local.voicedraft.macos"
        ].compactMap { $0 })).sorted()
        let domainsBefore = try snapshotPersistentDomains(trackedDomains)

        let trackedKeys = [
            "onboardingComplete", "confidentialLocalOnly", "lanShareEnabled",
            "encryptBackups", "selectedSTTProvider", "selectedLLMProvider",
            "deviceID", "syncPath", "syncClipboard", "autoSync"
        ]
        let defaultsBefore: [String: Any?] = Dictionary(
            uniqueKeysWithValues: trackedKeys.map { ($0, UserDefaults.standard.object(forKey: $0)) }
        )

        let captured = try await FixtureCapture.captureAllElevenScreensOffscreen(app: app, directory: captureDir)
        XCTAssertEqual(Set(captured.keys), Set(FixtureCapture.allScreenIDs))
        for screenID in FixtureCapture.allScreenIDs {
            let urls = try XCTUnwrap(captured[screenID], "Missing captures for \(screenID)")
            XCTAssertFalse(urls.isEmpty, "Expected non-empty captures for \(screenID)")
            for url in urls {
                let data = try Data(contentsOf: url)
                XCTAssertGreaterThan(data.count, 1000, "Capture PNG \(url.lastPathComponent) is unexpectedly small")
            }
        }

        let counts = backend.counts()
        XCTAssertEqual(counts.reads, 0)
        XCTAssertEqual(counts.writes, 0)
        XCTAssertEqual(counts.deletes, 0)

        for key in trackedKeys {
            let after = UserDefaults.standard.object(forKey: key) as? NSObject
            let before = defaultsBefore[key] as? NSObject
            XCTAssertEqual(before, after, "Fixture capture mutated UserDefaults key \(key)")
        }

        let domainsAfter = try snapshotPersistentDomains(trackedDomains)
        for name in trackedDomains {
            XCTAssertEqual(
                domainsBefore[name] ?? nil,
                domainsAfter[name] ?? nil,
                "Fixture capture mutated persistent UserDefaults domain \(name)"
            )
        }
    }

    func testAccessibilityMatrixAllElevenScreensAndKeyboardVoiceOverAudit() async throws {
        let dataDir = try makeTempDir("qa-a11y-data")
        let captureDir = try makeTempDir("qa-a11y-capture")
        let backend = InMemoryKeychainBackend()
        let app = makeFixtureApp(dataDir: dataDir, keychainBackend: backend)

        let trackedDomains = Array(Set([
            Bundle.main.bundleIdentifier,
            ProcessInfo.processInfo.processName,
            "local.voicedraft.macos"
        ].compactMap { $0 })).sorted()
        let domainsBefore = try snapshotPersistentDomains(trackedDomains)

        let records = try await FixtureCapture.captureAccessibilityMatrixOffscreen(app: app, directory: captureDir)

        for condition in FixtureCapture.AccessibilityCondition.allCases {
            let matching = records.filter { $0.condition == condition.rawValue && $0.titleVerified }
            XCTAssertEqual(
                Set(matching.map(\.screenID)),
                Set(FixtureCapture.allScreenIDs),
                "Missing 11-screen coverage for condition \(condition.rawValue)"
            )
        }

        for record in records {
            XCTAssertTrue(record.titleVerified, "OCR title failed on \(record.file)")
            XCTAssertEqual(record.accessibilityAudit.negativeGeometryViews, 0, "Negative geometry on \(record.file)")
            XCTAssertEqual(record.accessibilityAudit.clippedSingleLineLabels, 0, "Clipped single-line label on \(record.file)")
            XCTAssertEqual(record.accessibilityAudit.unlabeledInteractiveControls, 0, "Unlabeled interactive control on \(record.file)")
            XCTAssertFalse(record.accessibilityAudit.pixelDigestSHA256.isEmpty)

            if ["dictation", "settings", "onboarding", "snippets", "dictionary", "commands", "history", "capture", "result_popup"].contains(record.page) {
                XCTAssertGreaterThan(record.accessibilityAudit.keyboardFocusableControls, 0, "Expected keyboard focusable controls on \(record.file)")
            }
            if ["dictation", "settings", "snippets", "dictionary", "commands", "history", "capture", "result_popup"].contains(record.page) {
                XCTAssertGreaterThan(record.accessibilityAudit.voiceOverLabeledElements, 0, "Expected AppKit VoiceOver labeled elements on \(record.file)")
            }
        }

        func record(page: String, condition: FixtureCapture.AccessibilityCondition) -> FixtureCapture.Record? {
            records.first { $0.page == page && $0.condition == condition.rawValue }
        }

        // Dark appearance adaptation checks (overlays adapt to darkAqua; workspace enforces DEC-008 aqua).
        for overlay in ["hud", "result_popup", "menu_bar_tray", "subtitles"] {
            let darkRec = try XCTUnwrap(record(page: overlay, condition: .dark))
            XCTAssertEqual(darkRec.appearance, NSAppearance.Name.darkAqua.rawValue, "Expected darkAqua on \(overlay)")
        }
        for page in ["dictation", "settings", "onboarding", "snippets", "dictionary", "commands", "history"] {
            let darkRec = try XCTUnwrap(record(page: page, condition: .dark))
            XCTAssertEqual(darkRec.appearance, NSAppearance.Name.aqua.rawValue, "Expected DEC-008 per-window aqua on \(page)")
        }

        // High-contrast requested appearance & environment flag checks (effectiveAppearance reflects OS Increase Contrast setting).
        let hcHUD = try XCTUnwrap(record(page: "hud", condition: .increaseContrast))
        XCTAssertEqual(hcHUD.requestedAppearance, NSAppearance.Name.accessibilityHighContrastDarkAqua.rawValue)
        XCTAssertTrue(hcHUD.increasedContrastApplied)
        for lightPage in ["dictation", "result_popup", "settings", "onboarding", "snippets", "dictionary", "commands", "history", "menu_bar_tray", "subtitles", "capture"] {
            let hcRec = try XCTUnwrap(record(page: lightPage, condition: .increaseContrast))
            XCTAssertEqual(hcRec.requestedAppearance, NSAppearance.Name.accessibilityHighContrastAqua.rawValue)
            XCTAssertTrue(hcRec.increasedContrastApplied)
        }
        for rtPage in ["dictation", "hud", "result_popup", "settings", "onboarding", "snippets", "dictionary", "commands", "history", "menu_bar_tray", "subtitles", "capture"] {
            let rtRec = try XCTUnwrap(record(page: rtPage, condition: .reduceTransparency))
            XCTAssertTrue(rtRec.reduceTransparencyApplied)
        }

        // Pixel digest comparisons prove visual differentiation (not just metadata/same-mode copies).
        for adaptivePage in ["result_popup", "menu_bar_tray", "subtitles"] {
            let std = try XCTUnwrap(record(page: adaptivePage, condition: .standard))
            let dark = try XCTUnwrap(record(page: adaptivePage, condition: .dark))
            XCTAssertNotEqual(std.accessibilityAudit.pixelDigestSHA256, dark.accessibilityAudit.pixelDigestSHA256, "Expected distinct dark mode pixels for \(adaptivePage)")
        }
        for page in ["dictation", "hud", "result_popup", "settings", "onboarding", "snippets", "dictionary", "commands", "history", "menu_bar_tray", "subtitles", "capture"] {
            let std = try XCTUnwrap(record(page: page, condition: .standard))
            let hc = try XCTUnwrap(record(page: page, condition: .increaseContrast))
            XCTAssertNotEqual(std.accessibilityAudit.pixelDigestSHA256, hc.accessibilityAudit.pixelDigestSHA256, "Expected distinct increase_contrast pixels for \(page)")
        }
        for translucentPage in ["hud", "result_popup", "menu_bar_tray", "subtitles"] {
            let std = try XCTUnwrap(record(page: translucentPage, condition: .standard))
            let rt = try XCTUnwrap(record(page: translucentPage, condition: .reduceTransparency))
            XCTAssertNotEqual(std.accessibilityAudit.pixelDigestSHA256, rt.accessibilityAudit.pixelDigestSHA256, "Expected distinct reduce_transparency pixels for \(translucentPage)")
        }

        // VoiceOver & Keyboard shortcut affordances.
        XCTAssertEqual(ResultPopupPanelController.closeButtonTitle(isKeyFocused: true), "닫기 (ESC)")
        XCTAssertEqual(ResultPopupPanelController.closeButtonTitle(isKeyFocused: false), "닫기 (⌃⌥⎋)")
        XCTAssertFalse(DictationHUDPanelController.honestZeroInterimKoreanNotice.isEmpty)

        // Zero Keychain or persistent UserDefaults domain mutation.
        let counts = backend.counts()
        XCTAssertEqual(counts.reads, 0)
        XCTAssertEqual(counts.writes, 0)
        XCTAssertEqual(counts.deletes, 0)
        let domainsAfter = try snapshotPersistentDomains(trackedDomains)
        for name in trackedDomains {
            XCTAssertEqual(domainsBefore[name] ?? nil, domainsAfter[name] ?? nil)
        }
    }
}
