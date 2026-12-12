import Foundation
import VoiceDraftCore

public protocol AXSurroundingTextBackend: Sendable {
    func readSurroundingText(for target: AXTargetSnapshot, maxCharacters: Int) async -> (before: String, after: String)?
}

extension AXWorker: AXSurroundingTextBackend {}

public struct ActiveAppContextSnapshot: Equatable, Sendable {
    public let bundleIdentifier: String?
    public let appName: String
    /// Local-only window title used exclusively for target revalidation and local style selection.
    /// NEVER transmitted to cloud STT or LLM endpoints.
    public let localWindowTitle: String?
    public let surroundingBeforeCursor: String?
    public let surroundingAfterCursor: String?
    public let isSendingSurroundingContext: Bool
    public let blockedReason: ProtectedAppBlockReason?

    public init(
        bundleIdentifier: String?,
        appName: String,
        localWindowTitle: String? = nil,
        surroundingBeforeCursor: String? = nil,
        surroundingAfterCursor: String? = nil,
        isSendingSurroundingContext: Bool = false,
        blockedReason: ProtectedAppBlockReason? = nil
    ) {
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.localWindowTitle = localWindowTitle
        self.surroundingBeforeCursor = surroundingBeforeCursor
        self.surroundingAfterCursor = surroundingAfterCursor
        self.isSendingSurroundingContext = isSendingSurroundingContext
        self.blockedReason = blockedReason
    }
}

public struct ActiveAppContextReader: Sendable {
    public static let maxSurroundingCharacters = 300

    private let backend: any AXSurroundingTextBackend
    private let secureInputChecker: @Sendable () -> Bool

    public init(
        backend: any AXSurroundingTextBackend = AXWorker(),
        secureInputChecker: @escaping @Sendable () -> Bool = { false }
    ) {
        self.backend = backend
        self.secureInputChecker = secureInputChecker
    }

    public func captureContext(
        target: AXTargetSnapshot?,
        axCursorContextEnabled: Bool,
        allowedBundleIDs: Set<String>,
        confidentialLocalOnly: Bool
    ) async -> ActiveAppContextSnapshot? {
        guard let target else { return nil }

        let secureInput = target.isSecure || secureInputChecker()
        let block = target.protectedReason ?? ProtectedAppRegistry.blockReason(
            bundleIdentifier: target.bundleIdentifier,
            secureEventInputEnabled: secureInput,
            ancestorChain: target.ancestorChain
        )

        // Window title stays strictly local (even when AX surrounding text is OFF).
        let localTitle = target.windowTitle

        guard block == nil,
              axCursorContextEnabled,
              !confidentialLocalOnly,
              ProtectedAppRegistry.allowsSurroundingContextRead(
                bundleIdentifier: target.bundleIdentifier,
                optInBundleIDs: allowedBundleIDs,
                confidentialLocalOnly: confidentialLocalOnly,
                secureEventInputEnabled: secureInput,
                ancestorChain: target.ancestorChain
              ) else {
            return ActiveAppContextSnapshot(
                bundleIdentifier: target.bundleIdentifier,
                appName: target.appName,
                localWindowTitle: localTitle,
                surroundingBeforeCursor: nil,
                surroundingAfterCursor: nil,
                isSendingSurroundingContext: false,
                blockedReason: block
            )
        }

        let surrounding = await backend.readSurroundingText(for: target, maxCharacters: Self.maxSurroundingCharacters)
        let before = surrounding?.before.trimmingCharacters(in: .whitespacesAndNewlines)
        let after = surrounding?.after.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasText = !(before ?? "").isEmpty || !(after ?? "").isEmpty

        return ActiveAppContextSnapshot(
            bundleIdentifier: target.bundleIdentifier,
            appName: target.appName,
            localWindowTitle: localTitle,
            surroundingBeforeCursor: (before?.isEmpty == false) ? before : nil,
            surroundingAfterCursor: (after?.isEmpty == false) ? after : nil,
            isSendingSurroundingContext: hasText,
            blockedReason: nil
        )
    }

    /// Assembles ephemeral cloud context text while strictly excluding `localWindowTitle`.
    public static func cloudRecentText(
        snapshot: ActiveAppContextSnapshot?,
        sameAppRecentDictation: String
    ) -> String {
        var parts: [String] = []
        let trimmedRecent = sameAppRecentDictation.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRecent.isEmpty {
            parts.append(trimmedRecent)
        }
        if let snapshot, snapshot.isSendingSurroundingContext {
            var cursorSnippet: [String] = []
            if let before = snapshot.surroundingBeforeCursor, !before.isEmpty {
                cursorSnippet.append(before)
            }
            if let after = snapshot.surroundingAfterCursor, !after.isEmpty {
                cursorSnippet.append(after)
            }
            if !cursorSnippet.isEmpty {
                parts.append(cursorSnippet.joined(separator: " | "))
            }
        }
        return parts.joined(separator: "\n")
    }
}
