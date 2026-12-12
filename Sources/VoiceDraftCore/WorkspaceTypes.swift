import Foundation

public protocol LibraryRecord: Codable, Identifiable, Equatable, Sendable where ID == UUID {
    var id: UUID { get }
    var updatedAt: Date { get set }
}

public enum DocumentKind: String, Codable, CaseIterable, Sendable {
    case dictation, meeting, translation, assistant
    public var title: String {
        switch self { case .dictation: "받아쓰기"; case .meeting: "회의 노트"; case .translation: "실시간 번역"; case .assistant: "화면 도우미" }
    }
}

public enum DocumentStatus: String, Codable, CaseIterable, Sendable {
    case completed
    case error
    case cancelled
    case uploadFailed = "upload_failed"
}

public enum DictionarySource: String, Codable, Sendable {
    case user, auto
}

public enum CandidateStatus: String, Codable, CaseIterable, Sendable {
    case accumulating
    case readyForReview = "ready_for_review"
    case approved
    case dismissed
}

public enum StylePreset: String, Codable, CaseIterable, Sendable {
    case conciseDirect = "concise_direct"
    case casualWithEmoji = "casual_with_emoji"
    case formalBusiness = "formal_business"
    case warmSupportive = "warm_supportive"
    case bilingualMixed = "bilingual_mixed"
    case custom = "custom"
}

public enum RetentionWindow: String, Codable, CaseIterable, Sendable {
    case never
    case hours24 = "24h"
    case days7 = "7d"
    case days30 = "30d"
    case days90 = "90d"
    case days365 = "365d"
    case forever
}

public enum CommandExecutionMode: String, Codable, CaseIterable, Sendable {
    case mode1Selection = "mode1_selection"
    case mode2VoicePlusSelection = "mode2_voice_plus_selection"
}

public enum CommandOutputTarget: String, Codable, CaseIterable, Sendable {
    case autoInsertOrPopup = "auto_insert_or_popup"
    case forceResultPopup = "force_result_popup"
}

public struct TranscriptSegment: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var start: Double
    public var end: Double
    public var text: String
    public var translation: String
    public var speaker: String
    public var source: String
    public var transcriptionPart: UUID?
    public init(id: UUID = UUID(), start: Double, end: Double, text: String,
                translation: String = "", speaker: String = "", source: String = "", transcriptionPart: UUID? = nil) {
        self.id = id; self.start = start; self.end = end; self.text = text
        self.translation = translation; self.speaker = speaker; self.source = source; self.transcriptionPart = transcriptionPart
    }
}

public struct AudioPart: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var asset: String
    public var offset: Double
    public var duration: Double
    public var source: String
    public var transcribed: Bool
    public var error: String?
    public var master: Bool
    public init(asset: String, offset: Double = 0, duration: Double = 0, source: String = "",
                transcribed: Bool = false, error: String? = nil, master: Bool = false) {
        id = UUID(); self.asset = asset; self.offset = offset; self.duration = duration
        self.source = source; self.transcribed = transcribed; self.error = error; self.master = master
    }
}

public struct ChatMessage: Codable, Equatable, Identifiable, Sendable {
    public var id: UUID
    public var role: String
    public var text: String
    public var createdAt: Date
    public init(role: String, text: String) { id = UUID(); self.role = role; self.text = text; createdAt = Date() }
}

public struct LibraryDocument: LibraryRecord {
    public var id: UUID
    public var updatedAt: Date
    public var createdAt: Date
    public var kind: DocumentKind
    public var title: String
    public var original: String
    public var result: String
    public var summary: String
    public var segments: [TranscriptSegment]
    public var audio: [AudioPart]
    public var attachments: [String]
    public var speakerNames: [String: String]
    public var chat: [ChatMessage]
    public var language: String
    public var translationTarget: String
    public var pinned: Bool
    public var appBundleID: String
    public var appName: String
    public var wordCount: Int
    public var characterCount: Int
    public var sttProvider: String {
        didSet { if sttProvider != oldValue { cloudReleaseGranted = false } }
    }
    public var llmProvider: String
    public var status: DocumentStatus
    public var confidentialLocalOnly: Bool {
        didSet { if confidentialLocalOnly { cloudReleaseGranted = false } }
    }

