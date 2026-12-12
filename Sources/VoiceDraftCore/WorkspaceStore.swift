import Foundation
import Combine

@MainActor public final class WorkspaceStore: ObservableObject {
    public nonisolated static let defaultCandidateTTLDays = 14

    @Published public private(set) var state: WorkspaceState
    @Published public private(set) var loadError: String?
    public let directory: URL
    private let memoryOnly: Bool
    private let nowProvider: @Sendable () -> Date
    private var deferredAssets: Set<String> = []
    private var assetImports: Set<UUID> = []
    private var loadedFromV1 = false
    @Published public private(set) var cleanupError: String?
    public var file: URL { directory.appendingPathComponent("library.json") }
    public var v1BackupFile: URL { directory.appendingPathComponent("library.v1-backup.json") }
    public var assets: URL { directory.appendingPathComponent("assets", isDirectory: true) }

    public init(
        directory: URL,
        memoryOnly: Bool = false,
        seed: WorkspaceState = WorkspaceState(),
        nowProvider: @escaping @Sendable () -> Date = { Date() }
    ) {
        self.directory = directory
        self.memoryOnly = memoryOnly
        self.nowProvider = nowProvider
        self.state = seed
        guard !memoryOnly else { return }
        do {
            try PrivateAtomicFileIO.ensurePrivateDirectory(directory, permissions: 0o700)
            try PrivateAtomicFileIO.ensurePrivateDirectory(assets, trustedBase: directory, permissions: 0o700)
            if PrivateAtomicFileIO.itemExistsNoFollow(file) {
                let bytes = try PrivateAtomicFileIO.readRegularFileNoFollow(file, maxBytes: 64_000_000, trustedBase: directory)
                let decoded = try Self.decode(bytes)
                if decoded.version == 1 {
                    loadedFromV1 = true
                }
                state = decoded
            }
        } catch { loadError = ErrorSanitizer.userMessage(for: error) }
    }

    public nonisolated static func decode(_ data: Data) throws -> WorkspaceState {
        guard data.count <= 64_000_000 else { throw WorkspaceError.invalidArchive }
        let state = try JSONDecoder().decode(WorkspaceState.self, from: data)
        try state.validate(); return state
    }

    public func update(_ change: (inout WorkspaceState) -> Void) throws {
        guard loadError == nil else { throw WorkspaceError.storageUnavailable }
        var previousBackupAssets: Set<String> = []
        let backupFile = directory.appendingPathComponent("library.backup.json")
        if !memoryOnly,
           let bytes = try? PrivateAtomicFileIO.readRegularFileNoFollow(backupFile, maxBytes: 64_000_000, trustedBase: directory),
           let backup = try? Self.decode(bytes) {
            previousBackupAssets = Self.referencedAssets(backup)
        }
        var next = state
        change(&next)
        next.version = max(2, next.version)
        try next.validate()
        if !memoryOnly {
            let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
            let data = try encoder.encode(next)
            guard data.count <= 64_000_000 else { throw WorkspaceError.invalidArchive }
            if PrivateAtomicFileIO.itemExistsNoFollow(file) {
                let existingBytes = try PrivateAtomicFileIO.readRegularFileNoFollow(file, maxBytes: 64_000_000, trustedBase: directory)
                if loadedFromV1 && !PrivateAtomicFileIO.itemExistsNoFollow(v1BackupFile) {
                    if let v1Data = Self.sanitizedLocalBackupData(from: existingBytes) {
                        try PrivateAtomicFileIO.writeAtomicPrivateFile(v1Data, to: v1BackupFile, permissions: 0o600, trustedBase: directory)
                    }
                    loadedFromV1 = false
                }
                if let sanitizedBackup = Self.sanitizedLocalBackupData(from: existingBytes) {
                    try PrivateAtomicFileIO.writeAtomicPrivateFile(sanitizedBackup, to: backupFile, permissions: 0o600, trustedBase: directory)
                }
            }
            try PrivateAtomicFileIO.writeAtomicPrivateFile(data, to: file, permissions: 0o600, trustedBase: directory)
        }
        state = next
        deferredAssets.formUnion(previousBackupAssets)
        cleanupDeferredAssets()
    }

    public func editDocument(_ id: UUID, _ edit: (inout LibraryDocument) -> Void) throws {
        try update { state in
            guard let index = state.documents.firstIndex(where: { $0.id == id }) else { return }
            edit(&state.documents[index]); state.documents[index].updatedAt = Date()
        }
    }

