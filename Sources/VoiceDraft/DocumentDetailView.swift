import AVFoundation
import Combine
import SwiftUI
import VoiceDraftCore

enum DocumentTab: String, CaseIterable, Identifiable {
    case transcript, result, summary, chat
    var id: String { rawValue }
    var title: String {
        switch self {
        case .transcript: "전사문"
        case .result: "사용할 문장"
        case .summary: "요약"
        case .chat: "질문"
        }
    }
}

struct DocumentDetailView: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var studio: StudioModel
    @ObservedObject private var store: WorkspaceStore
    @ObservedObject private var app: AppModel
    private var increasedContrast: Bool { a11yOverride?.increasedContrast ?? (contrast == .increased) }
    let documentID: UUID
    @StateObject private var playback = LibraryAudioPlayer()
    @State private var tab = DocumentTab.transcript
    @State private var editing: LibraryDocument?
    @State private var segment: TranscriptSegment?
    @State private var question = ""
    @State private var questionRevision = 0
    @State private var deletePresented = false
    @State private var errorMessage: String?

    init(studio: StudioModel, documentID: UUID, initialTab: DocumentTab = .transcript) {
        self.studio = studio; self.documentID = documentID
        _tab = State(initialValue: initialTab)
        _store = ObservedObject(wrappedValue: studio.store)
        _app = ObservedObject(wrappedValue: studio.app)
    }

    private var document: LibraryDocument? { store.state.documents.first { $0.id == documentID } }
    private var processing: Bool { studio.busy || app.busy }

    var body: some View {
        Group {
            if let document {
                VStack(alignment: .leading, spacing: 16) {
                    header(document)
                    if !studio.shareURL.isEmpty {
                        VStack(alignment: .leading, spacing: 6) {
                            HStack {
                                Text(studio.shareURL)
                                    .font(.system(size: Theme.minReadableFontSize, design: .monospaced))
                                    .textSelection(.enabled)
                                Button("링크 복사") { app.copy(studio.shareURL) }
                                if !studio.sharePIN.isEmpty {
                                    Text("PIN: \(studio.sharePIN)")
                                        .font(.system(size: Theme.minReadableFontSize, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(Theme.navy)
                                        .textSelection(.enabled)
                                        .accessibilityLabel("일회성 공유 PIN \(studio.sharePIN)")
                                    Button("PIN 복사") { app.copy(studio.sharePIN) }
                                }
                                Button("공유 중지", action: studio.stopLANShare)
                            }
                            if !studio.shareFingerprint.isEmpty {
                                Text("TLS SHA-256: \(studio.shareFingerprint)")
                                    .font(.system(size: Theme.minReadableFontSize, design: .monospaced))
                                    .foregroundStyle(Theme.muted)
                                    .textSelection(.enabled)
                            }
                            Text(ShareHTTP.tlsShareNotice)
                                .font(.system(size: Theme.minReadableFontSize))
                                .foregroundStyle(Theme.muted)
                        }
                    }
                    if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil } }
                    if let error = playback.errorMessage { LibraryNotice(error) { playback.errorMessage = nil } }
                    if let record = app.recoveryRecord(for: document) {
                        RetryAudioActionBanner(
                            record: record,
                            wavURL: app.recoveryStore.fileURL(for: record.operationID),
                            retrying: app.retryingDocumentID == document.id,
                            disabled: processing || app.isFixture
                        ) {
                            Task { _ = await app.retryDocumentRecovery(documentID: document.id) }
                        }
                    }
                    if !document.audio.isEmpty { audioControls(document) }
                    if !document.attachments.isEmpty {
                        Menu("첨부 파일") {
                            ForEach(document.attachments, id: \.self) { asset in
                                Button(asset.hasSuffix(".mp4") ? "음성이 포함된 비디오 열기" : asset) {
                                    do { let url = try store.assetURL(asset); guard FileManager.default.fileExists(atPath: url.path) else { throw WorkspaceError.missingAsset }; NSWorkspace.shared.open(url) }
                                    catch { errorMessage = error.localizedDescription }
                                }
                            }
                        }
                    }
                    Picker("문서 내용", selection: $tab) {
                        ForEach(DocumentTab.allCases) { Text($0.title).tag($0) }
                    }
                    .pickerStyle(.segmented)
                    .accessibilityLabel("문서 내용 탭")
                    switch tab {
                    case .transcript: transcript(document)
                    case .result: textPane(document.result, label: "사용할 문장", empty: "아직 처리된 문장이 없습니다.")
                    case .summary: summary(document)
                    case .chat: conversation(document)
                    }
                }.padding(24)
            } else {
                LibraryEmptyView(title: "문서를 찾을 수 없습니다", message: "목록에서 다른 문서를 선택하세요.", symbol: "doc.questionmark")
            }
        }
        .frame(minWidth: 540, maxWidth: .infinity, maxHeight: .infinity)
        .sheet(item: $editing) { DocumentEditor(store: store, document: $0) }
        .sheet(item: $segment) { TranscriptSegmentEditor(store: store, documentID: documentID, segment: $0) }
        .confirmationDialog("문서를 삭제할까요?", isPresented: $deletePresented, titleVisibility: .visible) {
            Button("문서 삭제", role: .destructive) {
                do { try app.deleteDocumentWithRecovery(documentID); playback.stop() }
                catch { errorMessage = error.localizedDescription }
            }.disabled(processing)
            Button("취소", role: .cancel) { }
        } message: { Text("이 문서와 대화가 보관함에서 삭제됩니다.") }
        .onDisappear { playback.stop() }
    }

    private func header(_ document: LibraryDocument) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(document.title.isEmpty ? "제목 없는 문서" : document.title)
                .font(.system(size: 28, weight: .semibold)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            Text("\(document.kind.title) · \(document.updatedAt.formatted(WorkspaceFormat.dateTime))")
                .font(.system(size: 14)).foregroundStyle(Theme.muted)
            metadataChips(document)
            Toggle("로컬 전용 문서 (클라우드 동기화·외부 전송 제외)", isOn: Binding(
                get: { document.requiresLocalOnly },
                set: { newValue in
                    do {
                        try store.editDocument(documentID) { $0.setLocalOnlyFromUser(newValue) }
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
            ))
            .toggleStyle(.checkbox)
            .font(.system(size: Theme.minReadableFontSize))
            .disabled(processing || app.isFixture)
            .accessibilityLabel("로컬 전용 문서")
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { editActions(document); Spacer(); exportActions(document) }
                VStack(alignment: .leading, spacing: 8) { editActions(document); exportActions(document) }
            }
        }
    }

    private func editActions(_ document: LibraryDocument) -> some View {
        HStack(spacing: 8) {
            Button { editing = document } label: { Label("편집", systemImage: "pencil") }
            Button {
                do { try store.editDocument(documentID) { $0.pinned.toggle() } }
                catch { errorMessage = error.localizedDescription }
            } label: { Label(document.pinned ? "고정 해제" : "고정", systemImage: document.pinned ? "pin.slash" : "pin") }
            Menu("처리") {
                Button("다시 처리") { Task { await studio.rerun(document) } }
                    .disabled(document.kind == .translation && !studio.allowsTextDocumentActions(for: document))
                Button("요약 만들기") { tab = .summary; Task { await studio.summarize(documentID) } }
                    .disabled(!studio.allowsTextDocumentActions(for: document))
                Button("화자 구분") { Task { await studio.diarize(documentID) } }.disabled(document.audio.isEmpty)
            }.fixedSize().disabled(app.isFixture)
        }.disabled(processing)
    }

    private func exportActions(_ document: LibraryDocument) -> some View {
        HStack(spacing: 8) {
            Menu("내보내기") {
                ForEach(ExportFormat.allCases) { format in
                    Button(format.title) { Task { await studio.export(document, format: format) } }
                }
            }.fixedSize().disabled(app.isFixture)
            Button("LAN 링크") { Task { await studio.startLANShare(document) } }
                .disabled(app.isFixture || !app.lanShareEnabled || document.requiresLocalOnly || app.isEffectiveLocalOnly)
            Button { studio.share(document) } label: { Label("공유", systemImage: "square.and.arrow.up") }
                .disabled(app.isFixture)
            Button(role: .destructive) { deletePresented = true } label: { Label("삭제", systemImage: "trash") }
        }.disabled(processing)
    }

    @ViewBuilder
    private func metadataChips(_ document: LibraryDocument) -> some View {
        let items: [(String, Bool)] = [
            document.requiresLocalOnly ? ("로컬 전용", true) : nil,
            document.appName.isEmpty ? nil : (document.appName, false),
            document.sttProvider.isEmpty ? nil : ("STT: \(document.sttProvider)", false),
            document.llmProvider.isEmpty ? nil : ("LLM: \(document.llmProvider)", false),
            document.characterCount > 0 ? ("\(document.characterCount.formatted())자", false) : nil,
            document.status != .completed ? ("상태: \(document.status.rawValue)", true) : nil
        ].compactMap { $0 }

        if !items.isEmpty {
            HStack(spacing: 6) {
                ForEach(Array(items.enumerated()), id: \.offset) { _, item in
                    Text(item.0)
                        .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                        .foregroundStyle(item.1 ? Theme.navy : Theme.mutedOnInset)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background(Theme.surface, in: Capsule())
                        .overlay(Capsule().stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: Theme.borderWidth(increasedContrast: increasedContrast)))
                }
            }
        }
    }

    private func textPane(_ text: String, label: String, empty: String) -> some View {
        Group {
            if text.isEmpty { LibraryEmptyView(title: empty, message: "편집하거나 문서를 다시 처리하세요.", symbol: "text.alignleft") }
            else {
                PlainTextEditor(text: .constant(text), editable: false, label: label)
                    .background(Color(nsColor: .textBackgroundColor))
            }
        }.frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func transcript(_ document: LibraryDocument) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            if !speakerIDs(document).isEmpty {
                DisclosureGroup("화자 이름") {
                    VStack(alignment: .leading, spacing: 8) {
                        ForEach(speakerIDs(document), id: \.self) { speaker in
                            HStack {
                                Text(speaker).font(.system(size: 14)).foregroundStyle(Theme.muted)
                                Text(document.speakerNames[speaker] ?? speaker).font(.system(size: 17))
                            }
                        }
                        Button("화자 이름 편집") { editing = document }.disabled(processing)
                    }.frame(maxWidth: .infinity, alignment: .leading).padding(.top, 8)
                }
            }
            if document.segments.isEmpty {
                textPane(document.original, label: "전사 원문", empty: "아직 전사문이 없습니다.")
            } else {
                List(document.segments.sorted { $0.start < $1.start }) { item in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Button {
                                seek(item.start, source: item.source, in: document)
                            } label: { Label("\(LibraryAudioPlayer.time(item.start))–\(LibraryAudioPlayer.time(item.end))", systemImage: "play.circle") }
                                .buttonStyle(.plain).disabled(document.audio.isEmpty)
                                .help("이 구간부터 오디오 재생")
                            if !item.speaker.isEmpty { Text(document.speakerNames[item.speaker] ?? item.speaker).foregroundStyle(Theme.muted) }
                            Spacer()
                            Button("편집") { segment = item }.disabled(processing)
                        }.font(.system(size: 14))
                        Text(item.text).font(.system(size: 17)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        if !item.translation.isEmpty {
                            Text(item.translation).font(.system(size: 17)).foregroundStyle(Theme.muted)
                                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        }
                        if !item.source.isEmpty { Text(WorkspaceFormat.sourceTitle(item.source)).font(.system(size: 14)).foregroundStyle(Theme.muted) }
                    }.padding(.vertical, 8)
                }.listStyle(.inset)
            }
        }
    }

    private func summary(_ document: LibraryDocument) -> some View {
        let textAllowed = studio.allowsTextDocumentActions(for: document)
        return VStack(alignment: .leading, spacing: 12) {
            if !textAllowed {
                Label("로컬 전용 문서는 요약 시 외부로 전송되지 않습니다.", systemImage: "lock.shield.fill")
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.navy)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.divider, lineWidth: 1))
            }
            Button { Task { await studio.summarize(documentID) } } label: { Label("요약 만들기", systemImage: "text.alignleft") }
                .disabled(processing || app.isFixture || document.transcript.isEmpty || !textAllowed)
            textPane(document.summary, label: "문서 요약", empty: "아직 요약이 없습니다.")
        }
    }

    private func conversation(_ document: LibraryDocument) -> some View {
        let textAllowed = studio.allowsTextDocumentActions(for: document)
        return VStack(alignment: .leading, spacing: 12) {
            if !textAllowed {
                Label("로컬 전용 문서는 질문 시 외부로 전송되지 않습니다.", systemImage: "lock.shield.fill")
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.navy)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.divider, lineWidth: 1))
            }
            if document.chat.isEmpty {
                LibraryEmptyView(title: "문서에 관해 물어보세요", message: "이 문서의 전사문을 바탕으로 답변합니다.", symbol: "bubble.left.and.bubble.right")
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 16) {
                            ForEach(document.chat) { message in
                                VStack(alignment: .leading, spacing: 8) {
                                    Text(message.role == "user" ? "나" : "도우미").font(.system(size: 14, weight: .semibold)).foregroundStyle(Theme.mutedOnControl)
                                    Text(message.text).font(.system(size: 17)).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                                }.padding(16).frame(maxWidth: .infinity, alignment: .leading)
                                    .background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8)).id(message.id)
                            }
                        }
                    }.onChange(of: document.chat.count) { _, _ in
                        if let id = document.chat.last?.id { proxy.scrollTo(id, anchor: .bottom) }
                    }
                }
            }
            PlainTextEditor(text: $question, editable: !processing && textAllowed, label: "문서에 질문")
                .padding(8).frame(height: 96)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.divider, lineWidth: 1))
                .onChange(of: question) { _, _ in questionRevision += 1 }
            HStack {
                Text(textAllowed ? "질문할 내용을 입력하고 보내기를 누르세요." : "로컬 전용 문서는 외부 AI 질문이 비활성화되어 있습니다.")
                    .font(.system(size: 14))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button("보내기") {
                    let submitted = question.trimmingCharacters(in: .whitespacesAndNewlines)
                    let revision = questionRevision
                    let previous = Set(document.chat.map(\.id))
                    Task {
                        await studio.ask(documentID, question: submitted)
                        if let latest = self.document, latest.chat.contains(where: { !previous.contains($0.id) && $0.role != "user" }), questionRevision == revision {
                            question = ""
                        }
                    }
                }.buttonStyle(.borderedProminent)
                    .disabled(processing || app.isFixture || !textAllowed || question.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || document.transcript.isEmpty)
            }
        }
    }

    private func playableParts(_ document: LibraryDocument) -> [AudioPart] {
        let masters = document.audio.filter { $0.master && !$0.asset.lowercased().hasSuffix(".mp4") }
        return (masters.isEmpty ? document.audio : masters).sorted { $0.offset < $1.offset }
    }

    private func audioControls(_ document: LibraryDocument) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Button {
                    guard let first = playableParts(document).first else { return }
                    if playback.partID == nil { playback.load(first, store: store) }
                    playback.toggle()
                } label: { Label(playback.playing ? "일시 정지" : "오디오 재생", systemImage: playback.playing ? "pause.fill" : "play.fill") }
                Button { playback.stop() } label: { Label("정지", systemImage: "stop.fill") }.disabled(playback.partID == nil)
                Spacer()
                Menu("음성·원본 파일") {
                    ForEach(document.audio.filter { $0.master || document.kind == .dictation }) { part in
                        Button("\(WorkspaceFormat.sourceTitle(part.source)) · 파일 보기") {
                            do { NSWorkspace.shared.activateFileViewerSelecting([try store.assetURL(part.asset)]) } catch { errorMessage = error.localizedDescription }
                        }
                        Button("\(WorkspaceFormat.sourceTitle(part.source)) · 내보내기") { exportAudio(part) }
                    }
                }
                Text("\(LibraryAudioPlayer.time(playback.position)) / \(LibraryAudioPlayer.time(playback.duration))")
                    .font(.system(size: 12, design: .monospaced)).monospacedDigit()
            }
            Slider(value: Binding(get: { playback.position }, set: playback.seek), in: 0...max(playback.duration, 1))
                .disabled(playback.partID == nil).accessibilityLabel("오디오 재생 위치")
            if playableParts(document).count > 1 {
                Picker("오디오 파일", selection: Binding(get: { playback.partID?.uuidString ?? "" }, set: { id in
                    if let part = playableParts(document).first(where: { $0.id.uuidString == id }) { playback.load(part, store: store) }
                })) {
                    Text("선택하세요").tag("")
                    ForEach(Array(playableParts(document).enumerated()), id: \.element.id) { index, part in
                        Text("\(index + 1) · \(WorkspaceFormat.sourceTitle(part.source)) · \(LibraryAudioPlayer.time(part.offset))").tag(part.id.uuidString)
                    }
                }
            }
        }.padding(12).background(Color(nsColor: .controlBackgroundColor), in: RoundedRectangle(cornerRadius: 8))
    }

    private func exportAudio(_ part: AudioPart) {
        do {
            let source = try store.assetURL(part.asset)
            let panel = NSSavePanel(); panel.nameFieldStringValue = "VoiceDraft-" + part.source + "." + source.pathExtension
            if panel.runModal() == .OK, let output = panel.url {
                let temporary = output.deletingLastPathComponent().appendingPathComponent(".VoiceDraft-export-" + UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: temporary) }
                try FileManager.default.copyItem(at: source, to: temporary)
                if FileManager.default.fileExists(atPath: output.path) { _ = try FileManager.default.replaceItemAt(output, withItemAt: temporary) }
                else { try FileManager.default.moveItem(at: temporary, to: output) }
            }
        } catch { errorMessage = error.localizedDescription }
    }
    private func seek(_ timestamp: Double, source: String, in document: LibraryDocument) {
        let candidates = playableParts(document).filter { timestamp >= $0.offset && ($0.duration <= 0 || timestamp < $0.offset + $0.duration) }
        guard let part = candidates.first(where: { $0.source == source }) ?? candidates.first else {
            errorMessage = "이 구간에 해당하는 오디오 파일이 없습니다."; return
        }
        if playback.partID != part.id { playback.load(part, store: store) }
        playback.seek(timestamp - part.offset); playback.play()
    }

    private func speakerIDs(_ document: LibraryDocument) -> [String] {
        Set(document.segments.map(\.speaker).filter { !$0.isEmpty } + Array(document.speakerNames.keys)).sorted()
    }
}

