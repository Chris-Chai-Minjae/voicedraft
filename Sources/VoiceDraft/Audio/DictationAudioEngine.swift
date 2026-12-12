// Portions adapted from Muesli-HQ/muesli (AudioGraphExceptionBridge @ 51bf2884d7af522eb5e5906a6e92127153ea5c5c, MIT)
// Portions adapted from humanitas-labs/parrot (InputDevice.swift, HALInput.swift, HostClock.swift, CaptureBuffer.swift Stats @ 473bdee11c017cac084af24d63381207d7a3437b, MIT)
// Portions adapted from opennookorg/betterwispr (Sources/BetterWisprCore/Audio/AudioInputs.swift @ 1fe15a50a296dee2cc6d35a8c1dc070680859723, Apache-2.0)
// Copyright (c) 2026 Pranav Hari; Copyright (c) 2026 Humanitas Labs; Copyright 2026 Kartik Labhshetwar
// Licensed under MIT / Apache-2.0 — see THIRD_PARTY_NOTICES.md
// Apache-2.0 Section 4(b) modification summary for BetterWispr AudioInputs:
//   Extracted isPrivateAggregate filter and 300ms debounced AudioDeviceWatcher into Swift 6 Sendable CoreAudio discovery,
//   paired with C11 <stdatomic.h> lock-free SPSC ring and ObjC AudioGraphExceptionBridge without mutex locks on the render thread.

@preconcurrency import AVFoundation
import CoreAudio
import Darwin
import Foundation
import VoiceDraftAudioBridge
import VoiceDraftAudioRing
import VoiceDraftCore
import os

public struct AudioInputDevice: Equatable, Identifiable, Sendable {
    public var id: String { uid }
    public let deviceID: AudioDeviceID
    public let uid: String
    public let name: String
    public let sampleRate: Double
    public let channelCount: Int
    public let isBuiltIn: Bool
    public let isDefault: Bool
    public let transportType: UInt32

    public var isBluetooth: Bool {
        transportType == kAudioDeviceTransportTypeBluetooth
            || transportType == kAudioDeviceTransportTypeBluetoothLE
    }

    public init(
        deviceID: AudioDeviceID,
        uid: String,
        name: String,
        sampleRate: Double,
        channelCount: Int,
        isBuiltIn: Bool,
        isDefault: Bool,
        transportType: UInt32 = 0
    ) {
        self.deviceID = deviceID
        self.uid = uid
        self.name = name
        self.sampleRate = sampleRate
        self.channelCount = channelCount
        self.isBuiltIn = isBuiltIn
        self.isDefault = isDefault
        self.transportType = transportType
    }

    public static func isValidFormat(sampleRate: Double, channelCount: Int) -> Bool {
        sampleRate.isFinite && sampleRate > 0 && channelCount > 0
    }
}

public enum HALRouteChange: Equatable, Sendable {
    case none
    case format(sampleRate: Double, channels: Int)
    case route(previousUID: String?, currentUID: String?)

    public static func classify(previous: AudioInputDevice?, current: AudioInputDevice?) -> HALRouteChange {
        guard let previous, let current else {
            return (previous == nil && current == nil) ? .none : .route(previousUID: previous?.uid, currentUID: current?.uid)
        }
        if previous.uid != current.uid || previous.deviceID != current.deviceID {
            return .route(previousUID: previous.uid, currentUID: current.uid)
        }
        if abs(previous.sampleRate - current.sampleRate) > 0.5 || previous.channelCount != current.channelCount {
            return .format(sampleRate: current.sampleRate, channels: current.channelCount)
        }
        return .none
    }
}

public enum HostClock {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    public static func nowNanoseconds() -> UInt64 {
        nanoseconds(fromHostTime: mach_absolute_time())
    }

    public static func nanoseconds(fromHostTime hostTime: UInt64) -> UInt64 {
        let numer = UInt64(timebase.numer)
        let denom = UInt64(max(1, timebase.denom))
        return hostTime.multipliedReportingOverflow(by: numer).partialValue / denom
    }