    /// Keep the lock in memory if the disk write fails so retries and sync remain local.
    public func requireLocalOnly(_ id: UUID) throws {
        guard let index = state.documents.firstIndex(where: { $0.id == id }),
              !state.documents[index].confidentialLocalOnly else { return }
        do {
            try editDocument(id) { $0.confidentialLocalOnly = true }
        } catch {
            state.documents[index].confidentialLocalOnly = true
            throw error
        }
    }

    public func upsertSnippet(_ rule: SnippetRule) throws {
        var updated = rule
        updated.normalizedTrigger = SnippetEngine.normalize(rule.trigger)
        updated.updatedAt = Date()
        try update { state in
            if let index = state.snippets.firstIndex(where: { $0.id == updated.id }) {
                state.snippets[index] = updated
            } else {
                state.snippets.append(updated)
            }
            state.deleted.removeValue(forKey: updated.id)
        }
    }

    public func deleteSnippet(_ id: UUID) throws {
        try update { state in
            state.snippets.removeAll { $0.id == id }
            state.deleted[id] = Date()
        }
    }

    public func recordSnippetUse(_ id: UUID, now: Date = Date()) throws {
        try update { state in
            guard let index = state.snippets.firstIndex(where: { $0.id == id }) else { return }
            state.snippets[index].uses += 1
            state.snippets[index].updatedAt = now
        }
    }

    public func upsertAppStyle(_ rule: AppStyleRule) throws {
        var updated = rule
        updated.updatedAt = Date()
        try update { state in
            if let index = state.appStyles.firstIndex(where: { $0.id == updated.id }) {
                state.appStyles[index] = updated
            } else {
                state.appStyles.append(updated)
            }
            state.deleted.removeValue(forKey: updated.id)
        }
    }

    public func deleteAppStyle(_ id: UUID) throws {
        try update { state in
            state.appStyles.removeAll { $0.id == id }
            state.deleted[id] = Date()
        }
    }

    public func updateRetentionPolicy(_ policy: RetentionPolicy) throws {
        try update { state in
            state.retention = policy
        }
    }

    public func restoreBackup() throws {
        let data = try PrivateAtomicFileIO.readRegularFileNoFollow(
            directory.appendingPathComponent("library.backup.json"),
            maxBytes: 64_000_000,
            trustedBase: directory
        )
        var restored = try Self.decode(data)
        let now = nowProvider()
        for index in restored.documents.indices { restored.documents[index].updatedAt = now }
        for index in restored.terms.indices { restored.terms[index].updatedAt = now }
        for index in restored.commands.indices { restored.commands[index].updatedAt = now }
        for index in restored.profiles.indices { restored.profiles[index].updatedAt = now }
        for index in restored.memories.indices { restored.memories[index].updatedAt = now }
        for index in restored.clips.indices { restored.clips[index].updatedAt = now }
        for index in restored.snippets.indices { restored.snippets[index].updatedAt = now }
        for index in restored.appStyles.indices { restored.appStyles[index].updatedAt = now }

        let ids = Set(
            restored.documents.map(\.id)
                + restored.terms.map(\.id)
                + restored.commands.map(\.id)
                + restored.profiles.map(\.id)
                + restored.memories.map(\.id)
                + restored.clips.map(\.id)
                + restored.snippets.map(\.id)
                + restored.appStyles.map(\.id)
        )
        let currentIDs = Set(
            state.documents.map(\.id)
                + state.terms.map(\.id)
                + state.commands.map(\.id)
                + state.profiles.map(\.id)
                + state.memories.map(\.id)
                + state.clips.map(\.id)
                + state.snippets.map(\.id)
                + state.appStyles.map(\.id)
        )
        for id in currentIDs.subtracting(ids) { restored.deleted[id] = now }
        for id in ids { restored.deleted.removeValue(forKey: id) }
        for (id, date) in state.deleted where !ids.contains(id) { restored.deleted[id] = max(restored.deleted[id] ?? .distantPast, date) }
        // Device-local unapproved candidates never resurrect from local backup; preserve only live dismissed/approved markers.
        restored.dictionaryCandidates = state.dictionaryCandidates.filter { $0.status == .dismissed || $0.status == .approved }
        restored.stats.merge(state.stats)
        for name in Self.referencedAssets(restored) where !FileManager.default.fileExists(atPath: try assetURL(name).path) { throw WorkspaceError.missingAsset }
        if PrivateAtomicFileIO.itemExistsNoFollow(file) {
            let existingBytes = try PrivateAtomicFileIO.readRegularFileNoFollow(file, maxBytes: 64_000_000, trustedBase: directory)
            if let sanitizedCopy = Self.sanitizedLocalBackupData(from: existingBytes) {
                let copy = directory.appendingPathComponent("library-before-restore-\(UUID().uuidString).json")
                try PrivateAtomicFileIO.writeAtomicPrivateFile(sanitizedCopy, to: copy, permissions: 0o600, trustedBase: directory)
            }
        }
        let encoded = try JSONEncoder().encode(restored)
        try PrivateAtomicFileIO.writeAtomicPrivateFile(encoded, to: file, permissions: 0o600, trustedBase: directory)
        loadError = nil; state = restored
    }

