import AppKit
import SwiftUI
import VoiceDraftCore

struct MenuStatusIcon: View {
    @ObservedObject var app: AppModel
    @ObservedObject var capture: MediaCapture

    var body: some View {
        Image(systemName: symbolName)
            .accessibilityLabel(accessibilityText)
    }

    private var symbolName: String {
        if app.phase == .recording || capture.recording {
            return "mic.fill"
        }
        if app.errorMessage != nil || app.hasAnyProviderError {
            return "exclamationmark.triangle"
        }
        if app.isEffectiveLocalOnly {
            return "lock.shield.fill"
        }
        return "waveform"
    }

    private var accessibilityText: String {
        if app.phase == .recording || capture.recording {
            return "VoiceDraft 녹음 중"
        }
        if let err = app.errorMessage {
            return "VoiceDraft 오류: \(err)"
        }
        if app.hasAnyProviderError {
            return "VoiceDraft 오류: 제공자 설정을 확인하세요"
        }
        if app.isEffectiveLocalOnly {
            return "VoiceDraft 로컬 전용 모드"
        }
        return "VoiceDraft"
    }
}

struct VoiceDraftMenu: View {
    @ObservedObject var app: AppModel
    @ObservedObject var studio: StudioModel
    let open: () -> Void

    var body: some View {
        Section {
            Text(app.menuStatusSummary)
            if let sanitizedHealth = app.sanitizedMenuHealthSummary {
                Text(sanitizedHealth)
            }
        }

        Toggle("로컬 전용 (외부 전송 차단)", isOn: app.localOnlyBinding)
            .disabled(app.isFixture)

        Divider()

        Button(app.phase == .recording ? "받아쓰기 마치기" : "받아쓰기 시작", action: app.toggleRecording)
            .disabled(app.isFixture || studio.busy || app.phase == .transcribing || app.phase == .batchRecovering || app.phase == .polishing || app.phase == .committing)

        Button("마지막 받아쓰기 복사") {
            app.copyLastCommittedText()
        }
        .disabled(app.isFixture || app.lastCommittedText.isEmpty)

        if app.canRecoverLatestAudio {
            Button("녹음 복구 (마지막 취소·실패 녹음 다시 시도)") {
                app.recoverPendingAudio()
            }
            .disabled(app.isFixture || app.busy)
        }

        if app.canUndoLastInsertion {
            Button("입력 되돌리기 (5초 이내)") {
                Task { await app.undoLastInsertion() }
            }
            .disabled(app.isFixture || app.busy)
        }

        Divider()

        MicrophoneDeviceSubmenu(app: app)

        Menu("음성 인식 엔진: \(app.effectiveSTTProvider.menuDisplayName)") {
            ForEach(Self.selectableSTTProviders, id: \.self) { provider in
                Button {
                    app.selectedSTTProvider = provider
                } label: {
                    if app.effectiveSTTProvider == provider {
                        Label(provider.menuDisplayName, systemImage: "checkmark")
                    } else {
                        Text(provider.menuDisplayName)
                    }
                }
                .disabled(app.isEffectiveLocalOnly && provider.isCloudProvider)
            }
        }

        Menu("문장 다듬기 AI: \(app.effectiveLLMDisplayTitle)") {
            ForEach(app.isEffectiveLocalOnly ? [LLMProviderID.ollamaLocal, .localOnlyRaw] : [.livekitGemma4, .codexCLI, .ollamaLocal, .none], id: \.self) { llm in
                Button {
                    app.selectedLLMProvider = llm
                } label: {
                    if app.effectiveLLMProvider == llm {
                        Label(llm.displayTitle, systemImage: "checkmark")
                    } else {
                        Text(llm.displayTitle)
                    }
                }
            }
        }

        if studio.recordingID != nil {
            Button("회의 마치고 저장") {
                Task { await studio.stopMeeting() }
            }
            .disabled(studio.isFinalizing)
        }
        if app.busy { Button("받아쓰기 취소", action: app.cancel) }
        if studio.busy { Button("처리 취소", action: studio.cancel) }

        Divider()

        Button("VoiceDraft 열기", action: open)
        Button("설정…") {
            open()
            app.settingsPresented = true
        }
        Button("종료") {
            ApplicationTermination.request()
        }
        .keyboardShortcut("q")
    }

    static let selectableSTTProviders: [STTProviderID] = [
        .livekitDeepgram,
        .livekitCartesia,
        .elevenLabsScribe,
        .cartesiaDirect,
        .groqWhisperLegacy,
        .qwen3LocalMLX,
        .appleOnDevice
    ]
}

struct MicrophoneDeviceSubmenu: View {
    @ObservedObject var app: AppModel

