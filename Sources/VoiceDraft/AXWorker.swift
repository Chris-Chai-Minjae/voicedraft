// Portions adapted from Starmel/OpenSuperWhisper (OpenSuperWhisper/Utils/FocusUtils.swift @ c8e6fe79d6851078940f459ab7dbc8ee39e2a97d)
// Copyright (c) 2024 OpenSuperWhisper
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: dedicated serial AXWorker queue (0.5s timeout), Sendable AXTargetSnapshot isolation,
// depth<=12 terminal/password ancestor guard, CGEventSource counter check, and target-verified Undo.

import AppKit
@preconcurrency import ApplicationServices
import Carbon
import Foundation
import VoiceDraftCore

public struct AXTextRange: Equatable, Sendable {
    public let location: Int
    public let length: Int

    public init(location: Int, length: Int) {
        self.location = location
        self.length = length
    }
}

public struct InputActivityCounters: Equatable, Sendable {
    public let keyDown: UInt32
    public let leftMouseDown: UInt32
    public let rightMouseDown: UInt32
    public let otherMouseDown: UInt32

    public init(keyDown: UInt32, leftMouseDown: UInt32, rightMouseDown: UInt32, otherMouseDown: UInt32) {
        self.keyDown = keyDown
        self.leftMouseDown = leftMouseDown
        self.rightMouseDown = rightMouseDown
        self.otherMouseDown = otherMouseDown
    }

    public static func current() -> InputActivityCounters {
        InputActivityCounters(
            keyDown: CGEventSource.counterForEventType(.combinedSessionState, eventType: .keyDown),
            leftMouseDown: CGEventSource.counterForEventType(.combinedSessionState, eventType: .leftMouseDown),
            rightMouseDown: CGEventSource.counterForEventType(.combinedSessionState, eventType: .rightMouseDown),
            otherMouseDown: CGEventSource.counterForEventType(.combinedSessionState, eventType: .otherMouseDown)
        )
    }

    public func hasActivitySince(_ earlier: InputActivityCounters) -> Bool {
        self != earlier
    }

    public func hasPointerActivitySince(_ earlier: InputActivityCounters) -> Bool {
        leftMouseDown != earlier.leftMouseDown
            || rightMouseDown != earlier.rightMouseDown
            || otherMouseDown != earlier.otherMouseDown
    }

    public func hasKeyboardActivitySince(_ earlier: InputActivityCounters) -> Bool {
        keyDown != earlier.keyDown
    }

    public func rebaseliningKeyboard(to currentKeyDown: UInt32) -> InputActivityCounters {
        InputActivityCounters(
            keyDown: currentKeyDown,
            leftMouseDown: leftMouseDown,
            rightMouseDown: rightMouseDown,
            otherMouseDown: otherMouseDown
        )
    }
}

public struct AXTargetSnapshot: Equatable, Sendable {
    public let targetToken: UUID
    public let pid: pid_t
    public let bundleIdentifier: String?
    public let appName: String
    public let windowTitle: String?
    public let windowDocument: String?
    public let windowFrame: CGRect?
    public let elementRole: String?
    public let elementSubrole: String?
    public let isEditable: Bool
    public let isSecure: Bool
    public let selectionRange: AXTextRange?
    public let caretRect: CGRect?
    public let ancestorChain: [AXNodeMetadata]
    public let protectedReason: ProtectedAppBlockReason?
    public let inputCounterSnapshot: InputActivityCounters
    public let capturedAtHostNs: UInt64

    public init(
        targetToken: UUID = UUID(),
        pid: pid_t,
        bundleIdentifier: String?,
        appName: String,
        windowTitle: String? = nil,
        windowDocument: String? = nil,
        windowFrame: CGRect? = nil,
        elementRole: String? = nil,
        elementSubrole: String? = nil,
        isEditable: Bool = true,
        isSecure: Bool = false,
        selectionRange: AXTextRange? = nil,
        caretRect: CGRect? = nil,
        ancestorChain: [AXNodeMetadata] = [],
        protectedReason: ProtectedAppBlockReason? = nil,
        inputCounterSnapshot: InputActivityCounters = InputActivityCounters(keyDown: 0, leftMouseDown: 0, rightMouseDown: 0, otherMouseDown: 0),
        capturedAtHostNs: UInt64 = 0
    ) {
        self.targetToken = targetToken
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.appName = appName
        self.windowTitle = windowTitle
        self.windowDocument = windowDocument
        self.windowFrame = windowFrame
        self.elementRole = elementRole
        self.elementSubrole = elementSubrole
        self.isEditable = isEditable
        self.isSecure = isSecure
        self.selectionRange = selectionRange
        self.caretRect = caretRect
        self.ancestorChain = ancestorChain
        self.protectedReason = protectedReason
        self.inputCounterSnapshot = inputCounterSnapshot
        self.capturedAtHostNs = capturedAtHostNs
    }

    public func withInputCounterSnapshot(_ counters: InputActivityCounters) -> AXTargetSnapshot {
        AXTargetSnapshot(
            targetToken: targetToken,
            pid: pid,
            bundleIdentifier: bundleIdentifier,
            appName: appName,
            windowTitle: windowTitle,
            windowDocument: windowDocument,
            windowFrame: windowFrame,
            elementRole: elementRole,
            elementSubrole: elementSubrole,
            isEditable: isEditable,
            isSecure: isSecure,
            selectionRange: selectionRange,
            caretRect: caretRect,
            ancestorChain: ancestorChain,
            protectedReason: protectedReason,
            inputCounterSnapshot: counters,
            capturedAtHostNs: capturedAtHostNs
        )
    }
}

