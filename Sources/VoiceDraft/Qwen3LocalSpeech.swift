import Foundation
import HuggingFace
import MLXAudioCore
import MLXAudioSTT
import VoiceDraftCore

public enum Qwen3ModelPreset: String, Codable, CaseIterable, Identifiable, Sendable {
    case qwen3ASR17B8Bit = "mlx-community/Qwen3-ASR-1.7B-8bit"
    case qwen3ASR06B8Bit = "mlx-community/Qwen3-ASR-0.6B-8bit"

    public var id: String { rawValue }
    public var repoID: String { rawValue }

    public var displayName: String {
        switch self {
        case .qwen3ASR17B8Bit: "Qwen3-ASR 1.7B 8-bit"
        case .qwen3ASR06B8Bit: "Qwen3-ASR 0.6B 8-bit"
        }
    }

    public var detailDescription: String {
        switch self {
        case .qwen3ASR17B8Bit: "한국어와 영어를 섞어 말할 때 권장하는 고정밀 모델입니다."
        case .qwen3ASR06B8Bit: "메모리 사용량이 적은 경량 모델입니다."
        }
    }

    public var approximateSizeDescription: String {
        switch self {
        case .qwen3ASR17B8Bit: "약 2.5 GB"
        case .qwen3ASR06B8Bit: "약 1.0 GB"
        }
    }
}

public struct Qwen3LocalSTTProvider: STTProvider {
    public let id: STTProviderID = .qwen3LocalMLX
    public let capabilities: STTProviderCapabilities = .qwen3LocalMLX
    private let executor: @Sendable (URL, STTConfig) async throws -> VoiceDraftCore.TranscriptionResult

    public init(executor: @escaping @Sendable (URL, STTConfig) async throws -> VoiceDraftCore.TranscriptionResult) {
        self.executor = executor
    }

    public init(manager: Qwen3ModelManager, presetProvider: @escaping @Sendable () -> Qwen3ModelPreset) {
        self.init { url, config in
            // This path only loads an existing model directory. Downloads require an explicit UI action.
            try await manager.transcribeWAV(
                url, repoID: presetProvider().repoID, language: config.language,
                vocabulary: config.vocabulary, recentText: config.recentText
            )
        }
    }

    public func startStream(config: STTConfig) async throws -> any STTStreamingSession {
        throw STTProviderError.streamingUnsupported
    }

    public func transcribeBatch(wavURL: URL, config: STTConfig) async throws -> VoiceDraftCore.TranscriptionResult {
        do {
            return try await executor(wavURL, config)
        } catch Qwen3LocalSpeechError.modelNotInstalled(let repo) {
            throw STTProviderError.localModelNotInstalled(repo)
        }
    }
}

public enum Qwen3LocalSpeechError: Error, LocalizedError, Equatable, Sendable {
    case modelNotInstalled(String)
    case invalidWAVFile
    case emptyAudio
    case downloadFailed(String)
    case transcriptionFailed(String)
    case invalidCachePath

    public var errorDescription: String? {
        switch self {
        case .modelNotInstalled(let repoID): "로컬 Qwen3-ASR 모델이 아직 다운로드되지 않았습니다: \(repoID)"
        case .invalidWAVFile: "WAV 파일을 읽을 수 없습니다."
        case .emptyAudio: "오디오에 음성 데이터가 없습니다."
        case .downloadFailed(let reason): "Qwen3-ASR 모델 다운로드에 실패했습니다: \(reason)"
        case .transcriptionFailed(let reason): "Qwen3-ASR 음성 인식에 실패했습니다: \(reason)"
        case .invalidCachePath: "Qwen3-ASR 모델 캐시 경로가 올바르지 않습니다."
        }
    }
}

public enum Qwen3LocalSpeechHelpers {
    public static func normalizedLanguage(_ raw: String) -> String? {
        let language = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch language {
        case "ko", "ko-kr", "korean": return "Korean"
        case "en", "en-us", "en-gb", "english": return "English"
        case "ja", "ja-jp", "japanese": return "Japanese"
        case "zh", "zh-cn", "zh-tw", "chinese": return "Chinese"
        case "de", "es", "fr", "it", "pt", "ru", "yue": return language
        default: return nil
        }
    }