    public func validateMerge(_ incoming: WorkspaceState) throws {
        guard loadError == nil else { throw WorkspaceError.storageUnavailable }
        var candidate = state
        candidate.merge(incoming)
        candidate.version = max(2, candidate.version)
        try candidate.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(candidate)
        guard data.count <= 64_000_000 else { throw WorkspaceError.invalidArchive }
    }

    public func importData(_ data: Data) throws {
        let incoming = try Self.decode(data)
        try update { $0.merge(incoming) }
    }

    public func exportData(includeDeviceLocalCandidates: Bool = false) throws -> Data {
        var exported = state
        if !includeDeviceLocalCandidates {
            exported.dictionaryCandidates = []
        }
        return try JSONEncoder().encode(exported)
    }

    public func exportEncryptedBackupData(using vaultKey: Data) throws -> Data {
        var exported = state
        exported.dictionaryCandidates = []
        try exported.validate()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let plaintext = try encoder.encode(exported)
        guard plaintext.count <= 64_000_000 else { throw WorkspaceError.invalidArchive }
        return try VaultBackupCrypto.encrypt(plaintext, using: vaultKey)
    }

    public nonisolated static func decodeBackupData(
        _ data: Data,
        vaultKey: Data?,
        requireEncrypted: Bool = false
    ) throws -> WorkspaceState {
        guard data.count <= 64_000_256 else { throw WorkspaceError.invalidArchive }
        if VaultBackupCrypto.isEncryptedArchive(data) {
            guard let vaultKey else {
                throw VaultCryptoError.missingVaultKey
            }
            // Fail closed: encrypted archives never fall back to plaintext JSON decoding.
            let plaintext = try VaultBackupCrypto.decrypt(data, using: vaultKey)
            var decoded = try Self.decode(plaintext)
            decoded.dictionaryCandidates = []
            return decoded
        }
        guard !requireEncrypted else {
            throw VaultCryptoError.notEncryptedArchive
        }
        var decoded = try Self.decode(data)
        decoded.dictionaryCandidates = []
        return decoded
    }

    public func writeEncryptedBackup(
        to destination: URL,
        using vaultKey: Data,
        trustedBase: URL? = nil
    ) throws {
        let encrypted = try exportEncryptedBackupData(using: vaultKey)
        try PrivateAtomicFileIO.writeAtomicPrivateFile(
            encrypted,
            to: destination,
            permissions: 0o600,
            trustedBase: trustedBase
        )
    }

    public nonisolated static func readBackup(
        from source: URL,
        vaultKey: Data?,
        requireEncrypted: Bool = false,
        trustedBase: URL? = nil
    ) throws -> WorkspaceState {
        let data = try PrivateAtomicFileIO.readRegularFileNoFollow(
            source,
            maxBytes: 64_000_256,
            trustedBase: trustedBase
        )
        return try decodeBackupData(data, vaultKey: vaultKey, requireEncrypted: requireEncrypted)
    }

    public nonisolated static func isCandidateExpired(
        _ candidate: DictionaryCandidate,
        ttlDays: Int = WorkspaceStore.defaultCandidateTTLDays,
        now: Date
    ) -> Bool {
        guard candidate.status == .accumulating || candidate.status == .readyForReview else {
            return false
        }
        let cutoffSeconds = Double(max(1, ttlDays)) * 86_400
        return now.timeIntervalSince(candidate.lastSeenAt) > cutoffSeconds
    }