    public static func millisecondsBetween(startNs: UInt64, endNs: UInt64) -> Double {
        guard endNs >= startNs else { return 0 }
        return Double(endNs - startNs) / 1_000_000.0
    }
}

public struct AudioCaptureStats: Equatable, Sendable {
    public var firstBufferDelayMs: Double?
    public var firstSampleDelayMs: Double?
    public var firstSoundDelayMs: Double?
    public var droppedFrames: UInt64 = 0
    public var totalWrittenFrames: UInt64 = 0
    public var inputFailures: Int = 0
    public var conversionFailures: Int = 0
    public var speechDetected: Bool = false
}

public enum AudioInputDiscovery {
    public static func defaultInputDeviceID() -> AudioDeviceID? {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID = AudioDeviceID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &deviceID)
        guard status == noErr, deviceID != AudioDeviceID(kAudioObjectUnknown) else { return nil }
        return deviceID
    }

    public static func isPrivateAggregate(_ deviceID: AudioDeviceID) -> Bool {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioAggregateDevicePropertyComposition,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        guard AudioObjectHasProperty(deviceID, &address) else { return false }
        var unmanaged: Unmanaged<CFDictionary>?
        var size = UInt32(MemoryLayout<Unmanaged<CFDictionary>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &unmanaged)
        guard status == noErr, let composition = unmanaged?.takeRetainedValue() as? [String: Any] else {
            return false
        }
        return isPrivateAggregate(composition: composition)
    }

    public static func isPrivateAggregate(composition: [String: Any]?) -> Bool {
        guard let value = composition?[kAudioAggregateDeviceIsPrivateKey] else { return false }
        if let boolVal = value as? Bool { return boolVal }
        if let numVal = value as? NSNumber { return numVal.boolValue }
        return false
    }

    public static func listInputDevices() -> [AudioInputDevice] {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize) == noErr,
              dataSize > 0 else {
            return []
        }
        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        let defaultID = defaultInputDeviceID()
        return deviceIDs.compactMap { deviceID in
            guard !isPrivateAggregate(deviceID) else { return nil }
            let channels = inputChannelCount(deviceID)
            guard channels > 0 else { return nil }
            let sampleRate = nominalSampleRate(deviceID)
            guard AudioInputDevice.isValidFormat(sampleRate: sampleRate, channelCount: channels) else { return nil }
            let uid = stringProperty(deviceID, selector: kAudioDevicePropertyDeviceUID) ?? "device-\(deviceID)"
            let name = stringProperty(deviceID, selector: kAudioObjectPropertyName) ?? "마이크"
            let transport = transportType(deviceID)
            let isBuiltIn = transport == kAudioDeviceTransportTypeBuiltIn
            return AudioInputDevice(
                deviceID: deviceID,
                uid: uid,
                name: name,
                sampleRate: sampleRate,
                channelCount: channels,
                isBuiltIn: isBuiltIn,
                isDefault: deviceID == defaultID,
                transportType: transport
            )
        }
    }

    public static func resolveDevice(uid: String?) -> AudioInputDevice? {
        resolveDevice(uid: uid, from: listInputDevices())
    }

    public static func resolveDevice(uid: String?, from devices: [AudioInputDevice]) -> AudioInputDevice? {
        if let uid, !uid.isEmpty, let match = devices.first(where: { $0.uid == uid }) {
            return match
        }
        return devices.first(where: { $0.isDefault }) ?? devices.first
    }

    private static func inputChannelCount(_ deviceID: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioObjectPropertyScopeInput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &address, 0, nil, &size) == noErr, size > 0 else {
            return 0
        }
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { buffer.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, buffer) == noErr else {
            return 0
        }
        let listPointer = UnsafeMutableAudioBufferListPointer(buffer.assumingMemoryBound(to: AudioBufferList.self))
        var channels = 0
        for audioBuffer in listPointer {
            channels += Int(audioBuffer.mNumberChannels)
        }
        return channels
    }

    private static func nominalSampleRate(_ deviceID: AudioDeviceID) -> Double {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var rate: Float64 = 0
        var size = UInt32(MemoryLayout<Float64>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &rate) == noErr else {
            return 0
        }
        return rate
    }

    private static func transportType(_ deviceID: AudioDeviceID) -> UInt32 {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        guard AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &value) == noErr else {
            return 0
        }
        return value
    }

    private static func stringProperty(_ deviceID: AudioDeviceID, selector: AudioObjectPropertySelector) -> String? {
        var address = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var unmanaged: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &unmanaged)
        guard status == noErr, let cf = unmanaged?.takeRetainedValue() else { return nil }
        return cf as String
    }
}

