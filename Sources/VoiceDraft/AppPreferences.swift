import Carbon
import Foundation
import VoiceDraftCore

public enum AppPreferences {
    public static var fixture: Bool {
        let args = ProcessInfo.processInfo.arguments
        return args.contains("--qa-state") || args.contains("--qa-capture-dir") || args.contains("--qa-self-check")
    }
    static var qwen3ModelPreset: Qwen3ModelPreset {
        Qwen3ModelPreset(rawValue: string("qwen3ModelPreset") ?? "") ?? .qwen3ASR17B8Bit
    }
    static func string(_ key: String) -> String? { fixture ? nil : UserDefaults.standard.string(forKey: key) }
    static func bool(_ key: String) -> Bool { !fixture && UserDefaults.standard.bool(forKey: key) }
    static func object(_ key: String) -> Any? { fixture ? nil : UserDefaults.standard.object(forKey: key) }
}

public struct ShortcutPreferences: Codable, Equatable, Sendable {
    public var shortcutKey: Int
    public var shortcutModifiers: Int
    public var fnHoldOptIn: Bool
    public var doubleTapOptIn: Bool
    public var handsFreeOptIn: Bool

    public static let defaultValue = ShortcutPreferences(
        shortcutKey: kVK_Space,
        shortcutModifiers: controlKey | optionKey,
        fnHoldOptIn: false,
        doubleTapOptIn: false,
        handsFreeOptIn: false
    )

    public init(
        shortcutKey: Int,
        shortcutModifiers: Int,
        fnHoldOptIn: Bool,
        doubleTapOptIn: Bool = false,
        handsFreeOptIn: Bool = false
    ) {
        self.shortcutKey = shortcutKey
        self.shortcutModifiers = shortcutModifiers
        self.fnHoldOptIn = fnHoldOptIn
        self.doubleTapOptIn = doubleTapOptIn
        self.handsFreeOptIn = handsFreeOptIn
    }

    private enum CodingKeys: String, CodingKey {
        case shortcutKey, shortcutModifiers, fnHoldOptIn, doubleTapOptIn, handsFreeOptIn
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        shortcutKey = try container.decodeIfPresent(Int.self, forKey: .shortcutKey) ?? Self.defaultValue.shortcutKey
        shortcutModifiers = try container.decodeIfPresent(Int.self, forKey: .shortcutModifiers) ?? Self.defaultValue.shortcutModifiers
        fnHoldOptIn = try container.decodeIfPresent(Bool.self, forKey: .fnHoldOptIn) ?? false
        doubleTapOptIn = try container.decodeIfPresent(Bool.self, forKey: .doubleTapOptIn) ?? false
        handsFreeOptIn = try container.decodeIfPresent(Bool.self, forKey: .handsFreeOptIn) ?? false
    }
}

public enum ShortcutPreferencesStore {
    public static func fileURL(in directory: URL) -> URL {
        directory.appendingPathComponent("shortcut-preferences.json")
    }

    public static func load(directory: URL, isFixture: Bool) -> ShortcutPreferences {
        guard !isFixture else { return .defaultValue }
        let url = fileURL(in: directory)
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? PrivateAtomicFileIO.readRegularFileNoFollow(url, maxBytes: 64_000, trustedBase: directory),
              let decoded = try? JSONDecoder().decode(ShortcutPreferences.self, from: data) else {
            return .defaultValue
        }
        return decoded
    }

    public static func save(_ prefs: ShortcutPreferences, directory: URL, isFixture: Bool) {
        guard !isFixture else { return }
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(prefs) else { return }
        try? PrivateAtomicFileIO.ensurePrivateDirectory(directory, permissions: 0o700)
        try? PrivateAtomicFileIO.writeAtomicPrivateFile(data, to: fileURL(in: directory), permissions: 0o600, trustedBase: directory)
    }
}