@MainActor private final class LibraryAudioPlayer: NSObject, ObservableObject, AVAudioPlayerDelegate {
    @Published var playing = false
    @Published var position: Double = 0
    @Published var duration: Double = 0
    @Published var partID: UUID?
    @Published var errorMessage: String?
    private var player: AVAudioPlayer?
    private var ticker: AnyCancellable?

    func load(_ part: AudioPart, store: WorkspaceStore) {
        stop(); partID = nil; duration = 0; errorMessage = nil
        do {
            let url = try store.assetURL(part.asset)
            guard FileManager.default.fileExists(atPath: url.path) else { throw WorkspaceError.missingAsset }
            let next = try AVAudioPlayer(contentsOf: url); next.delegate = self
            guard next.prepareToPlay() else { throw WorkspaceError.missingAsset }
            player = next; partID = part.id; duration = next.duration
        } catch { errorMessage = error.localizedDescription; player = nil }
    }

    func toggle() {
        if playing { player?.pause(); playing = false; ticker = nil }
        else { play() }
    }
    func play() {
        guard let player else { return }
        if player.currentTime >= player.duration { player.currentTime = 0 }
        guard player.play() else { errorMessage = "오디오를 재생할 수 없습니다."; return }
        playing = true
        ticker = Timer.publish(every: 0.2, on: .main, in: .common).autoconnect().sink { [weak self] _ in
            guard let self else { return }; self.position = self.player?.currentTime ?? 0
        }
    }
    func stop() { player?.stop(); player?.currentTime = 0; playing = false; position = 0; ticker = nil }
    func seek(_ value: Double) { player?.currentTime = min(max(value, 0), duration); position = player?.currentTime ?? 0 }
    nonisolated func audioPlayerDidFinishPlaying(_ player: AVAudioPlayer, successfully flag: Bool) {
        let identity = ObjectIdentifier(player)
        Task { @MainActor [weak self] in
            guard let self, self.player.map(ObjectIdentifier.init) == identity else { return }
            self.playing = false; self.ticker = nil; self.position = self.duration
            if !flag { self.errorMessage = "오디오 재생 중 오류가 발생했습니다." }
        }
    }
    nonisolated func audioPlayerDecodeErrorDidOccur(_ player: AVAudioPlayer, error: (any Error)?) {
        let identity = ObjectIdentifier(player)
        let message = error?.localizedDescription ?? "오디오 파일을 읽을 수 없습니다."
        Task { @MainActor [weak self] in
            guard let self, self.player.map(ObjectIdentifier.init) == identity else { return }
            self.stop(); self.errorMessage = message
        }
    }
    static func time(_ seconds: Double) -> String {
        guard seconds.isFinite, seconds >= 0, seconds < Double(Int.max) else { return "0:00" }
        let value = Int(seconds)
        return value >= 3600 ? String(format: "%d:%02d:%02d", value / 3600, value / 60 % 60, value % 60) : String(format: "%d:%02d", value / 60, value % 60)
    }
}

