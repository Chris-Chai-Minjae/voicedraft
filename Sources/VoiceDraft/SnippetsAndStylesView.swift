import AppKit
import SwiftUI
import VoiceDraftCore

@MainActor
public enum PersonalizationStoreActions {
    public static func setDefaultProfile(_ profileID: UUID?, in store: WorkspaceStore) throws {
        let now = Date()
        try store.update { state in
            for idx in state.profiles.indices {
                let shouldDefault = (profileID != nil && state.profiles[idx].id == profileID)
                if state.profiles[idx].isDefault != shouldDefault {
                    state.profiles[idx].isDefault = shouldDefault
                    state.profiles[idx].updatedAt = now
                }
            }
        }
    }

    @discardableResult
    public static func upsertSnippetNormalized(_ rule: SnippetRule, in store: WorkspaceStore) throws -> SnippetRule {
        var updated = rule
        updated.trigger = rule.trigger.trimmingCharacters(in: .whitespacesAndNewlines)
        updated.normalizedTrigger = SnippetEngine.normalize(updated.trigger)
        updated.expansion = rule.expansion
        updated.updatedAt = Date()
        try store.upsertSnippet(updated)
        return updated
    }

    @discardableResult
    public static func bindAppStyleRule(
        bundleID: String,
        appName: String,
        preset: StylePreset,
        customInstruction: String = "",
        profileID: UUID? = nil,
        pinned: Bool = false,
        enabled: Bool = true,
        existingID: UUID? = nil,
        in store: WorkspaceStore
    ) throws -> AppStyleRule {
        let rule = AppStyleRule(
            id: existingID ?? UUID(),
            updatedAt: Date(),
            bundleID: bundleID,
            appName: appName,
            preset: preset,
            customInstruction: customInstruction,
            profileID: profileID,
            pinned: pinned,
            enabled: enabled
        )
        try store.upsertAppStyle(rule)
        return rule
    }

    public static func setMemoryCloudEgress(_ entryID: UUID, allowed: Bool, in store: WorkspaceStore) throws {
        try store.update { state in
            guard let index = state.memories.firstIndex(where: { $0.id == entryID }) else { return }
            state.memories[index].cloudEgressAllowed = allowed
            state.memories[index].updatedAt = Date()
        }
    }
}

struct SnippetsView: View {
    @Environment(\.workspaceContentInset) private var contentInset
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var studio: StudioModel
    @ObservedObject private var store: WorkspaceStore
    @ObservedObject private var app: AppModel
    @State private var query = ""
    @State private var editing: SnippetRule?
    @State private var deleting: SnippetRule?
    @State private var errorMessage: String?

    private var increasedContrast: Bool {
        a11yOverride?.increasedContrast ?? (contrast == .increased)
    }

    init(studio: StudioModel) {
        self.studio = studio
        _store = ObservedObject(wrappedValue: studio.store)
        _app = ObservedObject(wrappedValue: studio.app)
    }

    private var processing: Bool { studio.busy || app.busy }

