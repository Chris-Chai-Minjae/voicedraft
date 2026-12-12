// Portions adapted from opennookorg/betterwispr (CapsuleController.swift, CapsuleView.swift @ 1fe15a50a296dee2cc6d35a8c1dc070680859723, Apache-2.0)
// Portions adapted from Starmel/OpenSuperWhisper (FocusUtils.swift @ c8e6fe79d6851078940f459ab7dbc8ee39e2a97d, MIT)
// Copyright 2026 Kartik Labhshetwar; Copyright (c) 2024 OpenSuperWhisper
// Licensed under Apache-2.0 / MIT — see THIRD_PARTY_NOTICES.md
// Apache-2.0 Section 4(b) modification summary for BetterWispr CapsuleController/CapsuleView:
//   Replaced fixed 440x240 overlay & global .mouseMoved monitor with a pre-warmed tight-frame .statusBar NSPanel
//   (setFrame + capsule hitTest pass-through), hidden by default on idle, darkAqua Navy #101E38 WCAG AA tokens,
//   20-bar 97.5pt waveform, honest Korean non-interim status copy, and non-blocking TCC_REQUIRED / BATCH_RECOVERING controls.

import AppKit
import Foundation
import SwiftUI
import VoiceDraftCore

public enum DictationHUDState: Equatable, Sendable {
    case hidden
    case idleOptInPill
    case opening(confidentialLocalOnly: Bool)
    case recording(
        operationID: UUID,
        elapsedSeconds: Double,
        partialText: String,
        interimSupported: Bool,
        wantsPartialSubtitle: Bool,
        confidentialLocalOnly: Bool,
        sendingAXContext: Bool
    )
    case thinking
    case batchRecovering(operationID: UUID)
    case tccRequired(kind: PermissionKind, message: String, settingsURL: URL?)
    case cancelled(operationID: UUID, canRecoverAudio: Bool)
    case notice(message: String)
    case error(message: String, operationID: UUID?, canRetry: Bool)
}

@MainActor
public final class DictationHUDViewModel: ObservableObject {
    @Published public var state: DictationHUDState = .hidden
    @Published public var waveform = WaveformMeterModel()
    @Published public var isHovered = false
}

public final class HUDRecordingPanel: NSPanel {
    public override var canBecomeKey: Bool { false }
    public override var canBecomeMain: Bool { false }

    public init() {
        super.init(
            contentRect: NSRect(x: 0, y: 0, width: 280, height: 44),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        level = .statusBar
        appearance = NSAppearance(named: .darkAqua)
        backgroundColor = .clear
        isOpaque = false
        hasShadow = true
        hidesOnDeactivate = false
        isReleasedWhenClosed = false
        collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .stationary, .ignoresCycle]
        animationBehavior = .none
        ignoresMouseEvents = true
        alphaValue = 0
    }
}

final class CapsulePassThroughHostingView<Content: View>: NSHostingView<Content> {
    var allowsInteraction = false
    var interactiveCapsuleRect: CGRect = .zero

    override func hitTest(_ point: NSPoint) -> NSView? {
        guard allowsInteraction, interactiveCapsuleRect.contains(point) else {
            return nil
        }
        return super.hitTest(point)
    }
}

@MainActor
public final class DictationHUDPanelController {
    public static let honestZeroInterimKoreanNotice = "말씀이 끝나면 바로 표시됩니다"

    public let viewModel = DictationHUDViewModel()
    public private(set) var panel: HUDRecordingPanel?
    public var suppressWindowPresentation = false
    private var hostingView: CapsulePassThroughHostingView<AnyView>?
    private var dismissTask: Task<Void, Never>?
    private var remainingDismissSeconds: Double?
    private var lastAnnouncedPhaseKey: String?

    public var onCancelSession: (UUID) -> Void = { _ in }
    public var onRecoverAudio: (UUID) -> Void = { _ in }
    public var onOpenSystemSettings: (URL?) -> Void = { url in
        if let url { NSWorkspace.shared.open(url) }
    }
    public var onOpenLibrary: () -> Void = {}
    public var onStartFromPill: () -> Void = {}

