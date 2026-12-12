import SwiftUI
import VoiceDraftCore

struct CommandsView: View {
    @Environment(\.workspaceContentInset) private var contentInset
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var studio: StudioModel
    @ObservedObject private var store: WorkspaceStore
    @ObservedObject private var app: AppModel
    @State private var query = ""
    @State private var editing: VoiceCommand?
    @State private var deleting: VoiceCommand?
    @State private var errorMessage: String?

    private var increasedContrast: Bool {
        a11yOverride?.increasedContrast ?? (contrast == .increased)
    }

    init(studio: StudioModel) {
        self.studio = studio; _store = ObservedObject(wrappedValue: studio.store)
        _app = ObservedObject(wrappedValue: studio.app)
    }

    private var commands: [VoiceCommand] {
        store.state.commands.filter { query.isEmpty || $0.title.localizedStandardContains(query) || $0.instruction.localizedStandardContains(query) }
            .sorted { ($0.shortcut ?? 10, $0.title) < ($1.shortcut ?? 10, $1.title) }
    }
    private var processing: Bool { studio.busy || app.busy }
    private var isLocalOnlyBlocked: Bool { app.isEffectiveLocalOnly && !app.canUseLocalOllama }

    private var presetTemplates: [VoiceCommand] {
        [
            VoiceCommand(
                title: "정중하게 다듬기",
                instruction: "원문의 사실을 바꾸지 말고 정중하고 자연스러운 한국어로 다듬어 주세요.",
                executionMode: .mode1Selection,
                outputTarget: .autoInsertOrPopup
            ),
            VoiceCommand(
                title: "핵심 3줄 요약",
                instruction: "선택한 글의 핵심 내용을 3줄 이내로 간단히 정리해 주세요.",
                executionMode: .mode1Selection,
                outputTarget: .forceResultPopup
            ),
            VoiceCommand(
                title: "음성 지시로 선택 문장 수정",
                instruction: "사용자가 말한 지시사항에 맞춰 선택한 텍스트를 자연스럽게 수정하세요.",
                executionMode: .mode2VoicePlusSelection,
                outputTarget: .autoInsertOrPopup
            )
        ]
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("나만의 명령").font(Theme.pageTitle)
                Spacer()
                Button { editing = VoiceCommand(title: "", instruction: "", executionMode: .mode1Selection) } label: { Label("명령 추가", systemImage: "plus") }
                    .buttonStyle(.borderedProminent).disabled(processing)
            }

            LocalOnlyShieldBadge(
                isLocalOnly: app.localOnlyBinding,
                disabled: processing || app.isFixture
            )