    private var filteredSnippets: [SnippetRule] {
        store.state.snippets
            .filter {
                query.isEmpty
                    || $0.trigger.localizedStandardContains(query)
                    || $0.normalizedTrigger.localizedStandardContains(query)
                    || $0.expansion.localizedStandardContains(query)
            }
            .sorted {
                if $0.updatedAt != $1.updatedAt { return $0.updatedAt > $1.updatedAt }
                return $0.trigger < $1.trigger
            }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack {
                Text("스니펫").font(Theme.pageTitle)
                Spacer()
                Button {
                    editing = SnippetRule(trigger: "", expansion: "")
                } label: {
                    Label("스니펫 추가", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(processing || app.isFixture)
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("단독 발화가 스니펫 키워드와 정확히 일치하면 AI 다듬기를 거치지 않고 즉시 지정된 문구로 바뀝니다.")
                Text("문장 끝의 마침표·물음표·느낌표·공백은 자동으로 정규화되며, 긴 문장 안의 부분 일치에서는 작동하지 않습니다.")
            }
            .font(.system(size: 14))
            .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
            .fixedSize(horizontal: false, vertical: true)

            TextField("스니펫 검색", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("스니펫 검색")

            if let errorMessage {
                LibraryNotice(errorMessage) { self.errorMessage = nil }
            }

            if filteredSnippets.isEmpty {
                LibraryEmptyView(
                    title: "등록된 스니펫이 없습니다",
                    message: "자주 쓰는 계좌 안내, 이메일 서명, 정형 안내 문구를 스니펫으로 추가하세요.",
                    symbol: "text.badge.plus"
                )
            } else {
                List(filteredSnippets) { rule in
                    VStack(alignment: .leading, spacing: 10) {
                        HStack(alignment: .center, spacing: 12) {
                            Toggle("사용", isOn: Binding(
                                get: { rule.enabled },
                                set: { enabled in
                                    var next = rule
                                    next.enabled = enabled
                                    do {
                                        _ = try PersonalizationStoreActions.upsertSnippetNormalized(next, in: store)
                                    } catch {
                                        errorMessage = ErrorSanitizer.userMessage(for: error)
                                    }
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.checkbox)
                            .accessibilityLabel("스니펫 사용: \(rule.trigger)")

                            Text(rule.trigger)
                                .font(.system(size: 16, weight: .semibold))
                                .foregroundStyle(Theme.ink)

                            Text(rule.normalizedTrigger.isEmpty ? SnippetEngine.normalize(rule.trigger) : rule.normalizedTrigger)
                                .font(.system(size: Theme.minReadableFontSize, design: .monospaced))
                                .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 2)
                                .background(Theme.surface, in: Capsule())
                                .overlay(
                                    Capsule()
                                        .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: increasedContrast ? 1.5 : 0)
                                )

                            Spacer()

                            Text("사용 \(rule.uses)회")
                                .font(.system(size: Theme.minReadableFontSize))
                                .monospacedDigit()
                                .foregroundStyle(Theme.muted)

                            Button("편집") { editing = rule }.disabled(processing || app.isFixture)
                            Button("삭제", role: .destructive) { deleting = rule }.disabled(processing || app.isFixture)
                        }

                        Text(rule.expansion)
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.muted)
                            .fixedSize(horizontal: false, vertical: true)
                            .textSelection(.enabled)
                    }
                    .padding(.vertical, 10)
                    .disabled(processing)
                }
                .listStyle(.inset)
            }
        }
        .padding(contentInset)
        .sheet(item: $editing) { SnippetEditorSheet(store: store, rule: $0) }
        .confirmationDialog(
            "스니펫을 삭제할까요?",
            isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }),
            titleVisibility: .visible
        ) {
            Button("스니펫 삭제", role: .destructive) {
                guard let deleting else { return }
                do {
                    try store.deleteSnippet(deleting.id)
                } catch {
                    errorMessage = ErrorSanitizer.userMessage(for: error)
                }
                self.deleting = nil
            }
            Button("취소", role: .cancel) { deleting = nil }
        }
    }
}

