import CryptoKit
import Darwin
import Foundation
@preconcurrency import Network
import Testing
@testable import VoiceDraftCore

@Suite struct VaultCryptoAndLANSecurityTests {
    @Test func vaultBackupCryptoAESGCMRoundTripNonceUniquenessAndFailClosedTamperRejection() throws {
        let key = VaultBackupCrypto.generateKeyData()
        let wrongKey = VaultBackupCrypto.generateKeyData()
        #expect(key.count == VaultBackupCrypto.keyByteCount)
        #expect(key != wrongKey)

        let plaintext = Data("VoiceDraft 한국어 비밀 백업 본문 300만 원 계약서 초안".utf8)
        let cipherOne = try VaultBackupCrypto.encrypt(plaintext, using: key)
        let cipherTwo = try VaultBackupCrypto.encrypt(plaintext, using: key)

        #expect(VaultBackupCrypto.isEncryptedArchive(cipherOne))
        #expect(!VaultBackupCrypto.isEncryptedArchive(plaintext))
        #expect(cipherOne != cipherTwo) // Unique 96-bit nonces per encryption.
        #expect(cipherOne.prefix(8) == Data(VaultBackupCrypto.magic))

        let decrypted = try VaultBackupCrypto.decrypt(cipherOne, using: key)
        #expect(decrypted == plaintext)

        // Wrong key must fail closed with authenticationFailed.
        #expect(throws: VaultCryptoError.authenticationFailed) {
            try VaultBackupCrypto.decrypt(cipherOne, using: wrongKey)
        }

