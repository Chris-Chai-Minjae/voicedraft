// Portions adapted from sindresorhus/KeyboardShortcuts (Sources/KeyboardShortcuts/HotKey.swift @ 772133d9dbe800fdac0473226822994c5c162c58)
// Copyright (c) Sindre Sorhus <sindresorhus@gmail.com> (https://sindresorhus.com)
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: single-owner Carbon handler, zero-preference-write CopySymbolicHotKeys conflict detector, and transient ResultPopup bindings.

import AppKit
import Carbon
import Foundation

public struct SystemShortcutEntry: Equatable, Sendable {
    public let keyCode: Int
    public let carbonModifiers: Int

    public init(keyCode: Int, carbonModifiers: Int) {
        self.keyCode = keyCode
        self.carbonModifiers = carbonModifiers
    }
}

public enum SystemShortcutConflictDetector {
    public static let defaultReservedShortcuts: [(Int, Int, String)] = [
        (kVK_ANSI_T, controlKey | optionKey, "⌃⌥T (선택 글 번역)"),
        (kVK_ANSI_V, controlKey | optionKey, "⌃⌥V (클립보드 창)"),
        (kVK_ANSI_S, controlKey | optionKey, "⌃⌥S (AI 도우미)"),
        (kVK_ANSI_E, controlKey | optionKey, "⌃⌥E (결과 창 편집)"),
        (kVK_Return, controlKey | optionKey, "⌃⌥↩ (결과 창 복사)"),
        (kVK_Escape, controlKey | optionKey, "⌃⌥⎋ (결과 창 닫기)")
    ] + [
        kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
        kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9
    ].enumerated().map { ($0.element, controlKey | optionKey, "⌃⌥\($0.offset + 1) (사용자 명령)") }

    public static func removingSynthesizedFunctionModifier(
        _ flags: NSEvent.ModifierFlags,
        keyCode: Int
    ) -> NSEvent.ModifierFlags {
        let functionKeyCodes: Set<Int> = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
            kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
            kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20,
            kVK_LeftArrow, kVK_RightArrow, kVK_UpArrow, kVK_DownArrow,
            kVK_Home, kVK_End, kVK_PageUp, kVK_PageDown, kVK_ForwardDelete, kVK_Help
        ]
        var cleaned = flags.intersection(.deviceIndependentFlagsMask)
        if functionKeyCodes.contains(keyCode) {
            cleaned.remove(.function)
        }
        return cleaned
    }

    public static func activeSystemShortcuts() -> [SystemShortcutEntry] {
        var unmanaged: Unmanaged<CFArray>?
        let status = CopySymbolicHotKeys(&unmanaged)
        guard status == noErr, let cfArray = unmanaged?.takeRetainedValue() else {
            return []
        }
        guard let list = cfArray as? [[String: Any]] else { return [] }
        return list.compactMap { entry in
            let enabled = (entry[kHISymbolicHotKeyEnabled] as? Bool) ?? false
            guard enabled,
                  let code = entry[kHISymbolicHotKeyCode] as? Int,
                  let mods = entry[kHISymbolicHotKeyModifiers] as? Int else {
                return nil
            }
            let normalizedMods = mods & (controlKey | optionKey | shiftKey | cmdKey)
            return SystemShortcutEntry(keyCode: code, carbonModifiers: normalizedMods)
        }
    }

    public static func conflictWarning(
        keyCode: Int,
        carbonModifiers: Int,
        systemShortcuts: [SystemShortcutEntry]? = nil,
        reservedAppSlots: [(Int, Int, String)] = defaultReservedShortcuts
    ) -> String? {
        let normalizedMods = carbonModifiers & (controlKey | optionKey | shiftKey | cmdKey)
        for reserved in reservedAppSlots where reserved.0 == keyCode && (reserved.1 & (controlKey | optionKey | shiftKey | cmdKey)) == normalizedMods {
            return "VoiceDraft 내부 단축키(\(reserved.2))와 겹칩니다."
        }
        let sys = systemShortcuts ?? activeSystemShortcuts()
        if sys.contains(where: { $0.keyCode == keyCode && $0.carbonModifiers == normalizedMods }) {
            return "macOS 시스템 단축키와 충돌할 수 있습니다. 시스템 설정 > 키보드에서 확인하세요."
        }
        return nil
    }
}

public protocol CarbonHotKeyBackend: AnyObject {
    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef?
    func removeHandler(_ handler: EventHandlerRef)
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef?
    func unregisterHotKey(_ ref: EventHotKeyRef)
}