    // A missing flag or a legacy false value is not explicit consent for local STT.
    private var cloudReleaseGranted = false
    public var requiresLocalOnly: Bool {
        confidentialLocalOnly || (!cloudReleaseGranted && STTProviderID(rawValue: sttProvider)?.isLocalProvider == true)
    }

    public mutating func setLocalOnlyFromUser(_ enabled: Bool) {
        confidentialLocalOnly = enabled
        cloudReleaseGranted = !enabled
    }
    public var lastOperationID: UUID?

    public init(
        kind: DocumentKind,
        title: String,
        original: String = "",
        result: String = "",
        appBundleID: String = "",
        appName: String = "",
        wordCount: Int = 0,
        characterCount: Int = 0,
        sttProvider: String = "",
        llmProvider: String = "",
        status: DocumentStatus = .completed,
        confidentialLocalOnly: Bool = false,
        lastOperationID: UUID? = nil
    ) {
        id = UUID(); updatedAt = Date(); createdAt = updatedAt; self.kind = kind; self.title = title
        self.original = original; self.result = result; summary = ""; segments = []; audio = []; attachments = []; speakerNames = [:]
        chat = []; language = "ko"; translationTarget = "한국어"; pinned = false
        self.appBundleID = appBundleID
        self.appName = appName
        self.wordCount = wordCount
        self.characterCount = characterCount
        self.sttProvider = sttProvider
        self.llmProvider = llmProvider
        self.status = status
        self.confidentialLocalOnly = confidentialLocalOnly
        self.lastOperationID = lastOperationID
    }

    public mutating func replaceTranscript(_ text: String) {
        if original != text && transcript != text { segments = [] } // Arbitrary text edits invalidate timestamp alignment.
        original = text
    }

    private enum CodingKeys: String, CodingKey {
        case id, updatedAt, createdAt, kind, title, original, result, summary, segments, audio, attachments, speakerNames, chat, language, translationTarget, pinned
        case appBundleID, appName, wordCount, characterCount, sttProvider, llmProvider, status, confidentialLocalOnly, cloudReleaseGranted, lastOperationID
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(UUID.self, forKey: .id); updatedAt = try value.decode(Date.self, forKey: .updatedAt)
        createdAt = try value.decode(Date.self, forKey: .createdAt); kind = try value.decode(DocumentKind.self, forKey: .kind)
        title = try value.decode(String.self, forKey: .title); original = try value.decode(String.self, forKey: .original)
        result = try value.decode(String.self, forKey: .result); summary = try value.decodeIfPresent(String.self, forKey: .summary) ?? ""
        segments = try value.decodeIfPresent([TranscriptSegment].self, forKey: .segments) ?? []
        audio = try value.decodeIfPresent([AudioPart].self, forKey: .audio) ?? []
        attachments = try value.decodeIfPresent([String].self, forKey: .attachments) ?? []
        speakerNames = try value.decodeIfPresent([String: String].self, forKey: .speakerNames) ?? [:]
        chat = try value.decodeIfPresent([ChatMessage].self, forKey: .chat) ?? []
        language = try value.decodeIfPresent(String.self, forKey: .language) ?? "ko"
        translationTarget = try value.decodeIfPresent(String.self, forKey: .translationTarget) ?? "한국어"
        pinned = try value.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        appBundleID = try value.decodeIfPresent(String.self, forKey: .appBundleID) ?? ""
        appName = try value.decodeIfPresent(String.self, forKey: .appName) ?? ""
        wordCount = try value.decodeIfPresent(Int.self, forKey: .wordCount) ?? 0
        characterCount = try value.decodeIfPresent(Int.self, forKey: .characterCount) ?? 0
        sttProvider = try value.decodeIfPresent(String.self, forKey: .sttProvider) ?? ""
        llmProvider = try value.decodeIfPresent(String.self, forKey: .llmProvider) ?? ""
        status = try value.decodeIfPresent(DocumentStatus.self, forKey: .status) ?? .completed
        confidentialLocalOnly = try value.decodeIfPresent(Bool.self, forKey: .confidentialLocalOnly) ?? false
        cloudReleaseGranted = try value.decodeIfPresent(Bool.self, forKey: .cloudReleaseGranted) ?? false
        lastOperationID = try value.decodeIfPresent(UUID.self, forKey: .lastOperationID)
    }

