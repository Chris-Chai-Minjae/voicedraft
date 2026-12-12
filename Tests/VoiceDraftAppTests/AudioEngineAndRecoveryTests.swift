import CoreAudio
import CryptoKit
import Foundation
import VoiceDraftAudioBridge
import VoiceDraftAudioRing
import VoiceDraftCore
import XCTest
import os
@testable import VoiceDraft

private struct SendableRingBox: @unchecked Sendable {
    let pointer: UnsafeMutablePointer<VDSPSCAudioRing>
}

private final class LockedList<T: Sendable>: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<[T]>(initialState: [])
    func append(_ value: T) { lock.withLock { $0.append(value) } }
    func append(contentsOf values: [T]) { lock.withLock { $0.append(contentsOf: values) } }
    func snapshot() -> [T] { lock.withLock { $0 } }
    var count: Int { lock.withLock { $0.count } }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = OSAllocatedUnfairLock<Int>(initialState: 0)
    func increment() { lock.withLock { $0 += 1 } }
    var value: Int { lock.withLock { $0 } }
}

final class AudioEngineAndRecoveryTests: XCTestCase {
    func testC11SPSCRingConcurrentProducerConsumerAndOverflowTracking() {
        let ring = vd_spsc_ring_create(1024)!
        defer { vd_spsc_ring_destroy(ring) }
        let ringBox = SendableRingBox(pointer: ring)

        let totalSamples = 20_000
        let producerDone = expectation(description: "producer")
        let consumerDone = expectation(description: "consumer")
        let consumed = LockedList<Float>()

        DispatchQueue.global(qos: .userInitiated).async {
            var remaining = totalSamples
            var index = 0
            while remaining > 0 {
                let batchSize = min(250, remaining)
                let batch = (0..<batchSize).map { Float(index + $0) }
                let written = batch.withUnsafeBufferPointer { ptr in
                    vd_spsc_ring_write(ringBox.pointer, ptr.baseAddress!, UInt32(batchSize))
                }
                index += Int(written)
                remaining -= Int(written)
                if written == 0 {
                    usleep(50)
                }
            }
            producerDone.fulfill()
        }

        DispatchQueue.global(qos: .utility).async {
            var scratch = [Float](repeating: 0, count: 256)
            while consumed.count < totalSamples {
                let read = scratch.withUnsafeMutableBufferPointer { buf in
                    vd_spsc_ring_read(ringBox.pointer, buf.baseAddress!, UInt32(buf.count))
                }
                if read > 0 {
                    consumed.append(contentsOf: Array(scratch.prefix(Int(read))))
                } else {
                    usleep(50)
                }
            }
            consumerDone.fulfill()
        }

        wait(for: [producerDone, consumerDone], timeout: 5.0)
        let consumedSamples = consumed.snapshot()
        XCTAssertEqual(consumedSamples.count, totalSamples)
        XCTAssertEqual(consumedSamples.first, 0)
        XCTAssertEqual(consumedSamples.last, Float(totalSamples - 1))

        // Verify overflow tracking when full
        vd_spsc_ring_reset(ring)
        let oversized = [Float](repeating: 0.5, count: Int(ring.pointee.capacity) + 123)
        let written = oversized.withUnsafeBufferPointer { ptr in
            vd_spsc_ring_write(ring, ptr.baseAddress!, UInt32(oversized.count))
        }
        XCTAssertEqual(written, ring.pointee.capacity)
        XCTAssertEqual(vd_spsc_ring_dropped_frames(ring), 123)
    }

    func testObjCExceptionBridgeCatchesNSExceptionIntoNSError() {
        var capturedError: NSError?
        let ok = VDAudioGraphRunBlock({
            NSException(name: NSExceptionName("TestAudioFailure"), reason: "Simulated CoreAudio detach", userInfo: nil).raise()
        }, &capturedError)
        XCTAssertFalse(ok)
        XCTAssertNotNil(capturedError)
        XCTAssertEqual(capturedError?.domain, VDAudioGraphExceptionErrorDomain)
    }

