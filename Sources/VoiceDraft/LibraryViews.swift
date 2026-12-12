import AppKit
import SwiftUI
import UniformTypeIdentifiers
import VoiceDraftCore

struct LibraryBrowserView: View {
    @Environment(\.workspaceContentInset) private var contentInset
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var studio: StudioModel
    @ObservedObject private var store: WorkspaceStore
    @ObservedObject private var app: AppModel
    private var increasedContrast: Bool { a11yOverride?.increasedContrast ?? (contrast == .increased) }
    let kind: DocumentKind?
    @State private var query = ""
    @State private var filter = ""
    @State private var pinnedOnly = false
    @State private var selection: UUID?
    @State private var deleting: LibraryDocument?
    @State private var errorMessage: String?

    init(studio: StudioModel, kind: DocumentKind? = nil) {
        self.studio = studio; self.kind = kind
        _store = ObservedObject(wrappedValue: studio.store)
        _app = ObservedObject(wrappedValue: studio.app)
    }

    private var documents: [LibraryDocument] {
        store.state.documents.filter { document in
            (kind == nil || document.kind == kind) &&
            (filter.isEmpty || document.kind.rawValue == filter) &&
            (!pinnedOnly || document.pinned) &&
            (query.isEmpty || [document.title, document.transcript, document.result]
                .contains { $0.localizedStandardContains(query) })
        }.sorted { lhs, rhs in
            lhs.pinned != rhs.pinned ? lhs.pinned : lhs.updatedAt > rhs.updatedAt
        }
    }