    var body: some View {
        Menu {
            Button {
                app.preferredMicUID = ""
            } label: {
                if app.preferredMicUID.isEmpty {
                    Label("시스템 기본 마이크", systemImage: "checkmark")
                } else {
                    Text("시스템 기본 마이크")
                }
            }

            if !app.availableMicrophones.isEmpty {
                Divider()
                ForEach(app.availableMicrophones) { device in
                    Button {
                        app.preferredMicUID = device.uid
                    } label: {
                        let title = device.isBuiltIn ? "\(device.name) (내장)" : device.name
                        if app.preferredMicUID == device.uid {
                            Label(title, systemImage: "checkmark")
                        } else {
                            Text(title)
                        }
                    }
                }
            }

            Divider()

            if app.isAvoidingBluetoothHFP {
                Text("BT HFP 회피 적용 중 (내장 마이크 우선)")
            }

            Toggle("블루투스 연결 시 내장 마이크 우선", isOn: $app.preferBuiltInMicOverBluetooth)
                .accessibilityLabel("블루투스 연결 시 내장 마이크 우선, BT HFP 회피 적용 중")
        } label: {
            Text("마이크: \(app.activeMicrophoneDisplayName)")
        }
    }
}

extension STTProviderID {
    var menuDisplayName: String {
        switch self {
        case .livekitDeepgram: "LiveKit Deepgram Nova-3"
        case .livekitCartesia: "LiveKit Cartesia Ink-Whisper"
        case .elevenLabsScribe: "ElevenLabs Scribe v2"
        case .cartesiaDirect: "Cartesia Direct Ink-Whisper"
        case .groqWhisperLegacy: "Groq Whisper (레거시)"
        case .appleOnDevice: "Apple 온디바이스"
        case .qwen3LocalMLX: "Qwen3-ASR 로컬 (MLX)"
        }
    }
}

struct VoiceDraftMenuPreview: View {
    @ObservedObject var app: AppModel
    @ObservedObject var studio: StudioModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride

    var body: some View {
        let isDark = colorScheme == .dark
        let increasedContrast = a11yOverride?.increasedContrast ?? (contrast == .increased)
        let effectiveReduceTransparency = a11yOverride?.reduceTransparency ?? reduceTransparency
        let cardBackground: Color = {
            if isDark {
                return effectiveReduceTransparency ? Theme.darkCard : Theme.darkCard.opacity(0.88)
            }
            return effectiveReduceTransparency ? Color.white : Color.white.opacity(0.88)
        }()
        let primaryInk = isDark ? Theme.textOnNavy : Theme.ink
        let accentInk = isDark ? Theme.textOnNavy : Theme.navy
        let secondaryInk = Theme.mutedText(increasedContrast: increasedContrast, dark: isDark)
        let badgeBackground = isDark ? Theme.selected : Theme.surface
        let badgeStroke = Theme.borderColor(increasedContrast: increasedContrast, dark: isDark)
        let errorInk = isDark ? Theme.hudErrorText : Theme.error

        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Image(systemName: app.isEffectiveLocalOnly ? "lock.shield.fill" : "waveform")
                    .foregroundStyle(accentInk)
                    .accessibilityHidden(true)
                Text("VoiceDraft 메뉴")
                    .font(.system(size: 14, weight: .semibold))
                    .foregroundStyle(primaryInk)
                Spacer()
                if app.isEffectiveLocalOnly {
                    Text("로컬 전용")
                        .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                        .foregroundStyle(accentInk)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 2)
                        .background(badgeBackground, in: Capsule())
                        .overlay(Capsule().stroke(badgeStroke, lineWidth: increasedContrast ? 1.5 : 0))
                }
            }
            Text(app.menuStatusSummary)
                .font(.system(size: 13))
                .foregroundStyle(primaryInk)
            if let sanitizedHealth = app.sanitizedMenuHealthSummary {
                Text(sanitizedHealth)
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(errorInk)
            }
            Divider()
                .overlay(Theme.borderColor(increasedContrast: increasedContrast, dark: isDark))
            Label(app.phase == .recording ? "받아쓰기 마치기" : "받아쓰기 시작", systemImage: "mic")
                .font(.system(size: 13))
                .foregroundStyle(primaryInk)
            Label("음성 인식 엔진: \(app.effectiveSTTProvider.menuDisplayName)", systemImage: "waveform")
                .font(.system(size: Theme.minReadableFontSize))
                .foregroundStyle(secondaryInk)
            Label("문장 다듬기 AI: \(app.effectiveLLMDisplayTitle)", systemImage: "sparkles")
                .font(.system(size: Theme.minReadableFontSize))
                .foregroundStyle(secondaryInk)
            Label("마이크: \(app.activeMicrophoneDisplayName)", systemImage: "mic.fill")
                .font(.system(size: Theme.minReadableFontSize))
                .foregroundStyle(secondaryInk)
            Divider()
                .overlay(Theme.borderColor(increasedContrast: increasedContrast, dark: isDark))
            HStack {
                Text("VoiceDraft 열기")
                Spacer()
                Text("설정…")
            }
            .font(.system(size: 13, weight: .medium))
            .foregroundStyle(accentInk)
        }
        .padding(16)
        .frame(width: 340, alignment: .leading)
        .background(cardBackground, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(
                    Theme.borderColor(increasedContrast: increasedContrast, dark: isDark),
                    lineWidth: Theme.borderWidth(increasedContrast: increasedContrast)
                )
        )
    }
}
