// Portions adapted from Muesli-HQ/muesli (native/MuesliNative/Sources/MuesliNativeApp/HotkeyShortcutRecorder.swift @ 51bf2884d7af522eb5e5906a6e92127153ea5c5c, MIT)
// Portions adapted from sindresorhus/KeyboardShortcuts (Sources/KeyboardShortcuts/RecorderCocoa.swift @ 772133d9dbe800fdac0473226822994c5c162c58, MIT)
// Copyright (c) 2026 Pranav Hari; Copyright (c) Sindre Sorhus <sindresorhus@gmail.com>
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: VoiceOver-accessible NSButton recorder, Space/Return/ESC keyboard flow,
// release-before-commit HotkeyShortcutCaptureState, opt-in Fn support, and zero preference writes.

@preconcurrency import AppKit
import Carbon
@preconcurrency import Sauce
import SwiftUI
import os

public enum ShortcutKeyEventOutcome: Equatable, Sendable {
    case ignored
    case cancelled
    case passThroughToFocus
    case pendingCommit(keyCode: Int, carbonModifiers: Int, usesFnOnly: Bool)
    case committed(keyCode: Int, carbonModifiers: Int, usesFnOnly: Bool, conflictWarning: String?)
    case validationError(String)
}

public struct HotkeyShortcutCaptureState: Equatable, Sendable {
    public private(set) var isListening = false
    public private(set) var pendingKeyCode: Int?
    public private(set) var pendingModifiers: Int?
    public private(set) var pendingFnOnly = false
    public private(set) var heldKeyCodes: Set<Int> = []

    public init() {}

    public mutating func beginListening() {
        isListening = true
        pendingKeyCode = nil
        pendingModifiers = nil
        pendingFnOnly = false
        heldKeyCodes.removeAll()
    }

    public mutating func cancelListening() {
        isListening = false
        pendingKeyCode = nil
        pendingModifiers = nil
        pendingFnOnly = false
        heldKeyCodes.removeAll()
    }

    public mutating func handleActivationKey(keyCode: Int, flags: NSEvent.ModifierFlags) -> Bool {
        guard !isListening else { return false }
        if keyCode == kVK_Space || keyCode == kVK_Return {
            beginListening()
            return true
        }
        return false
    }

    public mutating func handleKeyDown(
        keyCode: Int,
        modifierFlags: NSEvent.ModifierFlags,
        systemShortcuts: [SystemShortcutEntry]? = nil
    ) -> ShortcutKeyEventOutcome {
        guard isListening else {
            return handleActivationKey(keyCode: keyCode, flags: modifierFlags)
                ? .pendingCommit(keyCode: keyCode, carbonModifiers: 0, usesFnOnly: false)
                : .ignored
        }

        if keyCode == kVK_Escape {
            cancelListening()
            return .cancelled
        }
        if keyCode == kVK_Tab {
            cancelListening()
            return .passThroughToFocus
        }

        let cleanedFlags = SystemShortcutConflictDetector.removingSynthesizedFunctionModifier(
            modifierFlags,
            keyCode: keyCode
        )
        guard cleanedFlags.contains(.control) || cleanedFlags.contains(.option) || cleanedFlags.contains(.command) else {
            return .validationError("⌃ · ⌥ · ⌘ 중 하나 이상을 함께 누르세요")
        }

        var carbon = 0
        if cleanedFlags.contains(.control) { carbon |= controlKey }
        if cleanedFlags.contains(.option) { carbon |= optionKey }
        if cleanedFlags.contains(.command) { carbon |= cmdKey }
        if cleanedFlags.contains(.shift) { carbon |= shiftKey }

        heldKeyCodes.insert(keyCode)
        pendingKeyCode = keyCode
        pendingModifiers = carbon
        pendingFnOnly = false
        return .pendingCommit(keyCode: keyCode, carbonModifiers: carbon, usesFnOnly: false)
    }

    public mutating func handleKeyUp(
        keyCode: Int,
        modifierFlags: NSEvent.ModifierFlags,
        systemShortcuts: [SystemShortcutEntry]? = nil
    ) -> ShortcutKeyEventOutcome {
        guard isListening else { return .ignored }
        heldKeyCodes.remove(keyCode)
        return completeCombinationIfReleased(modifierFlags: modifierFlags, systemShortcuts: systemShortcuts)
    }

