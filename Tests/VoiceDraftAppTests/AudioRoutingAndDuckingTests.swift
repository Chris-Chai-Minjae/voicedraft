import AppKit
import Carbon
import CoreAudio
import Foundation
import VoiceDraftCore
import XCTest
import os
@testable import VoiceDraft

@MainActor
final class AudioRoutingAndDuckingTests: XCTestCase {
    private let clearedDefaultsKeys = [
        "duckSystemAudioDuringDictation",
        "preferBuiltInMicOverBluetooth",
        "preferredMicUID",
        "autoInsert",
        "confidentialLocalOnly",
        "localRecognition",
        "selectedSTTProvider",
        "selectedLLMProvider",
        "deleteTransientRecoveryWavOnSuccess"
    ]

    override func setUp() async throws {
        try await super.setUp()
        clearDefaults()
    }

    override func tearDown() async throws {
        clearDefaults()
        try await super.tearDown()
    }

    private func clearDefaults() {
        for key in clearedDefaultsKeys {
            UserDefaults.standard.removeObject(forKey: key)
        }
    }

    private func makeAppModel(
        halBackend: any CoreAudioHALBackend = NoOpCoreAudioHALBackend(),
        useSyntheticAudio: Bool = true
    ) -> AppModel {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("VoiceDraft-AudioRoutingTest-\(UUID().uuidString)", isDirectory: true)
        let env = AppModelEnvironment(
            isFixture: false,
            dataDirectory: dir,
            credentialStore: DuckTestCredentialStore(),
            llmPostProcessorFactory: { _ in DuckTestNoopPostProcessor() },
            sttProviderFactory: { _, _, _, _ in LocalSpeechSTTProvider() },
            axBackend: DuckTestNoopAXBackend(),
            keyPoster: DuckTestNoopKeyPoster(),
            insertionPermissions: DuckTestGrantedPermissions(),
            permissionProbe: {
                PermissionSnapshot(
                    microphone: .granted,
                    accessibility: .granted,
                    inputMonitoring: .notNeededCarbonOnly,
                    postEventAccess: true
                )
            },
            eventTapFactory: DuckTestTapFactory(),
            externalHIDFactory: NoOpExternalKeyboardHIDFactory(),
            coreAudioHALBackend: halBackend,
            carbonBackend: { DuckTestMockCarbonBackend() },
            useSyntheticAudio: useSyntheticAudio,
            observeSystemDevicesAndActivation: false,
            presentFloatingPanels: false,
            clipboardRestoreDelayMs: 50
        )
        let model = AppModel(environment: env)
        addTeardownBlock { [weak model] in
            await MainActor.run {
                model?.shutdown()
            }
            try? FileManager.default.removeItem(at: dir)
        }
        return model
    }

