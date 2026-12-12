// Portions adapted from opennookorg/betterwispr (Sources/BetterWispr/Features/Insights/InsightsView.swift @ 1fe15a50a296dee2cc6d35a8c1dc070680859723, Apache-2.0)
// Copyright 2026 Kartik Labhshetwar
// Licensed under Apache-2.0 — see THIRD_PARTY_NOTICES.md
// Apache-2.0 Section 4(b) modification summary for BetterWispr InsightsView:
//   Extracted only ViewThatFits, .contentTransition(.numericText()), and .monospacedDigit() micro-patterns
//   for VoiceDraft's Calm Home 3-metric strip with Korean char/min priority and above-the-fold editor (CR-12);
//   explicitly rejected full 4-tile Swift Charts dashboard and ShareLink bloat (S-10).

import SwiftUI
import VoiceDraftCore

struct HomeMetricStripPresentation: Equatable, Sendable {
    struct MetricTile: Equatable, Sendable {
        let title: String
        let value: String
        let subtitle: String?
        let accessibilityLabel: String
    }

    let totalCharactersText: String
    let cpmValue: Int
    let wpmValue: Int
    let speedPrimaryText: String
    let speedSecondaryText: String
    let documentCountText: String
    let streakDays: Int
    let savedMinutes: Int
    let inlineSummaryText: String
    let baselineExplanation: String
    let tiles: [MetricTile]

    init(stats: ProductivityStats, documentCount: Int) {
        let safeChars = max(0, stats.totalCharacters)
        let safeDocs = max(0, documentCount)
        let cpm = max(0, Int(stats.averageCPM.rounded()))
        let wpm = max(0, Int(stats.averageWPM.rounded()))
        let streak = max(0, stats.currentStreakDays)
        let saved = max(0, Int(stats.estimatedSavedMinutes.rounded()))

        let charsText = safeChars.formatted()
        let docsText = safeDocs.formatted()
        let speedPrimary = "\(cpm.formatted()) 자/분"
        let speedSecondary = "\(wpm.formatted()) WPM"

        self.totalCharactersText = charsText
        self.cpmValue = cpm
        self.wpmValue = wpm
        self.speedPrimaryText = speedPrimary
        self.speedSecondaryText = speedSecondary
        self.documentCountText = docsText
        self.streakDays = streak
        self.savedMinutes = saved
        self.inlineSummaryText = "연속 \(streak)일 · 약 \(saved)분 절약"
        self.baselineExplanation = "한국어 평균 타이핑 속도(분당 180자)와 실제 음성 입력 시간을 비교해 절약 시간을 추정합니다."
        self.tiles = [
            MetricTile(
                title: "누적 글자수",
                value: charsText,
                subtitle: nil,
                accessibilityLabel: "누적 글자수 \(charsText)자"
            ),
            MetricTile(
                title: "평균 속도 (자/분 · WPM)",
                value: speedPrimary,
                subtitle: speedSecondary,
                accessibilityLabel: "평균 속도 분당 \(cpm)자, \(wpm) WPM"
            ),
            MetricTile(
                title: "저장된 문서",
                value: docsText,
                subtitle: nil,
                accessibilityLabel: "저장된 문서 \(docsText)개"
            )
        ]
    }
}

struct ContentView: View {
    @ObservedObject var model: AppModel
    @State private var confirmCorrection = false
    @ObservedObject private var library: WorkspaceStore
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    private var increasedContrast: Bool { a11yOverride?.increasedContrast ?? (contrast == .increased) }
    init(model: AppModel) { self.model = model; library = model.library }