    public mutating func handleFlagsChanged(
        keyCode: Int,
        modifierFlags: NSEvent.ModifierFlags,
        allowFnOnly: Bool,
        systemShortcuts: [SystemShortcutEntry]? = nil
    ) -> ShortcutKeyEventOutcome {
        guard isListening else { return .ignored }

        if allowFnOnly,
           keyCode == kVK_Function,
           modifierFlags.contains(.function),
           modifierFlags.intersection([.control, .option, .command, .shift]).isEmpty {
            pendingKeyCode = kVK_Function
            pendingModifiers = 0
            pendingFnOnly = true
            return .pendingCommit(keyCode: kVK_Function, carbonModifiers: 0, usesFnOnly: true)
        }

        return completeCombinationIfReleased(modifierFlags: modifierFlags, systemShortcuts: systemShortcuts)
    }

    public mutating func completeCombinationIfReleased(
        modifierFlags: NSEvent.ModifierFlags,
        systemShortcuts: [SystemShortcutEntry]? = nil
    ) -> ShortcutKeyEventOutcome {
        guard isListening, heldKeyCodes.isEmpty else { return .ignored }
        let activeMods = modifierFlags.intersection([.control, .option, .command, .shift, .function])
        guard activeMods.isEmpty else { return .ignored }

        if pendingFnOnly {
            isListening = false
            pendingFnOnly = false
            pendingKeyCode = nil
            pendingModifiers = nil
            return .committed(keyCode: kVK_Function, carbonModifiers: 0, usesFnOnly: true, conflictWarning: nil)
        }

        guard let keyCode = pendingKeyCode, let carbonModifiers = pendingModifiers else {
            return .ignored
        }
        isListening = false
        pendingKeyCode = nil
        pendingModifiers = nil
        let warning = SystemShortcutConflictDetector.conflictWarning(
            keyCode: keyCode,
            carbonModifiers: carbonModifiers,
            systemShortcuts: systemShortcuts
        )
        return .committed(
            keyCode: keyCode,
            carbonModifiers: carbonModifiers,
            usesFnOnly: false,
            conflictWarning: warning
        )
    }
}

struct ShortcutRecorder: View {
    @Binding var keyCode: Int
    @Binding var modifiers: Int
    var fnHoldEnabled: Binding<Bool>?
    var onRecordingChange: ((Bool) -> Void)?

    @State private var conflictMessage: String?