    var body: some View {
        GeometryReader { geometry in
            VStack(spacing: 0) {
                if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil }.padding(16) }
                if geometry.size.width >= 864 {
                    HSplitView {
                        documentList.frame(minWidth: 320, idealWidth: 320, maxWidth: 360)
                        detail.frame(minWidth: 540, maxWidth: .infinity)
                    }
                } else if selection != nil {
                    VStack(alignment: .leading, spacing: 0) {
                        Button { selection = nil } label: { Label("문서 목록", systemImage: "chevron.left") }
                            .padding(16)
                        detail
                    }
                } else { documentList }
            }
        }
        .background(Color.white)
        .onChange(of: studio.lastDocumentID) { _, value in
            if let value, documents.contains(where: { $0.id == value }) { selection = value }
        }
        .onAppear {
            if let value = studio.lastDocumentID, documents.contains(where: { $0.id == value }) { selection = value }
        }
        .confirmationDialog("문서를 삭제할까요?", isPresented: Binding(
            get: { deleting != nil }, set: { if !$0 { deleting = nil } }
        ), titleVisibility: .visible) {
            Button("문서 삭제", role: .destructive) {
                guard let deleting else { return }
                do {
                    try app.deleteDocumentWithRecovery(deleting.id)
                    if selection == deleting.id { selection = nil }
                } catch { errorMessage = error.localizedDescription }
                self.deleting = nil
            }.disabled(studio.busy || app.busy)
            Button("취소", role: .cancel) { deleting = nil }
        } message: { Text("선택한 문서와 대화가 보관함에서 삭제됩니다.") }
        .onChange(of: store.state.documents.map(\.id)) { _, ids in
            if let selection, !ids.contains(selection) { self.selection = nil }
        }
    }

    private var documentList: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(kind == nil ? "문서 보관함" : "저장된 기록")
                    .font(kind == nil ? Theme.pageTitle : Theme.sectionTitle)
                Spacer()
                if kind == nil || kind == .assistant {
                Button { studio.importFiles() } label: { Label("가져오기", systemImage: "square.and.arrow.down") }
                    .disabled(studio.busy || app.busy || app.isFixture)
                }
            }
            Text("문서 검색").font(.system(size: 14, weight: .medium))
            TextField("제목 또는 문서 내용 검색", text: $query).textFieldStyle(.roundedBorder)
                .accessibilityLabel("문서 검색")
            HStack {
                if kind == nil {
                    Picker("종류", selection: $filter) {
                        Text("전체").tag("")
                        ForEach(DocumentKind.allCases, id: \.rawValue) { Text($0.title).tag($0.rawValue) }
                    }.labelsHidden().accessibilityLabel("문서 종류")
                }
                Toggle("고정만", isOn: $pinnedOnly).toggleStyle(.checkbox)
            }
            Text("\(documents.count)개 문서").font(.system(size: 14)).foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
            if documents.isEmpty {
                LibraryEmptyView(title: "표시할 문서가 없습니다", message: "검색 조건을 바꾸거나 오디오·동영상 파일을 가져오세요.", symbol: "doc.text.magnifyingglass")
            } else {
                List(selection: $selection) {
                    ForEach(documents) { document in
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(alignment: .firstTextBaseline, spacing: 6) {
                                if document.pinned { Image(systemName: "pin.fill").accessibilityLabel("고정됨") }
                                if document.requiresLocalOnly {
                                    Image(systemName: "lock.shield.fill")
                                        .foregroundStyle(selection == document.id ? Color.white : Theme.navy)
                                        .accessibilityLabel("로컬 전용")
                                }
                                if app.recoveryRecord(for: document) != nil {
                                    Image(systemName: "arrow.clockwise.circle")
                                        .foregroundStyle(selection == document.id ? Color.white : Theme.error)
                                        .accessibilityLabel("복구 가능")
                                }
                                Text(document.title.isEmpty ? "제목 없는 문서" : document.title)
                                    .font(.system(size: 17, weight: .medium)).lineLimit(2)
                            }
                            Text(document.transcript.isEmpty ? "아직 전사문이 없습니다." : document.transcript)
                                .font(.system(size: 14)).foregroundStyle(selection == document.id ? Color.white : Theme.muted).lineLimit(3)
                            HStack(spacing: 6) {
                                Text(document.kind.title)
                                if !document.appName.isEmpty {
                                    Text("· \(document.appName)")
                                }
                            }
                            .font(.system(size: 14)).foregroundStyle(selection == document.id ? Color.white : Theme.muted)
                            Text(document.updatedAt.formatted(WorkspaceFormat.dateTime))
                                .font(.system(size: 14)).foregroundStyle(selection == document.id ? Color.white : Theme.muted)
                        }
                        .padding(.vertical, 8).tag(document.id)
                        .contextMenu {
                            Button(document.pinned ? "고정 해제" : "고정") { togglePin(document) }
                            Button("삭제", role: .destructive) { deleting = document }.disabled(studio.busy || app.busy)
                        }
                    }
                }.listStyle(.inset)
            }
        }.padding(kind == nil ? contentInset : 0)
    }

    @ViewBuilder private var detail: some View {
        if let selection, store.state.documents.contains(where: { $0.id == selection }) {
            DocumentDetailView(studio: studio, documentID: selection).id(selection)
        } else if documents.isEmpty {
            LibraryEmptyView(title: "보관함이 비어 있습니다", message: "받아쓰기를 시작하거나 파일을 가져와 새 기록을 만드세요.", symbol: "doc.text")
        } else {
            LibraryEmptyView(title: "문서를 선택하세요", message: "전사문 편집, 오디오 재생, 요약과 질문을 한곳에서 할 수 있습니다.", symbol: "doc.text")
        }
    }

    private func togglePin(_ document: LibraryDocument) {
        do { try store.editDocument(document.id) { $0.pinned.toggle() } }
        catch { errorMessage = error.localizedDescription }
    }
}

private enum DictionaryFilter: String, CaseIterable, Identifiable {
    case all = "전체"
    case user = "직접 추가"
    case auto = "자동 승인"
    case candidates = "학습 후보"

    var id: String { rawValue }
}

struct DictionaryView: View {
    @Environment(\.workspaceContentInset) private var contentInset
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var store: WorkspaceStore
    private var increasedContrast: Bool { a11yOverride?.increasedContrast ?? (contrast == .increased) }
    @State private var query = ""
    @State private var selectedFilter: DictionaryFilter = .all
    @State private var editing: DictionaryTerm?
    @State private var editingCandidate: DictionaryCandidate?
    @State private var deleting: DictionaryTerm?
    @State private var errorMessage: String?
    @State private var notice = ""

    init(store: WorkspaceStore) {
        self.store = store
    }

