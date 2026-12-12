import AppKit
import SwiftUI
import VoiceDraftCore

enum WorkspacePage: String, CaseIterable, Identifiable {
    case dictation, history, dictionary, snippets, commands, meetings, translation, clipboard, capture, assistant, memory, settings
    var id: String { rawValue }
    var title: String {
        switch self {
        case .dictation: "받아쓰기"; case .history: "보관함"; case .dictionary: "개인 사전"; case .snippets: "스니펫"; case .commands: "사용자 명령"
        case .meetings: "회의"; case .translation: "실시간 번역"; case .clipboard: "클립보드"; case .capture: "화면 캡처"
        case .assistant: "AI 도우미"; case .memory: "문체와 메모리"; case .settings: "설정"
        }
    }
    var symbol: String {
        switch self {
        case .dictation: "mic"; case .history: "books.vertical"; case .dictionary: "character.book.closed"; case .snippets: "text.badge.plus"; case .commands: "command"
        case .meetings: "person.2"; case .translation: "captions.bubble"; case .clipboard: "clipboard"; case .capture: "viewfinder"
        case .assistant: "sparkles"; case .memory: "text.alignleft"; case .settings: "gearshape"
        }
    }
}

struct WorkspaceView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var studio: StudioModel
    @ObservedObject var store: WorkspaceStore
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @State private var page: WorkspacePage?
    @State private var columns: NavigationSplitViewVisibility = .all
    @State private var didStart = false

    private var increasedContrast: Bool {
        a11yOverride?.increasedContrast ?? (contrast == .increased)
    }
    init(app: AppModel, initialPage: WorkspacePage = .dictation) {
        self.app = app; studio = app.studio; store = app.library
        _page = State(initialValue: initialPage)
    }

    @State private var captureSequence = 0

    var body: some View {
        workspace
            .frame(minWidth: 900, minHeight: 640)
            .background(WindowAppearanceAccessor(appearanceName: .aqua, disablePersistence: app.isFixture))
            .sheet(isPresented: $app.settingsPresented) {
                SettingsView(model: app)
                    .frame(width: 720, height: 720)
                    .background(WindowAppearanceAccessor(appearanceName: .aqua, disablePersistence: app.isFixture))
            }
            .sheet(isPresented: $app.onboardingPresented) {
                OnboardingView(app: app) { app.onboardingPresented = false }
                    .background(WindowAppearanceAccessor(appearanceName: .aqua, disablePersistence: app.isFixture))
            }
            .task { startWorkspace() }
            .onChange(of: app.requestedPage) { _, _ in routeRequestedPage() }
            .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didDeactivateApplicationNotification), perform: rememberTarget)
    }

    private var workspace: some View {
        NavigationSplitView(columnVisibility: $columns) {
            sidebar
                .toolbar(removing: .sidebarToggle)
                .navigationSplitViewColumnWidth(min: Theme.sidebarWidth, ideal: Theme.sidebarWidth, max: Theme.sidebarWidth)
        } detail: {
            VStack(spacing: 0) {
                notices
                activity
                StudioFeedbackView(studio: studio)
                GeometryReader { geometry in
                    selectedPage
                        .environment(\.workspaceContentInset, Theme.contentInset(for: geometry.size.width))
                        .frame(width: geometry.size.width, height: geometry.size.height, alignment: .topLeading)
                }
            }.background(Color.white).foregroundStyle(Theme.ink)
        }
        // Share pane backgrounds with the titlebar so native toolbar overlap cannot shift the split edge.
        .toolbarBackground(.hidden, for: .windowToolbar)
        .toolbar {
            ToolbarItem(placement: .navigation) {
                Button {
                    columns = columns == .detailOnly ? .all : .detailOnly
                } label: {
                    Label(columns == .detailOnly ? "사이드바 펼치기" : "사이드바 접기", systemImage: "sidebar.left")
                        .labelStyle(.iconOnly).foregroundStyle(.white).padding(6)
                        .background(Theme.selected, in: RoundedRectangle(cornerRadius: 6))
                }
                .buttonStyle(.plain)
                .keyboardShortcut("s", modifiers: [.control, .command])
                .help(columns == .detailOnly ? "사이드바 펼치기 (⌃⌘S)" : "사이드바 접기 (⌃⌘S)")
                .accessibilityLabel(columns == .detailOnly ? "사이드바 펼치기" : "사이드바 접기")
            }
        }
    }

    private var sidebar: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(spacing: 12) {
                Image(systemName: "waveform").font(.system(size: 28, weight: .medium))
                VStack(alignment: .leading, spacing: 4) {
                    Text("VoiceDraft").font(.system(size: 17, weight: .semibold))
                    Text("음성 작업 공간").font(.system(size: 14)).foregroundStyle(.white.opacity(increasedContrast ? 0.92 : 0.78))
                }
            }.foregroundStyle(.white).padding(.horizontal, 24).padding(.top, 24).padding(.bottom, 16)
            List(selection: $page) {
                sidebarGroup("작업 공간", pages: [.dictation, .history, .meetings, .translation])
                sidebarGroup("도구", pages: [.clipboard, .capture, .assistant])
                sidebarGroup("개인 설정", pages: [.dictionary, .snippets, .memory, .commands])
            }
            .listStyle(.sidebar).scrollContentBackground(.hidden).tint(Theme.selected)
            .background(Theme.navy)
            Divider().overlay(Color.white.opacity(increasedContrast ? 0.65 : 0.16))
            VStack(alignment: .leading, spacing: 8) {
                Toggle(isOn: app.localOnlyBinding) {
                    Label("로컬 전용 (외부 전송 차단)", systemImage: app.isEffectiveLocalOnly ? "lock.shield.fill" : "lock.open")
                        .font(.system(size: 13, weight: .medium))
                }
                .toggleStyle(.switch)
                .controlSize(.small)
                .disabled(app.isFixture)
                .accessibilityLabel("로컬 전용 외부 전송 차단")

                HStack {
                    Label("내 기기에 저장", systemImage: "internaldrive").font(.system(size: 12))
                    Spacer()
                    Button("설정…") {
                        page = .settings
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 12, weight: .semibold))
                    .accessibilityLabel("설정 열기")
                }
            }.foregroundStyle(.white).padding(16).frame(maxWidth: .infinity, alignment: .leading)
        }
        .frame(minWidth: Theme.sidebarWidth)
        .background(Theme.navy.ignoresSafeArea())
    }

    private func sidebarGroup(_ title: String, pages: [WorkspacePage]) -> some View {
        Section {
            ForEach(pages) { item in
                HStack(spacing: 6) {
                    Label { Text(item.title) } icon: { Image(systemName: item.symbol).foregroundStyle(.white) }
                    if item == .dictionary, !store.pendingDictionaryCandidates.isEmpty {
                        Spacer()
                        Text("\(store.pendingDictionaryCandidates.count)")
                            .font(.system(size: Theme.minReadableFontSize, weight: .semibold, design: .monospaced))
                            .foregroundStyle(Theme.navy)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1)
                            .background(Color.white.opacity(0.92), in: Capsule())
                            .accessibilityLabel("검토 대기 학습 후보 \(store.pendingDictionaryCandidates.count)개")
                    }
                }
                .font(.system(size: 14, weight: page == item ? .semibold : .regular))
                .foregroundStyle(.white).padding(.vertical, 4).tag(item)
                .listItemTint(.fixed(.white))
                .listRowBackground(page == item ? Theme.selected : Theme.navy)
            }
        } header: {
            Text(title).font(.system(size: 14, weight: .medium)).foregroundStyle(.white.opacity(increasedContrast ? 0.95 : 0.72))
        }
    }

    @ViewBuilder private var selectedPage: some View {
        Self.pageView(for: page ?? .dictation, app: app, studio: studio, store: store)
    }

    @ViewBuilder
    private static func pageView(
        for page: WorkspacePage,
        app: AppModel,
        studio: StudioModel,
        store: WorkspaceStore
    ) -> some View {
        switch page {
        case .dictation: ContentView(model: app)
        case .history: LibraryBrowserView(studio: studio)
        case .dictionary: DictionaryView(store: store)
        case .snippets: SnippetsView(studio: studio)
        case .commands: CommandsView(studio: studio)
        case .meetings: MeetingPage(studio: studio, translation: false)
        case .translation: MeetingPage(studio: studio, translation: true)
        case .clipboard: ClipboardPage(studio: studio, clipboard: studio.clipboard, store: store)
        case .capture: CapturePage(studio: studio, screen: studio.screen)
        case .assistant: AssistantPage(studio: studio)
        case .memory: MemoryProfilesView(studio: studio)
        case .settings: SettingsView(model: app)
        }
    }

    @MainActor
    static func makeOffscreenPagePreview(app: AppModel, page: WorkspacePage, size: CGSize) -> AnyView {
        AnyView(OffscreenWorkspacePreview(app: app, page: page, size: size))
    }

    private struct OffscreenWorkspacePreview: View {
        @ObservedObject var app: AppModel
        let page: WorkspacePage
        let size: CGSize
        @Environment(\.colorSchemeContrast) private var contrast
        @Environment(\.accessibilityDisplayOverride) private var a11yOverride

        var body: some View {
            let increasedContrast = a11yOverride?.increasedContrast ?? (contrast == .increased)
            let sidebarWidth = Theme.sidebarWidth
            let detailWidth = max(400, size.width - sidebarWidth)
            HStack(spacing: 0) {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        Image(systemName: "waveform").font(.system(size: 28, weight: .medium))
                        VStack(alignment: .leading, spacing: 4) {
                            Text("VoiceDraft").font(.system(size: 17, weight: .semibold))
                            Text("음성 작업 공간").font(.system(size: 14))
                                .foregroundStyle(.white.opacity(increasedContrast ? 0.95 : 0.78))
                        }
                    }
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24)
                    .padding(.top, 24)
                    .padding(.bottom, 12)
                    Text(page.title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 24)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(Theme.selected)
                        .overlay(
                            Rectangle()
                                .stroke(Theme.highContrastBorderDark, lineWidth: increasedContrast ? 1.5 : 0)
                        )
                    Spacer()
                    Divider().overlay(Color.white.opacity(increasedContrast ? 0.75 : 0.16))
                    Label("로컬 전용 (외부 전송 차단)", systemImage: app.isEffectiveLocalOnly ? "lock.shield.fill" : "lock.open")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.white.opacity(increasedContrast ? 0.95 : 0.85))
                        .padding(.horizontal, 24)
                        .padding(.bottom, 16)
                }
                .frame(width: sidebarWidth, height: size.height)
                .background(Theme.navy)

                if increasedContrast {
                    Rectangle()
                        .fill(Theme.highContrastBorderDark)
                        .frame(width: 2)
                }

                WorkspaceView.pageView(for: page, app: app, studio: app.studio, store: app.library)
                    .environment(\.workspaceContentInset, Theme.contentInset(for: increasedContrast ? detailWidth - 2 : detailWidth))
                    .frame(width: increasedContrast ? detailWidth - 2 : detailWidth, height: size.height, alignment: .topLeading)
                    .background(Color.white)
                    .foregroundStyle(Theme.ink)
            }
            .frame(width: size.width, height: size.height)
        }
    }

    @ViewBuilder private var notices: some View {
        if let error = store.loadError {
            HStack(alignment: .top, spacing: 8) {
                Label("보관함을 열지 못했습니다: " + error, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                Spacer(); Button("설정에서 확인") { page = .settings }
            }.foregroundStyle(Theme.error).padding(12).background(Theme.errorSurface)
        }
    }

    @ViewBuilder private var activity: some View {
        if app.busy && page != .dictation {
            HStack(spacing: 12) {
                Label(app.status, systemImage: app.phase == .recording ? "record.circle.fill" : "waveform")
                    .fixedSize(horizontal: false, vertical: true)
                if app.phase != .recording { ProgressView().controlSize(.small) }
                Spacer()
                if app.phase == .recording { Button("녹음 마치기", action: app.toggleRecording).disabled(app.isFixture) }
                Button("취소", action: app.cancel).disabled(app.isFixture)
            }.padding(12).background(.quaternary)
        }
    }

    private func startWorkspace() {
        guard !didStart else { return }; didStart = true
        let args = ProcessInfo.processInfo.arguments
        if let index = args.firstIndex(of: "--qa-page"), args.indices.contains(index + 1) { page = WorkspacePage(rawValue: args[index + 1]) ?? .dictation }
        routeRequestedPage()
        guard !app.isFixture else { return }
        app.installHotkey(); studio.clipboard.startMonitoring(); app.settings.start(); studio.meetings.start()
        app.onboardingPresented = !UserDefaults.standard.bool(forKey: "onboardingComplete")
    }

    private func routeRequestedPage() {
        guard let request = app.requestedPage else { return }
        if let requested = WorkspacePage(rawValue: request) { page = requested }
        app.requestedPage = nil
    }

    private func rememberTarget(_ notification: Notification) {
        guard !app.isFixture,
              let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
              application.processIdentifier != ProcessInfo.processInfo.processIdentifier else { return }
        captureSequence &+= 1
        let seq = captureSequence
        let pid = application.processIdentifier
        let bundleID = application.bundleIdentifier
        let name = application.localizedName ?? "이전 앱"
        Task { @MainActor in
            await app.capturePreviousTarget(pid: pid, bundleIdentifier: bundleID, appName: name, sequence: seq)
        }
    }

}