            if isLocalOnlyBlocked {
                Label(
                    "로컬 전용 모드에서는 사용자 명령의 외부 LLM 전송이 차단됩니다. 이 Mac의 Ollama를 설정하면 텍스트 명령을 실행할 수 있습니다.",
                    systemImage: "hand.raised.fill"
                )
                .font(.system(size: 13, weight: .medium))
                .foregroundStyle(Theme.error)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Theme.errorSurface, in: RoundedRectangle(cornerRadius: 8))
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("Mode 1(마이크 없이 선택 텍스트 즉시 변환) 또는 Mode 2(음성 명령 + 선택 문맥)로 실행합니다.")
                Text("단축키 Ctrl+Opt+1~9로 바로 호출할 수 있으며 보호 앱에서는 결과 팝업으로 안전하게 표시됩니다.")
            }.font(.system(size: 14)).foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast)).fixedSize(horizontal: false, vertical: true)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    Text("추천 템플릿:")
                        .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                        .foregroundStyle(Theme.mutedOnInset)
                    ForEach(presetTemplates, id: \.title) { preset in
                        Button("+ \(preset.title)") {
                            editing = preset
                        }
                        .disabled(processing || app.isFixture)
                    }
                }
            }

            Text("명령 검색").font(.system(size: 14, weight: .medium))
            TextField("명령 검색", text: $query).textFieldStyle(.roundedBorder)
                .accessibilityLabel("명령 검색")
            if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil } }
            if commands.isEmpty {
                LibraryEmptyView(title: "표시할 명령이 없습니다", message: "자주 쓰는 문장 처리 방법을 명령으로 저장하세요.", symbol: "command")
            } else {
                List(commands) { command in
                    VStack(alignment: .leading, spacing: 12) {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Text(command.title).font(.system(size: 17, weight: .semibold))
                            commandBadge(
                                command.executionMode == .mode1Selection ? "선택 텍스트 (마이크 없음)" : "음성 + 선택 문맥",
                                systemImage: command.executionMode == .mode1Selection ? "text.cursor" : "mic"
                            )
                            commandBadge(
                                command.outputTarget == .forceResultPopup ? "항상 결과 팝업" : "자동 입력 · 보호 앱 팝업",
                                systemImage: command.outputTarget == .forceResultPopup ? "rectangle.portrait.on.rectangle.portrait" : "arrow.turn.down.right"
                            )
                            Spacer()
                            if let shortcut = command.shortcut {
                                Text("⌃⌥\(shortcut)").font(.system(size: 12, design: .monospaced))
                                    .accessibilityLabel("단축키 Ctrl Option \(shortcut)")
                            }
                            Button("편집") { editing = command }.disabled(processing)
                            Button("삭제", role: .destructive) { deleting = command }.disabled(processing)
                        }
                        Text(command.instruction).font(.system(size: 14)).foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                        HStack(spacing: 8) {
                            Button {
                                studio.runCommand(command, voice: false)
                            } label: {
                                Label("선택 텍스트 실행", systemImage: "text.cursor")
                            }
                            Button {
                                studio.runCommand(command, voice: true)
                            } label: {
                                Label("음성으로 실행", systemImage: "mic")
                            }
                            if command.executionMode == .mode1Selection {
                                Text("단축키 기본: Mode 1")
                                    .font(.system(size: Theme.minReadableFontSize))
                                    .foregroundStyle(Theme.mutedOnInset)
                            } else {
                                Text("단축키 기본: Mode 2")
                                    .font(.system(size: Theme.minReadableFontSize))
                                    .foregroundStyle(Theme.mutedOnInset)
                            }
                        }.disabled(processing || app.isFixture || isLocalOnlyBlocked)
                    }.padding(.vertical, 12)
                }.listStyle(.inset)
            }
        }.padding(contentInset)
        .sheet(item: $editing) { CommandEditor(store: store, app: app, command: $0) }
        .confirmationDialog("명령을 삭제할까요?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("명령 삭제", role: .destructive) {
                guard let deleting else { return }
                do { try store.update { $0.commands.removeAll { $0.id == deleting.id }; $0.deleted[deleting.id] = Date() } }
                catch { errorMessage = error.localizedDescription }
                self.deleting = nil
            }.disabled(processing)
            Button("취소", role: .cancel) { deleting = nil }
        }
    }

    private func commandBadge(_ title: String, systemImage: String) -> some View {
        Label(title, systemImage: systemImage)
            .font(.system(size: Theme.minReadableFontSize, weight: .medium))
            .foregroundStyle(Theme.navy)
            .padding(.horizontal, 8)
            .padding(.vertical, 2)
            .background(Theme.surface, in: Capsule())
            .overlay(
                Capsule()
                    .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: increasedContrast ? 1.5 : 0)
            )
    }
}

