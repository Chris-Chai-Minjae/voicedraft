import CryptoKit
import Darwin
import Foundation

public enum VaultCryptoError: Error, LocalizedError, Equatable, Sendable {
    case invalidKeyLength
    case notEncryptedArchive
    case unsupportedVersion
    case corruptedArchive
    case authenticationFailed
    case missingVaultKey
    case encryptionFailed

    public var errorDescription: String? {
        switch self {
        case .invalidKeyLength:
            return "백업 암호화 키 형식이 올바르지 않습니다."
        case .notEncryptedArchive:
            return "암호화된 백업 파일이 아닙니다."
        case .unsupportedVersion:
            return "지원하지 않는 암호화 백업 형식입니다."
        case .corruptedArchive:
            return "암호화된 백업 파일이 손상되었습니다."
        case .authenticationFailed:
            return "백업 복호화 검증에 실패했습니다. 키가 다르거나 파일이 변조되었습니다."
        case .missingVaultKey:
            return "Keychain에서 백업 복호화 키를 찾을 수 없습니다."
        case .encryptionFailed:
            return "백업 데이터를 암호화하지 못했습니다."
        }
    }
}

public enum VaultBackupCrypto {
    public static let keyByteCount = 32
    public static let nonceByteCount = 12
    public static let tagByteCount = 16
    public static let magic: [UInt8] = [0x56, 0x44, 0x56, 0x41, 0x55, 0x4C, 0x54, 0x31] // "VDVAULT1"
    public static let formatVersion: UInt8 = 0x01
    public static let aes256GCMAlgorithmID: UInt8 = 0x01
    public static let headerByteCount = 12

    private static let fixedHeader = Data(magic + [formatVersion, aes256GCMAlgorithmID, 0x00, 0x00])

    public static func generateKeyData() -> Data {
        let key = SymmetricKey(size: .bits256)
        return key.withUnsafeBytes { Data($0) }
    }

    public static func isEncryptedArchive(_ data: Data) -> Bool {
        data.count >= magic.count && data.starts(with: magic)
    }

    public static func encrypt(_ plaintext: Data, using keyData: Data) throws -> Data {
        guard keyData.count == keyByteCount else {
            throw VaultCryptoError.invalidKeyLength
        }
        let symmetricKey = SymmetricKey(data: keyData)
        let nonce = AES.GCM.Nonce()
        let sealedBox: AES.GCM.SealedBox
        do {
            sealedBox = try AES.GCM.seal(plaintext, using: symmetricKey, nonce: nonce, authenticating: fixedHeader)
        } catch {
            throw VaultCryptoError.encryptionFailed
        }
        guard let combined = sealedBox.combined else {
            throw VaultCryptoError.encryptionFailed
        }
        var archive = Data(capacity: headerByteCount + combined.count)
        archive.append(fixedHeader)
        archive.append(combined)
        return archive
    }

    public static func decrypt(_ archive: Data, using keyData: Data) throws -> Data {
        guard keyData.count == keyByteCount else {
            throw VaultCryptoError.invalidKeyLength
        }
        guard archive.count >= headerByteCount else {
            throw VaultCryptoError.notEncryptedArchive
        }
        let header = archive.prefix(headerByteCount)
        guard header.starts(with: magic) else {
            throw VaultCryptoError.notEncryptedArchive
        }
        let headerBytes = [UInt8](header)
        guard headerBytes[8] == formatVersion, headerBytes[9] == aes256GCMAlgorithmID else {
            throw VaultCryptoError.unsupportedVersion
        }
        guard headerBytes[10] == 0x00, headerBytes[11] == 0x00 else {
            throw VaultCryptoError.authenticationFailed
        }
        let payload = archive.dropFirst(headerByteCount)
        guard payload.count >= nonceByteCount + tagByteCount else {
            throw VaultCryptoError.corruptedArchive
        }
        let symmetricKey = SymmetricKey(data: keyData)
        do {
            let sealedBox = try AES.GCM.SealedBox(combined: payload)
            return try AES.GCM.open(sealedBox, using: symmetricKey, authenticating: header)
        } catch {
            throw VaultCryptoError.authenticationFailed
        }
    }
}

public enum WorkspaceBackupArchive {
    public static let encryptedManifestFilename = "library.vdvault"
    public static let plaintextManifestFilename = "library.json"
    public static let encryptedAssetSuffix = ".vdvault"
    private static let maxManifestPlaintextBytes = 64_000_000
    private static let maxManifestArchiveBytes = 64_000_256
    private static let maxAssetArchiveBytes = 1_073_742_848