    public var pendingDictionaryCandidates: [DictionaryCandidate] {
        pendingDictionaryCandidates(asOf: nowProvider())
    }

    public func pendingDictionaryCandidates(
        asOf now: Date,
        ttlDays: Int = WorkspaceStore.defaultCandidateTTLDays
    ) -> [DictionaryCandidate] {
        state.dictionaryCandidates
            .filter { $0.status == .readyForReview && !Self.isCandidateExpired($0, ttlDays: ttlDays, now: now) }
            .sorted { $0.lastSeenAt > $1.lastSeenAt }
    }

    @discardableResult
    public func recordEditMonitorCandidate(
        operationID: UUID,
        appBundleID: String,
        rawSpan: String,
        polishedSpan: String,
        replacement: String,
        guardPassedMask: Int,
        ttlDays: Int = WorkspaceStore.defaultCandidateTTLDays,
        now: Date? = nil
    ) throws -> DictionaryCandidate? {
        let effectiveNow = now ?? nowProvider()
        guard (guardPassedMask & 0xFF) == 0xFF else { return nil }
        let trimmedRaw = rawSpan.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedPolished = polishedSpan.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedReplacement = replacement.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedReplacement.isEmpty, !(trimmedRaw.isEmpty && trimmedPolished.isEmpty) else {
            return nil
        }

        let effectiveRaw = trimmedRaw.isEmpty ? trimmedPolished : trimmedRaw
        let effectivePolished = trimmedPolished.isEmpty ? trimmedRaw : trimmedPolished

        // Never propose terms already registered in the dictionary.
        let alreadyRegistered = state.terms.contains { term in
            let existingTerm = term.term.trimmingCharacters(in: .whitespacesAndNewlines)
            let existingReplacement = term.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            let matchesSource = existingTerm.localizedCaseInsensitiveCompare(effectiveRaw) == .orderedSame
                || existingTerm.localizedCaseInsensitiveCompare(effectivePolished) == .orderedSame
            let matchesTarget = existingReplacement.isEmpty
                ? existingTerm.localizedCaseInsensitiveCompare(trimmedReplacement) == .orderedSame
                : existingReplacement.localizedCaseInsensitiveCompare(trimmedReplacement) == .orderedSame
            return (matchesSource && existingReplacement.localizedCaseInsensitiveCompare(trimmedReplacement) == .orderedSame)
                || (existingReplacement.isEmpty && matchesTarget)
        }
        guard !alreadyRegistered else { return nil }

        var recorded: DictionaryCandidate?
        try update { state in
            state.dictionaryCandidates.removeAll {
                Self.isCandidateExpired($0, ttlDays: ttlDays, now: effectiveNow)
            }
            if let existingIdx = state.dictionaryCandidates.firstIndex(where: { candidate in
                guard candidate.replacement.localizedCaseInsensitiveCompare(trimmedReplacement) == .orderedSame else {
                    return false
                }
                return candidate.polishedSpan.localizedCaseInsensitiveCompare(effectivePolished) == .orderedSame
                    || candidate.rawSpan.localizedCaseInsensitiveCompare(effectiveRaw) == .orderedSame
                    || candidate.polishedSpan.localizedCaseInsensitiveCompare(effectiveRaw) == .orderedSame
            }) {
                let existing = state.dictionaryCandidates[existingIdx]
                if existing.status == .dismissed || existing.status == .approved {
                    recorded = nil
                    return
                }
                var updated = existing
                updated.operationID = operationID
                updated.appBundleID = appBundleID
                updated.rawSpan = effectiveRaw
                updated.polishedSpan = effectivePolished
                updated.replacement = trimmedReplacement
                updated.occurrences += 1
                updated.guardPassedMask = guardPassedMask
                updated.lastSeenAt = effectiveNow
                updated.updatedAt = effectiveNow
                updated.deviceLocalOnly = true
                if updated.occurrences >= 2 {
                    updated.status = .readyForReview
                }
                state.dictionaryCandidates[existingIdx] = updated
                recorded = updated
            } else {
                let fresh = DictionaryCandidate(
                    updatedAt: effectiveNow,
                    operationID: operationID,
                    appBundleID: appBundleID,
                    rawSpan: effectiveRaw,
                    polishedSpan: effectivePolished,
                    replacement: trimmedReplacement,
                    occurrences: 1,
                    status: .accumulating,
                    deviceLocalOnly: true,
                    guardPassedMask: guardPassedMask,
                    firstSeenAt: effectiveNow,
                    lastSeenAt: effectiveNow
                )
                state.dictionaryCandidates.append(fresh)
                recorded = fresh
            }
        }
        return recorded
    }