private struct MeetingPage: View {
    @Environment(\.workspaceContentInset) private var contentInset
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var studio: StudioModel
    @ObservedObject private var capture: MediaCapture
    @ObservedObject private var meetings: MeetingContext
    let translation: Bool
    @State private var started: Date?
    private var increasedContrast: Bool { a11yOverride?.increasedContrast ?? (contrast == .increased) }
    init(studio: StudioModel, translation: Bool) {
        self.studio = studio; capture = studio.capture; meetings = studio.meetings; self.translation = translation
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                VStack(alignment: .leading, spacing: 8) {
                    Text(translation ? "실시간 번역" : "회의를 기록하세요").font(Theme.pageTitle)
                    Text(translation ? "말한 내용을 기록하고 선택한 언어로 번역합니다." : "마이크와 시스템 음성을 나눠 저장하고 약 15초마다 전사합니다.")
                        .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                }; Spacer()
                Button("파일 가져오기", action: studio.importFiles).disabled(studio.busy || studio.app.isFixture)
            }
            if let candidate = meetings.candidateApp {
                Label(candidate, systemImage: "video").foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            }
            if !meetings.upcoming.isEmpty {
                DisclosureGroup("예정된 회의 \(meetings.upcoming.count)개") {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 12) {
                            ForEach(meetings.upcoming) { meeting in
                                HStack(alignment: .top, spacing: 12) {
                                    VStack(alignment: .leading, spacing: 4) {
                                        Text(meeting.title).fixedSize(horizontal: false, vertical: true)
                                        Text(meeting.start, style: .time).font(.system(size: 14)).foregroundStyle(Theme.muted)
                                    }
                                    Spacer()
                                    if let url = meeting.joinURL { Link("회의 열기", destination: url) }
                                }
                            }
                        }.padding(.top, 8)
                    }.frame(maxHeight: 160)
                }
            }
            if let error = meetings.errorMessage {
                Label(error, systemImage: "calendar.badge.exclamationmark")
                    .foregroundStyle(Theme.error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Picker("녹음 소스", selection: $studio.source) { ForEach(CaptureSource.allCases) { Text($0.title).tag($0) } }
                        .frame(maxWidth: 330)
                        .accessibilityLabel("녹음 소스")
                    Toggle("화면 비디오도 저장", isOn: $studio.includeVideo)
                }
                if translation {
                    HStack {
                        Text("번역 언어")
                        TextField("번역 언어", text: $studio.targetLanguage).textFieldStyle(.roundedBorder).frame(width: 180)
                            .accessibilityLabel("번역 언어")
                    }
                }
            }.disabled(studio.busy)
            if !studio.isFinalizing {
            HStack {
                if studio.recordingID == nil {
                    Button(translation ? "번역 시작" : "회의 녹음 시작") { started = .now; studio.startMeeting(translation: translation) }.buttonStyle(.borderedProminent).disabled(studio.busy || studio.app.busy || studio.app.isFixture)
                } else {
                    Label("녹음 중", systemImage: "record.circle.fill").foregroundStyle(Theme.error)
                    if let started { Text(started, style: .timer).monospacedDigit() }
                    Button(capture.paused ? "계속 녹음" : "일시 정지") { capture.setPaused(!capture.paused) }
                    Button("마치고 저장") { Task { await studio.stopMeeting() } }.buttonStyle(.borderedProminent)
                    if translation { Button("자막 창") { studio.subtitles.show() } }
                }
            }
            }
            if let error = capture.errorMessage {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(Theme.error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
            }
            if studio.recoveryID != nil {
                Button("이전 녹음 저장 다시 시도") { Task { await studio.recoverCapture() } }
                    .disabled(studio.busy || studio.app.isFixture)
            }
            if !studio.liveText.isEmpty { Text(studio.liveText).textSelection(.enabled).frame(maxWidth: .infinity, alignment: .leading).padding().background(.quaternary) }
            if translation && !studio.translatedText.isEmpty { Text(studio.translatedText).font(.title2).textSelection(.enabled) }
            LibraryBrowserView(studio: studio, kind: translation ? .translation : .meeting)
        }.padding(contentInset)
    }
}

