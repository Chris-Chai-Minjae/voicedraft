import Foundation

public struct ProtectedTokenGuardResult: Equatable, Sendable {
    public let passed: Bool
    public let fallbackReason: FallbackReason
    public let polarDiffDetected: Bool
    public let detailCode: String?

    public init(
        passed: Bool,
        fallbackReason: FallbackReason = .none,
        polarDiffDetected: Bool = false,
        detailCode: String? = nil
    ) {
        self.passed = passed
        self.fallbackReason = fallbackReason
        self.polarDiffDetected = polarDiffDetected
        self.detailCode = detailCode
    }
}

public enum KoreanRRNMasker {
    public struct Replacement: Equatable, Sendable {
        public let placeholder: String
        public let original: String

        public init(placeholder: String, original: String) {
            self.placeholder = placeholder
            self.original = original
        }
    }

    public struct MaskAnalysis: Equatable, Sendable {
        public let masked: String
        public let replacements: [Replacement]
        public let ambiguousMatches: [String]

        public init(masked: String, replacements: [Replacement], ambiguousMatches: [String] = []) {
            self.masked = masked
            self.replacements = replacements
            self.ambiguousMatches = ambiguousMatches
        }
    }

    private static let placeholderIndexRegex = try? NSRegularExpression(pattern: #"\[RRN_(\d+)\]"#, options: [])
    // Hyphen/dash separated RRN (6 digits + dash + [1-8] + 6 digits).
    private static let hyphenRRNRegex = try? NSRegularExpression(
        pattern: #"(?<![\d.,₩$€¥£])(\d{2})(\d{2})(\d{2})\s*[-‐‑‒–—]\s*([1-8]\d{6})(?!\d)"#,
        options: []
    )
    // Space-separated RRN (6 digits + horizontal whitespace + [1-8] + 6 digits).
    private static let spaceRRNRegex = try? NSRegularExpression(
        pattern: #"(?<![\d.,₩$€¥£])(\d{2})(\d{2})(\d{2})[ \t]+([1-8]\d{6})(?!\d)"#,
        options: []
    )
    // Compact unseparated 13-digit RRN (YYMMDD + [1-8] + 6 digits).
    private static let compactRRNRegex = try? NSRegularExpression(
        pattern: #"(?<![\d.,₩$€¥£])(\d{2})(\d{2})(\d{2})([1-8]\d{6})(?!\d)"#,
        options: []
    )
    // Ambiguous RRN-like inputs (dot/slash/underscore separator or out-of-range gender digit 0/9 after dash).
    private static let ambiguousRRNRegex = try? NSRegularExpression(
        pattern: #"(?<![\d.,₩$€¥£])(\d{2})(\d{2})(\d{2})(?:\s*[./_]\s*([1-8]\d{6})|\s*[-‐‑‒–—]\s*([09]\d{6}))(?!\d)"#,
        options: []
    )
    private static let trailingUnitOrDecimalRegex = try? NSRegularExpression(
        pattern: #"^(?:[.,]\d|\s*(?:(?:만|억|조|천|백)\s*원|달러|유로|위안|퍼센트|원|엔|개월|년|명|건|회|개|호|층|평|배|주|좌|대|권|장|통|병|박스)(?=$|[\s,.!?)\]\"'·:;]|은|는|이|가|을|를|의|에|에서|으로|로|도|만|까지|부터|과|와|랑|이랑|이나|나|씩|쯤|이상|이하|미만|초과|짜리|대|가량|정|넘|입|습|다)|\s*(?:%|kg|mg|km|cm|mm|ml|GB|MB|KB|TB|Hz|ms|g|m|L|초|분|시|일)(?![가-힣A-Za-z0-9]))"#,
        options: [.caseInsensitive]
    )
    private static let currencyPrefixRegex = try? NSRegularExpression(
        pattern: #"(?:[₩$€¥£]|(?<![A-Za-z])(?:KRW|USD|EUR|JPY))\s*$"#,
        options: [.caseInsensitive]
    )

    public static func mask(_ text: String) -> (masked: String, replacements: [Replacement]) {
        let analysis = analyzeAndMask(text)
        return (analysis.masked, analysis.replacements)
    }

    public static func analyzeAndMask(_ text: String) -> MaskAnalysis {
        (try? analyzeAndMaskImpl(text, redactFixedPlaceholder: false, checkCancellation: false))
            ?? MaskAnalysis(masked: text, replacements: [], ambiguousMatches: [])
    }

    static func analyzeAndMaskCancellable(_ text: String) throws -> MaskAnalysis {
        try analyzeAndMaskImpl(text, redactFixedPlaceholder: false, checkCancellation: true)
    }

    private static func analyzeAndMaskImpl(
        _ text: String,
        redactFixedPlaceholder: Bool,
        checkCancellation: Bool
    ) throws -> MaskAnalysis {
        guard !text.isEmpty else {
            return MaskAnalysis(masked: text, replacements: [], ambiguousMatches: [])
        }
        let nsText = text as NSString
        let totalLen = nsText.length
        let fullRange = NSRange(location: 0, length: totalLen)

        var usedPlaceholderIndices: Set<Int> = []
        if !redactFixedPlaceholder, let placeholderIndexRegex {
            let matches = placeholderIndexRegex.matches(in: text, options: [], range: fullRange)
            for (idxPos, match) in matches.enumerated() {
                if checkCancellation && (idxPos & 0xFF) == 0 {
                    try Task.checkCancellation()
                }
                if match.numberOfRanges > 1 {
                    let subRange = match.range(at: 1)
                    if subRange.location != NSNotFound, let idx = Int(nsText.substring(with: subRange)) {
                        usedPlaceholderIndices.insert(idx)
                    }
                }
            }
        }

        @inline(__always)
        func isValidCalendarDate(monthStr: String, dayStr: String) -> Bool {
            guard let m = Int(monthStr), let d = Int(dayStr), (1...12).contains(m) else { return false }
            let maxDays: [Int] = [0, 31, 29, 31, 30, 31, 30, 31, 31, 30, 31, 30, 31]
            return (1...maxDays[m]).contains(d)
        }

        @inline(__always)
        func hasNumericOrUnitSuffix(after nsRange: NSRange, in source: NSString) -> Bool {
            guard let trailingUnitOrDecimalRegex else { return false }
            let tailLocation = nsRange.location + nsRange.length
            guard tailLocation < source.length else { return false }
            let first = source.character(at: tailLocation)
            if first == 0x2E || first == 0x2C {
                if tailLocation + 1 < source.length {
                    let next = source.character(at: tailLocation + 1)
                    if next >= 0x30 && next <= 0x39 { return true }
                }
            } else {
                var idx = tailLocation
                while idx < source.length {
                    let ch = source.character(at: idx)
                    if ch != 0x20 && ch != 0x09 { break }
                    idx += 1
                }
                guard idx < source.length else { return false }
                let afterWS = source.character(at: idx)
                if afterWS >= 0x30 && afterWS <= 0x39 { return false }
            }
            let tailLen = min(32, source.length - tailLocation)
            let tailSlice = source.substring(with: NSRange(location: tailLocation, length: tailLen))
            let sliceRange = NSRange(location: 0, length: (tailSlice as NSString).length)
            return trailingUnitOrDecimalRegex.firstMatch(in: tailSlice, options: [], range: sliceRange) != nil
        }

        @inline(__always)
        func hasCurrencyPrefix(before nsRange: NSRange, in source: NSString) -> Bool {
            guard let currencyPrefixRegex, nsRange.location > 0 else { return false }
            var idx = nsRange.location - 1
            while idx >= 0 {
                let ch = source.character(at: idx)
                if ch != 0x20 && ch != 0x09 { break }
                idx -= 1
            }
            guard idx >= 0 else { return false }
            let beforeWS = source.character(at: idx)
            if beforeWS >= 0x30 && beforeWS <= 0x39 { return false }
            let prefixStart = max(0, nsRange.location - 8)
            let prefixSlice = source.substring(with: NSRange(location: prefixStart, length: nsRange.location - prefixStart))
            let sliceRange = NSRange(location: 0, length: (prefixSlice as NSString).length)
            return currencyPrefixRegex.firstMatch(in: prefixSlice, options: [], range: sliceRange) != nil
        }

        func mergeSortedNonOverlapping(_ existing: [NSRange], incoming: [NSRange]) -> [NSRange] {
            guard !incoming.isEmpty else { return existing }
            var merged: [NSRange] = []
            merged.reserveCapacity(existing.count + incoming.count)
            var i = 0
            var j = 0
            while i < existing.count && j < incoming.count {
                if existing[i].location < incoming[j].location {
                    merged.append(existing[i])
                    i += 1
                } else {
                    merged.append(incoming[j])
                    j += 1
                }
            }
            while i < existing.count {
                merged.append(existing[i])
                i += 1
            }
            while j < incoming.count {
                merged.append(incoming[j])
                j += 1
            }
            return merged
        }

        func collectSortedNonOverlapping(
            from regex: NSRegularExpression?,
            existingSorted: [NSRange]
        ) throws -> [NSRange] {
            guard let regex else { return existingSorted }
            let matches = regex.matches(in: text, options: [], range: fullRange)
            guard !matches.isEmpty else { return existingSorted }

            var accepted: [NSRange] = []
            accepted.reserveCapacity(min(matches.count, 64))
            var existingIdx = 0

            for (matchIdx, match) in matches.enumerated() {
                if checkCancellation && (matchIdx & 0xFF) == 0 {
                    try Task.checkCancellation()
                }
                let r = match.range
                let rEnd = r.location + r.length
                while existingIdx < existingSorted.count,
                      existingSorted[existingIdx].location + existingSorted[existingIdx].length <= r.location {
                    existingIdx += 1
                }
                if existingIdx < existingSorted.count, existingSorted[existingIdx].location < rEnd {
                    continue
                }
                guard match.numberOfRanges >= 5 else { continue }
                let mRange = match.range(at: 2)
                let dRange = match.range(at: 3)
                guard mRange.location != NSNotFound, dRange.location != NSNotFound,
                      isValidCalendarDate(monthStr: nsText.substring(with: mRange), dayStr: nsText.substring(with: dRange)) else {
                    continue
                }
                if hasNumericOrUnitSuffix(after: r, in: nsText) || hasCurrencyPrefix(before: r, in: nsText) {
                    continue
                }
                accepted.append(r)
            }
            return mergeSortedNonOverlapping(existingSorted, incoming: accepted)
        }

        var matchedRanges: [NSRange] = []
        matchedRanges = try collectSortedNonOverlapping(from: hyphenRRNRegex, existingSorted: matchedRanges)
        matchedRanges = try collectSortedNonOverlapping(from: spaceRRNRegex, existingSorted: matchedRanges)
        matchedRanges = try collectSortedNonOverlapping(from: compactRRNRegex, existingSorted: matchedRanges)

        var nextIndex = 1
        func allocatePlaceholder() -> String {
            if redactFixedPlaceholder {
                return "[RRN_REDACTED]"
            }
            while usedPlaceholderIndices.contains(nextIndex) {
                nextIndex += 1
            }
            let assigned = nextIndex
            usedPlaceholderIndices.insert(assigned)
            nextIndex += 1
            return "[RRN_\(assigned)]"
        }

        var replacements: [Replacement] = []
        let output: String
        if matchedRanges.isEmpty {
            output = text
        } else {
            replacements.reserveCapacity(matchedRanges.count)
            let mutable = NSMutableString(capacity: totalLen + matchedRanges.count * 6)
            var cursor = 0
            for (idxPos, range) in matchedRanges.enumerated() {
                if checkCancellation && (idxPos & 0xFF) == 0 {
                    try Task.checkCancellation()
                }
                if range.location > cursor {
                    mutable.append(nsText.substring(with: NSRange(location: cursor, length: range.location - cursor)))
                }
                let original = nsText.substring(with: range)
                let placeholder = allocatePlaceholder()
                mutable.append(placeholder)
                replacements.append(Replacement(placeholder: placeholder, original: original))
                cursor = range.location + range.length
            }
            if cursor < totalLen {
                mutable.append(nsText.substring(with: NSRange(location: cursor, length: totalLen - cursor)))
            }
            output = mutable as String
        }

        var ambiguous: [String] = []
        if let ambiguousRRNRegex {
            let nsOutput = output as NSString
            let outputFullRange = NSRange(location: 0, length: nsOutput.length)
            let ambMatches = ambiguousRRNRegex.matches(in: output, options: [], range: outputFullRange)
            for (idxPos, match) in ambMatches.enumerated() {
                if checkCancellation && (idxPos & 0xFF) == 0 {
                    try Task.checkCancellation()
                }
                guard match.numberOfRanges >= 4 else { continue }
                let mRange = match.range(at: 2)
                let dRange = match.range(at: 3)
                guard mRange.location != NSNotFound, dRange.location != NSNotFound,
                      isValidCalendarDate(monthStr: nsOutput.substring(with: mRange), dayStr: nsOutput.substring(with: dRange)) else {
                    continue
                }
                if hasNumericOrUnitSuffix(after: match.range, in: nsOutput) || hasCurrencyPrefix(before: match.range, in: nsOutput) {
                    continue
                }
                ambiguous.append(nsOutput.substring(with: match.range))
            }
        }

        return MaskAnalysis(masked: output, replacements: replacements, ambiguousMatches: ambiguous)
    }

    public static func redactAuxiliary(_ text: String) -> (redacted: String, originals: [String], ambiguousMatches: [String]) {
        (try? redactAuxiliaryCancellable(text, checkCancellation: false)) ?? (text, [], [])
    }

    static func redactAuxiliaryCancellable(
        _ text: String,
        checkCancellation: Bool = true
    ) throws -> (redacted: String, originals: [String], ambiguousMatches: [String]) {
        let analysis = try analyzeAndMaskImpl(text, redactFixedPlaceholder: true, checkCancellation: checkCancellation)
        return (analysis.masked, analysis.replacements.map(\.original), analysis.ambiguousMatches)
    }

    public static func restore(_ text: String, replacements: [Replacement]) -> String? {
        guard !replacements.isEmpty else { return text }

        if let placeholderIndexRegex {
            let nsText = text as NSString
            let expectedPlaceholders = replacements.map(\.placeholder)
            let expectedSet = Set(expectedPlaceholders)
            if expectedSet.count == replacements.count,
               replacements.allSatisfy({
                   let r = NSRange(location: 0, length: ($0.placeholder as NSString).length)
                   return placeholderIndexRegex.firstMatch(in: $0.placeholder, options: [], range: r)?.range == r
               }) {
                let matches = placeholderIndexRegex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
                var matchedSlots: [(range: NSRange, placeholder: String)] = []
                matchedSlots.reserveCapacity(replacements.count)
                for match in matches {
                    let ph = nsText.substring(with: match.range)
                    if expectedSet.contains(ph) {
                        matchedSlots.append((match.range, ph))
                    }
                }
                guard matchedSlots.count == replacements.count else { return nil }
                for idx in replacements.indices where matchedSlots[idx].placeholder != expectedPlaceholders[idx] {
                    return nil
                }
                let out = NSMutableString(capacity: nsText.length + replacements.count * 8)
                var cursor = 0
                for (idx, slot) in matchedSlots.enumerated() {
                    if slot.range.location > cursor {
                        out.append(nsText.substring(with: NSRange(location: cursor, length: slot.range.location - cursor)))
                    }
                    out.append(replacements[idx].original)
                    cursor = slot.range.location + slot.range.length
                }
                if cursor < nsText.length {
                    out.append(nsText.substring(with: NSRange(location: cursor, length: nsText.length - cursor)))
                }
                return out as String
            }
        }

        // Fallback for non-standard placeholders.
        for item in replacements {
            let first = text.range(of: item.placeholder)
            guard let first else { return nil }
            if text.range(of: item.placeholder, range: first.upperBound..<text.endIndex) != nil {
                return nil
            }
        }

        var slices: [String] = []
        slices.reserveCapacity(replacements.count * 2 + 1)
        var searchStart = text.startIndex
        for item in replacements {
            guard let foundRange = text.range(of: item.placeholder, range: searchStart..<text.endIndex) else {
                return nil
            }
            slices.append(String(text[searchStart..<foundRange.lowerBound]))
            slices.append(item.original)
            searchStart = foundRange.upperBound
        }
        slices.append(String(text[searchStart..<text.endIndex]))
        let restored = slices.joined()
        for item in replacements where restored.contains(item.placeholder) {
            return nil
        }
        return restored
    }
}

public enum ProtectedTokenGuard {
    private enum CanonicalToken: Equatable {
        case rrnPlaceholder(String)
        case url(String)
        case email(String)
        case path(String)
        case caseNumber(String)
        case statute(String)
        case date(Int, Int, Int)
        case quantity(Decimal, String)
        case codeIdentifier(String)
    }