    public static func buildContextHint(vocabulary: [String], recentText: String, maxCharacters: Int = 600) -> String {
        guard maxCharacters > 0 else { return "" }
        var seen = Set<String>()
        let terms = vocabulary.map { $0.split(whereSeparator: \.isWhitespace).joined(separator: " ") }
            .filter { !$0.isEmpty && seen.insert($0.lowercased()).inserted }
            .joined(separator: ", ")
        let recent = recentText.trimmingCharacters(in: .whitespacesAndNewlines).suffix(250)
        guard !recent.isEmpty else { return String(terms.prefix(maxCharacters)) }
        guard !terms.isEmpty else { return String(recent.suffix(maxCharacters)) }
        guard maxCharacters > 2 else { return String(terms.prefix(maxCharacters)) }
        let recentCount = min(recent.count, max(maxCharacters / 2, maxCharacters - terms.count - 1))
        return String(terms.prefix(maxCharacters - recentCount - 1)) + "\n" + recent.suffix(recentCount)
    }
}

public actor Qwen3ModelManager {
    private let hubCache: HubCache
    private var loadedModel: Qwen3ASRModel?
    private var loadedRepoID: String?
    private var preparingRepoID: String?
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var unloadRequested = false

    public init(cacheDirectory: URL = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)
        .first!.appendingPathComponent("VoiceDraft/Models/mlx-hub", isDirectory: true)) {
        hubCache = HubCache(cacheDirectory: cacheDirectory.standardizedFileURL)
    }

    // ModelUtils materializes a copy alongside HubCache's per-repository blob store.
    private func directories(for repoID: String) throws -> (model: URL, hub: URL) {
        let root = hubCache.cacheDirectory
        guard root.isFileURL, let repo = Repo.ID(rawValue: repoID), repo.rawValue == repoID,
              repoID.wholeMatch(of: /[a-zA-Z0-9][a-zA-Z0-9_.-]*\/[a-zA-Z0-9][a-zA-Z0-9_.-]*/) != nil else {
            throw Qwen3LocalSpeechError.invalidCachePath
        }
        let audio = root.appendingPathComponent("mlx-audio", isDirectory: true)
        let model = audio.appendingPathComponent("\(repo.namespace)_\(repo.name)", isDirectory: true)
        let hub = hubCache.repoDirectory(repo: repo, kind: .model)
        for directory in [root, audio, model, hub] {
            guard (try? directory.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink) != true,
                  directory.resolvingSymlinksInPath().path == directory.path else {
                throw Qwen3LocalSpeechError.invalidCachePath
            }
        }
        return (model, hub)
    }

    private func writableDirectories(for repoID: String) throws -> (model: URL, hub: URL) {
        let paths = try directories(for: repoID)
        // Hugging Face snapshots link to blobs in the same repository. Reject links
        // escaping either repository before modifying any part of the cache.
        for directory in [paths.model, paths.hub] {
            guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: [.isSymbolicLinkKey])
            else { continue }
            for case let file as URL in files {
                if try file.resourceValues(forKeys: [.isSymbolicLinkKey]).isSymbolicLink == true,
                   !file.resolvingSymlinksInPath().path.hasPrefix(directory.path + "/") {
                    throw Qwen3LocalSpeechError.invalidCachePath
                }
            }
        }
        return paths
    }

    public func localModelDirectory(for repoID: String) -> URL? {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey]
        guard let directory = try? directories(for: repoID).model,
              let files = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: Array(keys))
        else { return nil }
        var hasConfig = false
        var hasWeights = false
        for file in files {
            guard let values = try? file.resourceValues(forKeys: keys), values.isSymbolicLink != true else { return nil }
            guard values.isRegularFile == true, (values.fileSize ?? 0) > 0 else { continue }
            if file.lastPathComponent == "config.json" { hasConfig = true }
            if file.pathExtension == "safetensors" { hasWeights = true }
        }
        return hasConfig && hasWeights ? directory : nil
    }

    public func isInstalled(repoID: String) -> Bool {
        localModelDirectory(for: repoID) != nil
    }

    public func installedDiskBytes(for repoID: String) -> Int64 {
        guard let paths = try? directories(for: repoID) else { return 0 }
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .fileSizeKey]
        var total: Int64 = 0
        for directory in [paths.model, paths.hub] {
            guard let files = FileManager.default.enumerator(at: directory, includingPropertiesForKeys: Array(keys)) else { continue }
            for case let file as URL in files {
                if let values = try? file.resourceValues(forKeys: keys), values.isRegularFile == true {
                    total += Int64(values.fileSize ?? 0)
                }
            }
        }
        return total
    }

    // Actor methods can reenter during a download or tokenizer load. Keep preparation
    // and synchronous generation in one turn so queued calls can reuse the model.
    private func beginPreparation(for repoID: String) async {
        if preparingRepoID != nil {
            await withCheckedContinuation { waiters.append($0) }
        }
        preparingRepoID = repoID
        unloadRequested = false
    }

    private func endPreparation() {
        if unloadRequested { unloadModel() }
        if waiters.isEmpty {
            preparingRepoID = nil
        } else {
            waiters.removeFirst().resume()
        }
    }

    public func downloadModel(repoID: String) async throws -> URL {
        await beginPreparation(for: repoID)
        defer { endPreparation() }
        try Task.checkCancellation()
        _ = try writableDirectories(for: repoID)
        do {
            let model = try await Qwen3ASRModel.fromPretrained(repoID, cache: hubCache)
            try Task.checkCancellation()
            guard let directory = localModelDirectory(for: repoID) else {
                throw Qwen3LocalSpeechError.downloadFailed("모델 파일이 불완전합니다.")
            }
            loadedModel = model
            loadedRepoID = repoID
            return directory
        } catch is CancellationError {
            throw CancellationError()
        } catch let error as Qwen3LocalSpeechError {
            throw error
        } catch {
            throw Qwen3LocalSpeechError.downloadFailed(error.localizedDescription)
        }
    }

    public func deleteModel(repoID: String) throws {
        let paths = try writableDirectories(for: repoID)
        guard preparingRepoID != repoID else {
            throw Qwen3LocalSpeechError.transcriptionFailed("모델 준비가 끝난 뒤 삭제해 주세요.")
        }
        if loadedRepoID == repoID { unloadModel() }
        for directory in [paths.model, paths.hub] where FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.removeItem(at: directory)
        }
    }

    public func unloadModel() {
        loadedModel = nil
        loadedRepoID = nil
        unloadRequested = true
    }

    public func transcribeWAV(_ wavURL: URL, repoID: String, language: String, vocabulary: [String],
                              recentText: String) async throws -> VoiceDraftCore.TranscriptionResult {
        guard localModelDirectory(for: repoID) != nil else { throw Qwen3LocalSpeechError.modelNotInstalled(repoID) }
        await beginPreparation(for: repoID)
        defer { endPreparation() }
        try Task.checkCancellation()
        guard let directory = localModelDirectory(for: repoID) else { throw Qwen3LocalSpeechError.modelNotInstalled(repoID) }
        guard wavURL.isFileURL, let (sampleRate, audio) = try? MLXAudioCore.loadAudioArray(from: wavURL, sampleRate: 16_000)
        else { throw Qwen3LocalSpeechError.invalidWAVFile }
        guard audio.size > 0 else { throw Qwen3LocalSpeechError.emptyAudio }

        let model: Qwen3ASRModel
        if loadedRepoID == repoID, let loadedModel {
            model = loadedModel
        } else {
            do {
                model = try await Qwen3ASRModel.fromModelDirectory(directory)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                throw Qwen3LocalSpeechError.transcriptionFailed(error.localizedDescription)
            }
            loadedModel = model
            loadedRepoID = repoID
        }
        try Task.checkCancellation()
        let output = model.generate(
            audio: audio, temperature: 0.0,
            context: Qwen3LocalSpeechHelpers.buildContextHint(vocabulary: vocabulary, recentText: recentText),
            language: Qwen3LocalSpeechHelpers.normalizedLanguage(language)
        )
        try Task.checkCancellation()
        let duration = Double(audio.size) / Double(sampleRate)
        let segments = (output.segments ?? []).compactMap { segment -> TranscriptSegment? in
            guard let start = segment["start"] as? Double, let end = segment["end"] as? Double,
                  start.isFinite, end.isFinite, start >= 0, start <= duration, end >= start,
                  let text = segment["text"] as? String else { return nil }
            // Qwen pads subsecond chunks to one second before returning timestamps.
            return TranscriptSegment(start: start, end: min(end, duration), text: text)
        }
        return VoiceDraftCore.TranscriptionResult(text: output.text, segments: segments, language: output.language ?? language,
                                                  duration: duration)
    }
}
