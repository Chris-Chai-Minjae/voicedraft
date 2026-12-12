// Portions adapted from Muesli-HQ/muesli (native/MuesliNative/Sources/MuesliNativeApp/ApplicationTermination.swift @ 51bf2884d7af522eb5e5906a6e92127153ea5c5c)
// Copyright (c) 2026 Pranav Hari
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: RunLoop termination scheduling, per-window appearance migration (no process-wide appearance override),
// and <=1.5s ShutdownDeadline flush for audio/WAV, pasteboard restoration, hotkey teardown, and Keychain wipe.

import AppKit
import VoiceDraftCore

enum ApplicationTermination {
    @MainActor
    static func request() {
        RunLoop.main.perform(inModes: [.default]) {
            Task { @MainActor in
                NSApp.terminate(nil)
            }
        }
    }
}

@MainActor final class ApplicationDelegate: NSObject, NSApplicationDelegate {
    weak var model: AppModel?
    private var terminating = false

    func applicationDidFinishLaunching(_ notification: Notification) {
        DocumentExport.sweepTemporaryFiles()
    }

    func applicationSupportsSecureRestorableState(_ app: NSApplication) -> Bool {
        if model?.isFixture == true || AppPreferences.fixture {
            return false
        }
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let model, !terminating else { return .terminateNow }
        if model.needsAsyncTeardown {
            terminating = true
            _ = model.systemAudioController.restoreImmediatelyForTermination()
            Task { @MainActor in
                _ = await ShutdownDeadline.run(seconds: 1.5) {
                    await model.prepareForTermination()
                }
                model.shutdown()
                DocumentExport.sweepTemporaryFiles()
                sender.reply(toApplicationShouldTerminate: true)
            }
            return .terminateLater
        }
        model.textInserter.flushActivePasteboardRestoresNow()
        _ = model.systemAudioController.restoreImmediatelyForTermination()
        model.shutdown()
        DocumentExport.sweepTemporaryFiles()
        return .terminateNow
    }
}