struct RetryAudioBannerPresentation: Equatable, Sendable {
    let sizeText: String
    let remainingTTLText: String

    static func make(record: RecoveryRetryRecord, wavURL: URL?, now: Date = Date()) -> RetryAudioBannerPresentation {
        let fileBytes: Int64
        if let wavURL,
           let attrs = try? FileManager.default.attributesOfItem(atPath: wavURL.path),
           let num = attrs[.size] as? NSNumber {
            fileBytes = num.int64Value
        } else {
            fileBytes = Int64(CustomWAVHeader.headerSize + max(0, record.pcmByteCount))
        }
        let sizeText = ByteCountFormatter.string(fromByteCount: fileBytes, countStyle: .file)
        let remaining = record.ttlExpiresAt.timeIntervalSince(now)
        let remainingTTLText: String
        if remaining <= 0 {
            remainingTTLText = "만료됨"
        } else {
            let totalMinutes = max(1, Int(remaining / 60))
            let hours = totalMinutes / 60
            let minutes = totalMinutes % 60
            if hours > 0 {
                remainingTTLText = "남은 보관 \(hours)시간 \(minutes)분"
            } else {
                remainingTTLText = "남은 보관 \(minutes)분"
            }
        }
        return RetryAudioBannerPresentation(sizeText: sizeText, remainingTTLText: remainingTTLText)
    }
}