public final class AudioDeviceWatcher: @unchecked Sendable {
    private let queue = DispatchQueue(label: "local.voicedraft.hal-watcher")
    private let lock = OSAllocatedUnfairLock<State>(initialState: State())

    private struct ListenerRegistration: @unchecked Sendable {
        let selector: AudioObjectPropertySelector
        let block: AudioObjectPropertyListenerBlock
    }

    private struct State: @unchecked Sendable {
        var active = false
        var debounceWorkItem: DispatchWorkItem?
        var listenerBlocks: [ListenerRegistration] = []
        var handler: (@Sendable () -> Void)?
    }

    public init() {}

    deinit {
        stop()
    }

    public func start(onChange: @escaping @Sendable () -> Void) {
        stop()
        let selectors: [AudioObjectPropertySelector] = [
            kAudioHardwarePropertyDevices,
            kAudioHardwarePropertyDefaultInputDevice
        ]
        var registered: [ListenerRegistration] = []
        for selector in selectors {
            var address = AudioObjectPropertyAddress(
                mSelector: selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                self?.scheduleDebouncedNotify()
            }
            if AudioObjectAddPropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, block) == noErr {
                registered.append(ListenerRegistration(selector: selector, block: block))
            }
        }
        let captured = registered
        lock.withLock { state in
            state.active = true
            state.handler = onChange
            state.listenerBlocks = captured
        }
    }

    public func stop() {
        let removed = lock.withLock { state -> ([ListenerRegistration], DispatchWorkItem?) in
            state.active = false
            state.handler = nil
            let blocks = state.listenerBlocks
            state.listenerBlocks.removeAll()
            let item = state.debounceWorkItem
            state.debounceWorkItem = nil
            return (blocks, item)
        }
        removed.1?.cancel()
        for entry in removed.0 {
            var address = AudioObjectPropertyAddress(
                mSelector: entry.selector,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            AudioObjectRemovePropertyListenerBlock(AudioObjectID(kAudioObjectSystemObject), &address, queue, entry.block)
        }
    }

    private func scheduleDebouncedNotify() {
        queue.async { [weak self] in
            guard let self else { return }
            let item = DispatchWorkItem { [weak self] in
                guard let self else { return }
                let callback = self.lock.withLock { state -> (@Sendable () -> Void)? in
                    guard state.active else { return nil }
                    return state.handler
                }
                callback?()
            }
            let previous = self.lock.withLock { state -> DispatchWorkItem? in
                let old = state.debounceWorkItem
                if state.active {
                    state.debounceWorkItem = item
                }
                return old
            }
            previous?.cancel()
            self.queue.asyncAfter(deadline: .now() + .milliseconds(300), execute: item)
        }
    }
}

public enum DictationAudioEngineError: Error, Sendable {
    case alreadyRunning
    case notRunning
    case invalidInputFormat
    case ringAllocationFailed
    case engineSetupFailed
}

/// Lock-free C11 SPSC audio engine with dedicated serial 16 kHz PCM16LE + 44B WAV + SHA-256 pipeline.
/// Real-time audio tap uses zero locks, zero heap allocations, zero disk I/O, and zero concurrency tasks.
public final class DictationAudioEngine: @unchecked Sendable {
    public static let targetSampleRate: Double = 16_000
    public static let chunkSampleCount = 800 // 50 ms at 16 kHz (1,600 bytes PCM16LE)
    public static let ringCapacitySamples: UInt32 = 131_072
    public static let minimumMeterIntervalSeconds: TimeInterval = 0.04 // 25 Hz (strictly <= 30 Hz cap)