    func testDictationAudioEngineSynthetic10sCaptureProduces50msChunksMatchingWAVSHA256AndHotplugRecovery() throws {
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-EngineTest-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = RecoveryAudioStore(baseDirectory: base)
        let engine = DictationAudioEngine(recoveryStore: store)
        let opID = UUID()

        let receivedChunks = LockedList<Data>()
        let meterEvents = LockedCounter()
        let routeChanges = LockedList<HALRouteChange>()

        try engine.startSyntheticSession(
            operationID: opID,
            sampleRate: 16_000,
            onChunk: { chunk in
                receivedChunks.append(chunk)
            },
            onMeter: { _, _ in
                meterEvents.increment()
            },
            onRouteRecovered: { change in
                routeChanges.append(change)
            }
        )

        // Feed 1.5 seconds of tone in 1600-sample blocks (100ms each) and trigger simulated hotplug
        let block = (0..<1600).map { idx in Float(sin(Double(idx) * 2.0 * .pi * 440.0 / 16_000.0) * 0.25) }
        for step in 0..<15 {
            engine.enqueueSyntheticSamples(block)
            if step == 7 {
                engine.simulateConfigurationChange(newSampleRate: 16_000)
            }
            usleep(10_000)
        }

        let receipt = try engine.finish()
        let verifiedWAV = try store.verifyIntegrity(receipt: receipt)
        let snapshotChunks = receivedChunks.snapshot()
        let concatenatedChunks = Data(snapshotChunks.joined())

        XCTAssertTrue(snapshotChunks.dropLast().allSatisfy { $0.count == 1600 })
        XCTAssertEqual(concatenatedChunks.count, receipt.pcmByteCount)
        XCTAssertEqual(concatenatedChunks, Data(verifiedWAV[44...]))
        XCTAssertTrue(engine.currentStats.speechDetected)
        XCTAssertEqual(routeChanges.count, 1)
        XCTAssertGreaterThanOrEqual(meterEvents.value, 1)
        // At 0.15s total wall duration with 25Hz throttle, meter events stay well under 30Hz cap.
        XCTAssertLessThanOrEqual(meterEvents.value, 15)
    }

    func testPrivateAggregateCompositionFilter() {
        XCTAssertTrue(AudioInputDiscovery.isPrivateAggregate(composition: [kAudioAggregateDeviceIsPrivateKey: 1]))
        XCTAssertFalse(AudioInputDiscovery.isPrivateAggregate(composition: [kAudioAggregateDeviceIsPrivateKey: 0]))
        XCTAssertFalse(AudioInputDiscovery.isPrivateAggregate(composition: nil))
    }

    func testHALRouteChangeClassification() {
        let devA = AudioInputDevice(deviceID: 10, uid: "built-in", name: "Built-in Mic", sampleRate: 48_000, channelCount: 1, isBuiltIn: true, isDefault: true)
        let devA44k = AudioInputDevice(deviceID: 10, uid: "built-in", name: "Built-in Mic", sampleRate: 44_100, channelCount: 1, isBuiltIn: true, isDefault: true)
        let devB = AudioInputDevice(deviceID: 20, uid: "usb-mic", name: "USB Mic", sampleRate: 48_000, channelCount: 1, isBuiltIn: false, isDefault: true)

        XCTAssertEqual(HALRouteChange.classify(previous: devA, current: devA), .none)
        XCTAssertEqual(HALRouteChange.classify(previous: devA, current: devA44k), .format(sampleRate: 44_100, channels: 1))
        XCTAssertEqual(HALRouteChange.classify(previous: devA, current: devB), .route(previousUID: "built-in", currentUID: "usb-mic"))
    }

    func testPreferredDeviceUIDResolutionAndRetentionAcrossHotplug() throws {
        let builtIn = AudioInputDevice(deviceID: 10, uid: "built-in", name: "Built-in Mic", sampleRate: 48_000, channelCount: 1, isBuiltIn: true, isDefault: true)
        let usbMic = AudioInputDevice(deviceID: 20, uid: "usb-mic", name: "USB Mic", sampleRate: 48_000, channelCount: 1, isBuiltIn: false, isDefault: false)

        // Preferred UID wins over system default when available.
        let resolvedPreferred = AudioInputDiscovery.resolveDevice(uid: "usb-mic", from: [builtIn, usbMic])
        XCTAssertEqual(resolvedPreferred?.uid, "usb-mic")

        // Falls back cleanly to default device when preferred device is disconnected.
        let resolvedFallback = AudioInputDiscovery.resolveDevice(uid: "usb-mic", from: [builtIn])
        XCTAssertEqual(resolvedFallback?.uid, "built-in")

        // Engine retains preferredDeviceUID across route reconfiguration until finish() clears it.
        let base = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-PrefUID-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        let store = RecoveryAudioStore(baseDirectory: base)
        let engine = DictationAudioEngine(recoveryStore: store)
        try engine.startSyntheticSession(
            operationID: UUID(),
            sampleRate: 16_000,
            preferredDeviceUID: "usb-mic",
            onChunk: { _ in }
        )
        XCTAssertEqual(engine.activePreferredDeviceUID, "usb-mic")
        engine.simulateConfigurationChange(newSampleRate: 48_000)
        XCTAssertEqual(engine.activePreferredDeviceUID, "usb-mic")
        _ = try engine.finish()
        XCTAssertNil(engine.activePreferredDeviceUID)
    }
}