    public static func exportDirectory(
        state: WorkspaceState,
        localAssets: URL,
        to backupDirectory: URL,
        encrypted: Bool,
        vaultKey: Data?,
        trustedDestBase: URL? = nil
    ) throws {
        try PrivateAtomicFileIO.assertDirectoryNotSymlink(localAssets)
        try PrivateAtomicFileIO.ensurePrivateDirectory(backupDirectory, trustedBase: trustedDestBase, permissions: 0o700)
        let destAssets = backupDirectory.appendingPathComponent("assets", isDirectory: true)
        try PrivateAtomicFileIO.ensurePrivateDirectory(destAssets, trustedBase: backupDirectory, permissions: 0o700)

        // Never export device-local EditMonitor candidates in backups.
        var exported = state
        exported.dictionaryCandidates = []
        try exported.validate()

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let manifestPlaintext = try encoder.encode(exported)
        guard manifestPlaintext.count <= maxManifestPlaintextBytes else {
            throw WorkspaceError.invalidArchive
        }

        let assetNames = referencedAssetNames(exported)
        for name in assetNames {
            guard WorkspaceState.validAssetName(name) else {
                throw WorkspaceError.invalidAsset
            }
        }

        if encrypted {
            guard let vaultKey else {
                throw VaultCryptoError.missingVaultKey
            }
            let encryptedManifest = try VaultBackupCrypto.encrypt(manifestPlaintext, using: vaultKey)
            let manifestURL = backupDirectory.appendingPathComponent(encryptedManifestFilename)
            try PrivateAtomicFileIO.writeAtomicPrivateFile(
                encryptedManifest,
                to: manifestURL,
                permissions: 0o600,
                trustedBase: backupDirectory
            )

            for name in assetNames {
                let source = localAssets.appendingPathComponent(name)
                guard case .present(let mode) = try PrivateAtomicFileIO.probeItemNoFollow(source), mode == S_IFREG else {
                    continue
                }
                let plainAsset = try PrivateAtomicFileIO.readRegularFileNoFollow(
                    source,
                    maxBytes: 1_073_741_824,
                    trustedBase: localAssets
                )
                let encryptedAsset = try VaultBackupCrypto.encrypt(plainAsset, using: vaultKey)
                let destURL = destAssets.appendingPathComponent(name + encryptedAssetSuffix)
                try PrivateAtomicFileIO.writeAtomicPrivateFile(
                    encryptedAsset,
                    to: destURL,
                    permissions: 0o600,
                    trustedBase: backupDirectory
                )
            }
        } else {
            let manifestURL = backupDirectory.appendingPathComponent(plaintextManifestFilename)
            try PrivateAtomicFileIO.writeAtomicPrivateFile(
                manifestPlaintext,
                to: manifestURL,
                permissions: 0o600,
                trustedBase: backupDirectory
            )

            for name in assetNames {
                let source = localAssets.appendingPathComponent(name)
                guard case .present(let mode) = try PrivateAtomicFileIO.probeItemNoFollow(source), mode == S_IFREG else {
                    continue
                }
                let destURL = destAssets.appendingPathComponent(name)
                try PrivateAtomicFileIO.copyOwnedRegularFile(
                    from: source,
                    to: destURL,
                    permissions: 0o600,
                    trustedSourceBase: localAssets,
                    trustedDestBase: backupDirectory
                )
            }
        }
    }

    public struct StagedImport: Sendable {
        public let state: WorkspaceState
        fileprivate let stagingDirectory: URL?
        public let assetsToInstall: [String]

        public func cleanup() {
            guard let stagingDirectory else { return }
            try? FileManager.default.removeItem(at: stagingDirectory)
        }
    }

