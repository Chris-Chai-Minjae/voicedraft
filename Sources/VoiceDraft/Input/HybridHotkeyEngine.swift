// Portions adapted from kitlangton/Hex (HexCore/Sources/HexCore/Logic/HotKeyProcessor.swift, HotKey.swift, KeyEventMonitorClient.swift @ 3e300721b8784ea19ede0359d8fbcca94cfb6a04, MIT)
// Portions adapted from humanitas-labs/parrot (Sources/ParrotCore/Audio/SilenceTrimmer.swift @ 473bdee11c017cac084af24d63381207d7a3437b, MIT)
// Copyright (c) 2025 Kit Langton; Copyright (c) 2026 Humanitas Labs
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: Carbon-only idle default (zero idle CGEventTap), active-only ESC abort,
// opt-in Fn fail-open guard, dedicated CFRunLoop teardown with CFMachPortInvalidate, and VAD utterance validity.

import AppKit
import Carbon
import Foundation
import IOKit.hid
import VoiceDraftCore
import os

public enum HotkeyMode: String, Codable, CaseIterable, Sendable {
    case carbonChordOnly = "carbon_chord_only"
    case carbonPlusFnHold = "carbon_plus_fn_hold"
    case doubleTapOptIn = "double_tap_opt_in"
    case handsFreeToggleOptIn = "hands_free_toggle_opt_in"
}

public enum HotkeyRuntimeState: String, Codable, Equatable, Sendable {
    case carbonReady = "carbon_ready"
    case sessionTapActive = "session_tap_active"
    case failOpenTimeout = "fail_open_timeout"
    case tccNeeded = "tcc_needed"
}

public struct DeviceModifierMask: OptionSet, Hashable, Codable, Sendable {
    public let rawValue: UInt32
    public init(rawValue: UInt32) { self.rawValue = rawValue }

    public static let leftControl = DeviceModifierMask(rawValue: 0x0001)
    public static let leftShift = DeviceModifierMask(rawValue: 0x0002)
    public static let rightShift = DeviceModifierMask(rawValue: 0x0004)
    public static let leftCommand = DeviceModifierMask(rawValue: 0x0008)
    public static let rightCommand = DeviceModifierMask(rawValue: 0x0010)
    public static let leftOption = DeviceModifierMask(rawValue: 0x0020)
    public static let rightOption = DeviceModifierMask(rawValue: 0x0040)
    public static let rightControl = DeviceModifierMask(rawValue: 0x2000)
    public static let secondaryFn = DeviceModifierMask(rawValue: 0x800000)
}

public enum HotkeyEventInput: Equatable, Sendable {
    case carbonPrimaryDown(nowNs: UInt64)
    case carbonPrimaryUp(nowNs: UInt64)
    case keyDown(keyCode: Int, isEscape: Bool, isFunctionOrMedia: Bool, nowNs: UInt64)
    case keyUp(keyCode: Int, nowNs: UInt64)
    case flagsChanged(keyCode: Int, fnPressed: Bool, extraModifiersPressed: Bool, nowNs: UInt64)
    case externalHIDKeyEvent(usagePage: UInt32, usage: UInt32, pressed: Bool, isFunctionOrMedia: Bool, nowNs: UInt64)
    case tapDisabledByTimeout
    case tapDisabledByUserInput
    case systemWakeOrSessionSwitch
    case watchdogTick(nowNs: UInt64)
    case sessionEndedExternally
}

public enum HotkeyAction: Equatable, Sendable {
    case startRecording
    case stopRecording
    case cancelRecording
    case reEnableTap
    case enterFailOpen(reason: String)
}

public struct HotkeyDecision: Equatable, Sendable {
    public let actions: [HotkeyAction]
    public let consumeEvent: Bool

    public init(actions: [HotkeyAction], consumeEvent: Bool) {
        self.actions = actions
        self.consumeEvent = consumeEvent
    }
}

public struct HotkeyStateMachine: Sendable {
    public static let pressRecordTTLNs: UInt64 = 30_000_000_000
    public static let defaultDoubleTapWindowNs: UInt64 = 300_000_000

    public var mode: HotkeyMode {
        didSet {
            if mode == .carbonPlusFnHold {
                fnTriggerEnabled = true
            }
        }
    }
    public var toggleBehavior: Bool
    public var fnTriggerEnabled: Bool
    public var pressRecordTTLNs: UInt64
    public var doubleTapWindowNs: UInt64

    public private(set) var sessionActive = false
    public private(set) var activeViaFn = false
    public private(set) var fnHeld = false
    public private(set) var carbonHeld = false
    public private(set) var extraKeysOrModifiersHeld = false
    public private(set) var isDirty = false
    public private(set) var doubleTapLocked = false
    public private(set) var lastTapReleaseAtNs: UInt64?
    public private(set) var holdStartedAtNs: UInt64?
    public private(set) var runtimeState: HotkeyRuntimeState = .carbonReady

    public init(
        mode: HotkeyMode = .carbonChordOnly,
        toggleBehavior: Bool = false,
        fnTriggerEnabled: Bool? = nil,
        pressRecordTTLNs: UInt64 = HotkeyStateMachine.pressRecordTTLNs,
        doubleTapWindowNs: UInt64 = HotkeyStateMachine.defaultDoubleTapWindowNs
    ) {
        self.mode = mode
        self.toggleBehavior = toggleBehavior
        self.fnTriggerEnabled = fnTriggerEnabled ?? (mode == .carbonPlusFnHold)
        self.pressRecordTTLNs = pressRecordTTLNs
        self.doubleTapWindowNs = doubleTapWindowNs
    }