    private var readyCandidates: [DictionaryCandidate] {
        store.pendingDictionaryCandidates.filter { candidate in
            query.isEmpty
                || candidate.rawSpan.localizedStandardContains(query)
                || candidate.polishedSpan.localizedStandardContains(query)
                || candidate.replacement.localizedStandardContains(query)
                || candidate.appBundleID.localizedStandardContains(query)
        }
    }

    private var terms: [DictionaryTerm] {
        store.state.terms
            .filter { term in
                let matchesQuery = query.isEmpty
                    || term.term.localizedStandardContains(query)
                    || term.replacement.localizedStandardContains(query)
                guard matchesQuery else { return false }
                switch selectedFilter {
                case .all: return true
                case .user: return term.source == .user
                case .auto: return term.source == .auto
                case .candidates: return false
                }
            }
            .sorted { $0.term.localizedStandardCompare($1.term) == .orderedAscending }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            ViewThatFits(in: .horizontal) {
                HStack { heading; Spacer(); actions }
                VStack(alignment: .leading, spacing: 12) { heading; actions }
            }
            Text("이름과 전문 용어를 등록하면 전사와 문장 처리에 활용합니다. 바꿀 표현은 선택사항입니다.")
                .font(.system(size: 14)).foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast)).fixedSize(horizontal: false, vertical: true)
            Text("단어·바꿀 표현 검색").font(.system(size: 14, weight: .medium))
            TextField("단어 또는 바꿀 표현 검색", text: $query).textFieldStyle(.roundedBorder)
                .accessibilityLabel("단어 또는 바꿀 표현 검색")

            Picker("사전 보기 필터", selection: $selectedFilter) {
                ForEach(DictionaryFilter.allCases) { item in
                    if item == .candidates {
                        Text("학습 후보 (\(store.pendingDictionaryCandidates.count))").tag(item)
                    } else {
                        Text(item.rawValue).tag(item)
                    }
                }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("사전 보기 필터")

            if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil } }
            if !notice.isEmpty { Text(notice).font(.system(size: 14)).foregroundStyle(Theme.muted).textSelection(.enabled) }

            if !readyCandidates.isEmpty && (selectedFilter == .all || selectedFilter == .candidates) {
                candidateReviewQueueSection
            }

            if selectedFilter == .candidates {
                if readyCandidates.isEmpty {
                    LibraryEmptyView(
                        title: "검토할 학습 후보가 없습니다",
                        message: "입력 후 5초 이내 같은 수정을 2회 이상 반복하면 이 기기 전용 검토 카드가 나타납니다.",
                        symbol: "sparkles.rectangle.stack"
                    )
                }
            } else if terms.isEmpty {
                LibraryEmptyView(title: "등록된 단어가 없습니다", message: "단어 추가 또는 CSV·JSON 가져오기로 시작하세요.", symbol: "character.book.closed")
            } else {
                List(terms) { term in
                    HStack(alignment: .top, spacing: 16) {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack(spacing: 8) {
                                Text(term.term).font(.system(size: 17, weight: .medium)).textSelection(.enabled)
                                Text(term.source == .auto ? "자동 승인" : "직접 추가")
                                    .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                                    .foregroundStyle(term.source == .auto ? Theme.navy : Theme.mutedOnInset)
                                    .padding(.horizontal, 8)
                                    .padding(.vertical, 2)
                                    .background(Theme.surface, in: Capsule())
                            }
                            if !term.replacement.isEmpty { Text("바꿀 표현: \(term.replacement)").fixedSize(horizontal: false, vertical: true) }
                            HStack(spacing: 8) {
                                Text("사용 \(term.uses)회")
                                if let lastUsedAt = term.lastUsedAt {
                                    Text("· 마지막 사용 \(lastUsedAt.formatted(WorkspaceFormat.dateTime))")
                                }
                            }
                            .font(.system(size: 14)).foregroundStyle(Theme.muted)
                        }
                        Spacer()
                        Button("편집") { editing = term }
                        Button("삭제", role: .destructive) { deleting = term }
                    }.padding(.vertical, 8)
                }.listStyle(.inset)
            }
        }.padding(contentInset)
        .sheet(item: $editing) { DictionaryTermEditor(store: store, term: $0) }
        .sheet(item: $editingCandidate) { candidate in
            CandidateApprovalEditor(
                store: store,
                candidate: candidate,
                onApproved: { term in
                    notice = "'\(term.term)' 단어를 개인 사전에 추가했습니다."
                },
                onError: { errorMessage = $0 }
            )
        }
        .confirmationDialog("단어를 삭제할까요?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("단어 삭제", role: .destructive) {
                guard let deleting else { return }
                do { try store.update { $0.terms.removeAll { $0.id == deleting.id }; $0.deleted[deleting.id] = Date() } }
                catch { errorMessage = error.localizedDescription }
                self.deleting = nil
            }
            Button("취소", role: .cancel) { deleting = nil }
        }
    }

    private var candidateReviewQueueSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("새로 학습할 단어 제안 (\(readyCandidates.count))")
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Label("이 기기 전용 · 동기화 제외", systemImage: "internaldrive")
                    .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                    .foregroundStyle(Theme.navy)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Theme.surface, in: Capsule())
                Spacer()
            }

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(readyCandidates) { candidate in
                        candidateReviewCard(candidate)
                    }
                }
            }
            .frame(maxHeight: selectedFilter == .candidates ? 420 : 210)
        }
    }

    private func candidateReviewCard(_ candidate: DictionaryCandidate) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 8) {
                Text("\(candidate.occurrences)회 수정")
                    .font(.system(size: Theme.minReadableFontSize, weight: .semibold))
                    .foregroundStyle(Theme.navy)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 2)
                    .background(Color.white, in: Capsule())
                    .overlay(Capsule().stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: 1))
                if !candidate.appBundleID.isEmpty {
                    Text(candidate.appBundleID)
                        .font(.system(size: Theme.minReadableFontSize, design: .monospaced))
                        .foregroundStyle(Theme.mutedOnInset)
                        .lineLimit(1)
                }
                Spacer()
                Button("무시") {
                    do {
                        try store.dismissEditMonitorCandidate(id: candidate.id)
                        notice = "'\(candidate.replacement)' 제안을 숨겼습니다."
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .accessibilityLabel("무시: \(candidate.rawSpan)에서 \(candidate.replacement)로 수정된 후보")

                Button("편집 후 승인") {
                    editingCandidate = candidate
                }
                .accessibilityLabel("편집 후 승인: \(candidate.rawSpan)에서 \(candidate.replacement)로 수정된 후보")

                Button("사전에 추가") {
                    do {
                        if let term = try store.approveEditMonitorCandidate(id: candidate.id) {
                            notice = "'\(term.term) → \(term.replacement)' 단어를 사전에 추가했습니다."
                        }
                    } catch {
                        errorMessage = error.localizedDescription
                    }
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel("사전에 추가: \(candidate.rawSpan)에서 \(candidate.replacement)로 수정된 후보")
            }

            HStack(alignment: .top, spacing: 12) {
                candidateColumn(title: "인식 원문", value: candidate.rawSpan)
                candidateColumn(title: "AI 정리", value: candidate.polishedSpan)
                candidateColumn(title: "내 수정", value: candidate.replacement, emphasized: true)
            }
        }
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    Theme.borderColor(increasedContrast: increasedContrast),
                    lineWidth: Theme.borderWidth(increasedContrast: increasedContrast)
                )
        )
    }

    private func candidateColumn(title: String, value: String, emphasized: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: Theme.minReadableFontSize))
                .foregroundStyle(Theme.mutedOnInset)
            Text(value)
                .font(.system(size: 14, weight: emphasized ? .semibold : .regular))
                .foregroundStyle(emphasized ? Theme.navy : Theme.ink)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private var heading: some View { Text("나만의 사전").font(Theme.pageTitle) }
    private var actions: some View {
        HStack(spacing: 8) {
            Button("가져오기", action: importTerms)
            Menu("내보내기") {
                Button("CSV") { exportTerms(json: false) }
                Button("JSON") { exportTerms(json: true) }
            }.fixedSize().disabled(store.state.terms.isEmpty)
            Button { editing = DictionaryTerm(term: "") } label: { Label("단어 추가", systemImage: "plus") }
                .buttonStyle(.borderedProminent)
        }
    }

    private func importTerms() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.commaSeparatedText, .json]
        panel.allowsMultipleSelection = false; panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
            guard size <= 8_000_000 else { throw DictionaryFileError.tooLarge }
            let data = try Data(contentsOf: url)
            let incoming = try url.pathExtension.lowercased() == "json"
                ? JSONDecoder().decode([DictionaryTerm].self, from: data) : DictionaryFile.csvTerms(data)
            guard incoming.count <= 10_000, incoming.allSatisfy({ !$0.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && $0.uses >= 0 }) else {
                throw DictionaryFileError.invalid
            }
            try store.update { state in
                for term in incoming {
                    if let index = state.terms.firstIndex(where: { $0.term.localizedCaseInsensitiveCompare(term.term) == .orderedSame }) {
                        state.terms[index].replacement = term.replacement
                        state.terms[index].updatedAt = Date()
                    } else {
                        var added = DictionaryTerm(term: term.term, replacement: term.replacement)
                        added.uses = term.uses; state.terms.append(added)
                    }
                }
            }
            notice = "\(incoming.count)개 단어를 가져왔습니다. 같은 단어의 바꿀 표현은 업데이트했습니다."
        } catch { errorMessage = error.localizedDescription }
    }

    private func exportTerms(json: Bool) {
        let panel = NSSavePanel(); panel.allowedContentTypes = json ? [.json] : [.commaSeparatedText]
        panel.nameFieldStringValue = json ? "VoiceDraft-dictionary.json" : "VoiceDraft-dictionary.csv"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            let data: Data
            if json {
                let encoder = JSONEncoder(); encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
                data = try encoder.encode(store.state.terms)
            } else { data = Data(DictionaryFile.csv(store.state.terms).utf8) }
            try data.write(to: url, options: .atomic); notice = "사전을 내보냈습니다."
        } catch { errorMessage = error.localizedDescription }
    }
}

