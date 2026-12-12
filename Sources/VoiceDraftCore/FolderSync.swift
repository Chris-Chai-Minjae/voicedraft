import Darwin
import Foundation

public actor FolderSync {
    public static let plaintextSyncWarning = "폴더 동기화는 암호화되지 않은 파일로 저장됩니다. 기밀 문서는 로컬 전용으로 보관되며 동기화에서 제외됩니다."

    public init() {}

    public func synchronize(state: WorkspaceState, localAssets: URL, folder: URL,
                            deviceID: UUID, includeClipboard: Bool = false) throws -> WorkspaceState {
        switch try PrivateAtomicFileIO.probeItemNoFollow(folder) {
        case .present(let mode):
            guard mode == S_IFDIR else { throw WorkspaceError.invalidAsset }
            try PrivateAtomicFileIO.assertDirectoryNotSymlink(folder)
        case .missing:
            try PrivateAtomicFileIO.ensurePrivateDirectory(folder, permissions: 0o700)
        }
        let root = folder.appendingPathComponent("VoiceDraft", isDirectory: true)
        let assets = root.appendingPathComponent("assets", isDirectory: true)

        try PrivateAtomicFileIO.ensurePrivateDirectory(root, trustedBase: folder, permissions: 0o700)
        try PrivateAtomicFileIO.ensurePrivateDirectory(assets, trustedBase: folder, permissions: 0o700)
        try PrivateAtomicFileIO.assertDirectoryNotSymlink(localAssets)

        let files = try FileManager.default.contentsOfDirectory(at: root, includingPropertiesForKeys: [.fileSizeKey, .isSymbolicLinkKey])
            .filter { $0.lastPathComponent.hasPrefix("device-") && $0.pathExtension == "json" }
        guard files.count <= 100 else { throw WorkspaceError.invalidArchive }

        let lockedIDs = Set(state.documents.filter(\.requiresLocalOnly).map(\.id))
        var merged = state
        let targetFile = root.appendingPathComponent("device-\(deviceID.uuidString).json")
        var peerManifests: [WorkspaceState] = []
        for file in files {
            let peerBytes = try PrivateAtomicFileIO.readRegularFileNoFollow(file, maxBytes: 64_000_000, trustedBase: folder)
            var peer = try WorkspaceStore.decode(peerBytes)
            // Local merge restrictions do not revoke references published by other devices.
            if file.lastPathComponent != targetFile.lastPathComponent { peerManifests.append(peer) }
            peer.documents.removeAll { $0.requiresLocalOnly || lockedIDs.contains($0.id) }
            peer.dictionaryCandidates = []
            if !includeClipboard { peer.clips = [] }
            merged.merge(peer)
        }
        if !includeClipboard { merged.clips = state.clips }

        var retainedRemoteAssets = Self.referencedAssets(merged)
        for peer in peerManifests {
            var survivingPeer = peer
            survivingPeer.documents.removeAll { doc in
                guard let deletedAt = merged.deleted[doc.id] else { return false }
                return doc.updatedAt <= deletedAt
            }
            survivingPeer.clips.removeAll { clip in
                guard let deletedAt = merged.deleted[clip.id] else { return false }
                return clip.updatedAt <= deletedAt
            }
            retainedRemoteAssets.formUnion(Self.referencedAssets(survivingPeer))
        }

        var shared = merged
        shared.documents.removeAll { $0.requiresLocalOnly }
        shared.dictionaryCandidates = []
        if !includeClipboard { shared.clips = [] }

        let names = Self.referencedAssets(shared)
        for name in names {
            try Task.checkCancellation()
            guard WorkspaceState.validAssetName(name) else { throw WorkspaceError.invalidAsset }
            let local = localAssets.appendingPathComponent(name)
            let remote = assets.appendingPathComponent(name)
            if FileManager.default.fileExists(atPath: local.path) && !FileManager.default.fileExists(atPath: remote.path) {
                try PrivateAtomicFileIO.copyOwnedRegularFile(
                    from: local,
                    to: remote,
                    permissions: 0o600,
                    trustedSourceBase: localAssets,
                    trustedDestBase: folder
                )
            } else if !FileManager.default.fileExists(atPath: local.path) && FileManager.default.fileExists(atPath: remote.path) {
                try PrivateAtomicFileIO.copyOwnedRegularFile(
                    from: remote,
                    to: local,
                    permissions: 0o600,
                    trustedSourceBase: folder,
                    trustedDestBase: localAssets
                )
            } else if !FileManager.default.fileExists(atPath: local.path) && !FileManager.default.fileExists(atPath: remote.path) {
                throw WorkspaceError.missingAsset
            }
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let encoded = try encoder.encode(shared)
        try PrivateAtomicFileIO.writeAtomicPrivateFile(encoded, to: targetFile, permissions: 0o600, trustedBase: folder)

        // Prune orphaned remote assets no longer referenced by shared state or any peer manifest.
        let remoteAssetURLs = (try? FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: [.isSymbolicLinkKey])) ?? []
        for entry in remoteAssetURLs {
            let info = try? entry.resourceValues(forKeys: [.isSymbolicLinkKey])
            if info?.isSymbolicLink == true {
                _ = try? PrivateAtomicFileIO.unlinkFileIfExists(at: entry, trustedBase: folder)
                continue
            }
            let name = entry.lastPathComponent
            if WorkspaceState.validAssetName(name) && !retainedRemoteAssets.contains(name) {
                _ = try? PrivateAtomicFileIO.unlinkFileIfExists(at: entry, trustedBase: folder)
            }
        }

        return merged
    }

    private static func referencedAssets(_ state: WorkspaceState) -> Set<String> {
        Set(
            state.documents.flatMap { $0.audio.map(\.asset) + $0.attachments }
                + state.clips.flatMap { [$0.asset, $0.formatsAsset].compactMap { $0 } }
        )
    }
}