    private struct MatchedSpan {
        let range: NSRange
        let token: CanonicalToken
        let rawText: String
    }

    // Legacy P0 regex retained for `extractProtectedTokens(from:)`.
    private static let legacyTokenRegex: NSRegularExpression? = {
        let pattern = [
            "https?://[^\\s\\)\\]>\"']+",
            "[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\\.[A-Za-z]{2,}",
            "/(?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+",
            "\\b(?:[A-Za-z]+_[A-Za-z0-9_]+|[a-z]+[A-Z][A-Za-z0-9]*|[A-Za-z]+[0-9][A-Za-z0-9._-]*)\\b",
            "\\d+(?:,\\d{3})*(?:\\.\\d+)?"
        ].joined(separator: "|")
        return try? NSRegularExpression(pattern: pattern, options: [])
    }()

    private static let rrnPlaceholderRegex = try? NSRegularExpression(pattern: #"\[RRN_\d+\]"#, options: [])
    private static let urlRegex = try? NSRegularExpression(pattern: #"https?://[^\s\)\]>\"']+"#, options: [])
    private static let emailRegex = try? NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, options: [])
    private static let pathRegex = try? NSRegularExpression(pattern: #"/(?:[A-Za-z0-9._-]+/)+[A-Za-z0-9._-]+"#, options: [])
    private static let caseNumberRegex = try? NSRegularExpression(pattern: #"\d{4}[가-힣]{1,3}\d+"#, options: [])
    private static let statuteRegex = try? NSRegularExpression(
        pattern: #"(?:([가-힣]+(?:법|령|규칙))\s*)?제\s*(\d+)\s*조(?:\s*의\s*(\d+))?(?:\s*,?\s*제\s*(\d+)\s*항)?(?:\s*,?\s*제\s*(\d+)\s*호)?"#,
        options: []
    )
    private static let koreanDateRegex = try? NSRegularExpression(
        pattern: #"(\d{4})\s*년\s*(\d{1,2})\s*월\s*(\d{1,2})\s*일"#,
        options: []
    )
    private static let numericDateRegex = try? NSRegularExpression(
        pattern: #"(?<!\d)(\d{4})[-./]\s*(\d{1,2})[-./]\s*(\d{1,2})\.?(?!\d)"#,
        options: []
    )
    private static let codeIdentifierRegex = try? NSRegularExpression(
        pattern: #"\b(?:[A-Za-z]+_[A-Za-z0-9_]+|[a-z]+[A-Z][A-Za-z0-9]*|[A-Za-z]+[0-9][A-Za-z0-9._-]*)\b"#,
        options: []
    )

    private static let unitPattern = "원|달러|유로|엔|퍼센트|%|시|분|초|년|개월|일|명|건|회|개|호|층|평|배|kg|km|cm|mm|ms|Hz|GB|MB|KB|m|s"
    private static let arabicQuantityRegex = try? NSRegularExpression(
        pattern: "(\\d+(?:,\\d{3})*(?:\\.\\d+)?)\\s*(조|억|만|천|백|십)?\\s*(\(unitPattern))?",
        options: []
    )
    private static let sinoQuantityWithScaleRegex = try? NSRegularExpression(
        pattern: "(?<![가-힣0-9])([영공일이삼사오육칠팔구십백천만억조]*[십백천만억조][영공일이삼사오육칠팔구십백천만억조]*)\\s*(\(unitPattern))?(?=$|[\\s,.!?\\)\\]\"'은는이가을를에서의로도만까지부터과와랑])",
        options: []
    )
    private static let sinoSingleDigitUnitRegex = try? NSRegularExpression(
        pattern: "(?<![가-힣0-9])([영공일이삼사오육칠팔구])\\s*(원|달러|유로|엔|퍼센트|%)(?=$|[\\s,.!?\\)\\]\"'은는이가을를에서의로도만까지부터과와랑])",
        options: []
    )
    private static let nativeHourCountRegex = try? NSRegularExpression(
        pattern: "(?<![가-힣])(열한|열두|한|두|세|네|다섯|여섯|일곱|여덟|아홉|열)\\s*(시|명|건|회|개|개월)(?=$|[\\s,.!?\\)\\]\"'은는이가을를에서의로도만까지부터과와랑])",
        options: []
    )

    private static let legalRoles = [
        "피고소인", "피고발인", "피신청인", "피청구인", "피항소인", "피상고인",
        "피보험자", "피상속인",
        "피고인", "피해자", "고소인", "고발인", "피의자", "가해자",
        "채권자", "채무자", "임대인", "임차인", "매도인", "매수인",
        "양도인", "양수인", "보증인", "수임인", "위임인", "도급인", "수급인", "발주자",
        "대리인", "참고인", "의뢰인", "상대방", "신청인", "청구인",
        "고용주", "근로자", "사용자", "당사자", "보험자", "송금인", "수취인",
        "소유자", "점유자", "상속인",
        "항소인", "상고인", "원고", "피고", "증인"
    ]

    private enum RoleCaseCategory: Equatable {
        case subject
        case dative
        case source
        case object
        case possessive
        case comitative
        case bare
    }

    private struct LegalRoleOccurrence: Equatable {
        let role: String
        let caseCategory: RoleCaseCategory
    }

    private static let roleParticlePattern = #"(께서는|께서|에게는|에게도|에게만|에게서|에게|한테서는|한테서|한테는|한테도|한테|께는|께도|께|로부터|으로부터|에서|에\s*의(?:해|하여|한)|에는|에도|에만|에(?![가-힣])|이랑|하고|은|는|이(?!다|라|면|고|며|니|었|였|지|자|든|나|네|군|야|요|입|습)|가|을|를|의|과|와|랑)"#

    private static let legalRoleRegex: NSRegularExpression? = {
        let joined = legalRoles.joined(separator: "|")
        return try? NSRegularExpression(
            pattern: "(?<![가-힣])(\(joined))(?:\\s*(?:[A-Z]|병|정)(?:\\s*(?:씨|님|측))?|\\s+[가-힣]{1,3}\\s*(?:씨|님|측)|\\s*(?:측|들|님|씨))?\(roleParticlePattern)?(?=$|[\\s,.!?\\)\\]\"'·:;]|(?=[가-힣]))",
            options: []
        )
    }()

    private static let contractPartyRegex: NSRegularExpression? = {
        try? NSRegularExpression(
            pattern: "(?<![가-힣])(갑|을)(?:\\s*(?:씨|님|측))?\(roleParticlePattern)(?=$|[\\s,.!?\\)\\]\"'·:;]|(?=[가-힣]))",
            options: []
        )
    }()

    private static let negationRegex: NSRegularExpression? = {
        let patterns = [
            #"(?<![괜점])않"#,
            #"지\s*못[하해했한할함]"#,
            #"지\s*(?:말[아라고며자았]|마(?:세|시|십|라|요))"#,
            #"(?:^|[\s,.!?])아(?:니다|니었|니라|닌|니지|니니|니며|니고|닙니다|니습니다|니에요|니예요|니야|니하|니합|니했|녔)"#,
            #"(?<![가-힣])없(?:다|었|는|음|으|고|며|습|겠|어|이|을|은|지|네|군)"#,
            #"(?<![가-힣])안(?:\s+[가-힣]|하|해|했|한|할|함|되|돼|됐)"#,
            #"(?:^|\s)못(?:\s+[가-힣]|하|해|했|한|할|함|되|돼|됐)"#
        ]
        return try? NSRegularExpression(pattern: patterns.joined(separator: "|"), options: [])
    }()

    private static let nonVerbGoNouns: Set<String> = [
        "원고", "피고", "선고", "신고", "참고", "보고", "광고", "재고", "최고", "비고",
        "공고", "사고", "창고", "금고", "권고", "경고", "해고", "항고", "상고", "예고",
        "부고", "회고", "수고", "중고"
    ]

    private static let clauseConnectiveRegex = try? NSRegularExpression(
        pattern: #"(?:지만|으나|는데도|는데|은데|으면서|면서|으며|거나|더라도|으므로|기에|고서|고도|하나|되나|하며|되며)(?:,\s*|\s+)|(?<![가-힣])(?:받|주|줬|내|냈|있|없|않|했|됐|하|되|오|왔|가|갔|보|봤|쓰|썼|사|샀|팔|열|닫|읽|듣|묻|믿|들|말|못하|아니)고(?:,\s*|\s+)|(?:^|\s)(?:그러나|하지만|반면에|반면|다만|대신|오히려|그리고)\s+|(?<!\d)[.!?;]+(?:\s+|$)|\n+"#,
        options: []
    )

    private static let futurePredicateRegex = try? NSRegularExpression(
        pattern: #"하기로\s*(?:하|해|했|한|할|합|되|됐|된|될|되어|돼)|겠(?:다|습니다|어요|어|죠|지요|음|고|으나|지만|는데|으며|으면서)|(?:으)?려(?:고)?\s*(?:한|합|하|해)|하고자\s*(?:한|합|하|해)"#,
        options: []
    )

    private static let prospectiveRegex = try? NSRegularExpression(
        pattern: #"([가-힣]+)\s*(?:예정|계획|방침|전망)(?:이다|입니다|이에요|예요|이며|이고|이므로|이지만|임|으로|이(?=$|[\s,.!?])|(?=$|[\s,.!?]))|([가-힣]+)\s*(?:것(?:이다|입니다|이에요|예요|이며|이고|으로|임|이(?=$|[\s,.!?]))|거(?:야|예요|에요|다|라|라고)|겁니다|걸요|셈(?:이다|입니다|임)?|터(?:이다|입니다)?)(?=$|[\s,.!?])|([가-힣]+)(?:게요|게|래요|래)(?=$|[\s,.!?])"#,
        options: []
    )

    private static let prospectiveCueRegex = try? NSRegularExpression(
        pattern: #"(?:^|\s)(?:예정|계획|추후|향후)(?:이|입니다|이다|이에요|예요|으로|임|\s|$|[,.!?])"#,
        options: []
    )

    private static let pastCompletedSuffixRegex = try? NSRegularExpression(
        pattern: #"([가-힣])(?:다|습니다|어요|어|죠|지요|네요|군요|음|고|으나|지만|는데|으며|으면서|으므로|는지|나요|더라도|기에|던)"#,
        options: []
    )

    private static let explicitCompletedLexicalRegex = try? NSRegularExpression(
        pattern: #"(?:완료(?:됨|된|했|하였|했음|임|입니다|이다|(?=$|[,.!?]))|지급됨|체결됨|제출됨|기지급|기완료|한\s*바\s*있)"#,
        options: []
    )

    private static let stancePairs: [(positive: String, negative: String)] = [
        ("유죄", "무죄"),
        ("인용", "기각"),
        ("인정", "부인"),
        ("인정", "불인정"),
        ("승소", "패소"),
        ("허용", "금지"),
        ("유효", "무효"),
        ("지급", "미지급"),
        ("이행", "미이행"),
        ("이행", "불이행"),
        ("납부", "미납"),
        ("동의", "거부"),
        ("제출", "미제출"),
        ("참석", "불참"),
        ("승인", "불승인"),
        ("허가", "불허가"),
        ("채택", "배척")
    ]
    private static let stanceTokens = Array(Set(stancePairs.flatMap { [$0.positive, $0.negative] } + ["각하", "철회"])).sorted { $0.count > $1.count }
    private static let stanceRegex: NSRegularExpression? = {
        let joined = stanceTokens.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
        return try? NSRegularExpression(pattern: "(?<![가-힣])(?:\(joined))", options: [])
    }()

    public static func extractProtectedTokens(from text: String) -> [String] {
        guard let regex = legacyTokenRegex, !text.isEmpty else { return [] }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: fullRange).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            let token = String(text[range])
            if token.first?.isNumber == true {
                return token.replacingOccurrences(of: ",", with: "")
            }
            return token
        }
    }

    public static func matchesCountAndOrder(raw: String, polished: String) -> Bool {
        validate(raw: raw, polished: polished).passed
    }

    public static func validate(
        raw: String,
        polished: String,
        mode: DictationMode = .natural,
        allowedVocabulary: [String] = []
    ) -> ProtectedTokenGuardResult {
        let rawSpans = extractCanonicalSpans(from: raw)
        let polishedSpans = extractCanonicalSpans(from: polished)

        let rawTokens = rawSpans.map(\.token)
        let filteredPolishedTokens = filterVocabularyAllowedTokens(
            polishedSpans: polishedSpans,
            rawText: raw,
            polishedText: polished,
            rawTokens: rawTokens,
            allowedVocabulary: allowedVocabulary
        )

        guard rawTokens == filteredPolishedTokens else {
            return ProtectedTokenGuardResult(
                passed: false,
                fallbackReason: .protectedTokenMismatch,
                polarDiffDetected: false,
                detailCode: "TOKEN_MISMATCH"
            )
        }

        if mode != .english {
            if extractLegalRoleCases(from: raw) != extractLegalRoleCases(from: polished) {
                return ProtectedTokenGuardResult(
                    passed: false,
                    fallbackReason: .polarityShiftDetected,
                    polarDiffDetected: true,
                    detailCode: "ROLE_POLARITY_SHIFT"
                )
            }
            if hasPolarityShift(raw: raw, polished: polished) {
                return ProtectedTokenGuardResult(
                    passed: false,
                    fallbackReason: .polarityShiftDetected,
                    polarDiffDetected: true,
                    detailCode: "NEGATION_POLARITY_SHIFT"
                )
            }
            if hasTenseShift(raw: raw, polished: polished) {
                return ProtectedTokenGuardResult(
                    passed: false,
                    fallbackReason: .polarityShiftDetected,
                    polarDiffDetected: true,
                    detailCode: "TENSE_SHIFT"
                )
            }
        }

        return ProtectedTokenGuardResult(passed: true)
    }

    // MARK: - Canonical Extraction

    private static func extractCanonicalSpans(from text: String) -> [MatchedSpan] {
        guard !text.isEmpty else { return [] }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var occupied: [NSRange] = []
        var spans: [MatchedSpan] = []

        func overlapsOccupied(_ candidate: NSRange) -> Bool {
            occupied.contains { NSIntersectionRange($0, candidate).length > 0 }
        }

        func claim(_ range: NSRange, token: CanonicalToken) {
            guard let swiftRange = Range(range, in: text) else { return }
            occupied.append(range)
            spans.append(MatchedSpan(range: range, token: token, rawText: String(text[swiftRange])))
        }

        // 1. RRN Placeholders
        if let rrnPlaceholderRegex {
            for match in rrnPlaceholderRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                if let swiftRange = Range(match.range, in: text) {
                    claim(match.range, token: .rrnPlaceholder(String(text[swiftRange])))
                }
            }
        }

        // 2. URLs
        if let urlRegex {
            for match in urlRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                if let swiftRange = Range(match.range, in: text) {
                    claim(match.range, token: .url(String(text[swiftRange])))
                }
            }
        }