    public mutating func syncSessionActive(_ active: Bool) {
        sessionActive = active
        if !active {
            activeViaFn = false
            carbonHeld = false
            doubleTapLocked = false
            holdStartedAtNs = nil
            updateRuntimeStateForSession()
        } else {
            runtimeState = .sessionTapActive
        }
    }

    public mutating func resetTransientTriggerState() {
        doubleTapLocked = false
        lastTapReleaseAtNs = nil
    }

    public mutating func handle(_ input: HotkeyEventInput) -> HotkeyDecision {
        switch input {
        case .carbonPrimaryDown(let nowNs):
            guard !carbonHeld else { return HotkeyDecision(actions: [], consumeEvent: false) }
            carbonHeld = true
            return handleTriggerDown(viaFn: false, nowNs: nowNs, consumeEvent: false)

        case .carbonPrimaryUp(let nowNs):
            guard carbonHeld else { return HotkeyDecision(actions: [], consumeEvent: false) }
            carbonHeld = false
            return handleTriggerUp(viaFn: false, nowNs: nowNs, consumeEvent: false)

        case .keyDown(_, let isEscape, _, _):
            if isEscape {
                guard sessionActive else {
                    return HotkeyDecision(actions: [], consumeEvent: false)
                }
                sessionActive = false
                activeViaFn = false
                fnHeld = false
                carbonHeld = false
                doubleTapLocked = false
                lastTapReleaseAtNs = nil
                holdStartedAtNs = nil
                isDirty = false
                updateRuntimeStateForSession()
                return HotkeyDecision(actions: [.cancelRecording], consumeEvent: true)
            }

            extraKeysOrModifiersHeld = true
            if fnHeld || (activeViaFn && !doubleTapLocked) {
                // Fail-open combo guard: Fn + F1..F12/media/printable key must immediately yield to the OS/app.
                isDirty = true
                if sessionActive && activeViaFn {
                    sessionActive = false
                    activeViaFn = false
                    doubleTapLocked = false
                    lastTapReleaseAtNs = nil
                    holdStartedAtNs = nil
                    updateRuntimeStateForSession()
                    return HotkeyDecision(actions: [.cancelRecording], consumeEvent: false)
                }
            }
            return HotkeyDecision(actions: [], consumeEvent: false)

        case .keyUp:
            extraKeysOrModifiersHeld = false
            if !fnHeld {
                isDirty = false
            }
            return HotkeyDecision(actions: [], consumeEvent: false)

        case .flagsChanged(let keyCode, let fnPressed, let extraModifiersPressed, let nowNs):
            extraKeysOrModifiersHeld = extraModifiersPressed
            guard fnTriggerEnabled || mode == .carbonPlusFnHold else {
                return HotkeyDecision(actions: [], consumeEvent: false)
            }

            let wasFnHeld = fnHeld
            fnHeld = fnPressed

            if extraModifiersPressed {
                if fnPressed || wasFnHeld || activeViaFn {
                    isDirty = true
                }
                if sessionActive && activeViaFn && !doubleTapLocked {
                    sessionActive = false
                    activeViaFn = false
                    lastTapReleaseAtNs = nil
                    holdStartedAtNs = nil
                    updateRuntimeStateForSession()
                    return HotkeyDecision(actions: [.cancelRecording], consumeEvent: false)
                }
                if !fnPressed {
                    isDirty = false
                }
                return HotkeyDecision(actions: [], consumeEvent: false)
            }

            if !fnPressed {
                isDirty = false
                if wasFnHeld {
                    return handleTriggerUp(viaFn: true, nowNs: nowNs, consumeEvent: false)
                }
                return HotkeyDecision(actions: [], consumeEvent: false)
            }

            // Fn is pressed without extra modifiers; Carbon chord retains single-owner priority if held.
            guard !carbonHeld else {
                return HotkeyDecision(actions: [], consumeEvent: false)
            }
            guard keyCode == kVK_Function || !wasFnHeld else {
                return HotkeyDecision(actions: [], consumeEvent: false)
            }
            guard !isDirty else {
                return HotkeyDecision(actions: [], consumeEvent: false)
            }

            if !wasFnHeld {
                return handleTriggerDown(viaFn: true, nowNs: nowNs, consumeEvent: false)
            }
            return HotkeyDecision(actions: [], consumeEvent: false)

        case .externalHIDKeyEvent(let usagePage, let usage, let pressed, let isFunctionOrMedia, let nowNs):
            if carbonHeld {
                // Single-owner Carbon priority: external HID must never steal an active Carbon chord.
                if pressed && isFunctionOrMedia {
                    isDirty = true
                }
                return HotkeyDecision(actions: [], consumeEvent: false)
            }

            let isExternalFnKey = Self.isExternalFnHIDUsage(usagePage: usagePage, usage: usage)
            if isFunctionOrMedia || (!isExternalFnKey && pressed) {
                extraKeysOrModifiersHeld = pressed
                if pressed && (fnHeld || (activeViaFn && !doubleTapLocked)) {
                    isDirty = true
                    if sessionActive && activeViaFn {
                        sessionActive = false
                        activeViaFn = false
                        doubleTapLocked = false
                        lastTapReleaseAtNs = nil
                        holdStartedAtNs = nil
                        updateRuntimeStateForSession()
                        return HotkeyDecision(actions: [.cancelRecording], consumeEvent: false)
                    }
                } else if !pressed && !fnHeld {
                    isDirty = false
                }
                return HotkeyDecision(actions: [], consumeEvent: false)
            }

            guard isExternalFnKey else {
                if !pressed {
                    extraKeysOrModifiersHeld = false
                    if !fnHeld { isDirty = false }
                }
                return HotkeyDecision(actions: [], consumeEvent: false)
            }

            guard fnTriggerEnabled || mode == .carbonPlusFnHold else {
                return HotkeyDecision(actions: [], consumeEvent: false)
            }

            let wasFnHeld = fnHeld
            fnHeld = pressed

            if !pressed {
                isDirty = false
                if wasFnHeld {
                    return handleTriggerUp(viaFn: true, nowNs: nowNs, consumeEvent: false)
                }
                return HotkeyDecision(actions: [], consumeEvent: false)
            }

            guard !isDirty else {
                return HotkeyDecision(actions: [], consumeEvent: false)
            }
            if !wasFnHeld {
                return handleTriggerDown(viaFn: true, nowNs: nowNs, consumeEvent: false)
            }
            return HotkeyDecision(actions: [], consumeEvent: false)

        case .tapDisabledByTimeout:
            return HotkeyDecision(actions: [.reEnableTap], consumeEvent: false)

        case .tapDisabledByUserInput:
            sessionActive = false
            activeViaFn = false
            fnHeld = false
            carbonHeld = false
            doubleTapLocked = false
            lastTapReleaseAtNs = nil
            isDirty = false
            holdStartedAtNs = nil
            runtimeState = .failOpenTimeout
            return HotkeyDecision(actions: [.enterFailOpen(reason: "tap_disabled_by_user_input")], consumeEvent: false)

        case .systemWakeOrSessionSwitch:
            let hadHeld = fnHeld || carbonHeld
            fnHeld = false
            carbonHeld = false
            extraKeysOrModifiersHeld = false
            isDirty = false
            if hadHeld && sessionActive && !doubleTapLocked {
                sessionActive = false
                activeViaFn = false
                holdStartedAtNs = nil
                updateRuntimeStateForSession()
                return HotkeyDecision(actions: [.stopRecording], consumeEvent: false)
            }
            return HotkeyDecision(actions: [], consumeEvent: false)

        case .watchdogTick(let nowNs):
            guard let started = holdStartedAtNs,
                  sessionActive,
                  !toggleBehavior,
                  !doubleTapLocked,
                  mode != .handsFreeToggleOptIn,
                  nowNs >= started,
                  nowNs - started >= pressRecordTTLNs else {
                return HotkeyDecision(actions: [], consumeEvent: false)
            }
            sessionActive = false
            activeViaFn = false
            fnHeld = false
            carbonHeld = false
            isDirty = false
            holdStartedAtNs = nil
            updateRuntimeStateForSession()
            return HotkeyDecision(actions: [.stopRecording], consumeEvent: false)

        case .sessionEndedExternally:
            sessionActive = false
            activeViaFn = false
            fnHeld = false
            carbonHeld = false
            extraKeysOrModifiersHeld = false
            doubleTapLocked = false
            lastTapReleaseAtNs = nil
            isDirty = false
            holdStartedAtNs = nil
            updateRuntimeStateForSession()
            return HotkeyDecision(actions: [], consumeEvent: false)
        }
    }

