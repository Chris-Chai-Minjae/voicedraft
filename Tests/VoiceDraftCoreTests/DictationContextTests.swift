import Foundation
import Testing
@testable import VoiceDraftCore

@Suite struct DictationContextTests {
    @Test @MainActor func historyIncludesOnlyRecentOtherDictationsInChronologicalOrder() {
        let now = Date(timeIntervalSince1970: 1000)
        func doc(_ label: String, age: TimeInterval, kind: DocumentKind = .dictation) -> LibraryDocument {
            var doc = LibraryDocument(kind: kind, title: label, original: label)
            doc.createdAt = now.addingTimeInterval(-age); return doc
        }
        let current = doc("CURRENT", age: 0)
        var old = doc("OLD", age: 601); old.updatedAt = now
        var previous = doc("raw phonetic", age: 10); previous.result = "PrismFlow의 J컷"
        var state = WorkspaceState()
        state.documents = [current, doc("FUTURE", age: -1), old, doc("MEETING", age: 1, kind: .meeting),
                           doc("ASSISTANT", age: 2, kind: .assistant), doc("TRANSLATION", age: 3, kind: .translation),
                           doc("TOO_MANY", age: 50), doc("FIRST", age: 40), doc("SECOND", age: 30), previous]
        let store = WorkspaceStore(directory: FileManager.default.temporaryDirectory, memoryOnly: true, seed: state)
        let context = store.dictationContext(language: "ko", excluding: current.id, now: now)
        #expect(context.recentText == "FIRST\nSECOND\nPrismFlow의 J컷")
        #expect(context.spokenLanguages == ["ko", "en"])
    }

    @Test(arguments: ["", "en", "ja", "zh"])
    func languageSelectionRetainsAutomaticAndSingleLanguageChoices(language: String) {
        let context = DictationContext(language: language)
        #expect(context.language == language)
        #expect(context.spokenLanguages == (language.isEmpty ? [] : [language]))
        #expect(!context.asrPrompt.contains("한국어"))
    }

    @Test func preferredWordsAndRecentContextStayBoundedWithoutCorruptingUnicodeOrWords() {
        let longWord = String(repeating: "아주긴전문용어", count: 1000)
        let context = DictationContext(vocabulary: [" J컷 ", "J컷", longWord, "P컷", "OpenAI"],
                                       recentText: String(repeating: "이전 내용 👨‍👩‍👧‍👦 ", count: 500) + "PrismFlow")
        #expect(context.vocabulary == ["J컷", "P컷", "OpenAI"])
        #expect(context.recentText.utf8.count <= 1600 && context.recentText.hasSuffix("PrismFlow"))
        #expect(context.asrPrompt.utf8.count <= 200 && context.asrPrompt.hasSuffix("PrismFlow"))
        #expect(context.asrPrompt.contains("J컷, P컷, OpenAI"))
        #expect(!context.asrPrompt.contains("�"))
    }
}
