import Foundation

public enum ProviderCredentialSlot: String, Codable, CaseIterable, Sendable {
    case livekit
    case elevenLabs
    case cartesia
    case groq
}

public struct BYOKCredentials: Codable, Equatable, Sendable, CustomStringConvertible, CustomDebugStringConvertible {
    public var livekitURL: String?
    public var livekitAPIKey: String?
    public var livekitAPISecret: String?
    public var elevenLabsAPIKey: String?
    public var cartesiaAPIKey: String?
    public var groqAPIKey: String?
    public var vaultBackupKeyBase64: String?

    public init(
        livekitURL: String? = nil,
        livekitAPIKey: String? = nil,
        livekitAPISecret: String? = nil,
        elevenLabsAPIKey: String? = nil,
        cartesiaAPIKey: String? = nil,
        groqAPIKey: String? = nil,
        vaultBackupKeyBase64: String? = nil
    ) {
        self.livekitURL = Self.normalized(livekitURL)
        self.livekitAPIKey = Self.normalized(livekitAPIKey)
        self.livekitAPISecret = Self.normalized(livekitAPISecret)
        self.elevenLabsAPIKey = Self.normalized(elevenLabsAPIKey)
        self.cartesiaAPIKey = Self.normalized(cartesiaAPIKey)
        self.groqAPIKey = Self.normalized(groqAPIKey)
        self.vaultBackupKeyBase64 = Self.normalized(vaultBackupKeyBase64)
    }

    private enum CodingKeys: String, CodingKey {
        case livekitURL, livekitAPIKey, livekitAPISecret, elevenLabsAPIKey, cartesiaAPIKey, groqAPIKey, vaultBackupKeyBase64
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.livekitURL = Self.normalized(try container.decodeIfPresent(String.self, forKey: .livekitURL))
        self.livekitAPIKey = Self.normalized(try container.decodeIfPresent(String.self, forKey: .livekitAPIKey))
        self.livekitAPISecret = Self.normalized(try container.decodeIfPresent(String.self, forKey: .livekitAPISecret))
        self.elevenLabsAPIKey = Self.normalized(try container.decodeIfPresent(String.self, forKey: .elevenLabsAPIKey))
        self.cartesiaAPIKey = Self.normalized(try container.decodeIfPresent(String.self, forKey: .cartesiaAPIKey))
        self.groqAPIKey = Self.normalized(try container.decodeIfPresent(String.self, forKey: .groqAPIKey))
        self.vaultBackupKeyBase64 = Self.normalized(try container.decodeIfPresent(String.self, forKey: .vaultBackupKeyBase64))
    }

    public func isConfigured(_ slot: ProviderCredentialSlot) -> Bool {
        switch slot {
        case .livekit:
            return !(livekitAPIKey ?? "").isEmpty && !(livekitAPISecret ?? "").isEmpty
        case .elevenLabs:
            return !(elevenLabsAPIKey ?? "").isEmpty
        case .cartesia:
            return !(cartesiaAPIKey ?? "").isEmpty
        case .groq:
            return !(groqAPIKey ?? "").isEmpty
        }
    }

    public var hasVaultBackupKey: Bool {
        !(vaultBackupKeyBase64 ?? "").isEmpty
    }

    public var isEmpty: Bool {
        !isConfigured(.livekit)
            && !isConfigured(.elevenLabs)
            && !isConfigured(.cartesia)
            && !isConfigured(.groq)
            && !hasVaultBackupKey
    }

    public var description: String {
        "BYOKCredentials(livekit:\(isConfigured(.livekit)), elevenLabs:\(isConfigured(.elevenLabs)), cartesia:\(isConfigured(.cartesia)), groq:\(isConfigured(.groq)), vaultKey:\(hasVaultBackupKey))"
    }

    public var debugDescription: String { description }

    private static func normalized(_ value: String?) -> String? {
        guard let trimmed = value?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}

public enum BYOKCredentialsCodec {
    public static func encode(_ credentials: BYOKCredentials) throws -> Data {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(credentials)
    }

    public static func decode(_ data: Data) throws -> BYOKCredentials {
        guard !data.isEmpty else { return BYOKCredentials() }
        return try JSONDecoder().decode(BYOKCredentials.self, from: data)
    }

    public static func wipe(_ data: inout Data) {
        guard !data.isEmpty else { return }
        data.resetBytes(in: 0..<data.count)
        data.removeAll(keepingCapacity: false)
    }
}

public protocol CredentialStore: Sendable {
    func load() async throws -> BYOKCredentials
    func save(_ credentials: BYOKCredentials) async throws
    func deleteAll() async throws
    func clearMemoryCache() async
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool
}

public protocol VaultKeyStore: Sendable {
    func loadVaultBackupKey() async throws -> Data?
    func loadOrCreateVaultBackupKey() async throws -> Data
    func saveVaultBackupKey(_ keyData: Data) async throws
}
