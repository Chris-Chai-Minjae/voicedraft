// Portions adapted from opennookorg/betterwispr (AppRow NSWorkspace app discovery & icon lookup @ 1fe15a50a296dee2cc6d35a8c1dc070680859723, Apache-2.0)
// Copyright 2026 Kartik Labhshetwar
// Licensed under Apache-2.0 — see THIRD_PARTY_NOTICES.md
// Apache-2.0 Section 4(b) modification summary:
//   Expanded single-row NSWorkspace lookup into AppDiscoveryCatalog, ProtectedAppRegistry lockout enforcement,
//   searchable macOS running/installed AppPickerPopover, ProtectedAppBadge, and LocalOnlyShieldBadge.

import AppKit
import SwiftUI
import VoiceDraftCore

public struct InstalledAppCandidate: Identifiable, Equatable, Hashable, Sendable {
    public let id: String
    public let bundleID: String
    public let displayName: String
    public let appURL: URL?
    public let isRunning: Bool
    public let protectedReason: ProtectedAppBlockReason?

    public var isProtected: Bool { protectedReason != nil }

    public init(
        bundleID: String,
        displayName: String,
        appURL: URL? = nil,
        isRunning: Bool = false,
        protectedReason: ProtectedAppBlockReason? = nil
    ) {
        let normalized = ProtectedAppRegistry.normalizedBundleID(bundleID)
        self.id = normalized
        self.bundleID = bundleID
        self.displayName = displayName
        self.appURL = appURL
        self.isRunning = isRunning
        self.protectedReason = protectedReason
    }
}

public enum AppDiscoveryCatalog {
    public static func defaultApplicationDirectories() -> [URL] {
        let homeApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications", isDirectory: true)
        return [
            URL(fileURLWithPath: "/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications", isDirectory: true),
            URL(fileURLWithPath: "/System/Applications/Utilities", isDirectory: true),
            homeApps
        ]
    }