private struct RetryAudioActionBanner: View {
    let record: RecoveryRetryRecord
    let wavURL: URL?
    let retrying: Bool
    let disabled: Bool
    let onRetry: () -> Void

    var body: some View {
        let presentation = RetryAudioBannerPresentation.make(record: record, wavURL: wavURL)
        HStack(spacing: 12) {
            Image(systemName: "arrow.clockwise.circle.fill")
                .foregroundStyle(Theme.error)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text("미완료/복구 오디오 대기 중 (\(String(format: "%.1f초", record.durationSeconds)) · \(presentation.sizeText))")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                let attemptText = "시도 \(record.attemptCount)회"
                let ttlText = " · \(presentation.remainingTTLText)"
                let codeText = record.lastErrorCode.map { " · 코드: \($0)" } ?? ""
                let privacyText = record.confidentialLocalOnly ? " · 로컬 전용" : ""
                Text(attemptText + ttlText + codeText + privacyText)
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.mutedOnInset)
            }
            Spacer()
            if retrying {
                ProgressView()
                    .controlSize(.small)
            }
            Button(retrying ? "다시 전사 중…" : "오디오 다시 전사", action: onRetry)
                .buttonStyle(.borderedProminent)
                .disabled(disabled || retrying)
        }
        .padding(12)
        .background(Theme.errorSurface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.divider, lineWidth: 1))
    }
}

