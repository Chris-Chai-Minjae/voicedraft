import AppKit
import SwiftUI
import VoiceDraftCore

@MainActor final class StudioModel: ObservableObject {
    unowned let app: AppModel
    var store: WorkspaceStore { app.library }
    @Published var busy = false
    @Published var errorMessage: String?
    @Published var progress = ""
    @Published var profileID = AppPreferences.string("profileID") ?? "" {
        didSet { if !app.isFixture { UserDefaults.standard.set(profileID, forKey: "profileID") } }
    }
    @Published var recordingID: UUID?
    @Published var lastDocumentID: UUID?
    @Published var translatedText = ""
    @Published var liveText = ""
    @Published var targetLanguage = "한국어"
    @Published var source: CaptureSource = .both
    @Published var includeVideo = false
    @Published var shareURL = ""
    @Published var sharePIN = ""
    @Published var shareFingerprint = ""
    @Published private(set) var recoveryID: UUID?
    let capture = MediaCapture()
    lazy var clipboard = ClipboardModel(store: store, fixture: app.isFixture)
    lazy var screen = ScreenTools(store: store)
    let subtitles = SubtitlePanel()
    lazy var meetings = MeetingContext(fixture: app.isFixture)
    lazy var updates = UpdateController(fixture: app.isFixture)
    private let speakers = DiarizationService()
    private var operation: Task<Void, Never>?
    private var consumer: Task<Void, Never>?
    private var transcriber: Task<Void, Never>?
    private var pending: AsyncStream<AudioPart>.Continuation?
    private var continuation: AsyncStream<CapturedChunk>.Continuation?
    private var sharing: LANShare?
    private var shareDeadline: Task<Void, Never>?
    private var movieOperation: Task<Void, Error>?
    private var generation = UUID()
    private var operationDocumentID: UUID?
    private var operationLocalOnly = false
    private var translating = false
    @Published private(set) var isFinalizing = false
    static let finalizationStatus = "녹음을 저장하고 남은 전사를 처리하고 있어요"
    var llmGenerateOverride: (@Sendable (_ task: String, _ input: String, _ images: [URL]) async throws -> String)?

    func setFixtureFinalizing(_ value: Bool) {
        guard app.isFixture else { return }
        isFinalizing = value
    }

    init(app: AppModel) { self.app = app }
    var ai: CodexPolisher { CodexPolisher(configuration: app.codex) }
    var style: String {
        let profile = store.state.profiles.first { $0.id.uuidString == profileID }?.instruction ?? ""
        let hint = app.selectedLLMProvider == .codexCLI ? store.memoryHint : store.cloudMemoryHint
        return [profile.isEmpty ? "" : "문체 지침: " + profile, hint.isEmpty ? "" : "개인 메모(관련 있을 때만): " + hint]
            .filter { !$0.isEmpty }
            .joined(separator: "\n")
    }
    func allowsCloudDocumentActions(for document: LibraryDocument) -> Bool {
        !(document.requiresLocalOnly || app.isEffectiveLocalOnly)
    }

    func allowsTextDocumentActions(for document: LibraryDocument) -> Bool {
        allowsCloudDocumentActions(for: document) || app.canUseLocalOllama
    }

    func generate(
        _ task: String,
        input: String,
        images: [URL] = [],
        documentConfidentialLocalOnly: Bool = false
    ) async throws -> String {
        try Task.checkCancellation()
        guard !app.isFixture else { throw LLMProviderError.localOnlyBlocked }
        if documentConfidentialLocalOnly || (busy && operationLocalOnly) || app.currentSessionConfidentialLocalOnly() {
            guard images.isEmpty, app.canUseLocalOllama else { throw LLMProviderError.localOnlyBlocked }
            return try await app.makeOllamaClient(forceLoopback: true).generate(task: task, input: input)
        }
        return try await app.withCancellableCloudRequest { [self] in
            let generated: String
            if app.selectedLLMProvider == .ollamaLocal {
                generated = try await app.makeOllamaClient().generate(task: task, input: input, images: images)
            } else if let llmGenerateOverride {
                generated = try await llmGenerateOverride(task, input, images)
            } else if images.isEmpty, app.selectedLLMProvider == .livekitGemma4 {
                generated = try await app.makeLLMProvider().generate(task: task, input: input, images: [])
            } else {
                generated = try await ai.generate(task: task, input: input, images: images)
            }
            return generated
        }
    }
    private func document(_ id: UUID) throws -> LibraryDocument {
        guard let value = store.state.documents.first(where: { $0.id == id }) else { throw WorkspaceError.emptyInput }
        return value
    }
    func enforceLocalOnly() {
        operationLocalOnly = true
        do {
            try app.requireLocalOnly(documentID: recordingID ?? operationDocumentID)
        } catch {
            errorMessage = ErrorSanitizer.userMessage(for: error)
        }
    }

