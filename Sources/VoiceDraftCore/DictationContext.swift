import Foundation

public struct DictationContext: Encodable, Sendable {
    public let language: String
    public let spokenLanguages: [String]
    public let vocabulary: [String]
    public let recentText: String

    public init(language: String = "ko", vocabulary: [String] = [], recentText: String = "") {
        self.language = language
        spokenLanguages = language == "ko" ? ["ko", "en"] : language.isEmpty ? [] : [language]
        var words: [String] = []
        var seen: Set<String> = []
        var remaining = 4096
        for value in vocabulary {
            let word = value.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !word.isEmpty, word.utf8.count <= remaining, seen.insert(word).inserted else { continue }
            words.append(word); remaining -= word.utf8.count
        }
        self.vocabulary = words
        self.recentText = Self.tail(recentText.trimmingCharacters(in: .whitespacesAndNewlines), bytes: 1600)
    }

    // Groq accepts 224 Whisper tokens. A conservative 200 UTF-8-byte budget
    // leaves room without bundling a tokenizer or truncating preferred spellings.
    var asrPrompt: String {
        var parts = language == "ko" ? ["한국어와 English가 섞인 문장."] : []
        let available = 200 - parts.joined(separator: "\n").utf8.count
        let wordBudget = recentText.isEmpty ? available - 1 : max(0, available - 65)
        var words: [String] = []
        var used = 0
        for word in vocabulary {
            let cost = word.utf8.count + (words.isEmpty ? 0 : 2)
            guard used + cost <= wordBudget else { continue }
            words.append(word); used += cost
        }
        if !words.isEmpty { parts.append(words.joined(separator: ", ")) }
        let remaining = 200 - parts.joined(separator: "\n").utf8.count - (parts.isEmpty ? 0 : 1)
        let recent = Self.tail(recentText, bytes: remaining)
        if !recent.isEmpty { parts.append(recent) }
        return parts.joined(separator: "\n")
    }

    static func tail(_ value: String, bytes limit: Int) -> String {
        var remaining = max(0, limit)
        var start = value.endIndex
        for character in value.reversed() {
            guard character.utf8.count <= remaining else { break }
            remaining -= character.utf8.count
            start = value.index(before: start)
        }
        return String(value[start...])
    }
}