        // Ciphertext/tag tamper must fail closed.
        var tamperedPayload = cipherOne
        tamperedPayload[tamperedPayload.count - 5] ^= 0xFF
        #expect(throws: VaultCryptoError.authenticationFailed) {
            try VaultBackupCrypto.decrypt(tamperedPayload, using: key)
        }

        // Nonce tamper must fail closed.
        var tamperedNonce = cipherOne
        tamperedNonce[VaultBackupCrypto.headerByteCount + 2] ^= 0x55
        #expect(throws: VaultCryptoError.authenticationFailed) {
            try VaultBackupCrypto.decrypt(tamperedNonce, using: key)
        }

        // Header AAD reserved byte tamper must fail closed.
        var tamperedHeader = cipherOne
        tamperedHeader[10] = 0x01
        #expect(throws: VaultCryptoError.authenticationFailed) {
            try VaultBackupCrypto.decrypt(tamperedHeader, using: key)
        }

        // Truncated payload must fail closed.
        let truncated = Data(cipherOne.prefix(VaultBackupCrypto.headerByteCount + 10))
        #expect(throws: VaultCryptoError.corruptedArchive) {
            try VaultBackupCrypto.decrypt(truncated, using: key)
        }

        // Short key must be rejected.
        #expect(throws: VaultCryptoError.invalidKeyLength) {
            try VaultBackupCrypto.encrypt(plaintext, using: Data([1, 2, 3]))
        }
    }

    @Test func workspaceBackupArchiveEnforces0600NoFollowZeroFallbackAndCandidateExclusion() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-VaultArchive-\(UUID().uuidString)")
        let localAssets = root.appendingPathComponent("local-assets", isDirectory: true)
        let recoveryDir = localAssets.appendingPathComponent("recovery", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        let restoreAssets = root.appendingPathComponent("restore-assets", isDirectory: true)
        try FileManager.default.createDirectory(at: localAssets, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: recoveryDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: restoreAssets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let audioName = "asset-\(UUID().uuidString).wav"
        let assetBytes = Data("RIFFsyntheticAudioPayload".utf8)
        try assetBytes.write(to: localAssets.appendingPathComponent(audioName))
        try Data("recovery-secret".utf8).write(to: recoveryDir.appendingPathComponent("orphan.wav"))

        var state = WorkspaceState()
        state.version = 2
        var doc = LibraryDocument(
            kind: .dictation,
            title: "암호화 백업 문서",
            original: "계약서 원문",
            result: "계약서 정리본"
        )
        doc.audio = [AudioPart(asset: audioName, duration: 12.0)]
        state.documents = [doc]
        state.dictionaryCandidates = [
            DictionaryCandidate(operationID: UUID(), appBundleID: "com.apple.Notes", rawSpan: "원본오타", polishedSpan: "원본오타", replacement: "개인수정", occurrences: 3)
        ]

        let key = VaultBackupCrypto.generateKeyData()
        let wrongKey = VaultBackupCrypto.generateKeyData()

        try WorkspaceBackupArchive.exportDirectory(
            state: state,
            localAssets: localAssets,
            to: backupDir,
            encrypted: true,
            vaultKey: key,
            trustedDestBase: root
        )

        let manifestURL = backupDir.appendingPathComponent(WorkspaceBackupArchive.encryptedManifestFilename)
        let encryptedAssetURL = backupDir.appendingPathComponent("assets/\(audioName).vdvault")
        #expect(FileManager.default.fileExists(atPath: manifestURL.path))
        #expect(FileManager.default.fileExists(atPath: encryptedAssetURL.path))
        #expect(!FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("library.json").path))
        #expect(!FileManager.default.fileExists(atPath: backupDir.appendingPathComponent("assets/recovery").path))

        // Verify 0o600 permissions on encrypted manifest and asset files.
        var manifestStat = Darwin.stat()
        #expect(Darwin.lstat(manifestURL.path, &manifestStat) == 0)
        #expect((manifestStat.st_mode & 0o777) == 0o600)
        var assetStat = Darwin.stat()
        #expect(Darwin.lstat(encryptedAssetURL.path, &assetStat) == 0)
        #expect((assetStat.st_mode & 0o777) == 0o600)

        // Zero plaintext fallback: tampered archive fails closed even when plaintext library.json exists alongside.
        try Data("{\"version\":2}".utf8).write(to: backupDir.appendingPathComponent("library.json"))
        #expect(throws: VaultCryptoError.missingVaultKey) {
            try WorkspaceBackupArchive.importDirectory(
                from: backupDir,
                into: restoreAssets,
                vaultKey: nil,
                allowPlaintext: true,
                trustedSourceBase: root,
                trustedAssetsBase: root
            )
        }
        #expect(throws: VaultCryptoError.authenticationFailed) {
            try WorkspaceBackupArchive.importDirectory(
                from: backupDir,
                into: restoreAssets,
                vaultKey: wrongKey,
                allowPlaintext: true,
                trustedSourceBase: root,
                trustedAssetsBase: root
            )
        }
        try FileManager.default.removeItem(at: backupDir.appendingPathComponent("library.json"))

        // decodeBackupData never falls back to plaintext on encrypted payloads and enforces requireEncrypted.
        let encryptedBytes = try Data(contentsOf: manifestURL)
        #expect(throws: VaultCryptoError.authenticationFailed) {
            try WorkspaceStore.decodeBackupData(encryptedBytes, vaultKey: wrongKey, requireEncrypted: false)
        }
        #expect(throws: VaultCryptoError.notEncryptedArchive) {
            try WorkspaceStore.decodeBackupData(Data("{\"version\":2}".utf8), vaultKey: key, requireEncrypted: true)
        }

        // Valid decrypt restores documents + assets while keeping EditMonitor candidates strictly empty.
        let restored = try WorkspaceBackupArchive.importDirectory(
            from: backupDir,
            into: restoreAssets,
            vaultKey: key,
            allowPlaintext: false,
            trustedSourceBase: root,
            trustedAssetsBase: root
        )
        #expect(restored.documents.count == 1)
        #expect(restored.documents[0].title == "암호화 백업 문서")
        #expect(restored.dictionaryCandidates.isEmpty)
        #expect(try Data(contentsOf: restoreAssets.appendingPathComponent(audioName)) == assetBytes)

        // O_NOFOLLOW rejects symlinked encrypted manifest.
        let symlinkBackupDir = root.appendingPathComponent("symlink-backup", isDirectory: true)
        try FileManager.default.createDirectory(at: symlinkBackupDir, withIntermediateDirectories: true)
        let decoyFile = root.appendingPathComponent("decoy.vdvault")
        try encryptedBytes.write(to: decoyFile)
        try FileManager.default.createSymbolicLink(
            at: symlinkBackupDir.appendingPathComponent(WorkspaceBackupArchive.encryptedManifestFilename),
            withDestinationURL: decoyFile
        )
        #expect(throws: WorkspaceError.invalidAsset) {
            try WorkspaceBackupArchive.importDirectory(
                from: symlinkBackupDir,
                into: restoreAssets,
                vaultKey: key,
                trustedSourceBase: root,
                trustedAssetsBase: root
            )
        }
    }

    @Test func transactionalImportLeavesZeroPartialAssetsWhenLaterAssetFailsValidationOrAuth() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-VaultTx-\(UUID().uuidString)")
        let sourceAssets = root.appendingPathComponent("source-assets", isDirectory: true)
        let backupDir = root.appendingPathComponent("backup", isDirectory: true)
        let restoreAssets = root.appendingPathComponent("restore-assets", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceAssets, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: restoreAssets, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let assetA = "asset-a-\(UUID().uuidString).wav"
        let assetB = "asset-b-\(UUID().uuidString).wav"
        let bytesA = Data("audio-A-payload".utf8)
        let bytesB = Data("audio-B-payload".utf8)
        try bytesA.write(to: sourceAssets.appendingPathComponent(assetA))
        try bytesB.write(to: sourceAssets.appendingPathComponent(assetB))

        var state = WorkspaceState()
        state.version = 2
        var doc = LibraryDocument(kind: .meeting, title: "트랜잭션 검증", original: "원문", result: "결과")
        doc.audio = [
            AudioPart(asset: assetA, duration: 5.0),
            AudioPart(asset: assetB, duration: 6.0)
        ]
        state.documents = [doc]

        let key = VaultBackupCrypto.generateKeyData()
        try WorkspaceBackupArchive.exportDirectory(
            state: state,
            localAssets: sourceAssets,
            to: backupDir,
            encrypted: true,
            vaultKey: key,
            trustedDestBase: root
        )

        let encryptedBURL = backupDir.appendingPathComponent("assets/\(assetB).vdvault")
        let validEncryptedB = try Data(contentsOf: encryptedBURL)

        // Case A: Tamper asset B -> authenticationFailed and ZERO files installed into restoreAssets.
        var tamperedB = validEncryptedB
        tamperedB[tamperedB.count - 1] ^= 0xFF
        try tamperedB.write(to: encryptedBURL)
        #expect(throws: VaultCryptoError.authenticationFailed) {
            try WorkspaceBackupArchive.importDirectory(
                from: backupDir,
                into: restoreAssets,
                vaultKey: key,
                allowPlaintext: false,
                trustedSourceBase: root,
                trustedAssetsBase: root
            )
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: restoreAssets.path).isEmpty)

        // Case B: Missing asset B -> missingAsset and ZERO files installed.
        try FileManager.default.removeItem(at: encryptedBURL)
        #expect(throws: WorkspaceError.missingAsset) {
            try WorkspaceBackupArchive.importDirectory(
                from: backupDir,
                into: restoreAssets,
                vaultKey: key,
                allowPlaintext: false,
                trustedSourceBase: root,
                trustedAssetsBase: root
            )
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: restoreAssets.path).isEmpty)

        // Case C: Symlinked asset B -> invalidAsset and ZERO files installed.
        let decoyURL = root.appendingPathComponent("symlink-target.vdvault")
        try validEncryptedB.write(to: decoyURL)
        try FileManager.default.createSymbolicLink(at: encryptedBURL, withDestinationURL: decoyURL)
        #expect(throws: WorkspaceError.invalidAsset) {
            try WorkspaceBackupArchive.importDirectory(
                from: backupDir,
                into: restoreAssets,
                vaultKey: key,
                allowPlaintext: false,
                trustedSourceBase: root,
                trustedAssetsBase: root
            )
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: restoreAssets.path).isEmpty)

        // Restore valid asset B, then test Case D: existing asset A + tampered asset A archive must STILL authenticate and fail closed without installing asset B.
        try FileManager.default.removeItem(at: encryptedBURL)
        try validEncryptedB.write(to: encryptedBURL)
        let encryptedAURL = backupDir.appendingPathComponent("assets/\(assetA).vdvault")
        let validEncryptedA = try Data(contentsOf: encryptedAURL)
        try Data("preexisting-A".utf8).write(to: restoreAssets.appendingPathComponent(assetA))

        var tamperedA = validEncryptedA
        tamperedA[tamperedA.count - 1] ^= 0xAA
        try tamperedA.write(to: encryptedAURL)
        #expect(throws: VaultCryptoError.authenticationFailed) {
            try WorkspaceBackupArchive.importDirectory(
                from: backupDir,
                into: restoreAssets,
                vaultKey: key,
                allowPlaintext: false,
                trustedSourceBase: root,
                trustedAssetsBase: root
            )
        }
        #expect(!FileManager.default.fileExists(atPath: restoreAssets.appendingPathComponent(assetB).path))
        #expect(try Data(contentsOf: restoreAssets.appendingPathComponent(assetA)) == Data("preexisting-A".utf8))

        // Valid asset A succeeds cleanly.
        try validEncryptedA.write(to: encryptedAURL)
        let imported = try WorkspaceBackupArchive.importDirectory(
            from: backupDir,
            into: restoreAssets,
            vaultKey: key,
            allowPlaintext: false,
            trustedSourceBase: root,
            trustedAssetsBase: root
        )
        #expect(imported.documents.count == 1)
        #expect(try Data(contentsOf: restoreAssets.appendingPathComponent(assetB)) == bytesB)
    }

    @Test func errorSanitizerRedactsPINAndMapsVaultAndLANErrors() {
        let raw = "Request failed X-VoiceDraft-PIN: 654321 pin=998877 https://127.0.0.1:8443/share/abc?pin=112233 at /tmp/voicedraft-test/Library/Application Support/VoiceDraft/library.vdvault"
        let sanitized = ErrorSanitizer.sanitize(raw)
        #expect(!sanitized.contains("654321"))
        #expect(!sanitized.contains("998877"))
        #expect(!sanitized.contains("112233"))
        #expect(!sanitized.contains("/tmp/voicedraft-test"))
        #expect(sanitized.contains("[REDACTED]"))

        #expect(ErrorSanitizer.diagnosticCode(for: VaultCryptoError.authenticationFailed) == "VAULT_AUTH_FAILED")
        #expect(ErrorSanitizer.diagnosticCode(for: LANShareError.disabledByDefault) == "LAN_SHARE_DISABLED")
        #expect(ErrorSanitizer.userMessage(for: VaultCryptoError.authenticationFailed).contains("[VAULT_AUTH_FAILED]"))
        #expect(ErrorSanitizer.userMessage(for: LANShareError.confidentialBlocked).contains("[LAN_SHARE_CONFIDENTIAL]"))
    }

    @Test func lanShareOneTimePINConstantTimeExpiryLockoutAndPSKLoopbackTLS() async throws {
        // Default disabled guard.
        #expect(LANShare.defaultEnabled == false)
        do {
            _ = try LANShare(text: "기본 비활성 확인", loopbackOnly: true)
            Issue.record("Expected disabledByDefault when enabled is omitted")
        } catch let error as LANShareError {
            #expect(error == .disabledByDefault)
        }

        // Constant-time equal check.
        #expect(LANSharePINAuthenticator.constantTimeEqual(Data("123456".utf8), Data("123456".utf8)))
        #expect(!LANSharePINAuthenticator.constantTimeEqual(Data("123456".utf8), Data("123457".utf8)))
        #expect(!LANSharePINAuthenticator.constantTimeEqual(Data("123456".utf8), Data("12345".utf8)))

        // PIN never leaked in CustomStringConvertible / CustomDebugStringConvertible.
        let now = Date(timeIntervalSince1970: 1_765_500_000)
        let (auth, pin) = LANSharePINAuthenticator.make(pinLifetime: 120, maxFailedAttempts: 5, lockoutDuration: 300, now: now)
        #expect(pin.count == 6)
        #expect(!auth.description.contains(pin))
        #expect(!auth.debugDescription.contains(pin))

        let body = ShareHTTP.html("공유 문서 본문")
        let path = "/share/test-pin"

        // Query string ?pin= is rejected (400 Bad Request) without consuming attempts.
        let queryLeakReq = Data("GET \(path)?pin=\(pin) HTTP/1.1\r\nHost: 127.0.0.1:8443\r\n\r\n".utf8)
        let queryLeakRes = String(decoding: ShareHTTP.response(
            request: queryLeakReq, path: path, body: body, expired: false, privatePeer: true,
            expectedHosts: ["127.0.0.1:8443"], pinAuthenticator: auth, now: now
        ), as: UTF8.self)
        #expect(queryLeakRes.contains("400 Bad Request"))

        // Missing PIN returns 401 with POST form prompt.
        let noPINReq = Data("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:8443\r\n\r\n".utf8)
        let noPINRes = String(decoding: ShareHTTP.response(
            request: noPINReq, path: path, body: body, expired: false, privatePeer: true,
            expectedHosts: ["127.0.0.1:8443"], pinAuthenticator: auth, now: now
        ), as: UTF8.self)
        #expect(noPINRes.contains("401 Unauthorized"))

        // 4 failed PIN attempts return 401; 5th failed attempt locks out with 429 + Retry-After.
        for attempt in 1...4 {
            let badReq = Data("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:8443\r\nX-VoiceDraft-PIN: 000000\r\n\r\n".utf8)
            let badRes = String(decoding: ShareHTTP.response(
                request: badReq, path: path, body: body, expired: false, privatePeer: true,
                expectedHosts: ["127.0.0.1:8443"], pinAuthenticator: auth, now: now.addingTimeInterval(Double(attempt))
            ), as: UTF8.self)
            #expect(badRes.contains("401 Unauthorized"))
        }
        let lockReq = Data("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:8443\r\nX-VoiceDraft-PIN: 000000\r\n\r\n".utf8)
        let lockRes = String(decoding: ShareHTTP.response(
            request: lockReq, path: path, body: body, expired: false, privatePeer: true,
            expectedHosts: ["127.0.0.1:8443"], pinAuthenticator: auth, now: now.addingTimeInterval(5)
        ), as: UTF8.self)
        #expect(lockRes.contains("429 Too Many Requests"))
        #expect(lockRes.contains("Retry-After: 300"))

        // Even the real PIN is blocked during lockout window.
        let validDuringLock = Data("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:8443\r\nX-VoiceDraft-PIN: \(pin)\r\n\r\n".utf8)
        let lockedValidRes = String(decoding: ShareHTTP.response(
            request: validDuringLock, path: path, body: body, expired: false, privatePeer: true,
            expectedHosts: ["127.0.0.1:8443"], pinAuthenticator: auth, now: now.addingTimeInterval(10)
        ), as: UTF8.self)
        #expect(lockedValidRes.contains("429 Too Many Requests"))

        // Fresh authenticator: expiry test (410 Gone) + valid POST form submission + one-time consumption (410 on replay).
        let (expiredAuth, expiredPIN) = LANSharePINAuthenticator.make(pinLifetime: 30, now: now)
        let expiredReq = Data("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:8443\r\nX-VoiceDraft-PIN: \(expiredPIN)\r\n\r\n".utf8)
        let expiredRes = String(decoding: ShareHTTP.response(
            request: expiredReq, path: path, body: body, expired: false, privatePeer: true,
            expectedHosts: ["127.0.0.1:8443"], pinAuthenticator: expiredAuth, now: now.addingTimeInterval(31)
        ), as: UTF8.self)
        #expect(expiredRes.contains("410 Gone"))

        let (oneTimeAuth, oneTimePIN) = LANSharePINAuthenticator.make(pinLifetime: 180, now: now)
        let formBody = "pin=\(oneTimePIN)"
        let postReq = Data("POST \(path) HTTP/1.1\r\nHost: 127.0.0.1:8443\r\nContent-Type: application/x-www-form-urlencoded\r\nContent-Length: \(formBody.utf8.count)\r\n\r\n\(formBody)".utf8)
        let okRes = String(decoding: ShareHTTP.response(
            request: postReq, path: path, body: body, expired: false, privatePeer: true,
            expectedHosts: ["127.0.0.1:8443"], pinAuthenticator: oneTimeAuth, now: now
        ), as: UTF8.self)
        #expect(okRes.contains("200 OK"))
        #expect(okRes.contains("공유 문서 본문"))
        #expect(oneTimeAuth.isConsumed)

        let replayReq = Data("GET \(path) HTTP/1.1\r\nHost: 127.0.0.1:8443\r\nX-VoiceDraft-PIN: \(oneTimePIN)\r\n\r\n".utf8)
        let replayRes = String(decoding: ShareHTTP.response(
            request: replayReq, path: path, body: body, expired: false, privatePeer: true,
            expectedHosts: ["127.0.0.1:8443"], pinAuthenticator: oneTimeAuth, now: now.addingTimeInterval(1)
        ), as: UTF8.self)
        #expect(replayRes.contains("410 Gone"))

        // Real Network.framework TLS-PSK loopback round-trip + clean teardown.
        let server = try LANShare(text: "TLS 루프백 안전 본문 <tag>", loopbackOnly: true, enabled: true, requirePIN: true)
        defer { server.stop() }
        let url = try await server.start()
        let livePIN = try #require(server.oneTimePIN)
        let clientTLS = try #require(server.makeClientTLSOptions())
        let port = try #require(url.port.flatMap { NWEndpoint.Port(rawValue: UInt16($0)) })
        let connection = NWConnection(host: .ipv4(.loopback), port: port, using: NWParameters(tls: clientTLS, tcp: NWProtocolTCP.Options()))
        defer { connection.cancel() }

        let responseBytes = try await performSingleTLSRequest(
            connection: connection,
            request: Data("GET \(url.path) HTTP/1.1\r\nHost: 127.0.0.1:\(url.port ?? 0)\r\nX-VoiceDraft-PIN: \(livePIN)\r\nConnection: close\r\n\r\n".utf8)
        )
        let responseText = String(decoding: responseBytes, as: UTF8.self)
        #expect(responseText.contains("200 OK"))
        #expect(responseText.contains("&lt;tag&gt;"))

        server.stop()
        #expect(server.oneTimePIN == nil)
    }

    private func performSingleTLSRequest(connection: NWConnection, request: Data) async throws -> Data {
        final class Runner: @unchecked Sendable {
            private let lock = NSLock()
            private let connection: NWConnection
            private let request: Data
            private var continuation: CheckedContinuation<Data, any Error>?
            private var collected = Data()

            init(connection: NWConnection, request: Data, continuation: CheckedContinuation<Data, any Error>) {
                self.connection = connection
                self.request = request
                self.continuation = continuation
            }

            func start(on queue: DispatchQueue) {
                connection.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        self.connection.send(content: self.request, completion: .contentProcessed { sendErr in
                            if let sendErr {
                                self.finish(.failure(sendErr))
                            } else {
                                self.receiveLoop()
                            }
                        })
                    case .failed(let err):
                        self.finish(.failure(err))
                    case .cancelled:
                        let current = self.lock.withLock { self.collected }
                        if !current.isEmpty {
                            self.finish(.success(current))
                        } else {
                            self.finish(.failure(CancellationError()))
                        }
                    default:
                        break
                    }
                }
                connection.start(queue: queue)
            }

            private func receiveLoop() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, isComplete, error in
                    let current: Data = self.lock.withLock {
                        if let data { self.collected.append(data) }
                        return self.collected
                    }
                    if isComplete {
                        self.finish(.success(current))
                    } else if let error {
                        if !current.isEmpty {
                            self.finish(.success(current))
                        } else {
                            self.finish(.failure(error))
                        }
                    } else {
                        self.receiveLoop()
                    }
                }
            }

            private func finish(_ result: Result<Data, any Error>) {
                connection.stateUpdateHandler = nil
                let cont: CheckedContinuation<Data, any Error>? = lock.withLock {
                    let c = continuation
                    continuation = nil
                    return c
                }
                cont?.resume(with: result)
            }
        }

        return try await withCheckedThrowingContinuation { continuation in
            let runner = Runner(connection: connection, request: request, continuation: continuation)
            runner.start(on: DispatchQueue(label: "VoiceDraft.TestPSKClient"))
        }
    }
}