public final class LiveCarbonHotKeyBackend: CarbonHotKeyBackend {
    private var activeCallback: ((EventRef) -> OSStatus)?

    public init() {}

    public func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? {
        activeCallback = callback
        var handler: EventHandlerRef?
        var events = [
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed)),
            EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyReleased))
        ]
        let status = InstallEventHandler(GetApplicationEventTarget(), { _, event, context in
            guard let event, let context else { return OSStatus(eventNotHandledErr) }
            let rawEvent = UInt(bitPattern: event)
            let rawContext = UInt(bitPattern: context)
            return MainActor.assumeIsolated {
                guard let ctxPtr = UnsafeMutableRawPointer(bitPattern: rawContext),
                      let evtPtr = OpaquePointer(bitPattern: rawEvent) else {
                    return OSStatus(eventNotHandledErr)
                }
                let backend = Unmanaged<LiveCarbonHotKeyBackend>.fromOpaque(ctxPtr).takeUnretainedValue()
                return backend.activeCallback?(evtPtr) ?? OSStatus(eventNotHandledErr)
            }
        }, events.count, &events, Unmanaged.passUnretained(self).toOpaque(), &handler)
        if status != noErr {
            activeCallback = nil
            return nil
        }
        return handler
    }

    public func removeHandler(_ handler: EventHandlerRef) {
        RemoveEventHandler(handler)
        activeCallback = nil
    }

    public func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? {
        var reference: EventHotKeyRef?
        let result = RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &reference)
        if result != noErr {
            if let reference { UnregisterEventHotKey(reference) }
            return nil
        }
        return reference
    }

    public func unregisterHotKey(_ ref: EventHotKeyRef) {
        UnregisterEventHotKey(ref)
    }
}

@MainActor public final class HotkeyController {
    public static let signature = OSType(0x56445246)
    public static let popupCopyID: UInt32 = 31
    public static let popupEditID: UInt32 = 32
    public static let popupDismissID: UInt32 = 33

    private let backend: any CarbonHotKeyBackend
    private var hotkeys: [EventHotKeyRef] = []
    private var popupHotkeys: [EventHotKeyRef] = []
    private var handler: EventHandlerRef?

    public var registerPrimaryChord = true
    public var paused = false

    public var onPress: () -> Void = {}
    public var onRelease: () -> Void = {}
    public var commands: [Int: () -> Void] = [:]
    public var onTranslate: (() -> Void)?
    public var onClipboard: (() -> Void)?
    public var onAssistant: (() -> Void)?

    public var onPopupCopyAndClose: (() -> Void)?
    public var onPopupFocusEdit: (() -> Void)?
    public var onPopupDismiss: (() -> Void)?

    public var mainKeyCode: UInt32 = UInt32(kVK_Space)
    public var mainModifiers: UInt32 = UInt32(controlKey | optionKey)

    public init(backend: any CarbonHotKeyBackend = LiveCarbonHotKeyBackend()) {
        self.backend = backend
    }

    public var registeredMainCount: Int { hotkeys.count }
    public var isResultPopupShortcutsActive: Bool { !popupHotkeys.isEmpty }

    public func install() -> Bool {
        if handler == nil {
            guard let installed = backend.installHandler(callback: { [weak self] event in
                self?.handle(event) ?? OSStatus(eventNotHandledErr)
            }) else {
                shutdown()
                return false
            }
            handler = installed
        }

        for ref in hotkeys { backend.unregisterHotKey(ref) }
        hotkeys.removeAll()

        for (number, key, flags) in registrations {
            let identifier = EventHotKeyID(signature: Self.signature, id: number)
            guard let reference = backend.registerHotKey(keyCode: key, modifiers: flags, id: identifier) else {
                shutdown()
                return false
            }
            hotkeys.append(reference)
        }
        return true
    }

    public var registrations: [(id: UInt32, key: UInt32, modifiers: UInt32)] {
        let modifiers = UInt32(controlKey | optionKey)
        let digits = [kVK_ANSI_1, kVK_ANSI_2, kVK_ANSI_3, kVK_ANSI_4, kVK_ANSI_5,
                      kVK_ANSI_6, kVK_ANSI_7, kVK_ANSI_8, kVK_ANSI_9]
        var list: [(id: UInt32, key: UInt32, modifiers: UInt32)] = []
        if registerPrimaryChord {
            list.append((1, mainKeyCode, mainModifiers))
        }
        list += digits.enumerated().map { (UInt32($0.offset + 11), UInt32($0.element), modifiers) }
        list += [
            (21, UInt32(kVK_ANSI_T), modifiers),
            (22, UInt32(kVK_ANSI_V), modifiers),
            (23, UInt32(kVK_ANSI_S), modifiers)
        ]
        return list
    }