    private mutating func handleTriggerDown(viaFn: Bool, nowNs: UInt64, consumeEvent: Bool) -> HotkeyDecision {
        let isToggle = toggleBehavior || mode == .handsFreeToggleOptIn
        if isToggle {
            doubleTapLocked = false
            lastTapReleaseAtNs = nil
            if sessionActive {
                sessionActive = false
                activeViaFn = false
                holdStartedAtNs = nil
                updateRuntimeStateForSession()
                return HotkeyDecision(actions: [.stopRecording], consumeEvent: consumeEvent)
            } else {
                sessionActive = true
                activeViaFn = viaFn
                holdStartedAtNs = nowNs
                runtimeState = .sessionTapActive
                return HotkeyDecision(actions: [.startRecording], consumeEvent: consumeEvent)
            }
        }

        if mode == .doubleTapOptIn {
            if sessionActive && doubleTapLocked {
                doubleTapLocked = false
                lastTapReleaseAtNs = nil
                sessionActive = false
                activeViaFn = false
                holdStartedAtNs = nil
                updateRuntimeStateForSession()
                return HotkeyDecision(actions: [.stopRecording], consumeEvent: consumeEvent)
            }
            if !sessionActive,
               let lastRelease = lastTapReleaseAtNs,
               nowNs >= lastRelease,
               (nowNs - lastRelease) <= doubleTapWindowNs {
                lastTapReleaseAtNs = nil
                doubleTapLocked = true
                sessionActive = true
                activeViaFn = viaFn
                holdStartedAtNs = nil
                runtimeState = .sessionTapActive
                return HotkeyDecision(actions: [.startRecording], consumeEvent: consumeEvent)
            }
            guard !sessionActive else { return HotkeyDecision(actions: [], consumeEvent: consumeEvent) }
            lastTapReleaseAtNs = nil
            doubleTapLocked = false
            sessionActive = true
            activeViaFn = viaFn
            holdStartedAtNs = nowNs
            runtimeState = .sessionTapActive
            return HotkeyDecision(actions: [.startRecording], consumeEvent: consumeEvent)
        }

        guard !sessionActive else { return HotkeyDecision(actions: [], consumeEvent: consumeEvent) }
        sessionActive = true
        activeViaFn = viaFn
        holdStartedAtNs = nowNs
        runtimeState = .sessionTapActive
        return HotkeyDecision(actions: [.startRecording], consumeEvent: consumeEvent)
    }