    @discardableResult
    public func approveEditMonitorCandidate(
        id: UUID,
        editedTerm: String? = nil,
        editedReplacement: String? = nil,
        ttlDays: Int = WorkspaceStore.defaultCandidateTTLDays,
        now: Date? = nil
    ) throws -> DictionaryTerm? {
        let effectiveNow = now ?? nowProvider()
        guard let candidate = state.dictionaryCandidates.first(where: { $0.id == id }),
              candidate.status == .readyForReview else {
            return nil
        }
        if Self.isCandidateExpired(candidate, ttlDays: ttlDays, now: effectiveNow) {
            try update { state in
                state.dictionaryCandidates.removeAll { $0.id == id }
            }
            return nil
        }
        let defaultTerm = candidate.rawSpan.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? candidate.polishedSpan
            : candidate.rawSpan
        let resolvedTerm = (editedTerm ?? defaultTerm).trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedReplacement = (editedReplacement ?? candidate.replacement).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !resolvedTerm.isEmpty else { return nil }

        var resultTerm: DictionaryTerm?
        try update { state in
            guard let idx = state.dictionaryCandidates.firstIndex(where: { $0.id == id }) else { return }
            state.dictionaryCandidates[idx].status = .approved
            state.dictionaryCandidates[idx].updatedAt = effectiveNow

            if let termIdx = state.terms.firstIndex(where: {
                $0.term.localizedCaseInsensitiveCompare(resolvedTerm) == .orderedSame
            }) {
                state.terms[termIdx].replacement = resolvedReplacement
                state.terms[termIdx].source = .auto
                state.terms[termIdx].updatedAt = effectiveNow
                state.deleted.removeValue(forKey: state.terms[termIdx].id)
                resultTerm = state.terms[termIdx]
            } else {
                var term = DictionaryTerm(
                    term: resolvedTerm,
                    replacement: resolvedReplacement,
                    source: .auto,
                    lastUsedAt: nil
                )
                term.updatedAt = effectiveNow
                state.terms.append(term)
                resultTerm = term
            }
        }
        return resultTerm
    }

    public func dismissEditMonitorCandidate(id: UUID, now: Date? = nil) throws {
        let effectiveNow = now ?? nowProvider()
        try update { state in
            guard let idx = state.dictionaryCandidates.firstIndex(where: { $0.id == id }) else { return }
            state.dictionaryCandidates[idx].status = .dismissed
            state.dictionaryCandidates[idx].updatedAt = effectiveNow
        }
    }

    @discardableResult
    public func pruneExpiredEditMonitorCandidates(ttlDays: Int = WorkspaceStore.defaultCandidateTTLDays, now: Date? = nil) throws -> Int {
        let effectiveNow = now ?? nowProvider()
        let staleIDs = state.dictionaryCandidates
            .filter { Self.isCandidateExpired($0, ttlDays: ttlDays, now: effectiveNow) }
            .map(\.id)
        guard !staleIDs.isEmpty else { return 0 }
        let staleSet = Set(staleIDs)
        try update { state in
            state.dictionaryCandidates.removeAll { staleSet.contains($0.id) }
        }
        return staleIDs.count
    }

    public func assetURL(_ name: String) throws -> URL {
        guard WorkspaceState.validAssetName(name) else { throw WorkspaceError.invalidAsset }
        return assets.appendingPathComponent(name)
    }

    public func saveAsset(_ data: Data, extension suffix: String) throws -> String {
        guard loadError == nil, suffix.allSatisfy({ $0.isLetter || $0.isNumber }), suffix.count <= 12 else { throw WorkspaceError.invalidAsset }
        try PrivateAtomicFileIO.ensurePrivateDirectory(assets, trustedBase: directory, permissions: 0o700)
        let name = "asset-\(UUID().uuidString).\(suffix)"
        let url = try assetURL(name)
        try PrivateAtomicFileIO.writeAtomicPrivateFile(data, to: url, permissions: 0o600, trustedBase: directory)
        return name
    }

