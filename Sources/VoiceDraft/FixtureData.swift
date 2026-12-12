import Foundation
import VoiceDraftCore

enum FixtureData {
    static var workspace: WorkspaceState {
        var state = WorkspaceState()
        for kind in DocumentKind.allCases {
            var doc = LibraryDocument(kind: kind, title: kind == .meeting ? "제품 기획 회의" : "\(kind.title) 예시",
                                      original: "내일 오후 세 시까지 초안을 검토해 주세요. 금액은 삼백만 원입니다.",
                                      result: "내일 오후 3시까지 초안을 검토해 주세요. 금액은 300만 원입니다.")
            doc.segments = [TranscriptSegment(start: 0, end: 4, text: "이번 주에는 한국어 받아쓰기 품질을 먼저 확인합니다.", translation: "We will check Korean dictation quality first this week.", speaker: "speaker-1", source: "microphone"), TranscriptSegment(start: 4, end: 9, text: "지연 시간과 문장 정확도를 함께 측정해 주세요.", speaker: "speaker-2", source: "system")]
            doc.summary = "핵심 주제: 한국어 받아쓰기 품질 검증\n할 일: 지연 시간과 문장 정확도 측정\n미정 사항: 검증 일정"
            doc.speakerNames = ["speaker-1": "진행자", "speaker-2": "참여자"]
            state.documents.append(doc)
        }
        state.terms = [DictionaryTerm(term: "오르카", replacement: "Orca"), DictionaryTerm(term: "그록", replacement: "Groq")]
        state.dictionaryCandidates = [
            DictionaryCandidate(
                operationID: UUID(uuidString: "22222222-2222-2222-2222-222222222222") ?? UUID(),
                appBundleID: "com.apple.Notes",
                rawSpan: "보이스드래프트",
                polishedSpan: "보이스 드래프트",
                replacement: "VoiceDraft",
                occurrences: 2,
                status: .readyForReview,
                deviceLocalOnly: true,
                guardPassedMask: 0xFF
            )
        ]
        state.commands = [VoiceCommand(title: "정중하게 다듬기", instruction: "사실을 유지하며 정중한 한국어로 다듬으세요.", shortcut: 1), VoiceCommand(title: "영어로 번역", instruction: "영어로 번역하세요. 번역문만 반환하세요.", shortcut: 2)]
        state.profiles = [WritingProfile(name: "업무 메일", instruction: "간결하고 정중한 존댓말을 사용합니다.")]
        state.snippets = [
            SnippetRule(
                trigger: "계좌번호 안내",
                expansion: "국민은행 123-456-789012 (예금주: VoiceDraft)"
            )
        ]
        state.appStyles = [
            AppStyleRule(
                bundleID: "com.tinyspeck.slackmacgap",
                appName: "Slack",
                preset: .casualWithEmoji,
                customInstruction: "팀 대화에 맞게 간결하고 부드럽게 작성합니다."
            )
        ]
        let fixtureDeviceID = UUID(uuidString: "11111111-1111-1111-1111-111111111111") ?? UUID()
        let formatter = DateFormatter()
        formatter.calendar = Calendar(identifier: .gregorian)
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd"
        let todayKey = formatter.string(from: Date())
        state.stats.dailyByDevice[fixtureDeviceID] = [
            todayKey: DailyStats(
                dayKey: todayKey,
                sessions: 4,
                words: 240,
                characters: 960,
                durationSeconds: 180
            )
        ]
        state.stats.recomputeFromBuckets()
        state.memories = [MemoryEntry(text: "기본 응답 언어는 한국어입니다.")]
        state.clips = [ClipboardEntry(kind: .text, text: "화면 검수용 클립보드 예시입니다. 실제 클립보드는 읽지 않습니다.", sourceApp: "VoiceDraft QA")]
        return state
    }
}
