import Dispatch
import Foundation
import VoiceDraftCore

enum TerminationProbeCommand {
    static func run() async -> Int32 {
        let watchdog = DispatchWorkItem {
            fputs("error: termination probe exceeded 5s watchdog\n", stderr)
            exit(2)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + 5.0, execute: watchdog)
        defer { watchdog.cancel() }

        let fastDone = await ShutdownDeadline.run(seconds: 1.5) {
            try? await Task.sleep(for: .milliseconds(20))
        }
        guard fastDone else {
            fputs("error: fast ShutdownDeadline reported timeout\n", stderr)
            return 3
        }

        let start = Date()
        let hungDone = await ShutdownDeadline.run(seconds: 0.25) {
            try? await Task.sleep(for: .seconds(30))
        }
        let elapsed = Date().timeIntervalSince(start)
        guard !hungDone, elapsed < 1.0 else {
            fputs("error: hung ShutdownDeadline did not cut off at deadline\n", stderr)
            return 4
        }

        let session = DictationSession()
        _ = await session.startRecording(
            confidentialLocalOnly: false,
            teardown: DictationTeardownHandlers(
                closeWebSocket: {
                    try? await Task.sleep(for: .seconds(30))
                }
            )
        )
        let sessionStart = Date()
        let quitCompleted = await session.terminateForAppQuit(timeoutSeconds: 0.25)
        let sessionElapsed = Date().timeIntervalSince(sessionStart)
        let finalState = await session.state
        guard !quitCompleted, sessionElapsed < 1.0, finalState == .idle else {
            fputs("error: DictationSession.terminateForAppQuit failed deadline or state reset\n", stderr)
            return 5
        }

        print("TERMINATION_PROBE_PASS elapsed=\(String(format: "%.3f", elapsed))s sessionElapsed=\(String(format: "%.3f", sessionElapsed))s")
        return 0
    }
}