    public init() {}

    public func prewarm() {
        guard !suppressWindowPresentation, panel == nil else { return }
        let newPanel = HUDRecordingPanel()
        let root = AnyView(
            DictationHUDView(
                viewModel: viewModel,
                onCancel: { [weak self] opID in self?.onCancelSession(opID) },
                onRecover: { [weak self] opID in self?.onRecoverAudio(opID) },
                onOpenSettings: { [weak self] url in self?.onOpenSystemSettings(url) },
                onOpenLibrary: { [weak self] in self?.onOpenLibrary() },
                onStartFromPill: { [weak self] in self?.onStartFromPill() },
                onHoverChanged: { [weak self] hovered in self?.setHovered(hovered) }
            )
            .preferredColorScheme(.dark)
        )
        let host = CapsulePassThroughHostingView(rootView: root)
        host.allowsInteraction = false
        newPanel.contentView = host
        newPanel.orderOut(nil)
        self.panel = newPanel
        self.hostingView = host
    }

    public func update(
        _ newState: DictationHUDState,
        targetWindowFrame: CGRect? = nil,
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) {
        viewModel.state = newState
        if case .recording = newState {
            // Preserve live waveform heights during recording updates.
        } else {
            var wf = viewModel.waveform
            wf.snapToIdle()
            viewModel.waveform = wf
        }

        if newState == .hidden {
            dismissTask?.cancel()
            dismissTask = nil
            remainingDismissSeconds = nil
            if !suppressWindowPresentation, let panel, let host = hostingView {
                panel.ignoresMouseEvents = true
                host.allowsInteraction = false
                host.interactiveCapsuleRect = .zero
                panel.alphaValue = 0
                panel.orderOut(nil)
            }
            return
        }

        if !suppressWindowPresentation {
            if panel == nil {
                prewarm()
            }
            if let panel, let host = hostingView {
                let visibleFrame = Self.targetVisibleFrame(
                    forQuartzWindowFrame: targetWindowFrame,
                    screens: NSScreen.screens
                )
                let frame = Self.panelFrame(for: newState, visibleFrame: visibleFrame)
                let allowsInteraction = Self.allowsMouseInteraction(for: newState)
                panel.ignoresMouseEvents = !allowsInteraction
                host.allowsInteraction = allowsInteraction
                host.interactiveCapsuleRect = CGRect(origin: .zero, size: frame.size)
                panel.setFrame(frame, display: true)
                panel.alphaValue = 1
                panel.orderFrontRegardless()
            }
            postVoiceOverAnnouncementIfNeeded(for: newState)
        }

        scheduleAutoDismissIfNeeded(for: newState)
        _ = reduceMotion
    }

    public func updateRMS(
        _ rawLevel: Float,
        elapsedSeconds: Double,
        atHostNs hostNs: UInt64 = HostClock.nowNanoseconds(),
        reduceMotion: Bool = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
    ) {
        guard case .recording(
            let operationID,
            _,
            let partialText,
            let interimSupported,
            let wantsPartialSubtitle,
            let confidentialLocalOnly,
            let sendingAXContext
        ) = viewModel.state else {
            return
        }

        viewModel.state = .recording(
            operationID: operationID,
            elapsedSeconds: elapsedSeconds,
            partialText: partialText,
            interimSupported: interimSupported,
            wantsPartialSubtitle: wantsPartialSubtitle,
            confidentialLocalOnly: confidentialLocalOnly,
            sendingAXContext: sendingAXContext
        )

        var wf = viewModel.waveform
        wf.ingest(rawLevel: rawLevel, atHostNs: hostNs, isActive: true, reduceMotion: reduceMotion)
        viewModel.waveform = wf
    }

    public func setHovered(_ hovering: Bool) {
        viewModel.isHovered = hovering
        if hovering {
            dismissTask?.cancel()
            dismissTask = nil
        } else if let remaining = remainingDismissSeconds {
            startDismissCountdown(seconds: remaining)
        }
    }

