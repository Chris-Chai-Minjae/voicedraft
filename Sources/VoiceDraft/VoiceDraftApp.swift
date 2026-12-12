import AppKit
import SwiftUI

@main
@MainActor
enum VoiceDraftEntryPoint {
    static func main() {
        let arguments = ProcessInfo.processInfo.arguments
        if arguments.contains("--qa-self-check") {
            runHeadlessSelfCheck()
            return
        }
        if arguments.contains("--qa-capture-dir") {
            runIsolatedCapture()
            return
        }
        VoiceDraftApp.main()
    }

    private static func registerVolatileQADefaults() {
        UserDefaults.standard.register(defaults: [
            "ApplePersistenceIgnoreState": true,
            "NSQuitAlwaysKeepsWindows": false
        ])
    }

    private static func runHeadlessSelfCheck() {
        registerVolatileQADefaults()
        let application = NSApplication.shared
        application.setActivationPolicy(.prohibited)
        let delegate = QAHeadlessAppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }

    private static func runIsolatedCapture() {
        registerVolatileQADefaults()
        let application = NSApplication.shared
        application.setActivationPolicy(.regular)
        let delegate = QACaptureAppDelegate()
        application.delegate = delegate
        withExtendedLifetime(delegate) {
            application.run()
        }
    }
}

@MainActor
private final class QAHeadlessAppDelegate: NSObject, NSApplicationDelegate {
    private var started = false
    private var model: AppModel?

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !started else { return }
        started = true
        DocumentExport.sweepTemporaryFiles()
        let model = AppModel()
        self.model = model
        Task { @MainActor in
            do {
                let result = try await AppVerification.run(app: model)
                let data = try JSONSerialization.data(withJSONObject: result, options: [.sortedKeys])
                FileHandle.standardOutput.write(data)
                FileHandle.standardOutput.write(Data("\n".utf8))
                model.shutdown()
                DocumentExport.sweepTemporaryFiles()
                exit(0)
            } catch {
                FileHandle.standardError.write(Data(("QA check failed: " + error.localizedDescription + "\n").utf8))
                model.shutdown()
                DocumentExport.sweepTemporaryFiles()
                exit(1)
            }
        }
    }
}

@MainActor
private final class QACaptureAppDelegate: NSObject, NSApplicationDelegate {
    private var started = false
    private var model: AppModel?
    private var workspaceWindow: NSWindow?

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        false
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard !started else { return }
        started = true
        DocumentExport.sweepTemporaryFiles()
        let model = AppModel()
        self.model = model

        let rootView = WorkspaceView(app: model)
            .preferredColorScheme(.light)
            .tint(Theme.navy)
            .environment(\.locale, WorkspaceFormat.locale)
            .background(WindowAppearanceAccessor(appearanceName: .aqua, disablePersistence: true))

        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1140, height: 780),
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.title = "VoiceDraft"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.toolbarStyle = .unified
        window.appearance = NSAppearance(named: .aqua)
        window.isRestorable = false
        window.tabbingMode = .disallowed
        window.setFrameAutosaveName("")
        window.isReleasedWhenClosed = false
        let controller = NSHostingController(rootView: AnyView(rootView))
        window.contentViewController = controller
        window.setContentSize(NSSize(width: 1140, height: 780))
        WindowAppearanceAccessor.ObserverView.clearPersistence(in: window)
        window.makeKeyAndOrderFront(nil)
        self.workspaceWindow = window

        Task { @MainActor in
            await FixtureCapture.run(app: model, workspaceWindow: window)
            window.orderOut(nil)
            window.contentViewController = nil
            window.close()
            self.workspaceWindow = nil
            model.shutdown()
            DocumentExport.sweepTemporaryFiles()
            NSApp.terminate(nil)
        }
    }
}

struct VoiceDraftApp: App {
    @NSApplicationDelegateAdaptor(ApplicationDelegate.self) private var delegate
    @StateObject private var model = AppModel()
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        WindowGroup("VoiceDraft", id: "workspace") {
            WorkspaceView(app: model)
                .preferredColorScheme(.light)
                .tint(Theme.navy)
                .environment(\.locale, WorkspaceFormat.locale)
                .background(WindowAppearanceAccessor(appearanceName: .aqua, disablePersistence: model.isFixture))
                .task {
                    delegate.model = model
                    if !model.isFixture {
                        model.bootstrapRuntime()
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.shutdown()
                }
        }
        .defaultSize(width: 1140, height: 780)
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button("설정…") { model.settingsPresented = true }.keyboardShortcut(",")
            }
        }

        MenuBarExtra {
            VoiceDraftMenu(app: model, studio: model.studio) {
                openWindow(id: "workspace")
                NSApp.activate(ignoringOtherApps: true)
            }
        } label: {
            MenuStatusIcon(app: model, capture: model.studio.capture)
        }
    }
}
