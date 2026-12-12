// Portions adapted from Muesli-HQ/muesli (AudioDuckingController.swift, AudioRouteController.swift, AudioRouteClassifier @ 51bf2884d7af522eb5e5906a6e92127153ea5c5c, MIT)
// Portions adapted from opennookorg/betterwispr (Sources/BetterWisprCore/Audio/AudioInputs.swift @ 1fe15a50a296dee2cc6d35a8c1dc070680859723, Apache-2.0)
// Copyright (c) 2026 Pranav Hari; Copyright 2026 Kartik Labhshetwar
// Licensed under MIT / Apache-2.0 — see THIRD_PARTY_NOTICES.md
// Apache-2.0 Section 4(b) modification summary:
//   Rebuilt output ducking and microphone route resolution on pure public CoreAudio HAL APIs with Swift 6 Sendable
//   state locking, opt-in default-OFF fractional 0.25x ducking, manual-change protection, and zero-sleep termination restore.

import CoreAudio
import Foundation
import os

public enum AudioRouteKind: String, Equatable, Sendable {
    case builtIn
    case bluetooth
    case usb
    case virtualOrAggregate
    case other
}

public struct AudioOutputDeviceInfo: Equatable, Sendable {
    public let deviceID: AudioDeviceID
    public let uid: String
    public let name: String
    public let transportType: UInt32
    public let terminalType: UInt32
    public let dataSourceKind: UInt32

    public var routeKind: AudioRouteKind {
        AudioRouteClassifier.classify(self)
    }

    public init(
        deviceID: AudioDeviceID,
        uid: String,
        name: String,
        transportType: UInt32,
        terminalType: UInt32 = 0,
        dataSourceKind: UInt32 = 0
    ) {
        self.deviceID = deviceID
        self.uid = uid
        self.name = name
        self.transportType = transportType
        self.terminalType = terminalType
        self.dataSourceKind = dataSourceKind
    }
}

public enum AudioRouteClassifier {
    private static let usbHeadphonesTerminalType: UInt32 = 0x0302
    private static let usbHeadsetTerminalType: UInt32 = 0x0402
    private static let coreAudioHeadphonesDataSourceKind: UInt32 = 0x68647068 // 'hdph'

    public static func classify(transportType: UInt32) -> AudioRouteKind {
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return .bluetooth
        case kAudioDeviceTransportTypeBuiltIn:
            return .builtIn
        case kAudioDeviceTransportTypeUSB:
            return .usb
        case kAudioDeviceTransportTypeAggregate, kAudioDeviceTransportTypeVirtual:
            return .virtualOrAggregate
        default:
            return .other
        }
    }

    public static func classify(_ device: AudioOutputDeviceInfo) -> AudioRouteKind {
        classify(transportType: device.transportType)
    }

    public static func isHeadphoneOrHeadset(terminalType: UInt32, dataSourceKind: UInt32) -> Bool {
        if terminalType == kAudioStreamTerminalTypeHeadphones
            || terminalType == kAudioStreamTerminalTypeHeadsetMicrophone
            || terminalType == usbHeadphonesTerminalType
            || terminalType == usbHeadsetTerminalType {
            return true
        }
        if dataSourceKind == kAudioStreamTerminalTypeHeadphones
            || dataSourceKind == coreAudioHeadphonesDataSourceKind
            || dataSourceKind == usbHeadphonesTerminalType
            || dataSourceKind == usbHeadsetTerminalType {
            return true
        }
        return false
    }
}