    public var transcript: String {
        segments.isEmpty ? original : segments.sorted { $0.start < $1.start }.map(\.text).joined(separator: " ")
    }
}

public struct DictionaryTerm: LibraryRecord {
    public var id: UUID
    public var updatedAt: Date
    public var term: String
    public var replacement: String
    public var uses: Int
    public var source: DictionarySource
    public var lastUsedAt: Date?

    public init(
        term: String,
        replacement: String = "",
        source: DictionarySource = .user,
        lastUsedAt: Date? = nil
    ) {
        id = UUID(); updatedAt = Date(); self.term = term; self.replacement = replacement; uses = 0
        self.source = source
        self.lastUsedAt = lastUsedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, updatedAt, term, replacement, uses, source, lastUsedAt
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(UUID.self, forKey: .id)
        updatedAt = try value.decode(Date.self, forKey: .updatedAt)
        term = try value.decode(String.self, forKey: .term)
        replacement = try value.decodeIfPresent(String.self, forKey: .replacement) ?? ""
        uses = try value.decodeIfPresent(Int.self, forKey: .uses) ?? 0
        source = try value.decodeIfPresent(DictionarySource.self, forKey: .source) ?? .user
        lastUsedAt = try value.decodeIfPresent(Date.self, forKey: .lastUsedAt)
    }
}

public struct DictionaryCandidate: LibraryRecord {
    public var id: UUID
    public var updatedAt: Date
    public var operationID: UUID
    public var appBundleID: String
    public var rawSpan: String
    public var polishedSpan: String
    public var replacement: String
    public var occurrences: Int
    public var status: CandidateStatus
    public var deviceLocalOnly: Bool
    public var guardPassedMask: Int
    public var firstSeenAt: Date
    public var lastSeenAt: Date

    public init(
        id: UUID = UUID(),
        updatedAt: Date = Date(),
        operationID: UUID,
        appBundleID: String,
        rawSpan: String,
        polishedSpan: String,
        replacement: String,
        occurrences: Int = 1,
        status: CandidateStatus = .accumulating,
        deviceLocalOnly: Bool = true,
        guardPassedMask: Int = 0,
        firstSeenAt: Date = Date(),
        lastSeenAt: Date = Date()
    ) {
        self.id = id
        self.updatedAt = updatedAt
        self.operationID = operationID
        self.appBundleID = appBundleID
        self.rawSpan = rawSpan
        self.polishedSpan = polishedSpan
        self.replacement = replacement
        self.occurrences = occurrences
        self.status = status
        self.deviceLocalOnly = deviceLocalOnly
        self.guardPassedMask = guardPassedMask
        self.firstSeenAt = firstSeenAt
        self.lastSeenAt = lastSeenAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, updatedAt, operationID, appBundleID, rawSpan, polishedSpan, replacement
        case occurrences, status, deviceLocalOnly, guardPassedMask, firstSeenAt, lastSeenAt
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(UUID.self, forKey: .id)
        updatedAt = try value.decode(Date.self, forKey: .updatedAt)
        operationID = try value.decode(UUID.self, forKey: .operationID)
        appBundleID = try value.decodeIfPresent(String.self, forKey: .appBundleID) ?? ""
        rawSpan = try value.decode(String.self, forKey: .rawSpan)
        polishedSpan = try value.decodeIfPresent(String.self, forKey: .polishedSpan) ?? rawSpan
        replacement = try value.decode(String.self, forKey: .replacement)
        occurrences = try value.decodeIfPresent(Int.self, forKey: .occurrences) ?? 1
        status = try value.decodeIfPresent(CandidateStatus.self, forKey: .status) ?? .accumulating
        deviceLocalOnly = try value.decodeIfPresent(Bool.self, forKey: .deviceLocalOnly) ?? true
        guardPassedMask = try value.decodeIfPresent(Int.self, forKey: .guardPassedMask) ?? 0
        firstSeenAt = try value.decodeIfPresent(Date.self, forKey: .firstSeenAt) ?? updatedAt
        lastSeenAt = try value.decodeIfPresent(Date.self, forKey: .lastSeenAt) ?? updatedAt
    }
}