private struct SnippetEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: WorkspaceStore
    @State var rule: SnippetRule
    @State private var errorMessage: String?

    private var normalizedPreview: String {
        SnippetEngine.normalize(rule.trigger)
    }

    private var duplicateTrigger: Bool {
        guard !normalizedPreview.isEmpty else { return false }
        return store.state.snippets.contains {
            $0.id != rule.id && SnippetEngine.normalize($0.trigger) == normalizedPreview
        }
    }

    private var canSave: Bool {
        !normalizedPreview.isEmpty
            && !rule.expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            && !duplicateTrigger
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("스니펫 편집").font(Theme.pageTitle)
            VStack(alignment: .leading, spacing: 6) {
                Text("발화 키워드 (예: 계좌번호 안내)").font(.system(size: 14, weight: .semibold))
                TextField("호출 문구", text: $rule.trigger).textFieldStyle(.roundedBorder)
                Text("정규화 키: \(normalizedPreview.isEmpty ? "-" : normalizedPreview)")
                    .font(.system(size: Theme.minReadableFontSize, design: .monospaced))
                    .foregroundStyle(Theme.muted)
            }
            if duplicateTrigger {
                LibraryNotice("같은 정규화 키워드를 사용하는 스니펫이 이미 존재합니다.")
            }
            Text("확장 결과 문구").font(.system(size: 14, weight: .semibold))
            PlainTextEditor(text: $rule.expansion, label: "스니펫 확장 내용")
                .frame(minHeight: 160)
                .background(Color(nsColor: .textBackgroundColor))
            Toggle("사용함", isOn: $rule.enabled)
            if let errorMessage {
                LibraryNotice(errorMessage) { self.errorMessage = nil }
            }
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                Button("저장") {
                    do {
                        _ = try PersonalizationStoreActions.upsertSnippetNormalized(rule, in: store)
                        dismiss()
                    } catch {
                        errorMessage = ErrorSanitizer.userMessage(for: error)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSave)
            }
        }
        .padding(24)
        .frame(width: 540)
        .background(WindowAppearanceAccessor(appearanceName: .aqua))
    }
}

struct StylesAndMemoryView: View {
    @Environment(\.workspaceContentInset) private var contentInset
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ObservedObject var studio: StudioModel
    @ObservedObject private var store: WorkspaceStore
    @ObservedObject private var app: AppModel

    private var increasedContrast: Bool {
        a11yOverride?.increasedContrast ?? (contrast == .increased)
    }

    @State private var tab = 0
    @State private var editingProfile: WritingProfile?
    @State private var samplePresented = false
    @State private var appPickerPresented = false
    @State private var editingAppStyle: AppStyleRule?
    @State private var editingMemory: MemoryEntry?
    @State private var deletingProfile: WritingProfile?
    @State private var deletingAppStyle: AppStyleRule?
    @State private var deletingMemory: MemoryEntry?
    @State private var errorMessage: String?

    init(studio: StudioModel) {
        self.studio = studio
        _store = ObservedObject(wrappedValue: studio.store)
        _app = ObservedObject(wrappedValue: studio.app)
    }