public protocol CoreAudioHALBackend: Sendable {
    func defaultOutputDevice() -> AudioOutputDeviceInfo?
    func scalarVolumeElements(for deviceID: AudioDeviceID) -> [AudioObjectPropertyElement]
    func isVolumeSettable(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool
    func volumeScalar(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float32?
    func setVolumeScalar(_ volume: Float32, deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool
    func isMuteSettable(deviceID: AudioDeviceID) -> Bool
    func isMuted(deviceID: AudioDeviceID) -> Bool?
    func setMuted(_ muted: Bool, deviceID: AudioDeviceID) -> Bool
    func hasOtherProcessRunningAudioInput(excludingPID: pid_t) -> Bool
}

public struct LiveCoreAudioHALBackend: CoreAudioHALBackend {
    public init() {}

    public func defaultOutputDevice() -> AudioOutputDeviceInfo? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0,
            nil,
            &size,
            &deviceID
        )
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else {
            return nil
        }

        let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID) ?? "output-\(deviceID)"
        let name = stringProperty(deviceID, selector: kAudioObjectPropertyName) ?? "출력 장치"
        let transportType = uint32Property(deviceID, selector: kAudioDevicePropertyTransportType, scope: kAudioObjectPropertyScopeGlobal) ?? 0
        let terminalType = firstOutputStreamTerminalType(deviceID)
        let dataSourceKind = outputDataSourceKind(deviceID)

        return AudioOutputDeviceInfo(
            deviceID: deviceID,
            uid: uid,
            name: name,
            transportType: transportType,
            terminalType: terminalType,
            dataSourceKind: dataSourceKind
        )
    }

    public func scalarVolumeElements(for deviceID: AudioDeviceID) -> [AudioObjectPropertyElement] {
        let master = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
        if hasOutputScalarVolume(deviceID: deviceID, element: master),
           isVolumeSettable(deviceID: deviceID, element: master) {
            return [master]
        }
        return [1, 2].filter { element in
            hasOutputScalarVolume(deviceID: deviceID, element: element)
                && isVolumeSettable(deviceID: deviceID, element: element)
        }
    }

    public func isVolumeSettable(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(deviceID, &address, &settable)
        return status == noErr && settable.boolValue
    }

    public func volumeScalar(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float32? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: Float32 = 0
        var size = UInt32(MemoryLayout<Float32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        guard status == noErr, value.isFinite else { return nil }
        return value
    }

    public func setVolumeScalar(_ volume: Float32, deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        guard isVolumeSettable(deviceID: deviceID, element: element) else { return false }
        var clamped = max(Float32(0), min(Float32(1), volume))
        let size = UInt32(MemoryLayout<Float32>.size)
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &clamped) == noErr
    }

    public func isMuteSettable(deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var settable: DarwinBoolean = false
        let status = AudioObjectIsPropertySettable(deviceID, &address, &settable)
        return status == noErr && settable.boolValue
    }

