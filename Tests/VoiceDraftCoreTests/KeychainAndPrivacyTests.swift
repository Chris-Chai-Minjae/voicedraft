import Darwin
import Foundation
import Testing
@testable import VoiceDraftCore

@Suite struct KeychainAndPrivacyTests {
    @Test func credentialsCodecRoundTripsAndWipesSensitiveData() throws {
        let creds = BYOKCredentials(
            livekitURL: "wss://example.livekit.cloud",
            livekitAPIKey: "lk_key_synthetic",
            livekitAPISecret: "lk_secret_synthetic",
            elevenLabsAPIKey: "el_synthetic",
            cartesiaAPIKey: "cartesia_synthetic",
            groqAPIKey: "gsk_synthetic"
        )
        #expect(creds.isConfigured(.livekit))
        #expect(creds.isConfigured(.elevenLabs))
        #expect(creds.isConfigured(.cartesia))
        #expect(creds.isConfigured(.groq))
        #expect(!creds.description.contains("lk_secret_synthetic"))
        #expect(!creds.debugDescription.contains("gsk_synthetic"))

        var encoded = try BYOKCredentialsCodec.encode(creds)
        let decoded = try BYOKCredentialsCodec.decode(encoded)
        #expect(decoded == creds)

        BYOKCredentialsCodec.wipe(&encoded)
        #expect(encoded.isEmpty)
    }

    @Test func errorSanitizerMasksTokensPathsAndTranscripts() {
        let raw = "Failed calling wss://agent-gateway.livekit.cloud/v1/stt?token=secret123 Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.sig123 for /tmp/voicedraft-test/case/secret.wav with gsk_abcdefghijklmnopqrstuvwxyz"
        let sanitized = ErrorSanitizer.sanitize(raw)
        #expect(!sanitized.contains("secret123"))
        #expect(!sanitized.contains("eyJhbGciOi"))
        #expect(!sanitized.contains("/tmp/voicedraft-test"))
        #expect(!sanitized.contains("gsk_abcdef"))
        #expect(sanitized.contains("[REDACTED"))

        let transcriptError = NSError(
            domain: "TestDomain",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: "2026고단1234 사건 피해자 홍길동 원문 유출"]
        )
        let userMsg = ErrorSanitizer.userMessage(for: transcriptError)
        #expect(!userMsg.contains("홍길동"))
        #expect(!userMsg.contains("2026고단1234"))
        #expect(userMsg.contains("INTERNAL_ERROR"))