    var body: some View {
        GeometryReader { geometry in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    HStack(alignment: .top) {
                        VStack(alignment: .leading, spacing: 6) {
                            Text("생각은 자유롭게, 기록은 또렷하게").font(.system(size: 14)).foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                            Text("말로 시작하고,\n글로 완성하세요.")
                                .font(Theme.heroFont(for: geometry.size.width)).tracking(-1.9)
                                .foregroundStyle(Theme.ink).fixedSize(horizontal: false, vertical: true)
                            Text("떠오른 생각을 편하게 말해 보세요. VoiceDraft가 문장을 정돈해 드릴게요.")
                                .font(.system(size: 14)).foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                        }
                        Spacer()
                    }
                    HStack(spacing: 8) {
                        Image(systemName: model.phase == .recording ? "record.circle.fill" : "waveform")
                            .foregroundStyle(model.phase == .recording ? Theme.error : Theme.muted)
                            .accessibilityHidden(true)
                        Text(model.status).font(.system(size: 16, weight: .medium))
                        if model.phase == .transcribing || model.phase == .batchRecovering || model.phase == .polishing || model.phase == .committing { ProgressView().controlSize(.small) }
                    }
                    recordingControls
                    if let error = model.errorMessage {
                        Label(error, systemImage: "exclamationmark.circle")
                            .foregroundStyle(Theme.error).textSelection(.enabled).fixedSize(horizontal: false, vertical: true)
                    }
                    if !model.notice.isEmpty {
                        Text(model.notice).foregroundStyle(Theme.muted).textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    ProductivityMetricStrip(
                        stats: library.state.stats,
                        documentCount: library.state.documents.count
                    )
                    Text("다듬고, 이어 쓰세요").font(Theme.sectionTitle)
                    if geometry.size.width >= 900 {
                        HStack(alignment: .top, spacing: 16) { transcript; result }
                    } else { VStack(spacing: 16) { transcript; result } }
                    HStack {
                        Button("수정 내용 저장", action: model.saveEdits).disabled(model.currentDocumentID == nil || model.busy || model.isFixture)
                        Button("다시 다듬기", action: model.refineCurrent).disabled(model.rawTranscript.isEmpty || model.busy || model.isFixture)
                        if model.canUndoLastInsertion {
                            Button("입력 되돌리기") {
                                Task { await model.undoLastInsertion() }
                            }
                            .accessibilityHint("최근 5초 이내 앱에 직접 입력한 텍스트를 원래 내용으로 되돌립니다.")
                        }
                        if let suggestion = model.correctionSuggestion { Button("사전에 추가: \(suggestion.term) → \(suggestion.replacement)") { confirmCorrection = true } }
                    }
                    recentDocuments
                    Text("단축키를 누른 동안 녹음하고, 놓으면 처리합니다. 버튼으로 시작하면 한 번 더 눌러 마칩니다. 한 번에 최대 10분까지 녹음할 수 있습니다.")
                        .font(.system(size: 14)).foregroundStyle(Theme.muted).fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 8) {
                        Image(systemName: model.isEffectiveLocalOnly ? "lock.shield.fill" : "arrow.up.right.circle")
                            .accessibilityHidden(true)
                        Text(model.activePipelineNotice)
                    }.font(.system(size: 14)).foregroundStyle(Theme.muted)
                }.padding(Theme.contentInset(for: geometry.size.width))
            }
        }
        .background(Color.white)
        .frame(minWidth: 540, minHeight: 500)
        .confirmationDialog("이 수정을 개인 사전에 반영할까요? 이후 전사에 적용됩니다.", isPresented: $confirmCorrection) {
            Button("사전에 추가", action: model.learnCorrection)
        }
    }

    private var recentDocuments: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("최근 기록").font(Theme.sectionTitle).foregroundStyle(Theme.ink)
                Spacer()
                Button("모두 보기 →") { model.requestedPage = "history" }
                    .buttonStyle(.plain)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Theme.muted)
            }
            if library.state.documents.isEmpty {
                Text("첫 녹음을 마치면 기록이 여기에 남습니다.").foregroundStyle(Theme.muted).padding(.vertical, 14)
            } else {
                ForEach(library.state.documents.sorted { $0.updatedAt > $1.updatedAt }.prefix(3)) { document in
                    Divider().overlay(Theme.divider)
                    Button {
                        model.studio.lastDocumentID = document.id; model.requestedPage = "history"
                    } label: {
                        HStack(spacing: 16) {
                            Text(WorkspaceFormat.timeString(document.updatedAt))
                                .font(.system(size: Theme.minReadableFontSize, design: .monospaced))
                                .monospacedDigit()
                                .foregroundStyle(Theme.muted)
                                .frame(width: 62, alignment: .leading)
                            VStack(alignment: .leading, spacing: 4) {
                                HStack(spacing: 6) {
                                    if document.requiresLocalOnly {
                                        Image(systemName: "lock.shield.fill")
                                            .font(.system(size: Theme.minReadableFontSize))
                                            .foregroundStyle(Theme.navy)
                                            .accessibilityLabel("로컬 전용")
                                    }
                                    Text(document.title).font(.system(size: 14, weight: .medium)).foregroundStyle(Theme.ink).lineLimit(1)
                                    if !document.appName.isEmpty {
                                        Text(document.appName)
                                            .font(.system(size: Theme.minReadableFontSize))
                                            .foregroundStyle(Theme.mutedOnInset)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Theme.surface, in: Capsule())
                                    }
                                    if document.status != .completed {
                                        Image(systemName: "arrow.clockwise.circle")
                                            .font(.system(size: Theme.minReadableFontSize))
                                            .foregroundStyle(Theme.error)
                                            .accessibilityLabel("복구 필요")
                                    }
                                }
                                Text(document.result.isEmpty ? document.transcript : document.result).font(.system(size: 13)).foregroundStyle(Theme.muted).lineLimit(1)
                            }
                            Spacer()
                            Image(systemName: "arrow.up.right")
                                .font(.system(size: Theme.minReadableFontSize))
                                .foregroundStyle(Theme.muted)
                                .accessibilityHidden(true)
                        }.padding(.vertical, 6).contentShape(Rectangle())
                    }.buttonStyle(.plain)
                }
            }
        }.padding(.top, 8)
    }

    private var recordingControls: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 16) {
                Button(action: model.toggleRecording) {
                    Label(model.phase == .recording ? "녹음 마치기" : "녹음 시작", systemImage: model.phase == .recording ? "stop.fill" : "mic.fill")
                        .font(.system(size: 17, weight: .semibold)).padding(.horizontal, 12).padding(.vertical, 8)
                }
                .buttonStyle(.borderedProminent)
                .accessibilityLabel(model.phase == .recording ? "녹음 마치기" : "녹음 시작")
                .tint(model.phase == .recording ? Theme.error : Theme.navy)
                .disabled(model.isFixture || model.phase == .transcribing || model.phase == .batchRecovering || model.phase == .polishing || model.phase == .authorizing || model.phase == .committing)
                Text(ShortcutRecorder.shortcutTitle(keyCode: model.shortcutKey, modifiers: model.shortcutModifiers, fnHoldEnabled: model.fnHoldOptIn))
                    .font(.system(size: 14, design: .monospaced))
                    .foregroundStyle(Theme.muted)
                if model.busy || model.hasPendingAudio {
                    Button(model.busy ? "취소" : "녹음 버리기", role: .cancel, action: model.cancel)
                }
                if !model.busy && model.hasPendingAudio { Button("다시 시도", action: model.retry) }
            }
            Picker("문장 처리", selection: model.modeBinding) {
                ForEach(DictationMode.allCases) { mode in Text(mode.title).tag(mode) }
            }
            .pickerStyle(.segmented)
            .accessibilityLabel("문장 처리 방식")
            .disabled(model.busy || model.hasPendingAudio)
        }
    }

    private var transcript: some View {
        TranscriptPane(title: "전사 원문", placeholder: "녹음을 마치면 인식된 문장이 여기에 표시됩니다.",
                       text: Binding(get: { model.rawTranscript }, set: model.editRawTranscript), busy: model.busy) { model.copy(model.rawTranscript) }
    }

    private var result: some View {
        TranscriptPane(title: "사용할 문장", placeholder: "다듬은 문장을 확인하고 필요한 부분을 직접 수정하세요.",
                       text: $model.result, busy: model.busy) { model.copy(model.result) }
    }
}