    func testOptInDefaultOffWritesZeroHALChanges() {
        let backend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 10,
                uid: "speaker-uid",
                name: "MacBook Pro Speakers",
                transportType: kAudioDeviceTransportTypeBuiltIn
            ),
            elements: [AudioObjectPropertyElement(kAudioObjectPropertyElementMain)],
            volumes: [AudioObjectPropertyElement(kAudioObjectPropertyElementMain): 0.80]
        )
        let model = makeAppModel(halBackend: backend)
        XCTAssertFalse(model.audioDuckingEnabled)

        let controller = SystemAudioController(backend: backend, currentPID: 999)
        XCTAssertEqual(controller.duckIfNeeded(enabled: false), .disabled)
        XCTAssertFalse(controller.isDucked)
        XCTAssertEqual(backend.scalarWrites.count, 0)
        XCTAssertEqual(backend.muteWrites.count, 0)
    }

    func testFractional025DuckingAndRestoreAcrossChannels() {
        let backend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 20,
                uid: "usb-dac-uid",
                name: "USB DAC",
                transportType: kAudioDeviceTransportTypeUSB
            ),
            elements: [1, 2],
            volumes: [1: 0.80, 2: 0.60]
        )
        let controller = SystemAudioController(backend: backend, currentPID: 999)

        let outcome = controller.duckIfNeeded(enabled: true)
        guard case .duckedScalar(let uid, _) = outcome else {
            return XCTFail("Expected scalar ducking, got \(outcome)")
        }
        XCTAssertEqual(uid, "usb-dac-uid")
        XCTAssertTrue(controller.isDucked)
        XCTAssertEqual(backend.volumeScalar(deviceID: 20, element: 1) ?? -1, 0.20, accuracy: 0.001)
        XCTAssertEqual(backend.volumeScalar(deviceID: 20, element: 2) ?? -1, 0.15, accuracy: 0.001)

        XCTAssertEqual(controller.restore(reason: .recordingStopped), .restoredScalar(deviceUID: "usb-dac-uid"))
        XCTAssertFalse(controller.isDucked)
        XCTAssertEqual(backend.volumeScalar(deviceID: 20, element: 1) ?? -1, 0.80, accuracy: 0.001)
        XCTAssertEqual(backend.volumeScalar(deviceID: 20, element: 2) ?? -1, 0.60, accuracy: 0.001)
        XCTAssertEqual(controller.restore(reason: .recordingStopped), .notDucked)
    }

    func testUnsettableScalarSkipsWithoutSystemMuteFallback() {
        let backend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 30,
                uid: "hdmi-out",
                name: "HDMI Display",
                transportType: kAudioDeviceTransportTypeDisplayPort
            ),
            elements: [],
            settableVolumeElements: [],
            muteSettable: true,
            muted: false
        )
        let controller = SystemAudioController(backend: backend, currentPID: 999)

        XCTAssertEqual(controller.duckIfNeeded(enabled: true), .skippedUnsupportedDevice)
        XCTAssertFalse(controller.isDucked)
        XCTAssertEqual(backend.muteWrites.count, 0, "DG-005-1 forbids system-wide mute fallback when scalar volume is unavailable")
        XCTAssertEqual(backend.isMuted(deviceID: 30), false)
        XCTAssertEqual(controller.restore(reason: .recordingCancelled), .notDucked)
    }

    func testSmallNonZeroAndAsymmetricChannelsApplyExact025xAndNeverRaiseZeroOrQuiet() {
        // 1. Small non-zero scalar 0.02 -> exact 0.005 (not clamped to 0.01), restores to 0.02.
        let master = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
        let quietBackend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 21,
                uid: "quiet-speaker",
                name: "Quiet Speaker",
                transportType: kAudioDeviceTransportTypeBuiltIn
            ),
            elements: [master],
            volumes: [master: 0.02]
        )
        let quietController = SystemAudioController(backend: quietBackend, currentPID: 999)
        guard case .duckedScalar(_, let target) = quietController.duckIfNeeded(enabled: true) else {
            return XCTFail("Expected scalar ducking for 0.02")
        }
        XCTAssertEqual(target, 0.005, accuracy: 0.0001)
        XCTAssertEqual(quietBackend.volumeScalar(deviceID: 21, element: master) ?? -1, 0.005, accuracy: 0.0001)
        XCTAssertEqual(quietController.restore(reason: .recordingStopped), .restoredScalar(deviceUID: "quiet-speaker"))
        XCTAssertEqual(quietBackend.volumeScalar(deviceID: 21, element: master) ?? -1, 0.02, accuracy: 0.0001)

        // 2. Asymmetric stereo: ch1 = 0.80, ch2 = 0.00 -> ch1 becomes 0.20, ch2 stays 0.00 with 0 writes.
        let zeroChannelBackend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 22,
                uid: "stereo-zero-ch",
                name: "Stereo DAC",
                transportType: kAudioDeviceTransportTypeUSB
            ),
            elements: [1, 2],
            volumes: [1: 0.80, 2: 0.00]
        )
        let zeroChannelController = SystemAudioController(backend: zeroChannelBackend, currentPID: 999)
        guard case .duckedScalar = zeroChannelController.duckIfNeeded(enabled: true) else {
            return XCTFail("Expected scalar ducking when channel 1 is non-zero")
        }
        XCTAssertEqual(zeroChannelBackend.volumeScalar(deviceID: 22, element: 1) ?? -1, 0.20, accuracy: 0.0001)
        XCTAssertEqual(zeroChannelBackend.volumeScalar(deviceID: 22, element: 2) ?? -1, 0.00, accuracy: 0.0001)
        XCTAssertTrue(zeroChannelBackend.scalarWrites.filter { $0.element == 2 }.isEmpty, "Zero-volume channel must not be written or raised")
        XCTAssertEqual(zeroChannelController.restore(reason: .recordingStopped), .restoredScalar(deviceUID: "stereo-zero-ch"))
        XCTAssertEqual(zeroChannelBackend.volumeScalar(deviceID: 22, element: 1) ?? -1, 0.80, accuracy: 0.0001)
        XCTAssertEqual(zeroChannelBackend.volumeScalar(deviceID: 22, element: 2) ?? -1, 0.00, accuracy: 0.0001)

        // 3. Asymmetric stereo: ch1 = 0.80, ch2 = 0.004 -> ch1 = 0.20, ch2 = 0.001 (exact 0.25x, strictly < 0.004).
        let tinyChannelBackend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 23,
                uid: "stereo-tiny-ch",
                name: "Stereo DAC",
                transportType: kAudioDeviceTransportTypeUSB
            ),
            elements: [1, 2],
            volumes: [1: 0.80, 2: 0.004]
        )
        let tinyChannelController = SystemAudioController(backend: tinyChannelBackend, currentPID: 999)
        guard case .duckedScalar = tinyChannelController.duckIfNeeded(enabled: true) else {
            return XCTFail("Expected scalar ducking")
        }
        let ch2Ducked = tinyChannelBackend.volumeScalar(deviceID: 23, element: 2) ?? -1
        XCTAssertEqual(ch2Ducked, 0.001, accuracy: 0.0001)
        XCTAssertLessThan(ch2Ducked, 0.004)
        XCTAssertEqual(tinyChannelController.restore(reason: .recordingStopped), .restoredScalar(deviceUID: "stereo-tiny-ch"))
        XCTAssertEqual(tinyChannelBackend.volumeScalar(deviceID: 23, element: 2) ?? -1, 0.004, accuracy: 0.0001)
    }

    func testManualVolumeAndMuteChangesDuringRecordingAreNotOverwritten() {
        let master = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
        let backend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 40,
                uid: "speaker-uid",
                name: "Speakers",
                transportType: kAudioDeviceTransportTypeBuiltIn
            ),
            elements: [master],
            volumes: [master: 0.80]
        )
        let controller = SystemAudioController(backend: backend, currentPID: 999)

        _ = controller.duckIfNeeded(enabled: true)
        XCTAssertEqual(backend.volumeScalar(deviceID: 40, element: master) ?? -1, 0.20, accuracy: 0.001)

        // Simulate user raising volume mid-recording by more than tolerance (0.02).
        _ = backend.setVolumeScalar(0.55, deviceID: 40, element: master)
        let writeCountBeforeRestore = backend.scalarWrites.count

        XCTAssertEqual(controller.restore(reason: .recordingStopped), .skippedManualChange)
        XCTAssertEqual(backend.scalarWrites.count, writeCountBeforeRestore)
        XCTAssertEqual(backend.volumeScalar(deviceID: 40, element: master) ?? -1, 0.55, accuracy: 0.001)

        // Simulate user muting output mid-recording during scalar ducking -> restore must NOT override user's mute/state.
        let userMutedBackend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 41,
                uid: "line-out",
                name: "Line Out",
                transportType: kAudioDeviceTransportTypeUSB
            ),
            elements: [master],
            volumes: [master: 0.80],
            muteSettable: true,
            muted: false
        )
        let userMutedController = SystemAudioController(backend: userMutedBackend, currentPID: 999)
        _ = userMutedController.duckIfNeeded(enabled: true)
        _ = userMutedBackend.setMuted(true, deviceID: 41)
        let scalarWritesBeforeRestore = userMutedBackend.scalarWrites.count
        let muteWritesBeforeRestore = userMutedBackend.muteWrites.count

        XCTAssertEqual(userMutedController.restore(reason: .recordingStopped), .skippedManualChange)
        XCTAssertEqual(userMutedBackend.scalarWrites.count, scalarWritesBeforeRestore)
        XCTAssertEqual(userMutedBackend.muteWrites.count, muteWritesBeforeRestore)
    }

    func testOutputDeviceSwitchGuardSkipsRestore() {
        let master = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
        let backend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 50,
                uid: "speaker-uid",
                name: "Speakers",
                transportType: kAudioDeviceTransportTypeBuiltIn
            ),
            elements: [master],
            volumes: [master: 0.80]
        )
        let controller = SystemAudioController(backend: backend, currentPID: 999)
        _ = controller.duckIfNeeded(enabled: true)
        let writesBeforeSwitch = backend.scalarWrites.count

        // Output switched to headphones mid-recording.
        backend.setDefaultOutput(
            AudioOutputDeviceInfo(
                deviceID: 51,
                uid: "airpods-uid",
                name: "AirPods Pro",
                transportType: kAudioDeviceTransportTypeBluetooth
            ),
            volumes: [master: 0.50]
        )

        XCTAssertEqual(controller.restore(reason: .recordingStopped), .skippedDeviceChanged)
        XCTAssertEqual(backend.scalarWrites.count, writesBeforeSwitch)
        XCTAssertEqual(backend.volumeScalar(deviceID: 51, element: master) ?? -1, 0.50, accuracy: 0.001)
    }

    func testActiveCallAndAlreadySilentSkipZeroWrites() {
        let master = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
        let activeCallBackend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 60,
                uid: "speaker-uid",
                name: "Speakers",
                transportType: kAudioDeviceTransportTypeBuiltIn
            ),
            elements: [master],
            volumes: [master: 0.80],
            otherProcessRunningInput: true
        )
        let callController = SystemAudioController(backend: activeCallBackend, currentPID: 999)
        XCTAssertEqual(callController.duckIfNeeded(enabled: true), .skippedActiveCall)
        XCTAssertEqual(activeCallBackend.scalarWrites.count, 0)
        XCTAssertEqual(activeCallBackend.muteWrites.count, 0)

        let mutedBackend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 61,
                uid: "speaker-uid",
                name: "Speakers",
                transportType: kAudioDeviceTransportTypeBuiltIn
            ),
            elements: [master],
            volumes: [master: 0.80],
            muteSettable: true,
            muted: true
        )
        let mutedController = SystemAudioController(backend: mutedBackend, currentPID: 999)
        XCTAssertEqual(mutedController.duckIfNeeded(enabled: true), .skippedAlreadySilent)
        XCTAssertEqual(mutedBackend.scalarWrites.count, 0)

        let zeroScalarBackend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 62,
                uid: "speaker-uid",
                name: "Speakers",
                transportType: kAudioDeviceTransportTypeBuiltIn
            ),
            elements: [master],
            volumes: [master: 0.0]
        )
        let silentController = SystemAudioController(backend: zeroScalarBackend, currentPID: 999)
        XCTAssertEqual(silentController.duckIfNeeded(enabled: true), .skippedAlreadySilent)
        XCTAssertEqual(zeroScalarBackend.scalarWrites.count, 0)
    }

    func testAppModelLifecycleStopCancelAndQuitRestoreInside1500msWindow() async {
        let master = AudioObjectPropertyElement(kAudioObjectPropertyElementMain)
        let backend = MockCoreAudioHALBackend(
            defaultOutput: AudioOutputDeviceInfo(
                deviceID: 70,
                uid: "speaker-uid",
                name: "Speakers",
                transportType: kAudioDeviceTransportTypeBuiltIn
            ),
            elements: [master],
            volumes: [master: 0.80]
        )
        let model = makeAppModel(halBackend: backend, useSyntheticAudio: true)
        model.audioDuckingEnabled = true
        model.autoInsert = false
        model.deleteTransientRecoveryWavOnSuccess = true

        // 1. Start synthetic recording -> ducks to 0.20, then cancel -> restores to 0.80.
        model.begin(fromShortcut: false)
        for _ in 0..<40 where model.phase != .recording {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(model.phase, .recording)
        XCTAssertTrue(model.systemAudioController.isDucked)
        XCTAssertTrue(model.needsAsyncTeardown)
        XCTAssertEqual(backend.volumeScalar(deviceID: 70, element: master) ?? -1, 0.20, accuracy: 0.001)

        model.cancel()
        XCTAssertFalse(model.systemAudioController.isDucked)
        XCTAssertEqual(backend.volumeScalar(deviceID: 70, element: master) ?? -1, 0.80, accuracy: 0.001)

        // 2. Start again, verify stop() restores immediately even before async STT finishes.
        model.begin(fromShortcut: false)
        for _ in 0..<40 where model.phase != .recording {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(model.phase, .recording)
        XCTAssertEqual(backend.volumeScalar(deviceID: 70, element: master) ?? -1, 0.20, accuracy: 0.001)

        model.stop()
        XCTAssertFalse(model.systemAudioController.isDucked)
        XCTAssertEqual(backend.volumeScalar(deviceID: 70, element: master) ?? -1, 0.80, accuracy: 0.001)
        model.cancel()

        // 3. Quit-restore inside the 1.5s ShutdownDeadline window + ApplicationDelegate sync fallback.
        model.begin(fromShortcut: false)
        for _ in 0..<40 where model.phase != .recording {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertEqual(model.phase, .recording)
        XCTAssertTrue(model.needsAsyncTeardown)
        XCTAssertEqual(backend.volumeScalar(deviceID: 70, element: master) ?? -1, 0.20, accuracy: 0.001)

        let start = ContinuousClock.now
        let completedInTime = await ShutdownDeadline.run(seconds: 1.5) {
            await model.prepareForTermination()
        }
        let elapsed = ContinuousClock.now - start
        XCTAssertTrue(completedInTime)
        XCTAssertLessThan(elapsed, .seconds(1.5))
        XCTAssertFalse(model.systemAudioController.isDucked)
        XCTAssertEqual(backend.volumeScalar(deviceID: 70, element: master) ?? -1, 0.80, accuracy: 0.001)

        // 4. Disabling audioDuckingEnabled mid-duck restores immediately; start failure also restores cleanly.
        model.cancel()
        model.begin(fromShortcut: false)
        for _ in 0..<40 where model.phase != .recording {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(model.systemAudioController.isDucked)
        model.audioDuckingEnabled = false
        XCTAssertFalse(model.systemAudioController.isDucked)
        XCTAssertEqual(backend.volumeScalar(deviceID: 70, element: master) ?? -1, 0.80, accuracy: 0.001)
        model.cancel()

        // Force engine start failure while idle -> ducking before start is restored in catch block.
        model.audioDuckingEnabled = true
        try? model.dictationAudioEngine.startSyntheticSession(
            operationID: UUID(),
            sampleRate: 16_000,
            onChunk: { _ in },
            onMeter: { _, _ in }
        )
        model.begin(fromShortcut: false)
        for _ in 0..<40 where model.errorMessage == nil {
            try? await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.systemAudioController.isDucked)
        XCTAssertEqual(backend.volumeScalar(deviceID: 70, element: master) ?? -1, 0.80, accuracy: 0.001)
        model.dictationAudioEngine.abortSession()
        model.errorMessage = nil

        // 5. Clean synchronous ApplicationDelegate check when async teardown is no longer needed.
        let delegate = ApplicationDelegate()
        delegate.model = model
        XCTAssertFalse(model.needsAsyncTeardown)
        XCTAssertEqual(delegate.applicationShouldTerminate(NSApplication.shared), .terminateNow)
    }

    func testAudioRouteControllerBuiltInOverBluetoothUSBPreferenceAndClassifier() {
        let builtInMic = AudioInputDevice(
            deviceID: 1,
            uid: "BuiltInMic",
            name: "MacBook Pro 마이크",
            sampleRate: 48_000,
            channelCount: 1,
            isBuiltIn: true,
            isDefault: false,
            transportType: kAudioDeviceTransportTypeBuiltIn
        )
        let airPodsMic = AudioInputDevice(
            deviceID: 2,
            uid: "AirPods-HFP",
            name: "AirPods Pro",
            sampleRate: 16_000,
            channelCount: 1,
            isBuiltIn: false,
            isDefault: true,
            transportType: kAudioDeviceTransportTypeBluetooth
        )
        let usbMic = AudioInputDevice(
            deviceID: 3,
            uid: "Shure-MV7",
            name: "Shure MV7",
            sampleRate: 48_000,
            channelCount: 1,
            isBuiltIn: false,
            isDefault: false,
            transportType: kAudioDeviceTransportTypeUSB
        )
        let btOutput = AudioOutputDeviceInfo(
            deviceID: 100,
            uid: "AirPods-A2DP",
            name: "AirPods Pro",
            transportType: kAudioDeviceTransportTypeBluetooth,
            terminalType: kAudioStreamTerminalTypeHeadphones,
            dataSourceKind: 0
        )

        let backend = MockCoreAudioHALBackend(defaultOutput: btOutput)
        let model = makeAppModel(halBackend: backend)
        model.setAvailableMicrophonesForTesting([airPodsMic, builtInMic, usbMic])

        // 1. Default system mic + Bluetooth active + preferBuiltInMicOverBluetooth=true -> avoids BT HFP with built-in mic.
        model.preferredMicUID = ""
        model.preferBuiltInMicOverBluetooth = true
        XCTAssertEqual(model.effectiveMicrophoneUID, "BuiltInMic")
        XCTAssertTrue(model.isAvoidingBluetoothHFP)

        // 2. Explicit USB mic selection is honored even when BT output is active.
        model.preferredMicUID = "Shure-MV7"
        XCTAssertEqual(model.effectiveMicrophoneUID, "Shure-MV7")
        XCTAssertFalse(model.isAvoidingBluetoothHFP)

        // 3. Explicit BT mic overridden when preferBuiltInMicOverBluetooth=true, honored when false.
        model.preferredMicUID = "AirPods-HFP"
        XCTAssertEqual(model.effectiveMicrophoneUID, "BuiltInMic")
        XCTAssertTrue(model.isAvoidingBluetoothHFP)

        model.preferBuiltInMicOverBluetooth = false
        XCTAssertEqual(model.effectiveMicrophoneUID, "AirPods-HFP")
        XCTAssertFalse(model.isAvoidingBluetoothHFP)

        // 4. AudioInputDiscovery.isPrivateAggregate and AudioRouteClassifier checks.
        XCTAssertTrue(AudioInputDiscovery.isPrivateAggregate(composition: [kAudioAggregateDeviceIsPrivateKey: true]))
        XCTAssertFalse(AudioInputDiscovery.isPrivateAggregate(composition: [kAudioAggregateDeviceIsPrivateKey: false]))
        XCTAssertFalse(AudioInputDiscovery.isPrivateAggregate(composition: nil))

        XCTAssertEqual(AudioRouteClassifier.classify(btOutput), .bluetooth)
        XCTAssertEqual(AudioRouteClassifier.classify(transportType: kAudioDeviceTransportTypeBluetoothLE), .bluetooth)
        XCTAssertEqual(AudioRouteClassifier.classify(transportType: kAudioDeviceTransportTypeBuiltIn), .builtIn)
        XCTAssertEqual(AudioRouteClassifier.classify(transportType: kAudioDeviceTransportTypeUSB), .usb)
        XCTAssertEqual(AudioRouteClassifier.classify(transportType: kAudioDeviceTransportTypeAggregate), .virtualOrAggregate)
        XCTAssertTrue(AudioRouteClassifier.isHeadphoneOrHeadset(terminalType: kAudioStreamTerminalTypeHeadphones, dataSourceKind: 0))
        XCTAssertFalse(AudioRouteClassifier.isHeadphoneOrHeadset(terminalType: kAudioStreamTerminalTypeSpeaker, dataSourceKind: 0))
    }
}

private final class MockCoreAudioHALBackend: CoreAudioHALBackend, @unchecked Sendable {
    struct State: Sendable {
        var outputDevice: AudioOutputDeviceInfo?
        var elements: [AudioObjectPropertyElement]
        var settableVolumeElements: Set<AudioObjectPropertyElement>
        var volumes: [AudioObjectPropertyElement: Float32]
        var muteSettable: Bool
        var muted: Bool?
        var otherProcessRunningInput: Bool
        var scalarWrites: [(deviceID: AudioDeviceID, element: AudioObjectPropertyElement, value: Float32)] = []
        var muteWrites: [(deviceID: AudioDeviceID, muted: Bool)] = []
    }

    private let lock: OSAllocatedUnfairLock<State>

    init(
        defaultOutput: AudioOutputDeviceInfo? = nil,
        elements: [AudioObjectPropertyElement] = [],
        settableVolumeElements: Set<AudioObjectPropertyElement>? = nil,
        volumes: [AudioObjectPropertyElement: Float32] = [:],
        muteSettable: Bool = false,
        muted: Bool? = nil,
        otherProcessRunningInput: Bool = false
    ) {
        let defaultSettable = settableVolumeElements ?? Set(elements)
        self.lock = OSAllocatedUnfairLock(
            initialState: State(
                outputDevice: defaultOutput,
                elements: elements,
                settableVolumeElements: defaultSettable,
                volumes: volumes,
                muteSettable: muteSettable,
                muted: muted,
                otherProcessRunningInput: otherProcessRunningInput
            )
        )
    }

    var scalarWrites: [(deviceID: AudioDeviceID, element: AudioObjectPropertyElement, value: Float32)] {
        lock.withLock { $0.scalarWrites }
    }

    var muteWrites: [(deviceID: AudioDeviceID, muted: Bool)] {
        lock.withLock { $0.muteWrites }
    }

    func setDefaultOutput(_ device: AudioOutputDeviceInfo?, volumes: [AudioObjectPropertyElement: Float32]) {
        lock.withLock { state in
            state.outputDevice = device
            state.volumes = volumes
        }
    }

    func defaultOutputDevice() -> AudioOutputDeviceInfo? {
        lock.withLock { $0.outputDevice }
    }

    func scalarVolumeElements(for deviceID: AudioDeviceID) -> [AudioObjectPropertyElement] {
        lock.withLock { state in
            guard state.outputDevice?.deviceID == deviceID else { return [] }
            return state.elements
        }
    }

    func isVolumeSettable(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        lock.withLock { state in
            guard state.outputDevice?.deviceID == deviceID else { return false }
            return state.settableVolumeElements.contains(element)
        }
    }

    func volumeScalar(deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Float32? {
        lock.withLock { state in
            guard state.outputDevice?.deviceID == deviceID else { return nil }
            return state.volumes[element]
        }
    }

    func setVolumeScalar(_ volume: Float32, deviceID: AudioDeviceID, element: AudioObjectPropertyElement) -> Bool {
        lock.withLock { state in
            guard state.outputDevice?.deviceID == deviceID,
                  state.settableVolumeElements.contains(element) else {
                return false
            }
            state.volumes[element] = volume
            state.scalarWrites.append((deviceID: deviceID, element: element, value: volume))
            return true
        }
    }

    func isMuteSettable(deviceID: AudioDeviceID) -> Bool {
        lock.withLock { state in
            guard state.outputDevice?.deviceID == deviceID else { return false }
            return state.muteSettable
        }
    }

    func isMuted(deviceID: AudioDeviceID) -> Bool? {
        lock.withLock { state in
            guard state.outputDevice?.deviceID == deviceID else { return nil }
            return state.muted
        }
    }

    func setMuted(_ muted: Bool, deviceID: AudioDeviceID) -> Bool {
        lock.withLock { state in
            guard state.outputDevice?.deviceID == deviceID,
                  state.muteSettable else {
                return false
            }
            state.muted = muted
            state.muteWrites.append((deviceID: deviceID, muted: muted))
            return true
        }
    }

    func hasOtherProcessRunningAudioInput(excludingPID: pid_t) -> Bool {
        _ = excludingPID
        return lock.withLock { $0.otherProcessRunningInput }
    }
}

private actor DuckTestCredentialStore: CredentialStore {
    func load() async throws -> BYOKCredentials { BYOKCredentials() }
    func save(_ credentials: BYOKCredentials) async throws {}
    func deleteAll() async throws {}
    func clearMemoryCache() async {}
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { false }
}

private struct DuckTestNoopPostProcessor: DictationPostProcessor {
    func polish(rawTranscript: String, mode: DictationMode, language: String, vocabulary: [String], style: String, deadlineSeconds: Double) async -> PolishOutcome {
        PolishOutcome(text: rawTranscript, rawTranscript: rawTranscript)
    }
}

private actor DuckTestNoopAXBackend: AXInsertionBackend {
    func captureFrontmost(confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func capture(pid: pid_t, bundleIdentifier: String?, appName: String, confidentialLocalOnly: Bool) async -> AXTargetSnapshot? { nil }
    func readSelectedText(for target: AXTargetSnapshot) async -> String? { nil }
    func revalidate(original: AXTargetSnapshot) async -> AXRevalidationResult { .rejected(.nonEditableTarget) }
    func performAXDirectWrite(text: String, target: AXTargetSnapshot) async -> AXDirectWriteResult { .unsupportedForTarget }
    func performVerifiedUndo(record: VerifiedInsertionRecord) async -> UndoInsertionResult { .unsupported }
}

private struct DuckTestNoopKeyPoster: KeyEventPoster {
    @MainActor func postCommandV(keyCode: CGKeyCode, toPid pid: pid_t) -> Bool { false }
    @MainActor func postUnicodeString(_ text: String, toPid pid: pid_t) -> Bool { false }
}

private struct DuckTestGrantedPermissions: InsertionPermissionChecking {
    @MainActor func isAccessibilityTrusted() -> Bool { true }
    @MainActor func hasPostEventAccess() -> Bool { true }
    @MainActor func isSecureInputEnabled() -> Bool { false }
}

private struct DuckTestTapFactory: EventTapFactory {
    func createTap(mode: EventTapSubscriptionMode, handler: @escaping @Sendable (HotkeyEventInput) -> Bool) -> (any EventTapHandle)? {
        nil
    }
}

private final class DuckTestMockCarbonBackend: CarbonHotKeyBackend {
    func installHandler(callback: @escaping (EventRef) -> OSStatus) -> EventHandlerRef? { OpaquePointer(bitPattern: 0x7171) }
    func removeHandler(_ handler: EventHandlerRef) {}
    func registerHotKey(keyCode: UInt32, modifiers: UInt32, id: EventHotKeyID) -> EventHotKeyRef? { OpaquePointer(bitPattern: 0x7272) }
    func unregisterHotKey(_ ref: EventHotKeyRef) {}
}