private struct ClipboardPage: View {
    @Environment(\.workspaceContentInset) private var contentInset
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var studio: StudioModel
    @ObservedObject var clipboard: ClipboardModel
    @ObservedObject var store: WorkspaceStore
    @State private var search = ""
    @State private var pasting = false
    @State private var insertionMessage = ""
    @State private var selected: Set<UUID> = []
    private var increasedContrast: Bool { a11yOverride?.increasedContrast ?? (contrast == .increased) }
    private var selectedClips: [ClipboardEntry] {
        store.state.clips.filter { selected.contains($0.id) }.sorted { $0.updatedAt > $1.updatedAt }
    }
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("클립보드").font(Theme.pageTitle)
            HStack {
                Toggle("복사 기록 수집", isOn: $clipboard.enabled).disabled(studio.app.isFixture)
                Spacer()
                Button("현재 클립보드 저장") { action { try clipboard.captureCurrent() } }.disabled(studio.app.isFixture)
            }
            Text("보안 입력·비공개 표시 항목은 건너뜁니다. 수집은 이 기기에서만 실행됩니다.")
                .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
            Text("붙여넣기는 마지막으로 사용한 앱의 입력 위치에 선택한 입력 방식으로 요청합니다.")
                .font(.system(size: 14)).foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast)).fixedSize(horizontal: false, vertical: true)
            Text("클립보드 내용 검색").font(.system(size: 14, weight: .medium))
            TextField("내용 검색", text: $search).textFieldStyle(.roundedBorder)
                .accessibilityLabel("클립보드 내용 검색")
            HStack(spacing: 8) {
                Button("선택 항목 복사 (\(selectedClips.count))") { action { try clipboard.copy(entries: selectedClips) } }
                    .disabled(selectedClips.isEmpty || studio.app.isFixture)
                Button("선택한 글 붙여넣기") { paste(selectedClips.map(\.text).joined(separator: "\n")) }
                    .disabled(selectedClips.isEmpty || selectedClips.contains { $0.kind != .text } || pasting || studio.busy || studio.app.busy || studio.app.isFixture)
                    .help("텍스트 항목만 선택하면 줄바꿈으로 이어 붙입니다.")
                Button("선택 해제") { selected.removeAll() }.disabled(selected.isEmpty)
            }
            if let error = clipboard.errorMessage { Text(error).foregroundStyle(Theme.error).textSelection(.enabled) }
            if !insertionMessage.isEmpty { Text(insertionMessage).textSelection(.enabled).fixedSize(horizontal: false, vertical: true) }
            List(store.state.clips.filter { search.isEmpty || $0.text.localizedCaseInsensitiveContains(search) }.sorted { $0.updatedAt > $1.updatedAt }) { clip in
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Toggle("항목 선택", isOn: Binding(get: { selected.contains(clip.id) }, set: { value in
                            if value { selected.insert(clip.id) } else { selected.remove(clip.id) }
                        })).labelsHidden().toggleStyle(.checkbox).accessibilityLabel("클립보드 항목 선택")
                        Label(clip.sourceApp.isEmpty ? clip.kind.rawValue : clip.sourceApp, systemImage: clip.pinned ? "pin.fill" : "doc.on.clipboard")
                        Spacer(); Text(clip.updatedAt, style: .date).foregroundStyle(Theme.muted)
                    }
                    if clip.kind == .image, let asset = clip.asset, let url = try? store.assetURL(asset), let image = NSImage(contentsOf: url) { Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 170) }
                    Text(clip.text.isEmpty ? "\(clip.kind.rawValue) 항목" : clip.text).lineLimit(6).textSelection(.enabled)
                    HStack {
                        Button("복사") { action { try clipboard.copy(clip) } }.disabled(studio.app.isFixture)
                        Button(clip.pinned ? "고정 해제" : "고정") { action { try clipboard.togglePin(clip.id) } }
                        Button("삭제", role: .destructive) { action { try clipboard.delete(clip.id) } }
                        if clip.kind == .text {
                            Button("원래 앱에 붙여넣기") { paste(clip.text) }
                                .disabled(pasting || studio.busy || studio.app.busy || studio.app.isFixture || clip.text.isEmpty)
                            Button("AI로 정리") { Task { await studio.assistant(prompt: "이 내용을 간결하게 정리하세요.", image: nil, text: clip.text) } }
                                .disabled(studio.busy || studio.app.busy || studio.app.isFixture)
                        }
                    }
                }.padding(.vertical, 8)
            }.overlay { if store.state.clips.isEmpty { ContentUnavailableView("복사 기록이 없습니다", systemImage: "clipboard", description: Text("수집을 켜거나 현재 클립보드를 저장하세요.")) } }
        }.padding(contentInset)
            .onChange(of: store.state.clips.map(\.id)) { _, ids in selected.formIntersection(Set(ids)) }
    }
    private func action(_ body: () throws -> Void) { do { try body() } catch { clipboard.errorMessage = error.localizedDescription } }
    private func paste(_ text: String) {
        guard !studio.app.isFixture else { return }
        guard let target = studio.app.previousTarget else {
            clipboard.errorMessage = "붙여넣을 앱의 입력 위치를 선택한 뒤 VoiceDraft로 돌아와 주세요."; return
        }
        let policy = studio.app.inputPolicy
        pasting = true; insertionMessage = ""
        Task {
            defer { pasting = false }
            let outcome = await studio.app.textInserter.activateAndInsert(text, target: target, policy: policy)
            insertionMessage = outcome.userMessage
        }
    }
}

