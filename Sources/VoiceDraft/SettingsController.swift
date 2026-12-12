import AppKit
import SwiftUI
import VoiceDraftCore

@MainActor final class SettingsController: ObservableObject {
    unowned let app: AppModel
    @Published var qwen3Installed = false
    @Published var qwen3InstalledBytes: Int64 = 0
    @Published var qwen3Downloading = false
    @Published var qwen3StatusMessage = ""
    @Published var ollamaTags: [String] = []
    @Published var ollamaTesting = false
    @Published var ollamaStatusMessage = ""
    @Published var oauthStatus = "확인 전"
    @Published var message = ""
    @Published var syncing = false
    @Published var syncPath = AppPreferences.string("syncPath") ?? ""
    @Published var keychainStatus: [ProviderCredentialSlot: Bool] = [:]
    @Published var livekitURLDraft = ""
    @Published var livekitAPIKeyDraft = ""
    @Published var livekitAPISecretDraft = ""
    @Published var elevenLabsKeyDraft = ""
    @Published var cartesiaKeyDraft = ""
    @Published var groqKeyDraft = ""
    @Published var recoveryEntryCount = 0
    @Published var recoveryTotalBytes: Int64 = 0
    @Published var purgeIncludeBackupsAndSync = false
    @Published var lastPurgeSucceeded = true
    @Published var isBusyCredentials = false
    @Published var syncClipboard = AppPreferences.bool("syncClipboard") {
        didSet { if !app.isFixture { UserDefaults.standard.set(syncClipboard, forKey: "syncClipboard") } }
    }
    @Published var autoSync = AppPreferences.bool("autoSync") {
        didSet { if !app.isFixture { UserDefaults.standard.set(autoSync, forKey: "autoSync"); schedule() } }
    }
    @Published var encryptBackups: Bool {
        didSet { if !app.isFixture { UserDefaults.standard.set(encryptBackups, forKey: "encryptBackups") } }
    }
    private let synchronizer = FolderSync()
    private let device: UUID
    private var timer: Task<Void, Never>?
    init(app: AppModel) {
        self.app = app
        self.encryptBackups = app.isFixture ? true : (AppPreferences.object("encryptBackups") as? Bool ?? true)
        device = UUID(uuidString: AppPreferences.string("deviceID") ?? "") ?? UUID()
        if !app.isFixture { UserDefaults.standard.set(device.uuidString, forKey: "deviceID") }
    }
    func refreshQwen3Status() async {
        let app = self.app
        let repo = app.qwen3ModelPreset.repoID
        let installed = await app.qwen3ModelManager.isInstalled(repoID: repo)
        let bytes = await app.qwen3ModelManager.installedDiskBytes(for: repo)
        guard app.qwen3ModelPreset.repoID == repo else { return }
        qwen3Installed = installed
        qwen3InstalledBytes = bytes
        if app.isQwen3SelectedModelInstalled != installed {
            app.isQwen3SelectedModelInstalled = installed
        }
    }

    func downloadSelectedQwen3Model() async {
        let app = self.app
        guard !app.isFixture, !qwen3Downloading else { return }
        qwen3Downloading = true
        defer { qwen3Downloading = false }
        let preset = app.qwen3ModelPreset
        qwen3StatusMessage = "\(preset.displayName) 다운로드 중…"
        do {
            _ = try await app.qwen3ModelManager.downloadModel(repoID: preset.repoID)
            qwen3StatusMessage = "\(preset.displayName) 설치 완료"
        } catch {
            qwen3StatusMessage = "다운로드 실패. 네트워크와 디스크 여유 공간을 확인하세요."
        }
        await refreshQwen3Status()
    }

    func unloadQwen3Model() async {
        guard !qwen3Downloading else { return }
        await app.qwen3ModelManager.unloadModel()
        qwen3StatusMessage = "모델을 메모리에서 해제했습니다. 설치 파일은 그대로 유지됩니다."
    }

