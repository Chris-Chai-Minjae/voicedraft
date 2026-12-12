import Foundation
import SwiftUI
import VoiceDraftCore
import XCTest
import os
@testable import VoiceDraft

private actor LocalOllamaTransport: HTTPDataTransport {
    struct Call: Sendable {
        let request: URLRequest
        let hasAXContext: Bool?
    }

    private(set) var calls: [Call] = []
    var reply = "주민번호 [RRN_1] 확인했습니다."

    func setReply(_ text: String) { reply = text }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        calls.append(Call(request: request, hasAXContext: CloudRequestPolicy.current?.hasAXContext))
        let url = try XCTUnwrap(request.url)
        let response = try XCTUnwrap(HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil))
        if url.path == "/api/tags" {
            return (Data(#"{"models":[{"name":"qwen3:8b","model":"qwen3:8b"},{"name":"gemma3:4b","model":"gemma3:4b"}]}"#.utf8), response)
        }
        let content = String(decoding: try JSONEncoder().encode(["text": reply]), as: UTF8.self)
        let envelope = ["choices": [["message": ["content": content]]]]
        return (try JSONEncoder().encode(envelope), response)
    }
}

private actor DelayedCloudTransport: HTTPDataTransport, WebSocketTransport, WebSocketSession {
    private(set) var uploads = 0
    private(set) var cancelled = false
    private(set) var audioFrames = 0
    private(set) var streamGate: CloudEgressGate?
    private var handshake = false

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        uploads += 1
        cancelled = false
        do { try await Task.sleep(for: .milliseconds(350)) }
        catch {
            cancelled = Task.isCancelled
            throw error
        }
        throw STTProviderError.transportDropped
    }

    func connect(request: URLRequest) async throws -> any WebSocketSession {
        streamGate = CloudRequestPolicy.current?.cloudGate
        return self
    }

    func send(_ message: WebSocketMessage) async throws {
        if case .text(let json) = message, json.contains("input_audio") {
            audioFrames += 1
            // Keep the first frame in flight so the actual LiveKit adapter queues the rest.
            try await Task.sleep(for: .milliseconds(350))
        }
    }

    func receive() async throws -> WebSocketMessage {
        if !handshake {
            handshake = true
            return .text(#"{"type":"session.created"}"#)
        }
        try await Task.sleep(for: .seconds(5))
        throw STTProviderError.transportDropped
    }
    func sendPing() async throws {}
    func close(code: Int, reason: String?) async {}
}

@MainActor
final class LocalQwen3OllamaIntegrationTests: XCTestCase {
    private let transport = LocalOllamaTransport()
    private let sttCalls = OSAllocatedUnfairLock(initialState: [STTProviderID]())
    private let cloud = P1LLMCallRecorder()
    private let ax = P1AXBackend()
    private let keychain = InMemoryKeychainBackend()
    private let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Local-\(UUID())")
    private let raw = "주민번호 900101-1234567 확인했습니다"
    private let localKeys = ["ollamaModelName", "ollamaBaseURL", "ollamaAllowNonLoopback", "qwen3ModelPreset"]

    private func makeApp(
        fixture: Bool = false, missing: Bool = false, appleFails: Bool = false,
        delayed: DelayedCloudTransport? = nil
    ) throws -> AppModel {
        let keys = localKeys + [
            "confidentialLocalOnly", "localRecognition", "selectedSTTProvider", "selectedLLMProvider",
            "axCursorContextEnabled", "axCursorContextAllowedBundleIDs", "autoInsert", "inputPolicy",
            "localStatsDeviceID", "deviceID", "maskKoreanRRNBeforeCloudLLM"
        ]
        let snapshot = try PropertyListSerialization.data(
            fromPropertyList: UserDefaults.standard.dictionaryRepresentation().filter { keys.contains($0.key) },
            format: .binary, options: 0
        )
        for key in keys { UserDefaults.standard.removeObject(forKey: key) }
        let root = self.root
        addTeardownBlock {
            let saved = try PropertyListSerialization.propertyList(from: snapshot, format: nil) as? [String: Any]
            for key in keys { UserDefaults.standard.set(saved?[key], forKey: key) }
            try? FileManager.default.removeItem(at: root)
        }
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let manager = Qwen3ModelManager(cacheDirectory: root.appendingPathComponent("models"))
        let cloud = self.cloud
        var environment = AppModelEnvironment(
            isFixture: fixture,
            dataDirectory: root,
            credentialStore: KeychainStore(backend: keychain),
            llmPostProcessorFactory: { _ in cloud },
            llmProviderFactory: { _ in cloud },
            sttProviderFactory: { [sttCalls, raw] id, credentials, _, _ in
                if let delayed, id == .elevenLabsScribe {
                    return ElevenLabsSTTAdapter(credentialStore: credentials, httpTransport: delayed)
                }
                if let delayed, id == .livekitDeepgram {
                    return LiveKitSTTAdapter(credentialStore: credentials, transport: delayed)
                }
                if id == .qwen3LocalMLX {
                    return Qwen3LocalSTTProvider { url, config in
                        sttCalls.withLock { $0.append(id) }
                        if missing {
                            let real = Qwen3LocalSTTProvider(manager: manager) { .qwen3ASR17B8Bit }
                            return try await real.transcribeBatch(wavURL: url, config: config)
                        }
                        return TranscriptionResult(text: raw, segments: [], language: "ko", duration: 0.1)
                    }
                }
                if id.isCloudProvider { XCTFail("Unexpected cloud STT factory: \(id)") }
                return LocalSpeechSTTProvider { _, _ in
                    sttCalls.withLock { $0.append(id) }
                    if appleFails { throw STTProviderError.emptyTranscript }
                    return TranscriptionResult(text: "Apple 전사", segments: [], language: "ko", duration: 0.1)
                }
            },
            axBackend: ax, axSurroundingBackend: ax,
            pasteboardFactory: { _ in P1PasteFactory() },
            keyPoster: P1KeyPoster(), keyCodeResolver: P1KeyCodeResolver(),
            insertionPermissions: P1Permissions(),
            permissionProbe: {
                PermissionSnapshot(microphone: .granted, accessibility: .granted, inputMonitoring: .notNeededCarbonOnly, postEventAccess: true)
            },
            eventTapFactory: P1TapFactory(), carbonBackend: { P1CarbonBackend() },
            useSyntheticAudio: true, observeSystemDevicesAndActivation: false, presentFloatingPanels: false
        )
        environment.ollamaTransport = transport
        let app = AppModel(environment: environment, qwen3ModelManager: manager)
        addTeardownBlock { await MainActor.run { app.shutdown() } }
        return app
    }