public enum AXRevalidationResult: Equatable, Sendable {
    case valid(AXTargetSnapshot)
    case rejected(FallbackReason)
}

public enum AXDirectWriteResult: Equatable, Sendable {
    case verified(insertedRange: AXTextRange?)
    case unsupportedForTarget
    case ambiguousUnverified
    case rejected(FallbackReason)
}

public struct VerifiedInsertionRecord: Equatable, Sendable {
    public let operationID: UUID
    public let target: AXTargetSnapshot
    public let insertedRange: AXTextRange?
    public let insertedText: String
    public let replacedText: String
    public let tier: InsertionTier
    public let committedAtHostNs: UInt64

    public init(
        operationID: UUID,
        target: AXTargetSnapshot,
        insertedRange: AXTextRange?,
        insertedText: String,
        replacedText: String = "",
        tier: InsertionTier,
        committedAtHostNs: UInt64 = HostClock.nowNanoseconds()
    ) {
        self.operationID = operationID
        self.target = target
        self.insertedRange = insertedRange
        self.insertedText = insertedText
        self.replacedText = replacedText
        self.tier = tier
        self.committedAtHostNs = committedAtHostNs
    }
}

public enum UndoInsertionResult: Equatable, Sendable {
    case undone
    case expired
    case operationNotFound
    case targetMismatch
    case contentModified
    case unsupported
}

public struct AXEditObservationSnapshot: Equatable, Sendable {
    public let pid: pid_t
    public let bundleIdentifier: String?
    public let windowTitle: String?
    public let windowDocument: String?
    public let sameElement: Bool
    public let sameWindow: Bool
    public let isEditable: Bool
    public let isSecure: Bool
    public let protectedReason: ProtectedAppBlockReason?
    public let isIMEComposing: Bool
    public let fullText: String
    public let selectionRange: AXTextRange?
    public let selectionCount: Int

    public init(
        pid: pid_t,
        bundleIdentifier: String?,
        windowTitle: String? = nil,
        windowDocument: String? = nil,
        sameElement: Bool = true,
        sameWindow: Bool = true,
        isEditable: Bool = true,
        isSecure: Bool = false,
        protectedReason: ProtectedAppBlockReason? = nil,
        isIMEComposing: Bool = false,
        fullText: String,
        selectionRange: AXTextRange? = nil,
        selectionCount: Int = 1
    ) {
        self.pid = pid
        self.bundleIdentifier = bundleIdentifier
        self.windowTitle = windowTitle
        self.windowDocument = windowDocument
        self.sameElement = sameElement
        self.sameWindow = sameWindow
        self.isEditable = isEditable
        self.isSecure = isSecure
        self.protectedReason = protectedReason
        self.isIMEComposing = isIMEComposing
        self.fullText = fullText
        self.selectionRange = selectionRange
        self.selectionCount = selectionCount
    }
}

public protocol AXEditObservationBackend: Sendable {
    func observeEditSnapshot(for target: AXTargetSnapshot) async -> AXEditObservationSnapshot?
}

public protocol AXInsertionBackend: Sendable {
    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot?
    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot?
    func readSelectedText(for target: AXTargetSnapshot) async -> String?
    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult
    func rebaselineKeyboardCounterAfterStop(original: AXTargetSnapshot) async -> AXRevalidationResult
    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult
    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult
}

public extension AXInsertionBackend {
    func rebaselineKeyboardCounterAfterStop(original: AXTargetSnapshot) async -> AXRevalidationResult {
        await revalidate(original: original)
    }
}

public final class AXWorker: AXInsertionBackend, AXEditObservationBackend, @unchecked Sendable {
    public static let messagingTimeoutSeconds: Float = 0.5
    private static let maxRetainedTargets = 32

    private struct RetainedTarget {
        let element: AXUIElement
        let window: AXUIElement?
    }

    private let axQueue = DispatchQueue(label: "local.voicedraft.ax-worker", qos: .userInitiated)
    private var retainedTargets: [UUID: RetainedTarget] = [:]
    private var retainedOrder: [UUID] = []

    public init() {}

    // MARK: - V-06 OpenSuperWhisper FocusUtils pure coordinate helpers

    public static func isValidCaretRect(_ rect: CGRect) -> Bool {
        rect.origin.x.isFinite
            && rect.origin.y.isFinite
            && rect.size.width.isFinite
            && rect.size.height.isFinite
            && rect.height > 0
    }

    public static func convertAXPointToCocoa(_ axPoint: CGPoint, primaryScreenMaxY: CGFloat) -> CGPoint {
        CGPoint(x: axPoint.x, y: primaryScreenMaxY - axPoint.y)
    }

    public static func frameIndex(containing point: CGPoint, frames: [CGRect]) -> Int? {
        frames.firstIndex { frame in
            point.x >= frame.minX && point.x <= frame.maxX
                && point.y >= frame.minY && point.y <= frame.maxY
        }
    }

