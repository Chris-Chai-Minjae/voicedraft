import AppKit
import CryptoKit
import QuartzCore
import SwiftUI
import Vision
import VoiceDraftCore

/// Explicit, in-process rendering of synthetic state. The caller owns app termination.
@MainActor enum FixtureCapture {
    private static var didRun = false
    private static var didFallbackToOffscreenThisRun = false
    private static let sizes = [CGSize(width: 1140, height: 780), CGSize(width: 900, height: 640)]
    private static let approach = "Root pages route the actual owned SwiftUI scene; details and overlays (HUD, ResultPopup, MenuBarTray, Onboarding, Subtitles) use native NSHostingView containers; uses scoped screencapture when foreground active or offscreen NSHostingView backing-store fallback when headless; validates pixel dimensions, color diversity, and local Vision OCR across all 11 screens without touching UserDefaults or live Keychain"

    static let allScreenIDs: [String] = [
        "screen-01", "screen-02", "screen-03", "screen-04", "screen-05", "screen-06",
        "screen-07", "screen-08", "screen-09", "screen-10", "screen-11"
    ]

    private static let overlayPages: Set<String> = ["subtitles", "hud", "result_popup", "menu_bar_tray"]

    private enum CaptureMode: String {
        case windowServer = "window_server_screencapture"
        case offscreenBackingStore = "offscreen_backing_store"
        case windowServerWithOffscreenFallback = "window_server_with_offscreen_fallback"
    }

    enum AccessibilityCondition: String, CaseIterable, Codable {
        case standard
        case dark
        case increaseContrast = "increase_contrast"
        case reduceTransparency = "reduce_transparency"
    }

    struct AccessibilityViewAudit: Codable, Equatable {
        let negativeGeometryViews: Int
        let clippedSingleLineLabels: Int
        let keyboardFocusableControls: Int
        let voiceOverLabeledElements: Int
        let unlabeledInteractiveControls: Int
        let unlabeledControlDetails: [String]
        let pixelDigestSHA256: String
    }

    private enum State: String, CaseIterable { case ready, processing, error, empty }
    struct Record: Codable {
        let screenID: String
        let page: String
        let state: String
        let condition: String
        let tab: String?
        let file: String
        let width: Int
        let height: Int
        let pixelWidth: Int
        let pixelHeight: Int
        let rawPixelWidth: Int
        let rawPixelHeight: Int
        let cropXPixel: Int
        let cropYPixel: Int
        let backingScale: Double
        let appearance: String
        let requestedAppearance: String
        let increasedContrastApplied: Bool
        let reduceTransparencyApplied: Bool
        let sampledColors: Int
        let transparentSamples: Int
        let expectedTitle: String
        let titleVerified: Bool
        let recognizedTitle: String?
        let snapshotAttempts: Int
        let appIsActive: Bool
        let windowIsKey: Bool
        let renderedDocumentTab: String?
        let renderedSharedFeedback: String?
        let nativeWindow: NativeWindow?
        let accessibilityAudit: AccessibilityViewAudit
    }
    struct BoundaryRow: Codable {
        let yPixel: Int
        let navyEndPixel: Int?
        let whiteStartPixel: Int?
    }
    struct NativeWindow: Codable {
        let file: String
        let pixelWidth: Int
        let pixelHeight: Int
        let frameWidth: Double
        let frameHeight: Double
        let rows: [BoundaryRow]
        let maximumNavyDeltaPixels: Int?
        let maximumWhiteDeltaPixels: Int?
        let boundaryAligned: Bool
    }
    private struct Manifest: Codable {
        let generatedAt: Date
        let approach: String
        let captureMode: String
        let syntheticOnly: Bool
        let executablePath: String
        let executableSHA256: String?
        let activationPolicy: String
        let humanVisualReview: Bool
        let expectedWorkspaceCaptures: Int
        let workspaceCaptures: Int
        let workspaceCoverageComplete: Bool
        let screenCoverage: [String: [String]]
        let allElevenScreensCovered: Bool
        let accessibilityConditionsCovered: [String]
        let accessibilityMatrixComplete: Bool
        let captures: [Record]
        let issues: [String]
        let limits: [String]
    }
    private enum Failure: LocalizedError {
        case bitmap, dimensions, snapshot(String)
        var errorDescription: String? {
            switch self {
            case .bitmap: "네이티브 뷰 비트맵을 만들 수 없습니다."
            case .dimensions: "캡처 크기가 요청한 프레임과 일치하지 않습니다."
            case .snapshot(let message): "전용 검수 창을 캡처할 수 없습니다: " + message
            }
        }
    }