    private var processing: Bool { studio.busy || app.busy }

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("문체와 메모리").font(Theme.pageTitle)
            if let errorMessage {
                LibraryNotice(errorMessage) { self.errorMessage = nil }
            }
            Picker("개인화 항목", selection: $tab) {
                Text("문체").tag(0)
                Text("메모리").tag(1)
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("문체와 메모리 탭")

            if tab == 0 {
                stylesTab
            } else {
                memoriesTab
            }
        }
        .padding(contentInset)
        .sheet(item: $editingProfile) { ProfileEditorSheet(store: store, profile: $0) }
        .sheet(isPresented: $samplePresented) { ProfileSampleEditor(studio: studio) }
        .sheet(item: $editingAppStyle) { AppStyleRuleSheet(store: store, rule: $0) }
        .sheet(item: $editingMemory) { MemoryEditorSheet(store: store, entry: $0) }
        .confirmationDialog(
            "항목을 삭제할까요?",
            isPresented: Binding(
                get: { deletingProfile != nil || deletingAppStyle != nil || deletingMemory != nil },
                set: { if !$0 { deletingProfile = nil; deletingAppStyle = nil; deletingMemory = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("삭제", role: .destructive, action: performDelete).disabled(processing)
            Button("취소", role: .cancel) {
                deletingProfile = nil
                deletingAppStyle = nil
                deletingMemory = nil
            }
        }
    }

    private var stylesTab: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 20) {
                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        Text("문체 프로필").font(Theme.sectionTitle)
                        Spacer()
                        Button {
                            editingProfile = WritingProfile(name: "", instruction: "")
                        } label: {
                            Label("직접 추가", systemImage: "plus")
                        }
                        .disabled(processing || app.isFixture)
                        Button {
                            samplePresented = true
                        } label: {
                            Label("예문으로 만들기", systemImage: "text.badge.star")
                        }
                        .disabled(processing || app.isFixture)
                    }

                    Picker("현재 사용 문체", selection: $studio.profileID) {
                        Text("자동/기본 규칙 따르기").tag("")
                        ForEach(store.state.profiles) { Text($0.name).tag($0.id.uuidString) }
                    }
                    .accessibilityLabel("현재 사용 문체")
                    .disabled(processing)

                    if store.state.profiles.isEmpty {
                        Text("등록된 문체 프로필이 없습니다. 기본 문체 또는 예문 분석으로 추가하세요.")
                            .font(.system(size: 14))
                            .foregroundStyle(Theme.muted)
                    } else {
                        ForEach(store.state.profiles) { profile in
                            VStack(alignment: .leading, spacing: 8) {
                                HStack {
                                    Text(profile.name)
                                        .font(.system(size: 16, weight: .semibold))
                                        .foregroundStyle(Theme.ink)
                                    if profile.isDefault {
                                        Label("기본 프로필", systemImage: "star.fill")
                                            .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                                            .foregroundStyle(Theme.navy)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 2)
                                            .background(Color.white, in: Capsule())
                                            .overlay(Capsule().stroke(Theme.divider, lineWidth: 1))
                                    }
                                    if let overrideLang = profile.languageOverride, !overrideLang.isEmpty {
                                        Text(overrideLang)
                                            .font(.system(size: Theme.minReadableFontSize, design: .monospaced))
                                            .foregroundStyle(Theme.mutedOnInset)
                                    }
                                    Spacer()
                                    if !profile.isDefault {
                                        Button("기본으로 지정") {
                                            do {
                                                try PersonalizationStoreActions.setDefaultProfile(profile.id, in: store)
                                            } catch {
                                                errorMessage = ErrorSanitizer.userMessage(for: error)
                                            }
                                        }
                                        .disabled(processing || app.isFixture)
                                    }
                                    Button("편집") { editingProfile = profile }.disabled(processing || app.isFixture)
                                    Button("삭제", role: .destructive) { deletingProfile = profile }.disabled(processing || app.isFixture)
                                }
                                Text(profile.instruction)
                                    .font(.system(size: 14))
                                    .foregroundStyle(Theme.mutedOnInset)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                            .padding(12)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: increasedContrast ? 1.5 : 0)
                            )
                        }
                    }
                }

                Divider().overlay(Theme.divider)

                VStack(alignment: .leading, spacing: 12) {
                    HStack {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("앱별 자동 문체 규칙").font(Theme.sectionTitle)
                            Text("특정 앱에서 받아쓰기를 실행할 때 적용할 문체를 선택합니다. ‘원문 그대로’에서는 문체를 바꾸지 않습니다. 로컬 전용에서는 이 Mac의 Ollama에만 문체를 적용합니다.")
                                .font(.system(size: 13))
                                .foregroundStyle(Theme.muted)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                        Spacer()
                        Button {
                            appPickerPresented = true
                        } label: {
                            Label("앱 규칙 추가", systemImage: "plus")
                        }
                        .buttonStyle(.borderedProminent)
                        .disabled(processing || app.isFixture)
                        .popover(isPresented: $appPickerPresented, arrowEdge: .bottom) {
                            AppPickerPopover(
                                title: "문체 적용 앱 선택",
                                blockProtectedApps: false,
                                excludedBundleIDs: []
                            ) { candidate in
                                editingAppStyle = AppStyleRule(
                                    bundleID: candidate.bundleID,
                                    appName: candidate.displayName,
                                    preset: .formalBusiness
                                )
                            }
                        }
                    }

                    if store.state.appStyles.isEmpty {
                        LibraryEmptyView(
                            title: "등록된 앱별 규칙이 없습니다",
                            message: "앱 규칙 추가 버튼을 눌러 Slack, 메모, Mail 등의 앱에 맞는 톤을 연결하세요.",
                            symbol: "macwindow.badge.plus"
                        )
                    } else {
                        ForEach(store.state.appStyles.sorted { ($0.pinned ? 0 : 1, $0.appName) < ($1.pinned ? 0 : 1, $1.appName) }) { rule in
                            HStack(alignment: .top, spacing: 12) {
                                Image(nsImage: AppDiscoveryCatalog.icon(for: InstalledAppCandidate(bundleID: rule.bundleID, displayName: rule.appName)))
                                    .resizable()
                                    .frame(width: 28, height: 28)
                                VStack(alignment: .leading, spacing: 4) {
                                    HStack(spacing: 8) {
                                        Text(rule.appName)
                                            .font(.system(size: 15, weight: .semibold))
                                            .foregroundStyle(Theme.ink)
                                        Text(rule.preset.displayTitle)
                                            .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                                            .foregroundStyle(Theme.mutedOnInset)
                                            .padding(.horizontal, 8)
                                            .padding(.vertical, 2)
                                            .background(Color.white, in: Capsule())
                                        if rule.pinned {
                                            Label("고정 우선", systemImage: "pin.fill")
                                                .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                                                .foregroundStyle(Theme.navy)
                                        }
                                    }
                                    Text(rule.bundleID)
                                        .font(.system(size: Theme.minReadableFontSize, design: .monospaced))
                                        .foregroundStyle(Theme.mutedOnInset)
                                    if !rule.customInstruction.isEmpty {
                                        Text(rule.customInstruction)
                                            .font(.system(size: 13))
                                            .foregroundStyle(Theme.mutedOnInset)
                                            .fixedSize(horizontal: false, vertical: true)
                                    }
                                }
                                Spacer()
                                Toggle("활성", isOn: Binding(
                                    get: { rule.enabled },
                                    set: { enabled in
                                        do {
                                            _ = try PersonalizationStoreActions.bindAppStyleRule(
                                                bundleID: rule.bundleID,
                                                appName: rule.appName,
                                                preset: rule.preset,
                                                customInstruction: rule.customInstruction,
                                                profileID: rule.profileID,
                                                pinned: rule.pinned,
                                                enabled: enabled,
                                                existingID: rule.id,
                                                in: store
                                            )
                                        } catch {
                                            errorMessage = ErrorSanitizer.userMessage(for: error)
                                        }
                                    }
                                ))
                                .labelsHidden()
                                .toggleStyle(.checkbox)
                                .accessibilityLabel("\(rule.appName) 문체 규칙 활성화")

                                Button("편집") { editingAppStyle = rule }.disabled(processing || app.isFixture)
                                Button("삭제", role: .destructive) { deletingAppStyle = rule }.disabled(processing || app.isFixture)
                            }
                            .padding(12)
                            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: increasedContrast ? 1.5 : 0)
                            )
                        }
                    }
                }
            }
            .padding(.vertical, 4)
        }
    }

    private var memoriesTab: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("기억할 선호사항과 배경을 관리합니다. 활성화한 항목만 사용되며, ‘클라우드 전달 허용’을 켠 항목만 외부 AI(Gemma 4)에 참고 자료로 전달됩니다.")
                    Text("로컬 전용 모드에서는 모든 메모리의 외부 전송이 차단됩니다.")
                }
                .font(.system(size: 14))
                .foregroundStyle(Theme.muted)
                .fixedSize(horizontal: false, vertical: true)
                Spacer()
                Button {
                    editingMemory = MemoryEntry(text: "")
                } label: {
                    Label("메모리 추가", systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .disabled(processing || app.isFixture)
            }

            if app.isEffectiveLocalOnly {
                Label("로컬 전용 모드 활성화 · 모든 메모리 외부 전송 차단 중", systemImage: "lock.shield.fill")
                    .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                    .foregroundStyle(Theme.navy)
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Theme.surface, in: RoundedRectangle(cornerRadius: 8))
                    .overlay(RoundedRectangle(cornerRadius: 8).stroke(Theme.divider, lineWidth: 1))
            }

            if store.state.memories.isEmpty {
                LibraryEmptyView(
                    title: "저장된 메모리가 없습니다",
                    message: "자주 쓰는 호칭이나 배경 정보를 추가하세요.",
                    symbol: "brain"
                )
            } else {
                List(store.state.memories.sorted { $0.updatedAt > $1.updatedAt }) { entry in
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 12) {
                            Toggle("사용", isOn: Binding(
                                get: { entry.enabled },
                                set: { enabled in
                                    do {
                                        try store.update { state in
                                            guard let index = state.memories.firstIndex(where: { $0.id == entry.id }) else { return }
                                            state.memories[index].enabled = enabled
                                            state.memories[index].updatedAt = Date()
                                        }
                                    } catch {
                                        errorMessage = ErrorSanitizer.userMessage(for: error)
                                    }
                                }
                            ))
                            .labelsHidden()
                            .toggleStyle(.checkbox)
                            .accessibilityLabel("메모리 사용: \(entry.text)")

                            Text(entry.text)
                                .font(.system(size: 16))
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                            Spacer()
                            Button("편집") { editingMemory = entry }.disabled(processing || app.isFixture)
                            Button("삭제", role: .destructive) { deletingMemory = entry }.disabled(processing || app.isFixture)
                        }
                        HStack {
                            Toggle("클라우드 AI 전달 허용", isOn: Binding(
                                get: { entry.cloudEgressAllowed },
                                set: { allowed in
                                    do {
                                        try PersonalizationStoreActions.setMemoryCloudEgress(entry.id, allowed: allowed, in: store)
                                    } catch {
                                        errorMessage = ErrorSanitizer.userMessage(for: error)
                                    }
                                }
                            ))
                            .font(.system(size: Theme.minReadableFontSize))
                            .toggleStyle(.switch)
                            .controlSize(.small)
                            .disabled(processing || app.isFixture || app.isEffectiveLocalOnly)
                            .accessibilityLabel("클라우드 AI 전달 허용: \(entry.text)")
                            Spacer()
                        }
                    }
                    .padding(.vertical, 10)
                    .disabled(processing)
                }
                .listStyle(.inset)
            }
        }
    }

    private func performDelete() {
        do {
            if let deletingAppStyle {
                try store.deleteAppStyle(deletingAppStyle.id)
            }
            if let entry = deletingMemory {
                try store.update { state in
                    state.memories.removeAll { $0.id == entry.id }
                    state.deleted[entry.id] = Date()
                }
            }
            if let profile = deletingProfile {
                try store.update { state in
                    state.profiles.removeAll { $0.id == profile.id }
                    state.deleted[profile.id] = Date()
                }
                if studio.profileID == profile.id.uuidString {
                    studio.profileID = ""
                }
            }
        } catch {
            errorMessage = ErrorSanitizer.userMessage(for: error)
        }
        deletingProfile = nil
        deletingAppStyle = nil
        deletingMemory = nil
    }
}