public struct SnippetRule: LibraryRecord {
    public var id: UUID
    public var updatedAt: Date
    public var trigger: String
    public var normalizedTrigger: String
    public var expansion: String
    public var matchMode: String
    public var enabled: Bool
    public var uses: Int
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        updatedAt: Date = Date(),
        trigger: String,
        normalizedTrigger: String? = nil,
        expansion: String,
        matchMode: String = "exact_utterance_normalized",
        enabled: Bool = true,
        uses: Int = 0,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.updatedAt = updatedAt
        self.trigger = trigger
        self.normalizedTrigger = normalizedTrigger ?? SnippetEngine.normalize(trigger)
        self.expansion = expansion
        self.matchMode = matchMode
        self.enabled = enabled
        self.uses = uses
        self.createdAt = createdAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, updatedAt, trigger, normalizedTrigger, expansion, matchMode, enabled, uses, createdAt
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(UUID.self, forKey: .id)
        updatedAt = try value.decode(Date.self, forKey: .updatedAt)
        trigger = try value.decode(String.self, forKey: .trigger)
        normalizedTrigger = try value.decodeIfPresent(String.self, forKey: .normalizedTrigger) ?? SnippetEngine.normalize(trigger)
        expansion = try value.decode(String.self, forKey: .expansion)
        matchMode = try value.decodeIfPresent(String.self, forKey: .matchMode) ?? "exact_utterance_normalized"
        enabled = try value.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        uses = try value.decodeIfPresent(Int.self, forKey: .uses) ?? 0
        createdAt = try value.decodeIfPresent(Date.self, forKey: .createdAt) ?? updatedAt
    }
}

public struct AppStyleRule: LibraryRecord {
    public var id: UUID
    public var updatedAt: Date
    public var bundleID: String
    public var appName: String
    public var preset: StylePreset
    public var customInstruction: String
    public var profileID: UUID?
    public var pinned: Bool
    public var enabled: Bool

    public init(
        id: UUID = UUID(),
        updatedAt: Date = Date(),
        bundleID: String,
        appName: String,
        preset: StylePreset = .formalBusiness,
        customInstruction: String = "",
        profileID: UUID? = nil,
        pinned: Bool = false,
        enabled: Bool = true
    ) {
        self.id = id
        self.updatedAt = updatedAt
        self.bundleID = bundleID
        self.appName = appName
        self.preset = preset
        self.customInstruction = customInstruction
        self.profileID = profileID
        self.pinned = pinned
        self.enabled = enabled
    }

    private enum CodingKeys: String, CodingKey {
        case id, updatedAt, bundleID, appName, preset, customInstruction, profileID, pinned, enabled
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(UUID.self, forKey: .id)
        updatedAt = try value.decode(Date.self, forKey: .updatedAt)
        bundleID = try value.decode(String.self, forKey: .bundleID)
        appName = try value.decodeIfPresent(String.self, forKey: .appName) ?? bundleID
        preset = try value.decodeIfPresent(StylePreset.self, forKey: .preset) ?? .formalBusiness
        customInstruction = try value.decodeIfPresent(String.self, forKey: .customInstruction) ?? ""
        profileID = try value.decodeIfPresent(UUID.self, forKey: .profileID)
        pinned = try value.decodeIfPresent(Bool.self, forKey: .pinned) ?? false
        enabled = try value.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

public struct RetentionPolicy: Codable, Equatable, Sendable {
    public var dictationWindow: RetentionWindow = .days30
    public var clipboardWindow: RetentionWindow = .days30
    public var clipboardMaxBytes: Int64 = 1_073_741_824