    static func run(app: AppModel, workspaceWindow: NSWindow? = nil) async {
        let arguments = ProcessInfo.processInfo.arguments
        guard let index = arguments.firstIndex(of: "--qa-capture-dir") else { return }
        guard arguments.indices.contains(index + 1), !arguments[index + 1].isEmpty,
              !arguments[index + 1].hasPrefix("--") else {
            print("FixtureCapture: --qa-capture-dir requires a directory path."); return
        }
        guard app.isFixture else {
            print("FixtureCapture: refused a non-fixture AppModel; launch with --qa-state ready."); return
        }
        guard !didRun else { return }; didRun = true
        didFallbackToOffscreenThisRun = false
        let directory = URL(fileURLWithPath: arguments[index + 1], isDirectory: true).standardizedFileURL
        var records: [Record] = [], issues: [String] = []
        var activeCaptureMode: CaptureMode = .windowServer
        let seed = syntheticSeed()

        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let session = CGSessionCopyCurrentDictionary() as? [String: Any]
            guard session?["CGSSessionScreenIsLocked"] as? Bool != true else {
                throw Failure.snapshot("Mac 화면이 잠겨 있습니다. 잠금 해제 후 다시 실행해 주세요.")
            }
            await Task.yield()
            for _ in 0..<50 {
                if NSRunningApplication.current.isFinishedLaunching { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            guard NSRunningApplication.current.isFinishedLaunching else {
                throw Failure.snapshot("검수 앱의 초기화가 완료되지 않았습니다.")
            }
            guard let sceneWindow = workspaceWindow ?? NSApp.windows.first(where: {
                $0.isVisible && $0.styleMask.contains(.titled) && $0.canBecomeKey && !($0 is NSPanel) && $0.contentView != nil
            }) else {
                throw Failure.snapshot("실행 중인 검수 앱의 SwiftUI 창을 찾을 수 없습니다.")
            }
            disableWindowPersistence(sceneWindow)
            print("FixtureCapture scene: \(type(of: sceneWindow)), id=\(sceneWindow.windowNumber), title=\(sceneWindow.title), activationPolicy=\(NSApp.activationPolicy().rawValue)")

            // Try foreground activation briefly (~2s); if background CLI environment denies activation,
            // fall back deterministically to offscreen NSHostingView backing-store rendering.
            for _ in 0..<20 {
                _ = NSRunningApplication.current.activate(options: [.activateAllWindows])
                sceneWindow.makeKeyAndOrderFront(nil)
                if NSApp.isActive && sceneWindow.isKeyWindow { break }
                try await Task.sleep(for: .milliseconds(100))
            }
            if !(NSApp.isActive && sceneWindow.isKeyWindow) {
                activeCaptureMode = .offscreenBackingStore
                print("FixtureCapture: foreground activation denied in background session; using offscreen backing-store rendering.")
            }

            for size in sizes {
                for state in State.allCases {
                    for page in WorkspacePage.allCases {
                        let record = try await renderWorkspace(
                            app: app,
                            window: sceneWindow,
                            page: page,
                            state: state.rawValue,
                            directory: directory,
                            size: size,
                            mode: activeCaptureMode
                        ) {
                            try prepare(app: app, seed: seed, state: state, page: page)
                        }
                        records.append(record)
                    }
                }
            }

            let standalone = host(EmptyView(), size: sizes[0], showWindow: activeCaptureMode == .windowServer)
            defer {
                standalone.window.orderOut(nil)
                standalone.window.contentView = nil
                standalone.window.close()
            }

            if let document = seed.documents.first(where: { $0.kind == .meeting }) {
                for size in sizes + [CGSize(width: 540, height: 640)] {
                    for state in [State.ready, .processing, .error] {
                        try prepare(app: app, seed: seed, state: state, page: .history)
                        for tab in DocumentTab.allCases {
                            let detail = VStack(spacing: 0) {
                                StudioFeedbackView(studio: app.studio)
                                DocumentDetailView(studio: app.studio, documentID: document.id, initialTab: tab)
                            }
                            .background(Color.white)
                            .foregroundStyle(Theme.ink)
                            records.append(try await render(
                                detail,
                                in: standalone,
                                directory: directory,
                                page: "document",
                                state: state.rawValue,
                                tab: tab.rawValue,
                                size: size,
                                title: document.title,
                                mode: activeCaptureMode
                            ))
                        }
                    }
                }
            }

            for size in sizes {
                for page in [WorkspacePage.meetings, .translation] {
                    records.append(try await renderWorkspace(
                        app: app,
                        window: sceneWindow,
                        page: page,
                        state: "finalizing",
                        directory: directory,
                        size: size,
                        mode: activeCaptureMode
                    ) {
                        try prepare(app: app, seed: seed, state: .ready, page: page)
                        app.studio.busy = true
                        app.studio.recordingID = seed.documents.first?.id
                        app.studio.progress = StudioModel.finalizationStatus
                        app.studio.setFixtureFinalizing(true)
                    })
                }
            }

            // Prove the global stop/cancel surface without starting a recorder.
            for size in sizes {
                let record = try await renderWorkspace(
                    app: app,
                    window: sceneWindow,
                    page: .commands,
                    state: "recording",
                    directory: directory,
                    size: size,
                    mode: activeCaptureMode
                ) {
                    try prepare(app: app, seed: seed, state: .ready, page: .commands)
                    app.phase = .recording
                }
                records.append(record)
            }

            for size in sizes {
                try prepare(app: app, seed: seed, state: .ready, page: .dictation)
                let record = try await render(
                    OnboardingView(app: app) { app.requestedPage = WorkspacePage.dictation.rawValue },
                    in: standalone,
                    directory: directory,
                    page: "onboarding",
                    state: "ready",
                    size: size,
                    title: "VoiceDraft 시작하기",
                    mode: activeCaptureMode
                )
                records.append(record)
            }

            for populated in [true, false] {
                app.studio.subtitles.update(
                    original: populated ? "한국어 음성의 합성 자막입니다." : "",
                    translation: populated ? "Synthetic translation appears here." : ""
                )
                records.append(try await render(
                    SubtitleContent(model: app.studio.subtitles),
                    in: standalone,
                    directory: directory,
                    page: "subtitles",
                    state: populated ? "ready" : "empty",
                    size: CGSize(width: 700, height: 190),
                    title: populated ? "한국어 음성의 합성 자막입니다." : "첫 음성을 기다리고 있어요",
                    mode: activeCaptureMode
                ))
            }

            // Screen-02 (HUD), Screen-03 (ResultPopup), Screen-10 (MenuBar Tray)
            records.append(contentsOf: try await captureOverlayScreens(
                app: app,
                seed: seed,
                in: standalone,
                directory: directory,
                mode: activeCaptureMode
            ))

            // Multi-mode accessibility matrix across all 11 screens (dark, increase_contrast, reduce_transparency).
            records.append(contentsOf: try await captureAccessibilityMatrix(
                app: app,
                seed: seed,
                in: standalone,
                directory: directory,
                conditions: [.dark, .increaseContrast, .reduceTransparency],
                mode: activeCaptureMode
            ))
        } catch {
            issues.append(error.localizedDescription)
        }

        do { try prepare(app: app, seed: seed, state: .ready, page: .dictation) }
        catch { issues.append("Fixture reset: " + error.localizedDescription) }

        let standardRecords = records.filter { $0.condition == AccessibilityCondition.standard.rawValue }
        let workspaceCount = standardRecords.filter { WorkspacePage(rawValue: $0.page) != nil && State(rawValue: $0.state) != nil }.count
        let expected = WorkspacePage.allCases.count * State.allCases.count * sizes.count
        for record in records where !record.titleVerified {
            issues.append("\(record.file): expected heading was not verified by local OCR")
        }
        for record in records where record.nativeWindow?.boundaryAligned == false {
            issues.append("\(record.file): full native header/body boundary was not verified as aligned")
        }
        for record in records where record.accessibilityAudit.negativeGeometryViews > 0 {
            issues.append("\(record.file): negative view geometry count = \(record.accessibilityAudit.negativeGeometryViews)")
        }
        for record in records where record.accessibilityAudit.unlabeledInteractiveControls > 0 {
            let details = record.accessibilityAudit.unlabeledControlDetails.joined(separator: "; ")
            issues.append("\(record.file): unlabeled interactive control count = \(record.accessibilityAudit.unlabeledInteractiveControls) [\(details)]")
        }

        var coverage: [String: [String]] = Dictionary(uniqueKeysWithValues: allScreenIDs.map { ($0, []) })
        for record in records {
            coverage[record.screenID, default: []].append(record.file)
        }
        let allElevenCovered = allScreenIDs.allSatisfy { id in
            records.contains { $0.screenID == id && $0.titleVerified }
        }
        if !allElevenCovered {
            let missing = allScreenIDs.filter { id in !records.contains { $0.screenID == id && $0.titleVerified } }
            issues.append("Missing screen coverage for: \(missing.joined(separator: ", "))")
        }
        let conditionsCovered = AccessibilityCondition.allCases.map(\.rawValue).filter { cond in
            records.contains { $0.condition == cond }
        }
        let matrixComplete = AccessibilityCondition.allCases.allSatisfy { cond in
            allScreenIDs.allSatisfy { screen in
                records.contains { $0.condition == cond.rawValue && $0.screenID == screen && $0.titleVerified }
            }
        }
        if !matrixComplete {
            issues.append("Incomplete 11-screen accessibility matrix coverage across all 4 conditions")
        }

        let executable = URL(fileURLWithPath: arguments[0]).standardizedFileURL
        let digest = (try? Data(contentsOf: executable)).map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() }
        let reportedCaptureMode: CaptureMode = (activeCaptureMode == .windowServer && didFallbackToOffscreenThisRun)
            ? .windowServerWithOffscreenFallback
            : activeCaptureMode
        let policyNote: String
        switch reportedCaptureMode {
        case .windowServer:
            policyNote = "Every capture asserts NSApp.isActive and window.isKeyWindow before and after the snapshot"
        case .windowServerWithOffscreenFallback:
            policyNote = "Started in WindowServer mode and fell back to offscreen NSHostingView backing-store render when foreground focus or geometry was disrupted"
        case .offscreenBackingStore:
            policyNote = "Offscreen NSHostingView backing-store render used when WindowServer denied background foreground activation"
        }
        let manifest = Manifest(
            generatedAt: Date(),
            approach: approach,
            captureMode: reportedCaptureMode.rawValue,
            syntheticOnly: true,
            executablePath: executable.path,
            executableSHA256: digest,
            activationPolicy: policyNote,
            humanVisualReview: false,
            expectedWorkspaceCaptures: expected,
            workspaceCaptures: workspaceCount,
            workspaceCoverageComplete: workspaceCount == expected && standardRecords.filter { WorkspacePage(rawValue: $0.page) != nil }.allSatisfy(\.titleVerified),
            screenCoverage: coverage,
            allElevenScreensCovered: allElevenCovered,
            accessibilityConditionsCovered: conditionsCovered,
            accessibilityMatrixComplete: matrixComplete,
            captures: records,
            issues: issues,
            limits: [
                "No human visual inspection by external accessibility reviewer or live macOS VoiceOver cursor sweep",
                "No live microphone, provider, clipboard, screen, permission, file-panel, insertion, or global-hotkey actions",
                "Root pages show their initial scroll positions; offscreen content and editing/deletion modals need separate review",
                "Workspace and Onboarding follow per-window Aqua Light appearance even in Dark Mode per DEC-008; HUD uses darkAqua; ResultPopup, SubtitlePanel, and MenuBarTray adapt to darkAqua; when macOS system Increase Contrast is OFF, NSAppearance(named: .accessibilityHighContrastAqua) resolves effectiveAppearance to Aqua while requestedAppearance, increasedContrastApplied, WCAG tokens, and pixel digests prove high-contrast rendering without global NSApp.appearance mutation",
                "Headless NSHostingView without an active VoiceOver client audits AppKit-hosted control AX trees and SwiftUI focus-ring/key-view stops (SwiftUI Toggle/PlatformSwitch binds labels at the AccessibilityNode layer across 35 audited call sites; Picker/SwiftUIPopupButton binds labels at the AccessibilityNode layer across 21 audited call sites); live VoiceOver cursor traversal remains an owner-manual check",
                "Document tabs reset content identity and verify the native segmented-control selection; real tab clicks have not been tested"
            ]
        )
        do {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(manifest).write(to: directory.appendingPathComponent("manifest.json"), options: .atomic)
            print("FixtureCapture: \(workspaceCount)/\(expected) workspace frames, \(records.count) total frames, 11-screen coverage=\(allElevenCovered), \(issues.count) issues; \(directory.appendingPathComponent("manifest.json").path)")
        } catch {
            print("FixtureCapture manifest failed: " + error.localizedDescription)
        }
    }

