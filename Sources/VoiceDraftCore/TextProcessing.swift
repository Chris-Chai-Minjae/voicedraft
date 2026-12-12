import Foundation

public enum TextProcessing {
    public static func applyingDictionary(_ text: String, terms: [DictionaryTerm]) -> String {
        // Longest terms first; never recursively replace a produced replacement.
        let active = terms.filter { !$0.term.isEmpty && !$0.replacement.isEmpty }.sorted { $0.term.count > $1.term.count }
        guard !active.isEmpty else { return text }
        let pattern = active.map { NSRegularExpression.escapedPattern(for: $0.term) }.joined(separator: "|")
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let replacements = Dictionary(active.map { ($0.term, $0.replacement) }, uniquingKeysWith: { first, _ in first })
        var result = text
        for match in regex.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
            guard let originalRange = Range(match.range, in: text), let resultRange = Range(match.range, in: result),
                  let replacement = replacements[String(text[originalRange])] else { continue }
            result.replaceSubrange(resultRange, with: replacement)
        }
        return result
    }
    public static func chunks(_ text: String, maxCharacters: Int = 12_000) -> [String] {
        guard maxCharacters > 0 else { return [] }
        var result: [String] = [], cursor = text.startIndex
        while cursor < text.endIndex {
            let end = text.index(cursor, offsetBy: maxCharacters, limitedBy: text.endIndex) ?? text.endIndex
            result.append(String(text[cursor..<end])); cursor = end
        }
        return result
    }
    public static func correction(original: String, edited: String) -> DictionaryTerm? {
        guard original != edited, original.count <= 10000, edited.count <= 10000 else { return nil }
        let before = Array(original), after = Array(edited)
        var first = 0
        while first < min(before.count, after.count) && before[first] == after[first] { first += 1 }
        var tail = 0
        while tail < min(before.count, after.count) - first && before[before.count - 1 - tail] == after[after.count - 1 - tail] { tail += 1 }
        guard first < before.count - tail, first < after.count - tail else { return nil }
        var start = first, oldEnd = before.count - tail, newEnd = after.count - tail
        while start > 0 && !before[start - 1].isWhitespace { start -= 1 }
        while oldEnd < before.count && !before[oldEnd].isWhitespace { oldEnd += 1 }
        while newEnd < after.count && !after[newEnd].isWhitespace { newEnd += 1 }
        let old = String(before[start..<oldEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        let new = String(after[start..<newEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard old.count >= 2, new.count >= 2, old.count <= 30, new.count <= 30,
              old.split(separator: " ").count <= 3, new.split(separator: " ").count <= 3 else { return nil }
        return DictionaryTerm(term: old, replacement: new)
    }
    public static func context(_ document: LibraryDocument, question: String, maxCharacters: Int = 24_000) -> String {
        guard maxCharacters > 0 else { return "" }
        let full = DocumentExporter.text(document, format: .markdown)
        if full.count <= maxCharacters { return full }
        let terms = question.lowercased().split(whereSeparator: { $0.isWhitespace || $0.isPunctuation }).map(String.init)
        let lines = document.segments.isEmpty ? chunks(document.original, maxCharacters: 1000)
            : document.segments.map { "[\(DocumentExporter.timestamp($0.start))] \($0.text)" }
        var ranked: [(Int, Int)] = []
        for (index, line) in lines.enumerated() {
            let lower = line.lowercased()
            let score = terms.filter { lower.contains($0) }.count
            ranked.append((index, score))
        }
        ranked.sort { $0.1 == $1.1 ? $0.0 < $1.0 : $0.1 > $1.1 }
        var selected: Set<Int> = [], count = 0
        for (index, _) in ranked where count < maxCharacters / 2 {
            for nearby in max(0, index - 1)...min(lines.count - 1, index + 1) where !selected.contains(nearby) {
                selected.insert(nearby); count += lines[nearby].count
            }
        }
        return "이 문서는 길어 요약과 검색된 발췌만 제공합니다. 없는 내용은 알 수 없다고 답하세요.\n"
            + String(document.summary.prefix(maxCharacters / 3)) + "\n"
            + selected.sorted().map { lines[$0] }.joined(separator: "\n")
    }
}
