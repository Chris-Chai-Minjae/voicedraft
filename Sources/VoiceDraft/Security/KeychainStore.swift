@preconcurrency import AppKit
import Foundation
import Security
import VoiceDraftCore
import os

private struct ObserverBox: @unchecked Sendable {
    let token: NSObjectProtocol
}

public enum KeychainStoreError: Error, Equatable, Sendable {
    case osStatus(OSStatus)
    case encodingFailed
}

public protocol KeychainBackend: Sendable {
    func read(service: String, account: String) throws -> Data?
    func write(_ data: Data, service: String, account: String, accessibility: CFString, synchronizable: Bool) throws
    func delete(service: String, account: String) throws
}

public struct SystemKeychainBackend: KeychainBackend {
    public init() {}

    public func read(service: String, account: String) throws -> Data? {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: CFTypeRef?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound {
            return nil
        }
        guard status == errSecSuccess else {
            throw KeychainStoreError.osStatus(status)
        }
        return result as? Data
    }

    public func write(_ data: Data, service: String, account: String, accessibility: CFString, synchronizable: Bool) throws {
        let matchQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let attributes: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: accessibility,
            kSecAttrSynchronizable as String: synchronizable ? kCFBooleanTrue as Any : kCFBooleanFalse as Any
        ]
        let updateStatus = SecItemUpdate(matchQuery as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return
        }
        if updateStatus != errSecItemNotFound {
            throw KeychainStoreError.osStatus(updateStatus)
        }
        var addQuery = matchQuery
        for (key, value) in attributes {
            addQuery[key] = value
        }
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw KeychainStoreError.osStatus(addStatus)
        }
    }

    public func delete(service: String, account: String) throws {
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw KeychainStoreError.osStatus(status)
        }
    }
}

public final class InMemoryKeychainBackend: KeychainBackend {
    public struct StoredItem: Sendable {
        public let data: Data
        public let accessibility: String
        public let synchronizable: Bool
    }

    private struct State: Sendable {
        var items: [String: StoredItem] = [:]
        var readCount = 0
        var writeCount = 0
        var deleteCount = 0
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    public init() {}

    public func read(service: String, account: String) throws -> Data? {
        state.withLock { s in
            s.readCount += 1
            return s.items["\(service)::\(account)"]?.data
        }
    }

    public func write(_ data: Data, service: String, account: String, accessibility: CFString, synchronizable: Bool) throws {
        let accessString = accessibility as String
        state.withLock { s in
            s.writeCount += 1
            s.items["\(service)::\(account)"] = StoredItem(
                data: data,
                accessibility: accessString,
                synchronizable: synchronizable
            )
        }
    }

    public func delete(service: String, account: String) throws {
        state.withLock { s in
            s.deleteCount += 1
            _ = s.items.removeValue(forKey: "\(service)::\(account)")
        }
    }

    public func storedItem(service: String, account: String) -> StoredItem? {
        state.withLock { $0.items["\(service)::\(account)"] }
    }

    public func counts() -> (reads: Int, writes: Int, deletes: Int) {
        state.withLock { ($0.readCount, $0.writeCount, $0.deleteCount) }
    }
}

public actor KeychainStore: CredentialStore, VaultKeyStore {
    public static let service = "local.voicedraft.macos"
    public static let account = "byok.credentials.v1"

    private let backend: any KeychainBackend
    private let isFixtureProvider: @Sendable () -> Bool
    private var cachedJSON: Data?
    private let observerLock = OSAllocatedUnfairLock<[ObserverBox]>(initialState: [])

    public init(
        backend: any KeychainBackend = SystemKeychainBackend(),
        isFixtureProvider: @escaping @Sendable () -> Bool = { AppPreferences.fixture }
    ) {
        self.backend = backend
        self.isFixtureProvider = isFixtureProvider
        Task { [weak self] in
            await self?.installSleepObservers()
        }
    }

    deinit {
        let boxes = observerLock.withLock { list -> [ObserverBox] in
            let copy = list
            list.removeAll()
            return copy
        }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        for box in boxes {
            workspaceCenter.removeObserver(box.token)
        }
    }

    private func installSleepObservers() {
        let alreadyInstalled = observerLock.withLock { !$0.isEmpty }
        guard !alreadyInstalled else { return }
        let workspaceCenter = NSWorkspace.shared.notificationCenter
        let sleepToken = ObserverBox(token: workspaceCenter.addObserver(
            forName: NSWorkspace.screensDidSleepNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.clearMemoryCache() }
        })
        let resignToken = ObserverBox(token: workspaceCenter.addObserver(
            forName: NSWorkspace.sessionDidResignActiveNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            guard let self else { return }
            Task { await self.clearMemoryCache() }
        })
        observerLock.withLock { tokens in
            tokens = [sleepToken, resignToken]
        }
    }

