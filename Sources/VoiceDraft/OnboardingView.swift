// Portions adapted from Parrot (didBecomeActive zero-polling TCC status refresh & System Settings deep links),
// opennookorg/betterwispr (Apache-2.0 — see THIRD_PARTY_NOTICES.md),
// Muesli (MIT HotkeyShortcutCaptureState release-before-commit pattern),
// sindresorhus/KeyboardShortcuts (MIT CopySymbolicHotKeys conflict detection),
// and Clipy/Sauce (MIT layout-aware shortcut titles).

import AppKit
import Carbon
import Combine
import Foundation
import SwiftUI
import VoiceDraftCore

@MainActor
public final class OnboardingViewModel: ObservableObject {
    public enum Step: Int, CaseIterable, Equatable, Sendable {
        case permissions = 0
        case privacyAndKeys = 1
        case hotkey = 2

        public var title: String {
            switch self {
            case .permissions: return "권한 확인"
            case .privacyAndKeys: return "보안·API 키"
            case .hotkey: return "단축키"
            }
        }

        public var subtitle: String {
            switch self {
            case .permissions: return "음성 입력과 텍스트 삽입에 필요한 macOS 권한 상태입니다."
            case .privacyAndKeys: return "클라우드 고성능(ZDR)과 로컬 전용 모드 중 선택하세요."
            case .hotkey: return "받아쓰기 시작 단축키를 설정하고 macOS 단축키 충돌을 확인합니다."
            }
        }
    }

    public enum PrivacyChoice: String, CaseIterable, Equatable, Sendable {
        case cloudZDR = "cloud_zdr"
        case localOnly = "local_only"
    }

    @Published public var step: Step = .permissions
    @Published public private(set) var permissions: PermissionSnapshot
    @Published public var privacyChoice: PrivacyChoice

    @Published public var livekitURLInput = ""
    @Published public var livekitAPIKeyInput = ""
    @Published public var livekitAPISecretInput = ""
    @Published public var elevenLabsAPIKeyInput = ""
    @Published public var cartesiaAPIKeyInput = ""
    @Published public var groqAPIKeyInput = ""

    @Published public private(set) var livekitConfigured = false
    @Published public private(set) var elevenLabsConfigured = false
    @Published public private(set) var cartesiaConfigured = false
    @Published public private(set) var groqConfigured = false

    @Published public var selectedSTTProvider: STTProviderID
    @Published public var selectedLLMProvider: LLMProviderID
    @Published public var shortcutKey: Int
    @Published public var shortcutModifiers: Int
    @Published public var fnHoldOptIn: Bool
    @Published public var conflictWarning: String?
    @Published public var statusMessage: String?
    @Published public var errorMessage: String?
    @Published public private(set) var savingCredentials = false
    @Published public var isCapturingShortcut = false

    private let app: AppModel
    private var cloudSelection: (STTProviderID, LLMProviderID)?
    private let onComplete: () -> Void
    private let urlOpener: @Sendable (URL) -> Bool
    private let systemShortcutsProvider: @Sendable () -> [SystemShortcutEntry]
    private var captureState = HotkeyShortcutCaptureState()
    private var cancellables: Set<AnyCancellable> = []

