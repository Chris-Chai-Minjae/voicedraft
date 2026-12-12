// Portions adapted from humanitas-labs/parrot (Sources/ParrotApp/App/Permissions.swift @ 473bdee11c017cac084af24d63381207d7a3437b)
// Copyright (c) 2026 Humanitas Labs
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: non-intrusive read-only TCC inspection refreshed via NSApplication.didBecomeActiveNotification (zero polling loops).

import AppKit
@preconcurrency import AVFoundation
@preconcurrency import ApplicationServices
import Combine
import Foundation
import IOKit.hid

public enum TCCState: String, Codable, Equatable, Sendable {
    case granted
    case denied
    case notDetermined = "not_determined"
    case unavailable
}

public enum InputMonitoringState: String, Codable, Equatable, Sendable {
    case granted
    case denied
    case notNeededCarbonOnly = "not_needed_carbon_only"
}

public enum PermissionKind: String, Equatable, Sendable {
    case microphone
    case accessibility
    case inputMonitoring
    case screenRecording
}

public struct PermissionSnapshot: Equatable, Sendable {
    public let microphone: TCCState
    public let accessibility: TCCState
    public let inputMonitoring: InputMonitoringState
    public let postEventAccess: Bool

    public init(
        microphone: TCCState,
        accessibility: TCCState,
        inputMonitoring: InputMonitoringState,
        postEventAccess: Bool
    ) {
        self.microphone = microphone
        self.accessibility = accessibility
        self.inputMonitoring = inputMonitoring
        self.postEventAccess = postEventAccess
    }
}

public enum PreDictationPermissionCheck: Equatable, Sendable {
    case ready
    case blocked(kind: PermissionKind, message: String, settingsURL: URL?)
}

@MainActor
public final class PermissionsMonitor: ObservableObject {
    @Published public private(set) var snapshot: PermissionSnapshot

    private let probe: @Sendable () -> PermissionSnapshot
    private var activeObserver: (any NSObjectProtocol)?

    public init(
        observeAppActivation: Bool = true,
        probe: @escaping @Sendable () -> PermissionSnapshot = { PermissionsMonitor.liveProbe() }
    ) {
        self.probe = probe
        self.snapshot = probe()
        if observeAppActivation {
            activeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.refresh()
                }
            }
        }
    }

    deinit {
        NotificationCenter.default.removeObserver(self)
    }

    public func refresh() {
        snapshot = probe()
    }

    public func checkPreDictation(
        requiresAccessibility: Bool = false,
        fnHoldOptIn: Bool = false,
        inputMonitoringProvenByEvents: Bool = false
    ) -> PreDictationPermissionCheck {
        refresh()
        return Self.evaluatePreDictation(
            snapshot: snapshot,
            requiresAccessibility: requiresAccessibility,
            fnHoldOptIn: fnHoldOptIn,
            inputMonitoringProvenByEvents: inputMonitoringProvenByEvents
        )
    }

    public static func evaluatePreDictation(
        snapshot: PermissionSnapshot,
        requiresAccessibility: Bool = false,
        fnHoldOptIn: Bool = false,
        inputMonitoringProvenByEvents: Bool = false
    ) -> PreDictationPermissionCheck {
        switch snapshot.microphone {
        case .denied, .unavailable:
            return .blocked(
                kind: .microphone,
                message: "마이크 권한이 필요합니다",
                settingsURL: settingsURL(for: .microphone)
            )
        case .granted, .notDetermined:
            break
        }

        if fnHoldOptIn && !inputMonitoringProvenByEvents && snapshot.inputMonitoring == .denied {
            return .blocked(
                kind: .inputMonitoring,
                message: "Fn 단축키에 입력 모니터링 권한이 필요합니다",
                settingsURL: settingsURL(for: .inputMonitoring)
            )
        }

        if requiresAccessibility && snapshot.accessibility != .granted {
            return .blocked(
                kind: .accessibility,
                message: "자동 입력을 위해 손쉬운 사용 권한이 필요합니다",
                settingsURL: settingsURL(for: .accessibility)
            )
        }

        return .ready
    }

    public static func settingsURL(for kind: PermissionKind) -> URL? {
        switch kind {
        case .microphone:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone")
        case .accessibility:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
        case .inputMonitoring:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ListenEvent")
        case .screenRecording:
            return URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
        }
    }

    public static let globeSettingsURL = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension")

    nonisolated public static func liveProbe() -> PermissionSnapshot {
        let mic: TCCState
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized: mic = .granted
        case .denied: mic = .denied
        case .restricted: mic = .unavailable
        case .notDetermined: mic = .notDetermined
        @unknown default: mic = .unavailable
        }

        let ax: TCCState = AXIsProcessTrusted() ? .granted : .denied
        let postAccess = CGPreflightPostEventAccess()
        let hidAccess = IOHIDCheckAccess(kIOHIDRequestTypeListenEvent)
        let inputState: InputMonitoringState = (hidAccess == kIOHIDAccessTypeGranted) ? .granted : .denied

        return PermissionSnapshot(
            microphone: mic,
            accessibility: ax,
            inputMonitoring: inputState,
            postEventAccess: postAccess
        )
    }
}