    init(
        keyCode: Binding<Int>,
        modifiers: Binding<Int>,
        fnHoldEnabled: Binding<Bool>? = nil,
        onRecordingChange: ((Bool) -> Void)? = nil
    ) {
        _keyCode = keyCode
        _modifiers = modifiers
        self.fnHoldEnabled = fnHoldEnabled
        self.onRecordingChange = onRecordingChange
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ShortcutRecorderRepresentable(
                keyCode: $keyCode,
                modifiers: $modifiers,
                fnHoldEnabled: fnHoldEnabled,
                onRecordingChange: onRecordingChange,
                onConflictDetected: { warning in
                    conflictMessage = warning
                }
            )
            .frame(height: 32)
            .onAppear {
                refreshConflictWarning()
            }
            .onChange(of: keyCode) { _, _ in
                refreshConflictWarning()
            }
            .onChange(of: modifiers) { _, _ in
                refreshConflictWarning()
            }

            if let conflictMessage {
                HStack(spacing: 8) {
                    Label(conflictMessage, systemImage: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.error)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("키보드 설정 열기") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
            }

            if fnHoldEnabled?.wrappedValue == true {
                HStack(spacing: 8) {
                    Text("Fn(Globe) 길게 누르기를 사용하려면 macOS 설정에서 Globe 키 동작을 ‘동작 안 함’으로 설정하세요.")
                        .font(.system(size: 12))
                        .foregroundStyle(Theme.mutedOnControl)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Globe 설정 열기") {
                        if let url = URL(string: "x-apple.systempreferences:com.apple.Keyboard-Settings.extension") {
                            NSWorkspace.shared.open(url)
                        }
                    }
                    .controlSize(.small)
                }
            }
        }
    }

    private func refreshConflictWarning() {
        if fnHoldEnabled?.wrappedValue == true && keyCode == kVK_Function {
            conflictMessage = nil
        } else {
            conflictMessage = SystemShortcutConflictDetector.conflictWarning(
                keyCode: keyCode,
                carbonModifiers: modifiers
            )
        }
    }

    @MainActor
    static func shortcutTitle(keyCode: Int, modifiers: Int, fnHoldEnabled: Bool = false) -> String {
        if fnHoldEnabled && keyCode == kVK_Function {
            return "Fn (Globe)"
        }
        let symbols = [(controlKey, "⌃"), (optionKey, "⌥"), (shiftKey, "⇧"), (cmdKey, "⌘")]
            .filter { modifiers & $0.0 != 0 }.map(\.1).joined()
        let special = [kVK_Space: "Space", kVK_Return: "↩", kVK_Tab: "⇥", kVK_Delete: "⌫",
                       kVK_ForwardDelete: "⌦", kVK_LeftArrow: "←", kVK_RightArrow: "→",
                       kVK_UpArrow: "↑", kVK_DownArrow: "↓", kVK_Home: "↖", kVK_End: "↘",
                       kVK_PageUp: "⇞", kVK_PageDown: "⇟", kVK_Escape: "⎋"]
        if let key = special[keyCode] { return symbols + key }

        if let sauceKey = Sauce.shared.character(for: keyCode, modifiers: .none)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .uppercased(),
           !sauceKey.isEmpty,
           sauceKey.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) {
            return symbols + sauceKey
        }

        guard let code = UInt16(exactly: keyCode),
              let input = TISCopyCurrentASCIICapableKeyboardLayoutInputSource()?.takeRetainedValue(),
              let raw = TISGetInputSourceProperty(input, kTISPropertyUnicodeKeyLayoutData) else {
            return "설정된 단축키"
        }
        let data = Unmanaged<CFData>.fromOpaque(raw).takeUnretainedValue()
        guard CFDataGetLength(data) > 0, let bytes = CFDataGetBytePtr(data) else { return "설정된 단축키" }
        let layout = UnsafeRawPointer(bytes).assumingMemoryBound(to: UCKeyboardLayout.self)
        var dead: UInt32 = 0
        var length = 0
        var characters = [UniChar](repeating: 0, count: 8)
        let status = UCKeyTranslate(
            layout,
            code,
            UInt16(kUCKeyActionDisplay),
            0,
            UInt32(LMGetKbdType()),
            OptionBits(kUCKeyTranslateNoDeadKeysMask),
            &dead,
            characters.count,
            &length,
            &characters
        )
        guard status == noErr, length > 0, length <= characters.count else { return "설정된 단축키" }
        let key = String(decoding: characters.prefix(length), as: UTF16.self).uppercased()
        guard key.unicodeScalars.allSatisfy({ !CharacterSet.controlCharacters.contains($0) }) else { return "설정된 단축키" }
        return symbols + key
    }
}

private struct ShortcutRecorderRepresentable: NSViewRepresentable {
    @Binding var keyCode: Int
    @Binding var modifiers: Int
    var fnHoldEnabled: Binding<Bool>?
    var onRecordingChange: ((Bool) -> Void)?
    var onConflictDetected: (String?) -> Void

    private struct ObserverBox: @unchecked Sendable {
        let token: NSObjectProtocol
    }

    @MainActor final class AccessibleShortcutButton: NSButton {
        var captureState = HotkeyShortcutCaptureState()
        var allowFnOnly = false
        var configuredTitle = "단축키 변경"
        var onCommit: ((Int, Int, Bool, String?) -> Void)?
        var onListeningChanged: ((Bool) -> Void)?
        private let observerLock = OSAllocatedUnfairLock<ObserverBox?>(initialState: nil)

        override var acceptsFirstResponder: Bool { true }