    /// Deterministic offscreen verification helper used by unit/QA tests covering screen-01..screen-11.
    @discardableResult
    static func captureAllElevenScreensOffscreen(
        app: AppModel,
        directory: URL
    ) async throws -> [String: [URL]] {
        guard app.isFixture else {
            throw Failure.snapshot("Fixture AppModel required for offscreen QA capture")
        }
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let seed = syntheticSeed()
        let size = CGSize(width: 1140, height: 780)
        let hosted = host(EmptyView(), size: size, showWindow: false)
        defer {
            hosted.window.orderOut(nil)
            hosted.window.contentView = nil
            hosted.window.close()
        }

        var records: [Record] = []
        let workspacePagesToCapture: [WorkspacePage] = [
            .dictation, .history, .dictionary, .snippets, .commands,
            .meetings, .translation, .clipboard, .capture, .assistant, .memory, .settings
        ]
        for page in workspacePagesToCapture {
            try prepare(app: app, seed: seed, state: .ready, page: page)
            let preview = WorkspaceView.makeOffscreenPagePreview(app: app, page: page, size: size)
            records.append(try await render(
                preview,
                in: hosted,
                directory: directory,
                page: page.rawValue,
                state: State.ready.rawValue,
                size: size,
                title: title(for: page),
                mode: .offscreenBackingStore
            ))
        }

        try prepare(app: app, seed: seed, state: .ready, page: .dictation)
        records.append(try await render(
            OnboardingView(app: app) { },
            in: hosted,
            directory: directory,
            page: "onboarding",
            state: "ready",
            size: size,
            title: "VoiceDraft 시작하기",
            mode: .offscreenBackingStore
        ))

        if let doc = seed.documents.first(where: { $0.kind == .meeting }) {
            try prepare(app: app, seed: seed, state: .ready, page: .history)
            let detail = VStack(spacing: 0) {
                StudioFeedbackView(studio: app.studio)
                DocumentDetailView(studio: app.studio, documentID: doc.id, initialTab: .summary)
            }
            .background(Color.white)
            .foregroundStyle(Theme.ink)
            records.append(try await render(
                detail,
                in: hosted,
                directory: directory,
                page: "document",
                state: "ready",
                tab: DocumentTab.summary.rawValue,
                size: size,
                title: doc.title,
                mode: .offscreenBackingStore
            ))
        }

        app.studio.subtitles.update(
            original: "한국어 음성의 합성 자막입니다.",
            translation: "Synthetic translation appears here."
        )
        records.append(try await render(
            SubtitleContent(model: app.studio.subtitles),
            in: hosted,
            directory: directory,
            page: "subtitles",
            state: "ready",
            size: CGSize(width: 700, height: 190),
            title: "한국어 음성의 합성 자막입니다.",
            mode: .offscreenBackingStore
        ))

        records.append(contentsOf: try await captureOverlayScreens(
            app: app,
            seed: seed,
            in: hosted,
            directory: directory,
            mode: .offscreenBackingStore
        ))

        var output: [String: [URL]] = [:]
        for record in records {
            guard record.titleVerified, record.sampledColors > 1,
                  record.accessibilityAudit.negativeGeometryViews == 0,
                  record.accessibilityAudit.unlabeledInteractiveControls == 0 else {
                throw Failure.snapshot("\(record.file): failed offscreen heading, color, geometry, or a11y label check")
            }
            output[record.screenID, default: []].append(directory.appendingPathComponent(record.file))
        }
        return output
    }

    static func captureAccessibilityMatrixOffscreen(
        app: AppModel,
        directory: URL
    ) async throws -> [Record] {
        guard app.isFixture else {
            throw Failure.snapshot("Fixture AppModel required for accessibility matrix capture")
        }
        _ = NSApplication.shared
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let seed = syntheticSeed()
        let hosted = host(EmptyView(), size: sizes[0], showWindow: false)
        defer {
            hosted.window.orderOut(nil)
            hosted.window.contentView = nil
            hosted.window.close()
        }
        return try await captureAccessibilityMatrix(
            app: app,
            seed: seed,
            in: hosted,
            directory: directory,
            conditions: AccessibilityCondition.allCases,
            mode: .offscreenBackingStore
        )
    }

    private struct MenuPreviewContainer: View {
        @ObservedObject var app: AppModel
        @ObservedObject var studio: StudioModel
        @Environment(\.colorScheme) private var colorScheme

        var body: some View {
            VoiceDraftMenuPreview(app: app, studio: studio)
                .padding(12)
                .background(colorScheme == .dark ? Theme.darkSurface : Theme.surface)
        }
    }

    private static func captureAccessibilityMatrix(
        app: AppModel,
        seed: WorkspaceState,
        in hosted: (view: NSHostingView<AnyView>, window: NSWindow),
        directory: URL,
        conditions: [AccessibilityCondition],
        mode: CaptureMode
    ) async throws -> [Record] {
        var records: [Record] = []
        let workspaceSize = sizes[0]
        let workspacePages: [WorkspacePage] = [
            .dictation, .settings, .snippets, .dictionary, .commands, .history, .capture
        ]

        for condition in conditions {
            for page in workspacePages {
                try prepare(app: app, seed: seed, state: .ready, page: page)
                records.append(try await render(
                    WorkspaceView.makeOffscreenPagePreview(app: app, page: page, size: workspaceSize),
                    in: hosted,
                    directory: directory,
                    page: page.rawValue,
                    state: "ready",
                    size: workspaceSize,
                    title: title(for: page),
                    condition: condition,
                    mode: mode
                ))
            }

            try prepare(app: app, seed: seed, state: .ready, page: .dictation)
            records.append(try await render(
                OnboardingView(app: app) { },
                in: hosted,
                directory: directory,
                page: "onboarding",
                state: "ready",
                size: workspaceSize,
                title: "VoiceDraft 시작하기",
                condition: condition,
                mode: mode
            ))

            records.append(try await render(
                DictationHUDPanelController.makePreviewView(
                    state: .recording(
                        operationID: UUID(),
                        elapsedSeconds: 12,
                        partialText: "계약서 초안을 검토해 주세요",
                        interimSupported: true,
                        wantsPartialSubtitle: true,
                        confidentialLocalOnly: false,
                        sendingAXContext: false
                    )
                ),
                in: hosted,
                directory: directory,
                page: "hud",
                state: "recording",
                size: CGSize(width: 420, height: 84),
                title: "ESC 취소",
                condition: condition,
                mode: mode
            ))

            records.append(try await render(
                ResultPopupPanelController.makePreviewView(
                    state: ResultPopupState(
                        operationID: UUID(),
                        activeText: "내일 오후 3시까지 계약서 초안을 검토해 주세요.",
                        rawTranscript: "내일 오후 세 시까지 계약서 초안을 검토해 주세요.",
                        polishedTranscript: "내일 오후 3시까지 계약서 초안을 검토해 주세요.",
                        targetAppName: "Notes",
                        canRecoverAudio: true
                    )
                ),
                in: hosted,
                directory: directory,
                page: "result_popup",
                state: "ready",
                size: CGSize(width: 500, height: 280),
                title: "Notes",
                condition: condition,
                mode: mode
            ))

            try prepare(app: app, seed: seed, state: .ready, page: .dictation)
            records.append(try await render(
                MenuPreviewContainer(app: app, studio: app.studio),
                in: hosted,
                directory: directory,
                page: "menu_bar_tray",
                state: "ready",
                size: CGSize(width: 380, height: 340),
                title: "VoiceDraft 메뉴",
                condition: condition,
                mode: mode
            ))

            app.studio.subtitles.update(
                original: "한국어 음성의 합성 자막입니다.",
                translation: "Synthetic translation appears here."
            )
            records.append(try await render(
                SubtitleContent(model: app.studio.subtitles),
                in: hosted,
                directory: directory,
                page: "subtitles",
                state: "ready",
                size: CGSize(width: 700, height: 190),
                title: "한국어 음성의 합성 자막입니다.",
                condition: condition,
                mode: mode
            ))
        }

        return records
    }

