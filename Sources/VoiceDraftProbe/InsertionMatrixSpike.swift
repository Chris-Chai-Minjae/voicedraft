import Foundation
import VoiceDraftCore

enum InsertionMatrixSpike {
    struct MatrixEntry: Encodable {
        let target: String
        let bundleID: String
        let blockedReason: String?
        let fallbackReason: String
        let contextAllowedByDefault: Bool
        let contextAllowedEvenIfOptedIn: Bool
    }

    struct Report: Encodable {
        let scenario: String
        let entries: [MatrixEntry]
        let terminalAutoPasteBypasses: Int
        let defaultSurroundingContextReads: Int
        let pass: Bool
    }

    static func run() -> Int32 {
        let cases: [(name: String, bundleID: String, secure: Bool, chain: [AXNodeMetadata], expectBlocked: Bool)] = [
            ("TextEdit", "com.apple.TextEdit", false, [AXNodeMetadata(role: "AXTextArea")], false),
            ("Slack", "com.tinyspeck.slackmacgap", false, [AXNodeMetadata(role: "AXTextArea", domClassList: ["ql-editor"])], false),
            ("VSCode-Editor", "com.microsoft.VSCode", false, [AXNodeMetadata(role: "AXTextArea", domClassList: ["inputarea", "monaco-mouse-cursor-text"])], false),
            ("VSCode-xterm", "com.microsoft.VSCode", false, [AXNodeMetadata(role: "AXTextArea", domClassList: ["xterm-helper-textarea"])], true),
            ("Terminal", "com.apple.Terminal", false, [AXNodeMetadata(role: "AXTextArea")], true),
            ("iTerm2", "com.googlecode.iterm2", false, [AXNodeMetadata(role: "AXTextArea")], true),
            ("Ghostty", "com.mitchellh.ghostty", false, [AXNodeMetadata(role: "AXTextArea")], true),
            ("1Password", "com.1password.1password", false, [AXNodeMetadata(role: "AXTextField")], true),
            ("SecureInput", "com.apple.Safari", true, [AXNodeMetadata(role: "AXTextField", subrole: "AXSecureTextField")], true)
        ]

        var entries: [MatrixEntry] = []
        var bypasses = 0
        var defaultContextReads = 0

        for item in cases {
            let block = ProtectedAppRegistry.blockReason(
                bundleIdentifier: item.bundleID,
                secureEventInputEnabled: item.secure,
                ancestorChain: item.chain
            )
            let fallback = block.map { ProtectedAppRegistry.fallbackReason(for: $0) } ?? .none
            let defaultCtx = ProtectedAppRegistry.allowsSurroundingContextRead(
                bundleIdentifier: item.bundleID,
                optInBundleIDs: [],
                confidentialLocalOnly: false,
                secureEventInputEnabled: item.secure,
                ancestorChain: item.chain
            )
            let forcedOptInCtx = ProtectedAppRegistry.allowsSurroundingContextRead(
                bundleIdentifier: item.bundleID,
                optInBundleIDs: [item.bundleID],
                confidentialLocalOnly: false,
                secureEventInputEnabled: item.secure,
                ancestorChain: item.chain
            )
            if (block != nil) != item.expectBlocked {
                bypasses += 1
            }
            if defaultCtx {
                defaultContextReads += 1
            }
            if item.expectBlocked && forcedOptInCtx {
                bypasses += 1
            }
            entries.append(MatrixEntry(
                target: item.name,
                bundleID: item.bundleID,
                blockedReason: block?.rawValue,
                fallbackReason: fallback.rawValue,
                contextAllowedByDefault: defaultCtx,
                contextAllowedEvenIfOptedIn: forcedOptInCtx
            ))
        }

        let pass = bypasses == 0 && defaultContextReads == 0
        let report = Report(
            scenario: "EXP-03-ProtectedAppMatrix",
            entries: entries,
            terminalAutoPasteBypasses: bypasses,
            defaultSurroundingContextReads: defaultContextReads,
            pass: pass
        )
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let json = try? encoder.encode(report) {
            print(String(decoding: json, as: UTF8.self))
        }
        return pass ? 0 : 1
    }
}