private struct DictionaryTermEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: WorkspaceStore
    @State var term: DictionaryTerm
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("단어 편집").font(Theme.pageTitle)
            TextField("단어", text: $term.term).textFieldStyle(.roundedBorder)
            TextField("바꿀 표현 (선택)", text: $term.replacement).textFieldStyle(.roundedBorder)
            if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil } }
            HStack {
                Spacer(); Button("취소", role: .cancel) { dismiss() }
                Button("저장", action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(term.term.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 480)
    }

    private func save() {
        term.term = term.term.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !store.state.terms.contains(where: { $0.id != term.id && $0.term.localizedCaseInsensitiveCompare(term.term) == .orderedSame }) else {
            errorMessage = "이미 등록된 단어입니다. 기존 단어를 편집하세요."; return
        }
        do {
            term.updatedAt = Date()
            try store.update { state in
                if let index = state.terms.firstIndex(where: { $0.id == term.id }) { state.terms[index] = term }
                else { state.terms.append(term) }
            }
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }
}

private struct CandidateApprovalEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: WorkspaceStore
    let candidate: DictionaryCandidate
    let onApproved: (DictionaryTerm) -> Void
    let onError: (String) -> Void

    @State private var editedTerm: String
    @State private var editedReplacement: String

    init(
        store: WorkspaceStore,
        candidate: DictionaryCandidate,
        onApproved: @escaping (DictionaryTerm) -> Void,
        onError: @escaping (String) -> Void
    ) {
        self.store = store
        self.candidate = candidate
        self.onApproved = onApproved
        self.onError = onError
        let defaultTerm = candidate.rawSpan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? candidate.polishedSpan
            : candidate.rawSpan
        _editedTerm = State(initialValue: defaultTerm)
        _editedReplacement = State(initialValue: candidate.replacement)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("학습 후보 편집 후 승인").font(Theme.pageTitle)
            Text("이 기기에서 \(candidate.occurrences)회 수정된 후보를 확인한 뒤 개인 사전에 추가합니다.")
                .font(.system(size: 14))
                .foregroundStyle(Theme.muted)
            TextField("인식 원문 (사전 등록 단어)", text: $editedTerm).textFieldStyle(.roundedBorder)
            TextField("바꿀 표현", text: $editedReplacement).textFieldStyle(.roundedBorder)
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                Button("사전에 추가") {
                    do {
                        if let term = try store.approveEditMonitorCandidate(
                            id: candidate.id,
                            editedTerm: editedTerm,
                            editedReplacement: editedReplacement
                        ) {
                            onApproved(term)
                        }
                        dismiss()
                    } catch {
                        onError(error.localizedDescription)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(editedTerm.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 480)
    }
}

enum DictionaryFileError: LocalizedError {
    case invalid, tooLarge
    var errorDescription: String? {
        switch self {
        case .invalid: "사전 파일 형식이 올바르지 않습니다. CSV는 term,replacement,uses 열을 사용하고 JSON은 단어 배열을 사용하세요."
        case .tooLarge: "사전 파일은 8 MB 이하만 가져올 수 있습니다."
        }
    }
}

enum DictionaryFile {
    static func csvTerms(_ data: Data) throws -> [DictionaryTerm] {
        guard let decoded = String(data: data, encoding: .utf8) else { throw DictionaryFileError.invalid }
        let text = decoded.hasPrefix("\u{FEFF}") ? String(decoded.dropFirst()) : decoded
        var rows: [[String]] = [], row: [String] = [], field = "", quoted = false, closedQuote = false
        let chars = Array(text); var index = 0
        func finishField() { row.append(field); field = ""; closedQuote = false }
        func finishRow() { finishField(); if row.contains(where: { !$0.isEmpty }) { rows.append(row) }; row = [] }
        while index < chars.count {
            let char = chars[index]
            if quoted {
                if char == "\"" {
                    if index + 1 < chars.count && chars[index + 1] == "\"" { field.append("\""); index += 1 }
                    else { quoted = false; closedQuote = true }
                } else { field.append(char) }
            } else if char == "," { finishField() }
            else if char == "\n" || char == "\r" || char == "\r\n" {
                finishRow()
                if char == "\r", index + 1 < chars.count, chars[index + 1] == "\n" { index += 1 }
            } else if char == "\"" {
                guard field.isEmpty && !closedQuote else { throw DictionaryFileError.invalid }; quoted = true
            } else {
                guard !closedQuote else { throw DictionaryFileError.invalid }; field.append(char)
            }
            index += 1
        }
        guard !quoted else { throw DictionaryFileError.invalid }
        if !field.isEmpty || !row.isEmpty || closedQuote { finishRow() }
        if let header = rows.first, header.first?.lowercased() == "term" { rows.removeFirst() }
        return try rows.map { cells in
            guard (1...3).contains(cells.count), !cells[0].trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { throw DictionaryFileError.invalid }
            var term = DictionaryTerm(term: cells[0].trimmingCharacters(in: .whitespacesAndNewlines), replacement: cells.count > 1 ? cells[1] : "")
            if cells.count > 2 && !cells[2].isEmpty {
                guard let count = Int(cells[2]), count >= 0 else { throw DictionaryFileError.invalid }; term.uses = count
            }
            return term
        }
    }

    static func csv(_ terms: [DictionaryTerm]) -> String {
        func quote(_ value: String) -> String { "\"" + value.replacingOccurrences(of: "\"", with: "\"\"") + "\"" }
        return "term,replacement,uses\r\n" + terms.map { "\(quote($0.term)),\(quote($0.replacement)),\($0.uses)" }.joined(separator: "\r\n")
    }
}

struct LibraryNotice: View {
    let message: String
    var dismiss: (() -> Void)? = nil
    init(_ message: String, dismiss: (() -> Void)? = nil) { self.message = message; self.dismiss = dismiss }
    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Label(message, systemImage: "exclamationmark.circle").foregroundStyle(Theme.error)
                .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
            if let dismiss {
                Spacer(); Button(action: dismiss) { Image(systemName: "xmark") }.buttonStyle(.plain).accessibilityLabel("오류 닫기")
            }
        }.font(.system(size: 14))
    }
}

struct LibraryEmptyView: View {
    let title: String
    let message: String
    let symbol: String
    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: symbol).font(.system(size: 28)).foregroundStyle(Theme.muted)
            Text(title).font(.system(size: 17, weight: .semibold))
            Text(message).font(.system(size: 14)).foregroundStyle(Theme.muted)
                .multilineTextAlignment(.center).fixedSize(horizontal: false, vertical: true)
        }.padding(32).frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