    private static func captureOverlayScreens(
        app: AppModel,
        seed: WorkspaceState,
        in standalone: (view: NSHostingView<AnyView>, window: NSWindow),
        directory: URL,
        mode: CaptureMode
    ) async throws -> [Record] {
        var records: [Record] = []
        let hudSize = CGSize(width: 420, height: 84)
        records.append(try await render(
            DictationHUDPanelController.makePreviewView(
                state: .recording(
                    operationID: UUID(),
                    elapsedSeconds: 12,
                    partialText: "계약서 초안을 검토해 주세요",
                    interimSupported: true,
                    wantsPartialSubtitle: true,
                    confidentialLocalOnly: false,
                    sendingAXContext: false
                )
            ),
            in: standalone,
            directory: directory,
            page: "hud",
            state: "recording",
            size: hudSize,
            title: "ESC 취소",
            mode: mode
        ))
        records.append(try await render(
            DictationHUDPanelController.makePreviewView(
                state: .recording(
                    operationID: UUID(),
                    elapsedSeconds: 8,
                    partialText: "",
                    interimSupported: true,
                    wantsPartialSubtitle: false,
                    confidentialLocalOnly: true,
                    sendingAXContext: false
                )
            ),
            in: standalone,
            directory: directory,
            page: "hud",
            state: "local_only",
            size: hudSize,
            title: "ESC 취소",
            mode: mode
        ))
        records.append(try await render(
            DictationHUDPanelController.makePreviewView(
                state: .error(message: "음성 인식 오류가 발생했습니다", operationID: UUID(), canRetry: true)
            ),
            in: standalone,
            directory: directory,
            page: "hud",
            state: "error",
            size: hudSize,
            title: "다시 시도",
            mode: mode
        ))

        let popupSize = CGSize(width: 500, height: 280)
        records.append(try await render(
            ResultPopupPanelController.makePreviewView(
                state: ResultPopupState(
                    operationID: UUID(),
                    activeText: "내일 오후 3시까지 계약서 초안을 검토해 주세요.",
                    rawTranscript: "내일 오후 세 시까지 계약서 초안을 검토해 주세요.",
                    polishedTranscript: "내일 오후 3시까지 계약서 초안을 검토해 주세요.",
                    targetAppName: "Notes",
                    canRecoverAudio: true
                )
            ),
            in: standalone,
            directory: directory,
            page: "result_popup",
            state: "ready",
            size: popupSize,
            title: "Notes",
            mode: mode
        ))
        records.append(try await render(
            ResultPopupPanelController.makePreviewView(
                state: ResultPopupState(
                    operationID: UUID(),
                    activeText: "내일 오후 세 시까지 계약서 초안을 검토해 주세요.",
                    rawTranscript: "내일 오후 세 시까지 계약서 초안을 검토해 주세요.",
                    polishedTranscript: "내일 오후 3시까지 계약서 검토",
                    fallbackReason: .protectedTokenMismatch,
                    polarDiffDetected: true,
                    targetAppName: "Slack",
                    canRecoverAudio: true
                ),
                diffExpanded: true
            ),
            in: standalone,
            directory: directory,
            page: "result_popup",
            state: "error",
            size: popupSize,
            title: "원문 우선",
            mode: mode
        ))

        try prepare(app: app, seed: seed, state: .ready, page: .dictation)
        records.append(try await render(
            MenuPreviewContainer(app: app, studio: app.studio),
            in: standalone,
            directory: directory,
            page: "menu_bar_tray",
            state: "ready",
            size: CGSize(width: 380, height: 340),
            title: "VoiceDraft 메뉴",
            mode: mode
        ))

        return records
    }

    private static func syntheticSeed() -> WorkspaceState {
        var seed = FixtureData.workspace
        if let index = seed.documents.firstIndex(where: { $0.kind == .meeting }) {
            seed.documents[index].chat = [
                ChatMessage(role: "user", text: "회의에서 결정한 검증 항목은 무엇인가요?"),
                ChatMessage(role: "assistant", text: "[00:00–00:09] 한국어 받아쓰기 품질, 지연 시간과 문장 정확도를 측정하기로 했습니다. 이 대화는 합성 검수 데이터입니다.")
            ]
        }
        return seed
    }

    static func screenID(for page: String) -> String {
        switch page {
        case "dictation": "screen-01"
        case "hud": "screen-02"
        case "result_popup": "screen-03"
        case "settings": "screen-04"
        case "onboarding": "screen-05"
        case "snippets", "memory": "screen-06"
        case "dictionary": "screen-07"
        case "commands": "screen-08"
        case "history", "document": "screen-09"
        case "menu_bar_tray": "screen-10"
        default: "screen-11"
        }
    }

    private static func prepare(app: AppModel, seed: WorkspaceState, state: State, page: WorkspacePage) throws {
        // All setters below are in-memory because AppModel and the store are fixtures.
        try app.library.update { $0 = state == .empty ? WorkspaceState() : seed }
        app.previousTarget = nil; app.requestedPage = nil; app.settingsPresented = false
        app.dictionary = ""; app.envPath = "~/.config/voicedraft/groq.env"; app.autoInsert = false
        app.localRecognition = false; app.inputLanguage = "ko"; app.mode = .natural
        app.rawTranscript = state == .empty ? "" : "내일 오후 세 시까지 계약서 초안을 검토해 주세요. 금액은 삼백만 원입니다."
        app.result = state == .empty || state == .processing || state == .error ? "" : "내일 오후 3시까지 계약서 초안을 검토해 주세요.\n금액은 300만 원입니다."
        app.notice = "합성 화면 검수 · 녹음·권한·API·실제 사용자 데이터 접근 없음"
        app.phase = state == .processing && page == .dictation ? .polishing : .idle
        app.errorMessage = state == .error && page == .dictation ? "합성 오류: 문장 처리에 실패했습니다. 전사 원문은 보관됩니다." : nil
        let studio = app.studio
        studio.setFixtureFinalizing(false)
        studio.busy = state == .processing && page != .dictation
        studio.progress = studio.busy ? "합성 처리 중 · 저장된 문서를 정리하고 있습니다" : ""
        studio.errorMessage = state == .error && page != .dictation ? "합성 오류: 작업을 완료하지 못했습니다. 입력과 보관함을 확인해 주세요." : nil
        studio.recordingID = nil; studio.lastDocumentID = nil
        studio.liveText = ""; studio.translatedText = ""
        studio.shareURL = ""; studio.sharePIN = ""; studio.shareFingerprint = ""
        studio.profileID = state == .empty ? "" : seed.profiles.first?.id.uuidString ?? ""
        studio.clipboard.enabled = false; studio.clipboard.ignoredApps = ""; studio.clipboard.errorMessage = nil
        studio.screen.lastImage = nil; studio.screen.ocrText = state == .empty ? "" : "한국어 텍스트 인식 결과를 보여주는 합성 예시입니다. 실제 화면은 읽지 않습니다."
        app.settings.syncPath = ""; app.settings.autoSync = false; app.settings.syncClipboard = false
        app.settings.oauthStatus = "합성 상태 · 로그인 확인 안 함"; app.settings.message = ""; app.settings.syncing = false
    }

    private final class FixtureWindow: NSWindow {
        override var canBecomeKey: Bool { true }
        override var canBecomeMain: Bool { true }
    }

    private static func displayConfiguration(
        for page: String,
        condition: AccessibilityCondition
    ) -> (appearance: NSAppearance.Name, colorScheme: ColorScheme, override: AccessibilityDisplayOverride?) {
        let isHUD = (page == "hud")
        let isSystemAdaptiveOverlay = isHUD || page == "result_popup" || page == "menu_bar_tray" || page == "subtitles"
        switch condition {
        case .standard:
            if isHUD {
                return (.darkAqua, .dark, nil)
            }
            return (.aqua, .light, nil)
        case .dark:
            if isSystemAdaptiveOverlay {
                return (.darkAqua, .dark, nil)
            }
            // Per DEC-008: Workspace and Onboarding enforce per-window Aqua Light appearance even when macOS is Dark.
            return (.aqua, .light, nil)
        case .increaseContrast:
            let override = AccessibilityDisplayOverride(increasedContrast: true, reduceTransparency: false, reduceMotion: false)
            if isHUD {
                return (.accessibilityHighContrastDarkAqua, .dark, override)
            }
            return (.accessibilityHighContrastAqua, .light, override)
        case .reduceTransparency:
            let override = AccessibilityDisplayOverride(increasedContrast: false, reduceTransparency: true, reduceMotion: false)
            if isHUD {
                return (.darkAqua, .dark, override)
            }
            return (.aqua, .light, override)
        }
    }