    public init(
        app: AppModel,
        observeActivation: Bool = true,
        urlOpener: @escaping @Sendable (URL) -> Bool = { NSWorkspace.shared.open($0) },
        systemShortcutsProvider: @escaping @Sendable () -> [SystemShortcutEntry] = { SystemShortcutConflictDetector.activeSystemShortcuts() },
        onComplete: @escaping () -> Void = {}
    ) {
        self.app = app
        self.onComplete = onComplete
        self.urlOpener = urlOpener
        self.systemShortcutsProvider = systemShortcutsProvider
        self.permissions = app.permissionsMonitor.snapshot
        self.privacyChoice = app.isEffectiveLocalOnly ? .localOnly : .cloudZDR
        self.selectedSTTProvider = app.selectedSTTProvider
        self.selectedLLMProvider = app.selectedLLMProvider
        self.shortcutKey = app.shortcutKey
        self.shortcutModifiers = app.shortcutModifiers
        self.fnHoldOptIn = app.fnHoldOptIn
        self.conflictWarning = Self.computeConflictWarning(
            keyCode: app.shortcutKey,
            modifiers: app.shortcutModifiers,
            fnHoldOptIn: app.fnHoldOptIn,
            systemShortcuts: systemShortcutsProvider()
        )

        app.permissionsMonitor.$snapshot
            .receive(on: RunLoop.main)
            .sink { [weak self] snapshot in
                self?.permissions = snapshot
            }
            .store(in: &cancellables)

        if observeActivation && !app.isFixture {
            NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)
                .receive(on: RunLoop.main)
                .sink { [weak self] _ in
                    self?.refreshPermissions()
                }
                .store(in: &cancellables)
        }
    }

    public var effectiveInputMonitoringState: InputMonitoringState {
        if fnHoldOptIn {
            return permissions.inputMonitoring
        }
        return .notNeededCarbonOnly
    }

    public var shortcutTitle: String {
        ShortcutRecorder.shortcutTitle(
            keyCode: shortcutKey,
            modifiers: shortcutModifiers,
            fnHoldEnabled: fnHoldOptIn
        )
    }

    public var canStartImmediately: Bool {
        permissions.microphone == .granted
    }

    public func refreshPermissions() {
        if !app.isFixture {
            app.permissionsMonitor.refresh()
        }
        permissions = app.permissionsMonitor.snapshot
    }

    @discardableResult
    public func openPermissionSettings(_ kind: PermissionKind) -> Bool {
        guard let url = PermissionsMonitor.settingsURL(for: kind) else { return false }
        return urlOpener(url)
    }

    @discardableResult
    public func openGlobeKeySettings() -> Bool {
        guard let url = PermissionsMonitor.globeSettingsURL else { return false }
        return urlOpener(url)
    }

    public func selectPrivacyChoice(_ choice: PrivacyChoice) {
        if privacyChoice == .cloudZDR && choice == .localOnly {
            cloudSelection = (selectedSTTProvider, selectedLLMProvider)
            selectedSTTProvider = .qwen3LocalMLX
            selectedLLMProvider = app.canUseLocalOllama ? .ollamaLocal : .localOnlyRaw
        } else if privacyChoice == .localOnly && choice == .cloudZDR {
            selectedSTTProvider = cloudSelection?.0 ?? (selectedSTTProvider.isLocalProvider ? .livekitDeepgram : selectedSTTProvider)
            selectedLLMProvider = cloudSelection?.1 ?? .livekitGemma4
        }
        privacyChoice = choice
        let isLocal = (choice == .localOnly)
        app.confidentialLocalOnly = isLocal
        app.localRecognition = isLocal
        applyProviderSelections()
        if isLocal {
            statusMessage = "로컬 전용 모드가 선택되었습니다. 외부 서버로 음성이나 텍스트를 보내지 않습니다."
        } else {
            statusMessage = "클라우드 ZDR 모드가 선택되었습니다. Keychain에 저장된 개인 API 키만 사용합니다."
        }
    }

    public func refreshCredentialFlags() async {
        guard !app.isFixture, privacyChoice == .cloudZDR else {
            livekitConfigured = false
            elevenLabsConfigured = false
            cartesiaConfigured = false
            groqConfigured = false
            return
        }
        livekitConfigured = await app.credentialStore.isConfigured(.livekit)
        elevenLabsConfigured = await app.credentialStore.isConfigured(.elevenLabs)
        cartesiaConfigured = await app.credentialStore.isConfigured(.cartesia)
        groqConfigured = await app.credentialStore.isConfigured(.groq)
    }

    public var hasPendingCredentialDraftInput: Bool {
        ![
            livekitURLInput,
            livekitAPIKeyInput,
            livekitAPISecretInput,
            elevenLabsAPIKeyInput,
            cartesiaAPIKeyInput,
            groqAPIKeyInput
        ].allSatisfy { $0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    }

    @discardableResult
    public func saveCredentials() async -> Bool {
        errorMessage = nil
        statusMessage = nil

        guard !app.isFixture else {
            statusMessage = "미리보기 모드에서는 키를 저장하지 않습니다."
            return false
        }

        let trimmedURL = livekitURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLKKey = livekitAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedLKSecret = livekitAPISecretInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedEL = elevenLabsAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedCartesia = cartesiaAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedGroq = groqAPIKeyInput.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedLKKey.isEmpty || !trimmedLKSecret.isEmpty {
            if trimmedLKKey.isEmpty || trimmedLKSecret.isEmpty {
                errorMessage = "LiveKit API Key와 API Secret을 모두 입력하세요."
                return false
            }
        }
        if !trimmedURL.isEmpty {
            guard let parsed = URL(string: trimmedURL),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "https" || scheme == "wss" else {
                errorMessage = "LiveKit URL은 https:// 또는 wss:// 형식이어야 합니다."
                return false
            }
        }

        savingCredentials = true
        defer { savingCredentials = false }

        do {
            var updated = try await app.credentialStore.load()
            if !trimmedURL.isEmpty { updated.livekitURL = trimmedURL }
            if !trimmedLKKey.isEmpty && !trimmedLKSecret.isEmpty {
                updated.livekitAPIKey = trimmedLKKey
                updated.livekitAPISecret = trimmedLKSecret
            }
            if !trimmedEL.isEmpty { updated.elevenLabsAPIKey = trimmedEL }
            if !trimmedCartesia.isEmpty { updated.cartesiaAPIKey = trimmedCartesia }
            if !trimmedGroq.isEmpty { updated.groqAPIKey = trimmedGroq }

            try await app.credentialStore.save(updated)
            await app.sttHealthRegistry.reEnableAll()
            clearCredentialInputs()
            await refreshCredentialFlags()
            app.selectedSTTProvider = selectedSTTProvider
            app.selectedLLMProvider = selectedLLMProvider
            statusMessage = "API 키를 Keychain에 안전하게 저장했습니다."
            return true
        } catch {
            errorMessage = ErrorSanitizer.userMessage(for: error)
            return false
        }
    }

    public func applyProviderSelections() {
        app.selectedSTTProvider = selectedSTTProvider
        app.selectedLLMProvider = selectedLLMProvider
    }

    public func handleRecordedShortcut(keyCode: Int, carbonModifiers: Int, usesFnOnly: Bool) {
        let warning = Self.computeConflictWarning(
            keyCode: keyCode,
            modifiers: carbonModifiers,
            fnHoldOptIn: usesFnOnly,
            systemShortcuts: systemShortcutsProvider()
        )
        shortcutKey = keyCode
        shortcutModifiers = usesFnOnly ? 0 : carbonModifiers
        fnHoldOptIn = usesFnOnly
        conflictWarning = warning

        app.fnHoldOptIn = usesFnOnly
        app.shortcutModifiers = shortcutModifiers
        app.shortcutKey = shortcutKey
        if usesFnOnly {
            refreshPermissions()
        }
    }

    public func beginShortcutCapture() {
        errorMessage = nil
        captureState.beginListening()
        isCapturingShortcut = captureState.isListening
        app.setShortcutRecordingActive(true)
    }

    public func cancelShortcutCapture() {
        captureState.cancelListening()
        isCapturingShortcut = false
        app.setShortcutRecordingActive(false)
    }

    @discardableResult
    public func handleCaptureKeyDown(keyCode: Int, modifierFlags: NSEvent.ModifierFlags) -> ShortcutKeyEventOutcome {
        let outcome = captureState.handleKeyDown(
            keyCode: keyCode,
            modifierFlags: modifierFlags,
            systemShortcuts: systemShortcutsProvider()
        )
        applyCaptureOutcome(outcome)
        return outcome
    }

    @discardableResult
    public func handleCaptureKeyUp(keyCode: Int, modifierFlags: NSEvent.ModifierFlags) -> ShortcutKeyEventOutcome {
        let outcome = captureState.handleKeyUp(
            keyCode: keyCode,
            modifierFlags: modifierFlags,
            systemShortcuts: systemShortcutsProvider()
        )
        applyCaptureOutcome(outcome)
        return outcome
    }

    @discardableResult
    public func handleCaptureFlagsChanged(
        keyCode: Int,
        modifierFlags: NSEvent.ModifierFlags,
        allowFnOnly: Bool = true
    ) -> ShortcutKeyEventOutcome {
        let outcome = captureState.handleFlagsChanged(
            keyCode: keyCode,
            modifierFlags: modifierFlags,
            allowFnOnly: allowFnOnly,
            systemShortcuts: systemShortcutsProvider()
        )
        applyCaptureOutcome(outcome)
        return outcome
    }

    public func nextStep() {
        errorMessage = nil
        guard let next = Step(rawValue: step.rawValue + 1) else {
            completeOnboarding()
            return
        }
        step = next
    }

    public func previousStep() {
        errorMessage = nil
        guard let previous = Step(rawValue: step.rawValue - 1) else { return }
        step = previous
    }

    public func goToStep(_ target: Step) {
        errorMessage = nil
        step = target
    }

    public func skipOnboarding() {
        cancelShortcutCapture()
        markOnboardingPersisted()
        onComplete()
    }

    public func completeOnboarding() {
        cancelShortcutCapture()
        applyProviderSelections()
        app.fnHoldOptIn = fnHoldOptIn
        app.shortcutModifiers = shortcutModifiers
        app.shortcutKey = shortcutKey
        markOnboardingPersisted()
        onComplete()
    }

    private func markOnboardingPersisted() {
        app.onboardingPresented = false
        guard !app.isFixture else { return }
        UserDefaults.standard.set(true, forKey: "onboardingComplete")
    }

    private func clearCredentialInputs() {
        livekitURLInput = ""
        livekitAPIKeyInput = ""
        livekitAPISecretInput = ""
        elevenLabsAPIKeyInput = ""
        cartesiaAPIKeyInput = ""
        groqAPIKeyInput = ""
    }

    private func applyCaptureOutcome(_ outcome: ShortcutKeyEventOutcome) {
        switch outcome {
        case .pendingCommit:
            isCapturingShortcut = true
        case .ignored:
            isCapturingShortcut = captureState.isListening
        case .cancelled, .passThroughToFocus:
            isCapturingShortcut = false
            app.setShortcutRecordingActive(false)
        case .validationError(let message):
            errorMessage = message
            isCapturingShortcut = captureState.isListening
        case .committed(let keyCode, let carbonModifiers, let usesFnOnly, _):
            isCapturingShortcut = false
            app.setShortcutRecordingActive(false)
            handleRecordedShortcut(keyCode: keyCode, carbonModifiers: carbonModifiers, usesFnOnly: usesFnOnly)
        }
    }

    private static func computeConflictWarning(
        keyCode: Int,
        modifiers: Int,
        fnHoldOptIn: Bool,
        systemShortcuts: [SystemShortcutEntry]
    ) -> String? {
        if fnHoldOptIn && keyCode == kVK_Function {
            return "Fn(Globe) 단독 홀드는 macOS 시스템 설정 > 키보드에서 '아무 작업 안 함' 설정이 필요할 수 있습니다."
        }
        return SystemShortcutConflictDetector.conflictWarning(
            keyCode: keyCode,
            carbonModifiers: modifiers,
            systemShortcuts: systemShortcuts
        )
    }
}