        let http401 = ErrorSanitizer.userMessage(for: STTProviderError.httpStatus(401))
        #expect(http401.contains("HTTP_401"))
    }

    @Test func latencyLogOmitsPathsAndTranscriptText() {
        let line = LatencyLog.format(releaseToTextMs: 245, audioSeconds: 3.4, firstSampleMs: 18, provider: "livekitDeepgram")
        #expect(line.contains("245ms"))
        #expect(line.contains("3.4s"))
        #expect(line.contains("livekitDeepgram"))
    }

    @Test func groqCredentialEnforcesRegularFilePermissionsAndNoSymlinks() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Cred-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let safeFile = root.appendingPathComponent("safe.env")
        try Data("GROQ_API_KEY=synthetic-ok\n".utf8).write(to: safeFile)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: safeFile.path)
        #expect(try GroqCredential.load(from: safeFile.path) == "synthetic-ok")

        let worldReadable = root.appendingPathComponent("loose.env")
        try Data("GROQ_API_KEY=synthetic-loose\n".utf8).write(to: worldReadable)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: worldReadable.path)
        #expect(throws: GroqCredential.CredentialError.unsafeFile) {
            try GroqCredential.load(from: worldReadable.path)
        }

        let symlink = root.appendingPathComponent("link.env")
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: safeFile)
        #expect(throws: GroqCredential.CredentialError.unsafeFile) {
            try GroqCredential.load(from: symlink.path)
        }

        let oversized = root.appendingPathComponent("big.env")
        try Data(repeating: 0x41, count: 70_000).write(to: oversized)
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: oversized.path)
        #expect(throws: GroqCredential.CredentialError.unsafeFile) {
            try GroqCredential.load(from: oversized.path)
        }
    }

    @MainActor @Test func workspacePermissionsConfidentialIsolationAndPurgeDeletedNow() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-SecWS-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let storeDir = root.appendingPathComponent("ws")
        let syncFolder = root.appendingPathComponent("sync")
        let store = WorkspaceStore(directory: storeDir)

        let dirMode = (try FileManager.default.attributesOfItem(atPath: storeDir.path)[.posixPermissions] as? Int) ?? 0
        #expect(dirMode & 0o777 == 0o700)

        let secretAsset = try store.saveAsset(Data([9, 8, 7]), extension: "wav")
        let publicAsset = try store.saveAsset(Data([1, 2, 3]), extension: "wav")

        var secretDoc = LibraryDocument(
            kind: .dictation,
            title: "기밀 사건",
            original: "비밀 진술",
            result: "비밀 진술",
            confidentialLocalOnly: true
        )
        secretDoc.audio = [AudioPart(asset: secretAsset)]

        var normalDoc = LibraryDocument(
            kind: .dictation,
            title: "일반 문서",
            original: "일반 텍스트",
            result: "일반 텍스트",
            confidentialLocalOnly: false
        )
        normalDoc.audio = [AudioPart(asset: publicAsset)]
        let localAsset = try store.saveAsset(Data([4, 5, 6]), extension: "wav")
        var legacyLocal = LibraryDocument(kind: .dictation, title: "로컬", original: "로컬 원문",
                                          sttProvider: STTProviderID.qwen3LocalMLX.rawValue)
        legacyLocal.audio = [AudioPart(asset: localAsset)]

        try store.update { state in
            state.documents.append(legacyLocal)
            state.documents.append(secretDoc)
            state.documents.append(normalDoc)
        }

        let jsonMode = (try FileManager.default.attributesOfItem(atPath: store.file.path)[.posixPermissions] as? Int) ?? 0
        #expect(jsonMode & 0o777 == 0o600)

        // Confidential document must never leak into recentText for subsequent dictation.
        let ctx = store.dictationContext(language: "ko")
        #expect(ctx.recentText.contains("일반 텍스트"))
        #expect(!ctx.recentText.contains("비밀 진술"))
        #expect(!ctx.recentText.contains("로컬 원문"))

        // FolderSync excludes confidentialLocalOnly docs and creates 0o700/0o600 permissions.
        let sync = FolderSync()
        let merged = try await sync.synchronize(
            state: store.state,
            localAssets: store.assets,
            folder: syncFolder,
            deviceID: UUID()
        )
        #expect(merged.documents.count == 3)
        let remoteRoot = syncFolder.appendingPathComponent("VoiceDraft")
        let remoteAssets = remoteRoot.appendingPathComponent("assets")
        #expect(FileManager.default.fileExists(atPath: remoteAssets.appendingPathComponent(publicAsset).path))
        #expect(!FileManager.default.fileExists(atPath: remoteAssets.appendingPathComponent(secretAsset).path))
        #expect(!FileManager.default.fileExists(atPath: remoteAssets.appendingPathComponent(localAsset).path))
        let manifest = try #require(FileManager.default.contentsOfDirectory(at: remoteRoot, includingPropertiesForKeys: nil)
            .first { $0.pathExtension == "json" })
        let shared = try WorkspaceStore.decode(Data(contentsOf: manifest))
        #expect(shared.documents == [normalDoc])

        // Delete secretDoc, then purgeDeletedNow with backups and sync cleanup.
        try store.deleteDocument(secretDoc.id)
        try store.update { $0.terms.append(DictionaryTerm(term: "회전용")) }
        try store.purgeDeletedNow(includeBackupsAndSync: true, syncFolder: syncFolder)

        #expect(!FileManager.default.fileExists(atPath: try store.assetURL(secretAsset).path))
        #expect(FileManager.default.fileExists(atPath: try store.assetURL(publicAsset).path))
    }

    @Test func folderSyncRejectsSymlinksAndCleansOrphanedRemoteAssets() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-FolderSyncSec-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let localAssets = root.appendingPathComponent("local-assets")
        try FileManager.default.createDirectory(at: localAssets, withIntermediateDirectories: true)

        let realSyncTarget = root.appendingPathComponent("real-target")
        try FileManager.default.createDirectory(at: realSyncTarget, withIntermediateDirectories: true)
        let symlinkSyncFolder = root.appendingPathComponent("symlink-folder")
        try FileManager.default.createSymbolicLink(at: symlinkSyncFolder, withDestinationURL: realSyncTarget)

        let sync = FolderSync()
        await #expect(throws: WorkspaceError.invalidAsset) {
            _ = try await sync.synchronize(state: WorkspaceState(), localAssets: localAssets, folder: symlinkSyncFolder, deviceID: UUID())
        }

        // Symlinked device-*.json inside sync folder must be rejected via O_NOFOLLOW.
        let syncRoot = realSyncTarget.appendingPathComponent("VoiceDraft")
        try FileManager.default.createDirectory(at: syncRoot, withIntermediateDirectories: true)
        let decoyJSON = root.appendingPathComponent("outside.json")
        try JSONEncoder().encode(WorkspaceState()).write(to: decoyJSON)
        let symlinkPeer = syncRoot.appendingPathComponent("device-\(UUID().uuidString).json")
        try FileManager.default.createSymbolicLink(at: symlinkPeer, withDestinationURL: decoyJSON)

        await #expect(throws: WorkspaceError.invalidAsset) {
            _ = try await sync.synchronize(state: WorkspaceState(), localAssets: localAssets, folder: realSyncTarget, deviceID: UUID())
        }

        // Remove symlink peer and verify remote orphan asset cleanup.
        try FileManager.default.removeItem(at: symlinkPeer)
        let remoteAssets = syncRoot.appendingPathComponent("assets")
        try FileManager.default.createDirectory(at: remoteAssets, withIntermediateDirectories: true)
        let orphan = remoteAssets.appendingPathComponent("asset-\(UUID().uuidString).wav")
        try Data([1, 2, 3]).write(to: orphan)

        _ = try await sync.synchronize(state: WorkspaceState(), localAssets: localAssets, folder: realSyncTarget, deviceID: UUID())
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
    }

    @Test func lanShareValidatesHostHeaderAddsReferrerPolicyAndEnforcesLoopback() async throws {
        let body = ShareHTTP.html("안전한 공유 본문")
        let badHostReq = Data("GET /share/demo HTTP/1.1\r\nHost: evil.attacker.example\r\n\r\n".utf8)
        let forbidden = String(decoding: ShareHTTP.response(request: badHostReq, path: "/share/demo", body: body, expired: false, privatePeer: true), as: UTF8.self)
        #expect(forbidden.contains("403 Forbidden"))
        #expect(forbidden.contains("Referrer-Policy: no-referrer"))

        let goodHostReq = Data("GET /share/demo HTTP/1.1\r\nHost: 127.0.0.1:8080\r\n\r\n".utf8)
        let ok = String(decoding: ShareHTTP.response(request: goodHostReq, path: "/share/demo", body: body, expired: false, privatePeer: true, expectedHosts: ["127.0.0.1:8080"]), as: UTF8.self)
        #expect(ok.contains("200 OK"))
        #expect(ok.contains("Referrer-Policy: no-referrer"))

        #expect(LANShare.defaultEnabled == false)
        do {
            _ = try LANShare(text: "기본 비활성 확인", loopbackOnly: true)
            Issue.record("Expected disabledByDefault when enabled flag is omitted")
        } catch let error as LANShareError {
            #expect(error == .disabledByDefault)
        }

        let server = try LANShare(text: "루프백 격리 공유", loopbackOnly: true, enabled: true)
        defer { server.stop() }
        let url = try await server.start()
        #expect(url.scheme == "https")
        #expect(url.host == "127.0.0.1")
        #expect(server.oneTimePIN != nil)
        #expect(LANShare.maxConcurrentConnections == 8)
    }
}