    public init(
        dictationWindow: RetentionWindow = .days30,
        clipboardWindow: RetentionWindow = .days30,
        clipboardMaxBytes: Int64 = 1_073_741_824
    ) {
        self.dictationWindow = dictationWindow
        self.clipboardWindow = clipboardWindow
        self.clipboardMaxBytes = clipboardMaxBytes
    }
}

public struct VoiceCommand: LibraryRecord {
    public var id: UUID
    public var updatedAt: Date
    public var title: String
    public var instruction: String
    public var shortcut: Int?
    public var executionMode: CommandExecutionMode
    public var outputTarget: CommandOutputTarget

    public init(
        title: String,
        instruction: String,
        shortcut: Int? = nil,
        executionMode: CommandExecutionMode = .mode2VoicePlusSelection,
        outputTarget: CommandOutputTarget = .autoInsertOrPopup
    ) {
        id = UUID(); updatedAt = Date(); self.title = title; self.instruction = instruction; self.shortcut = shortcut
        self.executionMode = executionMode
        self.outputTarget = outputTarget
    }

    private enum CodingKeys: String, CodingKey {
        case id, updatedAt, title, instruction, shortcut, executionMode, outputTarget
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(UUID.self, forKey: .id)
        updatedAt = try value.decode(Date.self, forKey: .updatedAt)
        title = try value.decode(String.self, forKey: .title)
        instruction = try value.decode(String.self, forKey: .instruction)
        shortcut = try value.decodeIfPresent(Int.self, forKey: .shortcut)
        executionMode = try value.decodeIfPresent(CommandExecutionMode.self, forKey: .executionMode) ?? .mode2VoicePlusSelection
        outputTarget = try value.decodeIfPresent(CommandOutputTarget.self, forKey: .outputTarget) ?? .autoInsertOrPopup
    }
}

public struct WritingProfile: LibraryRecord {
    public var id: UUID
    public var updatedAt: Date
    public var name: String
    public var instruction: String
    public var isDefault: Bool
    public var languageOverride: String?

    public init(
        name: String,
        instruction: String,
        isDefault: Bool = false,
        languageOverride: String? = nil
    ) {
        id = UUID(); updatedAt = Date(); self.name = name; self.instruction = instruction
        self.isDefault = isDefault
        self.languageOverride = languageOverride
    }

    private enum CodingKeys: String, CodingKey {
        case id, updatedAt, name, instruction, isDefault, languageOverride
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(UUID.self, forKey: .id)
        updatedAt = try value.decode(Date.self, forKey: .updatedAt)
        name = try value.decode(String.self, forKey: .name)
        instruction = try value.decode(String.self, forKey: .instruction)
        isDefault = try value.decodeIfPresent(Bool.self, forKey: .isDefault) ?? false
        languageOverride = try value.decodeIfPresent(String.self, forKey: .languageOverride)
    }
}

public struct MemoryEntry: LibraryRecord {
    public var id: UUID
    public var updatedAt: Date
    public var text: String
    public var enabled: Bool
    public var cloudEgressAllowed: Bool

    public init(text: String, enabled: Bool = true, cloudEgressAllowed: Bool = false) {
        id = UUID(); updatedAt = Date(); self.text = text; self.enabled = enabled
        self.cloudEgressAllowed = cloudEgressAllowed
    }