private struct CapturePage: View {
    @Environment(\.workspaceContentInset) private var contentInset
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var studio: StudioModel
    @ObservedObject var screen: ScreenTools
    @State private var working = false
    var body: some View {
        let increasedContrast = a11yOverride?.increasedContrast ?? (contrast == .increased)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("화면 캡처와 OCR").font(Theme.pageTitle)
                Text("캡처 버튼을 누를 때만 화면을 읽습니다. 선택 영역·긴 화면·한국어 텍스트 인식을 지원합니다.")
                    .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                if !studio.app.isFixture && !CGPreflightScreenCaptureAccess(),
                   let screenURL = PermissionsMonitor.settingsURL(for: .screenRecording) {
                    HStack(spacing: 12) {
                        Label("화면 캡처를 사용하려면 macOS 화면 기록 권한을 허용하세요.", systemImage: "rectangle.dashed.badge.record")
                            .font(.system(size: Theme.minReadableFontSize))
                            .foregroundStyle(Theme.ink)
                        Spacer()
                        Button("화면 기록 권한 열기") {
                            NSWorkspace.shared.open(screenURL)
                        }
                        .buttonStyle(.bordered)
                    }
                    .padding(12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: Theme.borderWidth(increasedContrast: increasedContrast))
                    )
                }
                HStack {
                    Button("전체 화면") { capture(region: false) }; Button("영역 선택") { capture(region: true) }
                    Button("스크롤 캡처 · 4장") { run { _ = try await screen.scrollCapture() } }
                    Button("이미지 열기") { chooseImage() }
                    if working { ProgressView().controlSize(.small) }
                }.disabled(working || studio.app.isFixture)
                Text("화면 비디오는 회의·번역 탭의 ‘화면 비디오도 저장’에서 녹음과 함께 시작합니다.").font(.callout)
                    .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                if let url = screen.lastImage, let image = NSImage(contentsOf: url) {
                    Image(nsImage: image).resizable().scaledToFit().frame(maxHeight: 380)
                    HStack {
                        Button("텍스트 인식") { run { _ = try await screen.recognize(url) } }
                        Button("파일 보기") { NSWorkspace.shared.activateFileViewerSelecting([url]) }
                        Button("AI로 화면 설명") { Task { await studio.assistant(prompt: "화면의 핵심 내용과 필요한 조치를 한국어로 설명하세요.", image: url, text: screen.ocrText) } }.disabled(studio.busy)
                    }
                }
                Text("인식한 텍스트").font(.headline)
                PlainTextEditor(text: $screen.ocrText, editable: true, label: "인식한 텍스트").padding(8).frame(minHeight: 220)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: Theme.borderWidth(increasedContrast: increasedContrast))
                    )
                Button("텍스트 복사") { studio.app.copy(screen.ocrText) }.disabled(screen.ocrText.isEmpty)
            }.padding(contentInset)
        }
    }
    private func capture(region: Bool) { run { _ = try await screen.capture(region: region) } }
    private func run(_ body: @escaping @MainActor () async throws -> Void) { working = true; Task { do { try await body() } catch { studio.errorMessage = error.localizedDescription }; working = false } }
    private func chooseImage() {
        let panel = NSOpenPanel(); panel.allowedContentTypes = [.image]
        if panel.runModal() == .OK, let url = panel.url { run { _ = try await screen.recognize(url) } }
    }
}