    private mutating func handleTriggerUp(viaFn: Bool, nowNs: UInt64, consumeEvent: Bool) -> HotkeyDecision {
        let isToggle = toggleBehavior || mode == .handsFreeToggleOptIn
        if isToggle {
            return HotkeyDecision(actions: [], consumeEvent: consumeEvent)
        }
        if mode == .doubleTapOptIn {
            if doubleTapLocked {
                return HotkeyDecision(actions: [], consumeEvent: consumeEvent)
            }
            guard sessionActive, activeViaFn == viaFn else {
                return HotkeyDecision(actions: [], consumeEvent: consumeEvent)
            }
            let heldDurationNs = holdStartedAtNs.map { nowNs >= $0 ? nowNs - $0 : 0 } ?? .max
            sessionActive = false
            activeViaFn = false
            holdStartedAtNs = nil
            updateRuntimeStateForSession()
            if heldDurationNs <= doubleTapWindowNs {
                lastTapReleaseAtNs = nowNs
                return HotkeyDecision(actions: [.cancelRecording], consumeEvent: consumeEvent)
            } else {
                lastTapReleaseAtNs = nil
                return HotkeyDecision(actions: [.stopRecording], consumeEvent: consumeEvent)
            }
        }

        if sessionActive && activeViaFn == viaFn {
            sessionActive = false
            activeViaFn = false
            holdStartedAtNs = nil
            updateRuntimeStateForSession()
            return HotkeyDecision(actions: [.stopRecording], consumeEvent: consumeEvent)
        }
        return HotkeyDecision(actions: [], consumeEvent: consumeEvent)
    }

    public static func isExternalFnHIDUsage(usagePage: UInt32, usage: UInt32) -> Bool {
        (usagePage == 0x0C && usage == 0x029D) || (usagePage == 0xFF01 && usage == 0x0003)
    }

    public static func isExternalFunctionOrMediaHIDUsage(usagePage: UInt32, usage: UInt32) -> Bool {
        if usagePage == UInt32(kHIDPage_KeyboardOrKeypad) {
            // F1..F12 (0x3A..0x45) and F13..F24 (0x68..0x73).
            return (0x3A...0x45).contains(usage) || (0x68...0x73).contains(usage)
        }
        if usagePage == UInt32(kHIDPage_Consumer) && !isExternalFnHIDUsage(usagePage: usagePage, usage: usage) {
            return usage != 0
        }
        return false
    }

    private mutating func updateRuntimeStateForSession() {
        runtimeState = sessionActive ? .sessionTapActive : .carbonReady
    }

    /// Replaces naive `<700ms` duration drops with VAD + non-empty final transcript validity (CR-11 / EXP-02).
    public static func isValidUtterance(hasVADVoice: Bool, finalTranscript: String) -> Bool {
        let trimmed = finalTranscript.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        return hasVADVoice || !trimmed.isEmpty
    }

    public static func evaluateSpeechActivity(pcm16le: Data) -> Bool {
        AudioRMSMetrics.detectSpeech(in: pcm16le)
    }

    public static func isFunctionOrMediaKeyCode(_ keyCode: Int) -> Bool {
        let fKeys: Set<Int> = [
            kVK_F1, kVK_F2, kVK_F3, kVK_F4, kVK_F5, kVK_F6,
            kVK_F7, kVK_F8, kVK_F9, kVK_F10, kVK_F11, kVK_F12,
            kVK_F13, kVK_F14, kVK_F15, kVK_F16, kVK_F17, kVK_F18, kVK_F19, kVK_F20
        ]
        return fKeys.contains(keyCode)
    }
}

public enum EventTapSubscriptionMode: Equatable, Sendable {
    case none
    case sessionEscapeOnly
    case fnHoldAndSessionEscape
}

public protocol EventTapHandle: AnyObject, Sendable {
    var mode: EventTapSubscriptionMode { get }
    var isInvalidated: Bool { get }
    func reEnable()
    func invalidate()
}

public protocol EventTapFactory: Sendable {
    func createTap(
        mode: EventTapSubscriptionMode,
        handler: @escaping @Sendable (HotkeyEventInput) -> Bool
    ) -> (any EventTapHandle)?
}

private final class LiveCFRunLoopEventTapHandle: EventTapHandle, @unchecked Sendable {
    let mode: EventTapSubscriptionMode
    private let stateLock = NSLock()
    private var _isInvalidated = false
    private var tapPort: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private var runLoop: CFRunLoop?
    private var handler: (@Sendable (HotkeyEventInput) -> Bool)?