    private let recoveryStore: RecoveryAudioStore
    private let ioQueue = DispatchQueue(label: "local.voicedraft.audio-io", qos: .userInitiated)
    private let controlQueue = DispatchQueue(label: "local.voicedraft.audio-control")
    private let deviceWatcher = AudioDeviceWatcher()
    private let stateLock = OSAllocatedUnfairLock<EngineState>(initialState: EngineState())

    private struct RingBox: @unchecked Sendable {
        let pointer: UnsafeMutablePointer<VDSPSCAudioRing>
    }

    private struct WriterBox: @unchecked Sendable {
        let writer: StreamingWAVWriter
    }

    private struct ObserverTokenBox: @unchecked Sendable {
        let token: NSObjectProtocol
    }

    private struct EngineState: @unchecked Sendable {
        var running = false
        var syntheticOnly = false
        var operationID: UUID?
        var ring: RingBox?
        var drainSource: DispatchSourceUserDataAdd?
        var engine: AVAudioEngine?
        var configObserver: ObserverTokenBox?
        var writer: WriterBox?
        var inputSampleRate: Double = 16_000
        var preferredDeviceUID: String?
        var activeDevice: AudioInputDevice?
        var pending16kPCM = Data()
        var scratchReadBuffer = [Float](repeating: 0, count: 4096)
        var startHostNs: UInt64 = 0
        var firstBufferRecorded = false
        var firstSoundRecorded = false
        var lastMeterHostNs: UInt64 = 0
        var stats = AudioCaptureStats()
        var onChunk: (@Sendable (Data) -> Void)?
        var onMeter: (@Sendable (Float, Bool) -> Void)?
        var onRouteRecovered: (@Sendable (HALRouteChange) -> Void)?
    }

    public init(recoveryStore: RecoveryAudioStore) {
        self.recoveryStore = recoveryStore
    }

    deinit {
        abortSession()
    }

    public var currentStats: AudioCaptureStats {
        stateLock.withLock { $0.stats }
    }

    public var activePreferredDeviceUID: String? {
        stateLock.withLock { $0.preferredDeviceUID }
    }

    public func authorize() async -> Bool {
        switch AVCaptureDevice.authorizationStatus(for: .audio) {
        case .authorized:
            return true
        case .notDetermined:
            return await AVCaptureDevice.requestAccess(for: .audio)
        default:
            return false
        }
    }

    public func start(
        operationID: UUID,
        preferredDeviceUID: String? = nil,
        onChunk: @escaping @Sendable (Data) -> Void,
        onMeter: (@Sendable (Float, Bool) -> Void)? = nil,
        onRouteRecovered: (@Sendable (HALRouteChange) -> Void)? = nil
    ) throws {
        let already = stateLock.withLock { $0.running }
        guard !already else { throw DictationAudioEngineError.alreadyRunning }

        guard let ring = vd_spsc_ring_create(Self.ringCapacitySamples) else {
            throw DictationAudioEngineError.ringAllocationFailed
        }
        let writer = try recoveryStore.beginWriter(operationID: operationID)

        let engine = AVAudioEngine()
        let resolved = AudioInputDiscovery.resolveDevice(uid: preferredDeviceUID)
        if let resolved {
            var deviceError: NSError?
            _ = VDAudioGraphSetInputDevice(engine, resolved.deviceID, &deviceError)
        }

        var inputFormat: AVAudioFormat?
        var formatError: NSError?
        guard VDAudioGraphReadInputFormat(engine, &inputFormat, &formatError),
              let inputFormat,
              AudioInputDevice.isValidFormat(sampleRate: inputFormat.sampleRate, channelCount: Int(inputFormat.channelCount)) else {
            writer.abortAndDelete()
            vd_spsc_ring_destroy(ring)
            throw DictationAudioEngineError.invalidInputFormat
        }

        let source = DispatchSource.makeUserDataAddSource(queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainRingOnIOQueue()
        }

        let ringBox = RingBox(pointer: ring)
        let writerBox = WriterBox(writer: writer)

        stateLock.withLock { state in
            state.running = true
            state.syntheticOnly = false
            state.operationID = operationID
            state.ring = ringBox
            state.drainSource = source
            state.engine = engine
            state.writer = writerBox
            state.inputSampleRate = inputFormat.sampleRate
            state.preferredDeviceUID = preferredDeviceUID
            state.activeDevice = resolved
            state.pending16kPCM.removeAll(keepingCapacity: true)
            state.startHostNs = HostClock.nowNanoseconds()
            state.firstBufferRecorded = false
            state.firstSoundRecorded = false
            state.lastMeterHostNs = 0
            state.stats = AudioCaptureStats()
            state.onChunk = onChunk
            state.onMeter = onMeter
            state.onRouteRecovered = onRouteRecovered
        }

        let observerBox = ObserverTokenBox(token: NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: engine,
            queue: nil
        ) { [weak self] _ in
            self?.scheduleRouteReconfiguration()
        })
        stateLock.withLock { $0.configObserver = observerBox }

