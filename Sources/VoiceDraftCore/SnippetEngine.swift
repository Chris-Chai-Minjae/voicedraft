import Foundation

public struct SnippetMatch: Equatable, Sendable {
    public let rule: SnippetRule
    public let expandedText: String

    public init(rule: SnippetRule, expandedText: String) {
        self.rule = rule
        self.expandedText = expandedText
    }
}

public enum SnippetEngine {
    private static let trailingPunctuation = CharacterSet(charactersIn: ".,?!。，？！…;:")

    /// Normalizes a standalone snippet trigger or utterance by trimming outer whitespace,
    /// stripping trailing punctuation marks, collapsing internal whitespace runs, and folding ASCII case.
    public static func normalize(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        while let last = s.unicodeScalars.last,
              trailingPunctuation.contains(last) || CharacterSet.whitespacesAndNewlines.contains(last) {
            s.unicodeScalars.removeLast()
        }
        let collapsed = s
            .split(whereSeparator: { $0.isWhitespace })
            .map(String.init)
            .joined(separator: " ")
        return collapsed.lowercased()
    }

    /// Matches ONLY complete standalone utterances against enabled SnippetRules.
    /// Never matches substrings inside longer sentences and never expands recursively.
    public static func match(_ utterance: String, rules: [SnippetRule]) -> SnippetMatch? {
        let normalizedInput = normalize(utterance)
        guard !normalizedInput.isEmpty else { return nil }

        let matches = rules.filter { rule in
            guard rule.enabled,
                  !rule.expansion.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                return false
            }
            let key = rule.normalizedTrigger.isEmpty ? normalize(rule.trigger) : normalize(rule.normalizedTrigger)
            return !key.isEmpty && key == normalizedInput
        }

        guard let selected = matches.max(by: { lhs, rhs in
            if lhs.trigger.count != rhs.trigger.count {
                return lhs.trigger.count < rhs.trigger.count
            }
            if lhs.updatedAt != rhs.updatedAt {
                return lhs.updatedAt < rhs.updatedAt
            }
            return lhs.id.uuidString < rhs.id.uuidString
        }) else {
            return nil
        }

        return SnippetMatch(rule: selected, expandedText: selected.expansion)
    }
}