    public func copyAsset(from source: URL) throws -> String {
        guard loadError == nil else { throw WorkspaceError.storageUnavailable }
        try PrivateAtomicFileIO.ensurePrivateDirectory(assets, trustedBase: directory, permissions: 0o700)
        let suffix = source.pathExtension.lowercased().filter { $0.isLetter || $0.isNumber }
        let name = "asset-\(UUID().uuidString).\(suffix.isEmpty ? "bin" : String(suffix.prefix(12)))"
        let destination = try assetURL(name)
        try PrivateAtomicFileIO.copyOwnedRegularFile(from: source, to: destination, permissions: 0o600, trustedDestBase: directory)
        return name
    }

    public func deleteDocument(_ id: UUID) throws {
        try update { $0.documents.removeAll { $0.id == id }; $0.deleted[id] = Date() }
    }

    @discardableResult
    public func purgeDeletedNow(includeBackupsAndSync: Bool = false, syncFolder: URL? = nil) throws -> Int {
        guard loadError == nil else { throw WorkspaceError.storageUnavailable }
        guard assetImports.isEmpty else { throw WorkspaceError.assetsBusy }
        var removed = 0
        if !memoryOnly {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            let currentData = try encoder.encode(state)
            let backupFile = directory.appendingPathComponent("library.backup.json")
            try PrivateAtomicFileIO.writeAtomicPrivateFile(currentData, to: file, permissions: 0o600, trustedBase: directory)
            if let sanitizedBackup = Self.sanitizedLocalBackupData(from: currentData) {
                try PrivateAtomicFileIO.writeAtomicPrivateFile(sanitizedBackup, to: backupFile, permissions: 0o600, trustedBase: directory)
            }

            if includeBackupsAndSync {
                try PrivateAtomicFileIO.assertDirectoryNotSymlink(directory)
                let entries = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
                for entry in entries {
                    let name = entry.lastPathComponent
                    if name == "library.v1-backup.json" || (name.hasPrefix("library-before-restore-") && name.hasSuffix(".json")) {
                        if try PrivateAtomicFileIO.unlinkFileIfExists(at: entry, trustedBase: directory) {
                            removed += 1
                        }
                    }
                }
                if let syncFolder {
                    switch try PrivateAtomicFileIO.probeItemNoFollow(syncFolder) {
                    case .missing:
                        throw WorkspaceError.storageUnavailable
                    case .present(let mode):
                        guard mode == S_IFDIR else { throw WorkspaceError.invalidAsset }
                    }
                    let verifiedSyncFD = try PrivateAtomicFileIO.openVerifiedDirectoryFD(at: syncFolder)
                    Darwin.close(verifiedSyncFD)
                    let remoteRoot = syncFolder.appendingPathComponent("VoiceDraft", isDirectory: true)
                    let remoteRootPresence = try PrivateAtomicFileIO.probeItemNoFollow(remoteRoot)
                    if case .present(let rootMode) = remoteRootPresence {
                        guard rootMode == S_IFDIR else { throw WorkspaceError.invalidAsset }
                        try PrivateAtomicFileIO.assertDirectoryNotSymlink(remoteRoot, trustedBase: syncFolder)

                        let localConfidentialDocIDs = Set(state.documents.filter(\.requiresLocalOnly).map(\.id))
                        var retainedRemoteAssets = Self.referencedNonConfidentialAssets(state)

                        let rootEntries = try FileManager.default.contentsOfDirectory(at: remoteRoot, includingPropertiesForKeys: nil)
                        let manifestURLs = rootEntries.filter { $0.lastPathComponent.hasPrefix("device-") && $0.pathExtension == "json" }

                        var decodedManifests: [(url: URL, original: WorkspaceState)] = []
                        decodedManifests.reserveCapacity(manifestURLs.count)
                        var mergedDeleted = state.deleted
                        for manifestURL in manifestURLs {
                            let bytes = try PrivateAtomicFileIO.readRegularFileNoFollow(manifestURL, maxBytes: 64_000_000, trustedBase: syncFolder)
                            let manifest = try Self.decode(bytes)
                            decodedManifests.append((url: manifestURL, original: manifest))
                            for (id, date) in manifest.deleted {
                                mergedDeleted[id] = max(mergedDeleted[id] ?? .distantPast, date)
                            }
                        }

                        for (manifestURL, originalManifest) in decodedManifests {
                            var manifest = originalManifest
                            manifest.deleted = manifest.deleted.merging(mergedDeleted) { max($0, $1) }
                            manifest.documents.removeAll { doc in
                                if doc.requiresLocalOnly || localConfidentialDocIDs.contains(doc.id) {
                                    return true
                                }
                                if let deletedAt = manifest.deleted[doc.id], doc.updatedAt <= deletedAt {
                                    return true
                                }
                                return false
                            }
                            manifest.terms.removeAll { item in
                                guard let deletedAt = manifest.deleted[item.id] else { return false }
                                return item.updatedAt <= deletedAt
                            }
                            manifest.commands.removeAll { item in
                                guard let deletedAt = manifest.deleted[item.id] else { return false }
                                return item.updatedAt <= deletedAt
                            }
                            manifest.profiles.removeAll { item in
                                guard let deletedAt = manifest.deleted[item.id] else { return false }
                                return item.updatedAt <= deletedAt
                            }
                            manifest.memories.removeAll { item in
                                guard let deletedAt = manifest.deleted[item.id] else { return false }
                                return item.updatedAt <= deletedAt
                            }
                            manifest.clips.removeAll { item in
                                guard let deletedAt = manifest.deleted[item.id] else { return false }
                                return item.updatedAt <= deletedAt
                            }
                            manifest.snippets.removeAll { item in
                                guard let deletedAt = manifest.deleted[item.id] else { return false }
                                return item.updatedAt <= deletedAt
                            }
                            manifest.appStyles.removeAll { item in
                                guard let deletedAt = manifest.deleted[item.id] else { return false }
                                return item.updatedAt <= deletedAt
                            }
                            manifest.dictionaryCandidates = []

                            retainedRemoteAssets.formUnion(Self.referencedNonConfidentialAssets(manifest))

                            if manifest != originalManifest {
                                let updatedData = try encoder.encode(manifest)
                                try PrivateAtomicFileIO.writeAtomicPrivateFile(updatedData, to: manifestURL, permissions: 0o600, trustedBase: syncFolder)
                                removed += 1
                            }
                        }

                        let remoteAssets = remoteRoot.appendingPathComponent("assets", isDirectory: true)
                        if case .present(let assetsMode) = try PrivateAtomicFileIO.probeItemNoFollow(remoteAssets) {
                            guard assetsMode == S_IFDIR else { throw WorkspaceError.invalidAsset }
                            try PrivateAtomicFileIO.assertDirectoryNotSymlink(remoteAssets, trustedBase: syncFolder)
                            let remoteEntries = try FileManager.default.contentsOfDirectory(at: remoteAssets, includingPropertiesForKeys: nil)
                            for entry in remoteEntries {
                                let isSymlink = PrivateAtomicFileIO.isSymbolicLink(entry)
                                if isSymlink || (WorkspaceState.validAssetName(entry.lastPathComponent) && !retainedRemoteAssets.contains(entry.lastPathComponent)) {
                                    if try PrivateAtomicFileIO.unlinkFileIfExists(at: entry, trustedBase: syncFolder) {
                                        removed += 1
                                    }
                                }
                            }
                        }
                    }
                }
            }
            deferredAssets.subtract(deferredAssets.subtracting(Self.referencedAssets(state)))
            deferredAssets.removeAll()
            removed += try pruneUnreferencedAssets()
        }
        return removed
    }