        source.resume()

        // Install real-time tap with zero locks, zero heap allocations, and zero disk I/O.
        var tapError: NSError?
        let tapBlock: AVAudioNodeTapBlock = { buffer, _ in
            guard let channelData = buffer.floatChannelData else { return }
            let frameCount = UInt32(buffer.frameLength)
            guard frameCount > 0 else { return }
            _ = vd_spsc_ring_write(ring, channelData[0], frameCount)
            source.add(data: 1)
        }
        guard VDAudioGraphInstallInputTap(engine, 4096, nil, tapBlock, &tapError) else {
            abortSession()
            throw tapError ?? DictationAudioEngineError.engineSetupFailed
        }

        var prepError: NSError?
        guard VDAudioGraphPrepareEngine(engine, &prepError) else {
            abortSession()
            throw prepError ?? DictationAudioEngineError.engineSetupFailed
        }

        var startError: NSError?
        guard VDAudioGraphStartEngine(engine, &startError) else {
            abortSession()
            throw startError ?? DictationAudioEngineError.engineSetupFailed
        }

        deviceWatcher.start { [weak self] in
            self?.scheduleRouteReconfiguration()
        }
    }

    /// Starts a hardware-free capture session backed by the exact same C11 SPSC ring and serial I/O pipeline.
    public func startSyntheticSession(
        operationID: UUID,
        sampleRate: Double = 16_000,
        preferredDeviceUID: String? = nil,
        onChunk: @escaping @Sendable (Data) -> Void,
        onMeter: (@Sendable (Float, Bool) -> Void)? = nil,
        onRouteRecovered: (@Sendable (HALRouteChange) -> Void)? = nil
    ) throws {
        let already = stateLock.withLock { $0.running }
        guard !already else { throw DictationAudioEngineError.alreadyRunning }
        guard sampleRate.isFinite && sampleRate > 0 else { throw DictationAudioEngineError.invalidInputFormat }
        guard let ring = vd_spsc_ring_create(Self.ringCapacitySamples) else {
            throw DictationAudioEngineError.ringAllocationFailed
        }
        let writer = try recoveryStore.beginWriter(operationID: operationID)
        let source = DispatchSource.makeUserDataAddSource(queue: ioQueue)
        source.setEventHandler { [weak self] in
            self?.drainRingOnIOQueue()
        }
        let ringBox = RingBox(pointer: ring)
        let writerBox = WriterBox(writer: writer)
        stateLock.withLock { state in
            state.running = true
            state.syntheticOnly = true
            state.operationID = operationID
            state.ring = ringBox
            state.drainSource = source
            state.engine = nil
            state.writer = writerBox
            state.inputSampleRate = sampleRate
            state.preferredDeviceUID = preferredDeviceUID
            state.activeDevice = AudioInputDevice(
                deviceID: 1,
                uid: "synthetic-mic",
                name: "Synthetic Mic",
                sampleRate: sampleRate,
                channelCount: 1,
                isBuiltIn: true,
                isDefault: true
            )
            state.pending16kPCM.removeAll(keepingCapacity: true)
            state.startHostNs = HostClock.nowNanoseconds()
            state.firstBufferRecorded = false
            state.firstSoundRecorded = false
            state.lastMeterHostNs = 0
            state.stats = AudioCaptureStats()
            state.onChunk = onChunk
            state.onMeter = onMeter
            state.onRouteRecovered = onRouteRecovered
        }
        source.resume()
    }

    public func enqueueSyntheticSamples(_ samples: [Float]) {
        let target = stateLock.withLock { state -> (RingBox?, DispatchSourceUserDataAdd?, Bool) in
            (state.ring, state.drainSource, state.running)
        }
        guard target.2, let ring = target.0?.pointer, let source = target.1 else { return }
        samples.withUnsafeBufferPointer { ptr in
            guard let base = ptr.baseAddress else { return }
            let count = UInt32(ptr.count)
            _ = vd_spsc_ring_write(ring, base, count)
            source.add(data: 1)
        }
    }

    public func simulateConfigurationChange(newSampleRate: Double? = nil) {
        let change = stateLock.withLock { state -> HALRouteChange in
            guard state.running else { return .none }
            if let newSampleRate, abs(newSampleRate - state.inputSampleRate) > 0.5 {
                state.inputSampleRate = newSampleRate
                return .format(sampleRate: newSampleRate, channels: 1)
            }
            return .route(previousUID: state.activeDevice?.uid, currentUID: state.activeDevice?.uid)
        }
        let callback = stateLock.withLock { $0.onRouteRecovered }
        if change != .none {
            callback?(change)
        }
    }

    public func finish() throws -> RecoveryWAVReceipt {
        let isRunning = stateLock.withLock { $0.running }
        guard isRunning else { throw DictationAudioEngineError.notRunning }

        deviceWatcher.stop()

        let engineSnapshot = stateLock.withLock { state -> (AVAudioEngine?, ObserverTokenBox?) in
            let engine = state.engine
            let observer = state.configObserver
            state.engine = nil
            state.configObserver = nil
            return (engine, observer)
        }

        if let observer = engineSnapshot.1?.token {
            NotificationCenter.default.removeObserver(observer)
        }
        if let engine = engineSnapshot.0 {
            var err: NSError?
            _ = VDAudioGraphRemoveInputTap(engine, &err)
            _ = VDAudioGraphStopEngine(engine, &err)
        }

        // Flush remaining ring data synchronously on the serial I/O queue while preserving the WAV stream.
        var receiptResult: Result<RecoveryWAVReceipt, Error> = .failure(DictationAudioEngineError.notRunning)
        ioQueue.sync {
            drainRingOnIOQueueLocked()
            let (finalChunk, chunkCallback, writerBox, ringBox, source) = stateLock.withLock { state -> (
                Data,
                (@Sendable (Data) -> Void)?,
                WriterBox?,
                RingBox?,
                DispatchSourceUserDataAdd?
            ) in
                let remainder = Data(state.pending16kPCM)
                state.pending16kPCM.removeAll(keepingCapacity: false)
                let callback = state.onChunk
                let activeWriter = state.writer
                let activeRing = state.ring
                let activeSource = state.drainSource
                let total = activeRing.map { vd_spsc_ring_total_written_frames($0.pointer) } ?? 0
                let drop = activeRing.map { vd_spsc_ring_dropped_frames($0.pointer) } ?? 0
                state.stats.totalWrittenFrames = total
                state.stats.droppedFrames = drop
                state.running = false
                state.preferredDeviceUID = nil
                state.writer = nil
                state.ring = nil
                state.drainSource = nil
                state.onChunk = nil
                state.onMeter = nil
                state.onRouteRecovered = nil
                return (remainder, callback, activeWriter, activeRing, activeSource)
            }
            if !finalChunk.isEmpty {
                chunkCallback?(finalChunk)
            }
            source?.cancel()
            if let ring = ringBox?.pointer {
                vd_spsc_ring_destroy(ring)
            }
            if let writer = writerBox?.writer {
                receiptResult = Result { try writer.finish() }
            }
        }
        return try receiptResult.get()
    }

    public func abortSession() {
        deviceWatcher.stop()
        let snapshot = stateLock.withLock { state -> (
            AVAudioEngine?,
            ObserverTokenBox?,
            DispatchSourceUserDataAdd?,
            RingBox?,
            WriterBox?
        ) in
            let tuple = (state.engine, state.configObserver, state.drainSource, state.ring, state.writer)
            state.running = false
            state.preferredDeviceUID = nil
            state.engine = nil
            state.configObserver = nil
            state.drainSource = nil
            state.ring = nil
            state.writer = nil
            state.onChunk = nil
            state.onMeter = nil
            state.onRouteRecovered = nil
            state.pending16kPCM.removeAll(keepingCapacity: false)
            return tuple
        }
        if let observer = snapshot.1?.token {
            NotificationCenter.default.removeObserver(observer)
        }
        if let engine = snapshot.0 {
            var err: NSError?
            _ = VDAudioGraphRemoveInputTap(engine, &err)
            _ = VDAudioGraphStopEngine(engine, &err)
        }
        snapshot.2?.cancel()
        ioQueue.sync {
            if let ring = snapshot.3?.pointer {
                vd_spsc_ring_destroy(ring)
            }
            snapshot.4?.writer.abortAndDelete()
        }
    }

    private func scheduleRouteReconfiguration() {
        controlQueue.async { [weak self] in
            self?.reconfigureCaptureRoute()
        }
    }

    private func reconfigureCaptureRoute() {
        let context = stateLock.withLock { state -> (Bool, Bool, String?, AudioInputDevice?, AVAudioEngine?, RingBox?, DispatchSourceUserDataAdd?, (@Sendable (HALRouteChange) -> Void)?) in
            (state.running, state.syntheticOnly, state.preferredDeviceUID, state.activeDevice, state.engine, state.ring, state.drainSource, state.onRouteRecovered)
        }
        guard context.0, !context.1, let engine = context.4, let ring = context.5?.pointer, let source = context.6 else {
            return
        }

        let currentTarget = AudioInputDiscovery.resolveDevice(uid: context.2)
        let routeChange = HALRouteChange.classify(previous: context.3, current: currentTarget)

        var err: NSError?
        _ = VDAudioGraphRemoveInputTap(engine, &err)
        _ = VDAudioGraphStopEngine(engine, &err)

        if let currentTarget {
            _ = VDAudioGraphSetInputDevice(engine, currentTarget.deviceID, &err)
        }

        var newFormat: AVAudioFormat?
        guard VDAudioGraphReadInputFormat(engine, &newFormat, &err),
              let newFormat,
              AudioInputDevice.isValidFormat(sampleRate: newFormat.sampleRate, channelCount: Int(newFormat.channelCount)) else {
            stateLock.withLock { $0.stats.inputFailures += 1 }
            return
        }

        stateLock.withLock { state in
            state.inputSampleRate = newFormat.sampleRate
            state.activeDevice = currentTarget
        }

        let tapBlock: AVAudioNodeTapBlock = { buffer, _ in
            guard let channelData = buffer.floatChannelData else { return }
            let frameCount = UInt32(buffer.frameLength)
            guard frameCount > 0 else { return }
            _ = vd_spsc_ring_write(ring, channelData[0], frameCount)
            source.add(data: 1)
        }

        if VDAudioGraphInstallInputTap(engine, 4096, nil, tapBlock, &err),
           VDAudioGraphPrepareEngine(engine, &err),
           VDAudioGraphStartEngine(engine, &err) {
            context.7?(routeChange)
        } else {
            stateLock.withLock { $0.stats.inputFailures += 1 }
        }
    }

    private func drainRingOnIOQueue() {
        drainRingOnIOQueueLocked()
    }

    private func drainRingOnIOQueueLocked() {
        let context = stateLock.withLock { state -> (RingBox?, WriterBox?, Double, Bool) in
            (state.ring, state.writer, state.inputSampleRate, state.running)
        }
        guard context.3, let ringBox = context.0, let writer = context.1?.writer else { return }
        let ring = ringBox.pointer

        var rawSamples = [Float](repeating: 0, count: 4096)
        while true {
            let readCount = rawSamples.withUnsafeMutableBufferPointer { buf -> UInt32 in
                guard let base = buf.baseAddress else { return 0 }
                return vd_spsc_ring_read(ring, base, UInt32(buf.count))
            }
            guard readCount > 0 else { break }

            let inputSlice = Array(rawSamples.prefix(Int(readCount)))
            let mono16k = Self.resampleLinearIfNeeded(inputSlice, fromSampleRate: context.2, toSampleRate: Self.targetSampleRate)
            guard !mono16k.isEmpty else { continue }

            let nowNs = HostClock.nowNanoseconds()
            let rms = AudioRMSMetrics.rms(of: mono16k)
            let isSpeech = rms >= AudioRMSMetrics.minimumSpeechRMS

            let meterPayload = stateLock.withLock { state -> ((@Sendable (Float, Bool) -> Void)?, Float, Bool)? in
                if !state.firstBufferRecorded {
                    state.firstBufferRecorded = true
                    state.stats.firstBufferDelayMs = HostClock.millisecondsBetween(startNs: state.startHostNs, endNs: nowNs)
                    state.stats.firstSampleDelayMs = state.stats.firstBufferDelayMs
                }
                if isSpeech {
                    state.stats.speechDetected = true
                    if !state.firstSoundRecorded {
                        state.firstSoundRecorded = true
                        state.stats.firstSoundDelayMs = HostClock.millisecondsBetween(startNs: state.startHostNs, endNs: nowNs)
                    }
                }
                state.stats.totalWrittenFrames = vd_spsc_ring_total_written_frames(ringBox.pointer)
                state.stats.droppedFrames = vd_spsc_ring_dropped_frames(ringBox.pointer)

                let minIntervalNs = UInt64(Self.minimumMeterIntervalSeconds * 1_000_000_000)
                if state.lastMeterHostNs == 0 || nowNs - state.lastMeterHostNs >= minIntervalNs {
                    state.lastMeterHostNs = nowNs
                    return (state.onMeter, AudioRMSMetrics.normalizedLevel(rms: rms), state.stats.speechDetected)
                }
                return nil
            }
            if let meterPayload {
                meterPayload.0?(meterPayload.1, meterPayload.2)
            }

            do {
                let pcmBytes = try mono16k.withUnsafeBufferPointer { ptr in
                    try writer.appendFloat32Samples(ptr)
                }
                let chunksToEmit = stateLock.withLock { state -> ([Data], (@Sendable (Data) -> Void)?) in
                    state.pending16kPCM.append(pcmBytes)
                    let chunkByteSize = Self.chunkSampleCount * 2 // 1,600 bytes = 50 ms
                    var ready: [Data] = []
                    while state.pending16kPCM.count >= chunkByteSize {
                        ready.append(Data(state.pending16kPCM.prefix(chunkByteSize)))
                        state.pending16kPCM.removeFirst(chunkByteSize)
                    }
                    return (ready, state.onChunk)
                }
                for chunk in chunksToEmit.0 {
                    chunksToEmit.1?(chunk)
                }
            } catch {
                stateLock.withLock { $0.stats.conversionFailures += 1 }
            }
        }
    }

    static func resampleLinearIfNeeded(_ samples: [Float], fromSampleRate: Double, toSampleRate: Double) -> [Float] {
        guard !samples.isEmpty else { return [] }
        if abs(fromSampleRate - toSampleRate) < 1.0 {
            return samples
        }
        let ratio = fromSampleRate / toSampleRate
        let outputCount = max(1, Int((Double(samples.count) / ratio).rounded(.down)))
        var output = [Float]()
        output.reserveCapacity(outputCount)
        for i in 0..<outputCount {
            let srcPos = Double(i) * ratio
            let idx = Int(srcPos)
            let frac = Float(srcPos - Double(idx))
            let s0 = samples[min(idx, samples.count - 1)]
            let s1 = samples[min(idx + 1, samples.count - 1)]
            output.append(s0 + (s1 - s0) * frac)
        }
        return output
    }
}