private struct AssistantPage: View {
    @Environment(\.workspaceContentInset) private var contentInset
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var studio: StudioModel
    @State private var prompt = "선택한 내용을 한국어로 간결하게 정리해 주세요."
    @State private var input = ""
    @State private var image: URL?
    var body: some View {
        let increasedContrast = a11yOverride?.increasedContrast ?? (contrast == .increased)
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("AI 도우미").font(Theme.pageTitle)
                Text("선택한 글이나 직접 첨부한 화면을 활성 AI 엔진과 함께 처리합니다.")
                    .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                if studio.app.isEffectiveLocalOnly {
                    HStack(spacing: 10) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(Theme.navy)
                        Text("로컬 전용에서는 이 Mac의 Ollama로 텍스트만 처리할 수 있습니다.")
                            .font(.system(size: Theme.minReadableFontSize))
                            .foregroundStyle(Theme.ink)
                        Spacer()
                    }
                    .padding(12)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: Theme.borderWidth(increasedContrast: increasedContrast))
                    )
                }
                TextField("요청", text: $prompt)
                    .accessibilityLabel("도우미 요청")
                HStack {
                    Button("이전 앱의 선택 글 가져오기") {
                        Task { @MainActor in
                            if let target = studio.app.previousTarget {
                                input = await studio.app.axWorker.readSelectedText(for: target) ?? ""
                            }
                        }
                    }
                    Button("이미지 첨부") {
                        let panel = NSOpenPanel(); panel.allowedContentTypes = [.image]
                        if panel.runModal() == .OK { image = panel.url }
                    }
                    .disabled(studio.app.isEffectiveLocalOnly || studio.app.selectedLLMProvider == .ollamaLocal)
                    if let image { Text(image.lastPathComponent).lineLimit(1); Button("첨부 해제") { self.image = nil } }
                }
                PlainTextEditor(text: $input, editable: !studio.busy, label: "도우미 입력").padding(8).frame(minHeight: 180)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: Theme.borderWidth(increasedContrast: increasedContrast))
                    )
                Button("실행") { Task { await studio.assistant(prompt: prompt, image: image, text: input) } }.buttonStyle(.borderedProminent).disabled(studio.busy || studio.app.isFixture
                    || (studio.app.isEffectiveLocalOnly && !studio.app.canUseLocalOllama)
                    || (studio.app.selectedLLMProvider == .ollamaLocal && image != nil)
                    || (input.isEmpty && image == nil))
                LibraryBrowserView(studio: studio, kind: .assistant).frame(minHeight: 400)
            }.padding(contentInset)
        }
    }
}