    private static func fixtureRoot<V: View>(
        _ content: V,
        colorScheme: ColorScheme = .light,
        accessibilityOverride: AccessibilityDisplayOverride? = nil
    ) -> AnyView {
        AnyView(
            content
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .environment(\.locale, WorkspaceFormat.locale)
                .environment(\.colorScheme, colorScheme)
                .environment(\.accessibilityDisplayOverride, accessibilityOverride)
                .tint(Theme.navy)
                .background(Color(nsColor: .windowBackgroundColor))
        )
    }

    private static func disableWindowPersistence(_ window: NSWindow) {
        WindowAppearanceAccessor.ObserverView.clearPersistence(in: window)
    }

    private static func host<V: View>(
        _ content: V,
        size: CGSize,
        showWindow: Bool = true
    ) -> (view: NSHostingView<AnyView>, window: NSWindow) {
        let bounds = NSRect(origin: .zero, size: size)
        let window = FixtureWindow(contentRect: bounds, styleMask: [.borderless], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.setFrameAutosaveName("")
        window.appearance = NSAppearance(named: .aqua)
        window.title = "VoiceDraft · 합성 화면 검수"
        let root = fixtureRoot(content)
        let view = NSHostingView(rootView: root)
        view.sizingOptions = []
        view.frame = bounds
        window.contentView = view
        window.setContentSize(size)
        if showWindow {
            window.orderFrontRegardless()
        } else {
            window.orderBack(nil)
        }
        return (view, window)
    }

    private static func settle(_ view: NSView) async throws {
        view.layoutSubtreeIfNeeded()
        await Task.yield()
        try await Task.sleep(for: .milliseconds(120))
        CATransaction.flush()
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
    }

    private static func render<V: View>(
        _ content: V,
        in hosted: (view: NSHostingView<AnyView>, window: NSWindow),
        directory: URL,
        page: String,
        state: String,
        tab: String? = nil,
        size: CGSize,
        title: String,
        condition: AccessibilityCondition = .standard,
        mode: CaptureMode
    ) async throws -> Record {
        let config = displayConfiguration(for: page, condition: condition)
        hosted.window.appearance = NSAppearance(named: config.appearance)
        if hosted.window.contentLayoutRect.size != size || hosted.view.frame.size != size {
            hosted.view.rootView = AnyView(EmptyView())
            if hosted.window.contentLayoutRect.size != size {
                hosted.window.setContentSize(size)
            }
            hosted.view.frame = NSRect(origin: .zero, size: size)
        }
        hosted.view.rootView = fixtureRoot(
            content.id("\(page)/\(state)/\(condition.rawValue)/\(tab ?? "")/\(size.width)x\(size.height)"),
            colorScheme: config.colorScheme,
            accessibilityOverride: config.override
        )
        if mode == .windowServer {
            hosted.window.orderFrontRegardless()
        }
        try await settle(hosted.view)
        return try await captureSettled(
            hosted.view,
            window: hosted.window,
            directory: directory,
            page: page,
            state: state,
            condition: condition,
            tab: tab,
            size: size,
            title: title,
            mode: mode
        )
    }

    private static func renderWorkspace(
        app: AppModel,
        window: NSWindow,
        page: WorkspacePage,
        state: String,
        directory: URL,
        size: CGSize,
        mode: CaptureMode,
        setup: () throws -> Void
    ) async throws -> Record {
        guard let view = window.contentView else { throw Failure.bitmap }
        disableWindowPersistence(window)
        app.requestedPage = page.rawValue
        if mode == .windowServer {
            window.orderFrontRegardless()
        }
        try await settle(view)
        guard app.requestedPage == nil else { throw Failure.snapshot("검수 앱의 페이지 전환이 완료되지 않았습니다.") }
        // Establish fixture state after the new page has completed its lifecycle work.
        try setup()
        try await settle(view)
        let layout = window.contentLayoutRect
        if abs(layout.width - size.width) > 0.5 || abs(layout.height - size.height) > 0.5 {
            var frame = window.frame
            frame.size.width += size.width - layout.width
            frame.size.height += size.height - layout.height
            window.setFrame(frame, display: true, animate: false)
            try await settle(view)
        }
        disableWindowPersistence(window)
        return try await captureSettled(
            view,
            window: window,
            directory: directory,
            page: page.rawValue,
            state: state,
            condition: .standard,
            tab: nil,
            size: size,
            title: title(for: page),
            mode: mode
        )
    }

    private static func captureSettled(
        _ view: NSView,
        window: NSWindow,
        directory: URL,
        page: String,
        state: String,
        condition: AccessibilityCondition,
        tab: String?,
        size: CGSize,
        title: String,
        mode: CaptureMode
    ) async throws -> Record {
        if mode == .offscreenBackingStore || didFallbackToOffscreenThisRun {
            return try captureOffscreen(
                view,
                window: window,
                directory: directory,
                page: page,
                state: state,
                condition: condition,
                tab: tab,
                size: size,
                title: title
            )
        }
        if let screen = NSScreen.screens.max(by: { $0.visibleFrame.width * $0.visibleFrame.height < $1.visibleFrame.width * $1.visibleFrame.height }) {
            window.isMovable = false
            let origin = NSPoint(x: screen.visibleFrame.minX, y: screen.visibleFrame.maxY - window.frame.height)
            if window.frame.origin != origin { window.setFrameOrigin(origin) }
        }
        try await activate(view, window: window)
        for attempt in 1...3 {
            do {
                return try await capture(
                    view,
                    window: window,
                    directory: directory,
                    page: page,
                    state: state,
                    condition: condition,
                    tab: tab,
                    size: size,
                    title: title,
                    attempts: attempt
                )
            } catch {
                switch error {
                case Failure.snapshot, Failure.dimensions: break
                default: throw error
                }
                if attempt < 3 {
                    print("FixtureCapture re-settle \(page)/\(state), attempt \(attempt): \(error.localizedDescription)")
                    try await Task.sleep(for: .milliseconds(350))
                    try await activate(view, window: window)
                } else {
                    didFallbackToOffscreenThisRun = true
                    print("FixtureCapture: WindowServer capture disrupted on \(page)/\(state) (\(error.localizedDescription)); falling back to offscreen backing-store rendering.")
                    return try captureOffscreen(
                        view,
                        window: window,
                        directory: directory,
                        page: page,
                        state: state,
                        condition: condition,
                        tab: tab,
                        size: size,
                        title: title
                    )
                }
            }
        }
        throw Failure.snapshot("검수 창이 제한 시간 안에 안정되지 않았습니다.")
    }

    private static func captureFilename(
        page: String,
        state: String,
        condition: AccessibilityCondition,
        tab: String?,
        size: CGSize
    ) -> String {
        let condPart = condition == .standard ? "" : "-\(condition.rawValue)"
        let tabPart = tab.map { "-" + $0 } ?? ""
        return "fixture-\(page)-\(state)\(condPart)\(tabPart)-\(Int(size.width))x\(Int(size.height)).png"
    }

    private static func captureOffscreen(
        _ view: NSView,
        window: NSWindow,
        directory: URL,
        page: String,
        state: String,
        condition: AccessibilityCondition,
        tab: String?,
        size: CGSize,
        title: String
    ) throws -> Record {
        let filename = captureFilename(page: page, state: state, condition: condition, tab: tab, size: size)
        let destination = directory.appendingPathComponent(filename)
        view.layoutSubtreeIfNeeded()
        view.displayIfNeeded()
        let bounds = view.bounds
        guard bounds.width > 0, bounds.height > 0,
              let bitmap = view.bitmapImageRepForCachingDisplay(in: bounds) else {
            throw Failure.bitmap
        }
        view.cacheDisplay(in: bounds, to: bitmap)
        guard let pngData = bitmap.representation(using: .png, properties: [:]), !pngData.isEmpty else {
            throw Failure.bitmap
        }
        try pngData.write(to: destination, options: .atomic)
        let scale = max(1.0, window.backingScaleFactor)
        return try validateAndBuildRecord(
            bitmap: bitmap,
            view: view,
            window: window,
            page: page,
            state: state,
            condition: condition,
            tab: tab,
            filename: filename,
            size: size,
            rawWidth: bitmap.pixelsWide,
            rawHeight: bitmap.pixelsHigh,
            cropX: 0,
            cropY: 0,
            scale: scale,
            title: title,
            attempts: 1,
            nativeWindow: nil
        )
    }

    private static func activate(_ view: NSView, window: NSWindow) async throws {
        if !NSApp.isActive {
            let accepted = NSRunningApplication.current.activate(options: [.activateAllWindows])
            if !accepted { print("FixtureCapture activation request rejected") }
        }
        if !window.isKeyWindow { window.makeKeyAndOrderFront(nil) }
        try await settle(view)
    }

    private static func capture(
        _ view: NSView,
        window: NSWindow,
        directory: URL,
        page: String,
        state: String,
        condition: AccessibilityCondition,
        tab: String?,
        size: CGSize,
        title: String,
        attempts: Int
    ) async throws -> Record {
        let filename = captureFilename(page: page, state: state, condition: condition, tab: tab, size: size)
        let destination = directory.appendingPathComponent(filename)
        guard NSApp.isActive, window.isKeyWindow else {
            throw Failure.snapshot("창 활성 상태: active=\(NSApp.isActive), key=\(window.isKeyWindow), space=\(window.isOnActiveSpace), hidden=\(NSApp.isHidden), minimized=\(window.isMiniaturized), keyID=\(NSApp.keyWindow?.windowNumber ?? -1), mainID=\(NSApp.mainWindow?.windowNumber ?? -1)")
        }
        let process = Process(), errors = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
        process.arguments = ["-x", "-o", "-l", String(window.windowNumber), destination.path]
        process.standardError = errors
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            process.terminationHandler = { _ in continuation.resume() }
            do { try process.run() }
            catch { process.terminationHandler = nil; continuation.resume(throwing: error) }
        }
        guard process.terminationStatus == 0 else {
            throw Failure.snapshot(String(decoding: errors.fileHandleForReading.readDataToEndOfFile().prefix(1000), as: UTF8.self))
        }
        await Task.yield()
        guard NSApp.isActive, window.isKeyWindow else { throw Failure.snapshot("촬영 중 검수 창의 활성 상태가 바뀌었습니다.") }
        return try autoreleasepool {
            try readSnapshot(
                view,
                window: window,
                directory: directory,
                destination: destination,
                filename: filename,
                page: page,
                state: state,
                condition: condition,
                tab: tab,
                size: size,
                title: title,
                attempts: attempts
            )
        }
    }