    @MainActor
    public static func discoverApps(
        includeSystemRunningApps: Bool = true,
        installedDirectories: [URL]? = nil
    ) -> [InstalledAppCandidate] {
        var byID: [String: InstalledAppCandidate] = [:]

        if includeSystemRunningApps {
            for app in NSWorkspace.shared.runningApplications {
                guard app.activationPolicy == .regular,
                      let bundleID = app.bundleIdentifier,
                      !bundleID.isEmpty else {
                    continue
                }
                let normalized = ProtectedAppRegistry.normalizedBundleID(bundleID)
                let name = (app.localizedName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? bundleID
                let url = app.bundleURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
                let reason = ProtectedAppRegistry.blockReason(bundleIdentifier: bundleID, secureEventInputEnabled: false, ancestorChain: [])
                byID[normalized] = InstalledAppCandidate(
                    bundleID: bundleID,
                    displayName: name,
                    appURL: url,
                    isRunning: true,
                    protectedReason: reason
                )
            }
        }

        let dirs = installedDirectories ?? defaultApplicationDirectories()
        let fm = FileManager.default
        for directory in dirs where fm.fileExists(atPath: directory.path) {
            let entries = (try? fm.contentsOfDirectory(
                at: directory,
                includingPropertiesForKeys: [.isDirectoryKey],
                options: [.skipsHiddenFiles]
            )) ?? []
            for entry in entries where entry.pathExtension.lowercased() == "app" {
                guard let bundle = Bundle(url: entry),
                      let bundleID = bundle.bundleIdentifier,
                      !bundleID.isEmpty else {
                    continue
                }
                let normalized = ProtectedAppRegistry.normalizedBundleID(bundleID)
                let name = (bundle.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                    ?? (bundle.object(forInfoDictionaryKey: "CFBundleName") as? String)
                    ?? entry.deletingPathExtension().lastPathComponent
                let reason = ProtectedAppRegistry.blockReason(bundleIdentifier: bundleID, secureEventInputEnabled: false, ancestorChain: [])
                if let existing = byID[normalized] {
                    if existing.appURL == nil {
                        byID[normalized] = InstalledAppCandidate(
                            bundleID: existing.bundleID,
                            displayName: existing.displayName,
                            appURL: entry,
                            isRunning: existing.isRunning,
                            protectedReason: existing.protectedReason ?? reason
                        )
                    }
                } else {
                    byID[normalized] = InstalledAppCandidate(
                        bundleID: bundleID,
                        displayName: name,
                        appURL: entry,
                        isRunning: false,
                        protectedReason: reason
                    )
                }
            }
        }

        return byID.values.sorted { lhs, rhs in
            if lhs.isRunning != rhs.isRunning {
                return lhs.isRunning && !rhs.isRunning
            }
            return lhs.displayName.localizedStandardCompare(rhs.displayName) == .orderedAscending
        }
    }

    public static func filter(
        _ candidates: [InstalledAppCandidate],
        query: String,
        excludeBundleIDs: Set<String> = []
    ) -> [InstalledAppCandidate] {
        let excluded = Set(excludeBundleIDs.map(ProtectedAppRegistry.normalizedBundleID))
        let trimmed = query.trimmingCharacters(in: .whitespacesAndNewlines)
        return candidates.filter { candidate in
            guard !excluded.contains(candidate.id) else { return false }
            guard !trimmed.isEmpty else { return true }
            return candidate.displayName.localizedStandardContains(trimmed)
                || candidate.bundleID.localizedStandardContains(trimmed)
        }
    }

    public static func canOptInForAXContext(bundleID: String) -> Bool {
        let normalized = ProtectedAppRegistry.normalizedBundleID(bundleID)
        guard !normalized.isEmpty else { return false }
        return ProtectedAppRegistry.blockReason(bundleIdentifier: normalized, secureEventInputEnabled: false, ancestorChain: []) == nil
    }

    @MainActor
    public static func icon(for candidate: InstalledAppCandidate) -> NSImage {
        if let url = candidate.appURL ?? NSWorkspace.shared.urlForApplication(withBundleIdentifier: candidate.bundleID) {
            return NSWorkspace.shared.icon(forFile: url.path)
        }
        return NSImage(systemSymbolName: "app.dashed", accessibilityDescription: candidate.displayName) ?? NSImage()
    }
}

struct ProtectedAppBadge: View {
    let reason: ProtectedAppBlockReason?

    private var label: String {
        switch reason {
        case .terminalApp, .terminalAncestorNode:
            return "항상 차단 · 터미널"
        case .passwordManagerApp, .passwordAncestorNode:
            return "항상 차단 · 암호 관리자"
        case .secureInputEnabled, .secureTextField:
            return "항상 차단 · 보안 입력"
        case nil:
            return "보호 앱 차단"
        }
    }

    var body: some View {
        Label(label, systemImage: "hand.raised.fill")
            .font(.system(size: Theme.minReadableFontSize, weight: .medium))
            .foregroundStyle(Theme.error)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Theme.errorSurface, in: Capsule())
            .accessibilityLabel(label)
    }
}

struct LocalOnlyShieldBadge: View {
    @Binding var isLocalOnly: Bool
    var disabled: Bool = false
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDisplayOverride) private var a11yOverride