    private enum CodingKeys: String, CodingKey {
        case id, updatedAt, text, enabled, cloudEgressAllowed
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        id = try value.decode(UUID.self, forKey: .id)
        updatedAt = try value.decode(Date.self, forKey: .updatedAt)
        text = try value.decode(String.self, forKey: .text)
        enabled = try value.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        cloudEgressAllowed = try value.decodeIfPresent(Bool.self, forKey: .cloudEgressAllowed) ?? false
    }
}

public enum ClipKind: String, Codable, Sendable { case text, image, files, video }
public struct ClipboardEntry: LibraryRecord {
    public var id: UUID
    public var updatedAt: Date
    public var kind: ClipKind
    public var text: String
    public var asset: String?
    public var formatsAsset: String?
    public var sourceApp: String
    public var pinned: Bool
    public var fingerprint: String
    public init(kind: ClipKind, text: String, asset: String? = nil, formatsAsset: String? = nil,
                sourceApp: String = "", fingerprint: String = "") {
        id = UUID(); updatedAt = Date(); self.kind = kind; self.text = text; self.asset = asset
        self.formatsAsset = formatsAsset; self.sourceApp = sourceApp; pinned = false; self.fingerprint = fingerprint
    }
}

public struct WorkspaceState: Codable, Equatable, Sendable {
    public var version = 2
    public var documents: [LibraryDocument] = []
    public var terms: [DictionaryTerm] = []
    public var dictionaryCandidates: [DictionaryCandidate] = []
    public var commands: [VoiceCommand] = []
    public var profiles: [WritingProfile] = []
    public var memories: [MemoryEntry] = []
    public var clips: [ClipboardEntry] = []
    public var snippets: [SnippetRule] = []
    public var appStyles: [AppStyleRule] = []
    public var stats: ProductivityStats = ProductivityStats()
    public var retention: RetentionPolicy = RetentionPolicy()
    public var deleted: [UUID: Date] = [:]
    public init() {}

    private enum CodingKeys: String, CodingKey {
        case version, documents, terms, dictionaryCandidates, commands, profiles, memories, clips
        case snippets, appStyles, stats, retention, deleted
    }

    public init(from decoder: Decoder) throws {
        let value = try decoder.container(keyedBy: CodingKeys.self)
        version = try value.decodeIfPresent(Int.self, forKey: .version) ?? 1
        documents = try value.decodeIfPresent([LibraryDocument].self, forKey: .documents) ?? []
        terms = try value.decodeIfPresent([DictionaryTerm].self, forKey: .terms) ?? []
        dictionaryCandidates = try value.decodeIfPresent([DictionaryCandidate].self, forKey: .dictionaryCandidates) ?? []
        commands = try value.decodeIfPresent([VoiceCommand].self, forKey: .commands) ?? []
        profiles = try value.decodeIfPresent([WritingProfile].self, forKey: .profiles) ?? []
        memories = try value.decodeIfPresent([MemoryEntry].self, forKey: .memories) ?? []
        clips = try value.decodeIfPresent([ClipboardEntry].self, forKey: .clips) ?? []
        snippets = try value.decodeIfPresent([SnippetRule].self, forKey: .snippets) ?? []
        appStyles = try value.decodeIfPresent([AppStyleRule].self, forKey: .appStyles) ?? []
        if let decodedStats = try value.decodeIfPresent(ProductivityStats.self, forKey: .stats) {
            stats = decodedStats
        } else if version == 1 && !documents.isEmpty {
            stats = ProductivityStats.backfilledFromLegacyDocuments(documents)
        } else {
            stats = ProductivityStats()
        }
        retention = try value.decodeIfPresent(RetentionPolicy.self, forKey: .retention) ?? RetentionPolicy()
        deleted = try value.decodeIfPresent([UUID: Date].self, forKey: .deleted) ?? [:]
    }

    public mutating func merge(_ other: WorkspaceState) {
        version = max(version, other.version)
        for (id, date) in other.deleted { deleted[id] = max(deleted[id] ?? .distantPast, date) }
        documents = merged(documents, other.documents)
        terms = merged(terms, other.terms)
        commands = merged(commands, other.commands)
        profiles = merged(profiles, other.profiles)
        memories = merged(memories, other.memories)
        clips = merged(clips, other.clips)
        snippets = merged(snippets, other.snippets)
        appStyles = merged(appStyles, other.appStyles)
        // dictionaryCandidates are strictly device-local and excluded from sync merges.
        dictionaryCandidates = dictionaryCandidates.filter { candidate in
            guard let removed = deleted[candidate.id] else { return true }
            return candidate.updatedAt > removed
        }
        stats.merge(other.stats)
    }

