import Foundation
import Testing
@testable import VoiceDraftCore

private actor MockCommitSink: DictationCommitSink {
    var commits: [DictationCommitPayload] = []
    let delaySeconds: Double
    let outcome: DictationCommitOutcome

    init(delaySeconds: Double = 0.05, outcome: DictationCommitOutcome = .inserted) {
        self.delaySeconds = delaySeconds
        self.outcome = outcome
    }

    func commit(_ payload: DictationCommitPayload) async -> DictationCommitOutcome {
        try? await Task.sleep(for: .seconds(delaySeconds))
        commits.append(payload)
        return outcome
    }
}

private actor TeardownRecorder {
    var closedWS = 0
    var cancelledHTTP = 0
    var closedWAV = 0
    var stoppedAudio = 0
    var resetHUD = 0

    func recordWS() { closedWS += 1 }
    func recordHTTP() { cancelledHTTP += 1 }
    func recordWAV() { closedWAV += 1 }
    func recordAudio() { stoppedAudio += 1 }
    func recordHUD() { resetHUD += 1 }
}

@Suite struct DictationSessionTests {
    @Test func concurrentStreamingFinalAndBatchRecoveryCommitExactlyOnce() async {
        let session = DictationSession()
        let sink = MockCommitSink(delaySeconds: 0.06, outcome: .inserted)
        let token = await session.startRecording(confidentialLocalOnly: false)

        let streamingPayload = DictationCommitPayload(
            operationID: token.operationID,
            text: "스트리밍 최종 결과",
            rawTranscript: "스트리밍 최종 결과",
            providerID: .livekitDeepgram,
            confidentialLocalOnly: false,
            usedBatchRecovery: false
        )
        let batchPayload = DictationCommitPayload(
            operationID: token.operationID,
            text: "배치 복구 결과",
            rawTranscript: "배치 복구 결과",
            providerID: .livekitDeepgram,
            confidentialLocalOnly: false,
            usedBatchRecovery: true
        )

        async let firstOutcome = session.commitOnce(token: token, payload: streamingPayload, sink: sink)
        async let secondOutcome = session.commitOnce(token: token, payload: batchPayload, sink: sink)

        let outcomes = await [firstOutcome, secondOutcome]
        #expect(outcomes.filter { $0 == .inserted }.count == 1)
        #expect(outcomes.filter { $0 == .duplicateIgnored }.count == 1)
        let recorded = await sink.commits
        #expect(recorded.count == 1)
        #expect(await session.hasCommitted(token.operationID))
    }

    @Test func lateFinalAfterCancelIsRejectedByGenerationGuardAndRunsTeardown() async {
        let recorder = TeardownRecorder()
        let handlers = DictationTeardownHandlers(
            closeWebSocket: { await recorder.recordWS() },
            cancelHTTP: { await recorder.recordHTTP() },
            closeWAV: { await recorder.recordWAV() },
            stopAudio: { await recorder.recordAudio() },
            resetHUD: { await recorder.recordHUD() }
        )

        let session = DictationSession()
        let sink = MockCommitSink(delaySeconds: 0.01)
        let token = await session.startRecording(confidentialLocalOnly: false, teardown: handlers)
        await session.cancel()

        let latePayload = DictationCommitPayload(
            operationID: token.operationID,
            text: "뒤늦은 응답",
            rawTranscript: "뒤늦은 응답",
            providerID: .livekitDeepgram,
            confidentialLocalOnly: false
        )
        let outcome = await session.commitOnce(token: token, payload: latePayload, sink: sink)
        #expect(outcome == .duplicateIgnored)
        #expect(await sink.commits.isEmpty)
        #expect(await session.state == .idle)
        #expect(await recorder.closedWS == 1)
        #expect(await recorder.cancelledHTTP == 1)
        #expect(await recorder.closedWAV == 1)
        #expect(await recorder.stoppedAudio == 1)
        #expect(await recorder.resetHUD == 1)
    }

    @Test func confidentialLocalOnlyEnforcesZeroCloudEgress() async {
        let session = DictationSession()
        _ = await session.startRecording(confidentialLocalOnly: true)
        await #expect(throws: STTProviderError.localOnlyBlocked) {
            try await session.enforceCloudEgressAllowed()
        }
    }

    @Test @MainActor func idempotentCommitGuardBlocksDuplicateOperationIDs() {
        let guardSink = IdempotentCommitGuard()
        let op = UUID()
        #expect(guardSink.tryAcquire(op))
        #expect(!guardSink.tryAcquire(op))
        #expect(guardSink.lastCommittedOperationID == op)
    }

    @Test func shutdownDeadlineCompletesFastWorkAndCutsOffHungWork() async {
        let fast = await ShutdownDeadline.run(seconds: 0.5) {
            try? await Task.sleep(for: .milliseconds(10))
        }
        #expect(fast)

        let hung = await ShutdownDeadline.run(seconds: 0.08) {
            try? await Task.sleep(for: .seconds(5))
        }
        #expect(!hung)
    }
}
