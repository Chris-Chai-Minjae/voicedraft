import Foundation
import Security
import VoiceDraftCore
import XCTest
@testable import VoiceDraft

final class KeychainStoreTests: XCTestCase {
    func testKeychainRoundTripUsesWhenUnlockedThisDeviceOnlyAndNonSynchronizable() async throws {
        let backend = InMemoryKeychainBackend()
        let store = KeychainStore(backend: backend, isFixtureProvider: { false })
        let creds = BYOKCredentials(
            livekitURL: "wss://agent-gateway.livekit.cloud",
            livekitAPIKey: "lk_key_1",
            livekitAPISecret: "lk_secret_1",
            elevenLabsAPIKey: "el_key_1",
            cartesiaAPIKey: "cartesia_key_1",
            groqAPIKey: "groq_key_1"
        )

        try await store.save(creds)
        let loaded = try await store.load()
        XCTAssertEqual(loaded, creds)

        let stored = try XCTUnwrap(backend.storedItem(service: KeychainStore.service, account: KeychainStore.account))
        XCTAssertEqual(stored.accessibility, kSecAttrAccessibleWhenUnlockedThisDeviceOnly as String)
        XCTAssertFalse(stored.synchronizable)
        let isConfigured = await store.isConfigured(.livekit)
        XCTAssertTrue(isConfigured)

        // Memory cache wipe on screen lock
        let cachedBefore = await store.hasCachedBytesInMemory()
        XCTAssertTrue(cachedBefore)
        await store.clearMemoryCache()
        let cachedAfter = await store.hasCachedBytesInMemory()
        XCTAssertFalse(cachedAfter)

        try await store.deleteAll()
        let afterDelete = try await store.load()
        XCTAssertTrue(afterDelete.isEmpty)
    }

    func testFixtureModeNeverTouchesKeychainBackend() async throws {
        let backend = InMemoryKeychainBackend()
        let store = KeychainStore(backend: backend, isFixtureProvider: { true })

        let creds = BYOKCredentials(livekitAPIKey: "should-not-write", livekitAPISecret: "secret")
        try await store.save(creds)
        let loaded = try await store.load()
        let configured = await store.isConfigured(.livekit)
        try await store.deleteAll()

        XCTAssertTrue(loaded.isEmpty)
        XCTAssertFalse(configured)
        let counts = backend.counts()
        XCTAssertEqual(counts.reads, 0)
        XCTAssertEqual(counts.writes, 0)
        XCTAssertEqual(counts.deletes, 0)
    }

    func testGroqEnvMigrationIntoSingleKeychainItem() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-KC-Mig-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let envFile = dir.appendingPathComponent("voicedraft-test.env")
        try Data("GROQ_API_KEY=gsk_migrated_synthetic\n".utf8).write(to: envFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: envFile.path)

        let backend = InMemoryKeychainBackend()
        let store = KeychainStore(backend: backend, isFixtureProvider: { false })
        let migrated = try await store.migrateGroqEnv(from: envFile.path)
        XCTAssertTrue(migrated)

        let loaded = try await store.load()
        XCTAssertEqual(loaded.groqAPIKey, "gsk_migrated_synthetic")
    }

    @MainActor
    func testDocumentExportSets0600AndSweepsTemporaryDirectories() throws {
        let doc = LibraryDocument(kind: .dictation, title: "내보내기 테스트", original: "원문", result: "정리된 문장")
        let tempURL = try DocumentExport.temporary(doc)
        let tempDir = tempURL.deletingLastPathComponent()
        let perms = (try FileManager.default.attributesOfItem(atPath: tempURL.path)[.posixPermissions] as? Int) ?? 0
        XCTAssertEqual(perms & 0o777, 0o600)
        XCTAssertTrue(FileManager.default.fileExists(atPath: tempDir.path))

        DocumentExport.sweepTemporaryFiles()
        XCTAssertFalse(FileManager.default.fileExists(atPath: tempDir.path))
    }
}