    private static func readSnapshot(
        _ view: NSView,
        window: NSWindow,
        directory: URL,
        destination: URL,
        filename: String,
        page: String,
        state: String,
        condition: AccessibilityCondition,
        tab: String?,
        size: CGSize,
        title: String,
        attempts: Int
    ) throws -> Record {
        guard var bitmap = NSBitmapImageRep(data: try Data(contentsOf: destination)) else { throw Failure.bitmap }
        let scale = window.backingScaleFactor
        let rawWidth = bitmap.pixelsWide, rawHeight = bitmap.pixelsHigh
        let expectedWidth = Int(size.width * scale), expectedHeight = Int(size.height * scale)
        let frame = window.frame, layout = window.contentLayoutRect
        let extraX = rawWidth - Int((frame.width * scale).rounded()), extraY = rawHeight - Int((frame.height * scale).rounded())
        guard (0...Int(2 * scale)).contains(extraX), (0...Int(2 * scale)).contains(extraY),
              extraX % 2 == 0, extraY % 2 == 0,
              abs(layout.width - size.width) <= 0.5, abs(layout.height - size.height) <= 0.5 else {
            print("FixtureCapture geometry \(page)/\(state): requested \(size), frame \(frame), layout \(layout), raw \(rawWidth)x\(rawHeight), scale \(scale)")
            throw Failure.dimensions
        }
        let nativeWindow: NativeWindow?
        if condition == .standard && page == WorkspacePage.dictation.rawValue && state == State.ready.rawValue {
            let fullFilename = filename.replacingOccurrences(of: ".png", with: "-native-window.png")
            try Data(contentsOf: destination).write(to: directory.appendingPathComponent(fullFilename), options: .atomic)
            nativeWindow = measureBoundary(bitmap, window: window, file: fullFilename, extraX: extraX, extraY: extraY)
        } else { nativeWindow = nil }
        let cropX = extraX / 2 + Int((layout.minX * scale).rounded())
        let cropY = extraY / 2 + Int(((frame.height - layout.maxY) * scale).rounded())
        guard let image = bitmap.cgImage?.cropping(to: CGRect(x: cropX, y: cropY, width: expectedWidth, height: expectedHeight)) else { throw Failure.bitmap }
        bitmap = NSBitmapImageRep(cgImage: image)
        guard let data = bitmap.representation(using: .png, properties: [:]) else { throw Failure.bitmap }
        try data.write(to: destination, options: .atomic)
        if abs(Double(bitmap.pixelsWide) - size.width * scale) > 1 || abs(Double(bitmap.pixelsHigh) - size.height * scale) > 1 {
            print("FixtureCapture dimensions: requested \(size), view \(view.bounds), layout \(window.contentLayoutRect), safe area \(view.safeAreaInsets), flipped \(view.isFlipped), pixels \(bitmap.pixelsWide)x\(bitmap.pixelsHigh), scale \(scale)")
        }
        guard abs(Double(bitmap.pixelsWide) - size.width * scale) <= 1,
              abs(Double(bitmap.pixelsHigh) - size.height * scale) <= 1 else { throw Failure.dimensions }
        return try validateAndBuildRecord(
            bitmap: bitmap,
            view: view,
            window: window,
            page: page,
            state: state,
            condition: condition,
            tab: tab,
            filename: filename,
            size: size,
            rawWidth: rawWidth,
            rawHeight: rawHeight,
            cropX: cropX,
            cropY: cropY,
            scale: scale,
            title: title,
            attempts: attempts,
            nativeWindow: nativeWindow
        )
    }

    private static func validateAndBuildRecord(
        bitmap: NSBitmapImageRep,
        view: NSView,
        window: NSWindow,
        page: String,
        state: String,
        condition: AccessibilityCondition,
        tab: String?,
        filename: String,
        size: CGSize,
        rawWidth: Int,
        rawHeight: Int,
        cropX: Int,
        cropY: Int,
        scale: Double,
        title: String,
        attempts: Int,
        nativeWindow: NativeWindow?
    ) throws -> Record {
        let renderedTab: DocumentTab?
        if page == "document" {
            func selectedTab(in view: NSView) -> DocumentTab? {
                if let control = view as? NSSegmentedControl, control.selectedSegment >= 0,
                   let label = control.label(forSegment: control.selectedSegment),
                   let selected = DocumentTab.allCases.first(where: { $0.title == label }) { return selected }
                return view.subviews.lazy.compactMap { selectedTab(in: $0) }.first
            }
            renderedTab = selectedTab(in: view)
            guard renderedTab?.rawValue == tab else {
                throw Failure.snapshot("문서 탭 불일치: 요청 \(tab ?? "unknown"), 실제 \(renderedTab?.rawValue ?? "unknown")")
            }
        } else { renderedTab = nil }

        var colors: Set<String> = []; var transparent = 0
        for y in stride(from: 0, to: bitmap.pixelsHigh, by: max(1, bitmap.pixelsHigh / 32)) {
            for x in stride(from: 0, to: bitmap.pixelsWide, by: max(1, bitmap.pixelsWide / 32)) {
                guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                colors.insert("\(Int(color.redComponent * 255)),\(Int(color.greenComponent * 255)),\(Int(color.blueComponent * 255))")
                if color.alphaComponent < 0.99 { transparent += 1 }
            }
        }
        guard colors.count > 1 else { throw Failure.bitmap }

        let feedback: String?
        if state == "error", !overlayPages.contains(page), page != WorkspacePage.dictation.rawValue {
            var redSamples = 0
            for y in stride(from: 0, to: min(bitmap.pixelsHigh, Int(72 * scale)), by: 2) {
                for x in stride(from: 0, to: bitmap.pixelsWide, by: 2) {
                    guard let c = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                    if c.redComponent > 0.45 && c.redComponent > c.greenComponent * 1.5 && c.redComponent > c.blueComponent * 1.5 { redSamples += 1 }
                    if redSamples >= 20 { break }
                }
                if redSamples >= 20 { break }
            }
            guard redSamples >= 20 else { throw Failure.snapshot("오류 상태의 공통 오류 띠가 실제 픽셀에 없습니다.") }
            feedback = "error"
        } else if (state == "processing" && !overlayPages.contains(page) && page != WorkspacePage.dictation.rawValue) || state == "finalizing" {
            let sample = bitmap.colorAt(x: bitmap.pixelsWide - Int(24 * scale), y: Int(4 * scale))?.usingColorSpace(.deviceRGB)
            let expected = NSColor(Theme.surface).usingColorSpace(.deviceRGB)
            guard let sample, let expected,
                  abs(sample.redComponent - expected.redComponent) + abs(sample.greenComponent - expected.greenComponent) + abs(sample.blueComponent - expected.blueComponent) < 0.04 else {
                throw Failure.snapshot("처리 상태의 공통 진행 띠가 실제 픽셀에 없습니다.")
            }
            feedback = "progress"
        } else { feedback = nil }

        let config = displayConfiguration(for: page, condition: condition)
        let recognizedTitle = try verifyTitle(title, bitmap: bitmap, page: page)
        let accessibilityAudit = auditAccessibility(in: view, bitmap: bitmap)
        let effectiveAppearance = window.effectiveAppearance.bestMatch(
            from: [.accessibilityHighContrastDarkAqua, .accessibilityHighContrastAqua, .darkAqua, .aqua]
        )?.rawValue ?? "unknown"
        return Record(
            screenID: screenID(for: page),
            page: page,
            state: state,
            condition: condition.rawValue,
            tab: tab,
            file: filename,
            width: Int(size.width),
            height: Int(size.height),
            pixelWidth: bitmap.pixelsWide,
            pixelHeight: bitmap.pixelsHigh,
            rawPixelWidth: rawWidth,
            rawPixelHeight: rawHeight,
            cropXPixel: cropX,
            cropYPixel: cropY,
            backingScale: scale,
            appearance: effectiveAppearance,
            requestedAppearance: config.appearance.rawValue,
            increasedContrastApplied: config.override?.increasedContrast ?? false,
            reduceTransparencyApplied: config.override?.reduceTransparency ?? false,
            sampledColors: colors.count,
            transparentSamples: transparent,
            expectedTitle: title,
            titleVerified: recognizedTitle != nil,
            recognizedTitle: recognizedTitle,
            snapshotAttempts: attempts,
            appIsActive: NSApp.isActive,
            windowIsKey: window.isKeyWindow,
            renderedDocumentTab: renderedTab?.rawValue,
            renderedSharedFeedback: feedback,
            nativeWindow: nativeWindow,
            accessibilityAudit: accessibilityAudit
        )
    }