private struct DocumentEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: WorkspaceStore
    @State var document: LibraryDocument
    @State private var tab = 0
    @State private var errorMessage: String?
    private var speakers: [String] { Set(document.segments.map(\.speaker).filter { !$0.isEmpty } + Array(document.speakerNames.keys)).sorted() }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("문서 편집").font(.system(size: 28, weight: .semibold))
            TextField("문서 제목", text: $document.title).textFieldStyle(.roundedBorder)
            Picker("편집 내용", selection: $tab) { Text("전사 원문").tag(0); Text("사용할 문장").tag(1); Text("화자 이름").tag(2) }.pickerStyle(.segmented)
            if tab == 0 {
                if !document.segments.isEmpty {
                    Text("타임스탬프가 있는 문서는 상세 화면의 각 구간에서 전사문을 편집하세요. 아래 내용은 원본 전사 텍스트입니다.")
                        .font(.system(size: 14)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                }
                PlainTextEditor(text: $document.original, label: "전사 원문 편집").frame(minHeight: 240)
            } else if tab == 1 {
                PlainTextEditor(text: $document.result, label: "사용할 문장 편집").frame(minHeight: 240)
            } else {
                if speakers.isEmpty { LibraryEmptyView(title: "등록된 화자가 없습니다", message: "화자 구분을 실행하면 화자 이름을 지정할 수 있습니다.", symbol: "person.2") }
                else {
                    Form {
                        ForEach(speakers, id: \.self) { speaker in
                            TextField(speaker, text: Binding(get: { document.speakerNames[speaker] ?? "" }, set: { document.speakerNames[speaker] = $0 }))
                        }
                    }.formStyle(.grouped)
                }
            }
            if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil } }
            HStack {
                Spacer(); Button("취소", role: .cancel) { dismiss() }
                Button("저장") {
                    do {
                        guard store.state.documents.contains(where: { $0.id == document.id }) else { throw WorkspaceError.emptyInput }
                        try store.editDocument(document.id) { saved in
                            saved.title = document.title; saved.replaceTranscript(document.original)
                            saved.result = document.result
                            saved.speakerNames = document.speakerNames.mapValues { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.value.isEmpty }
                        }
                        dismiss()
                    } catch { errorMessage = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
            }
        }.padding(24).frame(width: 588, height: 540)
    }
}