    private func merged<T: LibraryRecord>(_ local: [T], _ remote: [T]) -> [T] {
        var records = Dictionary(local.map { ($0.id, $0) }, uniquingKeysWith: { a, b in a.updatedAt >= b.updatedAt ? a : b })
        for record in remote where records[record.id].map({ record.updatedAt > $0.updatedAt }) ?? true { records[record.id] = record }
        return records.values.filter { record in
            guard let removed = deleted[record.id] else { return true }
            return record.updatedAt > removed
        }
            .sorted { $0.id.uuidString < $1.id.uuidString }
    }

    public func validate() throws {
        guard version == 1 || version == 2 else { throw WorkspaceError.unsupportedVersion }
        let ids = documents.map(\.id)
            + terms.map(\.id)
            + dictionaryCandidates.map(\.id)
            + commands.map(\.id)
            + profiles.map(\.id)
            + memories.map(\.id)
            + clips.map(\.id)
            + snippets.map(\.id)
            + appStyles.map(\.id)
        guard Set(ids).count == ids.count, ids.count <= 50_000 else { throw WorkspaceError.invalidArchive }
        guard documents.flatMap(\.audio).allSatisfy({ $0.offset.isFinite && $0.duration.isFinite && $0.offset >= 0 && $0.duration >= 0 && $0.duration < Double(Int.max / 1000) }) else { throw WorkspaceError.invalidArchive }
        let names = documents.flatMap { $0.audio.map(\.asset) + $0.attachments } + clips.flatMap { [$0.asset, $0.formatsAsset].compactMap { $0 } }
        guard names.allSatisfy(Self.validAssetName), documents.flatMap(\.segments).allSatisfy({ $0.start.isFinite && $0.end.isFinite && $0.start >= 0 && $0.end >= $0.start && $0.end < Double(Int.max / 1000) }) else {
            throw WorkspaceError.invalidArchive
        }
        guard snippets.allSatisfy({ $0.uses >= 0 }),
              dictionaryCandidates.allSatisfy({ $0.occurrences >= 0 }),
              retention.clipboardMaxBytes >= 0,
              stats.dailyByDevice.values.allSatisfy({ buckets in
                  buckets.values.allSatisfy { bucket in
                      bucket.sessions >= 0
                          && bucket.words >= 0
                          && bucket.characters >= 0
                          && bucket.durationSeconds.isFinite
                          && bucket.durationSeconds >= 0
                  }
              }) else {
            throw WorkspaceError.invalidArchive
        }
    }

    public static func validAssetName(_ value: String) -> Bool {
        value.hasPrefix("asset-") && value.count <= 100 && !value.contains("/") && !value.contains("\\") && !value.contains("..") && !value.contains("\0")
    }
}

public enum WorkspaceError: LocalizedError {
    case unsupportedVersion, invalidArchive, storageUnavailable, invalidAsset, missingAsset, emptyInput, assetsBusy
    public var errorDescription: String? {
        switch self {
        case .unsupportedVersion: "이 데이터 파일의 버전을 지원하지 않습니다."
        case .invalidArchive: "보관함 데이터의 형식이나 항목이 올바르지 않습니다."
        case .storageUnavailable: "보관함을 열지 못했습니다. 설정에서 백업을 복원하거나 데이터 폴더를 확인해 주세요."
        case .invalidAsset: "첨부 파일 경로가 올바르지 않습니다."
        case .missingAsset: "이 기기에 첨부 파일이 없습니다. 파일을 다시 연결하거나 원래 기기에서 가져와 주세요."
        case .assetsBusy: "첨부 파일을 동기화하고 있습니다. 끝난 뒤 정리해 주세요."
        case .emptyInput: "처리할 내용을 입력해 주세요."
        }
    }
}