    public func isMuted(deviceID: AudioDeviceID) -> Bool? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value)
        guard status == noErr else { return nil }
        return value != 0
    }

    public func setMuted(_ muted: Bool, deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyMute,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard isMuteSettable(deviceID: deviceID) else { return false }
        var value: UInt32 = muted ? 1 : 0
        let size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectSetPropertyData(deviceID, &address, 0, nil, size, &value) == noErr
    }

    public func hasOtherProcessRunningAudioInput(excludingPID: pid_t) -> Bool {
        var listAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let systemObject = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectHasProperty(systemObject, &listAddress) else { return false }

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(systemObject, &listAddress, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return false
        }
        let count = Int(dataSize) / MemoryLayout<AudioObjectID>.size
        guard count > 0 else { return false }

        var processIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(systemObject, &listAddress, 0, nil, &dataSize, &processIDs) == noErr else {
            return false
        }

        let actualCount = min(count, Int(dataSize) / MemoryLayout<AudioObjectID>.size)
        for index in 0..<actualCount {
            let processObject = processIDs[index]
            guard processObject != AudioObjectID(kAudioObjectUnknown) else { continue }

            var pidAddress = AudioObjectPropertyAddress(
                mSelector: kAudioProcessPropertyPID,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var pid: pid_t = 0
            var pidSize = UInt32(MemoryLayout<pid_t>.size)
            guard AudioObjectGetPropertyData(processObject, &pidAddress, 0, nil, &pidSize, &pid) == noErr,
                  pid > 0,
                  pid != excludingPID else {
                continue
            }

            if let runningInput = uint32Property(
                processObject,
                selector: kAudioProcessPropertyIsRunningInput,
                scope: kAudioObjectPropertyScopeGlobal
            ), runningInput != 0 {
                return true
            }
        }
        return false
    }

    private func hasOutputScalarVolume(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyVolumeScalar,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: element
        )
        return AudioObjectHasProperty(deviceID, &address)
    }

    private func firstOutputStreamTerminalType(_ deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreams,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return 0 }
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &dataSize) == noErr,
              dataSize >= UInt32(MemoryLayout<AudioStreamID>.size) else {
            return 0
        }
        let count = Int(dataSize) / MemoryLayout<AudioStreamID>.size
        var streamIDs = [AudioStreamID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &dataSize, &streamIDs) == noErr,
              let firstStream = streamIDs.first,
              firstStream != AudioObjectID(kAudioObjectUnknown) else {
            return 0
        }
        return uint32Property(firstStream, selector: kAudioStreamPropertyTerminalType, scope: kAudioObjectPropertyScopeGlobal) ?? 0
    }

    private func outputDataSourceKind(_ deviceID: AudioDeviceID) -> UInt32 {
        guard var sourceID = uint32Property(
            deviceID,
            selector: kAudioDevicePropertyDataSource,
            scope: kAudioDevicePropertyScopeOutput
        ) else {
            return 0
        }
        var kind: UInt32 = 0
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSourceKindForID,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return 0 }
        let ok = withUnsafeMutablePointer(to: &sourceID) { srcPtr in
            withUnsafeMutablePointer(to: &kind) { kindPtr in
                var translation = AudioValueTranslation(
                    mInputData: UnsafeMutableRawPointer(srcPtr),
                    mInputDataSize: UInt32(MemoryLayout<UInt32>.size),
                    mOutputData: UnsafeMutableRawPointer(kindPtr),
                    mOutputDataSize: UInt32(MemoryLayout<UInt32>.size)
                )
                var size = UInt32(MemoryLayout<AudioValueTranslation>.size)
                return AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &translation) == noErr
            }
        }
        return ok ? kind : 0
    }

    private func uint32Property(
        _ objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &address) else { return nil }
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &value)
        return status == noErr ? value : nil
    }

    private func stringProperty(_ objectID: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(objectID, &address) else { return nil }
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(objectID, &address, 0, nil, &size, &unmanaged)
        guard status == noErr, let cf = unmanaged?.takeRetainedValue() else { return nil }
        return cf as String
    }
}