    func deleteSelectedQwen3Model() async {
        let app = self.app
        guard !app.isFixture, !qwen3Downloading else { return }
        let preset = app.qwen3ModelPreset
        do {
            try await app.qwen3ModelManager.deleteModel(repoID: preset.repoID)
            qwen3StatusMessage = "\(preset.displayName) 삭제 완료"
        } catch {
            qwen3StatusMessage = "모델 파일을 삭제하지 못했습니다. 작업이 끝난 뒤 다시 시도하세요."
        }
        await refreshQwen3Status()
    }

    func testOllamaConnection() async {
        let app = self.app
        guard !app.isFixture, !ollamaTesting else { return }
        let url = app.ollamaBaseURL
        ollamaTesting = true
        defer { ollamaTesting = false }
        ollamaTags = []
        ollamaStatusMessage = "Ollama 연결 중…"
        do {
            let tags = try await app.withCloudRequestGuards {
                try await app.makeOllamaClient().listInstalledModels()
            }
            guard app.ollamaBaseURL == url else { return }
            ollamaTags = tags
            ollamaStatusMessage = tags.isEmpty ? "연결됨 · 설치된 모델이 없습니다." : "연결됨 · 설치된 모델 \(tags.count)개"
        } catch {
            guard app.ollamaBaseURL == url else { return }
            ollamaStatusMessage = "연결 실패. Ollama 실행 상태와 허용된 주소를 확인하세요."
        }
    }

    func start() { if !app.isFixture { schedule() } }
    func shutdown() { timer?.cancel(); timer = nil }
    private func schedule() {
        timer?.cancel(); timer = nil
        guard autoSync, !syncPath.isEmpty, !app.isFixture else { return }
        timer = Task { [weak self] in
            while !Task.isCancelled {
                do { try await Task.sleep(for: .seconds(300)) } catch { break }
                await self?.sync()
            }
        }
    }
    func chooseFolder() {
        guard !app.isFixture else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.message = "VoiceDraft 동기화 폴더를 선택하세요. iCloud Drive·Dropbox 폴더도 사용할 수 있습니다."
        if panel.runModal() == .OK, let url = panel.url {
            syncPath = url.path; UserDefaults.standard.set(syncPath, forKey: "syncPath"); schedule()
        }
    }
    func sync() async {
        guard !syncing, !app.isFixture, !syncPath.isEmpty else { return }
        syncing = true
        let lease = app.library.beginAssetImport()
        defer { app.library.endAssetImport(lease); syncing = false }
        do {
            let merged = try await synchronizer.synchronize(state: app.library.state, localAssets: app.library.assets,
                          folder: URL(fileURLWithPath: syncPath), deviceID: device, includeClipboard: syncClipboard)
            try app.library.update { $0.merge(merged) }
            message = "동기화 완료 · \(Date.now.formatted(date: .omitted, time: .shortened))"
        } catch { message = "동기화 실패: " + ErrorSanitizer.userMessage(for: error) }
    }
    func checkOAuth() async {
        guard !app.isFixture else { oauthStatus = "화면 검수용 · 확인하지 않음"; return }
        let config = app.codex
        oauthStatus = "확인 중…"
        oauthStatus = await Task.detached { Self.readOAuthStatus(configuration: config) }.value
    }
    nonisolated static func readOAuthStatus(configuration config: CodexConfiguration) -> String {
        let process = Process(); let output = Pipe()
        process.executableURL = URL(fileURLWithPath: config.executable); process.arguments = ["login", "status"]
        process.environment = config.processEnvironment; process.standardOutput = output; process.standardError = output
        do {
            try process.run()
            // Status has no interactive prompt; terminate if a broken CLI never returns.
            let timeout = Task { try? await Task.sleep(for: .seconds(10)); if !Task.isCancelled && process.isRunning { process.terminate() } }
            let data = output.fileHandleForReading.readDataToEndOfFile(); process.waitUntilExit(); timeout.cancel()
            let text = String(decoding: data.prefix(16000), as: UTF8.self).lowercased()
            if process.terminationStatus == 0 && text.contains("chatgpt") { return "ChatGPT OAuth 로그인됨" }
            if process.terminationStatus == 0 { return "로그인 확인됨 · ChatGPT OAuth 여부를 Codex에서 확인하세요" }
            if process.terminationStatus == 1 && text.contains("not logged in") { return "로그인이 필요합니다" }
            return "Codex 상태 확인 실패 (exit \(process.terminationStatus)). 실행 환경을 확인해 주세요."
        } catch { return "Codex 실행 파일을 확인해 주세요" }
    }
    func login() {
        guard !app.isFixture else { return }
        do {
            func quote(_ value: String) -> String { "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'" }
            let folder = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Login-\(UUID().uuidString)")
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let file = folder.appendingPathComponent("Codex-Login.command")
            let environment = app.codex.processEnvironment.sorted { $0.key < $1.key }
                .map { "export \($0.key)=\(quote($0.value))" }.joined(separator: "\n")
            let command = "#!/bin/sh\n\(environment)\nexec \(quote(app.codex.executable)) login\n"
            try Data(command.utf8).write(to: file); try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
            NSWorkspace.shared.open(file)
            message = "Terminal에서 OAuth 로그인을 완료한 뒤 ‘상태 확인’을 누르세요."
            Task { try? await Task.sleep(for: .seconds(3600)); try? FileManager.default.removeItem(at: folder) }
        } catch { message = error.localizedDescription }
    }
    @discardableResult
    func exportBackup(to folder: URL, encrypted: Bool, vaultKey: Data?) throws -> URL {
        let resolvedFolder = folder.resolvingSymlinksInPath()
        let resolvedAssets = app.library.assets.resolvingSymlinksInPath()
        guard !resolvedFolder.path.hasPrefix(resolvedAssets.path + "/"),
              resolvedFolder != resolvedAssets else {
            throw WorkspaceError.invalidAsset
        }
        let backup = folder.appendingPathComponent("VoiceDraft-Backup-\(UUID().uuidString)")
        try WorkspaceBackupArchive.exportDirectory(
            state: app.library.state,
            localAssets: app.library.assets,
            to: backup,
            encrypted: encrypted,
            vaultKey: vaultKey,
            trustedDestBase: folder
        )
        return backup
    }