private struct TranscriptSegmentEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: WorkspaceStore
    let documentID: UUID
    @State var segment: TranscriptSegment
    @State private var errorMessage: String?
    private var valid: Bool { segment.start.isFinite && segment.end.isFinite && segment.start >= 0 && segment.end >= segment.start }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("전사 구간 편집").font(.system(size: 28, weight: .semibold))
            HStack {
                TextField("시작 (초)", value: $segment.start, format: .number)
                TextField("끝 (초)", value: $segment.end, format: .number)
            }.textFieldStyle(.roundedBorder)
            HStack {
                TextField("화자 ID", text: $segment.speaker)
                Text(WorkspaceFormat.sourceTitle(segment.source)).font(.system(size: 14)).foregroundStyle(Theme.muted)
            }.textFieldStyle(.roundedBorder)
            Text("전사문").font(.system(size: 14, weight: .semibold))
            PlainTextEditor(text: $segment.text, label: "구간 전사문").frame(minHeight: 128).background(Color(nsColor: .textBackgroundColor))
            Text("번역").font(.system(size: 14, weight: .semibold))
            PlainTextEditor(text: $segment.translation, label: "구간 번역").frame(minHeight: 96).background(Color(nsColor: .textBackgroundColor))
            if !valid { LibraryNotice("시작은 0초 이상, 끝은 시작 이후여야 합니다.") }
            if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil } }
            HStack {
                Spacer(); Button("취소", role: .cancel) { dismiss() }
                Button("저장") {
                    do {
                        guard store.state.documents.first(where: { $0.id == documentID })?.segments.contains(where: { $0.id == segment.id }) == true else { throw WorkspaceError.emptyInput }
                        try store.editDocument(documentID) { document in
                            if let index = document.segments.firstIndex(where: { $0.id == segment.id }) { document.segments[index] = segment }
                        }
                        dismiss()
                    } catch { errorMessage = error.localizedDescription }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(24).frame(width: 540)
    }
}