    var isInvalidated: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isInvalidated
    }

    init?(
        mode: EventTapSubscriptionMode,
        handler: @escaping @Sendable (HotkeyEventInput) -> Bool
    ) {
        self.mode = mode
        self.handler = handler
        guard mode != .none else { return nil }

        let ready = DispatchSemaphore(value: 0)
        let createdFlag = OSAllocatedUnfairLock(initialState: false)

        let thread = Thread { [weak self] in
            guard let self else {
                ready.signal()
                return
            }
            var mask: CGEventMask = 0
            switch mode {
            case .none:
                ready.signal()
                return
            case .sessionEscapeOnly:
                mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
            case .fnHoldAndSessionEscape:
                mask = CGEventMask(1 << CGEventType.flagsChanged.rawValue)
                    | CGEventMask(1 << CGEventType.keyDown.rawValue)
                    | CGEventMask(1 << CGEventType.keyUp.rawValue)
            }

            let unmanagedSelf = Unmanaged.passRetained(self)
            guard let port = CGEvent.tapCreate(
                tap: .cgSessionEventTap,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: { _, type, event, refcon in
                    guard let refcon else { return Unmanaged.passUnretained(event) }
                    let handle = Unmanaged<LiveCFRunLoopEventTapHandle>.fromOpaque(refcon).takeUnretainedValue()
                    return handle.processEvent(type: type, event: event)
                },
                userInfo: unmanagedSelf.toOpaque()
            ) else {
                unmanagedSelf.release()
                ready.signal()
                return
            }

            let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, port, 0)
            let loop = CFRunLoopGetCurrent()

            self.stateLock.lock()
            let alreadyCancelled = self._isInvalidated
            if !alreadyCancelled {
                self.tapPort = port
                self.runLoopSource = source
                self.runLoop = loop
            }
            self.stateLock.unlock()

            if alreadyCancelled {
                CGEvent.tapEnable(tap: port, enable: false)
                CFMachPortInvalidate(port)
                unmanagedSelf.release()
                ready.signal()
                return
            }

            if let source {
                CFRunLoopAddSource(loop, source, .commonModes)
            }
            CGEvent.tapEnable(tap: port, enable: true)
            createdFlag.withLock { $0 = true }
            ready.signal()

            CFRunLoopRun()

            // Run loop exited; release mach port & self retain cleanly.
            self.stateLock.lock()
            if let source = self.runLoopSource {
                CFRunLoopRemoveSource(loop, source, .commonModes)
            }
            if let port = self.tapPort {
                CGEvent.tapEnable(tap: port, enable: false)
                CFMachPortInvalidate(port)
            }
            self.tapPort = nil
            self.runLoopSource = nil
            self.runLoop = nil
            self.handler = nil
            self.stateLock.unlock()
            unmanagedSelf.release()
        }
        thread.name = "local.voicedraft.hotkey-tap"
        thread.qualityOfService = .userInteractive
        thread.start()

        _ = ready.wait(timeout: .now() + .seconds(2))
        if !createdFlag.withLock({ $0 }) {
            invalidate()
            return nil
        }
    }

    func reEnable() {
        stateLock.lock()
        let port = tapPort
        let invalidated = _isInvalidated
        stateLock.unlock()
        if !invalidated, let port {
            CGEvent.tapEnable(tap: port, enable: true)
        }
    }

    func invalidate() {
        stateLock.lock()
        guard !_isInvalidated else {
            stateLock.unlock()
            return
        }
        _isInvalidated = true
        let port = tapPort
        let source = runLoopSource
        let loop = runLoop
        stateLock.unlock()

        if let port {
            CGEvent.tapEnable(tap: port, enable: false)
            CFMachPortInvalidate(port)
        }
        if let loop {
            if let source {
                CFRunLoopRemoveSource(loop, source, .commonModes)
            }
            CFRunLoopStop(loop)
        }
    }

    private func processEvent(type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        stateLock.lock()
        let invalidated = _isInvalidated
        let currentHandler = handler
        stateLock.unlock()

        guard !invalidated, let currentHandler else {
            return Unmanaged.passUnretained(event)
        }

        let nowNs = HostClock.nowNanoseconds()
        let input: HotkeyEventInput?
        switch type {
        case .tapDisabledByTimeout:
            input = .tapDisabledByTimeout
        case .tapDisabledByUserInput:
            input = .tapDisabledByUserInput
        case .keyDown:
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            input = .keyDown(
                keyCode: keyCode,
                isEscape: keyCode == kVK_Escape,
                isFunctionOrMedia: HotkeyStateMachine.isFunctionOrMediaKeyCode(keyCode),
                nowNs: nowNs
            )
        case .keyUp:
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            input = .keyUp(keyCode: keyCode, nowNs: nowNs)
        case .flagsChanged:
            let keyCode = Int(event.getIntegerValueField(.keyboardEventKeycode))
            let flags = event.flags
            let fnPressed = flags.contains(.maskSecondaryFn)
            let extraMods = !flags.intersection([.maskCommand, .maskControl, .maskAlternate, .maskShift]).isEmpty
            input = .flagsChanged(
                keyCode: keyCode,
                fnPressed: fnPressed,
                extraModifiersPressed: extraMods,
                nowNs: nowNs
            )
        default:
            input = nil
        }

        guard let input else {
            return Unmanaged.passUnretained(event)
        }
        let shouldConsume = currentHandler(input)
        return shouldConsume ? nil : Unmanaged.passUnretained(event)
    }
}

public struct LiveCFRunLoopEventTapFactory: EventTapFactory {
    public init() {}

    public func createTap(
        mode: EventTapSubscriptionMode,
        handler: @escaping @Sendable (HotkeyEventInput) -> Bool
    ) -> (any EventTapHandle)? {
        LiveCFRunLoopEventTapHandle(mode: mode, handler: handler)
    }
}

public protocol ExternalKeyboardHIDHandle: AnyObject, Sendable {
    var isClosed: Bool { get }
    func close()
}

