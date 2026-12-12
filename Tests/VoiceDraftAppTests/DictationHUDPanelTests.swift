import AppKit
import Foundation
import VoiceDraftCore
import XCTest
@testable import VoiceDraft

@MainActor
final class DictationHUDPanelTests: XCTestCase {
    func testPrewarmedIdleHUDIsHiddenByDefaultAndDoesNotInterceptMouseEvents() {
        let controller = DictationHUDPanelController()
        controller.prewarm()
        controller.update(.hidden)

        let panel = try! XCTUnwrap(controller.panel)
        XCTAssertEqual(panel.appearance?.name, .darkAqua)
        XCTAssertEqual(panel.level, .statusBar)
        XCTAssertFalse(panel.canBecomeKey)
        XCTAssertFalse(panel.isKeyWindow)
        XCTAssertTrue(panel.ignoresMouseEvents)
        XCTAssertEqual(panel.alphaValue, 0)
        XCTAssertNil(panel.contentView?.hitTest(NSPoint(x: 10, y: 10)))

        controller.close()
    }

    func testHUDStateSizesInteractionAndZeroFocusTheft() {
        XCTAssertEqual(DictationHUDPanelController.preferredSize(for: .idleOptInPill), CGSize(width: 56, height: 24))

        let recordingCompact = DictationHUDPanelController.preferredSize(
            for: .recording(
                operationID: UUID(),
                elapsedSeconds: 1.0,
                partialText: "",
                interimSupported: true,
                wantsPartialSubtitle: true,
                confidentialLocalOnly: false,
                sendingAXContext: false
            )
        )
        XCTAssertEqual(recordingCompact, CGSize(width: 280, height: 44))
        XCTAssertFalse(DictationHUDPanelController.allowsMouseInteraction(for: .recording(
            operationID: UUID(),
            elapsedSeconds: 0,
            partialText: "",
            interimSupported: true,
            wantsPartialSubtitle: false,
            confidentialLocalOnly: false,
            sendingAXContext: false
        )))

        let batchSize = DictationHUDPanelController.preferredSize(for: .batchRecovering(operationID: UUID()))
        XCTAssertGreaterThanOrEqual(batchSize.width, 320)
        XCTAssertGreaterThanOrEqual(batchSize.height, 44)
        XCTAssertTrue(DictationHUDPanelController.allowsMouseInteraction(for: .batchRecovering(operationID: UUID())))

        let tccSize = DictationHUDPanelController.preferredSize(
            for: .tccRequired(kind: .microphone, message: "마이크 권한이 필요합니다", settingsURL: nil)
        )
        XCTAssertEqual(tccSize, CGSize(width: 380, height: 48))
        XCTAssertTrue(DictationHUDPanelController.allowsMouseInteraction(
            for: .tccRequired(kind: .microphone, message: "마이크 권한이 필요합니다", settingsURL: nil)
        ))

        let controller = DictationHUDPanelController()
        controller.update(.batchRecovering(operationID: UUID()))
        XCTAssertEqual(controller.panel?.isKeyWindow, false)
        XCTAssertEqual(controller.panel?.ignoresMouseEvents, false)
        controller.close()
    }

    func testHonestKoreanZeroInterimCopyWithoutTechnicalJargon() {
        let notice = DictationHUDPanelController.partialNoticeText(
            partialText: "",
            interimSupported: false,
            wantsPartialSubtitle: true
        )
        XCTAssertEqual(notice, "말씀이 끝나면 바로 표시됩니다")
        XCTAssertFalse(notice?.contains("0-interim") ?? false)
        XCTAssertFalse(notice?.contains("ink-whisper") ?? false)

        // When partial subtitle toggle is OFF, hide sub-row notice even for 0-interim providers.
        XCTAssertNil(DictationHUDPanelController.partialNoticeText(
            partialText: "",
            interimSupported: false,
            wantsPartialSubtitle: false
        ))
    }

    func testWaveformGeometry20Bars30HzThrottleAndReduceMotion() {
        XCTAssertEqual(WaveformMeterModel.barCount, 20)
        XCTAssertEqual(WaveformMeterModel.totalWidth, 97.5, accuracy: 0.001)
        XCTAssertLessThanOrEqual(WaveformMeterModel.maxUpdateHz, 30.0)

        var wf = WaveformMeterModel()
        wf.ingest(rawLevel: 0.7, atHostNs: 1_000_000_000, isActive: true, reduceMotion: false)
        XCTAssertTrue(wf.barHeights.contains { $0 > WaveformMeterModel.minBarHeight })

        // Update 10ms later (> 30Hz) must be throttled.
        XCTAssertFalse(wf.shouldAcceptSample(atHostNs: 1_010_000_000))
        // Update 40ms later (25Hz <= 30Hz) is accepted.
        XCTAssertTrue(wf.shouldAcceptSample(atHostNs: 1_040_000_000))

        wf.ingest(rawLevel: 0.8, atHostNs: 1_100_000_000, isActive: true, reduceMotion: true)
        XCTAssertEqual(wf.barHeights.count, 20)

        wf.snapToIdle()
        XCTAssertTrue(wf.barHeights.allSatisfy { $0 == WaveformMeterModel.minBarHeight })
    }

    func testMultiMonitorYFlipScreenIndexAndPermissionsMonitorDeepLinks() {
        let primary = CGRect(x: 0, y: 0, width: 1728, height: 1117)
        let secondary = CGRect(x: 1728, y: 0, width: 1920, height: 1080)
        // Quartz frame on secondary monitor:
        let quartzWindow = CGRect(x: 1900, y: 120, width: 800, height: 600)
        let idx = DictationHUDPanelController.screenIndex(
            showing: quartzWindow,
            in: [primary, secondary],
            primaryScreenMaxY: primary.maxY
        )
        XCTAssertEqual(idx, 1)

        let hudRect = DictationHUDPanelController.panelFrame(for: .thinking, visibleFrame: CGRect(x: 0, y: 0, width: 1440, height: 875))
        XCTAssertEqual(hudRect.minY, 36.0, accuracy: 0.1)

        let deniedMic = PermissionSnapshot(microphone: .denied, accessibility: .granted, inputMonitoring: .granted, postEventAccess: true)
        let micCheck = PermissionsMonitor.evaluatePreDictation(snapshot: deniedMic)
        if case .blocked(let kind, _, let url) = micCheck {
            XCTAssertEqual(kind, .microphone)
            XCTAssertTrue(url?.absoluteString.contains("Privacy_Microphone") == true)
        } else {
            XCTFail("Expected blocked mic check")
        }
    }
}
