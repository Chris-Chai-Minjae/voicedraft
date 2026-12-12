import Foundation
import VoiceDraftCore

public struct EditMonitorGuardMask: OptionSet, Hashable, Sendable {
    public let rawValue: Int

    public init(rawValue: Int) {
        self.rawValue = rawValue
    }

    public static let sameContextAndAllowedApp = EditMonitorGuardMask(rawValue: 1 << 0)
    public static let anchorsIntact = EditMonitorGuardMask(rawValue: 1 << 1)
    public static let singleContiguousReplacement = EditMonitorGuardMask(rawValue: 1 << 2)
    public static let noOutsideTyping = EditMonitorGuardMask(rawValue: 1 << 3)
    public static let imeCompositionFinished = EditMonitorGuardMask(rawValue: 1 << 4)
    public static let notFullDeleteMoveOrMultiCursor = EditMonitorGuardMask(rawValue: 1 << 5)
    public static let cleanPhraseBoundaryAndAlignment = EditMonitorGuardMask(rawValue: 1 << 6)
    public static let noSensitiveOrExcludedToken = EditMonitorGuardMask(rawValue: 1 << 7)

    public static let allPassed: EditMonitorGuardMask = [
        .sameContextAndAllowedApp,
        .anchorsIntact,
        .singleContiguousReplacement,
        .noOutsideTyping,
        .imeCompositionFinished,
        .notFullDeleteMoveOrMultiCursor,
        .cleanPhraseBoundaryAndAlignment,
        .noSensitiveOrExcludedToken
    ]
}

public struct EditMonitorEvaluation: Equatable, Sendable {
    public let guardMask: EditMonitorGuardMask
    public let rawSpan: String
    public let polishedSpan: String
    public let replacement: String

    public var allGuardsPassed: Bool {
        guardMask == .allPassed
    }
}

public struct EditMonitorConsentSnapshot: Equatable, Sendable {
    public let enabled: Bool
    public let confidentialLocalOnly: Bool
    public let allowedBundleIDs: Set<String>

    public init(enabled: Bool, confidentialLocalOnly: Bool, allowedBundleIDs: Set<String>) {
        self.enabled = enabled
        self.confidentialLocalOnly = confidentialLocalOnly
        self.allowedBundleIDs = allowedBundleIDs
    }
}

/// Captures device-local dictionary correction candidates within a bounded 5-second
/// post-insertion observation window, subject to 8 fail-closed safety guards.
/// Never triggers network requests and never modifies `DictionaryTerm` automatically.
@MainActor
public final class EditMonitor {
    public nonisolated static let observationWindowSeconds: Double = 5.0
    public nonisolated static let maxCandidateLength = 30
    public nonisolated static let minCandidateLength = 2
    public nonisolated static let maxCandidateWords = 3
    public nonisolated static let anchorLength = 24

    private let backend: any AXEditObservationBackend
    private let pollIntervalMs: Int
    private let windowSeconds: Double
    private let nowHostNs: @Sendable () -> UInt64
    private let sleepNanoseconds: @Sendable (UInt64) async throws -> Void
    private let consentProvider: (@MainActor () -> EditMonitorConsentSnapshot)?
    private let onCandidateCaptured: @MainActor (
        _ operationID: UUID,
        _ appBundleID: String,
        _ evaluation: EditMonitorEvaluation
    ) -> Void

    private var activeTask: Task<Void, Never>?
    private var activeToken: UUID?
    private var activeTargetSnapshot: AXTargetSnapshot?
    private var activeConsentSnapshot: EditMonitorConsentSnapshot?