    private func perform(_ label: String, documentID: UUID? = nil, _ body: @escaping @MainActor () async throws -> Void) async {
        guard !busy, !app.busy, !app.isFixture else { return }
        operationDocumentID = documentID
        operationLocalOnly = app.isEffectiveLocalOnly
        busy = true; errorMessage = nil; progress = label
        let id = UUID(); generation = id
        do {
            if let documentID, try document(documentID).requiresLocalOnly || operationLocalOnly {
                try app.requireLocalOnly(documentID: documentID)
            }
        } catch {
            operationDocumentID = nil
            operationLocalOnly = false
            busy = false; progress = ""; errorMessage = ErrorSanitizer.userMessage(for: error)
            return
        }
        let task = Task { @MainActor in
            do {
                try Task.checkCancellation()
                try await body()
                try Task.checkCancellation()
            } catch is CancellationError { }
            catch { if id == self.generation { self.errorMessage = ErrorSanitizer.userMessage(for: error) } }
            if id == self.generation {
                self.operationDocumentID = nil
                self.operationLocalOnly = false
                self.busy = false; self.progress = ""; self.operation = nil
            }
        }
        operation = task
        await task.value
    }
    func rerun(_ document: LibraryDocument) async {
        await perform("전사·문장을 다시 처리하고 있어요", documentID: document.id) { [self] in
            let initialLive = try self.document(document.id)
            let initialConfidential = document.requiresLocalOnly || initialLive.requiresLocalOnly || app.isEffectiveLocalOnly
            if initialConfidential && initialLive.kind == .translation && !app.canUseLocalOllama {
                throw LLMProviderError.localOnlyBlocked
            }
            if initialLive.original.isEmpty || initialLive.audio.contains(where: { (!$0.transcribed || $0.error != nil) && !$0.master }) {
                let parts = initialLive.audio.filter { !$0.master && (!$0.transcribed || $0.error != nil) }
                if parts.isEmpty, let master = initialLive.audio.first(where: { $0.master && $0.source != "video" }) {
                    let chunks = try await AudioFiles.split(store.assetURL(master.asset))
                    defer { cleanupImports(chunks) }
                    for chunk in chunks {
                        let latestConfidential = (try? self.document(document.id).requiresLocalOnly) ?? initialConfidential
                        try await accept(
                            chunk,
                            document: document.id,
                            translate: initialLive.kind == .translation,
                            target: initialLive.translationTarget,
                            forceLocalOnly: latestConfidential || initialConfidential
                        )
                    }
                } else {
                    for part in parts {
                        let latestConfidential = (try? self.document(document.id).requiresLocalOnly) ?? initialConfidential
                        try await transcribe(
                            part,
                            document: document.id,
                            translate: initialLive.kind == .translation,
                            target: initialLive.translationTarget,
                            forceLocalOnly: latestConfidential || initialConfidential
                        )
                    }
                }
            }
            let current = try self.document(document.id)
            let docConfidential = initialConfidential || current.requiresLocalOnly || app.isEffectiveLocalOnly
            if current.kind == .dictation {
                let corrected = TextProcessing.applyingDictionary(current.transcript, terms: store.state.terms)
                if app.effectiveLLMProvider == .ollamaLocal && (!docConfidential || app.canUseLocalOllama) {
                    let outcome = await app.runPostProcessing(
                        rawText: corrected, mode: .natural, effectiveLocalOnly: docConfidential,
                        documentBundleID: current.appBundleID
                    )
                    try Task.checkCancellation()
                    let live = try self.document(document.id)
                    let local = docConfidential || app.isEffectiveLocalOnly || live.requiresLocalOnly
                    try store.editDocument(document.id) {
                        let discard = local && !docConfidential
                        $0.result = discard ? corrected : outcome.text
                        $0.llmProvider = discard ? LLMProviderID.localOnlyRaw.rawValue : outcome.providerID.rawValue
                        $0.confidentialLocalOnly = local
                    }
                } else if docConfidential || app.effectiveLLMProvider == .none || app.effectiveLLMProvider == .localOnlyRaw {
                    try store.editDocument(document.id) {
                        $0.result = corrected
                        if docConfidential {
                            $0.confidentialLocalOnly = true
                            $0.llmProvider = LLMProviderID.localOnlyRaw.rawValue
                        }
                    }
                } else {
                    let hasBundleScope = !current.appBundleID.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    let context = store.dictationContext(
                        language: app.inputLanguage,
                        excluding: document.id,
                        includeRecentText: app.recentDictationContextEnabled && hasBundleScope,
                        appBundleID: hasBundleScope ? current.appBundleID : nil
                    )
                    var didBecomeConfidential = docConfidential
                    let polishedText: String
                    do {
                        polishedText = try await app.withCancellableCloudRequest { [self] in
                            try await app.makeLLMProvider().polish(
                                text: corrected,
                                mode: .natural,
                                context: context,
                                style: style
                            )
                        }
                    } catch let error as LLMProviderError where error == .localOnlyBlocked {
                        didBecomeConfidential = true
                        polishedText = corrected
                    } catch let error as STTProviderError where error == .localOnlyBlocked {
                        didBecomeConfidential = true
                        polishedText = corrected
                    }
                    if app.isEffectiveLocalOnly || ((try? self.document(document.id).requiresLocalOnly) ?? false) {
                        didBecomeConfidential = true
                    }
                    try Task.checkCancellation()
                    try store.editDocument(document.id) {
                        $0.result = didBecomeConfidential ? corrected : polishedText
                        if didBecomeConfidential {
                            $0.confidentialLocalOnly = true
                            $0.llmProvider = LLMProviderID.localOnlyRaw.rawValue
                        }
                    }
                }
            }
            lastDocumentID = document.id
        }
    }
    func summarize(_ id: UUID) async {
        await perform("회의 내용을 요약하고 있어요", documentID: id) { [self] in
            let doc = try document(id)
            guard allowsTextDocumentActions(for: doc) else {
                throw LLMProviderError.localOnlyBlocked
            }
            var localOnly = doc.requiresLocalOnly || app.isEffectiveLocalOnly
            let chunks = TextProcessing.chunks(doc.transcript)
            guard !chunks.isEmpty else { throw WorkspaceError.emptyInput }
            var summaries: [String] = []
            for (index, chunk) in chunks.enumerated() {
                progress = "요약 \(index + 1)/\(chunks.count)"
                let liveDoc = try document(id)
                localOnly = localOnly || liveDoc.requiresLocalOnly || app.isEffectiveLocalOnly
                guard !localOnly || app.canUseLocalOllama else { throw LLMProviderError.localOnlyBlocked }
                let isolated = try StudioPromptIsolation.build(
                    kind: .summarizeMeeting,
                    payload: StudioUntrustedPayload(content: chunk)
                )
                summaries.append(try await generate(
                    isolated.trustedTask,
                    input: isolated.untrustedJSONInput,
                    documentConfidentialLocalOnly: localOnly
                ))
            }
            while summaries.joined(separator: "\n").count > 18000 && summaries.count > 1 {
                var reduced: [String] = []
                for chunk in TextProcessing.chunks(summaries.joined(separator: "\n"), maxCharacters: 12000) {
                    let liveDoc = try document(id)
                    localOnly = localOnly || liveDoc.requiresLocalOnly || app.isEffectiveLocalOnly
                    guard !localOnly || app.canUseLocalOllama else { throw LLMProviderError.localOnlyBlocked }
                    let isolated = try StudioPromptIsolation.build(
                        kind: .compressSummary,
                        payload: StudioUntrustedPayload(content: chunk)
                    )
                    reduced.append(try await generate(
                        isolated.trustedTask,
                        input: isolated.untrustedJSONInput,
                        documentConfidentialLocalOnly: localOnly
                    ))
                }
                if reduced.joined().count >= summaries.joined().count { throw StudioError.summaryTooLong }
                summaries = reduced
            }
            let final: String
            if summaries.count == 1 {
                final = summaries[0]
            } else {
                let liveDoc = try document(id)
                localOnly = localOnly || liveDoc.requiresLocalOnly || app.isEffectiveLocalOnly
                guard !localOnly || app.canUseLocalOllama else { throw LLMProviderError.localOnlyBlocked }
                let isolated = try StudioPromptIsolation.build(
                    kind: .mergeSummaries,
                    payload: StudioUntrustedPayload(content: summaries.joined(separator: "\n\n"))
                )
                final = try await generate(
                    isolated.trustedTask,
                    input: isolated.untrustedJSONInput,
                    documentConfidentialLocalOnly: localOnly
                )
            }
            try Task.checkCancellation()
            try store.editDocument(id) {
                $0.summary = final
                if localOnly { $0.confidentialLocalOnly = true }
            }
        }
    }
    func ask(_ id: UUID, question: String) async {
        await perform("회의 기록에서 답을 찾고 있어요", documentID: id) { [self] in
            let doc = try document(id)
            guard allowsTextDocumentActions(for: doc) else {
                throw LLMProviderError.localOnlyBlocked
            }
            guard !question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw WorkspaceError.emptyInput }
            let localOnly = doc.requiresLocalOnly || app.isEffectiveLocalOnly
            let context = TextProcessing.context(doc, question: question)
            let historyTurns = doc.chat.suffix(6).map { StudioChatTurn(role: $0.role, text: $0.text) }
            let isolated = try StudioPromptIsolation.build(
                kind: .answerFromMeeting,
                payload: StudioUntrustedPayload(
                    content: context,
                    question: question,
                    history: historyTurns
                )
            )
            let answer = try await generate(
                isolated.trustedTask,
                input: isolated.untrustedJSONInput,
                documentConfidentialLocalOnly: localOnly
            )
            try Task.checkCancellation()
            try store.editDocument(id) {
                $0.chat += [ChatMessage(role: "user", text: question), ChatMessage(role: "assistant", text: answer)]
                if localOnly { $0.confidentialLocalOnly = true }
            }
        }
    }
    func createProfile(name: String, sample: String) async {
        await perform("예문에서 문체를 분석하고 있어요") { [self] in
            guard !name.isEmpty else { throw WorkspaceError.emptyInput }
            let isolated = try StudioPromptIsolation.build(
                kind: .analyzeWritingStyle,
                payload: StudioUntrustedPayload(content: sample)
            )
            let instruction = try await generate(isolated.trustedTask, input: isolated.untrustedJSONInput)
            try Task.checkCancellation()
            let profile = WritingProfile(name: name, instruction: instruction)
            try store.update { $0.profiles.append(profile) }; profileID = profile.id.uuidString
        }
    }
    func startMeeting(translation: Bool) {
        guard !busy, !app.busy, !app.isFixture else { return }
        guard recoveryID == nil else { errorMessage = "이전 녹음의 저장을 다시 시도한 뒤 새 회의를 시작해 주세요."; return }
        if translation && targetLanguage.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { errorMessage = "번역할 언어를 입력해 주세요."; return }
        operationLocalOnly = app.isEffectiveLocalOnly
        busy = true; errorMessage = nil; translating = translation; liveText = ""; translatedText = ""
        var doc = LibraryDocument(kind: translation ? .translation : .meeting,
                                  title: "\(translation ? "번역" : "회의") · \(Date.now.formatted(WorkspaceFormat.dateTime))",
                                  confidentialLocalOnly: app.isEffectiveLocalOnly)
        doc.translationTarget = targetLanguage; doc.language = app.inputLanguage
        do { try store.update { $0.documents.append(doc) } } catch { busy = false; errorMessage = ErrorSanitizer.userMessage(for: error); return }
        recordingID = doc.id; lastDocumentID = doc.id; let target = targetLanguage
        let stream = AsyncStream<CapturedChunk>(bufferingPolicy: .unbounded) { continuation = $0 }
        let emitter = continuation
        capture.onChunk = { chunk in emitter?.yield(chunk) }
        let parts = AsyncStream<AudioPart> { pending = $0 }
        consumer = Task { [self] in
            for await chunk in stream {
                do {
                    let asset = try store.copyAsset(from: chunk.url)
                    let part = AudioPart(asset: asset, offset: chunk.offset, duration: chunk.duration, source: chunk.source)
                    try store.editDocument(doc.id) { $0.audio.append(part) }
                    pending?.yield(part)
                } catch { errorMessage = error.localizedDescription }
            }
            pending?.finish()
        }
        transcriber = Task { [self] in
            for await part in parts {
                if Task.isCancelled { break }
                do { try await transcribe(part, document: doc.id, translate: translation, target: target) }
                catch { if !Task.isCancelled { errorMessage = ErrorSanitizer.userMessage(for: error) } }
            }
        }
        operation = Task { [self] in
            do {
                try await capture.start(source: source, includeVideo: includeVideo)
                progress = "녹음 중 · 15초 단위로 전사합니다"
                if translation { subtitles.show() }
            } catch {
                continuation?.finish(); await consumer?.value; await transcriber?.value
                busy = false; recordingID = nil; errorMessage = ErrorSanitizer.userMessage(for: error)
                // start() can retain recoverable files after failure; never discard another session here.
                recoveryID = doc.id
            }
        }
    }
    func recoverCapture() async {
        guard !busy, let id = recoveryID else { return }
        operationDocumentID = id
        busy = true; defer { busy = false; operationDocumentID = nil; operationLocalOnly = false }
        do {
            if app.isEffectiveLocalOnly { try app.requireLocalOnly(documentID: id) }
            let masters = try await capture.stop()
            for chunk in masters {
                if try document(id).audio.contains(where: { $0.master && $0.source == chunk.source }) { continue }
                let asset = try store.copyAsset(from: chunk.url)
                try store.editDocument(id) { $0.audio.append(AudioPart(asset: asset, duration: chunk.duration, source: chunk.source, transcribed: true, master: true)) }
            }
            try capture.discard(); recoveryID = nil; errorMessage = nil; progress = "복구한 녹음을 저장했습니다."
        } catch { errorMessage = ErrorSanitizer.userMessage(for: error) }
    }
    func stopMeeting(waitForTranscription: Bool = true) async {
        guard recordingID != nil, !isFinalizing else { return }
        isFinalizing = true; defer { isFinalizing = false }
        await operation?.value
        guard recordingID != nil else { return }
        progress = Self.finalizationStatus
        do {
            let masters = try await capture.stop()
            if let id = recordingID {
                for chunk in masters {
                    let asset = try store.copyAsset(from: chunk.url)
                    try store.editDocument(id) { $0.audio.append(AudioPart(asset: asset, duration: chunk.duration, source: chunk.source, transcribed: true, master: true)) }
                }
            }
            if waitForTranscription, let video = masters.first(where: { $0.source == "video" }), masters.contains(where: { $0.source != "video" }) {
                let output = video.url.deletingLastPathComponent().appendingPathComponent("meeting-with-audio.mp4")
                do {
                    let operation = Task { @MainActor in
                        try await MovieMuxer.combine(video: video.url, audio: masters.filter { $0.source != "video" }.map(\.url), output: output)
                    }
                    movieOperation = operation
                    try await operation.value; movieOperation = nil
                    if let id = recordingID {
                        let asset = try store.copyAsset(from: output)
                        try store.editDocument(id) { $0.attachments.append(asset) }
                    }
                } catch { errorMessage = "음성을 합친 비디오를 만들지 못했습니다. 원본 영상과 오디오는 별도로 저장합니다: " + ErrorSanitizer.userMessage(for: error) }
            }
            continuation?.finish(); await consumer?.value
            if !waitForTranscription { transcriber?.cancel() }
            await transcriber?.value
            try capture.discard()
        } catch {
            errorMessage = ErrorSanitizer.userMessage(for: error); recoveryID = recordingID
            // A failed stop retains finalized masters; the next idle stop exposes those recovery files.
            if let id = recordingID, let recovered = try? await capture.stop() {
                for chunk in recovered {
                    do {
                        if try document(id).audio.contains(where: { $0.master && $0.source == chunk.source }) { continue }
                        let asset = try store.copyAsset(from: chunk.url)
                        try store.editDocument(id) { $0.audio.append(AudioPart(asset: asset, duration: chunk.duration, source: chunk.source, transcribed: true, master: true)) }
                    } catch { errorMessage = "복구 파일 저장 실패: " + ErrorSanitizer.userMessage(for: error) }
                }
            }
            continuation?.finish(); await consumer?.value
            if !waitForTranscription { transcriber?.cancel() }
            await transcriber?.value
        }
        capture.onChunk = nil; continuation = nil; consumer = nil; transcriber = nil; pending = nil; recordingID = nil; busy = false; progress = ""
        subtitles.close()
    }
    private func accept(_ chunk: CapturedChunk, document id: UUID, translate: Bool, target: String? = nil, forceLocalOnly: Bool = false) async throws {
        try Task.checkCancellation()
        let asset = try store.copyAsset(from: chunk.url)
        let part = AudioPart(asset: asset, offset: chunk.offset, duration: chunk.duration, source: chunk.source)
        try store.editDocument(id) { $0.audio.append(part) }
        try await transcribe(part, document: id, translate: translate, target: target, forceLocalOnly: forceLocalOnly)
    }
    private func transcribe(_ part: AudioPart, document id: UUID, translate: Bool, target: String? = nil, forceLocalOnly: Bool = false) async throws {
        do {
            let liveDoc = try document(id)
            let docConfidential = forceLocalOnly || operationLocalOnly || liveDoc.requiresLocalOnly || app.isEffectiveLocalOnly
            if docConfidential && !liveDoc.confidentialLocalOnly { try app.requireLocalOnly(documentID: id) }
            let existing = liveDoc.segments.filter { $0.transcriptionPart == part.id }
            var segments: [TranscriptSegment]
            let text: String
            if part.transcribed && !existing.isEmpty {
                segments = existing; text = existing.map(\.text).joined(separator: " ")
            } else {
                let context: DictationContext
                if docConfidential {
                    context = DictationContext(language: app.inputLanguage, vocabulary: [], recentText: "")
                } else {
                    let preceding = liveDoc.segments
                        .filter { $0.transcriptionPart != part.id && $0.end <= part.offset && $0.source == part.source }
                        .sorted { $0.start < $1.start }.suffix(3).map(\.text).joined(separator: " ")
                    context = DictationContext(language: app.inputLanguage, vocabulary: store.dictionaryWords, recentText: preceding)
                }
                let (response, triggeredLocalOnly): (TranscriptionResult, Bool) = try await app.withCloudRequestGuards {
                    let opGate = CloudRequestPolicy.current?.cloudGate
                    let res = try await app.transcribe(store.assetURL(part.asset), context: context, forceLocalOnly: docConfidential)
                    let blocked = docConfidential || app.isEffectiveLocalOnly || (opGate?.isAllowed == false)
                    return (res, blocked)
                }
                let postDocConfidential = docConfidential || triggeredLocalOnly || ((try? document(id).requiresLocalOnly) ?? false)
                try Task.checkCancellation(); text = TextProcessing.applyingDictionary(response.text, terms: store.state.terms)
                segments = response.segments.map { segment in
                    var corrected = segment; corrected.text = TextProcessing.applyingDictionary(segment.text, terms: store.state.terms); return corrected
                }
                if segments.isEmpty { segments = [TranscriptSegment(start: 0, end: part.duration, text: text)] }
                for index in segments.indices {
                    segments[index].start += part.offset; segments[index].end += part.offset
                    segments[index].source = part.source; segments[index].transcriptionPart = part.id
                }
                try store.editDocument(id) { doc in
                    doc.segments.removeAll { $0.transcriptionPart == part.id }; doc.segments += segments
                    doc.original = doc.transcript
                    if postDocConfidential { doc.confidentialLocalOnly = true }
                    if let index = doc.audio.firstIndex(where: { $0.id == part.id }) { doc.audio[index].transcribed = true; doc.audio[index].error = nil }
                }
            }
            liveText = text
            if translate {
                let postDocConfidential = docConfidential || ((try? document(id).requiresLocalOnly) ?? false) || app.isEffectiveLocalOnly
                let isolated = try StudioPromptIsolation.build(
                    kind: .translateTranscript,
                    payload: StudioUntrustedPayload(content: text, targetLanguage: target ?? targetLanguage)
                )
                let translation = try await generate(
                    isolated.trustedTask,
                    input: isolated.untrustedJSONInput,
                    documentConfidentialLocalOnly: postDocConfidential
                )
                try Task.checkCancellation()
                let ids = Set(segments.map(\.id))
                try store.editDocument(id) { doc in
                    for index in doc.segments.indices where ids.contains(doc.segments[index].id) {
                        // One translated block belongs to the first source segment; avoid duplicate subtitles.
                        if doc.segments[index].id == segments.first?.id { doc.segments[index].translation = translation }
                    }
                }
                try store.editDocument(id) { doc in
                    if let index = doc.audio.firstIndex(where: { $0.id == part.id }) { doc.audio[index].error = nil }
                }
                translatedText = translation; subtitles.update(original: liveText, translation: translation)
            }
        } catch {
            let safeError = ErrorSanitizer.userMessage(for: error)
            try? store.editDocument(id) { doc in
                if let index = doc.audio.firstIndex(where: { $0.id == part.id }) { doc.audio[index].error = safeError }
            }
            throw error
        }
    }
    func diarize(_ id: UUID) async {
        await perform("화자 모델 준비·분리 중 · 첫 실행은 모델을 다운로드합니다") { [self] in
            let doc = try document(id)
            let masters = doc.audio.filter { $0.master && $0.source != "video" }
            guard !masters.isEmpty else { throw WorkspaceError.missingAsset }
            for master in masters {
                let spans = try await speakers.speakers(for: store.assetURL(master.asset))
                try Task.checkCancellation()
                try store.editDocument(id) { doc in
                    for index in doc.segments.indices where doc.segments[index].source == master.source {
                        let segment = doc.segments[index]
                        if let span = spans.max(by: { overlap(segment, $0) < overlap(segment, $1) }), overlap(segment, span) > 0 {
                            doc.segments[index].speaker = "\(master.source)-\(span.speaker)"
                        }
                    }
                }
            }
        }
    }
    func importFiles() {
        guard !busy, !app.busy, !app.isFixture else { return }
        let panel = NSOpenPanel(); panel.allowsMultipleSelection = true; panel.canChooseDirectories = false
        panel.message = "오디오나 비디오 파일을 가져옵니다. 파일당 최대 1 GiB입니다."
        guard panel.runModal() == .OK else { return }
        let urls = panel.urls
        Task { await perform("파일을 가져오고 있어요") { [self] in
            for url in urls {
                operationDocumentID = nil
                let doc = try await Self.stageImport(url, store: store, confidentialLocalOnly: operationLocalOnly || app.isEffectiveLocalOnly)
                try Task.checkCancellation()
                operationDocumentID = doc.id
                if operationLocalOnly { try app.requireLocalOnly(documentID: doc.id) }
                lastDocumentID = doc.id
                let parts = doc.audio.filter { !$0.master }
                for (index, part) in parts.enumerated() {
                    progress = "\(url.lastPathComponent) · \(index + 1)/\(parts.count)"
                    try await transcribe(part, document: doc.id, translate: false, forceLocalOnly: doc.requiresLocalOnly)
                }
            }
        } }
    }
    /// Commit every recoverable part before the first provider call. Cleanup cannot discard unprocessed audio.
    static func stageImport(_ url: URL, store: WorkspaceStore, seconds: Double = 120, confidentialLocalOnly: Bool = false) async throws -> LibraryDocument {
        let chunks = try await AudioFiles.split(url, seconds: seconds)
        defer { cleanupImports(chunks) }
        let duration = try await AudioFiles.duration(url)
        try Task.checkCancellation()
        var created: [String] = []
        do {
            var doc = LibraryDocument(
                kind: .meeting,
                title: url.deletingPathExtension().lastPathComponent,
                confidentialLocalOnly: confidentialLocalOnly
            )
            let master = try store.copyAsset(from: url); created.append(master)
            doc.audio = [AudioPart(asset: master, duration: duration, source: "file", transcribed: true, master: true)]
            for chunk in chunks {
                let asset = try store.copyAsset(from: chunk.url); created.append(asset)
                doc.audio.append(AudioPart(asset: asset, offset: chunk.offset, duration: chunk.duration, source: chunk.source))
            }
            try store.update { $0.documents.append(doc) }
            return doc
        } catch {
            for asset in created { if let owned = try? store.assetURL(asset) { try? FileManager.default.removeItem(at: owned) } }
            throw error
        }
    }
    func runCommand(_ command: VoiceCommand, voice: Bool? = nil) {
        guard !app.isFixture else { return }
        if app.isEffectiveLocalOnly && !app.canUseLocalOllama {
            let msg = ErrorSanitizer.userMessage(for: LLMProviderError.localOnlyBlocked)
            errorMessage = msg
            app.notice = "로컬 전용 모드에서는 사용자 명령의 클라우드 처리를 실행하지 않습니다."
            return
        }
        Task { @MainActor in
            await runCommandAsync(command, voice: voice)
        }
    }

    func runCommandAsync(_ command: VoiceCommand, voice: Bool? = nil) async {
        guard !app.isFixture else { return }
        guard !app.isEffectiveLocalOnly || app.canUseLocalOllama else {
            let msg = ErrorSanitizer.userMessage(for: LLMProviderError.localOnlyBlocked)
            errorMessage = msg
            app.notice = "로컬 전용 모드에서는 사용자 명령의 클라우드 처리를 실행하지 않습니다."
            return
        }

        let startedLocal = app.isEffectiveLocalOnly
        let useVoice = voice ?? (command.executionMode == .mode2VoicePlusSelection)
        let captured = await app.axWorker.captureFrontmost(confidentialLocalOnly: app.isEffectiveLocalOnly)
            ?? app.previousTarget

        guard !app.isEffectiveLocalOnly || app.canUseLocalOllama else {
            let msg = ErrorSanitizer.userMessage(for: LLMProviderError.localOnlyBlocked)
            errorMessage = msg
            app.notice = "로컬 전용 모드에서는 사용자 명령의 클라우드 처리를 실행하지 않습니다."
            return
        }

        guard !startedLocal || app.isEffectiveLocalOnly else { return }
        if useVoice {
            // Mode 2 (voice + optional selection): never read AX text on protected/secure targets; nil selection is valid.
            let selectedText: String?
            let secureInput = app.isSecureInputEnabled
            if let captured,
               captured.protectedReason == nil,
               !captured.isSecure,
               !secureInput {
                let rawSelected = await app.axWorker.readSelectedText(for: captured)
                let trimmed = rawSelected?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                selectedText = trimmed.isEmpty ? nil : rawSelected
            } else {
                selectedText = nil
            }
            guard !app.isEffectiveLocalOnly || app.canUseLocalOllama else {
                errorMessage = ErrorSanitizer.userMessage(for: LLMProviderError.localOnlyBlocked)
                return
            }
            guard !startedLocal || app.isEffectiveLocalOnly else { return }
            app.beginVoiceCommand(command, selectedText: selectedText, target: captured)
            return
        }

        // Mode 1 (zero-mic selection transform): refuse protected/secure targets before reading AX or calling LLM.
        guard let target = captured else {
            errorMessage = "이전 앱에서 텍스트를 선택하고 단축키를 누르세요."
            return
        }
        if target.protectedReason != nil || target.isSecure || app.isSecureInputEnabled {
            errorMessage = "보안상 보호된 앱에서는 선택 텍스트를 자동으로 읽거나 대체할 수 없습니다."
            return
        }
        guard let text = await app.axWorker.readSelectedText(for: target), !text.isEmpty else {
            errorMessage = "이전 앱에서 텍스트를 선택하고 단축키를 누르세요."
            return
        }
        guard !startedLocal || app.isEffectiveLocalOnly else { return }
        await runSelectionCommand(command, text: text, target: target)
    }

    func runSelectionCommand(_ command: VoiceCommand, text: String, target: AXTargetSnapshot) async {
        guard !app.isFixture else { return }
        await perform("\(command.title) 실행 중") { [self] in
            let docConfidential = app.isEffectiveLocalOnly
            guard !docConfidential || app.canUseLocalOllama else {
                throw LLMProviderError.localOnlyBlocked
            }
            if target.protectedReason != nil || target.isSecure {
                throw StudioError.protectedTargetBlocked
            }
            let profileInstruction = store.state.profiles.first { $0.id.uuidString == profileID }?.instruction ?? ""
            let memoryHint = app.selectedLLMProvider == .codexCLI ? store.memoryHint : store.cloudMemoryHint
            let isolated = try StudioPromptIsolation.build(
                kind: .runUserCommand,
                payload: StudioUntrustedPayload(
                    content: text,
                    commandInstruction: command.instruction,
                    profileInstruction: profileInstruction,
                    memoryHint: memoryHint
                )
            )
            let answer = try await generate(
                isolated.trustedTask,
                input: isolated.untrustedJSONInput,
                documentConfidentialLocalOnly: docConfidential
            )
            try Task.checkCancellation()
            let opID = UUID()
            let doc = LibraryDocument(
                kind: .assistant,
                title: command.title,
                original: text,
                result: answer,
                appBundleID: target.bundleIdentifier ?? "",
                appName: target.appName,
                wordCount: answer.split(whereSeparator: \.isWhitespace).count,
                characterCount: answer.count,
                llmProvider: app.effectiveLLMProvider.rawValue,
                confidentialLocalOnly: docConfidential,
                lastOperationID: opID
            )
            try store.update { $0.documents.append(doc) }
            lastDocumentID = doc.id
            app.loadEditor(documentID: doc.id, original: text, output: answer, localOnly: doc.requiresLocalOnly)

            if command.outputTarget == .forceResultPopup {
                app.registerUndoableInsertion(nil)
                app.phase = .resultPopup
                app.notice = "결과 창에서 확인한 뒤 복사해 주세요."
                app.presentResultPopup(
                    operationID: opID,
                    activeText: answer,
                    rawTranscript: text,
                    polishedTranscript: answer,
                    fallbackReason: .none,
                    polarDiffDetected: false,
                    targetAppName: target.appName,
                    canRecoverAudio: false,
                    windowFrame: target.windowFrame
                )
                return
            }

            let outcome = await app.textInserter.insert(
                text: answer,
                operationID: opID,
                target: target,
                policy: app.inputPolicy,
                replacedText: text
            )
            app.notice = outcome.userMessage
            if outcome.routedToResultPopup {
                app.registerUndoableInsertion(nil)
                app.phase = .resultPopup
                app.presentResultPopup(
                    operationID: opID,
                    activeText: answer,
                    rawTranscript: text,
                    polishedTranscript: answer,
                    fallbackReason: outcome.fallbackReason,
                    polarDiffDetected: false,
                    targetAppName: outcome.targetAppName,
                    canRecoverAudio: false,
                    windowFrame: target.windowFrame
                )
            } else {
                app.registerUndoableInsertion(outcome.verifiedRecord)
            }
        }
    }
    func assistant(prompt: String, image: URL?, text: String) async {
        await perform("화면·선택 내용을 확인하고 있어요") { [self] in
            let localOnly = app.isEffectiveLocalOnly
            let isolated = try StudioPromptIsolation.build(
                kind: .assistantQuery,
                payload: StudioUntrustedPayload(content: text, userPrompt: prompt)
            )
            let answer = try await generate(isolated.trustedTask, input: isolated.untrustedJSONInput, images: image.map { [$0] } ?? [], documentConfidentialLocalOnly: localOnly)
            try Task.checkCancellation()
            var doc = LibraryDocument(kind: .assistant, title: String(prompt.prefix(60)), original: text, result: answer,
                                      confidentialLocalOnly: localOnly || app.isEffectiveLocalOnly)
            if let image { doc.attachments = [try store.copyAsset(from: image)] }
            try store.update { $0.documents.append(doc) }; lastDocumentID = doc.id
        }
    }
    func export(_ document: LibraryDocument, format: ExportFormat) async {
        guard !app.isFixture else { return }
        do { try await DocumentExport.save(document, format: format) } catch { errorMessage = ErrorSanitizer.userMessage(for: error) }
    }
    func share(_ document: LibraryDocument) {
        guard !app.isFixture else { return }
        do {
            let url = try DocumentExport.temporary(document)
            guard let view = NSApp.keyWindow?.contentView else { throw StudioError.noWindow }
            NSSharingServicePicker(items: [url]).show(relativeTo: view.bounds, of: view, preferredEdge: .minY)
        } catch { errorMessage = ErrorSanitizer.userMessage(for: error) }
    }
    func startLANShare(_ document: LibraryDocument) async {
        guard !app.isFixture else { return }
        guard app.lanShareEnabled else {
            errorMessage = ErrorSanitizer.userMessage(for: LANShareError.disabledByDefault)
            return
        }
        guard !document.requiresLocalOnly, !app.isEffectiveLocalOnly else {
            errorMessage = ErrorSanitizer.userMessage(for: LANShareError.confidentialBlocked)
            return
        }
        do {
            stopLANShare()
            let extraIPs = LANShare.localIPv4Address().map { [$0] } ?? []
            let tlsIdentity = try EphemeralLANShareTLSIdentity.create(
                commonName: "localhost",
                additionalIPv4Addresses: extraIPs,
                lifetime: 600
            )
            let server = try LANShare(
                text: DocumentExporter.text(document, format: .text, translated: document.kind == .translation),
                lifetime: 600,
                pinLifetime: 180,
                enabled: true,
                requirePIN: true,
                tlsMode: .ephemeralIdentity(tlsIdentity.tlsOptions)
            )
            sharing = server
            shareURL = try await server.start().absoluteString
            sharePIN = server.oneTimePIN ?? ""
            shareFingerprint = tlsIdentity.sha256Fingerprint
            shareDeadline?.cancel()
            shareDeadline = Task { [weak self] in
                do { try await Task.sleep(for: .seconds(600)) } catch { return }
                self?.stopLANShare()
            }
        } catch {
            stopLANShare()
            errorMessage = ErrorSanitizer.userMessage(for: error)
        }
    }
    func stopLANShare() {
        shareDeadline?.cancel()
        shareDeadline = nil
        sharing?.stop()
        sharing = nil
        shareURL = ""
        sharePIN = ""
        shareFingerprint = ""
    }
    func cancel() {
        if recordingID != nil {
            movieOperation?.cancel()
            if !capture.recording && !isFinalizing { operation?.cancel() }
            transcriber?.cancel()
            if !isFinalizing { Task { await stopMeeting(waitForTranscription: false) } }
            return
        }
        operationDocumentID = nil; operationLocalOnly = false
        generation = UUID(); operation?.cancel(); operation = nil; busy = false; progress = "취소했습니다. 저장된 전사·음성은 보관함에서 다시 시도할 수 있습니다."
    }
    func shutdown() {
        meetings.shutdown()
        operation?.cancel(); transcriber?.cancel(); continuation?.finish(); clipboard.shutdown(); stopLANShare(); subtitles.close()
        if capture.recording { Task { await stopMeeting() } }
    }
}

private func overlap(_ segment: TranscriptSegment, _ span: SpeakerSpan) -> Double {
    max(0, min(segment.end, span.end) - max(segment.start, span.start))
}

enum StudioError: LocalizedError {
    case summaryTooLong, noWindow, protectedTargetBlocked
    var errorDescription: String? {
        switch self {
        case .summaryTooLong: "요약을 충분히 줄이지 못했습니다. 구간별로 나눠 다시 시도해 주세요."
        case .noWindow: "공유할 창을 열어 주세요."
        case .protectedTargetBlocked: "보안상 보호된 앱에서는 선택 텍스트를 자동으로 읽거나 대체할 수 없습니다."
        }
    }
}

private func cleanupImports(_ chunks: [CapturedChunk]) {
    guard let directory = chunks.first?.url.deletingLastPathComponent(),
          directory.lastPathComponent.hasPrefix("VoiceDraft-Import-"),
          chunks.allSatisfy({ $0.url.deletingLastPathComponent() == directory }) else { return }
    try? FileManager.default.removeItem(at: directory)
}