    public func load() async throws -> BYOKCredentials {
        guard !isFixtureProvider() else {
            return BYOKCredentials()
        }
        if let cachedJSON {
            return try BYOKCredentialsCodec.decode(cachedJSON)
        }
        guard let data = try backend.read(service: Self.service, account: Self.account) else {
            return BYOKCredentials()
        }
        cachedJSON = data
        return try BYOKCredentialsCodec.decode(data)
    }

    public func save(_ credentials: BYOKCredentials) async throws {
        guard !isFixtureProvider() else {
            return
        }
        var encoded = try BYOKCredentialsCodec.encode(credentials)
        do {
            try backend.write(
                encoded,
                service: Self.service,
                account: Self.account,
                accessibility: kSecAttrAccessibleWhenUnlockedThisDeviceOnly,
                synchronizable: false
            )
            if var old = cachedJSON {
                BYOKCredentialsCodec.wipe(&old)
            }
            cachedJSON = encoded
        } catch {
            BYOKCredentialsCodec.wipe(&encoded)
            throw error
        }
    }

    public func deleteAll() async throws {
        await clearMemoryCache()
        guard !isFixtureProvider() else {
            return
        }
        try backend.delete(service: Self.service, account: Self.account)
    }

    public func clearMemoryCache() async {
        if var existing = cachedJSON {
            BYOKCredentialsCodec.wipe(&existing)
        }
        cachedJSON = nil
    }

    public func hasCachedBytesInMemory() -> Bool {
        cachedJSON != nil
    }

    public func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool {
        guard !isFixtureProvider() else { return false }
        return (try? await load().isConfigured(slot)) ?? false
    }

    @discardableResult
    public func migrateGroqEnv(from path: String) async throws -> Bool {
        guard !isFixtureProvider() else { return false }
        let key = try GroqCredential.load(from: path)
        var current = (try? await load()) ?? BYOKCredentials()
        current.groqAPIKey = key
        try await save(current)
        return true
    }

    public func loadVaultBackupKey() async throws -> Data? {
        guard !isFixtureProvider() else { return nil }
        let creds = try await load()
        guard let b64 = creds.vaultBackupKeyBase64 else { return nil }
        guard let decoded = Data(base64Encoded: b64), decoded.count == VaultBackupCrypto.keyByteCount else {
            throw VaultCryptoError.invalidKeyLength
        }
        return decoded
    }

    public func saveVaultBackupKey(_ keyData: Data) async throws {
        guard keyData.count == VaultBackupCrypto.keyByteCount else {
            throw VaultCryptoError.invalidKeyLength
        }
        guard !isFixtureProvider() else { return }
        var current = (try? await load()) ?? BYOKCredentials()
        current.vaultBackupKeyBase64 = keyData.base64EncodedString()
        try await save(current)
    }

    public func loadOrCreateVaultBackupKey() async throws -> Data {
        guard !isFixtureProvider() else {
            throw VaultCryptoError.missingVaultKey
        }
        if let existing = try await loadVaultBackupKey() {
            return existing
        }
        let generated = VaultBackupCrypto.generateKeyData()
        try await saveVaultBackupKey(generated)
        return generated
    }
}