public struct NoOpCoreAudioHALBackend: CoreAudioHALBackend {
    public init() {}
    public func defaultOutputDevice() -> AudioOutputDeviceInfo? { nil }
    public func scalarVolumeElements(for deviceID: AudioDeviceID) -> [AudioObjectPropertyElement] { [] }
    public func isVolumeSettable(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool { false }
    public func volumeScalar(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float32? { nil }
    public func setVolumeScalar(_ volume: Float32, deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool { false }
    public func isMuteSettable(deviceID: AudioDeviceID) -> Bool { false }
    public func isMuted(deviceID: AudioDeviceID) -> Bool? { nil }
    public func setMuted(_ muted: Bool, deviceID: AudioDeviceID) -> Bool { false }
    public func hasOtherProcessRunningAudioInput(excludingPID: pid_t) -> Bool { false }
}

public struct ResolvedMicrophoneRoute: Equatable, Sendable {
    public let uid: String?
    public let displayName: String
    public let avoidingBluetoothHFP: Bool

    public init(uid: String?, displayName: String, avoidingBluetoothHFP: Bool) {
        self.uid = uid
        self.displayName = displayName
        self.avoidingBluetoothHFP = avoidingBluetoothHFP
    }
}

public enum AudioRouteController {
    public static func resolvePreferredInput(
        preferredMicUID: String,
        preferBuiltInOverBluetooth: Bool,
        availableInputs: [AudioInputDevice],
        defaultOutput: AudioOutputDeviceInfo?
    ) -> ResolvedMicrophoneRoute {
        let validInputs = availableInputs.filter { !$0.uid.isEmpty }
        let builtIn = validInputs.first(where: { $0.isBuiltIn })
        let defaultInput = validInputs.first(where: { $0.isDefault })

        if !preferredMicUID.isEmpty {
            if validInputs.isEmpty {
                return ResolvedMicrophoneRoute(
                    uid: preferredMicUID,
                    displayName: "시스템 기본 마이크",
                    avoidingBluetoothHFP: false
                )
            }
            if let selected = validInputs.first(where: { $0.uid == preferredMicUID }) {
                if preferBuiltInOverBluetooth && selected.isBluetooth, let builtIn {
                    return ResolvedMicrophoneRoute(
                        uid: builtIn.uid,
                        displayName: "\(builtIn.name) (내장)",
                        avoidingBluetoothHFP: true
                    )
                }
                return ResolvedMicrophoneRoute(
                    uid: selected.uid,
                    displayName: selected.isBuiltIn ? "\(selected.name) (내장)" : selected.name,
                    avoidingBluetoothHFP: false
                )
            }
        }

        let bluetoothActive = (defaultOutput?.routeKind == .bluetooth) || (defaultInput?.isBluetooth == true)
        if preferBuiltInOverBluetooth && bluetoothActive, let builtIn {
            return ResolvedMicrophoneRoute(
                uid: builtIn.uid,
                displayName: "\(builtIn.name) (내장)",
                avoidingBluetoothHFP: true
            )
        }
        if let defaultInput {
            return ResolvedMicrophoneRoute(
                uid: nil,
                displayName: defaultInput.isBuiltIn ? "\(defaultInput.name) (내장)" : defaultInput.name,
                avoidingBluetoothHFP: false
            )
        }
        return ResolvedMicrophoneRoute(
            uid: nil,
            displayName: "시스템 기본 마이크",
            avoidingBluetoothHFP: false
        )
    }
}

public final class SystemAudioController: Sendable {
    public static let duckingFactor: Float32 = 0.25
    public static let manualChangeTolerance: Float32 = 0.02

    public enum DuckOutcome: Equatable, Sendable {
        case disabled
        case alreadyDucked
        case skippedNoOutputDevice
        case skippedActiveCall
        case skippedAlreadySilent
        case skippedUnsupportedDevice
        case duckedScalar(deviceUID: String, targetVolume: Float32)
    }

    public enum RestoreReason: String, Sendable {
        case recordingStopped
        case recordingCancelled
        case recordingStartFailed
        case disabledByUser
        case appTermination
    }

    public enum RestoreOutcome: Equatable, Sendable {
        case notDucked
        case restoredScalar(deviceUID: String)
        case skippedDeviceChanged
        case skippedManualChange
        case failedToWrite
    }

    private struct ScalarElementSnapshot: Sendable {
        let element: AudioObjectPropertyElement
        let originalVolume: Float32
        let duckedVolume: Float32
    }

    private struct DuckSnapshot: Sendable {
        let deviceID: AudioDeviceID
        let deviceUID: String
        let elements: [ScalarElementSnapshot]
    }

    private struct DuckState: Sendable {
        var snapshot: DuckSnapshot?
    }

    private let backend: any CoreAudioHALBackend
    private let currentPID: pid_t
    private let stateLock = OSAllocatedUnfairLock<DuckState>(initialState: DuckState())

    public init(
        backend: any CoreAudioHALBackend = LiveCoreAudioHALBackend(),
        currentPID: pid_t = ProcessInfo.processInfo.processIdentifier
    ) {
        self.backend = backend
        self.currentPID = currentPID
    }

    public var isDucked: Bool {
        stateLock.withLock { $0.snapshot != nil }
    }

    public func currentDefaultOutputDevice() -> AudioOutputDeviceInfo? {
        backend.defaultOutputDevice()
    }

    @discardableResult
    public func duckIfNeeded(enabled: Bool) -> DuckOutcome {
        guard enabled else { return .disabled }
        if stateLock.withLock({ $0.snapshot != nil }) {
            return .alreadyDucked
        }
        if backend.hasOtherProcessRunningAudioInput(excludingPID: currentPID) {
            return .skippedActiveCall
        }
        guard let device = backend.defaultOutputDevice() else {
            return .skippedNoOutputDevice
        }
        if backend.isMuted(deviceID: device.deviceID) == true {
            return .skippedAlreadySilent
        }

        let settableElements = backend.scalarVolumeElements(for: device.deviceID)
            .filter { backend.isVolumeSettable(deviceID: device.deviceID, element: $0) }
        guard !settableElements.isEmpty else {
            return .skippedUnsupportedDevice
        }

        let readings: [(element: AudioObjectPropertyElement, original: Float32)] = settableElements.compactMap { elem in
            guard let current = backend.volumeScalar(deviceID: device.deviceID, element: elem) else {
                return nil
            }
            return (elem, max(Float32(0), min(Float32(1), current)))
        }
        guard !readings.isEmpty else {
            return .skippedUnsupportedDevice
        }

        // Duck only non-zero channels by exact 0.25x; never write to or raise zero/silent channels.
        let positiveReadings = readings.filter { $0.original > 0 }
        guard !positiveReadings.isEmpty else {
            return .skippedAlreadySilent
        }

        var written: [ScalarElementSnapshot] = []
        var partialWriteFailed = false
        for item in positiveReadings {
            let target = item.original * Self.duckingFactor
            if backend.setVolumeScalar(target, deviceID: device.deviceID, element: item.element) {
                written.append(
                    ScalarElementSnapshot(
                        element: item.element,
                        originalVolume: item.original,
                        duckedVolume: target
                    )
                )
            } else {
                partialWriteFailed = true
                for rollback in written {
                    _ = backend.setVolumeScalar(rollback.originalVolume, deviceID: device.deviceID, element: rollback.element)
                }
                written.removeAll()
                break
            }
        }

        guard !partialWriteFailed, let first = written.first else {
            return .skippedUnsupportedDevice
        }

        let snapshot = DuckSnapshot(
            deviceID: device.deviceID,
            deviceUID: device.uid,
            elements: written
        )
        let committed = stateLock.withLock { state -> Bool in
            guard state.snapshot == nil else { return false }
            state.snapshot = snapshot
            return true
        }
        if committed {
            return .duckedScalar(deviceUID: device.uid, targetVolume: first.duckedVolume)
        } else {
            for entry in written {
                _ = backend.setVolumeScalar(entry.originalVolume, deviceID: device.deviceID, element: entry.element)
            }
            return .alreadyDucked
        }
    }

    @discardableResult
    public func restore(reason: RestoreReason) -> RestoreOutcome {
        _ = reason
        guard let snapshot = stateLock.withLock({ state -> DuckSnapshot? in
            let current = state.snapshot
            state.snapshot = nil
            return current
        }) else {
            return .notDucked
        }

        guard let currentOutput = backend.defaultOutputDevice(),
              currentOutput.uid == snapshot.deviceUID else {
            return .skippedDeviceChanged
        }

        if backend.isMuted(deviceID: snapshot.deviceID) == true {
            return .skippedManualChange
        }
        for entry in snapshot.elements {
            let tolerance = min(
                Self.manualChangeTolerance,
                max(Float32(0.0001), (entry.originalVolume - entry.duckedVolume) * 0.5)
            )
            if let liveVolume = backend.volumeScalar(deviceID: snapshot.deviceID, element: entry.element),
               abs(liveVolume - entry.duckedVolume) > tolerance {
                return .skippedManualChange
            }
        }
        var restoredAny = false
        for entry in snapshot.elements {
            if backend.setVolumeScalar(entry.originalVolume, deviceID: snapshot.deviceID, element: entry.element) {
                restoredAny = true
            }
        }
        return restoredAny ? .restoredScalar(deviceUID: snapshot.deviceUID) : .failedToWrite
    }

    @discardableResult
    public func restoreImmediatelyForTermination() -> RestoreOutcome {
        restore(reason: .appTermination)
    }
}