    public func close() {
        dismissTask?.cancel()
        dismissTask = nil
        remainingDismissSeconds = nil
        viewModel.state = .hidden
        var wf = viewModel.waveform
        wf.snapToIdle()
        viewModel.waveform = wf
        hostingView?.allowsInteraction = false
        hostingView?.interactiveCapsuleRect = .zero
        panel?.orderOut(nil)
        panel?.contentView = nil
        panel?.close()
        panel = nil
        hostingView = nil
    }

    // MARK: - Pure Spec Helpers

    public static func partialNoticeText(
        partialText: String,
        interimSupported: Bool,
        wantsPartialSubtitle: Bool
    ) -> String? {
        guard wantsPartialSubtitle else { return nil }
        if !interimSupported {
            return honestZeroInterimKoreanNotice
        }
        let trimmed = partialText.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    public static func preferredSize(for state: DictationHUDState) -> CGSize {
        switch state {
        case .hidden:
            return .zero
        case .idleOptInPill:
            return CGSize(width: 56, height: 24)
        case .opening:
            return CGSize(width: 280, height: 44)
        case .recording(_, _, let partialText, let interimSupported, let wantsPartialSubtitle, _, let sendingAXContext):
            let notice = partialNoticeText(
                partialText: partialText,
                interimSupported: interimSupported,
                wantsPartialSubtitle: wantsPartialSubtitle
            )
            if notice != nil || sendingAXContext {
                return CGSize(width: 380, height: 68)
            }
            return CGSize(width: 280, height: 44)
        case .thinking:
            return CGSize(width: 220, height: 40)
        case .batchRecovering:
            return CGSize(width: 320, height: 44)
        case .tccRequired:
            return CGSize(width: 380, height: 48)
        case .cancelled:
            return CGSize(width: 280, height: 44)
        case .notice:
            return CGSize(width: 280, height: 40)
        case .error:
            return CGSize(width: 380, height: 48)
        }
    }

    public static func allowsMouseInteraction(for state: DictationHUDState) -> Bool {
        switch state {
        case .idleOptInPill, .batchRecovering, .tccRequired, .cancelled:
            return true
        case .error(_, _, let canRetry):
            return canRetry
        case .hidden, .opening, .recording, .thinking, .notice:
            return false
        }
    }

    /// V-12 BetterWispr screenIndex: converts Quartz top-left AX coordinates into Cocoa bottom-left screen frames.
    public static func screenIndex(
        showing quartzWindowFrame: CGRect,
        in screenFrames: [CGRect],
        primaryScreenMaxY: CGFloat
    ) -> Int? {
        guard !screenFrames.isEmpty else { return nil }
        let cocoaFrame = CGRect(
            x: quartzWindowFrame.minX,
            y: primaryScreenMaxY - quartzWindowFrame.maxY,
            width: quartzWindowFrame.width,
            height: quartzWindowFrame.height
        )
        var bestIndex: Int?
        var bestArea: CGFloat = 0
        for (idx, screenFrame) in screenFrames.enumerated() {
            let overlap = screenFrame.intersection(cocoaFrame)
            if !overlap.isNull {
                let area = overlap.width * overlap.height
                if area > bestArea {
                    bestArea = area
                    bestIndex = idx
                }
            }
        }
        return bestIndex
    }

    public static func panelFrame(for state: DictationHUDState, visibleFrame: CGRect) -> CGRect {
        let size = preferredSize(for: state)
        let originX = (visibleFrame.midX - size.width / 2.0).rounded()
        let originY = (visibleFrame.minY + 36.0).rounded()
        return CGRect(x: originX, y: originY, width: size.width, height: size.height)
    }

    static func targetVisibleFrame(forQuartzWindowFrame quartzFrame: CGRect?, screens: [NSScreen]) -> CGRect {
        guard !screens.isEmpty else {
            return CGRect(x: 0, y: 0, width: 1440, height: 900)
        }
        let primaryMaxY = screens.first?.frame.maxY ?? 900
        if let quartzFrame,
           let idx = screenIndex(showing: quartzFrame, in: screens.map(\.frame), primaryScreenMaxY: primaryMaxY),
           screens.indices.contains(idx) {
            return screens[idx].visibleFrame
        }
        return (NSScreen.main ?? screens[0]).visibleFrame
    }

    // MARK: - Private Timers & Accessibility

    private func scheduleAutoDismissIfNeeded(for state: DictationHUDState) {
        dismissTask?.cancel()
        dismissTask = nil
        remainingDismissSeconds = nil

        let seconds: Double?
        switch state {
        case .tccRequired:
            seconds = 9.0
        case .cancelled:
            seconds = 5.0
        case .notice:
            seconds = 3.0
        case .error(_, _, let canRetry):
            seconds = canRetry ? 10.0 : 3.0
        default:
            seconds = nil
        }

        guard let seconds else { return }
        remainingDismissSeconds = seconds
        if !viewModel.isHovered {
            startDismissCountdown(seconds: seconds)
        }
    }

    private func startDismissCountdown(seconds: Double) {
        dismissTask?.cancel()
        dismissTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(seconds))
            guard let self, !Task.isCancelled, !self.viewModel.isHovered else { return }
            self.remainingDismissSeconds = nil
            self.update(.hidden)
        }
    }

    private func postVoiceOverAnnouncementIfNeeded(for state: DictationHUDState) {
        let announcement: (key: String, text: String)?
        switch state {
        case .recording(let opID, _, _, _, _, _, _):
            announcement = ("rec-\(opID)", "녹음 시작")
        case .thinking:
            announcement = ("thinking", "문장 처리 중")
        case .batchRecovering(let opID):
            announcement = ("batch-\(opID)", "네트워크 복구 중")
        case .tccRequired(_, let message, _):
            announcement = ("tcc-\(message)", message)
        case .cancelled(let opID, let canRecover):
            announcement = ("cancel-\(opID)", canRecover ? "취소됨 — 녹음 복구 가능" : "취소됨")
        case .error(let msg, let opID, let canRetry):
            announcement = ("err-\(opID?.uuidString ?? "0")", canRetry ? "오류 — 다시 시도 가능: \(msg)" : "오류: \(msg)")
        default:
            announcement = nil
        }

        guard let announcement, announcement.key != lastAnnouncedPhaseKey else { return }
        lastAnnouncedPhaseKey = announcement.key
        guard let panel else { return }
        NSAccessibility.post(
            element: panel,
            notification: .announcementRequested,
            userInfo: [
                .announcement: announcement.text,
                .priority: NSAccessibilityPriorityLevel.high.rawValue
            ]
        )
    }

    @MainActor
    public static func makePreviewView(
        state: DictationHUDState,
        waveformLevel: Float = 0.72
    ) -> AnyView {
        let vm = DictationHUDViewModel()
        vm.state = state
        if case .recording = state {
            vm.waveform.ingest(rawLevel: waveformLevel, atHostNs: 100_000_000, isActive: true)
        }
        return AnyView(
            DictationHUDView(
                viewModel: vm,
                onCancel: { _ in },
                onRecover: { _ in },
                onOpenSettings: { _ in },
                onOpenLibrary: {},
                onStartFromPill: {},
                onHoverChanged: { _ in }
            )
            .padding(12)
            .background(Theme.selected)
        )
    }
}