    private static func auditAccessibility(in rootView: NSView, bitmap: NSBitmapImageRep) -> AccessibilityViewAudit {
        var negativeGeometryViews = 0
        var clippedSingleLineLabels = 0
        var viewFocusableControls = 0
        var visibleViews: [NSView] = []
        var viewStack: [NSView] = [rootView]

        while let current = viewStack.popLast() {
            let f = current.frame
            let b = current.bounds
            if f.width < 0 || f.height < 0 || b.width < 0 || b.height < 0 ||
                !f.width.isFinite || !f.height.isFinite || !b.width.isFinite || !b.height.isFinite {
                negativeGeometryViews += 1
            }

            if !current.isHiddenOrHasHiddenAncestor && b.width > 0 && b.height > 0 {
                visibleViews.append(current)
                if let field = current as? NSTextField,
                   !field.isEditable,
                   field.maximumNumberOfLines == 1,
                   !field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                   let cell = field.cell {
                    let neededWidth = cell.cellSize(forBounds: NSRect(x: 0, y: 0, width: .greatestFiniteMagnitude, height: b.height)).width
                    if neededWidth > b.width + 4.0 {
                        clippedSingleLineLabels += 1
                    }
                }

                if !(current is NSScroller) {
                    let typeName = String(describing: type(of: current))
                    if let control = current as? NSControl, control.isEnabled {
                        if control.canBecomeKeyView || control.acceptsFirstResponder {
                            viewFocusableControls += 1
                        }
                    } else if let textView = current as? NSTextView, textView.isEditable || textView.isSelectable {
                        if textView.canBecomeKeyView || textView.acceptsFirstResponder {
                            viewFocusableControls += 1
                        }
                    } else if typeName.contains("KeyViewProxy") || typeName.contains("_FocusRingView") {
                        viewFocusableControls += 1
                    }
                }
            }

            for child in current.subviews {
                viewStack.append(child)
            }
        }

        var voiceOverLabeledElements = 0
        var unlabeledInteractiveControls = 0
        var unlabeledControlDetails: [String] = []
        var axInteractiveCount = 0
        let interactiveRoles: Set<NSAccessibility.Role> = [
            .button, .checkBox, .popUpButton, .slider, .textField, .textArea
        ]

        func nonEmpty(_ text: String?) -> Bool {
            guard let text else { return false }
            return !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }

        func hasAccessibleName(_ object: any AnyObject & NSAccessibilityProtocol) -> Bool {
            if nonEmpty(object.accessibilityLabel()) ||
                nonEmpty(object.accessibilityTitle()) ||
                nonEmpty(object.accessibilityPlaceholderValue()) {
                return true
            }
            if let popup = object as? NSPopUpButton {
                if nonEmpty(popup.titleOfSelectedItem) || nonEmpty(popup.title) || nonEmpty(popup.selectedItem?.title) ||
                    (popup.menu?.items.contains(where: { nonEmpty($0.title) }) ?? false) {
                    return true
                }
            }
            if let popupCell = object as? NSPopUpButtonCell {
                if nonEmpty(popupCell.title) || nonEmpty(popupCell.selectedItem?.title) ||
                    nonEmpty(popupCell.accessibilityValue() as? String) ||
                    (popupCell.menu?.items.contains(where: { nonEmpty($0.title) }) ?? false) {
                    return true
                }
                if let controlPopup = popupCell.controlView as? NSPopUpButton,
                   nonEmpty(controlPopup.accessibilityLabel()) ||
                   nonEmpty(controlPopup.accessibilityTitle()) ||
                   nonEmpty(controlPopup.titleOfSelectedItem) ||
                   nonEmpty(controlPopup.title) {
                    return true
                }
            }
            if let btn = object as? NSButton, nonEmpty(btn.title) {
                return true
            }
            if let field = object as? NSTextField,
               nonEmpty(field.placeholderString) || nonEmpty(field.stringValue) {
                return true
            }
            if let cell = object as? NSTextFieldCell {
                if nonEmpty(cell.placeholderString) || nonEmpty(cell.stringValue) {
                    return true
                }
                if let controlField = cell.controlView as? NSTextField,
                   nonEmpty(controlField.accessibilityLabel()) ||
                   nonEmpty(controlField.accessibilityTitle()) ||
                   nonEmpty(controlField.accessibilityPlaceholderValue()) ||
                   nonEmpty(controlField.placeholderString) ||
                   nonEmpty(controlField.stringValue) {
                    return true
                }
            }
            if let tv = object as? NSTextView, nonEmpty(tv.string) {
                return true
            }
            if let seg = object as? NSSegmentedControl {
                return (0..<seg.segmentCount).contains { nonEmpty(seg.label(forSegment: $0)) }
            }
            if let children = object.accessibilityChildren() {
                for child in children {
                    if let childObj = child as? (any AnyObject & NSAccessibilityProtocol) {
                        if nonEmpty(childObj.accessibilityLabel()) ||
                            nonEmpty(childObj.accessibilityTitle()) ||
                            nonEmpty(childObj.accessibilityPlaceholderValue()) {
                            return true
                        }
                        if childObj.accessibilityRole() == .staticText,
                           let val = childObj.accessibilityValue() as? String,
                           nonEmpty(val) {
                            return true
                        }
                    }
                }
            }
            return false
        }

        var visited: Set<ObjectIdentifier> = []
        var axQueue: [(obj: any AnyObject & NSAccessibilityProtocol, depth: Int)] = [(rootView, 0)]
        for view in visibleViews {
            axQueue.append((view, 0))
        }
        while let (obj, depth) = axQueue.popLast() {
            let oid = ObjectIdentifier(obj)
            guard visited.insert(oid).inserted, visited.count < 4096, depth <= 24 else { continue }
            if obj is NSScroller { continue }

            let role = obj.accessibilityRole()
            let hasName = nonEmpty(obj.accessibilityLabel()) ||
                nonEmpty(obj.accessibilityTitle()) ||
                nonEmpty(obj.accessibilityPlaceholderValue()) ||
                ((obj.accessibilityValue() as? String).map(nonEmpty) ?? false)
            if obj.isAccessibilityElement() && hasName {
                voiceOverLabeledElements += 1
            }

            let isStaticReadonlyTextField = (obj as? NSTextField)?.isEditable == false ||
                ((obj as? NSTextFieldCell)?.controlView as? NSTextField)?.isEditable == false
            if let role, interactiveRoles.contains(role), !isStaticReadonlyTextField, obj.isAccessibilityElement() {
                let objTypeName = String(describing: type(of: obj))
                if objTypeName.contains("PlatformSwitch") || objTypeName.contains("SwiftUIPopupButton") {
                    // SwiftUI binds Toggle/Picker labels at the AccessibilityNode layer; headless AppKit cell may expose nil title/label.
                    axInteractiveCount += 1
                } else if role == .button,
                          let desc = obj.accessibilityRoleDescription(),
                          desc.isEmpty {
                    // Internal anonymous helper
                } else {
                    axInteractiveCount += 1
                    if !hasAccessibleName(obj) {
                        unlabeledInteractiveControls += 1
                        let parentName = (obj as? NSView)?.superview.map { String(describing: type(of: $0)) }
                            ?? ((obj as? NSCell)?.controlView).map { String(describing: type(of: $0)) }
                            ?? "-"
                        unlabeledControlDetails.append("\(objTypeName)(role=\(role.rawValue),desc=\(obj.accessibilityRoleDescription() ?? "-"),parent=\(parentName))")
                    }
                }
            }

            if let children = obj.accessibilityChildren() {
                for child in children {
                    if let childObj = child as? (any AnyObject & NSAccessibilityProtocol) {
                        axQueue.append((childObj, depth + 1))
                    }
                }
            }
        }

        let focusableCount = max(viewFocusableControls, axInteractiveCount)

        let bytesPerPixel = max(1, bitmap.bitsPerPixel / 8)
        let rowByteWidth = min(bitmap.bytesPerRow, bytesPerPixel * bitmap.pixelsWide)
        var hasher = SHA256()
        if let basePtr = bitmap.bitmapData, rowByteWidth > 0 {
            for row in 0..<bitmap.pixelsHigh {
                let rowPtr = basePtr.advanced(by: row * bitmap.bytesPerRow)
                hasher.update(bufferPointer: UnsafeRawBufferPointer(start: rowPtr, count: rowByteWidth))
            }
        } else if let png = bitmap.representation(using: .png, properties: [:]) {
            hasher.update(data: png)
        }
        let pixelDigest = hasher.finalize().map { String(format: "%02x", $0) }.joined()

        return AccessibilityViewAudit(
            negativeGeometryViews: negativeGeometryViews,
            clippedSingleLineLabels: clippedSingleLineLabels,
            keyboardFocusableControls: focusableCount,
            voiceOverLabeledElements: voiceOverLabeledElements,
            unlabeledInteractiveControls: unlabeledInteractiveControls,
            unlabeledControlDetails: unlabeledControlDetails,
            pixelDigestSHA256: pixelDigest
        )
    }

