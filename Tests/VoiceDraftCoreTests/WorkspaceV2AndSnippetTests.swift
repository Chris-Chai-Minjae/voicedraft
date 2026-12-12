import Darwin
import Foundation
import Testing
@testable import VoiceDraftCore

@Suite struct WorkspaceV2AndSnippetTests {
    @Test func v1MigrationCreates0600BackupAndRestorePreservesV2Arrays() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-WSv2-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        // Seed a legacy v1 library.json without v2 keys.
        let legacyDocID = UUID()
        let v1JSON = #"""
        {
          "version": 1,
          "documents": [
            {
              "id": "\#(legacyDocID.uuidString)",
              "updatedAt": 0,
              "createdAt": 0,
              "kind": "dictation",
              "title": "v1 문서",
              "original": "원본",
              "result": "결과"
            }
          ],
          "terms": [],
          "commands": [],
          "profiles": [],
          "memories": [],
          "clips": [],
          "deleted": []
        }
        """#
        let libraryURL = root.appendingPathComponent("library.json")
        try Data(v1JSON.utf8).write(to: libraryURL)

        let store = await MainActor.run { WorkspaceStore(directory: root) }
        await MainActor.run {
            #expect(store.loadError == nil)
            #expect(store.state.version == 1)
            #expect(store.state.documents.first?.id == legacyDocID)
        }

        let snippet = SnippetRule(trigger: "계좌번호 안내", expansion: "신한 110-123-456789")
        let style = AppStyleRule(bundleID: "com.tinyspeck.slackmacgap", appName: "Slack", preset: .casualWithEmoji)
        try await MainActor.run {
            try store.upsertSnippet(snippet)
            try store.upsertAppStyle(style)
            try store.purgeDeletedNow()
        }

        await MainActor.run {
            #expect(store.state.version == 2)
            #expect(FileManager.default.fileExists(atPath: store.v1BackupFile.path))
        }

        // Verify v1-backup.json and library.json have 0o600 permissions.
        var st = Darwin.stat()
        let v1BackupPath = await MainActor.run { store.v1BackupFile.path }
        #expect(Darwin.lstat(v1BackupPath, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)
        #expect(Darwin.lstat(libraryURL.path, &st) == 0)
        #expect((st.st_mode & 0o777) == 0o600)

        // Mutate state, then restore backup and confirm v2 snippets & appStyles survive intact.
        try await MainActor.run {
            try store.deleteSnippet(snippet.id)
            #expect(store.state.snippets.isEmpty)
            try store.restoreBackup()
            #expect(store.state.snippets.count == 1)
            #expect(store.state.appStyles.count == 1)
            #expect(store.state.deleted[snippet.id] == nil)
        }
    }

    @Test func oNoFollowRejectsSymlinksAndFolderSyncExcludesDictionaryCandidates() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Sym-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let target = dir.appendingPathComponent("real.txt")
        let symlink = dir.appendingPathComponent("link.txt")
        try Data("secret".utf8).write(to: target)
        try FileManager.default.createSymbolicLink(at: symlink, withDestinationURL: target)

        #expect(throws: WorkspaceError.invalidAsset) {
            _ = try PrivateAtomicFileIO.readRegularFileNoFollow(symlink, maxBytes: 1024)
        }
        #expect(throws: WorkspaceError.invalidAsset) {
            try PrivateAtomicFileIO.writeAtomicPrivateFile(Data("x".utf8), to: symlink)
        }

        // FolderSync must merge v2 snippets/appStyles while stripping dictionaryCandidates.
        let localDir = dir.appendingPathComponent("local")
        let syncFolder = dir.appendingPathComponent("sync")
        let store = await MainActor.run { WorkspaceStore(directory: localDir) }
        try await MainActor.run {
            try store.update { state in
                state.snippets.append(SnippetRule(trigger: "이메일 서명", expansion: "감사합니다."))
                state.appStyles.append(AppStyleRule(bundleID: "com.apple.Notes", appName: "Notes", preset: .conciseDirect))
                state.dictionaryCandidates.append(
                    DictionaryCandidate(operationID: UUID(), appBundleID: "com.apple.Notes", rawSpan: "에이피아이", polishedSpan: "API", replacement: "API")
                )
            }
        }
        let deviceID = UUID()
        let (stateSnapshot, assetsURL) = await MainActor.run { (store.state, store.assets) }
        let syncedState = try await FolderSync().synchronize(
            state: stateSnapshot,
            localAssets: assetsURL,
            folder: syncFolder,
            deviceID: deviceID
        )
        #expect(syncedState.snippets.count == 1)
        #expect(syncedState.appStyles.count == 1)

        let peerFile = syncFolder.appendingPathComponent("VoiceDraft/device-\(deviceID.uuidString).json")
        let peerData = try PrivateAtomicFileIO.readRegularFileNoFollow(peerFile, maxBytes: 64_000_000)
        let peerState = try WorkspaceStore.decode(peerData)
        #expect(peerState.snippets.count == 1)
        #expect(peerState.appStyles.count == 1)
        #expect(peerState.dictionaryCandidates.isEmpty)
    }

    @Test func recoveryRetryIndexTracksAttemptsAndSweepsExpired() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Retry-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RecoveryAudioStore(baseDirectory: dir)
        let opID = UUID()
        let writer = try store.beginWriter(operationID: opID)
        let samples = [Float](repeating: 0.05, count: 320)
        _ = try samples.withUnsafeBufferPointer { try writer.appendFloat32Samples($0) }
        let receipt = try writer.finish()

        let record = RecoveryRetryRecord(
            receipt: receipt,
            providerID: STTProviderID.elevenLabsScribe.rawValue,
            language: "ko",
            confidentialLocalOnly: false,
            ttlHours: 24
        )
        try store.saveRetryRecord(record)
        try store.recordRetryAttempt(operationID: opID, errorCode: "http_401")

        let loaded = try store.loadRetryRecords()
        #expect(loaded.count == 1)
        #expect(loaded.first?.operationID == opID)
        #expect(loaded.first?.attemptCount == 1)
        #expect(loaded.first?.lastErrorCode == "http_401")

        try store.removeRetryRecord(operationID: opID)
        #expect(try store.loadRetryRecords().isEmpty)
    }

    @Test func snippetEngineNormalizesTrailingPunctuationAndSkipsSubstringsAndRecursion() {
        let shortRule = SnippetRule(trigger: "서명", expansion: "홍길동 드림")
        let longRule = SnippetRule(trigger: "이메일 서명", expansion: "법률 사무소 담당자 드림")
        let recursiveRule = SnippetRule(trigger: "전체 서명", expansion: "서명 끝")
        let disabledRule = SnippetRule(trigger: "비활성 트리거", expansion: "안됨", enabled: false)

        let rules = [shortRule, longRule, recursiveRule, disabledRule]

        // Standalone utterance with trailing punctuation matches cleanly.
        #expect(SnippetEngine.match("  이메일   서명!! ", rules: rules)?.expandedText == "법률 사무소 담당자 드림")
        #expect(SnippetEngine.match("서명.", rules: rules)?.expandedText == "홍길동 드림")

        // Partial substring inside longer sentence never matches.
        #expect(SnippetEngine.match("어제 이메일 서명 보냈습니다.", rules: rules) == nil)

        // Disabled rule never matches.
        #expect(SnippetEngine.match("비활성 트리거", rules: rules) == nil)

        // Non-recursive expansion does not re-expand matched text.
        #expect(SnippetEngine.match("전체 서명?", rules: rules)?.expandedText == "서명 끝")
    }
}
