import Foundation
import XCTest
@testable import VoiceDraft

@MainActor
final class Qwen3LocalSpeechTests: XCTestCase {
    private let repoID = Qwen3ModelPreset.qwen3ASR17B8Bit.repoID

    func testLanguageNamesAndAutomaticDetection() {
        for (expected, variants) in [
            "Korean": ["ko", "ko-KR", "Korean", " KO-kr\n"],
            "English": ["en", "en-US", "en-GB", "English"],
            "Japanese": ["ja", "ja-JP", "JAPANESE"],
            "Chinese": ["zh", "zh-CN", "zh-TW", "Chinese"]
        ] {
            for variant in variants {
                XCTAssertEqual(Qwen3LocalSpeechHelpers.normalizedLanguage(variant), expected, variant)
            }
        }
        for raw in ["", "  ", "Multi", "auto", "zz", "unsupported"] {
            XCTAssertNil(Qwen3LocalSpeechHelpers.normalizedLanguage(raw), raw)
        }
        XCTAssertEqual(Qwen3LocalSpeechHelpers.normalizedLanguage("FR"), "fr")
    }

    func testContextCleansVocabularyAndKeepsRecentSuffix() {
        let hint = Qwen3LocalSpeechHelpers.buildContextHint(
            vocabulary: ["  VoiceDraft ", "voicedraft", "", "서울   지점", "\t", "서울 지점"],
            recentText: "이전" + String(repeating: "가", count: 248) + "마침 \n"
        )
        XCTAssertEqual(hint, "VoiceDraft, 서울 지점\n" + String(repeating: "가", count: 248) + "마침")
        XCTAssertEqual(Qwen3LocalSpeechHelpers.buildContextHint(vocabulary: [], recentText: " \n "), "")
    }

    func testContextBoundsEvenWithLongTermsAndSmallBudgets() {
        let words = [String(repeating: "가", count: 700)]
        let recent = String(repeating: "나", count: 300) + "최근"
        let hint = Qwen3LocalSpeechHelpers.buildContextHint(vocabulary: words, recentText: recent)
        XCTAssertEqual(hint.count, 600)
        XCTAssertTrue(hint.hasPrefix("가"))
        XCTAssertTrue(hint.hasSuffix("최근"))
        for limit in [-1, 0, 1, 2, 3, 14, 75] {
            let bounded = Qwen3LocalSpeechHelpers.buildContextHint(vocabulary: words, recentText: recent, maxCharacters: limit)
            XCTAssertLessThanOrEqual(bounded.count, max(0, limit))
        }
        XCTAssertEqual(Qwen3LocalSpeechHelpers.buildContextHint(vocabulary: [], recentText: recent, maxCharacters: 2), "최근")
    }