    private func waitForPhase(_ app: AppModel, _ phases: [AppModel.Phase]) async throws {
        let deadline = ContinuousClock.now + .seconds(4)
        while !phases.contains(app.phase) && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(20))
        }
        XCTAssertTrue(phases.contains(app.phase), "phase=\(app.phase), error=\(app.errorMessage ?? "-")")
    }

    private func finishRecording(_ app: AppModel) async throws {
        try await waitForPhase(app, [.recording])
        app.dictationAudioEngine.enqueueSyntheticSamples([Float](repeating: 0.25, count: 3200))
        try await Task.sleep(for: .milliseconds(50))
        app.stop()
        try await waitForPhase(app, [.idle, .resultPopup])
    }

    private func assertNoCloudCalls() async {
        let polish = await cloud.polishCalls
        let generate = await cloud.generateCalls
        XCTAssertTrue(polish.isEmpty)
        XCTAssertTrue(generate.isEmpty)
        XCTAssertEqual(keychain.counts().reads, 0)
        XCTAssertEqual(keychain.counts().writes, 0)
    }

    func testKeylessDictationAppliesLocalStyleAndMasksRRNWithoutAX() async throws {
        let app = try makeApp()
        XCTAssertEqual(app.qwen3ModelPreset, .qwen3ASR17B8Bit)
        XCTAssertEqual(app.ollamaModelName, "qwen3:8b")
        XCTAssertEqual(app.ollamaBaseURL, "http://127.0.0.1:11434")
        XCTAssertFalse(app.ollamaAllowNonLoopback)
        app.confidentialLocalOnly = true
        app.selectedSTTProvider = .qwen3LocalMLX
        app.selectedLLMProvider = .ollamaLocal
        app.autoInsert = true
        app.inputPolicy = .accessibility
        app.axCursorContextEnabled = true
        app.axCursorContextAllowedBundleIDs = ["com.apple.Notes"]
        app.maskKoreanRRNBeforeCloudLLM = false
        try app.library.upsertAppStyle(AppStyleRule(bundleID: "com.apple.Notes", appName: "Notes", preset: .formalBusiness))
        XCTAssertTrue(app.menuStatusSummary.contains("Qwen3-ASR 로컬 (MLX)"))
        XCTAssertTrue(app.menuStatusSummary.contains("Ollama (로컬)"))

        app.begin(fromShortcut: true)
        try await finishRecording(app)
        XCTAssertEqual(sttCalls.withLock { $0 }, [.qwen3LocalMLX])
        XCTAssertEqual(app.result, raw + ".")
        let doc = try XCTUnwrap(app.library.state.documents.last)
        XCTAssertTrue(doc.confidentialLocalOnly)
        XCTAssertEqual(doc.sttProvider, STTProviderID.qwen3LocalMLX.rawValue)
        XCTAssertEqual(doc.llmProvider, LLMProviderID.ollamaLocal.rawValue)
        let calls = await transport.calls
        XCTAssertEqual(calls.map { $0.request.httpMethod }, ["GET", "POST"])
        XCTAssertEqual(calls.first?.request.url?.path, "/api/tags")
        let call = try XCTUnwrap(calls.last)
        XCTAssertEqual(call.request.url?.absoluteString, "http://127.0.0.1:11434/v1/chat/completions")
        XCTAssertNil(call.request.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(call.hasAXContext, false)
        let reads = await ax.surroundingReadCount
        XCTAssertEqual(reads, 0)
        let body = String(decoding: try XCTUnwrap(call.request.httpBody), as: UTF8.self)
        XCTAssertTrue(body.contains(StylePreset.formalBusiness.defaultInstruction))
        XCTAssertTrue(body.contains("[RRN_1]"))
        XCTAssertFalse(body.contains("900101-1234567"))
        XCTAssertFalse(body.contains("앞 커서 문맥"))
        await assertNoCloudCalls()
    }

    func testMissingModelMapsErrorAndFallsBackWithoutInstallingForFileAndRecording() async throws {
        let app = try makeApp(missing: true)
        app.selectedSTTProvider = .qwen3LocalMLX
        XCTAssertTrue(app.isEffectiveLocalOnly)
        let url = root.appendingPathComponent("missing.wav")
        let factory = AppModelEnvironment.defaultSTTProviderFactory(manager: app.qwen3ModelManager, preset: .qwen3ASR17B8Bit)
        let provider = factory(.qwen3LocalMLX, app.credentialStore, app.sttHealthRegistry, "")
        do {
            _ = try await provider.transcribeBatch(wavURL: url, config: STTConfig())
            XCTFail("Missing model must fail immediately")
        } catch let error as STTProviderError {
            XCTAssertEqual(error, .localModelNotInstalled(Qwen3ModelPreset.qwen3ASR17B8Bit.repoID))
        }
        do {
            _ = try await provider.startStream(config: STTConfig())
            XCTFail("Batch only")
        } catch let error as STTProviderError {
            XCTAssertEqual(error, .streamingUnsupported)
        }
        let result = try await app.transcribe(url, context: DictationContext())
        XCTAssertEqual(result.text, "Apple 전사")
        app.begin(fromShortcut: false)
        try await finishRecording(app)
        XCTAssertEqual(app.library.state.documents.last?.sttProvider, STTProviderID.appleOnDevice.rawValue)
        XCTAssertEqual(sttCalls.withLock { $0 }, [.qwen3LocalMLX, .appleOnDevice, .qwen3LocalMLX, .appleOnDevice])
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("models").path))
        await assertNoCloudCalls()
    }

    func testRemoteOptInCannotOverrideSessionOrDocumentPrivacy() async throws {
        let app = try makeApp()
        app.selectedLLMProvider = .ollamaLocal
        app.ollamaBaseURL = "http://192.168.1.50:11434"
        app.ollamaAllowNonLoopback = true
        let existing = app.makeOllamaClient()
        await assertBlocked(app, documentLocal: true)
        app.confidentialLocalOnly = true
        XCTAssertEqual(app.effectiveLLMProvider, .localOnlyRaw)
        let outcome = await app.runPostProcessing(rawText: raw, mode: .natural, effectiveLocalOnly: true)
        XCTAssertEqual(outcome.text, raw)
        XCTAssertEqual(outcome.providerID, .localOnlyRaw)
        await assertBlocked(app)
        do {
            _ = try await existing.listInstalledModels()
            XCTFail("Client must recheck policy")
        } catch let error as LLMProviderError {
            XCTAssertEqual(error, .localOnlyBlocked)
        }
        await app.settings.testOllamaConnection()
        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)
        XCTAssertTrue(app.settings.ollamaTags.isEmpty)
        await assertNoCloudCalls()
    }

    private func assertBlocked(_ app: AppModel, documentLocal: Bool = false, images: [URL] = []) async {
        do {
            _ = try await app.studio.generate("요약", input: raw, images: images, documentConfidentialLocalOnly: documentLocal)
            XCTFail("Expected local-only block")
        } catch let error as LLMProviderError {
            XCTAssertEqual(error, .localOnlyBlocked)
        } catch { XCTFail("Unexpected error \(error)") }
    }

    func testLocalStudioAllowsTextButBlocksImagesAndRejectsChangedNumbers() async throws {
        let app = try makeApp()
        app.selectedLLMProvider = .ollamaLocal
        await transport.setReply("요약 결과")
        let answer = try await app.studio.generate("요약", input: "내용", documentConfidentialLocalOnly: true)
        XCTAssertEqual(answer, "요약 결과")
        app.selectedSTTProvider = .qwen3LocalMLX
        let local = try await app.studio.generate("요약", input: "내용")
        XCTAssertEqual(local, "요약 결과")
        await assertBlocked(app, images: [root.appendingPathComponent("private.png")])
        await transport.setReply("금액은 200원입니다.")
        let outcome = await app.runPostProcessing(rawText: "금액은 100원입니다.", mode: .natural, effectiveLocalOnly: true)
        XCTAssertTrue(outcome.usedFallback)
        XCTAssertEqual(outcome.text, "금액은 100원입니다.")
        app.mode = .verbatim
        XCTAssertEqual(app.effectiveLLMProvider, .none)
        app.selectedLLMProvider = .livekitGemma4
        await assertBlocked(app)
        let calls = await transport.calls
        XCTAssertEqual(calls.map { $0.request.httpMethod }, ["GET", "POST", "GET", "POST", "GET", "POST"])
        await assertNoCloudCalls()
    }

    func testLocalOnboardingAndConnectionTestFetchInstalledTags() async throws {
        let app = try makeApp()
        let onboarding = OnboardingViewModel(app: app, observeActivation: false, systemShortcutsProvider: { [] })
        onboarding.selectPrivacyChoice(.localOnly)
        XCTAssertTrue(app.isEffectiveLocalOnly)
        XCTAssertEqual(app.effectiveSTTProvider, .qwen3LocalMLX)
        XCTAssertEqual(app.effectiveLLMProvider, .localOnlyRaw)
        await app.settings.refreshQwen3Status()
        XCTAssertFalse(app.settings.qwen3Installed)
        await app.settings.testOllamaConnection()
        XCTAssertEqual(app.settings.ollamaTags, ["qwen3:8b", "gemma3:4b"])
        XCTAssertFalse(app.settings.ollamaTesting)
        let calls = await transport.calls
        XCTAssertEqual(calls.map { $0.request.url?.absoluteString }, ["http://127.0.0.1:11434/api/tags"])
        XCTAssertEqual(calls.first?.request.httpMethod, "GET")
        onboarding.selectPrivacyChoice(.cloudZDR)
        XCTAssertFalse(app.isEffectiveLocalOnly)
        XCTAssertEqual(app.selectedSTTProvider, .livekitDeepgram)
        await assertNoCloudCalls()
    }

    func testModeSelectionPublishesOutsideViewUpdate() async throws {
        let app = try makeApp(fixture: true)
        let view = NSHostingView(rootView: ContentView(model: app))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1100, height: 800),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = view
        defer { window.contentView = nil }
        view.layoutSubtreeIfNeeded()
        try await Task.sleep(for: .milliseconds(120))
        func segmented(_ node: NSView) -> NSSegmentedControl? {
            if let control = node as? NSSegmentedControl { return control }
            return node.subviews.lazy.compactMap { segmented($0) }.first
        }
        let control = try XCTUnwrap(segmented(view))
        for (index, expected) in DictationMode.allCases.enumerated() {
            let before = app.mode
            control.selectedSegment = index
            XCTAssertTrue(control.sendAction(control.action, to: control.target))
            XCTAssertEqual(app.mode, before)
            try await Task.sleep(for: .milliseconds(50))
            XCTAssertEqual(app.mode, expected)
        }
    }

    func testFixtureBlocksDirectPostProcessingAndGeneration() async throws {
        let app = try makeApp(fixture: true)
        app.selectedLLMProvider = .ollamaLocal
        for local in [false, true] {
            let out = await app.runPostProcessing(rawText: raw, mode: .natural, effectiveLocalOnly: local)
            XCTAssertEqual(out.providerID, .localOnlyRaw)
            XCTAssertEqual(out.text, raw)
            await assertBlocked(app, documentLocal: local)
        }
        do {
            _ = try await app.makeOllamaClient().listInstalledModels()
            XCTFail("Fixture must block even the model list")
        } catch let error as LLMProviderError { XCTAssertEqual(error, .localOnlyBlocked) }
        XCTAssertEqual(app.makeLLMProvider().id, .localOnlyRaw)
        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)
        await assertNoCloudCalls()
    }

    func testFixtureDoesNotPersistOrUseNetwork() async throws {
        let app = try makeApp(fixture: true)
        let onboarding = OnboardingViewModel(app: app, observeActivation: false, systemShortcutsProvider: { [] })
        onboarding.selectPrivacyChoice(.localOnly)
        app.ollamaBaseURL = "http://localhost:1234"
        app.ollamaModelName = "other"
        app.ollamaAllowNonLoopback = true
        app.qwen3ModelPreset = .qwen3ASR06B8Bit
        await app.settings.testOllamaConnection()
        await app.settings.downloadSelectedQwen3Model()
        XCTAssertFalse(app.settings.qwen3Downloading)
        XCTAssertTrue(app.settings.qwen3StatusMessage.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("models").path))
        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)
        for key in localKeys { XCTAssertNil(UserDefaults.standard.object(forKey: key), key) }
        await assertNoCloudCalls()
    }

    func testForcedLocalUsesInstalledPresetAndAllowsExplicitApple() async throws {
        let app = try makeApp()
        app.confidentialLocalOnly = true
        XCTAssertEqual(app.effectiveSTTProvider, .appleOnDevice)
        let model = root.appendingPathComponent("models/mlx-audio/mlx-community_Qwen3-ASR-1.7B-8bit")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: model.appendingPathComponent("config.json"))
        try Data([1]).write(to: model.appendingPathComponent("model.safetensors"))
        await app.settings.refreshQwen3Status()
        XCTAssertEqual(app.settings.qwen3InstalledBytes, 3)
        XCTAssertEqual(app.effectiveSTTProvider, .qwen3LocalMLX)
        app.selectedSTTProvider = .appleOnDevice
        XCTAssertEqual(app.effectiveSTTProvider, .appleOnDevice)
        app.localOnlyBinding.wrappedValue = false
        XCTAssertFalse(app.isEffectiveLocalOnly)
        _ = try await app.transcribe(root.appendingPathComponent("import.wav"), context: DictationContext(), forceLocalOnly: true)
        XCTAssertEqual(sttCalls.withLock { $0 }, [.qwen3LocalMLX])
        await app.settings.unloadQwen3Model()
        await app.settings.deleteSelectedQwen3Model()
        XCTAssertFalse(app.settings.qwen3Installed)
        XCTAssertEqual(app.settings.qwen3InstalledBytes, 0)
        await assertNoCloudCalls()
    }

    func testHistoryRecoverySwitchesEditorOwnershipAndPreservesConfidentialSource() async throws {
        let app = try makeApp()
        app.selectedLLMProvider = .ollamaLocal
        app.ollamaBaseURL = "http://example.invalid"
        app.ollamaAllowNonLoopback = true
        let op = UUID()
        let writer = try app.recoveryStore.beginWriter(operationID: op)
        try writer.appendPCM16LE(Data(repeating: 32, count: 6400))
        let receipt = try writer.finish()
        let a = LibraryDocument(kind: .dictation, title: "A", original: "공개", result: "공개.")
        let b = LibraryDocument(kind: .dictation, title: "B", sttProvider: STTProviderID.qwen3LocalMLX.rawValue,
                                status: .error, confidentialLocalOnly: true, lastOperationID: op)
        try app.library.update { $0.documents += [a, b] }
        try app.recoveryStore.saveRetryRecord(RecoveryRetryRecord(
            receipt: receipt, documentID: b.id, providerID: b.sttProvider, language: "ko",
            confidentialLocalOnly: true, lastErrorCode: nil, ttlHours: 24
        ))
        app.currentDocumentID = a.id
        app.rawTranscript = a.original
        let retried = await app.retryDocumentRecovery(documentID: b.id)
        XCTAssertTrue(retried)
        XCTAssertEqual(app.currentDocumentID, b.id)
        XCTAssertEqual(app.rawTranscript, raw)
        app.mode = .natural
        app.refineCurrent()
        try await waitForPhase(app, [.idle])
        app.result = "기밀 편집"
        app.saveEdits()
        XCTAssertEqual(app.library.state.documents.first { $0.id == b.id }?.result, "기밀 편집")
        // A stale or explicitly released document cannot declassify the text already in the editor.
        try app.library.editDocument(b.id) { $0.setLocalOnlyFromUser(false) }
        app.editRawTranscript(raw + " 수정")
        app.refineCurrent()
        try await waitForPhase(app, [.idle])
        XCTAssertTrue(app.library.state.documents.first { $0.id == b.id }?.confidentialLocalOnly == true)
        app.currentDocumentID = a.id
        app.refineCurrent()
        try await waitForPhase(app, [.idle])
        app.saveEdits()
        XCTAssertEqual(app.library.state.documents.first { $0.id == a.id }, a)
        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)
        await assertNoCloudCalls()
    }

    func testLocalEditsToExistingTextStayLockedAfterGlobalOptOut() async throws {
        let app = try makeApp()
        app.selectedLLMProvider = .ollamaLocal
        app.ollamaBaseURL = "http://example.invalid"
        app.ollamaAllowNonLoopback = true
        app.mode = .natural
        for saveFirst in [false, true] {
            var doc = LibraryDocument(kind: .dictation, title: "일반", original: "기존 문장")
            if saveFirst { doc.setLocalOnlyFromUser(false) }
            try app.library.update { $0.documents.append(doc) }
            app.loadEditor(documentID: doc.id, original: doc.original, output: "", localOnly: false)
            app.localOnlyBinding.wrappedValue = true
            let edit = saveFirst ? "교체한 기밀 문장" : doc.original + "에 추가한 기밀 문장"
            app.editRawTranscript(edit)
            app.localOnlyBinding.wrappedValue = false
            XCTAssertFalse(app.isEffectiveLocalOnly)
            if saveFirst {
                app.saveEdits()
                XCTAssertTrue(app.library.state.documents.first { $0.id == doc.id }?.confidentialLocalOnly == true)
            }
            app.refineCurrent()
            try await waitForPhase(app, [.idle])
            let saved = try XCTUnwrap(app.library.state.documents.first { $0.id == doc.id })
            XCTAssertTrue(saved.confidentialLocalOnly)
            XCTAssertEqual(saved.original, edit)
        }
        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)
        await assertNoCloudCalls()
    }

    func testUnchangedEditorDoesNotRelockExplicitlyReleasedDocument() throws {
        let app = try makeApp()
        var doc = LibraryDocument(kind: .dictation, title: "해제", original: "원문", sttProvider: STTProviderID.appleOnDevice.rawValue)
        doc.setLocalOnlyFromUser(false)
        try app.library.update { $0.documents.append(doc) }
        app.loadEditor(documentID: doc.id, original: doc.original, output: "", localOnly: false)
        app.localOnlyBinding.wrappedValue = true
        app.editRawTranscript(doc.original)
        app.localOnlyBinding.wrappedValue = false
        app.saveEdits()
        XCTAssertFalse(try XCTUnwrap(app.library.state.documents.first { $0.id == doc.id }).requiresLocalOnly)
    }

    func testLocalProviderWithLegacyFalseRequiresExplicitRelease() async throws {
        let app = try makeApp()
        for provider in [STTProviderID.appleOnDevice, .qwen3LocalMLX] {
            let doc = LibraryDocument(kind: .dictation, title: "비공개", original: raw, sttProvider: provider.rawValue)
            try app.library.update { $0.documents.append(doc) }
            XCTAssertFalse(app.studio.allowsCloudDocumentActions(for: doc))
            await app.studio.rerun(doc)
            app.currentDocumentID = doc.id
            app.rawTranscript = raw
            app.refineCurrent()
            try await waitForPhase(app, [.idle])
            let locked = try XCTUnwrap(app.library.state.documents.first { $0.id == doc.id })
            XCTAssertTrue(locked.confidentialLocalOnly)
            XCTAssertEqual(locked.result, raw)
            var released = locked
            released.setLocalOnlyFromUser(false)
            var decoded = try JSONDecoder().decode(LibraryDocument.self, from: JSONEncoder().encode(released))
            XCTAssertTrue(app.studio.allowsCloudDocumentActions(for: decoded))
            decoded.confidentialLocalOnly = true
            decoded.confidentialLocalOnly = false
            XCTAssertTrue(decoded.requiresLocalOnly)
        }
        await assertNoCloudCalls()
    }

    func testFailedLocalDictationAndPendingRecoveryRemainOnDevice() async throws {
        let app = try makeApp(missing: true, appleFails: true)
        app.selectedSTTProvider = .qwen3LocalMLX
        app.begin(fromShortcut: false)
        try await finishRecording(app)
        let doc = try XCTUnwrap(app.library.state.documents.last)
        XCTAssertTrue(doc.confidentialLocalOnly)
        XCTAssertNotEqual(doc.status, .completed)
        XCTAssertEqual(app.recoveryRecord(for: doc)?.confidentialLocalOnly, true)
        app.selectedSTTProvider = .elevenLabsScribe
        app.confidentialLocalOnly = false
        app.recoverPendingAudio()
        try await waitForPhase(app, [.idle])
        let disk = try WorkspaceStore.decode(Data(contentsOf: app.library.file))
        XCTAssertEqual(disk.documents.count, 1)
        XCTAssertEqual(disk.documents.first?.id, doc.id)
        XCTAssertEqual(disk.documents.first?.confidentialLocalOnly, true)
        XCTAssertEqual(try app.recoveryStore.loadRetryRecords().first?.confidentialLocalOnly, true)
        XCTAssertEqual(sttCalls.withLock { $0 }, [.qwen3LocalMLX, .appleOnDevice, .qwen3LocalMLX, .appleOnDevice])
        await assertNoCloudCalls()
    }

    func testLocalSwitchCancelsStudioGeneration() async throws {
        let app = try makeApp()
        let delayed = DelayedCloudTransport()
        app.studio.llmGenerateOverride = { _, _, _ in
            _ = try await delayed.send(URLRequest(url: URL(fileURLWithPath: "/synthetic")))
            return "late"
        }
        let generation = Task { try await app.studio.generate("요약", input: "테스트") }
        let deadline = ContinuousClock.now + .seconds(3)
        while await delayed.uploads == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        app.confidentialLocalOnly = true
        app.confidentialLocalOnly = false
        do {
            _ = try await generation.value
            XCTFail("Expected local-only block")
        } catch let error as LLMProviderError { XCTAssertEqual(error, .localOnlyBlocked) }
        let cancelled = await delayed.cancelled
        XCTAssertTrue(cancelled)
    }

    func testFailedLocalHistoryRetryPersistsBothLocksBeforeGlobalOptOut() async throws {
        let app = try makeApp(missing: true, appleFails: true)
        let op = UUID()
        let writer = try app.recoveryStore.beginWriter(operationID: op)
        try writer.appendPCM16LE(Data(repeating: 32, count: 6400))
        let receipt = try writer.finish()
        let doc = LibraryDocument(kind: .dictation, title: "복구 실패", sttProvider: STTProviderID.elevenLabsScribe.rawValue,
                                  status: .error, lastOperationID: op)
        try app.library.update { $0.documents.append(doc) }
        try app.recoveryStore.saveRetryRecord(RecoveryRetryRecord(
            receipt: receipt, documentID: doc.id, providerID: doc.sttProvider, language: "ko",
            confidentialLocalOnly: false, lastErrorCode: nil, ttlHours: 24
        ))
        app.selectedSTTProvider = .qwen3LocalMLX
        let first = await app.retryDocumentRecovery(documentID: doc.id)
        XCTAssertFalse(first)
        let disk = try WorkspaceStore.decode(Data(contentsOf: app.library.file))
        XCTAssertEqual(disk.documents.first { $0.id == doc.id }?.confidentialLocalOnly, true)
        let record = try XCTUnwrap(app.recoveryStore.loadRetryRecords().first)
        XCTAssertTrue(record.confidentialLocalOnly)
        XCTAssertEqual(record.attemptCount, 1)
        app.selectedSTTProvider = .elevenLabsScribe
        app.confidentialLocalOnly = false
        let second = await app.retryDocumentRecovery(documentID: doc.id)
        XCTAssertFalse(second)
        XCTAssertEqual(sttCalls.withLock { $0 }, [.qwen3LocalMLX, .appleOnDevice, .qwen3LocalMLX, .appleOnDevice])
        await assertNoCloudCalls()
    }

    func testSwitchToLocalCancelsMeetingAndFileUploadsAndLocksFailedRetries() async throws {
        let delayed = DelayedCloudTransport()
        let app = try makeApp(appleFails: true, delayed: delayed)
        try await app.credentialStore.save(BYOKCredentials(elevenLabsAPIKey: "synthetic-test"))
        app.selectedSTTProvider = .elevenLabsScribe
        for (index, source) in ["mic", "file"].enumerated() {
            var doc = LibraryDocument(kind: .meeting, title: source)
            let asset = try app.library.saveAsset(Data(repeating: 1, count: 4096), extension: "wav")
            doc.audio = [AudioPart(asset: asset, duration: 0.1, source: source)]
            try app.library.update { $0.documents.append(doc) }
            let rerun = Task { await app.studio.rerun(doc) }
            let deadline = ContinuousClock.now + .seconds(3)
            while await delayed.uploads == index && ContinuousClock.now < deadline {
                try await Task.sleep(for: .milliseconds(5))
            }
            XCTAssertTrue(app.studio.busy)
            XCTAssertEqual(app.phase, .idle)
            app.confidentialLocalOnly = true
            let disk = try WorkspaceStore.decode(Data(contentsOf: app.library.file))
            XCTAssertEqual(disk.documents.first { $0.id == doc.id }?.confidentialLocalOnly, true)
            app.confidentialLocalOnly = false
            await rerun.value
            let cancelled = await delayed.cancelled
            XCTAssertTrue(cancelled)
            XCTAssertNotNil(app.library.state.documents.first { $0.id == doc.id }?.audio.first?.error)
            await app.studio.rerun(doc) // stale caller snapshot cannot downgrade the live document
            let uploads = await delayed.uploads
            XCTAssertEqual(uploads, index + 1)
        }
        XCTAssertEqual(sttCalls.withLock { $0 }, Array(repeating: STTProviderID.appleOnDevice, count: 4))
    }

    func testLocalSwitchClosesLiveKitGateBeforeQueuedAudioCanDrain() async throws {
        let delayed = DelayedCloudTransport()
        let app = try makeApp(delayed: delayed)
        try await app.credentialStore.save(BYOKCredentials(livekitURL: "wss://voicedraft.livekit.cloud",
                                                           livekitAPIKey: "synthetic", livekitAPISecret: "synthetic"))
        app.selectedSTTProvider = .livekitDeepgram
        app.begin(fromShortcut: false)
        try await waitForPhase(app, [.recording])
        app.dictationAudioEngine.enqueueSyntheticSamples([Float](repeating: 0.25, count: 8000))
        let deadline = ContinuousClock.now + .seconds(3)
        while await delayed.audioFrames == 0 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        let pending = await delayed.audioFrames
        XCTAssertEqual(pending, 1)
        let gate = await delayed.streamGate
        XCTAssertEqual(gate?.isAllowed, true)
        app.confidentialLocalOnly = true
        XCTAssertEqual(gate?.isAllowed, false)
        app.confidentialLocalOnly = false
        try await Task.sleep(for: .milliseconds(400))
        let after = await delayed.audioFrames
        XCTAssertEqual(after, pending)
        app.cancel()
    }

    func testQwenRecoveryStaysLocalWithLegacyFlagsOff() async throws {
        let app = try makeApp()
        XCTAssertFalse(app.isEffectiveLocalOnly)
        app.selectedLLMProvider = .ollamaLocal
        for retryHistory in [true, false] {
            let op = UUID()
            let writer = try app.recoveryStore.beginWriter(operationID: op)
            try writer.appendPCM16LE(Data(repeating: 32, count: 6400))
            let receipt = try writer.finish()
            let doc = LibraryDocument(
                kind: .dictation, title: "복구", original: "", result: "",
                sttProvider: (retryHistory ? STTProviderID.qwen3LocalMLX : .livekitDeepgram).rawValue,
                status: .error, confidentialLocalOnly: false, lastOperationID: op
            )
            try app.library.update { $0.documents.append(doc) }
            try app.recoveryStore.saveRetryRecord(RecoveryRetryRecord(
                receipt: receipt, documentID: doc.id,
                providerID: (retryHistory ? STTProviderID.livekitDeepgram : .qwen3LocalMLX).rawValue,
                language: "ko", confidentialLocalOnly: false, lastErrorCode: nil, ttlHours: 24
            ))
            if retryHistory {
                let retried = await app.retryDocumentRecovery(documentID: doc.id)
                XCTAssertTrue(retried)
            } else {
                app.restorePendingRecoveryFromDisk()
                app.recoverPendingAudio()
                try await waitForPhase(app, [.idle, .resultPopup])
            }
            let updated = try XCTUnwrap(app.library.state.documents.first { $0.id == doc.id })
            XCTAssertTrue(updated.confidentialLocalOnly)
            XCTAssertEqual(updated.sttProvider, STTProviderID.qwen3LocalMLX.rawValue)
            XCTAssertEqual(updated.llmProvider, LLMProviderID.ollamaLocal.rawValue)
            XCTAssertEqual(updated.result, raw + ".")
        }
        XCTAssertEqual(sttCalls.withLock { $0 }, [.qwen3LocalMLX, .qwen3LocalMLX])
        await assertNoCloudCalls()
    }

    func testChangingToCloudMidRecordingKeepsQwenAndBlocksRemoteOllama() async throws {
        let app = try makeApp()
        app.ollamaAllowNonLoopback = true
        app.ollamaBaseURL = "http://192.168.1.50:11434"
        app.selectedLLMProvider = .ollamaLocal
        app.selectedSTTProvider = .qwen3LocalMLX
        app.begin(fromShortcut: false)
        try await waitForPhase(app, [.recording])
        app.selectedSTTProvider = .livekitDeepgram
        XCTAssertFalse(app.isEffectiveLocalOnly)
        XCTAssertTrue(app.currentSessionConfidentialLocalOnly())
        await assertBlocked(app)
        try await finishRecording(app)
        XCTAssertEqual(sttCalls.withLock { $0 }, [.qwen3LocalMLX])
        let doc = try XCTUnwrap(app.library.state.documents.last)
        XCTAssertTrue(doc.confidentialLocalOnly)
        XCTAssertEqual(doc.sttProvider, STTProviderID.qwen3LocalMLX.rawValue)
        XCTAssertEqual(doc.llmProvider, LLMProviderID.localOnlyRaw.rawValue)
        let calls = await transport.calls
        XCTAssertTrue(calls.isEmpty)
        await assertNoCloudCalls()
    }

    func testConfidentialMeetingSummaryAndQuestionStayOnLoopback() async throws {
        let app = try makeApp()
        let doc = LibraryDocument(kind: .meeting, title: "로컬 회의", original: "회의 내용", confidentialLocalOnly: true)
        try app.library.update { $0.documents.append(doc) }
        app.selectedLLMProvider = .ollamaLocal
        XCTAssertFalse(app.studio.allowsCloudDocumentActions(for: doc))
        XCTAssertTrue(app.studio.allowsTextDocumentActions(for: doc))
        await transport.setReply("회의 요약")
        await app.studio.summarize(doc.id)
        await transport.setReply("로컬 답변")
        await app.studio.ask(doc.id, question: "무슨 내용인가요?")
        let saved = try XCTUnwrap(app.library.state.documents.first { $0.id == doc.id })
        XCTAssertEqual(saved.summary, "회의 요약")
        XCTAssertEqual(saved.chat.last?.text, "로컬 답변")
        XCTAssertTrue(saved.confidentialLocalOnly)
        let calls = await transport.calls
        XCTAssertEqual(calls.map { $0.request.httpMethod }, ["GET", "POST", "GET", "POST"])
        XCTAssertTrue(calls.allSatisfy { $0.request.url?.host == "127.0.0.1" })
        await assertNoCloudCalls()
    }

    func testStudioRerunAndVoiceCommandUseLoopbackOnly() async throws {
        let app = try makeApp()
        app.selectedLLMProvider = .ollamaLocal
        let doc = LibraryDocument(kind: .dictation, title: "재처리", original: raw, result: "", confidentialLocalOnly: true)
        try app.library.update { $0.documents.append(doc) }
        await app.studio.rerun(doc)
        let updated = try XCTUnwrap(app.library.state.documents.first { $0.id == doc.id })
        XCTAssertEqual(updated.result, raw + ".")
        XCTAssertEqual(updated.llmProvider, LLMProviderID.ollamaLocal.rawValue)
        XCTAssertTrue(updated.confidentialLocalOnly)

        app.selectedSTTProvider = .qwen3LocalMLX
        await transport.setReply("명령 처리 완료")
        let command = VoiceCommand(title: "정리", instruction: "요약", executionMode: .mode2VoicePlusSelection, outputTarget: .forceResultPopup)
        app.beginVoiceCommand(command, selectedText: "회의록", target: nil)
        try await finishRecording(app)
        XCTAssertEqual(app.result, "명령 처리 완료")
        XCTAssertEqual(app.library.state.documents.last?.llmProvider, LLMProviderID.ollamaLocal.rawValue)
        XCTAssertEqual(app.library.state.documents.last?.confidentialLocalOnly, true)
        let calls = await transport.calls
        XCTAssertEqual(calls.map { $0.request.httpMethod }, ["GET", "POST", "GET", "POST"])
        XCTAssertTrue(calls.allSatisfy { $0.request.url?.host == "127.0.0.1" })
        await assertNoCloudCalls()
    }
}