    var body: some View {
        let increasedContrast = a11yOverride?.increasedContrast ?? (contrast == .increased)
        Toggle(isOn: $isLocalOnly) {
            HStack(spacing: 6) {
                Image(systemName: isLocalOnly ? "lock.shield.fill" : "network")
                    .foregroundStyle(isLocalOnly ? Theme.navy : Theme.mutedText(increasedContrast: increasedContrast))
                VStack(alignment: .leading, spacing: 2) {
                    Text(isLocalOnly ? "로컬 전용 (외부 전송 차단)" : "클라우드 고성능 (ZDR 적용)")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(Theme.ink)
                    Text(isLocalOnly ? "Qwen3-ASR 또는 Apple 온디바이스로 인식합니다. 로컬 전용에서는 이 Mac의 Ollama만 사용할 수 있습니다." : "클라우드 STT를 사용합니다. ZDR 적용 범위는 제공자와 계약에 따라 다릅니다.")
                        .font(.system(size: Theme.minReadableFontSize))
                        .foregroundStyle(Theme.mutedText(increasedContrast: increasedContrast))
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .toggleStyle(.switch)
        .disabled(disabled)
        .padding(12)
        .background(Theme.surface, in: RoundedRectangle(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .stroke(Theme.borderColor(increasedContrast: increasedContrast), lineWidth: Theme.borderWidth(increasedContrast: increasedContrast))
        )
        .accessibilityLabel(isLocalOnly ? "로컬 전용 모드 활성화됨, 외부 전송 차단" : "클라우드 고성능 모드 활성화됨")
    }
}

struct AppPickerPopover: View {
    @Environment(\.dismiss) private var dismiss
    let title: String
    let blockProtectedApps: Bool
    let excludedBundleIDs: Set<String>
    let customCandidates: [InstalledAppCandidate]?
    let onSelect: (InstalledAppCandidate) -> Void

    @State private var query = ""
    @State private var discovered: [InstalledAppCandidate] = []

    init(
        title: String = "앱 선택",
        blockProtectedApps: Bool = false,
        excludedBundleIDs: Set<String> = [],
        candidates: [InstalledAppCandidate]? = nil,
        onSelect: @escaping (InstalledAppCandidate) -> Void
    ) {
        self.title = title
        self.blockProtectedApps = blockProtectedApps
        self.excludedBundleIDs = excludedBundleIDs
        self.customCandidates = candidates
        self.onSelect = onSelect
    }

    private var visibleCandidates: [InstalledAppCandidate] {
        let base = customCandidates ?? discovered
        return AppDiscoveryCatalog.filter(base, query: query, excludeBundleIDs: excludedBundleIDs)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(Theme.ink)
                Spacer()
                Button("닫기") { dismiss() }
                    .buttonStyle(.plain)
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.muted)
            }

            if blockProtectedApps {
                Text("터미널·비밀번호 관리자·보안 입력 필드는 프라이버시 보호를 위해 허용 목록에 추가할 수 없습니다.")
                    .font(.system(size: Theme.minReadableFontSize))
                    .foregroundStyle(Theme.muted)
                    .fixedSize(horizontal: false, vertical: true)
            }

            TextField("앱 이름 또는 Bundle ID 검색", text: $query)
                .textFieldStyle(.roundedBorder)
                .accessibilityLabel("앱 검색")

            if visibleCandidates.isEmpty {
                VStack(spacing: 8) {
                    Image(systemName: "app.dashed")
                        .font(.system(size: 22))
                        .foregroundStyle(Theme.muted)
                    Text("선택 가능한 앱이 없습니다")
                        .font(.system(size: 13))
                        .foregroundStyle(Theme.muted)
                }
                .frame(maxWidth: .infinity, minHeight: 160)
            } else {
                List(visibleCandidates) { candidate in
                    let rowBlocked = blockProtectedApps && candidate.isProtected
                    Button {
                        guard !rowBlocked else { return }
                        onSelect(candidate)
                        dismiss()
                    } label: {
                        HStack(spacing: 10) {
                            Image(nsImage: AppDiscoveryCatalog.icon(for: candidate))
                                .resizable()
                                .frame(width: 24, height: 24)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(candidate.displayName)
                                        .font(.system(size: 13, weight: .medium))
                                        .foregroundStyle(rowBlocked ? Theme.muted : Theme.ink)
                                    if candidate.isRunning {
                                        Text("실행 중")
                                            .font(.system(size: Theme.minReadableFontSize, weight: .medium))
                                            .foregroundStyle(Theme.mutedOnInset)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 1)
                                            .background(Theme.surface, in: Capsule())
                                    }
                                }
                                Text(candidate.bundleID)
                                    .font(.system(size: Theme.minReadableFontSize, design: .monospaced))
                                    .foregroundStyle(Theme.muted)
                                    .lineLimit(1)
                            }
                            Spacer()
                            if let reason = candidate.protectedReason, blockProtectedApps {
                                ProtectedAppBadge(reason: reason)
                            }
                        }
                        .contentShape(Rectangle())
                        .padding(.vertical, 3)
                    }
                    .buttonStyle(.plain)
                    .disabled(rowBlocked)
                    .accessibilityLabel(rowBlocked ? "\(candidate.displayName), 보호 대상 앱으로 선택 불가" : "\(candidate.displayName) 선택")
                }
                .listStyle(.plain)
                .frame(minHeight: 220, maxHeight: 300)
            }
        }
        .padding(14)
        .frame(width: 400)
        .background(Color.white)
        .onAppear {
            if customCandidates == nil && discovered.isEmpty {
                discovered = AppDiscoveryCatalog.discoverApps()
            }
        }
    }
}