public protocol ExternalKeyboardHIDFactory: Sendable {
    func createMonitor(
        handler: @escaping @Sendable (HotkeyEventInput) -> Void,
        onFailOpen: @escaping @Sendable (String) -> Void
    ) -> (any ExternalKeyboardHIDHandle)?
}

public struct NoOpExternalKeyboardHIDFactory: ExternalKeyboardHIDFactory {
    public init() {}

    public func createMonitor(
        handler: @escaping @Sendable (HotkeyEventInput) -> Void,
        onFailOpen: @escaping @Sendable (String) -> Void
    ) -> (any ExternalKeyboardHIDHandle)? {
        nil
    }
}

private final class LiveExternalKeyboardHIDHandle: ExternalKeyboardHIDHandle, @unchecked Sendable {
    private let stateLock = NSLock()
    private var _isClosed = false
    private var manager: IOHIDManager?
    private var runLoop: CFRunLoop?
    private var handler: (@Sendable (HotkeyEventInput) -> Void)?

    var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isClosed
    }

    init?(
        handler: @escaping @Sendable (HotkeyEventInput) -> Void,
        onFailOpen: @escaping @Sendable (String) -> Void
    ) {
        // Never attempt IOHIDManagerOpen unless Input Monitoring permission is already granted; fail open safely.
        guard IOHIDCheckAccess(kIOHIDRequestTypeListenEvent) == kIOHIDAccessTypeGranted else {
            onFailOpen("hid_not_permitted")
            return nil
        }

        self.handler = handler
        let ready = DispatchSemaphore(value: 0)
        let startedFlag = OSAllocatedUnfairLock(initialState: false)
        let failureReason = OSAllocatedUnfairLock<String?>(initialState: nil)

        let thread = Thread { [weak self] in
            guard let self else {
                ready.signal()
                return
            }

            let hidManager = IOHIDManagerCreate(kCFAllocatorDefault, IOOptionBits(kIOHIDOptionsTypeNone))
            let matching: [[String: Any]] = [
                [
                    kIOHIDDeviceUsagePageKey: Int(kHIDPage_GenericDesktop),
                    kIOHIDDeviceUsageKey: Int(kHIDUsage_GD_Keyboard)
                ],
                [
                    kIOHIDDeviceUsagePageKey: Int(kHIDPage_GenericDesktop),
                    kIOHIDDeviceUsageKey: Int(kHIDUsage_GD_Keypad)
                ]
            ]
            IOHIDManagerSetDeviceMatchingMultiple(hidManager, matching as CFArray)

            let status = IOHIDManagerOpen(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
            guard status == kIOReturnSuccess else {
                IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
                failureReason.withLock { $0 = (status == kIOReturnNotPermitted) ? "hid_not_permitted" : "hid_open_failed" }
                ready.signal()
                return
            }

            let unmanagedSelf = Unmanaged.passRetained(self)
            IOHIDManagerRegisterInputValueCallback(
                hidManager,
                { context, result, _, value in
                    guard result == kIOReturnSuccess, let context else { return }
                    let handle = Unmanaged<LiveExternalKeyboardHIDHandle>.fromOpaque(context).takeUnretainedValue()
                    handle.handleInputValue(value)
                },
                unmanagedSelf.toOpaque()
            )

            guard let loop = CFRunLoopGetCurrent() else {
                IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
                unmanagedSelf.release()
                failureReason.withLock { $0 = "hid_runloop_unavailable" }
                ready.signal()
                return
            }
            self.stateLock.lock()
            let alreadyClosed = self._isClosed
            if !alreadyClosed {
                self.manager = hidManager
                self.runLoop = loop
            }
            self.stateLock.unlock()

            if alreadyClosed {
                IOHIDManagerRegisterInputValueCallback(hidManager, nil, nil)
                IOHIDManagerClose(hidManager, IOOptionBits(kIOHIDOptionsTypeNone))
                unmanagedSelf.release()
                ready.signal()
                return
            }

            IOHIDManagerScheduleWithRunLoop(hidManager, loop, CFRunLoopMode.commonModes.rawValue)
            startedFlag.withLock { $0 = true }
            ready.signal()

            CFRunLoopRun()

            self.stateLock.lock()
            let activeManager = self.manager
            self.manager = nil
            self.runLoop = nil
            self.handler = nil
            self.stateLock.unlock()

            if let activeManager {
                IOHIDManagerRegisterInputValueCallback(activeManager, nil, nil)
                IOHIDManagerUnscheduleFromRunLoop(activeManager, loop, CFRunLoopMode.commonModes.rawValue)
                IOHIDManagerClose(activeManager, IOOptionBits(kIOHIDOptionsTypeNone))
            }
            unmanagedSelf.release()
        }
        thread.name = "local.voicedraft.hid-monitor"
        thread.qualityOfService = .userInteractive
        thread.start()

        _ = ready.wait(timeout: .now() + .seconds(2))
        if !startedFlag.withLock({ $0 }) {
            let reason = failureReason.withLock({ $0 }) ?? "hid_init_timeout"
            close()
            onFailOpen(reason)
            return nil
        }
    }

    func close() {
        stateLock.lock()
        guard !_isClosed else {
            stateLock.unlock()
            return
        }
        _isClosed = true
        handler = nil
        let loop = runLoop
        stateLock.unlock()

        if let loop {
            CFRunLoopPerformBlock(loop, CFRunLoopMode.commonModes.rawValue) {
                CFRunLoopStop(loop)
            }
            CFRunLoopWakeUp(loop)
            CFRunLoopStop(loop)
        }
    }

    private func handleInputValue(_ value: IOHIDValue) {
        stateLock.lock()
        let closed = _isClosed
        let currentHandler = handler
        stateLock.unlock()
        guard !closed, let currentHandler else { return }

        let element = IOHIDValueGetElement(value)
        let usagePage = IOHIDElementGetUsagePage(element)
        let usage = IOHIDElementGetUsage(element)
        guard usage > 0 else { return }

        let device = IOHIDElementGetDevice(element)
        if let builtIn = IOHIDDeviceGetProperty(device, kIOHIDBuiltInKey as CFString) as? Bool, builtIn {
            // Built-in keyboard events stay owned by Carbon + session CGEventTap.
            return
        }

        let pressed = IOHIDValueGetIntegerValue(value) != 0
        let isFunctionOrMedia = HotkeyStateMachine.isExternalFunctionOrMediaHIDUsage(usagePage: usagePage, usage: usage)
        let isExternalFn = HotkeyStateMachine.isExternalFnHIDUsage(usagePage: usagePage, usage: usage)
        let isKeyboardUsage = (usagePage == UInt32(kHIDPage_KeyboardOrKeypad) && usage >= 0x04 && usage <= 0xDF)

        guard isExternalFn || isFunctionOrMedia || isKeyboardUsage else { return }

        currentHandler(
            .externalHIDKeyEvent(
                usagePage: usagePage,
                usage: usage,
                pressed: pressed,
                isFunctionOrMedia: isFunctionOrMedia,
                nowNs: HostClock.nowNanoseconds()
            )
        )
    }
}

