import XCTest
@testable import VoiceDraft
@testable import VoiceDraftCore

private actor SpyAXSurroundingBackend: AXSurroundingTextBackend {
    private(set) var callCount = 0
    private let response: (before: String, after: String)?

    init(response: (before: String, after: String)? = ("커서 앞 문장입니다.", "커서 뒤 문장입니다.")) {
        self.response = response
    }

    func readSurroundingText(for target: AXTargetSnapshot, maxCharacters: Int) async -> (before: String, after: String)? {
        callCount += 1
        return response
    }
}

final class ActiveAppContextReaderTests: XCTestCase {
    func testDefaultOffBlocksSurroundingReadsAndExcludesWindowTitle() async {
        let spy = SpyAXSurroundingBackend()
        let reader = ActiveAppContextReader(backend: spy)
        let target = AXTargetSnapshot(
            pid: 101,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            windowTitle: "비밀 사건 메모 - 홍길동 900101-1234567"
        )

        let snapshot = await reader.captureContext(
            target: target,
            axCursorContextEnabled: false,
            allowedBundleIDs: ["com.apple.Notes"],
            confidentialLocalOnly: false
        )

        let callCount = await spy.callCount
        XCTAssertEqual(callCount, 0)
        XCTAssertEqual(snapshot?.localWindowTitle, "비밀 사건 메모 - 홍길동 900101-1234567")
        XCTAssertNil(snapshot?.surroundingBeforeCursor)
        XCTAssertNil(snapshot?.surroundingAfterCursor)
        XCTAssertEqual(snapshot?.isSendingSurroundingContext, false)

        let cloudText = ActiveAppContextReader.cloudRecentText(snapshot: snapshot, sameAppRecentDictation: "")
        XCTAssertEqual(cloudText, "")
        XCTAssertFalse(cloudText.contains("홍길동"))
    }

    func testOptInNotesCapturesSurroundingTextWithoutLeakingWindowTitle() async {
        let spy = SpyAXSurroundingBackend(response: ("앞 문맥", "뒤 문맥"))
        let reader = ActiveAppContextReader(backend: spy)
        let target = AXTargetSnapshot(
            pid: 202,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            windowTitle: "민감한 창 제목"
        )

        let snapshot = await reader.captureContext(
            target: target,
            axCursorContextEnabled: true,
            allowedBundleIDs: ["com.apple.Notes"],
            confidentialLocalOnly: false
        )

        let callCount = await spy.callCount
        XCTAssertEqual(callCount, 1)
        XCTAssertEqual(snapshot?.isSendingSurroundingContext, true)
        XCTAssertEqual(snapshot?.surroundingBeforeCursor, "앞 문맥")
        XCTAssertEqual(snapshot?.surroundingAfterCursor, "뒤 문맥")

        let cloudText = ActiveAppContextReader.cloudRecentText(
            snapshot: snapshot,
            sameAppRecentDictation: "직전 메모"
        )
        XCTAssertTrue(cloudText.contains("직전 메모"))
        XCTAssertTrue(cloudText.contains("앞 문맥 | 뒤 문맥"))
        XCTAssertFalse(cloudText.contains("민감한 창 제목"))
    }

    func testProtectedAppsAndSecureFieldsOverrideExplicitOptInAllowlist() async {
        let spy = SpyAXSurroundingBackend()
        let reader = ActiveAppContextReader(backend: spy, secureInputChecker: { false })

        let terminalTarget = AXTargetSnapshot(
            pid: 301,
            bundleIdentifier: "com.apple.Terminal",
            appName: "Terminal",
            windowTitle: "zsh"
        )
        let passwordTarget = AXTargetSnapshot(
            pid: 302,
            bundleIdentifier: "com.1password.1password",
            appName: "1Password"
        )
        let xtermTarget = AXTargetSnapshot(
            pid: 303,
            bundleIdentifier: "com.microsoft.VSCode",
            appName: "Visual Studio Code",
            ancestorChain: [AXNodeMetadata(domClassList: ["xterm", "xterm-screen"])]
        )
        let secureFieldTarget = AXTargetSnapshot(
            pid: 304,
            bundleIdentifier: "com.apple.Notes",
            appName: "Notes",
            isSecure: true
        )

        let forcedAllowlist: Set<String> = [
            "com.apple.Terminal",
            "com.1password.1password",
            "com.microsoft.VSCode",
            "com.apple.Notes"
        ]

        for target in [terminalTarget, passwordTarget, xtermTarget, secureFieldTarget] {
            let snapshot = await reader.captureContext(
                target: target,
                axCursorContextEnabled: true,
                allowedBundleIDs: forcedAllowlist,
                confidentialLocalOnly: false
            )
            XCTAssertEqual(snapshot?.isSendingSurroundingContext, false)
            XCTAssertNil(snapshot?.surroundingBeforeCursor)
            XCTAssertNotNil(snapshot?.blockedReason)
        }

        // Secure event input enabled checker blocks even allowed non-secure target.
        let secureInputReader = ActiveAppContextReader(backend: spy, secureInputChecker: { true })
        let okTarget = AXTargetSnapshot(pid: 305, bundleIdentifier: "com.apple.Notes", appName: "Notes")
        let blockedBySecureInput = await secureInputReader.captureContext(
            target: okTarget,
            axCursorContextEnabled: true,
            allowedBundleIDs: ["com.apple.Notes"],
            confidentialLocalOnly: false
        )
        XCTAssertEqual(blockedBySecureInput?.isSendingSurroundingContext, false)
        XCTAssertEqual(blockedBySecureInput?.blockedReason, .secureInputEnabled)

        // confidentialLocalOnly blocks reading.
        let localOnlySnap = await reader.captureContext(
            target: okTarget,
            axCursorContextEnabled: true,
            allowedBundleIDs: ["com.apple.Notes"],
            confidentialLocalOnly: true
        )
        XCTAssertEqual(localOnlySnap?.isSendingSurroundingContext, false)

        let totalCalls = await spy.callCount
        XCTAssertEqual(totalCalls, 0)
    }
}