private struct ProfileEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: WorkspaceStore
    @State var profile: WritingProfile
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("문체 편집").font(Theme.pageTitle)
            TextField("문체 이름", text: $profile.name).textFieldStyle(.roundedBorder)
            Text("말투와 작성 규칙").font(.system(size: 14, weight: .semibold))
            PlainTextEditor(text: $profile.instruction, label: "문체 지시")
                .frame(minHeight: 170)
                .background(Color(nsColor: .textBackgroundColor))
            Picker("언어 재정의", selection: Binding(
                get: { profile.languageOverride ?? "" },
                set: { profile.languageOverride = $0.isEmpty ? nil : $0 }
            )) {
                Text("기본 설정 따름").tag("")
                Text("한국어 (ko)").tag("ko")
                Text("영어 (en)").tag("en")
            }
            Toggle("기본 프로필로 사용 (하나만 지정됨)", isOn: $profile.isDefault)
            if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil } }
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                Button("저장") {
                    do {
                        profile.name = profile.name.trimmingCharacters(in: .whitespacesAndNewlines)
                        profile.updatedAt = Date()
                        try store.update { state in
                            if profile.isDefault {
                                for idx in state.profiles.indices where state.profiles[idx].id != profile.id {
                                    state.profiles[idx].isDefault = false
                                }
                            }
                            if let index = state.profiles.firstIndex(where: { $0.id == profile.id }) {
                                state.profiles[index] = profile
                            } else {
                                state.profiles.append(profile)
                            }
                        }
                        dismiss()
                    } catch {
                        errorMessage = ErrorSanitizer.userMessage(for: error)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(profile.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || profile.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 540)
        .background(WindowAppearanceAccessor(appearanceName: .aqua))
    }
}