        // 3. Emails
        if let emailRegex {
            for match in emailRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                if let swiftRange = Range(match.range, in: text) {
                    claim(match.range, token: .email(String(text[swiftRange]).lowercased()))
                }
            }
        }

        // 4. File Paths
        if let pathRegex {
            for match in pathRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                if let swiftRange = Range(match.range, in: text) {
                    claim(match.range, token: .path(String(text[swiftRange])))
                }
            }
        }

        // 5. Korean Legal Case Numbers (e.g. 2026고단1234)
        if let caseNumberRegex {
            for match in caseNumberRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                if let swiftRange = Range(match.range, in: text) {
                    claim(match.range, token: .caseNumber(String(text[swiftRange])))
                }
            }
        }

        // 6. Korean Statutes (e.g. 형법 제307조 제1항)
        if let statuteRegex {
            for match in statuteRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                let law = captureGroup(match, index: 1, in: text) ?? ""
                let article = captureGroup(match, index: 2, in: text) ?? ""
                let subArticle = captureGroup(match, index: 3, in: text)
                let paragraph = captureGroup(match, index: 4, in: text)
                let item = captureGroup(match, index: 5, in: text)
                var canonical = "\(law)제\(article)조"
                if let subArticle { canonical += "의\(subArticle)" }
                if let paragraph { canonical += "제\(paragraph)항" }
                if let item { canonical += "제\(item)호" }
                claim(match.range, token: .statute(canonical))
            }
        }

        // 7. Dates (Korean YYYY년 M월 D일 & Numeric YYYY-MM-DD / YYYY. M. D.)
        if let koreanDateRegex {
            for match in koreanDateRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                if let y = captureGroup(match, index: 1, in: text).flatMap(Int.init),
                   let m = captureGroup(match, index: 2, in: text).flatMap(Int.init),
                   let d = captureGroup(match, index: 3, in: text).flatMap(Int.init),
                   (1...12).contains(m), (1...31).contains(d) {
                    claim(match.range, token: .date(y, m, d))
                }
            }
        }
        if let numericDateRegex {
            for match in numericDateRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                if let y = captureGroup(match, index: 1, in: text).flatMap(Int.init),
                   let m = captureGroup(match, index: 2, in: text).flatMap(Int.init),
                   let d = captureGroup(match, index: 3, in: text).flatMap(Int.init),
                   (1...12).contains(m), (1...31).contains(d) {
                    claim(match.range, token: .date(y, m, d))
                }
            }
        }

        // 8. Code Identifiers (must precede bare Arabic numbers so Nova-3 / snake_case stay intact)
        if let codeIdentifierRegex {
            for match in codeIdentifierRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                if let swiftRange = Range(match.range, in: text) {
                    claim(match.range, token: .codeIdentifier(String(text[swiftRange])))
                }
            }
        }

        // 9. Arabic Quantities (with optional Korean scale + unit)
        if let arabicQuantityRegex {
            for match in arabicQuantityRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                guard let numString = captureGroup(match, index: 1, in: text)?
                    .replacingOccurrences(of: ",", with: ""),
                    let baseDecimal = Decimal(string: numString) else { continue }
                let scaleWord = captureGroup(match, index: 2, in: text)
                let rawUnit = captureGroup(match, index: 3, in: text)
                let multiplier = scaleMultiplier(for: scaleWord)
                let normalizedUnit = normalizeUnit(rawUnit)
                claim(match.range, token: .quantity(baseDecimal * multiplier, normalizedUnit))
            }
        }

        // 10. Sino-Korean Spoken Quantities with scale (e.g. "삼백만 원", "삼억 원", "십오 퍼센트")
        if let sinoQuantityWithScaleRegex {
            for match in sinoQuantityWithScaleRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                guard let numeralStr = captureGroup(match, index: 1, in: text),
                      let parsed = parseSinoKoreanNumber(numeralStr),
                      !isLikelyNonNumericSinoWord(numeralStr, rawUnit: captureGroup(match, index: 2, in: text)) else {
                    continue
                }
                let normalizedUnit = normalizeUnit(captureGroup(match, index: 2, in: text))
                claim(match.range, token: .quantity(parsed, normalizedUnit))
            }
        }

        // 11. Sino-Korean Single Digit + Explicit Currency/Percent ("오 원", "삼 퍼센트")
        if let sinoSingleDigitUnitRegex {
            for match in sinoSingleDigitUnitRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                guard let digitStr = captureGroup(match, index: 1, in: text),
                      let parsed = parseSinoKoreanNumber(digitStr) else { continue }
                let normalizedUnit = normalizeUnit(captureGroup(match, index: 2, in: text))
                claim(match.range, token: .quantity(parsed, normalizedUnit))
            }
        }

        // 12. Native Korean Hour/Count Numerals ("세 시", "두 명")
        if let nativeHourCountRegex {
            for match in nativeHourCountRegex.matches(in: text, options: [], range: fullRange) where !overlapsOccupied(match.range) {
                guard let nativeStr = captureGroup(match, index: 1, in: text),
                      let parsed = parseNativeKoreanNumber(nativeStr) else { continue }
                let normalizedUnit = normalizeUnit(captureGroup(match, index: 2, in: text))
                claim(match.range, token: .quantity(parsed, normalizedUnit))
            }
        }

        return spans.sorted { $0.range.location < $1.range.location }
    }

    private static func filterVocabularyAllowedTokens(
        polishedSpans: [MatchedSpan],
        rawText: String,
        polishedText: String,
        rawTokens: [CanonicalToken],
        allowedVocabulary: [String]
    ) -> [CanonicalToken] {
        let trimmedVocab = allowedVocabulary
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard !trimmedVocab.isEmpty else {
            return polishedSpans.map(\.token)
        }

        var exemptRanges: [NSRange] = []
        let loweredRaw = rawText.lowercased()
        let loweredPolished = polishedText.lowercased()

        for term in trimmedVocab {
            let loweredTerm = term.lowercased()
            // Only exempt vocabulary-introduced tokens when the exact vocabulary term was NOT already in rawText.
            guard !loweredRaw.contains(loweredTerm) else { continue }
            var searchStart = loweredPolished.startIndex
            while let range = loweredPolished.range(of: loweredTerm, range: searchStart..<loweredPolished.endIndex) {
                let nsRange = NSRange(range, in: polishedText)
                exemptRanges.append(nsRange)
                searchStart = range.upperBound
            }
        }

        var result: [CanonicalToken] = []
        result.reserveCapacity(polishedSpans.count)
        for span in polishedSpans {
            let insideVocabExpansion = exemptRanges.contains { NSIntersectionRange($0, span.range).length == span.range.length }
            if insideVocabExpansion {
                switch span.token {
                case .codeIdentifier, .quantity:
                    if !rawTokens.contains(span.token) {
                        continue
                    }
                default:
                    break
                }
            }
            result.append(span.token)
        }
        return result
    }

    private static func extractLegalRoleCases(from text: String) -> [LegalRoleOccurrence] {
        guard !text.isEmpty else { return [] }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var positioned: [(location: Int, occurrence: LegalRoleOccurrence)] = []
        var occupied: [NSRange] = []

        if let legalRoleRegex {
            for match in legalRoleRegex.matches(in: text, options: [], range: fullRange) {
                guard let role = captureGroup(match, index: 1, in: text) else { continue }
                let particle = captureGroup(match, index: 2, in: text) ?? ""
                let category = classifyParticle(particle)
                occupied.append(match.range)
                positioned.append((match.range.location, LegalRoleOccurrence(role: role, caseCategory: category)))
            }
        }
        if let contractPartyRegex {
            for match in contractPartyRegex.matches(in: text, options: [], range: fullRange) {
                guard !occupied.contains(where: { NSIntersectionRange($0, match.range).length > 0 }),
                      let role = captureGroup(match, index: 1, in: text) else {
                    continue
                }
                let particle = captureGroup(match, index: 2, in: text) ?? ""
                let category = classifyParticle(particle)
                positioned.append((match.range.location, LegalRoleOccurrence(role: role, caseCategory: category)))
            }
        }
        return positioned.sorted { $0.location < $1.location }.map(\.occurrence)
    }

    private static func classifyParticle(_ particle: String) -> RoleCaseCategory {
        let trimmed = particle.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("에") && trimmed.contains("의") {
            return .source
        }
        switch trimmed {
        case "께서는", "께서", "은", "는", "이", "가":
            return .subject
        case "에게서", "로부터", "으로부터", "한테서", "한테서는", "에서":
            return .source
        case "에게는", "에게도", "에게만", "에게", "한테는", "한테도", "한테", "께는", "께도", "께", "에는", "에도", "에만", "에":
            return .dative
        case "을", "를":
            return .object
        case "의":
            return .possessive
        case "이랑", "하고", "과", "와", "랑":
            return .comitative
        default:
            return .bare
        }
    }

    private static func hasPolarityShift(raw: String, polished: String) -> Bool {
        let rawNegCount = countMatches(negationRegex, in: raw)
        let polishedNegCount = countMatches(negationRegex, in: polished)
        if rawNegCount != polishedNegCount {
            return true
        }
        let rawStances = matchedStrings(stanceRegex, in: raw)
        let polishedStances = matchedStrings(stanceRegex, in: polished)
        if rawStances != polishedStances {
            return true
        }
        if rawNegCount > 0 {
            let rawClauses = splitClauses(raw)
            let polishedClauses = splitClauses(polished)
            if rawClauses.count >= 2 && rawClauses.count == polishedClauses.count {
                let rawVec = rawClauses.map { countMatches(negationRegex, in: $0) > 0 }
                let polVec = polishedClauses.map { countMatches(negationRegex, in: $0) > 0 }
                if rawVec != polVec {
                    return true
                }
            }
            let rawRoots = negatedPredicateAnchors(in: raw)
            let polRoots = negatedPredicateAnchors(in: polished)
            if !rawRoots.isEmpty && !polRoots.isEmpty {
                if rawClauses.count >= 2 || polishedClauses.count >= 2 {
                    if rawRoots != polRoots {
                        return true
                    }
                } else if rawRoots.isDisjoint(with: polRoots) {
                    return true
                }
            }
        }
        return false
    }

    private static func splitClauses(_ text: String) -> [String] {
        guard !text.isEmpty else { return [] }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var splitPoints: [NSRange] = []
        if let clauseConnectiveRegex {
            for match in clauseConnectiveRegex.matches(in: text, options: [], range: fullRange) {
                splitPoints.append(match.range)
            }
        }
        if let verbalGoRegex = try? NSRegularExpression(pattern: #"([가-힣]{2,})고(?:,\s*|\s+)"#, options: []) {
            for match in verbalGoRegex.matches(in: text, options: [], range: fullRange) {
                if let stem = captureGroup(match, index: 1, in: text) {
                    let word = stem + "고"
                    if !nonVerbGoNouns.contains(word) {
                        splitPoints.append(match.range)
                    }
                }
            }
        }
        splitPoints.sort { $0.location < $1.location }
        var mergedPoints: [NSRange] = []
        for point in splitPoints {
            if let last = mergedPoints.last, NSIntersectionRange(last, point).length > 0 {
                continue
            }
            mergedPoints.append(point)
        }
        var clauses: [String] = []
        var cursor = 0
        let nsText = text as NSString
        for point in mergedPoints {
            if point.location + point.length > cursor {
                let segment = nsText.substring(with: NSRange(location: cursor, length: point.location - cursor + point.length))
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if !segment.isEmpty {
                    clauses.append(segment)
                }
                cursor = point.location + point.length
            }
        }
        if cursor < nsText.length {
            let tail = nsText.substring(from: cursor).trimmingCharacters(in: .whitespacesAndNewlines)
            if !tail.isEmpty {
                clauses.append(tail)
            }
        }
        return clauses.isEmpty ? [text] : clauses
    }

    private static func negatedPredicateAnchors(in text: String) -> Set<String> {
        guard let negationRegex, !text.isEmpty else { return [] }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        var anchors: Set<String> = []

        func previousHangulWord(before idx: String.Index) -> (word: String, start: String.Index)? {
            var end = idx
            while end > text.startIndex {
                let prev = text.index(before: end)
                if text[prev].isWhitespace {
                    end = prev
                } else {
                    break
                }
            }
            var start = end
            while start > text.startIndex {
                let prev = text.index(before: start)
                if text[prev].isHangulLetter {
                    start = prev
                } else {
                    break
                }
            }
            guard start < end else { return nil }
            return (String(text[start..<end]), start)
        }

        func nextHangulWord(after idx: String.Index) -> String? {
            var start = idx
            while start < text.endIndex && text[start].isWhitespace {
                start = text.index(after: start)
            }
            var end = start
            while end < text.endIndex && text[end].isHangulLetter {
                end = text.index(after: end)
            }
            guard start < end else { return nil }
            return String(text[start..<end])
        }

        func normalizePredicateStem(_ rawWord: String) -> String {
            var w = rawWord
            for suffix in ["합니다", "했습니다", "합니까", "하였다", "하였습니다", "었다", "았다", "였다", "했다", "한다", "된다", "됐다", "되었다", "다", "습니다", "어요", "지는", "지도", "지만", "지"] where w.count > suffix.count && w.hasSuffix(suffix) {
                w.removeLast(suffix.count)
                break
            }
            for light in ["하", "해", "했", "되", "돼", "됐", "이", "가", "은", "는", "을", "를"] where w.count >= 2 && w.hasSuffix(light) {
                w.removeLast(light.count)
                break
            }
            if w.count == 1, let ch = w.first, let scalar = ch.unicodeScalars.first?.value,
               (0xAC00...0xD7A3).contains(scalar), (scalar - 0xAC00) % 28 == 20,
               let baseScalar = UnicodeScalar(scalar - 20) {
                w = String(Character(baseScalar))
            }
            return w.count >= 2 ? String(w.prefix(2)) : w
        }

        for match in negationRegex.matches(in: text, options: [], range: fullRange) {
            guard let range = Range(match.range, in: text) else { continue }
            let matched = String(text[range]).trimmingCharacters(in: .whitespacesAndNewlines)

            if matched.hasPrefix("않") || matched.hasPrefix("지") {
                let headIdx = range.lowerBound
                // Walk backwards to the stem directly attached to `-지 않` / `-지 못` / `-지 말`
                if matched.hasPrefix("않"), let prev = previousHangulWord(before: headIdx) {
                    var stem = prev.word
                    for suffix in ["지는", "지도", "지만", "지"] where stem.hasSuffix(suffix) {
                        stem.removeLast(suffix.count)
                        break
                    }
                    if stem.isEmpty || stem == "하" || stem == "되" || stem == "아니" {
                        if let noun = previousHangulWord(before: prev.start) {
                            let anchor = normalizePredicateStem(noun.word)
                            if !anchor.isEmpty { anchors.insert(anchor) }
                            continue
                        }
                    }
                    let anchor = normalizePredicateStem(stem)
                    if !anchor.isEmpty { anchors.insert(anchor) }
                } else {
                    // For `지 못...` / `지 말...`, range starts at `지`.
                    var stemStart = headIdx
                    while stemStart > text.startIndex {
                        let prev = text.index(before: stemStart)
                        if text[prev].isHangulLetter {
                            stemStart = prev
                        } else {
                            break
                        }
                    }
                    let attached = String(text[stemStart..<headIdx])
                    if attached.isEmpty || attached == "하" || attached == "되" {
                        if let noun = previousHangulWord(before: stemStart) {
                            let anchor = normalizePredicateStem(noun.word)
                            if !anchor.isEmpty { anchors.insert(anchor) }
                            continue
                        }
                    }
                    let anchor = normalizePredicateStem(attached)
                    if !anchor.isEmpty { anchors.insert(anchor) }
                }
            } else if matched.hasPrefix("안") || matched.hasPrefix("못") {
                var negCharIdx = range.lowerBound
                while negCharIdx < range.upperBound && text[negCharIdx].isWhitespace {
                    negCharIdx = text.index(after: negCharIdx)
                }
                let afterNegIdx = negCharIdx < range.upperBound ? text.index(after: negCharIdx) : range.upperBound
                let afterNeg = text[afterNegIdx...].trimmingCharacters(in: .whitespacesAndNewlines)
                let lightPrefix = afterNeg.first.map { "하해했한할함되돼됐".contains($0) } ?? false
                if lightPrefix, let noun = previousHangulWord(before: negCharIdx) {
                    let anchor = normalizePredicateStem(noun.word)
                    if !anchor.isEmpty { anchors.insert(anchor) }
                } else if let nextWord = nextHangulWord(after: afterNegIdx) {
                    let anchor = normalizePredicateStem(nextWord)
                    if !anchor.isEmpty { anchors.insert(anchor) }
                } else if let noun = previousHangulWord(before: negCharIdx) {
                    let anchor = normalizePredicateStem(noun.word)
                    if !anchor.isEmpty { anchors.insert(anchor) }
                }
            } else {
                // `없다` / `아니다`
                if let prev = previousHangulWord(before: range.lowerBound) {
                    let anchor = normalizePredicateStem(prev.word)
                    if !anchor.isEmpty { anchors.insert(anchor) }
                }
            }
        }
        return anchors
    }

    private enum ClauseTense: Equatable {
        case neutral
        case past
        case future
        case both
    }

    private static func hasTenseShift(raw: String, polished: String) -> Bool {
        let rawOverall = classifyTense(of: raw)
        let polishedOverall = classifyTense(of: polished)

        if (rawOverall == .past || rawOverall == .neutral) && (polishedOverall == .future || polishedOverall == .both) {
            return true
        }
        if rawOverall == .future && polishedOverall == .past {
            return true
        }
        if rawOverall == .past && polishedOverall == .neutral && countMatches(prospectiveCueRegex, in: polished) > 0 {
            return true
        }

        let rawClauses = splitClauses(raw)
        let polishedClauses = splitClauses(polished)
        if rawClauses.count == polishedClauses.count && rawClauses.count >= 2 {
            for (rawClause, polClause) in zip(rawClauses, polishedClauses) {
                let rt = classifyTense(of: rawClause)
                let pt = classifyTense(of: polClause)
                if ((rt == .past || rt == .neutral) && (pt == .future || pt == .both)) || (rt == .future && pt == .past) {
                    return true
                }
            }
        }
        return false
    }

    private static func classifyTense(of clause: String) -> ClauseTense {
        guard !clause.isEmpty else { return .neutral }
        var hasFuture = countMatches(futurePredicateRegex, in: clause) > 0 || countMatches(prospectiveCueRegex, in: clause) > 0
        var futureRanges: [NSRange] = []
        let fullRange = NSRange(clause.startIndex..<clause.endIndex, in: clause)
        if let futurePredicateRegex {
            for match in futurePredicateRegex.matches(in: clause, options: [], range: fullRange) {
                futureRanges.append(match.range)
            }
        }

        // Detect Hangul ㄹ-final (종성 8) prospective predicates like "지급할 예정입니다", "제출할 것입니다", "지급할 겁니다", "할게요".
        if let prospectiveRegex {
            for match in prospectiveRegex.matches(in: clause, options: [], range: fullRange) {
                let stem = captureGroup(match, index: 1, in: clause)
                    ?? captureGroup(match, index: 2, in: clause)
                    ?? captureGroup(match, index: 3, in: clause)
                    ?? ""
                if let last = stem.last, hasHangulJongseong(last, index: 8) {
                    hasFuture = true
                }
            }
        }

        var hasPast = countMatches(explicitCompletedLexicalRegex, in: clause) > 0
        if let pastCompletedSuffixRegex {
            for match in pastCompletedSuffixRegex.matches(in: clause, options: [], range: fullRange) {
                let insideFuture = futureRanges.contains { NSIntersectionRange($0, match.range).length > 0 }
                if insideFuture { continue }
                if let sylStr = captureGroup(match, index: 1, in: clause),
                   let ch = sylStr.first,
                   ch != "있", ch != "겠",
                   hasHangulJongseong(ch, index: 20) {
                    hasPast = true
                }
            }
        }

        switch (hasPast, hasFuture) {
        case (true, true): return .both
        case (true, false): return .past
        case (false, true): return .future
        case (false, false): return .neutral
        }
    }

    private static func hasHangulJongseong(_ ch: Character, index jongseongIndex: UInt32) -> Bool {
        guard let scalar = ch.unicodeScalars.first?.value,
              (0xAC00...0xD7A3).contains(scalar) else {
            return false
        }
        return (scalar - 0xAC00) % 28 == jongseongIndex
    }

    private static func countMatches(_ regex: NSRegularExpression?, in text: String) -> Int {
        guard let regex, !text.isEmpty else { return 0 }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.numberOfMatches(in: text, options: [], range: fullRange)
    }

    private static func matchedStrings(_ regex: NSRegularExpression?, in text: String) -> [String] {
        guard let regex, !text.isEmpty else { return [] }
        let fullRange = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: fullRange).compactMap { match in
            guard let range = Range(match.range, in: text) else { return nil }
            return String(text[range])
        }
    }

    private static func captureGroup(_ match: NSTextCheckingResult, index: Int, in text: String) -> String? {
        guard index < match.numberOfRanges else { return nil }
        let nsRange = match.range(at: index)
        guard nsRange.location != NSNotFound, let range = Range(nsRange, in: text) else {
            return nil
        }
        return String(text[range])
    }

    private static func scaleMultiplier(for scaleWord: String?) -> Decimal {
        switch scaleWord {
        case "십": return Decimal(10)
        case "백": return Decimal(100)
        case "천": return Decimal(1_000)
        case "만": return Decimal(10_000)
        case "억": return Decimal(100_000_000)
        case "조": return Decimal(1_000_000_000_000)
        default: return Decimal(1)
        }
    }

    private static func normalizeUnit(_ unit: String?) -> String {
        guard let unit else { return "" }
        if unit == "퍼센트" { return "%" }
        return unit
    }

    private static func isLikelyNonNumericSinoWord(_ numeral: String, rawUnit: String?) -> Bool {
        // Require either >= 2 characters or an explicit unit when only a scale syllable appears (avoids "만", "조", "백" alone).
        if numeral.count == 1 && rawUnit == nil {
            return true
        }
        return false
    }

    private static func parseSinoKoreanNumber(_ text: String) -> Decimal? {
        let digits: [Character: Int] = [
            "영": 0, "공": 0, "일": 1, "이": 2, "삼": 3, "사": 4,
            "오": 5, "육": 6, "칠": 7, "팔": 8, "구": 9
        ]
        let smallScales: [Character: Int] = ["십": 10, "백": 100, "천": 1_000]
        let bigScales: [Character: Decimal] = [
            "만": Decimal(10_000),
            "억": Decimal(100_000_000),
            "조": Decimal(1_000_000_000_000)
        ]

        var total = Decimal(0)
        var section = 0
        var current = 0

        for ch in text {
            if let d = digits[ch] {
                current = d
            } else if let scale = smallScales[ch] {
                section += (current == 0 ? 1 : current) * scale
                current = 0
            } else if let bigScale = bigScales[ch] {
                section += current
                let factor = section == 0 ? 1 : section
                total += Decimal(factor) * bigScale
                section = 0
                current = 0
            } else {
                return nil
            }
        }
        total += Decimal(section + current)
        return total
    }

    private static func parseNativeKoreanNumber(_ text: String) -> Decimal? {
        switch text {
        case "한": return Decimal(1)
        case "두": return Decimal(2)
        case "세": return Decimal(3)
        case "네": return Decimal(4)
        case "다섯": return Decimal(5)
        case "여섯": return Decimal(6)
        case "일곱": return Decimal(7)
        case "여덟": return Decimal(8)
        case "아홉": return Decimal(9)
        case "열": return Decimal(10)
        case "열한": return Decimal(11)
        case "열두": return Decimal(12)
        default: return nil
        }
    }
}

private extension Character {
    var isHangulLetter: Bool {
        unicodeScalars.contains { (0xAC00...0xD7A3).contains($0.value) }
    }
}