    /// Registers temporary ResultPopup-local Carbon shortcuts (`⌃⌥↩`, `⌃⌥E`, `⌃⌥⎋`) only while the popup is visible.
    @discardableResult
    public func installResultPopupShortcuts(
        onCopyAndClose: @escaping () -> Void,
        onFocusEdit: @escaping () -> Void,
        onDismiss: @escaping () -> Void
    ) -> Bool {
        removeResultPopupShortcuts()
        if handler == nil {
            guard let installed = backend.installHandler(callback: { [weak self] event in
                self?.handle(event) ?? OSStatus(eventNotHandledErr)
            }) else {
                return false
            }
            handler = installed
        }

        self.onPopupCopyAndClose = onCopyAndClose
        self.onPopupFocusEdit = onFocusEdit
        self.onPopupDismiss = onDismiss

        let modifiers = UInt32(controlKey | optionKey)
        let bindings: [(UInt32, UInt32, UInt32)] = [
            (Self.popupCopyID, UInt32(kVK_Return), modifiers),
            (Self.popupEditID, UInt32(kVK_ANSI_E), modifiers),
            (Self.popupDismissID, UInt32(kVK_Escape), modifiers)
        ]

        for (id, key, flags) in bindings {
            let identifier = EventHotKeyID(signature: Self.signature, id: id)
            guard let ref = backend.registerHotKey(keyCode: key, modifiers: flags, id: identifier) else {
                removeResultPopupShortcuts()
                return false
            }
            popupHotkeys.append(ref)
        }
        return true
    }

    public func removeResultPopupShortcuts() {
        for ref in popupHotkeys {
            backend.unregisterHotKey(ref)
        }
        popupHotkeys.removeAll()
        onPopupCopyAndClose = nil
        onPopupFocusEdit = nil
        onPopupDismiss = nil
    }

    public func handle(_ event: EventRef) -> OSStatus {
        guard GetEventClass(event) == OSType(kEventClassKeyboard) else { return OSStatus(eventNotHandledErr) }
        var identifier = EventHotKeyID()
        var actualSize = 0
        let status = GetEventParameter(
            event,
            EventParamName(kEventParamDirectObject),
            EventParamType(typeEventHotKeyID),
            nil,
            MemoryLayout<EventHotKeyID>.size,
            &actualSize,
            &identifier
        )
        guard status == noErr,
              actualSize == MemoryLayout<EventHotKeyID>.size,
              identifier.signature == Self.signature else {
            return OSStatus(eventNotHandledErr)
        }
        let kind = GetEventKind(event)
        return dispatchHotKey(id: identifier.id, kind: kind)
    }

    /// Directly testable Carbon dispatch entrypoint without constructing an opaque OS EventRef.
    public func dispatchHotKey(id: UInt32, kind: UInt32) -> OSStatus {
        if id == Self.popupCopyID || id == Self.popupEditID || id == Self.popupDismissID {
            guard kind == UInt32(kEventHotKeyPressed) else { return OSStatus(eventNotHandledErr) }
            switch id {
            case Self.popupCopyID: onPopupCopyAndClose?()
            case Self.popupEditID: onPopupFocusEdit?()
            case Self.popupDismissID: onPopupDismiss?()
            default: return OSStatus(eventNotHandledErr)
            }
            return noErr
        }

        guard !paused else { return OSStatus(eventNotHandledErr) }

        if id == 1 {
            switch kind {
            case UInt32(kEventHotKeyPressed): onPress()
            case UInt32(kEventHotKeyReleased): onRelease()
            default: return OSStatus(eventNotHandledErr)
            }
            return noErr
        }

        guard kind == UInt32(kEventHotKeyPressed) else { return OSStatus(eventNotHandledErr) }
        let action: (() -> Void)?
        switch id {
        case 11...19: action = commands[Int(id - 10)]
        case 21: action = onTranslate
        case 22: action = onClipboard
        case 23: action = onAssistant
        default: return OSStatus(eventNotHandledErr)
        }
        guard let action else { return OSStatus(eventNotHandledErr) }
        action()
        return noErr
    }

    public func shutdown() {
        removeResultPopupShortcuts()
        for reference in hotkeys {
            backend.unregisterHotKey(reference)
        }
        hotkeys.removeAll()
        if let handler {
            backend.removeHandler(handler)
        }
        handler = nil
    }
}