    public static func prepareImportDirectory(
        from backupDirectory: URL,
        into localAssets: URL,
        vaultKey: Data?,
        allowPlaintext: Bool = true,
        trustedSourceBase: URL? = nil,
        trustedAssetsBase: URL? = nil
    ) throws -> StagedImport {
        try PrivateAtomicFileIO.assertDirectoryNotSymlink(backupDirectory, trustedBase: trustedSourceBase)

        let localAssetsExists: Bool
        switch try PrivateAtomicFileIO.probeItemNoFollow(localAssets) {
        case .present(let mode):
            guard mode == S_IFDIR else { throw WorkspaceError.invalidAsset }
            try PrivateAtomicFileIO.assertDirectoryNotSymlink(localAssets, trustedBase: trustedAssetsBase)
            localAssetsExists = true
        case .missing:
            if let trustedAssetsBase {
                try PrivateAtomicFileIO.assertDirectoryNotSymlink(trustedAssetsBase)
            }
            localAssetsExists = false
        }

        let vdvaultURL = backupDirectory.appendingPathComponent(encryptedManifestFilename)
        let jsonURL = backupDirectory.appendingPathComponent(plaintextManifestFilename)
        let hasVaultManifest: Bool
        switch try PrivateAtomicFileIO.probeItemNoFollow(vdvaultURL) {
        case .present(let mode):
            guard mode == S_IFREG else { throw WorkspaceError.invalidAsset }
            hasVaultManifest = true
        case .missing:
            hasVaultManifest = false
        }

        let isEncryptedManifest: Bool
        let plaintextManifestData: Data
        if hasVaultManifest {
            isEncryptedManifest = true
            guard let vaultKey else {
                throw VaultCryptoError.missingVaultKey
            }
            let archiveBytes = try PrivateAtomicFileIO.readRegularFileNoFollow(
                vdvaultURL,
                maxBytes: maxManifestArchiveBytes,
                trustedBase: backupDirectory
            )
            // Fail closed with zero plaintext fallback on encrypted archives.
            plaintextManifestData = try VaultBackupCrypto.decrypt(archiveBytes, using: vaultKey)
        } else {
            switch try PrivateAtomicFileIO.probeItemNoFollow(jsonURL) {
            case .present(let mode):
                guard mode == S_IFREG else { throw WorkspaceError.invalidAsset }
            case .missing:
                throw WorkspaceError.storageUnavailable
            }
            let rawBytes = try PrivateAtomicFileIO.readRegularFileNoFollow(
                jsonURL,
                maxBytes: maxManifestArchiveBytes,
                trustedBase: backupDirectory
            )
            if VaultBackupCrypto.isEncryptedArchive(rawBytes) {
                isEncryptedManifest = true
                guard let vaultKey else {
                    throw VaultCryptoError.missingVaultKey
                }
                plaintextManifestData = try VaultBackupCrypto.decrypt(rawBytes, using: vaultKey)
            } else {
                guard allowPlaintext else {
                    throw VaultCryptoError.notEncryptedArchive
                }
                isEncryptedManifest = false
                plaintextManifestData = rawBytes
            }
        }

        var incoming = try WorkspaceStore.decode(plaintextManifestData)
        incoming.dictionaryCandidates = []

        let assetNames = referencedAssetNames(incoming)
        guard !assetNames.isEmpty else {
            return StagedImport(state: incoming, stagingDirectory: nil, assetsToInstall: [])
        }

        let sourceAssetsDir = backupDirectory.appendingPathComponent("assets", isDirectory: true)
        try PrivateAtomicFileIO.assertDirectoryNotSymlink(sourceAssetsDir, trustedBase: backupDirectory)

        let stagingDirectory = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceDraft-VaultStage-\(UUID().uuidString)", isDirectory: true)
        try PrivateAtomicFileIO.ensurePrivateDirectory(stagingDirectory, permissions: 0o700)
        var keepStaging = false
        defer {
            if !keepStaging {
                try? FileManager.default.removeItem(at: stagingDirectory)
            }
        }

        var assetsToInstall: [String] = []
        for name in assetNames {
            guard WorkspaceState.validAssetName(name) else {
                throw WorkspaceError.invalidAsset
            }
            let destination = localAssets.appendingPathComponent(name)
            let destExists: Bool
            if localAssetsExists {
                try PrivateAtomicFileIO.assertNotSymlinkIfExists(destination, trustedBase: localAssets)
                destExists = PrivateAtomicFileIO.itemExistsNoFollow(destination)
            } else {
                destExists = false
            }

            if isEncryptedManifest {
                guard let vaultKey else {
                    throw VaultCryptoError.missingVaultKey
                }
                let encryptedURL = sourceAssetsDir.appendingPathComponent(name + encryptedAssetSuffix)
                switch try PrivateAtomicFileIO.probeItemNoFollow(encryptedURL) {
                case .present(let mode):
                    guard mode == S_IFREG else { throw WorkspaceError.invalidAsset }
                case .missing:
                    throw WorkspaceError.missingAsset
                }
                let encryptedBytes = try PrivateAtomicFileIO.readRegularFileNoFollow(
                    encryptedURL,
                    maxBytes: maxAssetArchiveBytes,
                    trustedBase: backupDirectory
                )
                // Always authenticate every referenced asset before any live workspace mutation.
                let decryptedAsset = try VaultBackupCrypto.decrypt(encryptedBytes, using: vaultKey)
                if !destExists {
                    let stagedURL = stagingDirectory.appendingPathComponent(name)
                    try PrivateAtomicFileIO.writeAtomicPrivateFile(
                        decryptedAsset,
                        to: stagedURL,
                        permissions: 0o600,
                        trustedBase: stagingDirectory
                    )
                    assetsToInstall.append(name)
                }
            } else {
                let source = sourceAssetsDir.appendingPathComponent(name)
                switch try PrivateAtomicFileIO.probeItemNoFollow(source) {
                case .present(let mode):
                    guard mode == S_IFREG else { throw WorkspaceError.invalidAsset }
                case .missing:
                    throw WorkspaceError.missingAsset
                }
                if !destExists {
                    let stagedURL = stagingDirectory.appendingPathComponent(name)
                    try PrivateAtomicFileIO.copyOwnedRegularFile(
                        from: source,
                        to: stagedURL,
                        maxBytes: 1_073_741_824,
                        permissions: 0o600,
                        trustedSourceBase: backupDirectory,
                        trustedDestBase: stagingDirectory
                    )
                    assetsToInstall.append(name)
                } else {
                    try PrivateAtomicFileIO.validateRegularFileNoFollow(
                        source,
                        maxBytes: 1_073_741_824,
                        trustedBase: backupDirectory
                    )
                }
            }
        }

        keepStaging = true
        return StagedImport(
            state: incoming,
            stagingDirectory: assetsToInstall.isEmpty ? nil : stagingDirectory,
            assetsToInstall: assetsToInstall
        )
    }