    // MARK: - AXInsertionBackend

    public func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? {
        let appInfo = await MainActor.run { () -> (pid_t, String?, String)? in
            guard let front = NSWorkspace.shared.frontmostApplication else { return nil }
            let ownPID = ProcessInfo.processInfo.processIdentifier
            guard !front.isTerminated, front.processIdentifier > 0, front.processIdentifier != ownPID else {
                return nil
            }
            return (front.processIdentifier, front.bundleIdentifier, front.localizedName ?? "이전 앱")
        }
        guard let appInfo else { return nil }
        return await capture(
            pid: appInfo.0,
            bundleIdentifier: appInfo.1,
            appName: appInfo.2,
            confidentialLocalOnly: confidentialLocalOnly,
            requireSystemWideFocus: true
        )
    }

    public func capture(
        pid: pid_t,
        bundleIdentifier: String?,
        appName: String,
        confidentialLocalOnly: Bool
    ) async -> AXTargetSnapshot? {
        await capture(
            pid: pid,
            bundleIdentifier: bundleIdentifier,
            appName: appName,
            confidentialLocalOnly: confidentialLocalOnly,
            requireSystemWideFocus: false
        )
    }

    private func capture(
        pid: pid_t,
        bundleIdentifier: String?,
        appName: String,
        confidentialLocalOnly: Bool,
        requireSystemWideFocus: Bool
    ) async -> AXTargetSnapshot? {
        guard pid > 0, pid != ProcessInfo.processInfo.processIdentifier else { return nil }
        return await runOnAXQueue {
            self.captureSync(
                pid: pid,
                bundleIdentifier: bundleIdentifier,
                appName: appName,
                confidentialLocalOnly: confidentialLocalOnly,
                requireSystemWideFocus: requireSystemWideFocus
            )
        }
    }

