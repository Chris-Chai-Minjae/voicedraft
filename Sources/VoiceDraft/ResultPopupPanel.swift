// Portions adapted from opennookorg/betterwispr (Sources/BetterWispr/App/CapsuleController.swift RecordingPanel @ 1fe15a50a296dee2cc6d35a8c1dc070680859723)
// Copyright 2026 Kartik Labhshetwar
// Licensed under Apache-2.0 — see THIRD_PARTY_NOTICES.md
// Apache-2.0 Section 4(b) modification summary for BetterWispr:
//   Extracted non-activating NSPanel lifecycle only; rejected unpastedCard silent clipboard overwrites and ToastWindow.
//   Added editable PlainTextEditor(allowsUndo=true), zero-overlap minY+116pt sizing (440..560 x 220..360),
//   transient popup-local Ctrl+Opt shortcuts (CR-08/CR-09), and collapsible raw-vs-AI diff comparison.

import AppKit
import Foundation
import SwiftUI
import VoiceDraftCore

public struct ResultPopupState: Equatable, Sendable {
    public var operationID: UUID
    public var activeText: String
    public var rawTranscript: String
    public var polishedTranscript: String?
    public var fallbackReason: FallbackReason
    public var polarDiffDetected: Bool
    public var targetAppName: String
    public var canRecoverAudio: Bool
    public var isKeyFocused: Bool

    public init(
        operationID: UUID,
        activeText: String,
        rawTranscript: String,
        polishedTranscript: String? = nil,
        fallbackReason: FallbackReason = .none,
        polarDiffDetected: Bool = false,
        targetAppName: String = "이전 앱",
        canRecoverAudio: Bool = false,
        isKeyFocused: Bool = false
    ) {
        self.operationID = operationID
        self.activeText = activeText
        self.rawTranscript = rawTranscript
        self.polishedTranscript = polishedTranscript
        self.fallbackReason = fallbackReason
        self.polarDiffDetected = polarDiffDetected
        self.targetAppName = targetAppName
        self.canRecoverAudio = canRecoverAudio
        self.isKeyFocused = isKeyFocused
    }
}

@MainActor
public final class ResultPopupViewModel: ObservableObject {
    @Published public var state: ResultPopupState?
    @Published public var diffExpanded = false
}

public final class ResultEscapePanel: NSPanel {
    public override var canBecomeKey: Bool { true }
    public override var canBecomeMain: Bool { false }

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 460, height: 240),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        becomesKeyOnlyIfNeeded = true
        level = .floating
        appearance = nil // Adapts to system Light/Dark mode (CR-08 / CR-10).
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary]
        animationBehavior = .none
    }
}

@MainActor
public final class ResultPopupPanelController: NSObject, NSWindowDelegate {
    public let viewModel = ResultPopupViewModel()
    public private(set) var panel: ResultEscapePanel?
    public var suppressWindowPresentation = false
    public private(set) var isVisible = false
    public private(set) var hasRegisteredTemporaryShortcuts = false

    public var onManualCopy: (String) -> Void = { _ in }
    public var onRetryRecovery: (UUID) -> Void = { _ in }
    public var onRegisterShortcuts: (
        _ copyAndClose: @escaping () -> Void,
        _ focusEdit: @escaping () -> Void,
        _ dismiss: @escaping () -> Void
    ) -> Bool = { _, _, _ in false }
    public var onUnregisterShortcuts: () -> Void = {}

    public override init() {
        super.init()
    }

    public func show(_ state: ResultPopupState, targetWindowFrame: CGRect? = nil) {
        viewModel.state = state
        viewModel.diffExpanded = false

        if !suppressWindowPresentation {
            ensurePanel()
            if let panel {
                let visibleFrame = DictationHUDPanelController.targetVisibleFrame(
                    forQuartzWindowFrame: targetWindowFrame,
                    screens: NSScreen.screens
                )
                let hasDiff = state.polishedTranscript != nil && state.polishedTranscript != state.activeText
                let frame = Self.panelFrame(
                    forTextLength: state.activeText.count,
                    hasDiffDrawer: hasDiff,
                    visibleFrame: visibleFrame
                )
                panel.setFrame(frame, display: true)
                // Non-activating auto-show must NEVER steal focus from the user's terminal/app.
                panel.orderFrontRegardless()
            }
        }
        isVisible = true

        hasRegisteredTemporaryShortcuts = onRegisterShortcuts(
            { [weak self] in self?.performManualCopy() },
            { [weak self] in self?.focusForEditing() },
            { [weak self] in self?.dismiss() }
        )
    }