    private nonisolated static func referencedNonConfidentialAssets(_ state: WorkspaceState) -> Set<String> {
        let docAssets = state.documents
            .filter { !$0.requiresLocalOnly }
            .flatMap { $0.audio.map(\.asset) + $0.attachments }
        let clipAssets = state.clips.flatMap { [$0.asset, $0.formatsAsset].compactMap { $0 } }
        return Set(docAssets + clipAssets)
    }

    public func pruneUnreferencedAssets() throws -> Int {
        guard loadError == nil else { throw WorkspaceError.storageUnavailable }
        guard assetImports.isEmpty else { throw WorkspaceError.assetsBusy }
        try PrivateAtomicFileIO.assertDirectoryNotSymlink(assets, trustedBase: directory)
        let used = try retainedAssets()
        var removed = 0
        for url in try FileManager.default.contentsOfDirectory(at: assets, includingPropertiesForKeys: nil)
            where WorkspaceState.validAssetName(url.lastPathComponent) && !used.contains(url.lastPathComponent) {
            if try PrivateAtomicFileIO.unlinkFileIfExists(at: url, trustedBase: directory) {
                removed += 1
            }
        }
        return removed
    }

    public func beginAssetImport() -> UUID {
        let token = UUID(); assetImports.insert(token); return token
    }