struct OnboardingView: View {
    @ObservedObject var app: AppModel
    @ObservedObject private var settings: SettingsController
    @StateObject private var viewModel: OnboardingViewModel
    @State private var envImportMessage: String?
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride

    private var increasedContrast: Bool {
        a11yOverride?.increasedContrast ?? (contrast == .increased)
    }

    init(app: AppModel, complete: @escaping () -> Void) {
        self.app = app
        _settings = ObservedObject(wrappedValue: app.settings)
        _viewModel = StateObject(wrappedValue: OnboardingViewModel(app: app, onComplete: complete))
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 20) {
            header
            stepPills
            ScrollView {
                stepContent
                    .frame(maxWidth: .infinity, alignment: .leading)
            }
            if let error = viewModel.errorMessage {
                LibraryNotice(error) { viewModel.errorMessage = nil }
            }
            if let status = viewModel.statusMessage ?? envImportMessage {
                Text(status)
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.mutedOnInset)
                    .fixedSize(horizontal: false, vertical: true)
            }
            footer
        }
        .padding(32)
        .frame(width: 680, height: 560)
        .background(Color.white)
        .foregroundStyle(Theme.ink)
        .onAppear {
            viewModel.refreshPermissions()
        }
    }

    private var header: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 10) {
                Image(systemName: "waveform")
                    .font(.system(size: 24, weight: .semibold))
                    .foregroundStyle(Theme.navy)
                    .accessibilityHidden(true)
                Text("VoiceDraft 시작하기")
                    .font(Theme.pageTitle)
                    .foregroundStyle(Theme.ink)
                Spacer()
                Button("나중에 설정") {
                    viewModel.skipOnboarding()
                }
                .buttonStyle(.plain)
                .font(.system(size: 13))
                .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                .accessibilityLabel("온보딩 건너뛰기")
            }
            Text(viewModel.step.subtitle)
                .font(.system(size: 14))
                .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
        }
    }

    private var stepPills: some View {
        HStack(spacing: 8) {
            ForEach(OnboardingViewModel.Step.allCases, id: \.self) { step in
                let active = viewModel.step == step
                Button {
                    viewModel.goToStep(step)
                } label: {
                    HStack(spacing: 6) {
                        Text("\(step.rawValue + 1)")
                            .font(.system(size: Theme.minReadableFontSize, weight: .semibold).monospacedDigit())
                            .frame(width: 20, height: 20)
                            .background(active ? Theme.textOnNavy.opacity(0.18) : Theme.divider, in: Circle())
                        Text(step.title)
                            .font(.system(size: 13, weight: active ? .semibold : .medium))
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 6)
                    .background(active ? Theme.navy : Theme.surface, in: Capsule())
                    .foregroundStyle(active ? Theme.textOnNavy : Theme.ink)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("\(step.rawValue + 1)단계 \(step.title)")
                .accessibilityAddTraits(active ? .isSelected : [])
            }
            Spacer()
        }
    }

    @ViewBuilder
    private var stepContent: some View {
        switch viewModel.step {
        case .permissions:
            permissionsStep
        case .privacyAndKeys:
            privacyAndKeysStep
        case .hotkey:
            hotkeyStep
        }
    }

    private var permissionsStep: some View {
        VStack(alignment: .leading, spacing: 12) {
            permissionCard(
                title: "마이크 (필수)",
                detail: "음성을 녹음해 텍스트로 변환할 때만 사용합니다.",
                stateTitle: tccTitle(viewModel.permissions.microphone),
                granted: viewModel.permissions.microphone == .granted,
                buttonTitle: "마이크 설정 열기",
                action: { _ = viewModel.openPermissionSettings(.microphone) }
            )
            permissionCard(
                title: "손쉬운 사용 (자동 입력 권장)",
                detail: "받아쓴 문장을 다른 앱 커서 위치에 바로 붙여넣을 때 사용합니다.",
                stateTitle: tccTitle(viewModel.permissions.accessibility),
                granted: viewModel.permissions.accessibility == .granted,
                buttonTitle: "손쉬운 사용 설정 열기",
                action: { _ = viewModel.openPermissionSettings(.accessibility) }
            )
            HStack(spacing: 12) {
                Button("권한 상태 다시 확인") {
                    viewModel.refreshPermissions()
                }
                .buttonStyle(.bordered)
                if !viewModel.canStartImmediately {
                    Text("마이크 권한이 없어도 나머지 설정은 먼저 진행할 수 있습니다.")
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.mutedOnInset)
                }
            }
        }
    }

    private var privacyAndKeysStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 12) {
                privacyChoiceCard(
                    choice: .cloudZDR,
                    title: "클라우드 고성능 (ZDR)",
                    detail: "멀티 STT를 지원합니다. ProtectedTokenGuard가 숫자·사건번호·법령 조문·부정어를 보호합니다. 주민번호 마스킹은 선택 사항입니다.",
                    badge: "권장"
                )
                privacyChoiceCard(
                    choice: .localOnly,
                    title: "로컬 전용 (외부 전송 차단)",
                    detail: "API 키 없이 바로 쓰는 고성능 Qwen3-ASR-1.7B-8bit (MLX)와 Apple 온디바이스. Ollama 로컬 LLM은 선택 사항입니다.",
                    badge: "외부 전송 0건"
                )
            }

            if viewModel.privacyChoice == .localOnly {
                VStack(alignment: .leading, spacing: 6) {
                    Label("음성·전사문 외부 전송 0건", systemImage: "lock.shield.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.navy)
                    HStack {
                        Text("\(app.qwen3ModelPreset.displayName) · \(settings.qwen3Installed ? "설치됨" : "미설치")")
                        Spacer()
                        if settings.qwen3Downloading { ProgressView().controlSize(.small) }
                        Button("모델 다운로드 (\(app.qwen3ModelPreset.approximateSizeDescription))") {
                            Task { await settings.downloadSelectedQwen3Model() }
                        }
                        .disabled(app.isFixture || settings.qwen3Downloading || settings.qwen3Installed)
                    }
                    .task { await settings.refreshQwen3Status() }
                    Text("버튼을 누를 때만 Hugging Face에서 모델을 받습니다. 설치 전이나 인식 실패 시 Apple 온디바이스를 사용합니다.")
                        .fixedSize(horizontal: false, vertical: true)
                    if !settings.qwen3StatusMessage.isEmpty { Text(settings.qwen3StatusMessage) }
                    Divider()
                    Toggle("Ollama로 문장 다듬기 (선택)", isOn: Binding(
                        get: { viewModel.selectedLLMProvider == .ollamaLocal },
                        set: { enabled in
                            viewModel.selectedLLMProvider = enabled ? .ollamaLocal : .localOnlyRaw
                            viewModel.applyProviderSelections()
                        }
                    ))
                    Text("이 Mac에서 Ollama를 실행하세요. 기본 주소는 127.0.0.1:11434입니다. 로컬 전용 모드에서는 Ollama 서버에 OLLAMA_NO_CLOUD=1을 설정하고 재시작한 뒤 설치된 로컬 모델을 선택하세요.")
                        .fixedSize(horizontal: false, vertical: true)
                    HStack {
                        Button("Ollama 연결 테스트") { Task { await settings.testOllamaConnection() } }
                            .disabled(app.isFixture || settings.ollamaTesting || !app.isValidLoopbackOllamaConfigured)
                        Text(app.isValidLoopbackOllamaConfigured ? settings.ollamaStatusMessage : "설정에서 이 Mac의 주소만 지정하세요.")
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.divider, lineWidth: 1))
            } else {
                VStack(alignment: .leading, spacing: 10) {
                    Text("개인 API 키로 LiveKit, ElevenLabs, Cartesia Direct 등을 사용합니다. ZDR 적용 범위는 제공자와 계약에 따라 다릅니다.")
                        .font(.system(size: Theme.minReadableFontSize))
                        .fixedSize(horizontal: false, vertical: true)
                    Text("BYOK Keychain 저장")
                        .task { await viewModel.refreshCredentialFlags() }
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.ink)

                    HStack(spacing: 12) {
                        keyStatusPill("LiveKit", configured: viewModel.livekitConfigured)
                        keyStatusPill("ElevenLabs", configured: viewModel.elevenLabsConfigured)
                        keyStatusPill("Cartesia", configured: viewModel.cartesiaConfigured)
                        keyStatusPill("Groq", configured: viewModel.groqConfigured)
                    }

                    Grid(alignment: .leading, horizontalSpacing: 12, verticalSpacing: 8) {
                        GridRow {
                            Text("LiveKit URL").font(.system(size: Theme.minReadableFontSize)).foregroundStyle(Theme.mutedOnInset)
                            TextField("wss://your-project.livekit.cloud", text: $viewModel.livekitURLInput)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("LiveKit API Key").font(.system(size: Theme.minReadableFontSize)).foregroundStyle(Theme.mutedOnInset)
                            SecureField("API Key", text: $viewModel.livekitAPIKeyInput)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("LiveKit API Secret").font(.system(size: Theme.minReadableFontSize)).foregroundStyle(Theme.mutedOnInset)
                            SecureField("API Secret", text: $viewModel.livekitAPISecretInput)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("ElevenLabs API Key").font(.system(size: Theme.minReadableFontSize)).foregroundStyle(Theme.mutedOnInset)
                            SecureField("sk_...", text: $viewModel.elevenLabsAPIKeyInput)
                                .textFieldStyle(.roundedBorder)
                        }
                        GridRow {
                            Text("Cartesia API Key").font(.system(size: Theme.minReadableFontSize)).foregroundStyle(Theme.mutedOnInset)
                            SecureField("sk_car_...", text: $viewModel.cartesiaAPIKeyInput)
                                .textFieldStyle(.roundedBorder)
                        }
                    }

                    HStack(spacing: 10) {
                        Button(viewModel.savingCredentials ? "저장 중…" : "Keychain에 저장") {
                            Task { _ = await viewModel.saveCredentials() }
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(viewModel.savingCredentials || app.isFixture || !viewModel.hasPendingCredentialDraftInput)

                        Button("Groq 키 파일 가져오기") {
                            chooseAndMigrateGroqEnv()
                        }
                        .buttonStyle(.bordered)
                        .disabled(app.isFixture)
                    }
                }
                .padding(14)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.divider, lineWidth: 1))
            }
        }
    }

    private var hotkeyStep: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("받아쓰기 단축키")
                            .font(.system(size: 14, weight: .semibold))
                            .foregroundStyle(Theme.ink)
                        Text("현재 단축키: \(viewModel.shortcutTitle)")
                            .font(.system(size: Theme.minReadableFontSize))
                            .foregroundStyle(Theme.mutedOnInset)
                    }
                    Spacer()
                    ShortcutRecorder(
                        keyCode: $viewModel.shortcutKey,
                        modifiers: $viewModel.shortcutModifiers,
                        fnHoldEnabled: $viewModel.fnHoldOptIn,
                        onRecordingChange: { active in
                            viewModel.isCapturingShortcut = active
                            app.setShortcutRecordingActive(active)
                        }
                    )
                    .onChange(of: viewModel.shortcutKey) { _, _ in syncRecordedShortcutIfNeeded() }
                    .onChange(of: viewModel.shortcutModifiers) { _, _ in syncRecordedShortcutIfNeeded() }
                    .onChange(of: viewModel.fnHoldOptIn) { _, _ in syncRecordedShortcutIfNeeded() }
                }

                Toggle("Fn(Globe) 단독 길게 눌러 녹음 (입력 모니터링 권한 필요)", isOn: Binding(
                    get: { viewModel.fnHoldOptIn },
                    set: { enabled in
                        if enabled {
                            viewModel.handleRecordedShortcut(
                                keyCode: kVK_Function,
                                carbonModifiers: 0,
                                usesFnOnly: true
                            )
                        } else {
                            let restoredKey = viewModel.shortcutKey == kVK_Function ? kVK_Space : viewModel.shortcutKey
                            let restoredMods = viewModel.shortcutModifiers == 0 ? (controlKey | optionKey) : viewModel.shortcutModifiers
                            viewModel.handleRecordedShortcut(
                                keyCode: restoredKey,
                                carbonModifiers: restoredMods,
                                usesFnOnly: false
                            )
                        }
                    }
                ))
                .font(.system(size: 13))

                if let warning = viewModel.conflictWarning {
                    Label(warning, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.error)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(14)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.divider, lineWidth: 1))

            if viewModel.fnHoldOptIn {
                permissionCard(
                    title: "입력 모니터링 (Fn 홀드 전용)",
                    detail: "Fn(Globe) 단독 길게 누르기 감지를 사용하려면 입력 모니터링 권한이 필요합니다.",
                    stateTitle: inputMonitoringTitle(viewModel.effectiveInputMonitoringState),
                    granted: viewModel.effectiveInputMonitoringState == .granted,
                    buttonTitle: "입력 모니터링 열기",
                    action: { _ = viewModel.openPermissionSettings(.inputMonitoring) }
                )

                VStack(alignment: .leading, spacing: 8) {
                    Label("macOS 🌐(Fn) 키 설정 안내", systemImage: "globe")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    Text("시스템 설정 > 키보드에서 '🌐 키 누를 때 동작'을 '아무 작업 안 함'으로 바꾸면 간섭 없이 동작합니다.")
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.mutedOnInset)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("키보드 🌐 설정 열기") {
                        _ = viewModel.openGlobeKeySettings()
                    }
                    .buttonStyle(.bordered)
                    .accessibilityLabel("macOS 키보드 Globe 설정 열기")
                }
                .padding(14)
                .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(Theme.divider, lineWidth: 1))
            } else {
                Text("기본 Carbon 조합 단축키는 입력 모니터링 권한 없이 동작합니다 (\(inputMonitoringTitle(viewModel.effectiveInputMonitoringState))).")
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.mutedOnInset)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var footer: some View {
        HStack {
            if viewModel.step != .permissions {
                Button("이전") {
                    viewModel.previousStep()
                }
                .buttonStyle(.bordered)
            }
            Spacer()
            if viewModel.step == .hotkey {
                Button("VoiceDraft 시작하기") {
                    viewModel.completeOnboarding()
                }
                .buttonStyle(.borderedProminent)
            } else {
                Button("다음") {
                    viewModel.nextStep()
                }
                .buttonStyle(.borderedProminent)
            }
        }
    }

    private func permissionCard(
        title: String,
        detail: String,
        stateTitle: String,
        granted: Bool,
        buttonTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 8) {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    Text(stateTitle)
                        .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                        .foregroundStyle(granted ? Theme.navy : Theme.error)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(granted ? Theme.divider : Theme.errorSurface, in: Capsule())
                }
                    Text(detail)
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                        .fixedSize(horizontal: false, vertical: true)
            }
            Spacer()
            Button(buttonTitle, action: action)
                .buttonStyle(.bordered)
        }
        .padding(14)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    Theme.borderColor(increasedContrast: increasedContrast),
                    lineWidth: Theme.borderWidth(increasedContrast: increasedContrast)
                )
        )
    }

    private func privacyChoiceCard(
        choice: OnboardingViewModel.PrivacyChoice,
        title: String,
        detail: String,
        badge: String
    ) -> some View {
        let selected = viewModel.privacyChoice == choice
        return Button {
            viewModel.selectPrivacyChoice(choice)
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(title)
                        .font(.system(size: 14, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    Spacer()
                    Text(badge)
                        .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                        .foregroundStyle(selected ? Theme.textOnNavy : Theme.mutedOnInset)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(selected ? Theme.navy : Theme.divider, in: Capsule())
                }
                Text(detail)
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.mutedOnInset)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(selected ? Theme.navy : Theme.divider, lineWidth: selected ? 2 : 1)
            )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private func keyStatusPill(_ label: String, configured: Bool) -> some View {
        HStack(spacing: 4) {
            Circle()
                .fill(configured ? Theme.navy : Theme.mutedOnInset)
                .frame(width: 7, height: 7)
            Text(configured ? "\(label) 저장됨" : "\(label) 미설정")
                .font(.system(size: Theme.minReadableFontSize))
                .foregroundStyle(configured ? Theme.ink : Theme.mutedOnInset)
        }
        .accessibilityElement(children: .combine)
    }

    private func tccTitle(_ state: TCCState) -> String {
        switch state {
        case .granted: return "허용됨"
        case .denied: return "거부됨"
        case .notDetermined: return "확인 전"
        case .unavailable: return "사용 불가"
        }
    }

    private func inputMonitoringTitle(_ state: InputMonitoringState) -> String {
        switch state {
        case .granted: return "허용됨"
        case .denied: return "필요 시 허용"
        case .notNeededCarbonOnly: return "필요 없음 (Carbon)"
        }
    }

    private func syncRecordedShortcutIfNeeded() {
        let needsSync = viewModel.shortcutKey != app.shortcutKey
            || viewModel.shortcutModifiers != app.shortcutModifiers
            || viewModel.fnHoldOptIn != app.fnHoldOptIn
        if needsSync {
            viewModel.handleRecordedShortcut(
                keyCode: viewModel.shortcutKey,
                carbonModifiers: viewModel.shortcutModifiers,
                usesFnOnly: viewModel.fnHoldOptIn
            )
        }
    }

    private func chooseAndMigrateGroqEnv() {
        let panel = NSOpenPanel()
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.message = "Groq API 키를 Keychain으로 이전할 env 파일을 선택하세요."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        Task {
            let migrated = await app.settings.migrateGroqEnvToKeychain(from: url.path)
            await viewModel.refreshCredentialFlags()
            if migrated {
                envImportMessage = "Groq 키를 Keychain으로 이전했습니다."
            } else if !app.settings.message.isEmpty {
                envImportMessage = app.settings.message
            } else {
                envImportMessage = "선택한 파일에서 GROQ_API_KEY를 찾지 못했습니다."
            }
        }
    }
}