    public func performManualCopy() {
        guard let text = viewModel.state?.activeText, !text.isEmpty else {
            dismiss()
            return
        }
        onManualCopy(text)
        dismiss()
    }

    public func focusForEditing() {
        if !suppressWindowPresentation {
            guard let panel else { return }
            panel.makeKeyAndOrderFront(nil)
        } else if panel == nil && viewModel.state == nil {
            return
        }
        if var current = viewModel.state {
            current.isKeyFocused = true
            viewModel.state = current
        }
    }

    public func dismiss() {
        onUnregisterShortcuts()
        hasRegisteredTemporaryShortcuts = false
        panel?.orderOut(nil)
        isVisible = false
        if var current = viewModel.state {
            current.isKeyFocused = false
            viewModel.state = current
        }
    }

    public func close() {
        dismiss()
        viewModel.state = nil
        viewModel.diffExpanded = false
        panel?.delegate = nil
        panel?.contentView = nil
        panel?.close()
        panel = nil
    }

    public func windowDidBecomeKey(_ notification: Notification) {
        if var current = viewModel.state {
            current.isKeyFocused = true
            viewModel.state = current
        }
    }

    public func windowDidResignKey(_ notification: Notification) {
        if var current = viewModel.state {
            current.isKeyFocused = false
            viewModel.state = current
        }
    }

    public func windowWillClose(_ notification: Notification) {
        dismiss()
    }

    // MARK: - Pure Spec Helpers

    public static func panelFrame(
        forTextLength length: Int,
        hasDiffDrawer: Bool,
        visibleFrame: CGRect
    ) -> CGRect {
        let extraWidth = min(120, max(0, (length - 80) / 3))
        let width = CGFloat(min(560, max(440, 440 + extraWidth)))
        let extraHeight = min(140, max(0, (length - 60) / 3) + (hasDiffDrawer ? 48 : 0))
        let height = CGFloat(min(360, max(220, 220 + extraHeight)))
        let originX = (visibleFrame.midX - width / 2.0).rounded()
        let originY = (visibleFrame.minY + 116.0).rounded()
        return CGRect(x: originX, y: originY, width: width, height: height)
    }

    public static func closeButtonTitle(isKeyFocused: Bool) -> String {
        isKeyFocused ? "닫기 (ESC)" : "닫기 (⌃⌥⎋)"
    }

    public static func reasonBannerText(for reason: FallbackReason) -> String? {
        switch reason {
        case .none:
            return nil
        case .protectedTokenMismatch:
            return "숫자·핵심 표현 변경 감지 — 원문 표시"
        case .polarityShiftDetected:
            return "부정·시제·당사자 표현 변경 감지 — 원문 표시"
        case .llmTimeout:
            return "문장 다듬기 시간 초과 — 원문 표시"
        case .llmError:
            return "문장 다듬기 오류 — 원문 표시"
        case .networkOffline:
            return "네트워크 연결 없음 — 직접 복사해 주세요"
        case .terminalProtected:
            return "터미널 보호 대상 — 자동 붙여넣기 생략"
        case .secureField:
            return "보안 입력 필드 보호 — 직접 복사해 주세요"
        case .focusChanged:
            return "입력 위치가 변경되어 안전 창에 표시했습니다"
        case .nonEditableTarget:
            return "직접 입력할 수 없는 창입니다 — 복사해서 붙여넣으세요"
        }
    }

    private func ensurePanel() {
        guard panel == nil else { return }
        let newPanel = ResultEscapePanel()
        newPanel.delegate = self
        let hosting = NSHostingView(
            rootView: ResultPopupView(
                viewModel: viewModel,
                onCopy: { [weak self] in self?.performManualCopy() },
                onEdit: { [weak self] in self?.focusForEditing() },
                onRetry: { [weak self] opID in self?.onRetryRecovery(opID) },
                onDismiss: { [weak self] in self?.dismiss() }
            )
        )
        newPanel.contentView = hosting
        self.panel = newPanel
    }

    @MainActor
    public static func makePreviewView(state: ResultPopupState, diffExpanded: Bool = false) -> AnyView {
        let vm = ResultPopupViewModel()
        vm.state = state
        vm.diffExpanded = diffExpanded
        return AnyView(
            ResultPopupView(
                viewModel: vm,
                onCopy: {},
                onEdit: {},
                onRetry: { _ in },
                onDismiss: {}
            )
        )
    }
}

private struct ResultPopupView: View {
    @ObservedObject var viewModel: ResultPopupViewModel
    let onCopy: () -> Void
    let onEdit: () -> Void
    let onRetry: (UUID) -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride

    private var isDark: Bool { colorScheme == .dark }
    private var increasedContrast: Bool { a11yOverride?.increasedContrast ?? (contrast == .increased) }
    private var effectiveReduceTransparency: Bool { a11yOverride?.reduceTransparency ?? reduceTransparency }
    private var primaryTint: Color { isDark ? Theme.accentBlueWCAG : Theme.navy }
    private var headerIconColor: Color { isDark ? Theme.textOnNavy : Theme.navy }
    private var errorAccent: Color { isDark ? Theme.hudErrorAccent : Theme.error }
    private var errorTextColor: Color { isDark ? Theme.hudErrorText : Theme.error }
    private var errorBannerBackground: Color {
        isDark ? Theme.hudErrorAccent.opacity(0.18) : Theme.errorSurface
    }
    private var surfaceFill: Color {
        if isDark {
            return Theme.hudSurface(reduceTransparency: effectiveReduceTransparency)
        }
        return effectiveReduceTransparency ? Color.white : Color.white.opacity(0.90)
    }
    private var cardBorder: Color {
        Theme.borderColor(increasedContrast: increasedContrast, dark: isDark)
    }

    var body: some View {
        if let state = viewModel.state {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 8) {
                    Image(systemName: "doc.on.clipboard")
                        .foregroundStyle(headerIconColor)
                        .accessibilityHidden(true)
                    Text(state.targetAppName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(isDark ? Theme.textOnNavy : Theme.ink)
                    Spacer()
                    if state.polarDiffDetected
                        || state.fallbackReason == .protectedTokenMismatch
                        || state.fallbackReason == .llmTimeout
                        || state.fallbackReason == .llmError {
                        Label("원문 우선", systemImage: "shield.lefthalf.filled")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(errorTextColor)
                            .accessibilityLabel("보호 검사로 원문 우선 표시")
                    }
                }

                if let banner = ResultPopupPanelController.reasonBannerText(for: state.fallbackReason) {
                    Label(banner, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(errorTextColor)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(errorBannerBackground, in: RoundedRectangle(cornerRadius: 8))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8)
                                .stroke(errorAccent.opacity(increasedContrast ? 0.85 : 0.35), lineWidth: Theme.borderWidth(increasedContrast: increasedContrast))
                        )
                        .accessibilityLabel("주의 안내: \(banner)")
                }

                PlainTextEditor(
                    text: Binding(
                        get: { viewModel.state?.activeText ?? "" },
                        set: { newValue in
                            if var current = viewModel.state {
                                current.activeText = newValue
                                viewModel.state = current
                            }
                        }
                    ),
                    editable: true,
                    label: "받아쓰기 결과",
                    fontSize: 15
                )
                .frame(minHeight: 88, maxHeight: 160)
                .background(Color(nsColor: .textBackgroundColor).opacity(effectiveReduceTransparency ? 1.0 : 0.85), in: RoundedRectangle(cornerRadius: 10))
                .overlay(RoundedRectangle(cornerRadius: 10).stroke(cardBorder, lineWidth: Theme.borderWidth(increasedContrast: increasedContrast)))

                if let polished = state.polishedTranscript,
                   !polished.isEmpty,
                   polished != state.activeText {
                    DisclosureGroup("AI 정리본 비교", isExpanded: $viewModel.diffExpanded) {
                        Text(polished)
                            .font(.system(size: 13))
                            .foregroundStyle(isDark ? Theme.textOnNavy.opacity(0.85) : Theme.muted)
                            .textSelection(.enabled)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .padding(.top, 4)
                    }
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(isDark ? Theme.textOnNavy : Theme.ink)
                }

                HStack(spacing: 8) {
                    Button(action: onCopy) {
                        Text("복사 (⌃⌥↩)")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(primaryTint)
                    .disabled(state.activeText.isEmpty)
                    .accessibilityHint("받아쓰기 결과를 클립보드에 복사하고 창을 닫습니다")

                    Button("편집 (⌃⌥E)", action: onEdit)
                        .accessibilityHint("텍스트 편집 영역에 포커스합니다")

                    if state.canRecoverAudio {
                        Button("녹음 복구") { onRetry(state.operationID) }
                            .accessibilityHint("저장된 복구 오디오로 전사를 다시 시도합니다")
                    }

                    Spacer()

                    Button(ResultPopupPanelController.closeButtonTitle(isKeyFocused: state.isKeyFocused), action: onDismiss)
                        .keyboardShortcut(.cancelAction)
                }
            }
            .padding(16)
            .frame(minWidth: 440, maxWidth: 560, minHeight: 220, maxHeight: 360)
            .background(surfaceFill, in: RoundedRectangle(cornerRadius: 12))
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(cardBorder, lineWidth: Theme.borderWidth(increasedContrast: increasedContrast))
            )
        }
    }
}
