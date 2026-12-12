import AppKit
import Carbon
import SwiftUI
import VoiceDraftCore

struct SettingsView: View {
    @Environment(\.workspaceContentInset) private var contentInset
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var model: AppModel
    @ObservedObject private var settings: SettingsController
    @ObservedObject private var store: WorkspaceStore
    @ObservedObject private var permissions: PermissionsMonitor

    private var increasedContrast: Bool {
        a11yOverride?.increasedContrast ?? (contrast == .increased)
    }

    @State private var selectedTab = 0
    @State private var dictationWindow: RetentionWindow = .days30
    @State private var clipboardWindow: RetentionWindow = .days30
    @State private var shortcutConflictHint: String?
    @State private var axPickerPresented = false
    @State private var confirmDeleteQwen3 = false
    @State private var confirmPurgeDeleted = false
    @State private var confirmResetStats = false

    init(model: AppModel) {
        self.model = model
        _settings = ObservedObject(wrappedValue: model.settings)
        _store = ObservedObject(wrappedValue: model.library)
        _permissions = ObservedObject(wrappedValue: model.permissionsMonitor)
    }

    private var busyOperation: Bool {
        model.busy || model.studio.busy
    }

    private var effectiveLocalOnly: Bool {
        model.isEffectiveLocalOnly
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("설정")
                .font(Theme.pageTitle)
                .foregroundStyle(Theme.ink)
                .padding(.horizontal, contentInset)
                .padding(.top, 20)

            if !settings.message.isEmpty {
                HStack(spacing: 8) {
                    Text(settings.message)
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.ink)
                        .textSelection(.enabled)
                    Spacer()
                    Button {
                        settings.message = ""
                    } label: {
                        Image(systemName: "xmark")
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("설정 안내 닫기")
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
                .overlay(
                    RoundedRectangle(cornerRadius: 8)
                        .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: Theme.borderWidth(increasedContrast: increasedContrast))
                )
                .padding(.horizontal, contentInset)
            }

            Picker("설정 항목", selection: $selectedTab) {
                Text("일반·단축키").tag(0)
                Text("음성·AI 제공자").tag(1)
                Text("입력·개인정보").tag(2)
                Text("오디오·권한").tag(3)
                Text("보관·동기화").tag(4)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityLabel("설정 탭")
            .overlay(
                RoundedRectangle(cornerRadius: 6)
                    .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: increasedContrast ? 1.5 : 0)
            )
            .padding(.horizontal, contentInset)

            Group {
                switch selectedTab {
                case 0:
                    generalAndShortcutTab
                case 1:
                    providersAndKeysTab
                case 2:
                    insertionAndPrivacyTab
                case 3:
                    audioAndPermissionsTab
                default:
                    storageAndSyncTab
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.horizontal, max(12, contentInset - 12))
            .padding(.bottom, 16)
        }
        .onAppear {
            dictationWindow = store.state.retention.dictationWindow
            clipboardWindow = store.state.retention.clipboardWindow
            shortcutConflictHint = SystemShortcutConflictDetector.conflictWarning(
                keyCode: model.shortcutKey,
                carbonModifiers: model.shortcutModifiers
            )
            settings.refreshRecoveryStats()
            model.refreshMicrophones()
            if !model.isFixture {
                model.permissionsMonitor.refresh()
                Task { await settings.refreshKeychainStatus() }
            }
        }
        .confirmationDialog("삭제 대기 데이터와 복구 오디오를 영구 삭제할까요?", isPresented: $confirmPurgeDeleted, titleVisibility: .visible) {
            Button("지금 정리", role: .destructive) {
                _ = settings.purgeDeletedNow(includeBackupsAndSync: settings.purgeIncludeBackupsAndSync)
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text(settings.purgeIncludeBackupsAndSync
                 ? "보관함 이전 백업, 동기화 폴더 내 제거된 파일, 임시 복구 WAV가 영구 삭제됩니다."
                 : "삭제 대기 중인 에셋만 영구 정리합니다.")
        }
        .confirmationDialog("누적 생산성 통계를 초기화할까요?", isPresented: $confirmResetStats, titleVisibility: .visible) {
            Button("통계 초기화", role: .destructive) {
                settings.resetProductivityStats()
            }
            Button("취소", role: .cancel) {}
        } message: {
            Text("저장된 문서는 유지되며 글자수, 속도, 연속 기록만 0으로 초기화됩니다.")
        }
    }

    // MARK: - Tab 1: 일반·단축키

    private var generalAndShortcutTab: some View {
        Form {
            Section("받아쓰기 기본") {
                Picker("기본 다듬기", selection: model.modeBinding) {
                    ForEach(DictationMode.allCases) { item in
                        Text(item.title).tag(item)
                    }
                }
                .disabled(busyOperation)

                TextField("음성 입력 언어 코드 (예: ko, en, ja)", text: $model.inputLanguage)
                    .accessibilityLabel("음성 입력 언어 코드")
                    .disabled(busyOperation)

                Toggle("다듬은 문장을 커서에 자동 입력", isOn: $model.autoInsert)
                    .disabled(busyOperation)
            }

            Section("받아쓰기 단축키") {
                LabeledContent("전역 단축키") {
                    ShortcutRecorder(
                        keyCode: $model.shortcutKey,
                        modifiers: $model.shortcutModifiers,
                        fnHoldEnabled: $model.fnHoldOptIn,
                        onRecordingChange: { model.setShortcutRecordingActive($0) }
                    )
                    .onChange(of: model.shortcutKey) { _, _ in
                        refreshShortcutConflictHint()
                    }
                    .onChange(of: model.shortcutModifiers) { _, _ in
                        refreshShortcutConflictHint()
                    }
                    .onChange(of: model.fnHoldOptIn) { _, _ in
                        refreshShortcutConflictHint()
                    }
                }
                .disabled(busyOperation || model.isFixture)

                Toggle("Fn(Globe) 단독 길게 눌러 녹음 (입력 모니터링 권한 필요)", isOn: $model.fnHoldOptIn)
                    .disabled(busyOperation || model.isFixture)

                Toggle("더블 탭 핸즈프리 잠금 (빠르게 두 번 눌러 손 떼고 녹음 · 기본 꺼짐)", isOn: $model.doubleTapOptIn)
                    .disabled(busyOperation || model.isFixture)

                Toggle("한 번 눌러 핸즈프리 토글 (눌러 시작 · 다시 눌러 종료 · 기본 꺼짐)", isOn: $model.handsFreeOptIn)
                    .disabled(busyOperation || model.isFixture)

                if (model.fnHoldOptIn || model.doubleTapOptIn || model.handsFreeOptIn),
                   let globeURL = PermissionsMonitor.globeSettingsURL {
                    HStack {
                        Text("macOS 🌐 키 동작이 충돌하면 '아무 작업 안 함'으로 설정하세요. 외장 키보드의 Fn+F1~F12·미디어 키는 OS로 통과합니다.")
                            .font(.system(size: Theme.minReadableFontSize))
                            .foregroundStyle(Theme.mutedOnInset)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer()
                        Button("키보드 🌐 설정 열기") {
                            NSWorkspace.shared.open(globeURL)
                        }
                        .buttonStyle(.bordered)
                    }
                }

                if let hint = shortcutConflictHint {
                    Text(hint)
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            Section("플로팅 HUD 및 온보딩") {
                Toggle("대기 중 미니 플로팅 HUD 항상 표시", isOn: $model.idleHUDVisible)
                Toggle("녹음 중 실시간 부분 전사 미리보기", isOn: $model.wantsPartialHUDTranscript)
                Button("시작 가이드(온보딩) 다시 열기") {
                    model.onboardingPresented = true
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 2: 음성·AI 제공자

    private var qwen3Section: some View {
        Section("로컬 Qwen3-ASR (MLX) 모델 관리") {
            Picker("모델", selection: $model.qwen3ModelPreset) {
                ForEach(Qwen3ModelPreset.allCases) { preset in
                    let size = preset.approximateSizeDescription
                    Text(preset == .qwen3ASR17B8Bit ? "1.7B-8bit · \(size) 권장" : "0.6B-8bit · \(size)").tag(preset)
                }
            }
            .disabled(settings.qwen3Downloading || busyOperation)
            .onChange(of: model.qwen3ModelPreset) { _, _ in settings.qwen3StatusMessage = "" }
            HStack {
                Label(settings.qwen3Installed ? "설치됨" : "미설치", systemImage: settings.qwen3Installed ? "checkmark.circle" : "arrow.down.circle")
                    .foregroundStyle(Theme.navy)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Theme.surface, in: Capsule())
                if settings.qwen3InstalledBytes > 0 {
                    Text("캐시 포함 " + ByteCountFormatter.string(fromByteCount: settings.qwen3InstalledBytes, countStyle: .file))
                }
                Spacer()
                if settings.qwen3Downloading { ProgressView().controlSize(.small) }
                Button("다운로드") { Task { await settings.downloadSelectedQwen3Model() } }
                    .disabled(settings.qwen3Installed)
                Button("메모리 해제") { Task { await settings.unloadQwen3Model() } }
                Button("삭제", role: .destructive) { confirmDeleteQwen3 = true }
                    .disabled(settings.qwen3InstalledBytes == 0)
                    .confirmationDialog("선택한 모델과 캐시를 삭제할까요?", isPresented: $confirmDeleteQwen3) {
                        Button("삭제", role: .destructive) { Task { await settings.deleteSelectedQwen3Model() } }
                    }
            }
            .buttonStyle(.bordered)
            .disabled(model.isFixture || busyOperation || settings.qwen3Downloading)
            Text("다운로드를 누를 때만 Hugging Face에서 모델을 받습니다. 캐시 때문에 표시된 다운로드 용량보다 디스크 공간이 더 필요할 수 있습니다.")
                .font(.system(size: Theme.minReadableFontSize))
                .foregroundStyle(Theme.mutedOnInset)
            if !settings.qwen3StatusMessage.isEmpty { Text(settings.qwen3StatusMessage) }
        }
        .task { await settings.refreshQwen3Status() }
    }

    private var ollamaSection: some View {
        Section("Ollama 로컬 설정") {
            TextField("Base URL", text: $model.ollamaBaseURL, prompt: Text("http://127.0.0.1:11434"))
            Text("로컬 전용 모드에서는 Ollama 서버에 OLLAMA_NO_CLOUD=1을 설정하고 재시작하세요. 클라우드 모델과 설치 여부를 확인할 수 없는 모델은 차단됩니다.")
                .foregroundStyle(Theme.muted)
            TextField("모델명", text: $model.ollamaModelName, prompt: Text("qwen3:8b"))
            Toggle("이 Mac 밖의 Ollama 서버 허용", isOn: Binding(
                get: { !effectiveLocalOnly && model.ollamaAllowNonLoopback },
                set: { model.ollamaAllowNonLoopback = $0 }
            ))
            .disabled(effectiveLocalOnly)
            if effectiveLocalOnly {
                Label("로컬 전용에서는 loopback 주소(127.0.0.1, localhost, ::1)만 허용합니다. 커서 주변 문맥은 보내지 않습니다.", systemImage: "lock.shield.fill")
                    .foregroundStyle(Theme.navy)
                if !model.isValidLoopbackOllamaConfigured {
                    Text("이 주소는 차단됩니다. 받아쓰기 원문을 유지하고 AI 명령을 실행하지 않습니다.")
                        .foregroundStyle(Theme.error)
                }
            } else if model.ollamaAllowNonLoopback {
                Text("외부 서버를 지정하면 전사문과 입력한 글이 이 Mac 밖으로 전송될 수 있습니다.")
                    .foregroundStyle(Theme.error)
            }
            HStack {
                Button("연결 테스트 / 설치 모델 불러오기") { Task { await settings.testOllamaConnection() } }
                    .disabled(model.isFixture || settings.ollamaTesting)
                if settings.ollamaTesting { ProgressView().controlSize(.small) }
                Text(settings.ollamaStatusMessage)
            }
            if !settings.ollamaTags.isEmpty {
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), alignment: .leading)], alignment: .leading) {
                    ForEach(settings.ollamaTags, id: \.self) { tag in
                        Button(tag) { model.ollamaModelName = tag }
                            .buttonStyle(.bordered)
                            .tint(model.ollamaModelName == tag ? Theme.navy : nil)
                    }
                }
            }
        }
        .disabled(busyOperation)
    }

    private var providersAndKeysTab: some View {
        Form {
            Section {
                LocalOnlyShieldBadge(
                    isLocalOnly: model.localOnlyBinding,
                    disabled: busyOperation
                )
            }

            Section("음성 인식 (Multi-STT)") {
                Picker("기본 STT 제공자", selection: Binding(
                    get: { model.effectiveSTTProvider },
                    set: { model.selectedSTTProvider = $0 }
                )) {
                    ForEach(VoiceDraftMenu.selectableSTTProviders.filter { !effectiveLocalOnly || $0.isLocalProvider }, id: \.self) { provider in
                        Text(provider == .qwen3LocalMLX ? "Qwen3-ASR 로컬 (MLX · 한영 혼용)" : provider.menuDisplayName).tag(provider)
                    }
                }
                .disabled(busyOperation)

                if effectiveLocalOnly {
                    Text("Qwen3-ASR 또는 Apple 온디바이스를 선택하세요. Qwen3 모델이 없거나 인식에 실패하면 Apple 온디바이스로 자동 전환합니다.")
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.navy)
                } else if model.selectedSTTProvider == .livekitDeepgram {
                    Picker("Deepgram Nova-3 언어 모드", selection: $model.deepgramLanguageMode) {
                        Text("다국어 자동 (multi · 한영 혼용 권장)").tag("multi")
                        Text("한국어 전용 (ko)").tag("ko")
                    }
                    .disabled(busyOperation)
                }

                if !effectiveLocalOnly {
                    Toggle("장애 시 자동 폴백 허용", isOn: $model.sttFallbackEnabled)
                        .disabled(busyOperation)
                }

                if model.sttFallbackEnabled && !effectiveLocalOnly {
                    VStack(alignment: .leading, spacing: 6) {
                        Text("교차 제공자 폴백 허용 (동일 벤더 외)")
                            .font(.system(size: Theme.minReadableFontSize))
                            .foregroundStyle(Theme.mutedOnInset)
                        HStack(spacing: 16) {
                            crossVendorToggle("ElevenLabs", provider: .elevenLabsScribe)
                            crossVendorToggle("Cartesia Direct", provider: .cartesiaDirect)
                            crossVendorToggle("Groq Legacy", provider: .groqWhisperLegacy)
                        }
                    }
                }

                if !model.providerHealthStatuses.isEmpty {
                    VStack(alignment: .leading, spacing: 6) {
                        ForEach(Array(model.providerHealthStatuses.keys.sorted(by: { $0.rawValue < $1.rawValue })), id: \.self) { pid in
                            if let code = model.providerHealthStatuses[pid] {
                                HStack {
                                    Text("\(pid.menuDisplayName): \(code)")
                                        .font(.system(size: Theme.minReadableFontSize))
                                        .foregroundStyle(Theme.error)
                                    Spacer()
                                    Button("재활성화") {
                                        Task {
                                            await model.sttHealthRegistry.reEnable(pid)
                                            model.clearProviderHealthStatus(for: pid)
                                        }
                                    }
                                    .buttonStyle(.borderless)
                                }
                            }
                        }
                    }
                }
            }

            qwen3Section

            Section("문장 다듬기 (LLM)") {
                Picker("후처리 엔진", selection: Binding(
                    get: { effectiveLocalOnly && model.selectedLLMProvider != .ollamaLocal ? .localOnlyRaw : model.selectedLLMProvider },
                    set: { model.selectedLLMProvider = $0 }
                )) {
                    if !effectiveLocalOnly {
                        Text(LLMProviderID.livekitGemma4.displayTitle).tag(LLMProviderID.livekitGemma4)
                        Text(LLMProviderID.codexCLI.displayTitle).tag(LLMProviderID.codexCLI)
                        Text(LLMProviderID.none.displayTitle).tag(LLMProviderID.none)
                    }
                    Text("Ollama (로컬 LLM)").tag(LLMProviderID.ollamaLocal)
                    Text(LLMProviderID.localOnlyRaw.displayTitle).tag(LLMProviderID.localOnlyRaw)
                }
                .disabled(busyOperation)
                Text("ProtectedTokenGuard가 숫자·사건번호·법령 조문·부정어 변경을 감지하면 원문을 유지합니다. Ollama로 다듬을 때 주민등록번호를 마스킹합니다.")
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.mutedOnInset)

                if !effectiveLocalOnly && model.selectedLLMProvider == .livekitGemma4 {
                    Stepper(
                        "Gemma 4 최대 대기 시간: \(model.llmPolishTimeoutMs)ms",
                        value: $model.llmPolishTimeoutMs,
                        in: 500...2200,
                        step: 100
                    )
                    .disabled(busyOperation)
                }

                if model.selectedLLMProvider == .codexCLI && !effectiveLocalOnly {
                    LabeledContent("Codex OAuth 상태", value: settings.oauthStatus)
                    HStack {
                        Button("상태 확인") {
                            Task { await settings.checkOAuth() }
                        }
                        Button("OAuth 로그인", action: settings.login)
                    }
                    .disabled(model.isFixture)
                }
            }

            ollamaSection

            Section("BYOK API 키 (macOS Keychain 전용)") {
                livekitCredentialBlock
                singleKeyRow(
                    title: "ElevenLabs",
                    slot: .elevenLabs,
                    placeholder: "sk_...",
                    draft: $settings.elevenLabsKeyDraft
                )
                singleKeyRow(
                    title: "Cartesia Direct",
                    slot: .cartesia,
                    placeholder: "sk_car_...",
                    draft: $settings.cartesiaKeyDraft
                )
                singleKeyRow(
                    title: "Groq Legacy",
                    slot: .groq,
                    placeholder: "gsk_...",
                    draft: $settings.groqKeyDraft
                )
                HStack {
                    Button("Groq 키 파일 Keychain 이전") {
                        chooseAndMigrateGroqEnv()
                    }
                    .disabled(model.isFixture || settings.isBusyCredentials)
                    Spacer()
                    Text("모든 키는 WhenUnlockedThisDeviceOnly Keychain에만 저장됩니다.")
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.mutedOnInset)
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 3: 입력·개인정보

    private var insertionAndPrivacyTab: some View {
        Form {
            Section("텍스트 삽입 방식") {
                Picker("커서 입력 정책", selection: $model.inputPolicy) {
                    ForEach(InputPolicy.allCases) { policy in
                        Text(policy.title).tag(policy)
                    }
                }
                .disabled(busyOperation)

                Stepper(
                    "클립보드 복원 지연: \(model.clipboardRestoreDelayMs)ms",
                    value: $model.clipboardRestoreDelayMs,
                    in: 50...1000,
                    step: 25
                )
                .disabled(busyOperation)
            }

            Section("클라우드 전송 보호 및 문맥") {
                Toggle("최근 받아쓰기 문맥 반영 (기본 꺼짐)", isOn: $model.recentDictationContextEnabled)
                    .disabled(busyOperation)
                Toggle("클라우드 LLM 전송 전 주민등록번호 마스킹", isOn: $model.maskKoreanRRNBeforeCloudLLM)
                    .disabled(busyOperation)
            }

            Section("앱별 AX 커서 주변 문맥 허용 (기본 꺼짐)") {
                Toggle("허용된 앱에서만 커서 앞뒤 문맥 읽기", isOn: $model.axCursorContextEnabled)
                    .disabled(busyOperation)

                HStack {
                    ProtectedAppBadge(reason: .terminalApp)
                    Text("ProtectedAppRegistry가 터미널·암호 관리자·보안 입력 필드의 커서 주변 문맥을 차단합니다. 로컬 전용에서는 모든 앱의 주변 문맥을 차단합니다.")
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.mutedOnInset)
                        .fixedSize(horizontal: false, vertical: true)
                }

                if model.axCursorContextAllowedBundleIDs.isEmpty {
                    Text("허용된 앱이 없습니다. 커서 주변 문맥을 읽으려면 아래 버튼으로 일반 앱을 추가하세요.")
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.mutedOnInset)
                } else {
                    ForEach(Array(model.axCursorContextAllowedBundleIDs).sorted(), id: \.self) { bundleID in
                        HStack {
                            Text(bundleID)
                                .font(.system(size: 13, design: .monospaced))
                                .foregroundStyle(Theme.ink)
                            Spacer()
                            Button("제거", role: .destructive) {
                                settings.removeAXAllowedApp(bundleID: bundleID)
                            }
                            .buttonStyle(.borderless)
                            .disabled(busyOperation)
                        }
                    }
                }

                Button("AX 문맥 허용 앱 추가…") {
                    axPickerPresented = true
                }
                .disabled(busyOperation)
                .popover(isPresented: $axPickerPresented) {
                    AppPickerPopover(
                        title: "AX 문맥 허용 앱 선택",
                        blockProtectedApps: true,
                        excludedBundleIDs: model.axCursorContextAllowedBundleIDs
                    ) { candidate in
                        _ = settings.addAXAllowedApp(candidate)
                    }
                }
            }

            Section("자동 사전 후보 학습 (이 기기 전용 · 기본 꺼짐)") {
                Toggle("입력 후 5초 내 수정 내역으로 사전 후보 제안", isOn: $model.editMonitorCandidateLearningEnabled)
                    .disabled(busyOperation)
                Text("허용된 앱에서 직접 고친 단어를 이 기기 로컬에만 누적(2회 이상)해 클릭 승인 후 사전에 추가합니다. 동기화·백업에는 포함되지 않으며 보호 앱과 로컬 전용 모드에서는 동작하지 않습니다.")
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.mutedOnInset)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 4: 오디오·권한

    private var audioAndPermissionsTab: some View {
        Form {
            Section("입력 마이크") {
                Picker("선호 입력 장치", selection: $model.preferredMicUID) {
                    Text("시스템 기본 마이크 자동").tag("")
                    ForEach(model.availableMicrophones) { device in
                        Text(device.name + (device.isBuiltIn ? " (내장)" : ""))
                            .tag(device.uid)
                    }
                }
                .disabled(busyOperation)

                Toggle("블루투스보다 내장 마이크 우선 사용", isOn: $model.preferBuiltInMicOverBluetooth)
                    .disabled(busyOperation)

                if model.isAvoidingBluetoothHFP {
                    Label("BT HFP 회피 적용 중 · 내장 마이크를 우선 사용합니다", systemImage: "waveform.path.ecg")
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.mutedOnInset)
                }

                Button("입력 장치 목록 새로고침") {
                    model.refreshMicrophones()
                }
            }

            Section("시스템 오디오 감쇠 (기본 꺼짐)") {
                Toggle("녹음 중 시스템 오디오 감쇠 (0.25x)", isOn: $model.audioDuckingEnabled)
                    .disabled(busyOperation)

                Text("추가 시스템 오디오 녹음 권한 없이 순수 CoreAudio HAL로 녹음 구간에만 출력 음량을 0.25배로 낮춥니다. 다른 통화·회의가 마이크를 사용 중이면 건너뛰며, 수동으로 볼륨을 변경하면 덮어쓰지 않고 중지·취소·종료 시 즉시 복원합니다.")
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.mutedOnInset)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Section("macOS 권한 상태 (즉시 확인 가능)") {
                permissionStatusRow(
                    title: "마이크",
                    statusText: tccText(permissions.snapshot.microphone),
                    granted: permissions.snapshot.microphone == .granted,
                    kind: .microphone
                )
                permissionStatusRow(
                    title: "손쉬운 사용 (자동 입력)",
                    statusText: tccText(permissions.snapshot.accessibility),
                    granted: permissions.snapshot.accessibility == .granted,
                    kind: .accessibility
                )
                permissionStatusRow(
                    title: "입력 모니터링 (Fn 홀드 선택)",
                    statusText: inputMonitoringText(permissions.snapshot.inputMonitoring),
                    granted: model.fnHoldOptIn ? permissions.snapshot.inputMonitoring == .granted : permissions.snapshot.inputMonitoring != .denied,
                    kind: .inputMonitoring
                )
                permissionStatusRow(
                    title: "화면 기록 (화면 캡처·도우미 선택)",
                    statusText: CGPreflightScreenCaptureAccess() ? "허용됨" : "필요 시 허용",
                    granted: CGPreflightScreenCaptureAccess(),
                    kind: .screenRecording
                )

                Button("권한 상태 다시 확인") {
                    model.permissionsMonitor.refresh()
                }
            }
        }
        .formStyle(.grouped)
    }

    // MARK: - Tab 5: 보관·동기화

    private var storageAndSyncTab: some View {
        Form {
            Section("임시 복구 오디오 (WAV)") {
                RecoveryStorageNoticeBar(
                    entryCount: settings.recoveryEntryCount,
                    totalBytes: settings.recoveryTotalBytes,
                    canPurge: !model.isFixture && !busyOperation && settings.recoveryEntryCount > 0,
                    onPurge: { _ = settings.purgeRecoveryAudioOnly() }
                )

                Toggle("정상 커밋 후 임시 복구 WAV 즉시 삭제", isOn: $model.deleteTransientRecoveryWavOnSuccess)
                    .disabled(busyOperation)

                Stepper(
                    "미완료 복구 오디오 보관 기한: \(model.recoveryWavCrashTTLHours)시간",
                    value: $model.recoveryWavCrashTTLHours,
                    in: 1...168,
                    step: 6
                )
                .disabled(busyOperation)
            }

            Section("보존 기간 정책") {
                Picker("받아쓰기·회의 기록 보존", selection: $dictationWindow) {
                    ForEach(retentionChoices, id: \.self) { window in
                        Text(retentionTitle(window)).tag(window)
                    }
                }
                .disabled(busyOperation || model.isFixture)

                Picker("클립보드 기록 보존", selection: $clipboardWindow) {
                    ForEach(retentionChoices, id: \.self) { window in
                        Text(retentionTitle(window)).tag(window)
                    }
                }
                .disabled(busyOperation || model.isFixture)

                Button("보존 기간 정책 저장") {
                    settings.applyRetentionPolicy(
                        RetentionPolicy(
                            dictationWindow: dictationWindow,
                            clipboardWindow: clipboardWindow,
                            clipboardMaxBytes: store.state.retention.clipboardMaxBytes
                        )
                    )
                }
                .disabled(busyOperation || model.isFixture)
            }

            Section("공유 폴더 동기화 및 백업") {
                HStack {
                    Text(settings.syncPath.isEmpty ? "동기화 폴더 없음" : settings.syncPath)
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.mutedOnInset)
                        .textSelection(.enabled)
                    Spacer()
                    Button("폴더 선택", action: settings.chooseFolder)
                }
                .disabled(busyOperation || model.isFixture || settings.syncing)

                Toggle("5분마다 선택 폴더 동기화", isOn: $settings.autoSync)
                    .disabled(busyOperation || model.isFixture)
                Toggle("클립보드도 동기화", isOn: $settings.syncClipboard)
                    .disabled(busyOperation || model.isFixture)
                Toggle("백업 파일 AES-GCM 암호화 (Keychain 키 사용)", isOn: $settings.encryptBackups)
                    .disabled(busyOperation || model.isFixture)
                Toggle("로컬 네트워크(LAN) 공유 허용 (일회성 PIN + TLS · 기본 꺼짐)", isOn: $model.lanShareEnabled)
                    .disabled(busyOperation || model.isFixture)

                HStack {
                    Button(settings.syncing ? "동기화 중…" : "지금 동기화") {
                        Task { await settings.sync() }
                    }
                    .disabled(busyOperation || model.isFixture || settings.syncing || settings.syncPath.isEmpty)

                    Button("파일 백업", action: settings.exportBackup)
                        .disabled(busyOperation || model.isFixture)
                    Button("백업 가져오기", action: settings.importBackup)
                        .disabled(busyOperation || model.isFixture)
                    Button("이전 저장본 복원") {
                        do {
                            try store.restoreBackup()
                            settings.message = "이전 저장본을 복원했습니다."
                        } catch {
                            settings.message = ErrorSanitizer.userMessage(for: error)
                        }
                    }
                    .disabled(busyOperation || model.isFixture)
                }
            }

            Section("데이터 정리 및 진단") {
                Toggle("이전 백업 및 동기화 폴더 포함 즉시 완전 삭제", isOn: $settings.purgeIncludeBackupsAndSync)
                    .toggleStyle(.checkbox)
                    .disabled(busyOperation || model.isFixture)

                HStack(spacing: 12) {
                    Button("삭제 대기·복구 데이터 영구 정리", role: .destructive) {
                        confirmPurgeDeleted = true
                    }
                    .disabled(busyOperation || model.isFixture)

                    Button("생산성 통계 초기화", role: .destructive) {
                        confirmResetStats = true
                    }
                    .disabled(busyOperation || model.isFixture)
                }

                HStack(spacing: 12) {
                    Button("데이터 폴더 열기", action: settings.openDataFolder)
                    Button("진단 정보 복사", action: settings.diagnostics)
                }
            }
        }
        .formStyle(.grouped)
    }

    private func refreshShortcutConflictHint() {
        shortcutConflictHint = SystemShortcutConflictDetector.conflictWarning(
            keyCode: model.shortcutKey,
            carbonModifiers: model.shortcutModifiers
        )
    }

    // MARK: - Subviews

    private var livekitCredentialBlock: some View {
        let configured = settings.keychainStatus[.livekit] ?? false
        return VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("LiveKit (Deepgram·Cartesia·Gemma 4)")
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(configured ? "Keychain 저장됨" : "미설정")
                    .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                    .foregroundStyle(configured ? Theme.navy : Theme.mutedOnInset)
            }
            TextField("wss://your-project.livekit.cloud", text: $settings.livekitURLDraft)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("LiveKit URL")
            HStack {
                SecureField("API Key", text: $settings.livekitAPIKeyDraft)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("LiveKit API Key")
                SecureField("API Secret", text: $settings.livekitAPISecretDraft)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("LiveKit API Secret")
            }
            HStack {
                Button("LiveKit 저장") {
                    Task {
                        _ = await settings.saveLiveKitCredentials(
                            url: settings.livekitURLDraft,
                            apiKey: settings.livekitAPIKeyDraft,
                            apiSecret: settings.livekitAPISecretDraft
                        )
                    }
                }
                .disabled(model.isFixture || settings.isBusyCredentials || settings.livekitAPIKeyDraft.isEmpty || settings.livekitAPISecretDraft.isEmpty)

                if configured {
                    Button("삭제", role: .destructive) {
                        Task { await settings.clearCredentialSlot(.livekit) }
                    }
                    .disabled(model.isFixture || settings.isBusyCredentials)
                }
            }
        }
        .padding(.vertical, 4)
    }

    private func singleKeyRow(
        title: String,
        slot: ProviderCredentialSlot,
        placeholder: String,
        draft: Binding<String>
    ) -> some View {
        let configured = settings.keychainStatus[slot] ?? false
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                Spacer()
                Text(configured ? "Keychain 저장됨" : "미설정")
                    .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                    .foregroundStyle(configured ? Theme.navy : Theme.mutedOnInset)
            }
            HStack {
                SecureField(placeholder, text: draft)
                    .textFieldStyle(.roundedBorder)
                    .accessibilityLabel("\(title) API Key")
                Button("저장") {
                    Task { _ = await settings.saveSingleAPIKey(slot: slot, value: draft.wrappedValue) }
                }
                .disabled(model.isFixture || settings.isBusyCredentials || draft.wrappedValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)

                if configured {
                    Button("삭제", role: .destructive) {
                        Task { await settings.clearCredentialSlot(slot) }
                    }
                    .disabled(model.isFixture || settings.isBusyCredentials)
                }
            }
        }
        .padding(.vertical, 2)
    }

    private func crossVendorToggle(_ label: String, provider: STTProviderID) -> some View {
        Toggle(label, isOn: Binding(
            get: { model.allowedCrossVendorFallbacks.contains(provider) },
            set: { enabled in
                var next = model.allowedCrossVendorFallbacks
                if enabled {
                    next.insert(provider)
                } else {
                    next.remove(provider)
                }
                model.allowedCrossVendorFallbacks = next
            }
        ))
        .toggleStyle(.checkbox)
        .font(.system(size: Theme.minReadableFontSize))
    }

    private func permissionStatusRow(
        title: String,
        statusText: String,
        granted: Bool,
        kind: PermissionKind
    ) -> some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(.system(size: 13, weight: .medium))
                Text(statusText)
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(granted ? Theme.navy : Theme.error)
            }
            Spacer()
            if let url = PermissionsMonitor.settingsURL(for: kind) {
                Button("시스템 설정 열기") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    private var retentionChoices: [RetentionWindow] {
        [.hours24, .days7, .days30, .days90, .days365, .forever]
    }

    private func retentionTitle(_ window: RetentionWindow) -> String {
        switch window {
        case .never: "보존 안 함"
        case .hours24: "24시간"
        case .days7: "7일"
        case .days30: "30일"
        case .days90: "90일"
        case .days365: "1년"
        case .forever: "무기한"
        }
    }

    private func tccText(_ state: TCCState) -> String {
        switch state {
        case .granted: "허용됨"
        case .denied: "거부됨"
        case .notDetermined: "확인 전"
        case .unavailable: "사용 불가"
        }
    }

    private func inputMonitoringText(_ state: InputMonitoringState) -> String {
        switch state {
        case .granted: "허용됨"
        case .denied: "필요 시 허용"
        case .notNeededCarbonOnly: "필요 없음 (Carbon)"
        }
    }

    private func chooseAndMigrateGroqEnv() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.message = "GROQ_API_KEY가 포함된 .env 파일을 선택하세요."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            _ = await settings.migrateGroqEnvToKeychain(from: url.path)
        }
    }
}

struct RecoveryStorageNoticeBar: View {
    let entryCount: Int
    let totalBytes: Int64
    let canPurge: Bool
    let onPurge: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text("보관 중인 임시 복구 오디오: \(entryCount)개")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.ink)
                Text(ByteCountFormatter.string(fromByteCount: totalBytes, countStyle: .file))
                    .font(.system(size: Theme.minReadableFontSize, design: .monospaced))
                    .foregroundStyle(Theme.mutedOnInset)
            }
            Spacer()
            Button("복구 오디오 삭제", role: .destructive, action: onPurge)
                .disabled(!canPurge)
        }
    }
}