private struct TranscriptPane: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    let title: String
    let placeholder: String
    @Binding var text: String
    let busy: Bool
    let copy: () -> Void
    var body: some View {
        let increasedContrast = a11yOverride?.increasedContrast ?? (contrast == .increased)
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text(title).font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("복사", action: copy).disabled(text.isEmpty || busy).accessibilityLabel(title + " 복사")
            }
            ZStack(alignment: .topLeading) {
                PlainTextEditor(text: $text, editable: !busy, label: title).padding(8)
                if text.isEmpty {
                    Text(placeholder).font(.system(size: 17)).foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                        .padding(16).allowsHitTesting(false)
                }
            }
            .frame(minHeight: 168)
            .background(Theme.surface, in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: increasedContrast ? Theme.borderWidth(increasedContrast: true) : 0)
            )
        }.frame(maxWidth: .infinity)
    }
}

struct ProductivityMetricStrip: View {
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride
    @ScaledMetric(relativeTo: .title) private var metricFontSize: CGFloat = 26
    @State private var showBaselineInfo = false
    let stats: ProductivityStats
    let documentCount: Int

    var body: some View {
        let presentation = HomeMetricStripPresentation(stats: stats, documentCount: documentCount)
        let increasedContrast = a11yOverride?.increasedContrast ?? (contrast == .increased)
        let ruleColor = Theme.borderColor(increasedContrast: increasedContrast)
        let ruleHeight = Theme.borderWidth(increasedContrast: increasedContrast)

        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(alignment: .top, spacing: 36) {
                    ForEach(presentation.tiles, id: \.title) { tileView($0) }
                    Spacer(minLength: 0)
                }
                HStack(alignment: .top, spacing: 24) {
                    ForEach(presentation.tiles, id: \.title) { tileView($0) }
                    Spacer(minLength: 0)
                }
                VStack(alignment: .leading, spacing: 10) {
                    ForEach(presentation.tiles, id: \.title) { tileView($0) }
                }
            }