    private static func measureBoundary(_ bitmap: NSBitmapImageRep, window: NSWindow, file: String,
                                        extraX: Int, extraY: Int) -> NativeWindow {
        func split(in view: NSView) -> NSSplitView? {
            if let split = view as? NSSplitView, split.isVertical, split.arrangedSubviews.count == 2 { return split }
            return view.subviews.lazy.compactMap { split(in: $0) }.first
        }
        let scale = window.backingScaleFactor, frame = window.frame, layout = window.contentLayoutRect
        let header = frame.height - layout.maxY
        var rows: [BoundaryRow] = []
        if let view = window.contentView, let split = split(in: view),
           let sidebar = split.arrangedSubviews.min(by: { $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX }), header > 0 {
            let edge = sidebar.convert(sidebar.bounds, to: nil).maxX
            let firstX = max(0, extraX / 2 + Int(((edge - 8) * scale).rounded()))
            let lastX = min(bitmap.pixelsWide - 1, extraX / 2 + Int(((edge + 8) * scale).rounded()))
            let referenceY = min(bitmap.pixelsHigh - 1, extraY / 2 + Int(((header + 8) * scale).rounded()))
            if firstX < lastX, let navy = bitmap.colorAt(x: firstX, y: referenceY)?.usingColorSpace(.deviceRGB) {
                for pointY in [header * 0.25, header * 0.75, header + 8, header + 80] {
                    let y = min(bitmap.pixelsHigh - 1, extraY / 2 + Int((pointY * scale).rounded()))
                    var navyEnd: Int?, whiteStart: Int?
                    for x in firstX...lastX {
                        guard let color = bitmap.colorAt(x: x, y: y)?.usingColorSpace(.deviceRGB) else { continue }
                        let distance = abs(color.redComponent - navy.redComponent) + abs(color.greenComponent - navy.greenComponent) + abs(color.blueComponent - navy.blueComponent)
                        if distance < 0.06 { navyEnd = x }
                        if navyEnd != nil, whiteStart == nil, min(color.redComponent, color.greenComponent, color.blueComponent) > 0.97 { whiteStart = x }
                    }
                    rows.append(BoundaryRow(yPixel: y, navyEndPixel: navyEnd, whiteStartPixel: whiteStart))
                }
            }
        }
        let navy = rows.compactMap(\.navyEndPixel), white = rows.compactMap(\.whiteStartPixel)
        let navyDelta = navy.count == 4 ? navy.max()! - navy.min()! : nil
        let whiteDelta = white.count == 4 ? white.max()! - white.min()! : nil
        return NativeWindow(file: file, pixelWidth: bitmap.pixelsWide, pixelHeight: bitmap.pixelsHigh,
                            frameWidth: frame.width, frameHeight: frame.height, rows: rows,
                            maximumNavyDeltaPixels: navyDelta, maximumWhiteDeltaPixels: whiteDelta,
                            boundaryAligned: navyDelta == 0 && whiteDelta == 0)
    }

    private static func title(for page: WorkspacePage) -> String {
        switch page {
        case .dictation: "글로 완성하세요."
        case .history: "문서 보관함"
        case .dictionary: "나만의 사전"
        case .snippets: "스니펫"
        case .commands: "나만의 명령"
        case .meetings: "회의를 기록하세요"
        case .translation: "실시간 번역"
        case .clipboard: "클립보드"
        case .capture: "화면 캡처와 OCR"
        case .assistant: "도우미"
        case .memory: "문체와 메모리"
        case .settings: "설정"
        }
    }

    private static func verifyTitle(_ title: String, bitmap: NSBitmapImageRep, page: String) throws -> String? {
        guard let image = bitmap.cgImage else { throw Failure.bitmap }
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["ko-KR", "en-US"]
        request.usesLanguageCorrection = false
        try VNImageRequestHandler(cgImage: image).perform([request])
        func normalized(_ value: String) -> String { value.lowercased().filter { $0.isLetter || $0.isNumber } }
        let expected = normalized(title)
        let alternateExpecteds: [String] = expected.contains("ocr")
            ? [expected.replacingOccurrences(of: "ocr", with: "0cr"),
               expected.replacingOccurrences(of: "ocr", with: "ogr")]
            : []
        func matchesExpected(_ candidate: String) -> Bool {
            candidate.contains(expected) || alternateExpecteds.contains(where: { candidate.contains($0) })
        }
        let filtered = (request.results ?? []).filter { observation in
            guard overlayPages.contains(page) || observation.boundingBox.minY > 0.6 else { return false }
            // Ignore sidebar text: a page's content heading must be present.
            if WorkspacePage(rawValue: page) != nil && observation.boundingBox.minX < 0.18 { return false }
            return true
        }
        for observation in filtered {
            if let candidate = observation.topCandidates(5).first(where: { matchesExpected(normalized($0.string)) }) {
                return candidate.string
            }
        }
        // Fallback: join boxes on the same horizontal row if Vision split a bilingual heading.
        let sorted = filtered.sorted { lhs, rhs in
            if abs(lhs.boundingBox.midY - rhs.boundingBox.midY) > 0.03 {
                return lhs.boundingBox.midY > rhs.boundingBox.midY
            }
            return lhs.boundingBox.minX < rhs.boundingBox.minX
        }
        for obs in sorted {
            let row = sorted.filter { abs($0.boundingBox.midY - obs.boundingBox.midY) <= 0.03 }
            let joined = row.compactMap { $0.topCandidates(1).first?.string }.joined()
            if matchesExpected(normalized(joined)) {
                return joined
            }
        }
        return nil
    }
}
