import CryptoKit
import Foundation
import Testing
@testable import VoiceDraftCore

@Suite struct RecoveryAudioStoreTests {
    @Test func tenSecondAudioWritesExact44ByteWAVHeaderAndMatchingSHA256() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-RecoveryStore-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = RecoveryAudioStore(baseDirectory: base)
        let opID = UUID()
        let writer = try store.beginWriter(operationID: opID)

        // 10 seconds @ 16 kHz mono = 160,000 samples (320,000 PCM16LE bytes)
        let totalSamples = 160_000
        let tone = (0..<totalSamples).map { index in
            Float(sin(Double(index) * 2.0 * .pi * 440.0 / 16_000.0) * 0.3)
        }
        let emittedPCM = try tone.withUnsafeBufferPointer { ptr in
            try writer.appendFloat32Samples(ptr)
        }
        let receipt = try writer.finish()

        #expect(receipt.sampleCount == totalSamples)
        #expect(receipt.pcmByteCount == totalSamples * 2)
        #expect(emittedPCM.count == receipt.pcmByteCount)

        let expectedHex = SHA256.hash(data: emittedPCM).map { String(format: "%02x", $0) }.joined()
        #expect(receipt.pcmSHA256Hex == expectedHex)

        let verifiedWAV = try store.verifyIntegrity(receipt: receipt)
        #expect(verifiedWAV.count == 44 + receipt.pcmByteCount)
        #expect(String(decoding: verifiedWAV[0..<4], as: UTF8.self) == "RIFF")
        #expect(String(decoding: verifiedWAV[8..<12], as: UTF8.self) == "WAVE")
        #expect(String(decoding: verifiedWAV[36..<40], as: UTF8.self) == "data")
        #expect(Data(verifiedWAV[44...]) == emittedPCM)

        // Verify directory & file security attributes
        let dirAttrs = try FileManager.default.attributesOfItem(atPath: store.directory.path)
        #expect(((dirAttrs[.posixPermissions] as? Int) ?? 0) & 0o777 == 0o700)
        let wavAttrs = try FileManager.default.attributesOfItem(atPath: receipt.url.path)
        #expect(((wavAttrs[.posixPermissions] as? Int) ?? 0) & 0o777 == 0o600)
        let resourceValues = try store.directory.resourceValues(forKeys: [.isExcludedFromBackupKey])
        #expect(resourceValues.isExcludedFromBackup == true)
        #expect(FileManager.default.fileExists(atPath: store.directory.appendingPathComponent(".metadata_never_index").path))

        // Corrupt 1 byte and verify integrity gate rejects tampered WAV
        var corrupted = verifiedWAV
        corrupted[100] ^= 0xFF
        try corrupted.write(to: receipt.url, options: .atomic)
        #expect(throws: STTProviderError.invalidWAVIntegrity) {
            try store.verifyIntegrity(receipt: receipt)
        }

        // Delete on commit leaves 0 files
        try store.delete(operationID: opID)
        #expect(store.listEntries().isEmpty)
    }

    @Test func recoveryStoreSweeps24HourExpiredFilesAndSupportsImmediatePurge() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-RecoveryTTL-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = RecoveryAudioStore(baseDirectory: base)
        let oldID = UUID()
        let freshID = UUID()

        let w1 = try store.beginWriter(operationID: oldID)
        try w1.appendPCM16LE(Data(repeating: 1, count: 3200))
        let r1 = try w1.finish()

        let w2 = try store.beginWriter(operationID: freshID)
        try w2.appendPCM16LE(Data(repeating: 2, count: 3200))
        let r2 = try w2.finish()

        let now = Date()
        let expiredDate = now.addingTimeInterval(-(24 * 3600 + 5))
        try FileManager.default.setAttributes([.modificationDate: expiredDate], ofItemAtPath: r1.url.path)

        let swept = try store.sweepExpired(ttlHours: 24, now: now)
        #expect(swept == 1)
        #expect(!FileManager.default.fileExists(atPath: r1.url.path))
        #expect(FileManager.default.fileExists(atPath: r2.url.path))

        let purged = try store.purgeAll()
        #expect(purged == 1)
        #expect(store.listEntries().isEmpty)
        #expect(store.totalBytes() == 0)
    }

    @Test func vadDetectsShort400msKoreanUtteranceWithoutDurationDrop() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-VAD-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = RecoveryAudioStore(baseDirectory: base)
        let writer = try store.beginWriter(operationID: UUID())
        // 400 ms = 6,400 samples
        let shortTone = (0..<6_400).map { Float(sin(Double($0) * 2.0 * .pi * 300.0 / 16_000.0) * 0.2) }
        let pcm = try shortTone.withUnsafeBufferPointer { try writer.appendFloat32Samples($0) }
        _ = try writer.finish()

        #expect(AudioRMSMetrics.detectSpeech(in: pcm))
        #expect(!AudioRMSMetrics.detectSpeech(in: Data(count: 6_400 * 2)))
    }
}