            HStack(spacing: 6) {
                Text(presentation.inlineSummaryText)
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.muted)
                    .monospacedDigit()
                    .contentTransition(.numericText())
                Button {
                    showBaselineInfo.toggle()
                } label: {
                    Image(systemName: "info.circle")
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.muted)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("절약 시간 계산 기준 안내")
                .popover(isPresented: $showBaselineInfo, arrowEdge: .bottom) {
                    Text(presentation.baselineExplanation)
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.ink)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(12)
                        .frame(width: 280, alignment: .leading)
                }
            }
        }
        .padding(.vertical, 12)
        .overlay(alignment: .top) { Rectangle().fill(ruleColor).frame(height: ruleHeight) }
        .overlay(alignment: .bottom) { Rectangle().fill(ruleColor).frame(height: ruleHeight) }
    }

    private func tileView(_ tile: HomeMetricStripPresentation.MetricTile) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(tile.title)
                .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                .foregroundStyle(Theme.muted)
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(tile.value)
                    .font(.system(size: metricFontSize, weight: .semibold, design: .rounded))
                    .monospacedDigit()
                    .contentTransition(.numericText())
                    .foregroundStyle(Theme.ink)
                    .lineLimit(1)
                if let subtitle = tile.subtitle {
                    Text("· \(subtitle)")
                        .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                        .monospacedDigit()
                        .contentTransition(.numericText())
                        .foregroundStyle(Theme.muted)
                        .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(tile.accessibilityLabel)
    }
}