        deinit {
            if let box = observerLock.withLock({ let b = $0; $0 = nil; return b }) {
                NotificationCenter.default.removeObserver(box.token)
            }
        }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            if let old = observerLock.withLock({ let b = $0; $0 = nil; return b }) {
                NotificationCenter.default.removeObserver(old.token)
            }
            guard let window else { return }
            let box = ObserverBox(token: NotificationCenter.default.addObserver(
                forName: NSWindow.didResignKeyNotification,
                object: window,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor in
                    self?.cancelFromFocusLoss()
                }
            })
            observerLock.withLock { $0 = box }
        }

        @objc func handleButtonPress(_ sender: Any?) {
            beginListeningFromInteraction()
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            beginListeningFromInteraction()
        }

        override func keyDown(with event: NSEvent) {
            let key = Int(event.keyCode)
            if !captureState.isListening {
                if captureState.handleActivationKey(keyCode: key, flags: event.modifierFlags) {
                    enterListeningUI()
                    return
                }
                super.keyDown(with: event)
                return
            }

            let outcome = captureState.handleKeyDown(keyCode: key, modifierFlags: event.modifierFlags)
            apply(outcome: outcome, originalEvent: event)
        }

        override func keyUp(with event: NSEvent) {
            guard captureState.isListening else {
                super.keyUp(with: event)
                return
            }
            let outcome = captureState.handleKeyUp(keyCode: Int(event.keyCode), modifierFlags: event.modifierFlags)
            apply(outcome: outcome, originalEvent: event)
        }

        override func flagsChanged(with event: NSEvent) {
            guard captureState.isListening else {
                super.flagsChanged(with: event)
                return
            }
            let outcome = captureState.handleFlagsChanged(
                keyCode: Int(event.keyCode),
                modifierFlags: event.modifierFlags,
                allowFnOnly: allowFnOnly
            )
            apply(outcome: outcome, originalEvent: event)
        }

        override func resignFirstResponder() -> Bool {
            cancelFromFocusLoss()
            return super.resignFirstResponder()
        }

        func beginListeningFromInteraction() {
            captureState.beginListening()
            enterListeningUI()
        }

        private func enterListeningUI() {
            title = allowFnOnly
                ? "단축키 또는 Fn을 누르세요 · Esc 취소"
                : "단축키를 누르세요 · Esc 취소"
            setAccessibilityLabel("새 받아쓰기 단축키 입력 대기 중. 조합키를 누르거나 Esc로 취소하세요.")
            onListeningChanged?(true)
        }

        private func cancelFromFocusLoss() {
            guard captureState.isListening else { return }
            captureState.cancelListening()
            title = configuredTitle
            setAccessibilityLabel("받아쓰기 단축키: \(configuredTitle)")
            onListeningChanged?(false)
        }

        private func apply(outcome: ShortcutKeyEventOutcome, originalEvent: NSEvent) {
            switch outcome {
            case .ignored:
                break
            case .cancelled:
                title = configuredTitle
                setAccessibilityLabel("받아쓰기 단축키: \(configuredTitle)")
                onListeningChanged?(false)
            case .passThroughToFocus:
                title = configuredTitle
                setAccessibilityLabel("받아쓰기 단축키: \(configuredTitle)")
                onListeningChanged?(false)
                super.keyDown(with: originalEvent)
            case .validationError(let msg):
                title = msg
            case .pendingCommit:
                title = "키를 놓으면 저장됩니다…"
            case .committed(let code, let mods, let usesFn, let warning):
                title = configuredTitle
                onListeningChanged?(false)
                onCommit?(code, mods, usesFn, warning)
            }
        }
    }

    func makeNSView(context: Context) -> AccessibleShortcutButton {
        let button = AccessibleShortcutButton(title: "", target: nil, action: nil)
        button.bezelStyle = .rounded
        button.target = button
        button.action = #selector(AccessibleShortcutButton.handleButtonPress(_:))
        button.setAccessibilityHelp("Space 또는 Return 키로 새 단축키를 녹음하고 Esc로 취소합니다.")
        return button
    }

    func updateNSView(_ view: AccessibleShortcutButton, context: Context) {
        view.isEnabled = context.environment.isEnabled
        view.allowFnOnly = fnHoldEnabled != nil
        view.onListeningChanged = onRecordingChange
        view.onCommit = { code, mods, usesFn, warning in
            fnHoldEnabled?.wrappedValue = usesFn
            keyCode = code
            modifiers = mods
            onConflictDetected(warning)
        }
        let titleText = ShortcutRecorder.shortcutTitle(
            keyCode: keyCode,
            modifiers: modifiers,
            fnHoldEnabled: fnHoldEnabled?.wrappedValue == true
        )
        view.configuredTitle = "\(titleText) · 변경"
        if !view.captureState.isListening {
            view.title = view.configuredTitle
            view.setAccessibilityLabel("받아쓰기 단축키 \(titleText), 변경")
        }
    }
}