    func importBackup(from folder: URL, vaultKey: Data?) throws {
        let lease = app.library.beginAssetImport()
        defer { app.library.endAssetImport(lease) }
        let staged = try WorkspaceBackupArchive.prepareImportDirectory(
            from: folder,
            into: app.library.assets,
            vaultKey: vaultKey,
            allowPlaintext: true,
            trustedAssetsBase: app.library.directory
        )
        defer { staged.cleanup() }
        try app.library.validateMerge(staged.state)
        let installed = try WorkspaceBackupArchive.commitAssets(
            staged,
            into: app.library.assets,
            trustedAssetsBase: app.library.directory
        )
        do {
            try app.library.update { $0.merge(staged.state) }
        } catch {
            WorkspaceBackupArchive.rollbackAssets(
                installed,
                from: app.library.assets,
                trustedAssetsBase: app.library.directory
            )
            throw error
        }
    }

    func exportBackup() {
        guard !app.isFixture else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false; panel.canCreateDirectories = true
        panel.message = "보관함과 첨부 파일을 백업할 폴더를 선택하세요."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        let shouldEncrypt = encryptBackups
        Task { @MainActor in
            do {
                var keyCopy: Data?
                if shouldEncrypt {
                    guard let keyStore = app.credentialStore as? any VaultKeyStore else {
                        throw VaultCryptoError.missingVaultKey
                    }
                    keyCopy = try await keyStore.loadOrCreateVaultBackupKey()
                }
                defer {
                    if var data = keyCopy {
                        BYOKCredentialsCodec.wipe(&data)
                        keyCopy = nil
                    }
                }
                let backup = try exportBackup(to: folder, encrypted: shouldEncrypt, vaultKey: keyCopy)
                message = shouldEncrypt ? "암호화 백업을 저장했습니다." : "백업을 저장했습니다."
                NSWorkspace.shared.activateFileViewerSelecting([backup])
            } catch {
                message = "백업 실패: " + ErrorSanitizer.userMessage(for: error)
            }
        }
    }