private struct CommandEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: WorkspaceStore
    @ObservedObject var app: AppModel
    @State var command: VoiceCommand
    @State private var sampleInput = "내일 오후 세 시 회의 안건을 간단히 정리해 주세요."
    @State private var routingPreview: String?
    @State private var errorMessage: String?

    private var shortcut: Binding<Int> {
        Binding(get: { command.shortcut ?? 0 }, set: { command.shortcut = $0 == 0 ? nil : $0 })
    }
    private var conflict: Bool {
        command.shortcut != nil && store.state.commands.contains { $0.id != command.id && $0.shortcut == command.shortcut }
    }
    private var valid: Bool {
        !command.title.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
        !command.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !conflict &&
        (command.shortcut.map { (1...9).contains($0) } ?? true)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("명령 편집").font(Theme.pageTitle)
            TextField("명령 이름", text: $command.title).textFieldStyle(.roundedBorder)
            Text("처리 지시").font(.system(size: 14, weight: .semibold))
            PlainTextEditor(text: $command.instruction, label: "명령 처리 지시")
                .frame(minHeight: 150).background(Color(nsColor: .textBackgroundColor))
            Picker("단축키 번호", selection: shortcut) {
                Text("없음").tag(0)
                ForEach(1...9, id: \.self) { Text("⌃⌥\($0)").tag($0) }
            }
            VStack(alignment: .leading, spacing: 4) {
                Picker("실행 방식", selection: $command.executionMode) {
                    Text("선택 텍스트 변환").tag(CommandExecutionMode.mode1Selection)
                    Text("음성+선택 변환").tag(CommandExecutionMode.mode2VoicePlusSelection)
                }
                .pickerStyle(.segmented)
                .accessibilityLabel("실행 방식")
                .accessibilityHint(
                    command.executionMode == .mode1Selection
                        ? "Mode 1: 마이크를 켜지 않고 선택한 텍스트만 즉시 변환합니다."
                        : "Mode 2: 음성 지시와 선택 텍스트를 함께 변환합니다."
                )
                Text(
                    command.executionMode == .mode1Selection
                        ? "Mode 1 · 마이크를 켜지 않고 선택된 텍스트만 즉시 변환합니다."
                        : "Mode 2 · 음성으로 말한 지시와 선택된 텍스트(없어도 가능)를 함께 처리합니다."
                )
                .font(.system(size: Theme.minReadableFontSize))
                .foregroundStyle(Theme.mutedOnInset)
            }
            Picker("결과 출력", selection: $command.outputTarget) {
                Text("대상 앱 입력 (불가 시 팝업)").tag(CommandOutputTarget.autoInsertOrPopup)
                Text("항상 결과 팝업으로 표시").tag(CommandOutputTarget.forceResultPopup)
            }
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Text("동작 경로 미리보기").font(.system(size: 13, weight: .semibold))
                    Spacer()
                    Button("미리보기 테스트") {
                        routingPreview = simulatedRoutingDescription
                    }
                    .buttonStyle(.bordered)
                }
                TextField("샘플 선택 텍스트", text: $sampleInput).textFieldStyle(.roundedBorder)
                if let routingPreview {
                    Text(routingPreview)
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.navy)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
            if conflict { LibraryNotice("이 단축키는 다른 명령에서 사용 중입니다. 다른 번호를 선택하세요.") }
            if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil } }
            HStack {
                Spacer(); Button("취소", role: .cancel) { dismiss() }
                Button("저장", action: save).buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction).disabled(!valid)
            }
        }.padding(24).frame(width: 560)
    }

    private var simulatedRoutingDescription: String {
        if app.isEffectiveLocalOnly && !app.canUseLocalOllama {
            return "차단됨 (로컬 전용 모드): '\(sampleInput)'은 외부 LLM으로 전송되지 않으며 클라우드 명령을 중단합니다."
        }
        let micText = command.executionMode == .mode1Selection
            ? "Mode 1(마이크 미사용)로 선택 텍스트(\(sampleInput.count)자)를 읽고"
            : "Mode 2로 음성 지시 + 선택 텍스트(\(sampleInput.count)자)를 합쳐"
        let outText = command.outputTarget == .forceResultPopup
            ? "항상 결과 팝업(수동 복사)에 표시합니다."
            : "일반 앱이면 직접 삽입(5초 내 되돌리기 지원), 터미널·보호 앱이면 결과 팝업으로 전환합니다."
        return "\(micText) 처리한 뒤 \(outText)"
    }

    private func save() {
        guard valid else { return }
        command.title = command.title.trimmingCharacters(in: .whitespacesAndNewlines)
        command.updatedAt = Date()
        do {
            try store.update { state in
                if let index = state.commands.firstIndex(where: { $0.id == command.id }) { state.commands[index] = command }
                else { state.commands.append(command) }
            }
            dismiss()
        } catch { errorMessage = error.localizedDescription }
    }
}

struct MemoryProfilesView: View {
    @ObservedObject var studio: StudioModel

    var body: some View {
        StylesAndMemoryView(studio: studio)
    }
}

struct ProfileSampleEditor: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var studio: StudioModel
    @State private var name = ""
    @State private var sample = ""
    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("예문으로 문체 만들기").font(Theme.pageTitle)
            TextField("문체 이름", text: $name).textFieldStyle(.roundedBorder)
            Text("원하는 말투를 보여주는 예문을 입력하세요. 만들기를 누르면 예문을 AI로 분석해 문체 지시로 저장합니다.")
                .font(.system(size: 14)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
            PlainTextEditor(text: $sample, editable: !studio.busy, label: "문체 예문").frame(minHeight: 240)
                .background(Color(nsColor: .textBackgroundColor))
            if let error = studio.errorMessage { LibraryNotice(error) }
            if studio.busy { ProgressView(studio.progress) }
            HStack {
                Spacer(); Button(studio.busy ? "생성 취소" : "취소", role: .cancel) { if studio.busy { studio.cancel() }; dismiss() }
                Button("만들기") {
                    Task {
                        let previous = Set(studio.store.state.profiles.map(\.id))
                        await studio.createProfile(name: name.trimmingCharacters(in: .whitespacesAndNewlines), sample: sample)
                        if studio.store.state.profiles.contains(where: { !previous.contains($0.id) }) { dismiss() }
                    }
                }.buttonStyle(.borderedProminent).keyboardShortcut(.defaultAction)
                    .disabled(studio.busy || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || sample.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }.padding(24).frame(width: 540).interactiveDismissDisabled(studio.busy)
    }
}