private struct AppStyleRuleSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: WorkspaceStore
    @State var rule: AppStyleRule
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("앱별 문체 규칙").font(Theme.pageTitle)
            HStack(spacing: 10) {
                Image(nsImage: AppDiscoveryCatalog.icon(for: InstalledAppCandidate(bundleID: rule.bundleID, displayName: rule.appName)))
                    .resizable()
                    .frame(width: 28, height: 28)
                VStack(alignment: .leading, spacing: 2) {
                    Text(rule.appName).font(.system(size: 16, weight: .semibold))
                    Text(rule.bundleID).font(.system(size: Theme.minReadableFontSize, design: .monospaced)).foregroundStyle(Theme.muted)
                }
            }

            Picker("문체 프리셋", selection: $rule.preset) {
                ForEach(StylePreset.allCases, id: \.self) { preset in
                    Text(preset.displayTitle).tag(preset)
                }
            }

            if rule.preset == .custom {
                Picker("연결할 문체 프로필", selection: $rule.profileID) {
                    Text("직접 지침만 사용").tag(UUID?.none)
                    ForEach(store.state.profiles) { profile in
                        Text(profile.name).tag(UUID?.some(profile.id))
                    }
                }
            } else {
                Text(rule.preset.defaultInstruction)
                    .font(.system(size: 13))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Text("추가 세부 지침 (선택)").font(.system(size: 14, weight: .semibold))
            TextField("예: 인사말은 생략하고 핵심만 작성", text: $rule.customInstruction, axis: .vertical)
                .textFieldStyle(.roundedBorder)
                .lineLimit(2...5)

            Toggle("수동 우선 고정 (다른 규칙보다 우선)", isOn: $rule.pinned)
            Toggle("규칙 활성화", isOn: $rule.enabled)

            if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil } }
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                Button("저장") {
                    do {
                        _ = try PersonalizationStoreActions.bindAppStyleRule(
                            bundleID: rule.bundleID,
                            appName: rule.appName,
                            preset: rule.preset,
                            customInstruction: rule.customInstruction,
                            profileID: rule.profileID,
                            pinned: rule.pinned,
                            enabled: rule.enabled,
                            existingID: rule.id,
                            in: store
                        )
                        dismiss()
                    } catch {
                        errorMessage = ErrorSanitizer.userMessage(for: error)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(WindowAppearanceAccessor(appearanceName: .aqua))
    }
}

private struct MemoryEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject var store: WorkspaceStore
    @State var entry: MemoryEntry
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("메모리 편집").font(Theme.pageTitle)
            PlainTextEditor(text: $entry.text, label: "기억할 내용")
                .frame(minHeight: 160)
                .background(Color(nsColor: .textBackgroundColor))
            Toggle("문장 처리에 사용", isOn: $entry.enabled)
            Toggle("클라우드 AI 전달 허용 (Gemma 4 참고용)", isOn: $entry.cloudEgressAllowed)
            if let errorMessage { LibraryNotice(errorMessage) { self.errorMessage = nil } }
            HStack {
                Spacer()
                Button("취소", role: .cancel) { dismiss() }
                Button("저장") {
                    do {
                        entry.updatedAt = Date()
                        try store.update { state in
                            if let index = state.memories.firstIndex(where: { $0.id == entry.id }) {
                                state.memories[index] = entry
                            } else {
                                state.memories.append(entry)
                            }
                        }
                        dismiss()
                    } catch {
                        errorMessage = ErrorSanitizer.userMessage(for: error)
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(entry.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
        }
        .padding(24)
        .frame(width: 520)
        .background(WindowAppearanceAccessor(appearanceName: .aqua))
    }
}