    @discardableResult
    public static func commitAssets(
        _ staged: StagedImport,
        into localAssets: URL,
        trustedAssetsBase: URL? = nil
    ) throws -> [String] {
        try PrivateAtomicFileIO.ensurePrivateDirectory(localAssets, trustedBase: trustedAssetsBase, permissions: 0o700)
        guard !staged.assetsToInstall.isEmpty, let stagingDirectory = staged.stagingDirectory else {
            return []
        }

        var installed: [String] = []
        do {
            for name in staged.assetsToInstall {
                let destination = localAssets.appendingPathComponent(name)
                try PrivateAtomicFileIO.assertNotSymlinkIfExists(destination, trustedBase: localAssets)
                if PrivateAtomicFileIO.itemExistsNoFollow(destination) {
                    continue
                }
                let source = stagingDirectory.appendingPathComponent(name)
                try PrivateAtomicFileIO.copyOwnedRegularFile(
                    from: source,
                    to: destination,
                    maxBytes: 1_073_741_824,
                    permissions: 0o600,
                    trustedSourceBase: stagingDirectory,
                    trustedDestBase: trustedAssetsBase ?? localAssets
                )
                installed.append(name)
            }
            return installed
        } catch {
            rollbackAssets(installed, from: localAssets, trustedAssetsBase: trustedAssetsBase)
            throw error
        }
    }

    public static func rollbackAssets(
        _ assetNames: [String],
        from localAssets: URL,
        trustedAssetsBase: URL? = nil
    ) {
        let base = trustedAssetsBase ?? localAssets
        for name in assetNames {
            let url = localAssets.appendingPathComponent(name)
            _ = try? PrivateAtomicFileIO.unlinkFileIfExists(at: url, trustedBase: base)
        }
    }

    public static func importDirectory(
        from backupDirectory: URL,
        into localAssets: URL,
        vaultKey: Data?,
        allowPlaintext: Bool = true,
        trustedSourceBase: URL? = nil,
        trustedAssetsBase: URL? = nil
    ) throws -> WorkspaceState {
        let staged = try prepareImportDirectory(
            from: backupDirectory,
            into: localAssets,
            vaultKey: vaultKey,
            allowPlaintext: allowPlaintext,
            trustedSourceBase: trustedSourceBase,
            trustedAssetsBase: trustedAssetsBase
        )
        defer { staged.cleanup() }
        _ = try commitAssets(staged, into: localAssets, trustedAssetsBase: trustedAssetsBase)
        return staged.state
    }

    private static func referencedAssetNames(_ state: WorkspaceState) -> [String] {
        let names = Set(
            state.documents.flatMap { $0.audio.map(\.asset) + $0.attachments }
                + state.clips.flatMap { [$0.asset, $0.formatsAsset].compactMap { $0 } }
        )
        return names.sorted()
    }
}