public struct LiveExternalKeyboardHIDFactory: ExternalKeyboardHIDFactory {
    public init() {}

    public func createMonitor(
        handler: @escaping @Sendable (HotkeyEventInput) -> Void,
        onFailOpen: @escaping @Sendable (String) -> Void
    ) -> (any ExternalKeyboardHIDHandle)? {
        LiveExternalKeyboardHIDHandle(handler: handler, onFailOpen: onFailOpen)
    }
}

@MainActor public final class HybridHotkeyEngine {
    public let carbonController: HotkeyController
    private let tapFactory: any EventTapFactory
    private let hidFactory: any ExternalKeyboardHIDFactory
    private let stateLock: OSAllocatedUnfairLock<HotkeyStateMachine>

    public var stateMachine: HotkeyStateMachine {
        stateLock.withLock { $0 }
    }
    public private(set) var activeTap: (any EventTapHandle)?
    public private(set) var activeHIDMonitor: (any ExternalKeyboardHIDHandle)?
    public private(set) var inputMonitoringProvenByEvents = false

    public var onStartRecording: () -> Void = {}
    public var onStopRecording: () -> Void = {}
    public var onCancelRecording: () -> Void = {}
    public var onFailOpen: (String) -> Void = { _ in }

    private var wakeObserver: NSObjectProtocol?
    private var sessionSwitchObserver: NSObjectProtocol?
    private var watchdogTask: Task<Void, Never>?
    private var installed = false

    public init(
        carbonController: HotkeyController = HotkeyController(),
        tapFactory: any EventTapFactory = LiveCFRunLoopEventTapFactory(),
        hidFactory: any ExternalKeyboardHIDFactory = LiveExternalKeyboardHIDFactory(),
        mode: HotkeyMode = .carbonChordOnly,
        toggleBehavior: Bool = false,
        fnTriggerEnabled: Bool? = nil
    ) {
        self.carbonController = carbonController
        self.tapFactory = tapFactory
        self.hidFactory = hidFactory
        self.stateLock = OSAllocatedUnfairLock(
            initialState: HotkeyStateMachine(
                mode: mode,
                toggleBehavior: toggleBehavior,
                fnTriggerEnabled: fnTriggerEnabled
            )
        )
    }

    public var requiredTapMode: EventTapSubscriptionMode {
        stateLock.withLock { sm in
            if sm.fnTriggerEnabled || sm.mode == .carbonPlusFnHold {
                return .fnHoldAndSessionEscape
            }
            return sm.sessionActive ? .sessionEscapeOnly : .none
        }
    }

    public var requiresExternalHIDMonitor: Bool {
        stateLock.withLock { sm in
            sm.fnTriggerEnabled || sm.mode == .doubleTapOptIn || sm.mode == .handsFreeToggleOptIn
        }
    }

    @discardableResult
    public func install() -> Bool {
        let isFnOnlyMode = stateLock.withLock { $0.mode == .carbonPlusFnHold }
        carbonController.registerPrimaryChord = !isFnOnlyMode
        carbonController.onPress = { [weak self] in
            self?.processInput(.carbonPrimaryDown(nowNs: HostClock.nowNanoseconds()))
        }
        carbonController.onRelease = { [weak self] in
            self?.processInput(.carbonPrimaryUp(nowNs: HostClock.nowNanoseconds()))
        }

        let carbonOK = carbonController.install()
        installed = true
        installSystemObservers()
        syncEventTap()
        syncHIDMonitor()
        return carbonOK
    }