    public func endAssetImport(_ token: UUID) {
        guard assetImports.remove(token) != nil else { return }
        cleanupDeferredAssets()
    }

    private func cleanupDeferredAssets() {
        guard assetImports.isEmpty, !deferredAssets.isEmpty else { return }
        do {
            let retained = try retainedAssets()
            deferredAssets.subtract(retained)
            for name in deferredAssets {
                let url = try assetURL(name)
                _ = try PrivateAtomicFileIO.unlinkFileIfExists(at: url, trustedBase: directory)
                deferredAssets.remove(name)
            }
            cleanupError = nil
        } catch { cleanupError = ErrorSanitizer.userMessage(for: error) }
    }

    private nonisolated static func sanitizedLocalBackupData(from rawBytes: Data) -> Data? {
        if var decoded = try? Self.decode(rawBytes) {
            if decoded.dictionaryCandidates.isEmpty {
                return rawBytes
            }
            decoded.dictionaryCandidates = []
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.sortedKeys]
            return try? encoder.encode(decoded)
        }
        if var obj = (try? JSONSerialization.jsonObject(with: rawBytes)) as? [String: Any] {
            if obj["dictionaryCandidates"] == nil {
                return rawBytes
            }
            obj.removeValue(forKey: "dictionaryCandidates")
            return try? JSONSerialization.data(withJSONObject: obj, options: [.sortedKeys])
        }
        if let text = String(data: rawBytes, encoding: .utf8),
           text.contains("dictionaryCandidates") {
            return nil
        }
        return rawBytes
    }

    private nonisolated static func referencedAssets(_ state: WorkspaceState) -> Set<String> {
        Set(state.documents.flatMap { $0.audio.map(\.asset) + $0.attachments } + state.clips.flatMap { [$0.asset, $0.formatsAsset].compactMap { $0 } })
    }

    public func retainedAssets() throws -> Set<String> {
        var names = Self.referencedAssets(state)
        let backup = directory.appendingPathComponent("library.backup.json")
        if !memoryOnly && PrivateAtomicFileIO.itemExistsNoFollow(backup) {
            // Backup is a live recovery resource; malformed backup must not authorize media deletion.
            let bytes = try PrivateAtomicFileIO.readRegularFileNoFollow(backup, maxBytes: 64_000_000, trustedBase: directory)
            names.formUnion(Self.referencedAssets(try Self.decode(bytes)))
        }
        return names
    }

    public var dictionaryWords: [String] {
        state.terms.map { term in
            let preferred = term.replacement.trimmingCharacters(in: .whitespacesAndNewlines)
            return preferred.isEmpty ? term.term.trimmingCharacters(in: .whitespacesAndNewlines) : preferred
        }
    }

    public func dictationContext(
        language: String,
        excluding id: UUID? = nil,
        now: Date = Date(),
        includeRecentText: Bool = true,
        appBundleID: String? = nil
    ) -> DictationContext {
        let normalizedApp = appBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let text: String
        if includeRecentText {
            let recent = state.documents.filter { doc in
                guard doc.id != id,
                      doc.kind == .dictation,
                      !doc.requiresLocalOnly,
                      doc.createdAt <= now,
                      now.timeIntervalSince(doc.createdAt) <= 600 else {
                    return false
                }
                if let normalizedApp, !normalizedApp.isEmpty {
                    guard doc.appBundleID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == normalizedApp else {
                        return false
                    }
                }
                let candidate = doc.result.isEmpty ? doc.original : doc.result
                return !candidate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            }.sorted { $0.createdAt < $1.createdAt }.suffix(3)
            text = recent.map {
                DictationContext.tail($0.result.isEmpty ? $0.original : $0.result, bytes: 480)
            }.joined(separator: "\n")
        } else {
            text = ""
        }
        return DictationContext(language: language, vocabulary: dictionaryWords, recentText: text)
    }

    public var memoryHint: String {
        state.memories.filter(\.enabled).map(\.text).joined(separator: "\n").prefix(4000).description
    }

    public var cloudMemoryHint: String {
        state.memories.filter { $0.enabled && $0.cloudEgressAllowed }.map(\.text).joined(separator: "\n").prefix(4000).description
    }
}
