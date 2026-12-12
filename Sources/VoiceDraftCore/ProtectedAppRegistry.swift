import Foundation

public struct AXNodeMetadata: Equatable, Sendable {
    public let role: String?
    public let subrole: String?
    public let roleDescription: String?
    public let description: String?
    public let title: String?
    public let identifier: String?
    public let domClassList: [String]

    public init(
        role: String? = nil,
        subrole: String? = nil,
        roleDescription: String? = nil,
        description: String? = nil,
        title: String? = nil,
        identifier: String? = nil,
        domClassList: [String] = []
    ) {
        self.role = role
        self.subrole = subrole
        self.roleDescription = roleDescription
        self.description = description
        self.title = title
        self.identifier = identifier
        self.domClassList = domClassList
    }
}

public enum ProtectedAppBlockReason: String, Codable, Equatable, Sendable {
    case secureInputEnabled
    case secureTextField
    case passwordManagerApp
    case terminalApp
    case terminalAncestorNode
    case passwordAncestorNode
}

public enum InsertionTier: String, Codable, Equatable, Sendable {
    case axDirect = "ax_direct"
    case safePasteElectronWeb = "safe_paste_electron_web"
    case resultPopupManualCopy = "result_popup_manual_copy"
}

public enum FallbackReason: String, Codable, Equatable, Sendable {
    case none
    case protectedTokenMismatch = "protected_token_mismatch"
    case polarityShiftDetected = "polarity_shift_detected"
    case llmTimeout = "llm_timeout"
    case llmError = "llm_error"
    case networkOffline = "network_offline"
    case terminalProtected = "terminal_protected"
    case secureField = "secure_field"
    case focusChanged = "focus_changed"
    case nonEditableTarget = "non_editable_target"
}

public enum ProtectedAppRegistry {
    public static let maxAncestorDepth = 12

    public static let terminalBundleIDs: Set<String> = [
        "com.apple.terminal",
        "com.googlecode.iterm2",
        "com.mitchellh.ghostty",
        "net.kovidgoyal.kitty",
        "org.alacritty",
        "io.alacritty",
        "com.github.wez.wezterm",
        "dev.warp.warp-stable",
        "dev.warp.warp",
        "co.zeit.hyper",
        "com.panic.prompt",
        "com.termius-dmg.mac",
        "org.tabby",
        "com.raphaelamorim.rio"
    ]

    public static let passwordManagerBundleIDs: Set<String> = [
        "com.1password.1password",
        "com.agilebits.onepassword7",
        "com.agilebits.onepassword-osx",
        "com.bitwarden.desktop",
        "com.apple.passwords",
        "com.apple.keychainaccess",
        "com.apple.securityagent",
        "com.keepassxc.keepassxc",
        "com.dashlane.dashlane",
        "me.proton.pass.electron",
        "ch.protonmail.pass",
        "com.nordpass.macos",
        "com.lastpass.lastpass",
        "in.sinew.enpass-desktop",
        "com.strongboxsafe.strongbox",
        "com.macpass.macpass",
        "com.authy.desktop"
    ]

    private static let passwordSubstrings = [
        "password",
        "passcode",
        "onepassword",
        "bitwarden",
        "keychain",
        "credential",
        "secret-input"
    ]

    private static let terminalSubstrings = [
        "xterm",
        "terminal",
        "console",
        "iterm",
        "ghostty"
    ]

    private static let terminalWholeTokens: Set<String> = [
        "tty",
        "pty",
        "shell",
        "zsh",
        "bash"
    ]

    public static func normalizedBundleID(_ bundleIdentifier: String?) -> String {
        (bundleIdentifier ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
    }

    public static func isTerminalApp(_ bundleIdentifier: String?) -> Bool {
        let normalized = normalizedBundleID(bundleIdentifier)
        return !normalized.isEmpty && terminalBundleIDs.contains(normalized)
    }

    public static func isPasswordManager(_ bundleIdentifier: String?) -> Bool {
        let normalized = normalizedBundleID(bundleIdentifier)
        return !normalized.isEmpty && passwordManagerBundleIDs.contains(normalized)
    }

    public static func blockReason(
        bundleIdentifier: String?,
        secureEventInputEnabled: Bool,
        ancestorChain: [AXNodeMetadata],
        maxDepth: Int = maxAncestorDepth
    ) -> ProtectedAppBlockReason? {
        if secureEventInputEnabled {
            return .secureInputEnabled
        }
        if isPasswordManager(bundleIdentifier) {
            return .passwordManagerApp
        }
        if isTerminalApp(bundleIdentifier) {
            return .terminalApp
        }

        let boundedDepth = max(0, maxDepth)
        for node in ancestorChain.prefix(boundedDepth) {
            if node.subrole == "AXSecureTextField" || node.role == "AXSecureTextField" {
                return .secureTextField
            }
            if matchesPasswordMarker(node) {
                return .passwordAncestorNode
            }
            if matchesTerminalMarker(node) {
                return .terminalAncestorNode
            }
        }
        return nil
    }

    public static func fallbackReason(for block: ProtectedAppBlockReason) -> FallbackReason {
        switch block {
        case .secureInputEnabled, .secureTextField, .passwordManagerApp, .passwordAncestorNode:
            return .secureField
        case .terminalApp, .terminalAncestorNode:
            return .terminalProtected
        }
    }

    /// AX surrounding cursor text (`before`/`after`) stays OFF by default and requires explicit per-app opt-in
    /// while hard-blocking confidential local-only mode and all protected apps/nodes.
    public static func allowsSurroundingContextRead(
        bundleIdentifier: String?,
        optInBundleIDs: Set<String> = [],
        confidentialLocalOnly: Bool,
        secureEventInputEnabled: Bool,
        ancestorChain: [AXNodeMetadata] = []
    ) -> Bool {
        guard !confidentialLocalOnly else { return false }
        guard blockReason(
            bundleIdentifier: bundleIdentifier,
            secureEventInputEnabled: secureEventInputEnabled,
            ancestorChain: ancestorChain
        ) == nil else {
            return false
        }
        let normalized = normalizedBundleID(bundleIdentifier)
        guard !normalized.isEmpty else { return false }
        let normalizedOptIn = Set(optInBundleIDs.map { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() })
        return normalizedOptIn.contains(normalized)
    }

    private static func matchesPasswordMarker(_ node: AXNodeMetadata) -> Bool {
        let fields = collectLowercasedFields(node)
        return fields.contains { field in
            passwordSubstrings.contains { field.contains($0) }
        }
    }

    private static func matchesTerminalMarker(_ node: AXNodeMetadata) -> Bool {
        let fields = collectLowercasedFields(node)
        for field in fields {
            if terminalSubstrings.contains(where: { field.contains($0) }) {
                return true
            }
            let tokens = field
                .split { !$0.isLetter && !$0.isNumber }
                .map(String.init)
            if tokens.contains(where: { terminalWholeTokens.contains($0) }) {
                return true
            }
        }
        return false
    }

    private static func collectLowercasedFields(_ node: AXNodeMetadata) -> [String] {
        var result: [String] = []
        for candidate in [node.role, node.subrole, node.roleDescription, node.description, node.title, node.identifier] {
            if let value = candidate?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty {
                result.append(value.lowercased())
            }
        }
        for cssClass in node.domClassList {
            let trimmed = cssClass.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                result.append(trimmed.lowercased())
            }
        }
        return result
    }
}