    public func setMode(_ mode: HotkeyMode, toggleBehavior: Bool = false, fnTriggerEnabled: Bool? = nil) {
        stateLock.withLock { sm in
            sm.mode = mode
            sm.toggleBehavior = toggleBehavior
            sm.fnTriggerEnabled = fnTriggerEnabled ?? (mode == .carbonPlusFnHold)
            if !sm.sessionActive {
                sm.resetTransientTriggerState()
            }
        }
        if installed {
            carbonController.registerPrimaryChord = (mode != .carbonPlusFnHold)
            _ = carbonController.install()
            syncEventTap()
            syncHIDMonitor()
        }
    }

    public func setPaused(_ paused: Bool) {
        carbonController.paused = paused
    }

    public func setSessionActive(_ active: Bool) {
        stateLock.withLock { $0.syncSessionActive(active) }
        if active {
            startWatchdogIfNeeded()
        } else {
            watchdogTask?.cancel()
            watchdogTask = nil
        }
        if installed {
            syncEventTap()
            syncHIDMonitor()
        }
    }

    public func shutdown() {
        installed = false
        watchdogTask?.cancel()
        watchdogTask = nil
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        if let sessionSwitchObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(sessionSwitchObserver)
            self.sessionSwitchObserver = nil
        }
        activeTap?.invalidate()
        activeTap = nil
        activeHIDMonitor?.close()
        activeHIDMonitor = nil
        carbonController.shutdown()
        stateLock.withLock {
            $0.syncSessionActive(false)
            $0.resetTransientTriggerState()
        }
    }

    @discardableResult
    public func processInput(_ input: HotkeyEventInput) -> Bool {
        switch input {
        case .keyDown, .keyUp, .flagsChanged, .externalHIDKeyEvent:
            inputMonitoringProvenByEvents = true
        default:
            break
        }

        let decision = stateLock.withLock { $0.handle(input) }
        executeActions(decision.actions)
        return decision.consumeEvent
    }

    private func executeActions(_ actions: [HotkeyAction]) {
        for action in actions {
            switch action {
            case .startRecording:
                startWatchdogIfNeeded()
                syncEventTap()
                onStartRecording()
            case .stopRecording:
                watchdogTask?.cancel()
                watchdogTask = nil
                syncEventTap()
                onStopRecording()
            case .cancelRecording:
                watchdogTask?.cancel()
                watchdogTask = nil
                syncEventTap()
                onCancelRecording()
            case .reEnableTap:
                activeTap?.reEnable()
            case .enterFailOpen(let reason):
                watchdogTask?.cancel()
                watchdogTask = nil
                activeTap?.invalidate()
                activeTap = nil
                activeHIDMonitor?.close()
                activeHIDMonitor = nil
                onFailOpen(reason)
            }
        }
    }

    private func syncEventTap() {
        let desired = requiredTapMode
        if let activeTap {
            if activeTap.mode == desired && !activeTap.isInvalidated {
                return
            }
            activeTap.invalidate()
            self.activeTap = nil
        }
        guard desired != .none else { return }

        let lock = stateLock
        let created = tapFactory.createTap(mode: desired) { [weak self] input in
            let decision = lock.withLock { $0.handle(input) }
            let sawKeyInput: Bool
            switch input {
            case .keyDown, .keyUp, .flagsChanged: sawKeyInput = true
            default: sawKeyInput = false
            }
            if sawKeyInput || !decision.actions.isEmpty {
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    if sawKeyInput { self.inputMonitoringProvenByEvents = true }
                    if !decision.actions.isEmpty { self.executeActions(decision.actions) }
                }
            }
            return decision.consumeEvent
        }
        self.activeTap = created
        if created == nil && stateLock.withLock({ $0.fnTriggerEnabled || $0.mode == .carbonPlusFnHold }) {
            onFailOpen("event_tap_unavailable")
        }
    }

    private func syncHIDMonitor() {
        let needed = requiresExternalHIDMonitor
        if let activeHIDMonitor {
            if needed && !activeHIDMonitor.isClosed {
                return
            }
            activeHIDMonitor.close()
            self.activeHIDMonitor = nil
        }
        guard needed else { return }

        let lock = stateLock
        let created = hidFactory.createMonitor(
            handler: { [weak self] input in
                let decision = lock.withLock { $0.handle(input) }
                DispatchQueue.main.async { [weak self] in
                    guard let self else { return }
                    self.inputMonitoringProvenByEvents = true
                    if !decision.actions.isEmpty {
                        self.executeActions(decision.actions)
                    }
                }
            },
            onFailOpen: { [weak self] reason in
                DispatchQueue.main.async { [weak self] in
                    self?.onFailOpen(reason)
                }
            }
        )
        self.activeHIDMonitor = created
    }

    private func startWatchdogIfNeeded() {
        let shouldStart = stateLock.withLock { !$0.toggleBehavior && !$0.doubleTapLocked && $0.mode != .handsFreeToggleOptIn }
        guard watchdogTask == nil, shouldStart else { return }
        watchdogTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(500))
                guard let self, self.stateLock.withLock({ $0.sessionActive }) else { break }
                _ = self.processInput(.watchdogTick(nowNs: HostClock.nowNanoseconds()))
            }
        }
    }

    private func installSystemObservers() {
        guard wakeObserver == nil else { return }
        let center = NSWorkspace.shared.notificationCenter
        wakeObserver = center.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.processInput(.systemWakeOrSessionSwitch)
                self?.syncEventTap()
            }
        }
        sessionSwitchObserver = center.addObserver(
            forName: NSWorkspace.sessionDidBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor in
                self?.processInput(.systemWakeOrSessionSwitch)
                self?.syncEventTap()
            }
        }
    }
}