    public func readSelectedText(for target: AXTargetSnapshot) async -> String? {
        guard target.protectedReason == nil, !target.isSecure else { return nil }
        let frontPID = await frontmostApplicationPID()
        return await runOnAXQueue {
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return nil }
            if let frontPID, frontPID != target.pid {
                // Allow reading from remembered target when VoiceDraft itself is frontmost.
                let ownPID = ProcessInfo.processInfo.processIdentifier
                if frontPID != ownPID { return nil }
            }
            guard let retained = self.retainedTargets[target.targetToken] else { return nil }
            Self.applyMessagingTimeout(retained.element)
            var value: CFTypeRef?
            let status = AXUIElementCopyAttributeValue(retained.element, kAXSelectedTextAttribute as CFString, &value)
            guard status == .success, let text = value as? String else { return nil }
            return text
        }
    }

    public func readSurroundingText(for target: AXTargetSnapshot, maxCharacters: Int = 300) async -> (before: String, after: String)? {
        guard target.protectedReason == nil, !target.isSecure, maxCharacters > 0 else { return nil }
        let frontPID = await frontmostApplicationPID()
        return await runOnAXQueue {
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return nil }
            guard let frontPID, frontPID == target.pid else {
                return nil
            }
            guard let retained = self.retainedTargets[target.targetToken] else { return nil }
            Self.applyMessagingTimeout(retained.element)

            // Re-check protected ancestor status live at read time to guarantee hard blocks win.
            let subrole = Self.stringAttribute(retained.element, kAXSubroleAttribute as CFString)
            let role = Self.stringAttribute(retained.element, kAXRoleAttribute as CFString)
            if subrole == kAXSecureTextFieldSubrole || role == "AXSecureTextField" {
                return nil
            }
            let ancestors = Self.collectAncestorChain(startingAt: retained.element, maxDepth: ProtectedAppRegistry.maxAncestorDepth)
            guard ProtectedAppRegistry.blockReason(
                bundleIdentifier: target.bundleIdentifier,
                secureEventInputEnabled: IsSecureEventInputEnabled(),
                ancestorChain: ancestors
            ) == nil else {
                return nil
            }

            guard let fullText = Self.stringAttribute(retained.element, kAXValueAttribute as CFString),
                  !fullText.isEmpty,
                  let range = Self.selectionRange(of: retained.element) else {
                return nil
            }

            let nsFull = fullText as NSString
            let safeLocation = min(nsFull.length, max(0, range.location))
            let safeEnd = min(nsFull.length, max(safeLocation, range.location + range.length))
            let beforeStart = max(0, safeLocation - maxCharacters)
            let afterLen = min(maxCharacters, nsFull.length - safeEnd)

            let before = nsFull.substring(with: NSRange(location: beforeStart, length: safeLocation - beforeStart))
            let after = nsFull.substring(with: NSRange(location: safeEnd, length: afterLen))
            return (before: before, after: after)
        }
    }

    public static func evaluateRevalidation(
        original: AXTargetSnapshot,
        currentCounters: InputActivityCounters,
        currentSnapshot: AXTargetSnapshot,
        sameElement: Bool,
        sameWindow: Bool,
        allowKeyboardActivity: Bool = false
    ) -> AXRevalidationResult {
        if let block = original.protectedReason {
            return .rejected(ProtectedAppRegistry.fallbackReason(for: block))
        }
        guard original.isEditable, !original.isSecure else {
            return .rejected(original.isSecure ? .secureField : .nonEditableTarget)
        }
        guard currentSnapshot.pid == original.pid else {
            return .rejected(.focusChanged)
        }
        if allowKeyboardActivity {
            if currentCounters.hasPointerActivitySince(original.inputCounterSnapshot) {
                return .rejected(.focusChanged)
            }
        } else if currentCounters.hasActivitySince(original.inputCounterSnapshot) {
            return .rejected(.focusChanged)
        }
        guard sameElement, sameWindow else {
            return .rejected(.focusChanged)
        }
        if let block = currentSnapshot.protectedReason {
            return .rejected(ProtectedAppRegistry.fallbackReason(for: block))
        }
        if currentSnapshot.isSecure {
            return .rejected(.secureField)
        }
        if !currentSnapshot.isEditable {
            return .rejected(.nonEditableTarget)
        }
        if currentSnapshot.windowTitle != original.windowTitle || currentSnapshot.windowDocument != original.windowDocument {
            return .rejected(.focusChanged)
        }
        if let origRange = original.selectionRange, let curRange = currentSnapshot.selectionRange, origRange != curRange {
            return .rejected(.focusChanged)
        }
        if allowKeyboardActivity {
            let rebaselinedCounters = original.inputCounterSnapshot.rebaseliningKeyboard(to: currentCounters.keyDown)
            return .valid(currentSnapshot.withInputCounterSnapshot(rebaselinedCounters))
        }
        return .valid(currentSnapshot)
    }

    public static func evaluateStopTimeKeyboardRebaseline(
        original: AXTargetSnapshot,
        currentCounters: InputActivityCounters,
        currentSnapshot: AXTargetSnapshot,
        sameElement: Bool,
        sameWindow: Bool
    ) -> AXRevalidationResult {
        evaluateRevalidation(
            original: original,
            currentCounters: currentCounters,
            currentSnapshot: currentSnapshot,
            sameElement: sameElement,
            sameWindow: sameWindow,
            allowKeyboardActivity: true
        )
    }

    public func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult {
        await performRevalidation(original: original, allowKeyboardActivity: false)
    }

    public func rebaselineKeyboardCounterAfterStop(original: AXTargetSnapshot) async -> AXRevalidationResult {
        await performRevalidation(original: original, allowKeyboardActivity: true)
    }

    private func performRevalidation(original: AXTargetSnapshot, allowKeyboardActivity: Bool) async -> AXRevalidationResult {
        if let block = original.protectedReason {
            return .rejected(ProtectedAppRegistry.fallbackReason(for: block))
        }
        guard original.isEditable, !original.isSecure else {
            return .rejected(original.isSecure ? .secureField : .nonEditableTarget)
        }

        let frontInfo = await MainActor.run { () -> (pid_t, String?, String)? in
            guard let front = NSWorkspace.shared.frontmostApplication, !front.isTerminated else { return nil }
            return (front.processIdentifier, front.bundleIdentifier, front.localizedName ?? "이전 앱")
        }

        guard let frontInfo, frontInfo.0 == original.pid else {
            return .rejected(.focusChanged)
        }

        return await runOnAXQueue {
            guard AXIsProcessTrusted() else {
                return .rejected(.nonEditableTarget)
            }
            guard !IsSecureEventInputEnabled() else {
                return .rejected(.secureField)
            }
            let nowCounters = InputActivityCounters.current()
            if allowKeyboardActivity {
                if nowCounters.hasPointerActivitySince(original.inputCounterSnapshot) {
                    return .rejected(.focusChanged)
                }
            } else if nowCounters.hasActivitySince(original.inputCounterSnapshot) {
                return .rejected(.focusChanged)
            }
            guard let retainedOriginal = self.retainedTargets[original.targetToken] else {
                return .rejected(.focusChanged)
            }

            let systemWide = AXUIElementCreateSystemWide()
            Self.applyMessagingTimeout(systemWide)
            var focusedRef: CFTypeRef?
            let focusedStatus = AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef)
            guard focusedStatus == .success,
                  let focusedElement = Self.asAXUIElement(focusedRef) else {
                return .rejected(.focusChanged)
            }
            Self.applyMessagingTimeout(focusedElement)

            var actualPID: pid_t = 0
            guard AXUIElementGetPid(focusedElement, &actualPID) == .success,
                  actualPID == original.pid else {
                return .rejected(.focusChanged)
            }

            let sameElement = CFEqual(focusedElement, retainedOriginal.element)
            let appElement = AXUIElementCreateApplication(original.pid)
            Self.applyMessagingTimeout(appElement)
            let currentSnapshot = self.buildSnapshot(
                token: original.targetToken,
                pid: original.pid,
                bundleIdentifier: frontInfo.1 ?? original.bundleIdentifier,
                appName: frontInfo.2,
                appElement: appElement,
                element: focusedElement,
                counters: nowCounters
            )

            let currentWindow = Self.windowElement(for: focusedElement, appElement: appElement)
            let sameWindow: Bool
            if let origWindow = retainedOriginal.window, let curWindow = currentWindow {
                sameWindow = CFEqual(origWindow, curWindow)
            } else {
                sameWindow = (retainedOriginal.window == nil) == (currentWindow == nil)
            }

            return Self.evaluateRevalidation(
                original: original,
                currentCounters: nowCounters,
                currentSnapshot: currentSnapshot,
                sameElement: sameElement,
                sameWindow: sameWindow,
                allowKeyboardActivity: allowKeyboardActivity
            )
        }
    }

    public func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult {
        switch await revalidate(original: target) {
        case .rejected(let reason):
            return .rejected(reason)
        case .valid(let verifiedTarget):
            guard let selectionRange = verifiedTarget.selectionRange ?? target.selectionRange else {
                return .unsupportedForTarget
            }
            return await runOnAXQueue {
                guard !IsSecureEventInputEnabled() else {
                    return .rejected(.secureField)
                }
                guard let retained = self.retainedTargets[target.targetToken] else {
                    return .rejected(.focusChanged)
                }
                Self.applyMessagingTimeout(retained.element)

                let status = AXUIElementSetAttributeValue(
                    retained.element,
                    kAXSelectedTextAttribute as CFString,
                    text as CFString
                )

                switch status {
                case .success:
                    break
                case .attributeUnsupported, .actionUnsupported, .cannotComplete, .noValue, .notImplemented:
                    return .unsupportedForTarget
                default:
                    // Ambiguous failure must not cascade into a blind Cmd+V duplicate insert.
                    return .ambiguousUnverified
                }

                let insertedRange = AXTextRange(location: selectionRange.location, length: text.utf16.count)
                guard self.verifyInsertedText(text, at: insertedRange, on: retained.element) else {
                    return .ambiguousUnverified
                }
                return .verified(insertedRange: insertedRange)
            }
        }
    }

    public func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult {
        guard record.tier == .axDirect, let insertedRange = record.insertedRange else {
            return .unsupported
        }
        let frontPID = await frontmostApplicationPID()
        guard frontPID == record.target.pid else {
            return .targetMismatch
        }
        return await runOnAXQueue {
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else {
                return .targetMismatch
            }
            guard let retained = self.retainedTargets[record.target.targetToken] else {
                return .targetMismatch
            }

            let systemWide = AXUIElementCreateSystemWide()
            Self.applyMessagingTimeout(systemWide)
            var focusedRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                  let focused = Self.asAXUIElement(focusedRef),
                  CFEqual(focused, retained.element) else {
                return .targetMismatch
            }
            Self.applyMessagingTimeout(focused)

            let appElement = AXUIElementCreateApplication(record.target.pid)
            Self.applyMessagingTimeout(appElement)
            let window = Self.windowElement(for: focused, appElement: appElement)
            let title = window.flatMap { Self.stringAttribute($0, kAXTitleAttribute as CFString) }
            let doc = window.flatMap { Self.stringAttribute($0, kAXDocumentAttribute as CFString) }
            guard title == record.target.windowTitle, doc == record.target.windowDocument else {
                return .targetMismatch
            }

            guard self.verifyInsertedText(record.insertedText, at: insertedRange, on: focused) else {
                return .contentModified
            }

            var range = CFRange(location: insertedRange.location, length: insertedRange.length)
            guard let rangeVal = AXValueCreate(.cfRange, &range),
                  AXUIElementSetAttributeValue(focused, kAXSelectedTextRangeAttribute as CFString, rangeVal) == .success,
                  AXUIElementSetAttributeValue(focused, kAXSelectedTextAttribute as CFString, record.replacedText as CFString) == .success else {
                return .unsupported
            }
            return .undone
        }
    }

    public func observeEditSnapshot(for target: AXTargetSnapshot) async -> AXEditObservationSnapshot? {
        guard target.protectedReason == nil, !target.isSecure else { return nil }
        let frontInfo = await MainActor.run { () -> (pid_t, String?)? in
            guard let front = NSWorkspace.shared.frontmostApplication, !front.isTerminated else { return nil }
            return (front.processIdentifier, front.bundleIdentifier)
        }
        guard let frontInfo, frontInfo.0 == target.pid else { return nil }

        return await runOnAXQueue {
            guard AXIsProcessTrusted(), !IsSecureEventInputEnabled() else { return nil }
            guard let retained = self.retainedTargets[target.targetToken] else { return nil }

            let systemWide = AXUIElementCreateSystemWide()
            Self.applyMessagingTimeout(systemWide)
            var focusedRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &focusedRef) == .success,
                  let focused = Self.asAXUIElement(focusedRef) else {
                return nil
            }
            Self.applyMessagingTimeout(focused)

            var actualPID: pid_t = 0
            guard AXUIElementGetPid(focused, &actualPID) == .success, actualPID == target.pid else {
                return nil
            }
            let sameElement = CFEqual(focused, retained.element)
            guard sameElement else { return nil }

            let role = Self.stringAttribute(focused, kAXRoleAttribute as CFString)
            let subrole = Self.stringAttribute(focused, kAXSubroleAttribute as CFString)
            let ancestors = Self.collectAncestorChain(startingAt: focused, maxDepth: ProtectedAppRegistry.maxAncestorDepth)
            let bundleID = frontInfo.1 ?? target.bundleIdentifier
            let block = ProtectedAppRegistry.blockReason(
                bundleIdentifier: bundleID,
                secureEventInputEnabled: IsSecureEventInputEnabled(),
                ancestorChain: ancestors
            )
            let isSecure = subrole == kAXSecureTextFieldSubrole
                || role == "AXSecureTextField"
                || block == .passwordManagerApp
                || block == .passwordAncestorNode
            guard block == nil, !isSecure else { return nil }

            let appElement = AXUIElementCreateApplication(target.pid)
            Self.applyMessagingTimeout(appElement)
            let currentWindow = Self.windowElement(for: focused, appElement: appElement)
            let sameWindow: Bool
            if let origWindow = retained.window, let currentWindow {
                sameWindow = CFEqual(origWindow, currentWindow)
            } else {
                sameWindow = (retained.window == nil) == (currentWindow == nil)
            }
            let windowTitle = currentWindow.flatMap { Self.stringAttribute($0, kAXTitleAttribute as CFString) }
            let windowDocument = currentWindow.flatMap { Self.stringAttribute($0, kAXDocumentAttribute as CFString) }

            let selection = Self.selectionRange(of: focused)
            let editable = Self.isElementEditable(focused, role: role, subrole: subrole, hasSelectionRange: selection != nil)
            guard let fullText = Self.stringAttribute(focused, kAXValueAttribute as CFString) else {
                return nil
            }

            let isIMEComposing = Self.isIMEComposing(on: focused)
            let selectionCount = Self.selectionRangeCount(on: focused, fallbackSingleSelection: selection != nil)

            return AXEditObservationSnapshot(
                pid: actualPID,
                bundleIdentifier: bundleID,
                windowTitle: windowTitle,
                windowDocument: windowDocument,
                sameElement: sameElement,
                sameWindow: sameWindow,
                isEditable: editable,
                isSecure: isSecure,
                protectedReason: block,
                isIMEComposing: isIMEComposing,
                fullText: fullText,
                selectionRange: selection,
                selectionCount: selectionCount
            )
        }
    }

    // MARK: - Internal AX Queue Helpers

    private func runOnAXQueue<T: Sendable>(_ work: @escaping @Sendable () -> T) async -> T {
        await withCheckedContinuation { continuation in
            axQueue.async {
                continuation.resume(returning: work())
            }
        }
    }

    private func frontmostApplicationPID() async -> pid_t? {
        await MainActor.run {
            NSWorkspace.shared.frontmostApplication?.processIdentifier
        }
    }

    private func captureSync(
        pid: pid_t,
        bundleIdentifier: String?,
        appName: String,
        confidentialLocalOnly: Bool,
        requireSystemWideFocus: Bool
    ) -> AXTargetSnapshot? {
        guard AXIsProcessTrusted() else { return nil }
        let counters = InputActivityCounters.current()
        let secureInput = IsSecureEventInputEnabled()
        let isProtectedApp = ProtectedAppRegistry.isTerminalApp(bundleIdentifier)
            || ProtectedAppRegistry.isPasswordManager(bundleIdentifier)

        let systemWide = AXUIElementCreateSystemWide()
        Self.applyMessagingTimeout(systemWide)
        let appElement = AXUIElementCreateApplication(pid)
        Self.applyMessagingTimeout(appElement)

        var focusedElement = Self.focusedElement(in: appElement)

        // Enable Electron/Chromium manual accessibility lazily for non-protected, non-local-only apps if needed.
        if focusedElement == nil, !isProtectedApp, !confidentialLocalOnly, !secureInput {
            _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            focusedElement = Self.focusedElement(in: appElement)
        }

        guard let element = focusedElement else {
            if isProtectedApp || secureInput {
                let token = UUID()
                let block = ProtectedAppRegistry.blockReason(
                    bundleIdentifier: bundleIdentifier,
                    secureEventInputEnabled: secureInput,
                    ancestorChain: []
                )
                return AXTargetSnapshot(
                    targetToken: token,
                    pid: pid,
                    bundleIdentifier: bundleIdentifier,
                    appName: appName,
                    isEditable: false,
                    isSecure: secureInput || ProtectedAppRegistry.isPasswordManager(bundleIdentifier),
                    protectedReason: block,
                    inputCounterSnapshot: counters,
                    capturedAtHostNs: HostClock.nowNanoseconds()
                )
            }
            return nil
        }

        Self.applyMessagingTimeout(element)

        if requireSystemWideFocus {
            var sysFocusedRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(systemWide, kAXFocusedUIElementAttribute as CFString, &sysFocusedRef) == .success,
                  let sysFocused = Self.asAXUIElement(sysFocusedRef),
                  CFEqual(sysFocused, element) else {
                return nil
            }
        }

        var actualPID: pid_t = 0
        guard AXUIElementGetPid(element, &actualPID) == .success, actualPID == pid else {
            return nil
        }

        let token = UUID()
        let window = Self.windowElement(for: element, appElement: appElement)
        retainTarget(token: token, element: element, window: window)

        var snapshot = buildSnapshot(
            token: token,
            pid: pid,
            bundleIdentifier: bundleIdentifier,
            appName: appName,
            appElement: appElement,
            element: element,
            counters: counters
        )

        if !snapshot.isEditable && !isProtectedApp && !confidentialLocalOnly && !secureInput {
            _ = AXUIElementSetAttributeValue(appElement, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            if let refreshed = Self.focusedElement(in: appElement) {
                Self.applyMessagingTimeout(refreshed)
                let refreshedWindow = Self.windowElement(for: refreshed, appElement: appElement)
                retainTarget(token: token, element: refreshed, window: refreshedWindow)
                snapshot = buildSnapshot(
                    token: token,
                    pid: pid,
                    bundleIdentifier: bundleIdentifier,
                    appName: appName,
                    appElement: appElement,
                    element: refreshed,
                    counters: counters
                )
            }
        }

        return snapshot
    }

    private func retainTarget(token: UUID, element: AXUIElement, window: AXUIElement?) {
        retainedTargets[token] = RetainedTarget(element: element, window: window)
        retainedOrder.removeAll { $0 == token }
        retainedOrder.append(token)
        while retainedOrder.count > Self.maxRetainedTargets {
            let evicted = retainedOrder.removeFirst()
            retainedTargets.removeValue(forKey: evicted)
        }
    }

    private func buildSnapshot(
        token: UUID,
        pid: pid_t,
        bundleIdentifier: String?,
        appName: String,
        appElement: AXUIElement,
        element: AXUIElement,
        counters: InputActivityCounters
    ) -> AXTargetSnapshot {
        let role = Self.stringAttribute(element, kAXRoleAttribute as CFString)
        let subrole = Self.stringAttribute(element, kAXSubroleAttribute as CFString)
        let ancestors = Self.collectAncestorChain(startingAt: element, maxDepth: ProtectedAppRegistry.maxAncestorDepth)
        let secureInput = IsSecureEventInputEnabled()
        let block = ProtectedAppRegistry.blockReason(
            bundleIdentifier: bundleIdentifier,
            secureEventInputEnabled: secureInput,
            ancestorChain: ancestors
        )
        let isSecure = secureInput || subrole == kAXSecureTextFieldSubrole || role == "AXSecureTextField"
            || block == .passwordManagerApp || block == .passwordAncestorNode
        let selection = Self.selectionRange(of: element)
        let editable = Self.isElementEditable(element, role: role, subrole: subrole, hasSelectionRange: selection != nil)

        let window = Self.windowElement(for: element, appElement: appElement)
        let windowTitle = window.flatMap { Self.stringAttribute($0, kAXTitleAttribute as CFString) }
        let windowDocument = window.flatMap { Self.stringAttribute($0, kAXDocumentAttribute as CFString) }
        let windowFrame = window.flatMap { Self.elementFrame($0) }
        let caretRect = selection.flatMap { Self.caretRect(of: element, range: $0) }

        return AXTargetSnapshot(
            targetToken: token,
            pid: pid,
            bundleIdentifier: bundleIdentifier,
            appName: appName,
            windowTitle: windowTitle,
            windowDocument: windowDocument,
            windowFrame: windowFrame,
            elementRole: role,
            elementSubrole: subrole,
            isEditable: editable,
            isSecure: isSecure,
            selectionRange: selection,
            caretRect: caretRect,
            ancestorChain: ancestors,
            protectedReason: block,
            inputCounterSnapshot: counters,
            capturedAtHostNs: HostClock.nowNanoseconds()
        )
    }

    private func verifyInsertedText(_ text: String, at range: AXTextRange, on element: AXUIElement) -> Bool {
        var cfRange = CFRange(location: range.location, length: range.length)
        guard let rangeVal = AXValueCreate(.cfRange, &cfRange) else { return false }
        var readRef: CFTypeRef?
        let status = AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXStringForRangeParameterizedAttribute as CFString,
            rangeVal,
            &readRef
        )
        return status == .success && (readRef as? String) == text
    }

    // MARK: - Low-Level AX Introspection (axQueue only)

    private static func applyMessagingTimeout(_ element: AXUIElement) {
        AXUIElementSetMessagingTimeout(element, messagingTimeoutSeconds)
    }

    private static func asAXUIElement(_ ref: CFTypeRef?) -> AXUIElement? {
        guard let ref, CFGetTypeID(ref) == AXUIElementGetTypeID() else { return nil }
        return unsafeDowncast(ref, to: AXUIElement.self)
    }

    private static func focusedElement(in appElement: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        let status = AXUIElementCopyAttributeValue(appElement, kAXFocusedUIElementAttribute as CFString, &ref)
        guard status == .success else { return nil }
        return asAXUIElement(ref)
    }

    private static func windowElement(for element: AXUIElement, appElement: AXUIElement) -> AXUIElement? {
        var ref: CFTypeRef?
        if AXUIElementCopyAttributeValue(element, kAXWindowAttribute as CFString, &ref) == .success,
           let win = asAXUIElement(ref) {
            applyMessagingTimeout(win)
            return win
        }
        var focusedWindowRef: CFTypeRef?
        if AXUIElementCopyAttributeValue(appElement, kAXFocusedWindowAttribute as CFString, &focusedWindowRef) == .success,
           let win = asAXUIElement(focusedWindowRef) {
            applyMessagingTimeout(win)
            return win
        }
        return nil
    }

    private static func stringAttribute(_ element: AXUIElement, _ attribute: CFString) -> String? {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let ref else { return nil }
        if CFGetTypeID(ref) == CFStringGetTypeID() {
            return ref as? String
        }
        return nil
    }

    private static func stringArrayAttribute(_ element: AXUIElement, _ attribute: CFString) -> [String] {
        var ref: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute, &ref) == .success,
              let ref else { return [] }
        if CFGetTypeID(ref) == CFArrayGetTypeID(), let array = ref as? [Any] {
            return array.compactMap { $0 as? String }
        }
        if CFGetTypeID(ref) == CFStringGetTypeID(), let str = ref as? String {
            return str.split(whereSeparator: \.isWhitespace).map(String.init)
        }
        return []
    }

    private static func collectAncestorChain(startingAt element: AXUIElement, maxDepth: Int) -> [AXNodeMetadata] {
        var chain: [AXNodeMetadata] = []
        var current: AXUIElement? = element
        for _ in 0..<max(1, maxDepth) {
            guard let node = current else { break }
            applyMessagingTimeout(node)
            let metadata = AXNodeMetadata(
                role: stringAttribute(node, kAXRoleAttribute as CFString),
                subrole: stringAttribute(node, kAXSubroleAttribute as CFString),
                roleDescription: stringAttribute(node, kAXRoleDescriptionAttribute as CFString),
                description: stringAttribute(node, kAXDescriptionAttribute as CFString),
                title: stringAttribute(node, kAXTitleAttribute as CFString),
                identifier: stringAttribute(node, kAXIdentifierAttribute as CFString),
                domClassList: stringArrayAttribute(node, "AXDOMClassList" as CFString)
            )
            chain.append(metadata)

            var parentRef: CFTypeRef?
            guard AXUIElementCopyAttributeValue(node, kAXParentAttribute as CFString, &parentRef) == .success,
                  let parent = asAXUIElement(parentRef),
                  !CFEqual(parent, node) else {
                break
            }
            current = parent
        }
        return chain
    }

    private static func isElementEditable(
        _ element: AXUIElement,
        role: String?,
        subrole: String?,
        hasSelectionRange: Bool
    ) -> Bool {
        if subrole == kAXSecureTextFieldSubrole || role == "AXSecureTextField" {
            return false
        }
        var settable = DarwinBoolean(false)
        if AXUIElementIsAttributeSettable(element, kAXSelectedTextAttribute as CFString, &settable) == .success,
           settable.boolValue {
            return true
        }
        if AXUIElementIsAttributeSettable(element, kAXValueAttribute as CFString, &settable) == .success,
           settable.boolValue {
            return true
        }
        let textRoles: Set<String> = ["AXTextField", "AXTextArea", "AXComboBox", "AXSearchField", "AXWebArea"]
        if let role, textRoles.contains(role) {
            return true
        }
        return hasSelectionRange
    }

    private static func selectionRange(of element: AXUIElement) -> AXTextRange? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangeAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return nil }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range),
              range.location >= 0, range.length >= 0,
              range.location <= Int.max - range.length else {
            return nil
        }
        return AXTextRange(location: range.location, length: range.length)
    }

    private static func selectionRangeCount(on element: AXUIElement, fallbackSingleSelection: Bool) -> Int {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXSelectedTextRangesAttribute as CFString, &value) == .success,
              let value, CFGetTypeID(value) == CFArrayGetTypeID(),
              let ranges = value as? [Any] else {
            return fallbackSingleSelection ? 1 : 0
        }
        return ranges.count
    }

    private static func isIMEComposing(on element: AXUIElement) -> Bool {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, "AXMarkedTextRange" as CFString, &value) == .success,
              let value, CFGetTypeID(value) == AXValueGetTypeID() else {
            return false
        }
        let axValue = unsafeDowncast(value, to: AXValue.self)
        guard AXValueGetType(axValue) == .cfRange else { return false }
        var range = CFRange()
        guard AXValueGetValue(axValue, .cfRange, &range) else { return false }
        return range.length > 0
    }

    private static func caretRect(of element: AXUIElement, range: AXTextRange) -> CGRect? {
        var cfRange = CFRange(location: range.location, length: max(0, range.length))
        guard let rangeVal = AXValueCreate(.cfRange, &cfRange) else { return nil }
        var boundsRef: CFTypeRef?
        guard AXUIElementCopyParameterizedAttributeValue(
            element,
            kAXBoundsForRangeParameterizedAttribute as CFString,
            rangeVal,
            &boundsRef
        ) == .success,
        let boundsRef, CFGetTypeID(boundsRef) == AXValueGetTypeID() else {
            return nil
        }
        let axValue = unsafeDowncast(boundsRef, to: AXValue.self)
        guard AXValueGetType(axValue) == .cgRect else { return nil }
        var rect = CGRect.zero
        guard AXValueGetValue(axValue, .cgRect, &rect), isValidCaretRect(rect) else {
            return nil
        }
        return rect
    }

    private static func elementFrame(_ element: AXUIElement) -> CGRect? {
        var posRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &posRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let posRef, let sizeRef,
              CFGetTypeID(posRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else {
            return nil
        }
        let posAX = unsafeDowncast(posRef, to: AXValue.self)
        let sizeAX = unsafeDowncast(sizeRef, to: AXValue.self)
        guard AXValueGetType(posAX) == .cgPoint, AXValueGetType(sizeAX) == .cgSize else { return nil }
        var origin = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(posAX, .cgPoint, &origin), AXValueGetValue(sizeAX, .cgSize, &size),
              size.width > 0, size.height > 0 else {
            return nil
        }
        return CGRect(origin: origin, size: size)
    }
}