    func importBackup() {
        guard !app.isFixture, !app.busy, !app.studio.busy else { return }
        let panel = NSOpenPanel(); panel.canChooseDirectories = true; panel.canChooseFiles = false
        panel.message = "library.vdvault 또는 library.json과 assets가 있는 VoiceDraft 백업 폴더를 선택하세요. 현재 기록과 병합합니다."
        guard panel.runModal() == .OK, let folder = panel.url else { return }
        Task { @MainActor in
            do {
                var keyCopy = try await (app.credentialStore as? any VaultKeyStore)?.loadVaultBackupKey()
                defer {
                    if var data = keyCopy {
                        BYOKCredentialsCodec.wipe(&data)
                        keyCopy = nil
                    }
                }
                try importBackup(from: folder, vaultKey: keyCopy)
                message = "백업을 병합했습니다."
            } catch {
                message = "가져오기 실패: " + ErrorSanitizer.userMessage(for: error)
            }
        }
    }
    func retain(days: Int) {
        guard !syncing else { message = "동기화가 끝난 뒤 기록을 정리해 주세요."; return }
        do {
            let cutoff = Date.now.addingTimeInterval(-Double(days) * 86400)
            try app.library.update { state in
                let ids = state.documents.filter { !$0.pinned && $0.updatedAt < cutoff }.map(\.id)
                state.documents.removeAll { ids.contains($0.id) }; for id in ids { state.deleted[id] = Date() }
                let clips = state.clips.filter { !$0.pinned && $0.updatedAt < cutoff }.map(\.id)
                state.clips.removeAll { clips.contains($0.id) }; for id in clips { state.deleted[id] = Date() }
            }
            let count = try app.library.pruneUnreferencedAssets(); message = "오래된 항목과 미사용 첨부 \(count)개를 정리했습니다."
        } catch { message = error.localizedDescription }
    }
    func buildDiagnosticsReport() -> String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "development"
        let sttTitle = app.effectiveSTTProvider.rawValue
        let llmTitle = app.effectiveLLMProvider.rawValue
        let modeTitle = app.isEffectiveLocalOnly ? "local_only" : "cloud_zdr"
        let recoveryCount = app.recoveryStore.listEntries().count
        return """
        VoiceDraft \(version)
        macOS \(ProcessInfo.processInfo.operatingSystemVersionString)
        문서 \(app.library.state.documents.count)개 · 스니펫 \(app.library.state.snippets.count)개 · 앱 문체 \(app.library.state.appStyles.count)개 · 클립 \(app.library.state.clips.count)개
        모드: \(modeTitle) · STT: \(sttTitle) · LLM: \(llmTitle)
        복구 오디오: \(recoveryCount)개 · 보존기간: \(app.library.state.retention.dictationWindow.rawValue)
        보관함: \(app.library.loadError == nil ? "열림" : "오류")
        OAuth: \(oauthStatus)
        """
    }

    func diagnostics() {
        app.copy(buildDiagnosticsReport())
        message = "키·토큰·문서 내용을 제외한 진단 정보를 복사했습니다."
    }

    func openDataFolder() {
        NSWorkspace.shared.activateFileViewerSelecting([app.library.directory])
    }

    func refreshKeychainStatus() async {
        guard !app.isFixture else {
            keychainStatus = [:]
            return
        }
        var next: [ProviderCredentialSlot: Bool] = [:]
        for slot in ProviderCredentialSlot.allCases {
            next[slot] = await app.credentialStore.isConfigured(slot)
        }
        keychainStatus = next
    }

    @discardableResult
    func saveLiveKitCredentials(url: String, apiKey: String, apiSecret: String) async -> Bool {
        guard !app.isFixture else { return false }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSecret = apiSecret.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedURL.isEmpty {
            guard let parsed = URL(string: trimmedURL),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "https" || scheme == "wss" else {
                message = "LiveKit URL은 https:// 또는 wss:// 형식이어야 합니다."
                return false
            }
        }
        guard !trimmedKey.isEmpty, !trimmedSecret.isEmpty else {
            message = "LiveKit API Key와 API Secret을 모두 입력하세요."
            return false
        }

        isBusyCredentials = true
        defer { isBusyCredentials = false }

        do {
            var creds = try await app.credentialStore.load()
            if !trimmedURL.isEmpty {
                creds.livekitURL = trimmedURL
            }
            creds.livekitAPIKey = trimmedKey
            creds.livekitAPISecret = trimmedSecret
            try await app.credentialStore.save(creds)
            await app.sttHealthRegistry.reEnable(.livekitDeepgram)
            await app.sttHealthRegistry.reEnable(.livekitCartesia)
            app.clearProviderHealthStatus(for: .livekitDeepgram)
            app.clearProviderHealthStatus(for: .livekitCartesia)
            livekitURLDraft = ""
            livekitAPIKeyDraft = ""
            livekitAPISecretDraft = ""
            await refreshKeychainStatus()
            message = "LiveKit 키를 Keychain에 저장했습니다."
            return true
        } catch {
            message = ErrorSanitizer.userMessage(for: error)
            return false
        }
    }

    @discardableResult
    func saveSingleAPIKey(slot: ProviderCredentialSlot, value: String) async -> Bool {
        guard !app.isFixture, slot != .livekit else { return false }
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            message = "API 키를 입력하세요."
            return false
        }

        isBusyCredentials = true
        defer { isBusyCredentials = false }

        do {
            var creds = try await app.credentialStore.load()
            switch slot {
            case .elevenLabs:
                creds.elevenLabsAPIKey = trimmed
                try await app.credentialStore.save(creds)
                await app.sttHealthRegistry.reEnable(.elevenLabsScribe)
                app.clearProviderHealthStatus(for: .elevenLabsScribe)
                elevenLabsKeyDraft = ""
            case .cartesia:
                creds.cartesiaAPIKey = trimmed
                try await app.credentialStore.save(creds)
                await app.sttHealthRegistry.reEnable(.cartesiaDirect)
                app.clearProviderHealthStatus(for: .cartesiaDirect)
                cartesiaKeyDraft = ""
            case .groq:
                creds.groqAPIKey = trimmed
                try await app.credentialStore.save(creds)
                await app.sttHealthRegistry.reEnable(.groqWhisperLegacy)
                app.clearProviderHealthStatus(for: .groqWhisperLegacy)
                groqKeyDraft = ""
            case .livekit:
                break
            }
            await refreshKeychainStatus()
            message = "\(slot.displayTitle) 키를 Keychain에 저장했습니다."
            return true
        } catch {
            message = ErrorSanitizer.userMessage(for: error)
            return false
        }
    }

    func clearCredentialSlot(_ slot: ProviderCredentialSlot) async {
        guard !app.isFixture else { return }
        isBusyCredentials = true
        defer { isBusyCredentials = false }

        do {
            var creds = try await app.credentialStore.load()
            switch slot {
            case .livekit:
                creds.livekitURL = nil
                creds.livekitAPIKey = nil
                creds.livekitAPISecret = nil
                livekitURLDraft = ""
                livekitAPIKeyDraft = ""
                livekitAPISecretDraft = ""
            case .elevenLabs:
                creds.elevenLabsAPIKey = nil
                elevenLabsKeyDraft = ""
            case .cartesia:
                creds.cartesiaAPIKey = nil
                cartesiaKeyDraft = ""
            case .groq:
                creds.groqAPIKey = nil
                groqKeyDraft = ""
            }
            if creds.isEmpty {
                try await app.credentialStore.deleteAll()
            } else {
                try await app.credentialStore.save(creds)
            }
            await refreshKeychainStatus()
            message = "\(slot.displayTitle) 키를 Keychain에서 삭제했습니다."
        } catch {
            message = ErrorSanitizer.userMessage(for: error)
        }
    }

    @discardableResult
    func migrateGroqEnvToKeychain(from path: String) async -> Bool {
        guard !app.isFixture else { return false }
        isBusyCredentials = true
        defer { isBusyCredentials = false }
        do {
            let migrated: Bool
            if let keychain = app.credentialStore as? KeychainStore {
                migrated = try await keychain.migrateGroqEnv(from: path)
            } else {
                let key = try GroqCredential.load(from: path)
                var current = (try? await app.credentialStore.load()) ?? BYOKCredentials()
                current.groqAPIKey = key
                try await app.credentialStore.save(current)
                migrated = true
            }
            if migrated {
                await app.sttHealthRegistry.reEnable(.groqWhisperLegacy)
                app.clearProviderHealthStatus(for: .groqWhisperLegacy)
                await refreshKeychainStatus()
                message = "Groq 키를 Keychain으로 이전했습니다."
            } else {
                message = "파일에서 GROQ_API_KEY를 찾지 못했습니다."
            }
            return migrated
        } catch {
            message = ErrorSanitizer.userMessage(for: error)
            return false
        }
    }

    @discardableResult
    func addAXAllowedApp(_ candidate: InstalledAppCandidate) -> Bool {
        if let reason = ProtectedAppRegistry.blockReason(bundleIdentifier: candidate.bundleID, secureEventInputEnabled: false, ancestorChain: []) {
            message = "보안상 보호 앱(\(candidate.displayName) · \(reason.rawValue))은 AX 주변 문맥 허용 목록에 추가할 수 없습니다."
            return false
        }
        let normalized = ProtectedAppRegistry.normalizedBundleID(candidate.bundleID)
        guard !normalized.isEmpty else { return false }
        var next = app.axCursorContextAllowedBundleIDs
        next.insert(normalized)
        app.axCursorContextAllowedBundleIDs = next
        message = "\(candidate.displayName)을(를) AX 문맥 허용 앱에 추가했습니다."
        return true
    }

    func removeAXAllowedApp(bundleID: String) {
        let normalized = ProtectedAppRegistry.normalizedBundleID(bundleID)
        var next = app.axCursorContextAllowedBundleIDs
        next.remove(bundleID)
        next.remove(normalized)
        app.axCursorContextAllowedBundleIDs = next
    }

    func refreshRecoveryStats() {
        recoveryEntryCount = app.recoveryStore.listEntries().count
        recoveryTotalBytes = app.recoveryStore.totalBytes()
    }

    @discardableResult
    func purgeRecoveryAudioOnly() -> Int {
        guard !app.isFixture else { return 0 }
        defer { refreshRecoveryStats() }
        do {
            let count = try app.recoveryStore.purgeAll()
            app.clearPendingRecoveryStateAfterPurge()
            lastPurgeSucceeded = true
            message = "임시 복구 오디오 \(count)개를 삭제했습니다."
            return count
        } catch {
            lastPurgeSucceeded = false
            message = "정리 실패: " + ErrorSanitizer.userMessage(for: error)
            return 0
        }
    }

    @discardableResult
    func purgeDeletedNow(includeBackupsAndSync: Bool = true) -> Int {
        guard !app.isFixture else { return 0 }
        defer { refreshRecoveryStats() }
        do {
            let syncURL = syncPath.isEmpty ? nil : URL(fileURLWithPath: syncPath)
            var removed = try app.library.purgeDeletedNow(
                includeBackupsAndSync: includeBackupsAndSync,
                syncFolder: syncURL
            )
            if includeBackupsAndSync {
                removed += try app.recoveryStore.purgeAll()
                app.clearPendingRecoveryStateAfterPurge()
            }
            lastPurgeSucceeded = true
            message = "삭제 대기 데이터와 임시 복구 오디오 \(removed)개 항목을 영구 정리했습니다."
            return removed
        } catch {
            lastPurgeSucceeded = false
            message = "정리 실패: " + ErrorSanitizer.userMessage(for: error)
            return 0
        }
    }

    func applyRetentionPolicy(_ policy: RetentionPolicy) {
        do {
            try app.library.updateRetentionPolicy(policy)
            message = "보존 기간 설정을 저장했습니다."
        } catch {
            message = ErrorSanitizer.userMessage(for: error)
        }
    }

    func resetProductivityStats(now: Date = Date()) {
        do {
            try app.library.update { state in
                state.stats.reset(at: now)
            }
            message = "누적 생산성 통계를 초기화했습니다."
        } catch {
            message = ErrorSanitizer.userMessage(for: error)
        }
    }
}

private extension ProviderCredentialSlot {
    var displayTitle: String {
        switch self {
        case .livekit: "LiveKit"
        case .elevenLabs: "ElevenLabs"
        case .cartesia: "Cartesia Direct"
        case .groq: "Groq Legacy"
        }
    }
}