    public init(
        backend: any AXEditObservationBackend,
        windowSeconds: Double = EditMonitor.observationWindowSeconds,
        pollIntervalMs: Int = 400,
        nowHostNs: @escaping @Sendable () -> UInt64 = { HostClock.nowNanoseconds() },
        sleepNanoseconds: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) },
        consentProvider: (@MainActor () -> EditMonitorConsentSnapshot)? = nil,
        onCandidateCaptured: @escaping @MainActor (
            _ operationID: UUID,
            _ appBundleID: String,
            _ evaluation: EditMonitorEvaluation
        ) -> Void
    ) {
        self.backend = backend
        self.windowSeconds = max(0.05, windowSeconds)
        self.pollIntervalMs = max(10, pollIntervalMs)
        self.nowHostNs = nowHostNs
        self.sleepNanoseconds = sleepNanoseconds
        self.consentProvider = consentProvider
        self.onCandidateCaptured = onCandidateCaptured
    }

    public func updateConsent(
        enabled: Bool,
        confidentialLocalOnly: Bool,
        allowedBundleIDs: Set<String>
    ) {
        let updated = EditMonitorConsentSnapshot(
            enabled: enabled,
            confidentialLocalOnly: confidentialLocalOnly,
            allowedBundleIDs: allowedBundleIDs
        )
        activeConsentSnapshot = updated
        if let activeTargetSnapshot,
           !Self.isConsentValid(updated, for: activeTargetSnapshot, observation: nil) {
            cancel()
        }
    }

    public func beginMonitoring(
        record: VerifiedInsertionRecord,
        rawTranscript: String,
        polishedText: String,
        confidentialLocalOnly: Bool,
        allowedBundleIDs: Set<String>
    ) {
        cancel()

        let initialConsent = consentProvider?() ?? EditMonitorConsentSnapshot(
            enabled: true,
            confidentialLocalOnly: confidentialLocalOnly,
            allowedBundleIDs: allowedBundleIDs
        )
        guard record.tier == .axDirect,
              let insertedRange = record.insertedRange,
              !record.insertedText.isEmpty,
              Self.isConsentValid(initialConsent, for: record.target, observation: nil) else {
            return
        }

        let windowNs = UInt64((windowSeconds * 1_000_000_000.0).rounded())
        let startHostNs = record.committedAtHostNs
        let deadlineHostNs = startHostNs > (UInt64.max - windowNs) ? UInt64.max : (startHostNs + windowNs)
        guard nowHostNs() < deadlineHostNs else {
            return
        }

        let monitorToken = UUID()
        activeToken = monitorToken
        activeTargetSnapshot = record.target
        activeConsentSnapshot = initialConsent
        let backend = self.backend
        let pollIntervalMs = self.pollIntervalMs
        let nowHostNs = self.nowHostNs
        let sleepNanoseconds = self.sleepNanoseconds

        activeTask = Task { @MainActor [weak self] in
            guard let self, self.activeToken == monitorToken else { return }
            guard self.liveConsentedSnapshot(for: record.target) != nil,
                  nowHostNs() < deadlineHostNs else {
                return
            }
            guard let baseline = await backend.observeEditSnapshot(for: record.target) else { return }
            let baselineTime = nowHostNs()
            guard !Task.isCancelled,
                  self.activeToken == monitorToken,
                  baselineTime < deadlineHostNs,
                  self.liveConsentedSnapshot(for: record.target, observation: baseline) != nil else {
                return
            }

            var latestSnapshot = baseline

            while !Task.isCancelled && self.activeToken == monitorToken {
                let currentNow = nowHostNs()
                if currentNow >= deadlineHostNs { break }
                let remainingNs = deadlineHostNs - currentNow
                let sleepDurationNs = min(remainingNs, UInt64(pollIntervalMs) * 1_000_000)
                do {
                    try await sleepNanoseconds(sleepDurationNs)
                } catch {
                    return
                }
                guard !Task.isCancelled,
                      self.activeToken == monitorToken,
                      self.liveConsentedSnapshot(for: record.target) != nil else {
                    return
                }
                if nowHostNs() > deadlineHostNs { break }
                guard let sample = await backend.observeEditSnapshot(for: record.target) else {
                    // Context or target no longer safe/valid; stop observing immediately.
                    return
                }
                let sampleTime = nowHostNs()
                guard !Task.isCancelled,
                      self.activeToken == monitorToken,
                      self.liveConsentedSnapshot(for: record.target, observation: sample) != nil else {
                    return
                }
                if sampleTime > deadlineHostNs {
                    // Discard AX snapshots arriving after the 5s insertion-anchored deadline.
                    break
                }
                latestSnapshot = sample
                if sampleTime >= deadlineHostNs {
                    break
                }
            }

            guard !Task.isCancelled,
                  self.activeToken == monitorToken,
                  let liveConsent = self.liveConsentedSnapshot(for: record.target, observation: latestSnapshot),
                  latestSnapshot.fullText != baseline.fullText else {
                return
            }

            let evaluation = Self.evaluateEdit(
                baseline: baseline,
                current: latestSnapshot,
                insertedRange: insertedRange,
                insertedText: record.insertedText,
                rawTranscript: rawTranscript,
                polishedText: polishedText,
                confidentialLocalOnly: liveConsent.confidentialLocalOnly,
                allowedBundleIDs: liveConsent.allowedBundleIDs,
                ancestorChain: record.target.ancestorChain
            )
            guard !Task.isCancelled,
                  self.activeToken == monitorToken,
                  self.liveConsentedSnapshot(for: record.target, observation: latestSnapshot) != nil,
                  evaluation.allGuardsPassed else {
                return
            }
            let bundleID = ProtectedAppRegistry.normalizedBundleID(latestSnapshot.bundleIdentifier ?? record.target.bundleIdentifier)
            self.onCandidateCaptured(record.operationID, bundleID, evaluation)
        }
    }

    public func cancel() {
        activeToken = nil
        activeTargetSnapshot = nil
        activeConsentSnapshot = nil
        activeTask?.cancel()
        activeTask = nil
    }

    private func liveConsentedSnapshot(
        for target: AXTargetSnapshot,
        observation: AXEditObservationSnapshot? = nil
    ) -> EditMonitorConsentSnapshot? {
        let consent = consentProvider?() ?? activeConsentSnapshot
        guard let consent, Self.isConsentValid(consent, for: target, observation: observation) else {
            return nil
        }
        return consent
    }

    private nonisolated static func isConsentValid(
        _ consent: EditMonitorConsentSnapshot,
        for target: AXTargetSnapshot,
        observation: AXEditObservationSnapshot?
    ) -> Bool {
        guard consent.enabled,
              !consent.confidentialLocalOnly,
              target.protectedReason == nil,
              !target.isSecure else {
            return false
        }
        if let observation {
            guard observation.pid == target.pid,
                  !observation.isSecure,
                  observation.protectedReason == nil,
                  ProtectedAppRegistry.allowsSurroundingContextRead(
                      bundleIdentifier: observation.bundleIdentifier,
                      optInBundleIDs: consent.allowedBundleIDs,
                      confidentialLocalOnly: consent.confidentialLocalOnly,
                      secureEventInputEnabled: observation.isSecure,
                      ancestorChain: target.ancestorChain
                  ) else {
                return false
            }
        }
        return ProtectedAppRegistry.allowsSurroundingContextRead(
            bundleIdentifier: target.bundleIdentifier,
            optInBundleIDs: consent.allowedBundleIDs,
            confidentialLocalOnly: consent.confidentialLocalOnly,
            secureEventInputEnabled: target.isSecure,
            ancestorChain: target.ancestorChain
        )
    }

    // MARK: - 8-Guard Pure Evaluation

    public nonisolated static func evaluateEdit(
        baseline: AXEditObservationSnapshot,
        current: AXEditObservationSnapshot,
        insertedRange: AXTextRange,
        insertedText: String,
        rawTranscript: String,
        polishedText: String,
        confidentialLocalOnly: Bool,
        allowedBundleIDs: Set<String>,
        ancestorChain: [AXNodeMetadata] = []
    ) -> EditMonitorEvaluation {
        var mask: EditMonitorGuardMask = []

        // Guard 1: Same app/window/document, editable, non-secure, not protected, opt-in allowlisted, not local-only.
        let contextAllowed = !confidentialLocalOnly
            && current.pid == baseline.pid
            && current.sameElement
            && current.sameWindow
            && baseline.sameElement
            && baseline.sameWindow
            && current.windowTitle == baseline.windowTitle
            && current.windowDocument == baseline.windowDocument
            && current.isEditable
            && !current.isSecure
            && !baseline.isSecure
            && current.protectedReason == nil
            && baseline.protectedReason == nil
            && ProtectedAppRegistry.allowsSurroundingContextRead(
                bundleIdentifier: current.bundleIdentifier,
                optInBundleIDs: allowedBundleIDs,
                confidentialLocalOnly: confidentialLocalOnly,
                secureEventInputEnabled: current.isSecure,
                ancestorChain: ancestorChain
            )
        if contextAllowed {
            mask.insert(.sameContextAndAllowedApp)
        }

        // Guard 5: IME composition must be finished.
        if !current.isIMEComposing {
            mask.insert(.imeCompositionFinished)
        }

        let nsBaseline = baseline.fullText as NSString
        let nsCurrent = current.fullText as NSString
        let prefixLen = insertedRange.location
        let insertedEnd = insertedRange.location + insertedRange.length

        guard insertedRange.location >= 0,
              insertedRange.length > 0,
              insertedEnd <= nsBaseline.length,
              nsBaseline.substring(with: NSRange(location: prefixLen, length: insertedRange.length)) == insertedText else {
            return EditMonitorEvaluation(guardMask: mask, rawSpan: "", polishedSpan: "", replacement: "")
        }

        let suffixLen = nsBaseline.length - insertedEnd
        let beforeFull = nsBaseline.substring(to: prefixLen)
        let afterFull = nsBaseline.substring(from: insertedEnd)

        let anchorBeforeLen = min(anchorLength, prefixLen)
        let anchorAfterLen = min(anchorLength, suffixLen)
        let expectedBeforeAnchor = (beforeFull as NSString).substring(from: prefixLen - anchorBeforeLen)
        let expectedAfterAnchor = (afterFull as NSString).substring(to: anchorAfterLen)

        // Guard 2 & Guard 4: Boundary anchors and full surrounding text integrity.
        var hasIntactAnchors = false
        var hasNoOutsideTyping = false
        if nsCurrent.length >= prefixLen + suffixLen {
            let curPrefix = nsCurrent.substring(to: prefixLen)
            let curSuffixStart = nsCurrent.length - suffixLen
            let curSuffix = nsCurrent.substring(from: curSuffixStart)

            let actualBeforeAnchor = prefixLen >= anchorBeforeLen
                ? (curPrefix as NSString).substring(from: prefixLen - anchorBeforeLen)
                : ""
            let actualAfterAnchor = suffixLen >= anchorAfterLen
                ? (curSuffix as NSString).substring(to: anchorAfterLen)
                : ""
            hasIntactAnchors = (actualBeforeAnchor == expectedBeforeAnchor) && (actualAfterAnchor == expectedAfterAnchor)
            hasNoOutsideTyping = (curPrefix == beforeFull) && (curSuffix == afterFull)
        } else if nsCurrent.length >= anchorBeforeLen + anchorAfterLen {
            let curHead = nsCurrent.substring(from: max(0, min(prefixLen, nsCurrent.length) - anchorBeforeLen))
            let curTail = nsCurrent.substring(from: max(0, nsCurrent.length - suffixLen))
            if curHead.hasPrefix(expectedBeforeAnchor) && curTail.hasPrefix(expectedAfterAnchor) {
                hasIntactAnchors = true
            }
        }
        if hasIntactAnchors {
            mask.insert(.anchorsIntact)
        }
        if hasNoOutsideTyping {
            mask.insert(.noOutsideTyping)
        }

        let editedSpanLength = nsCurrent.length - prefixLen - suffixLen
        guard nsCurrent.length >= prefixLen + suffixLen, editedSpanLength >= 0 else {
            return EditMonitorEvaluation(guardMask: mask, rawSpan: "", polishedSpan: "", replacement: "")
        }
        let editedSpanText = nsCurrent.substring(with: NSRange(location: prefixLen, length: editedSpanLength))

        // Guard 6: Reject full deletion, move outside span, or multi-cursor selections.
        let trimmedEditedSpan = editedSpanText.trimmingCharacters(in: .whitespacesAndNewlines)
        let movedOutsideSpan = trimmedEditedSpan.isEmpty && (beforeFull.contains(insertedText) || afterFull.contains(insertedText))
        let notFullDeleteOrMultiCursor = current.selectionCount <= 1
            && !trimmedEditedSpan.isEmpty
            && !movedOutsideSpan
            && editedSpanText != insertedText
        if notFullDeleteOrMultiCursor {
            mask.insert(.notFullDeleteMoveOrMultiCursor)
        }

        guard let diff = extractSingleContiguousPhrase(original: insertedText, edited: editedSpanText) else {
            return EditMonitorEvaluation(guardMask: mask, rawSpan: "", polishedSpan: "", replacement: "")
        }

        // Guard 3: Single contiguous edit region without multiple disjoint changed spans.
        if diff.isSingleContiguousSpan {
            mask.insert(.singleContiguousReplacement)
        }

        let alignedRawSpan = alignRawSpan(
            polishedSpan: diff.originalPhrase,
            insertedText: polishedText.isEmpty ? insertedText : polishedText,
            rawTranscript: rawTranscript
        )

        // Guard 7: Clean word/phrase boundaries, length 2...30 chars, <= 3 words, valid raw<->polished alignment.
        let validBoundariesAndLength = isCleanCandidatePhrase(diff.originalPhrase)
            && isCleanCandidatePhrase(diff.editedPhrase)
            && isCleanCandidatePhrase(alignedRawSpan)
            && diff.originalPhrase != diff.editedPhrase
        if validBoundariesAndLength {
            mask.insert(.cleanPhraseBoundaryAndAlignment)
        }

        // Guard 8: Exclude sensitive data, code identifiers, numbers/currency, URLs, paths, RRN, legal case/statutes.
        if !containsSensitiveOrExcludedToken(diff.originalPhrase),
           !containsSensitiveOrExcludedToken(diff.editedPhrase),
           !containsSensitiveOrExcludedToken(alignedRawSpan) {
            mask.insert(.noSensitiveOrExcludedToken)
        }

        return EditMonitorEvaluation(
            guardMask: mask,
            rawSpan: alignedRawSpan,
            polishedSpan: diff.originalPhrase,
            replacement: diff.editedPhrase
        )
    }

    // MARK: - Phrase Extraction & Raw Alignment

    private struct PhraseDiff {
        let originalPhrase: String
        let editedPhrase: String
        let isSingleContiguousSpan: Bool
    }

    private nonisolated static let boundaryDelimiters: Set<Character> = [
        " ", "\t", "\n", "\r",
        ".", ",", "!", "?", ";", ":", "'", "\"", "(", ")", "[", "]", "{", "}", "·", "“", "”", "‘", "’"
    ]

    private nonisolated static let trailingKoreanParticlePairs: [(String, String)] = [
        ("에서", "에서"), ("으로", "으로"), ("으로", "로"), ("로", "으로"),
        ("부터", "부터"), ("까지", "까지"), ("이랑", "이랑"), ("이랑", "랑"), ("랑", "이랑"),
        ("처럼", "처럼"), ("보다", "보다"),
        ("은", "은"), ("은", "는"), ("는", "은"), ("는", "는"),
        ("이", "이"), ("이", "가"), ("가", "이"), ("가", "가"),
        ("을", "을"), ("을", "를"), ("를", "을"), ("를", "를"),
        ("과", "과"), ("과", "와"), ("와", "과"), ("와", "와"),
        ("에", "에"), ("로", "로"), ("의", "의"), ("도", "도"), ("만", "만"), ("랑", "랑")
    ]

    private nonisolated static func extractSingleContiguousPhrase(original: String, edited: String) -> PhraseDiff? {
        guard original != edited else { return nil }
        let origChars = Array(original)
        let editChars = Array(edited)

        var prefixCount = 0
        while prefixCount < origChars.count && prefixCount < editChars.count && origChars[prefixCount] == editChars[prefixCount] {
            prefixCount += 1
        }

        var suffixCount = 0
        while suffixCount < (origChars.count - prefixCount)
            && suffixCount < (editChars.count - prefixCount)
            && origChars[origChars.count - 1 - suffixCount] == editChars[editChars.count - 1 - suffixCount] {
            suffixCount += 1
        }

        // Expand diff window outward to clean token boundaries.
        var origStart = prefixCount
        var editStart = prefixCount
        while origStart > 0 && !boundaryDelimiters.contains(origChars[origStart - 1]) {
            origStart -= 1
            editStart -= 1
        }

        var origEnd = origChars.count - suffixCount
        var editEnd = editChars.count - suffixCount
        while origEnd < origChars.count
            && editEnd < editChars.count
            && !boundaryDelimiters.contains(origChars[origEnd])
            && !boundaryDelimiters.contains(editChars[editEnd]) {
            origEnd += 1
            editEnd += 1
        }
        while origEnd < origChars.count && !boundaryDelimiters.contains(origChars[origEnd]) && suffixCount > 0 {
            if editEnd < editChars.count && !boundaryDelimiters.contains(editChars[editEnd]) {
                origEnd += 1
                editEnd += 1
            } else if editEnd < editChars.count && boundaryDelimiters.contains(editChars[editEnd]) {
                origEnd += 1
            } else {
                break
            }
        }
        while editEnd < editChars.count && !boundaryDelimiters.contains(editChars[editEnd]) && suffixCount > 0 {
            if origEnd < origChars.count && boundaryDelimiters.contains(origChars[origEnd]) {
                editEnd += 1
            } else {
                break
            }
        }

        guard origStart <= origEnd, editStart <= editEnd else { return nil }
        var origPhrase = String(origChars[origStart..<origEnd]).trimmingCharacters(in: .whitespacesAndNewlines)
        var editPhrase = String(editChars[editStart..<editEnd]).trimmingCharacters(in: .whitespacesAndNewlines)

        // Strip trailing Korean particle pairs when both stems stay meaningful (e.g., "지방법언에" -> "지방법원에", "그록으로" -> "Gemma로").
        for (origParticle, editParticle) in trailingKoreanParticlePairs {
            if origPhrase.hasSuffix(origParticle), editPhrase.hasSuffix(editParticle) {
                let oStem = String(origPhrase.dropLast(origParticle.count))
                let eStem = String(editPhrase.dropLast(editParticle.count))
                if oStem.count >= minCandidateLength && eStem.count >= minCandidateLength {
                    origPhrase = oStem
                    editPhrase = eStem
                    break
                }
            }
        }

        // Detect disjoint interior unchanged words (indicates multiple separate edits in the same insertion).
        let origWords = origPhrase.split(whereSeparator: \.isWhitespace).map(String.init)
        let editWords = editPhrase.split(whereSeparator: \.isWhitespace).map(String.init)
        var isSingle = true
        if origWords.count >= 3 && editWords.count >= 3 {
            let middleOrig = Set(origWords.dropFirst().dropLast())
            let middleEdit = Set(editWords.dropFirst().dropLast())
            if !middleOrig.intersection(middleEdit).isEmpty {
                isSingle = false
            }
        } else if origWords.count >= 2 && editWords.count >= 2 {
            // Also guard against shared middle punctuation/words across multi-token replacements like "A, B" -> "C, D".
            let commonMiddleTokens = Set(origWords).intersection(Set(editWords))
            if commonMiddleTokens.contains(where: { $0.count >= 2 }) && origWords.first != editWords.first && origWords.last != editWords.last {
                isSingle = false
            }
        }

        return PhraseDiff(
            originalPhrase: origPhrase,
            editedPhrase: editPhrase,
            isSingleContiguousSpan: isSingle
        )
    }

    nonisolated static func alignRawSpan(polishedSpan: String, insertedText: String, rawTranscript: String) -> String {
        let trimmedPolished = polishedSpan.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedRaw = rawTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedPolished.isEmpty else { return "" }
        guard !trimmedRaw.isEmpty, trimmedRaw != insertedText.trimmingCharacters(in: .whitespacesAndNewlines) else {
            return trimmedPolished
        }
        if trimmedRaw.contains(trimmedPolished) {
            return trimmedPolished
        }

        // Match ignoring whitespace first (common when LLM inserts spacing into STT output, e.g. "보이스드래프트" vs "보이스 드래프트").
        let compactPolished = trimmedPolished.filter { !$0.isWhitespace }
        let rawTokens = trimmedRaw.split(whereSeparator: \.isWhitespace).map(String.init)
        if !compactPolished.isEmpty {
            for start in rawTokens.indices {
                var joined = ""
                for end in start..<min(rawTokens.count, start + maxCandidateWords) {
                    joined += rawTokens[end]
                    if joined.localizedCaseInsensitiveCompare(compactPolished) == .orderedSame {
                        return rawTokens[start...end].joined(separator: " ")
                    }
                    if joined.count > compactPolished.count + 8 { break }
                }
            }
        }

        // Fallback: n-gram dice/edit similarity search over raw transcript tokens (1..3 words).
        var bestSpan = trimmedPolished
        var bestScore = 0.0
        for start in rawTokens.indices {
            for length in 1...maxCandidateWords where start + length <= rawTokens.count {
                let candidate = rawTokens[start..<(start + length)].joined(separator: " ")
                let score = bigramDiceSimilarity(trimmedPolished.filter { !$0.isWhitespace }, candidate.filter { !$0.isWhitespace })
                if score > bestScore {
                    bestScore = score
                    bestSpan = candidate
                }
            }
        }
        return bestScore >= 0.45 ? bestSpan : trimmedPolished
    }

    private nonisolated static func bigramDiceSimilarity(_ lhs: String, _ rhs: String) -> Double {
        let a = Array(lhs.lowercased())
        let b = Array(rhs.lowercased())
        guard a.count >= 2 && b.count >= 2 else { return lhs.lowercased() == rhs.lowercased() ? 1.0 : 0.0 }
        var aBigrams: [String: Int] = [:]
        for i in 0..<(a.count - 1) {
            let pair = String([a[i], a[i + 1]])
            aBigrams[pair, default: 0] += 1
        }
        var overlap = 0
        var bTotal = 0
        for i in 0..<(b.count - 1) {
            let pair = String([b[i], b[i + 1]])
            bTotal += 1
            if let remaining = aBigrams[pair], remaining > 0 {
                overlap += 1
                aBigrams[pair] = remaining - 1
            }
        }
        let aTotal = a.count - 1
        guard aTotal + bTotal > 0 else { return 0 }
        return Double(2 * overlap) / Double(aTotal + bTotal)
    }

    private nonisolated static func isCleanCandidatePhrase(_ phrase: String) -> Bool {
        let trimmed = phrase.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= minCandidateLength, trimmed.count <= maxCandidateLength else {
            return false
        }
        let words = trimmed.split(whereSeparator: \.isWhitespace)
        guard (1...maxCandidateWords).contains(words.count) else {
            return false
        }
        return trimmed.contains { $0.isLetter }
    }

    // MARK: - Guard 8 Sensitive / Excluded Token Regexes

    private nonisolated static let urlRegex = try? NSRegularExpression(pattern: #"(?i)(?:https?://|www\.|[a-z0-9-]+\.[a-z]{2,}(?:/|\b)|://)"#, options: [])
    private nonisolated static let emailRegex = try? NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#, options: [])
    private nonisolated static let filePathRegex = try? NSRegularExpression(pattern: #"(?:^(?:~|/|\./|\.\./)|[A-Za-z0-9._-]+/[A-Za-z0-9._-]+|\\)"#, options: [])
    private nonisolated static let codeIdentifierRegex = try? NSRegularExpression(pattern: #"(?:\b[a-z]+[A-Z][A-Za-z0-9]*\b|\b[A-Za-z0-9]+_[A-Za-z0-9_]+\b|\(\)|::|->|=>|[{}\[\]])"#, options: [])
    private nonisolated static let secretPatternRegex = try? NSRegularExpression(pattern: #"(?i)(?:^(?:sk_|sk-|gsk_|pk_|ghp_|glpat-|xox[a-z]-|akia)|bearer\s|password|passwd|api[_-]?key|secret|비밀번호|패스워드)"#, options: [])
    private nonisolated static let numberOrCurrencyRegex = try? NSRegularExpression(pattern: #"(?:[₩$€¥£%]|\d)"#, options: [])
    private nonisolated static let caseNumberRegex = try? NSRegularExpression(pattern: #"\d{4}[가-힣]{1,3}\d+"#, options: [])
    private nonisolated static let statuteRegex = try? NSRegularExpression(pattern: #"제\s*\d+\s*조"#, options: [])

    nonisolated static func containsSensitiveOrExcludedToken(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }

        let rrnAnalysis = KoreanRRNMasker.analyzeAndMask(trimmed)
        if !rrnAnalysis.replacements.isEmpty || !rrnAnalysis.ambiguousMatches.isEmpty {
            return true
        }

        let range = NSRange(trimmed.startIndex..<trimmed.endIndex, in: trimmed)
        let checks = [
            urlRegex,
            emailRegex,
            filePathRegex,
            codeIdentifierRegex,
            secretPatternRegex,
            numberOrCurrencyRegex,
            caseNumberRegex,
            statuteRegex
        ]
        for regex in checks {
            if let regex, regex.firstMatch(in: trimmed, options: [], range: range) != nil {
                return true
            }
        }
        return false
    }
}