private struct DictationHUDView: View {
    @ObservedObject var viewModel: DictationHUDViewModel
    let onCancel: (UUID) -> Void
    let onRecover: (UUID) -> Void
    let onOpenSettings: (URL?) -> Void
    let onOpenLibrary: () -> Void
    let onStartFromPill: () -> Void
    let onHoverChanged: (Bool) -> Void

    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride

    var body: some View {
        let increasedContrast = a11yOverride?.increasedContrast ?? (contrast == .increased)
        let effectiveReduceTransparency = a11yOverride?.reduceTransparency ?? reduceTransparency
        let effectiveReduceMotion = a11yOverride?.reduceMotion ?? reduceMotion
        let border = Theme.hudBorder(increasedContrast: increasedContrast)
        let fill = Theme.hudSurface(reduceTransparency: effectiveReduceTransparency)

        Group {
            switch viewModel.state {
            case .hidden:
                EmptyView()
            case .idleOptInPill:
                Button(action: onStartFromPill) {
                    Capsule()
                        .fill(Theme.textOnNavy.opacity(0.9))
                        .frame(width: 44, height: 10)
                        .frame(width: 56, height: 24)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("받아쓰기 시작 대기 패드")
            case .opening(let localOnly):
                HStack(spacing: 10) {
                    Circle().fill(Theme.hudErrorAccent).frame(width: 8, height: 8)
                        .accessibilityHidden(true)
                    if localOnly { localChip }
                    Text("녹음을 준비하고 있어요")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.textOnNavy)
                }
                .padding(.horizontal, 14)
                .frame(minWidth: 280, minHeight: 44)
                .background(fill, in: Capsule())
                .overlay(Capsule().stroke(border, lineWidth: increasedContrast ? 1.5 : 1))
            case .recording(
                _,
                let elapsedSeconds,
                let partialText,
                let interimSupported,
                let wantsPartialSubtitle,
                let localOnly,
                let sendingAXContext
            ):
                let notice = DictationHUDPanelController.partialNoticeText(
                    partialText: partialText,
                    interimSupported: interimSupported,
                    wantsPartialSubtitle: wantsPartialSubtitle
                )
                VStack(spacing: 4) {
                    HStack(spacing: 10) {
                        Circle()
                            .fill(Theme.hudErrorAccent)
                            .frame(width: 8, height: 8)
                            .accessibilityHidden(true)
                        if localOnly { localChip }
                        WaveformView(heights: viewModel.waveform.barHeights, isActive: true)
                        Text(formatElapsed(elapsedSeconds))
                            .font(.system(size: 12, weight: .medium, design: .monospaced))
                            .monospacedDigit()
                            .foregroundStyle(Theme.textOnNavy)
                        Text("ESC 취소")
                            .font(.system(size: 12))
                            .foregroundStyle(Theme.textOnNavy.opacity(0.75))
                    }
                    if notice != nil || sendingAXContext {
                        HStack(spacing: 8) {
                            if sendingAXContext {
                                Label("문맥 전송 중", systemImage: "doc.text")
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.textOnNavy.opacity(0.85))
                            }
                            if let notice {
                                Text(notice)
                                    .font(.system(size: 12))
                                    .foregroundStyle(Theme.textOnNavy.opacity(0.9))
                                    .lineLimit(1)
                            }
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .frame(minWidth: 280, minHeight: 44)
                .background(fill, in: RoundedRectangle(cornerRadius: notice == nil ? 22 : 16))
                .overlay(
                    RoundedRectangle(cornerRadius: notice == nil ? 22 : 16)
                        .stroke(border, lineWidth: increasedContrast ? 1.5 : 1)
                )
            case .thinking:
                HStack(spacing: 10) {
                    HUDActivitySpinner(reduceMotion: effectiveReduceMotion)
                    Text("문장을 정리하고 있어요")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.textOnNavy)
                }
                .padding(.horizontal, 14)
                .frame(minWidth: 220, minHeight: 40)
                .background(fill, in: Capsule())
                .overlay(Capsule().stroke(border, lineWidth: increasedContrast ? 1.5 : 1))
            case .batchRecovering(let opID):
                HStack(spacing: 10) {
                    HUDActivitySpinner(reduceMotion: effectiveReduceMotion)
                    Text("네트워크 복구 중")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.textOnNavy)
                    Spacer(minLength: 4)
                    Button("취소") { onCancel(opID) }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        .tint(Theme.textOnNavy)
                }
                .padding(.horizontal, 14)
                .frame(minWidth: 320, minHeight: 44)
                .background(fill, in: Capsule())
                .overlay(Capsule().stroke(border, lineWidth: increasedContrast ? 1.5 : 1))
            case .tccRequired(_, let message, let url):
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.hudErrorAccent)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.hudErrorText)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Button("시스템 설정 열기") { onOpenSettings(url) }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .tint(Theme.accentBlueWCAG)
                }
                .padding(.horizontal, 14)
                .frame(width: 380, height: 48)
                .background(fill, in: Capsule())
                .overlay(Capsule().stroke(Theme.hudErrorAccent.opacity(0.75), lineWidth: increasedContrast ? 1.5 : 1))
            case .cancelled(let opID, let canRecover):
                HStack(spacing: 10) {
                    Text("취소됨")
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(Theme.textOnNavy)
                    if canRecover {
                        Button("녹음 복구") { onRecover(opID) }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                            .tint(Theme.accentBlueWCAG)
                    }
                }
                .padding(.horizontal, 14)
                .frame(minWidth: 280, minHeight: 44)
                .background(fill, in: Capsule())
                .overlay(Capsule().stroke(border, lineWidth: increasedContrast ? 1.5 : 1))
            case .notice(let message):
                HStack(spacing: 8) {
                    Image(systemName: "info.circle")
                        .foregroundStyle(Theme.textOnNavy)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.textOnNavy)
                        .lineLimit(1)
                }
                .padding(.horizontal, 14)
                .frame(minWidth: 280, minHeight: 40)
                .background(fill, in: Capsule())
                .overlay(Capsule().stroke(border, lineWidth: increasedContrast ? 1.5 : 1))
            case .error(let message, let opID, let canRetry):
                HStack(spacing: 10) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(Theme.hudErrorAccent)
                        .accessibilityHidden(true)
                    Text(message)
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(Theme.hudErrorText)
                        .lineLimit(1)
                    if canRetry {
                        Spacer(minLength: 4)
                        if let opID {
                            Button("다시 시도") { onRecover(opID) }
                                .buttonStyle(.borderedProminent)
                                .controlSize(.small)
                                .tint(Theme.accentBlueWCAG)
                        }
                        Button("보관함") { onOpenLibrary() }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .tint(Theme.textOnNavy)
                    }
                }
                .padding(.horizontal, 14)
                .frame(width: 380, height: 48)
                .background(fill, in: Capsule())
                .overlay(Capsule().stroke(Theme.hudErrorAccent.opacity(0.75), lineWidth: increasedContrast ? 1.5 : 1))
            }
        }
        .onHover { hovering in
            onHoverChanged(hovering)
        }
        .animation(effectiveReduceMotion ? nil : .easeOut(duration: 0.14), value: viewModel.state)
    }

    private var localChip: some View {
        Label("로컬", systemImage: "lock.fill")
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(Theme.textOnNavy)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(Theme.selected, in: Capsule())
            .accessibilityLabel("로컬 전용 모드 활성화됨")
    }

    private func formatElapsed(_ seconds: Double) -> String {
        let clamped = max(0, Int(seconds.rounded(.down)))
        return String(format: "%d:%02d", clamped / 60, clamped % 60)
    }
}

private struct HUDActivitySpinner: View {
    let reduceMotion: Bool
    @State private var spinning = false

    var body: some View {
        Circle()
            .trim(from: 0.12, to: 0.88)
            .stroke(
                Theme.textOnNavy.opacity(0.9),
                style: StrokeStyle(lineWidth: 1.8, lineCap: .round)
            )
            .frame(width: 12, height: 12)
            .rotationEffect(.degrees(spinning ? 360 : 0))
            .onAppear {
                guard !reduceMotion else { return }
                withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                    spinning = true
                }
            }
            .onDisappear {
                spinning = false
            }
            .accessibilityLabel("진행 중")
    }
}