    func testMissingModelFailsBeforeOpeningAudioOrCreatingCache() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("missing")
        let manager = Qwen3ModelManager(cacheDirectory: cache)
        let start = ContinuousClock.now
        do {
            _ = try await manager.transcribeWAV(root.appendingPathComponent("missing.wav"), repoID: repoID,
                                                language: "ko", vocabulary: [], recentText: "")
            XCTFail("Expected an offline cache miss")
        } catch let error as Qwen3LocalSpeechError {
            XCTAssertEqual(error, .modelNotInstalled(repoID))
        }
        XCTAssertLessThan(start.duration(to: .now), .seconds(1))
        XCTAssertFalse(FileManager.default.fileExists(atPath: cache.path))
    }

    func testInstallationRequiresBothFilesAndDeletionIsRepoScoped() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let manager = Qwen3ModelManager(cacheDirectory: root)
        let model = root.appendingPathComponent("mlx-audio/mlx-community_Qwen3-ASR-1.7B-8bit", isDirectory: true)
        let other = root.appendingPathComponent("mlx-audio/mlx-community_Qwen3-ASR-0.6B-8bit", isDirectory: true)
        let hub = root.appendingPathComponent("models--mlx-community--Qwen3-ASR-1.7B-8bit/blobs")
        for directory in [model, other, hub] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let weights = model.appendingPathComponent("model.safetensors")
        try Data([1, 2, 3]).write(to: weights)
        let withoutConfig = await manager.isInstalled(repoID: repoID)
        XCTAssertFalse(withoutConfig)
        try Data("{}".utf8).write(to: model.appendingPathComponent("config.json"))
        try Data().write(to: weights)
        let withoutWeights = await manager.isInstalled(repoID: repoID)
        XCTAssertFalse(withoutWeights)
        try Data([1, 2, 3]).write(to: weights)
        try Data([4]).write(to: hub.appendingPathComponent("weight"))
        let snapshot = hub.deletingLastPathComponent().appendingPathComponent("snapshots/main")
        try FileManager.default.createDirectory(at: snapshot, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(atPath: snapshot.appendingPathComponent("model.safetensors").path,
                                                  withDestinationPath: "../../blobs/weight")
        let installed = await manager.isInstalled(repoID: repoID)
        let directory = await manager.localModelDirectory(for: repoID)
        let bytes = await manager.installedDiskBytes(for: repoID)
        XCTAssertTrue(installed)
        XCTAssertEqual(directory?.path, model.path)
        XCTAssertEqual(bytes, 6)
        try await manager.deleteModel(repoID: repoID)
        let afterDelete = await manager.isInstalled(repoID: repoID)
        let remainingBytes = await manager.installedDiskBytes(for: repoID)
        XCTAssertFalse(afterDelete)
        XCTAssertEqual(remainingBytes, 0)
        XCTAssertFalse(FileManager.default.fileExists(atPath: model.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: hub.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: other.path))
    }

    func testRefusesEscapingSymlinksAndInvalidRepoIDs() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("hub")
        let manager = Qwen3ModelManager(cacheDirectory: cache)
        let audio = cache.appendingPathComponent("mlx-audio")
        let outside = root.appendingPathComponent("outside")
        try FileManager.default.createDirectory(at: outside, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: outside.appendingPathComponent("config.json"))
        try Data([1]).write(to: outside.appendingPathComponent("model.safetensors"))
        try FileManager.default.createDirectory(at: audio, withIntermediateDirectories: true)
        for link in [audio.appendingPathComponent("mlx-community_Qwen3-ASR-1.7B-8bit"),
                     cache.appendingPathComponent("models--mlx-community--Qwen3-ASR-1.7B-8bit"), audio] {
            if link == audio { try FileManager.default.removeItem(at: audio) }
            try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
            let installed = await manager.isInstalled(repoID: repoID)
            XCTAssertFalse(installed)
            try await assertInvalidDeletion(manager, repoID: repoID)
            XCTAssertTrue(FileManager.default.fileExists(atPath: outside.appendingPathComponent("config.json").path))
            try FileManager.default.removeItem(at: link)
        }
        for id in ["", "..", "../outside", "owner/../outside", "/owner/model"] {
            try await assertInvalidDeletion(manager, repoID: id)
        }
    }

    func testRefusesSymlinkedWeightsAndLeavesExternalFileIntact() async throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let cache = root.appendingPathComponent("cache")
        let model = cache.appendingPathComponent("mlx-audio/mlx-community_Qwen3-ASR-1.7B-8bit")
        let manager = Qwen3ModelManager(cacheDirectory: cache)
        let outside = root.appendingPathComponent("outside.safetensors")
        try FileManager.default.createDirectory(at: model, withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: model.appendingPathComponent("config.json"))
        try Data([1]).write(to: outside)
        try FileManager.default.createSymbolicLink(at: model.appendingPathComponent("model.safetensors"),
                                                  withDestinationURL: outside)
        let installed = await manager.isInstalled(repoID: repoID)
        XCTAssertFalse(installed)
        try await assertInvalidDeletion(manager, repoID: repoID)
        XCTAssertEqual(try Data(contentsOf: outside), Data([1]))
    }

    private func assertInvalidDeletion(_ manager: Qwen3ModelManager, repoID: String) async throws {
        do {
            try await manager.deleteModel(repoID: repoID)
            XCTFail("Expected invalid cache path")
        } catch let error as Qwen3LocalSpeechError {
            XCTAssertEqual(error, .invalidCachePath)
        }
    }

    private func temporaryDirectory() throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        return root
    }
}
