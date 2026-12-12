import AppKit
import Carbon
import Combine
import Foundation
import SwiftUI
import VoiceDraftCore
import os

public struct AppModelEnvironment: Sendable {
    public var isFixture: Bool
    public var dataDirectory: URL
    public var credentialStore: any CredentialStore
    public var llmPostProcessorFactory: @Sendable (any CredentialStore) -> any DictationPostProcessor
    public var llmProviderFactory: (@Sendable (any CredentialStore) -> any LLMProvider)?
    public typealias STTProviderFactory = @Sendable (
        _ providerID: STTProviderID,
        _ credentialStore: any CredentialStore,
        _ healthRegistry: STTProviderHealthRegistry,
        _ legacyEnvPath: String
    ) -> any STTProvider
    public var sttProviderFactory: STTProviderFactory?
    public var ollamaTransport: any HTTPDataTransport = URLSessionHTTPDataTransport(timeoutSeconds: 30, resourceTimeoutSeconds: nil)
    public var axBackend: any AXInsertionBackend
    public var axSurroundingBackend: (any AXSurroundingTextBackend)?
    public var axEditObservationBackend: (any AXEditObservationBackend)?
    var pasteboardFactory: (@MainActor @Sendable (ClipboardModel?) -> any PasteboardSessionFactory)?
    public var keyPoster: any KeyEventPoster
    public var keyCodeResolver: any PasteKeyCodeResolving
    public var insertionPermissions: any InsertionPermissionChecking
    public var permissionProbe: @Sendable () -> PermissionSnapshot
    public var eventTapFactory: any EventTapFactory
    public var externalHIDFactory: any ExternalKeyboardHIDFactory
    public var coreAudioHALBackend: any CoreAudioHALBackend
    public var carbonBackend: (@MainActor @Sendable () -> any CarbonHotKeyBackend)?
    public var useSyntheticAudio: Bool
    public var observeSystemDevicesAndActivation: Bool
    public var presentFloatingPanels: Bool
    public var clipboardRestoreDelayMs: Int
    public var editMonitorWindowSeconds: Double
    public var editMonitorPollIntervalMs: Int
    public var editMonitorNowHostNs: @Sendable () -> UInt64
    public var editMonitorSleepNanoseconds: @Sendable (UInt64) async throws -> Void

    init(
        isFixture: Bool,
        dataDirectory: URL,
        credentialStore: any CredentialStore,
        llmPostProcessorFactory: @escaping @Sendable (any CredentialStore) -> any DictationPostProcessor,
        llmProviderFactory: (@Sendable (any CredentialStore) -> any LLMProvider)? = nil,
        sttProviderFactory: STTProviderFactory? = nil,
        axBackend: any AXInsertionBackend,
        axSurroundingBackend: (any AXSurroundingTextBackend)? = nil,
        axEditObservationBackend: (any AXEditObservationBackend)? = nil,
        pasteboardFactory: (@MainActor @Sendable (ClipboardModel?) -> any PasteboardSessionFactory)? = nil,
        keyPoster: any KeyEventPoster = LiveKeyEventPoster(),
        keyCodeResolver: any PasteKeyCodeResolving = SaucePasteKeyCodeResolver(),
        insertionPermissions: any InsertionPermissionChecking = LiveInsertionPermissionChecker(),
        permissionProbe: @escaping @Sendable () -> PermissionSnapshot = { PermissionsMonitor.liveProbe() },
        eventTapFactory: any EventTapFactory = LiveCFRunLoopEventTapFactory(),
        externalHIDFactory: any ExternalKeyboardHIDFactory = NoOpExternalKeyboardHIDFactory(),
        coreAudioHALBackend: any CoreAudioHALBackend = NoOpCoreAudioHALBackend(),
        carbonBackend: (@MainActor @Sendable () -> any CarbonHotKeyBackend)? = nil,
        useSyntheticAudio: Bool = false,
        observeSystemDevicesAndActivation: Bool = true,
        presentFloatingPanels: Bool? = nil,
        clipboardRestoreDelayMs: Int = 200,
        editMonitorWindowSeconds: Double = 5.0,
        editMonitorPollIntervalMs: Int = 400,
        editMonitorNowHostNs: @escaping @Sendable () -> UInt64 = { HostClock.nowNanoseconds() },
        editMonitorSleepNanoseconds: @escaping @Sendable (UInt64) async throws -> Void = { try await Task.sleep(nanoseconds: $0) }
    ) {
        self.isFixture = isFixture
        self.dataDirectory = dataDirectory
        self.credentialStore = credentialStore
        self.llmPostProcessorFactory = llmPostProcessorFactory
        self.llmProviderFactory = llmProviderFactory
        self.sttProviderFactory = sttProviderFactory
        self.axBackend = axBackend
        self.axSurroundingBackend = axSurroundingBackend
        self.axEditObservationBackend = axEditObservationBackend
        self.pasteboardFactory = pasteboardFactory
        self.keyPoster = keyPoster
        self.keyCodeResolver = keyCodeResolver
        self.insertionPermissions = insertionPermissions
        self.permissionProbe = permissionProbe
        self.eventTapFactory = eventTapFactory
        self.externalHIDFactory = externalHIDFactory
        self.coreAudioHALBackend = coreAudioHALBackend
        self.carbonBackend = carbonBackend
        self.useSyntheticAudio = useSyntheticAudio
        self.observeSystemDevicesAndActivation = observeSystemDevicesAndActivation
        self.presentFloatingPanels = presentFloatingPanels ?? observeSystemDevicesAndActivation
        self.clipboardRestoreDelayMs = clipboardRestoreDelayMs
        self.editMonitorWindowSeconds = editMonitorWindowSeconds
        self.editMonitorPollIntervalMs = editMonitorPollIntervalMs
        self.editMonitorNowHostNs = editMonitorNowHostNs
        self.editMonitorSleepNanoseconds = editMonitorSleepNanoseconds
    }

    static func defaultSTTProviderFactory(manager: Qwen3ModelManager, preset: Qwen3ModelPreset) -> STTProviderFactory {
        { providerID, store, health, envPath in
            switch providerID {
            case .livekitDeepgram:
                return LiveKitSTTAdapter(
                    model: LiveKitSTTModelCatalog.deepgramNova3,
                    credentialStore: store,
                    healthRegistry: health
                )
            case .livekitCartesia:
                return LiveKitSTTAdapter(
                    model: LiveKitSTTModelCatalog.cartesiaInkWhisper,
                    credentialStore: store,
                    healthRegistry: health
                )
            case .groqWhisperLegacy:
                return GroqBatchSTTAdapter {
                    let creds = try await store.load()
                    if let key = creds.groqAPIKey, !key.isEmpty {
                        return key
                    }
                    if !envPath.isEmpty {
                        return try GroqCredential.load(from: envPath)
                    }
                    throw STTProviderError.missingCredentials
                }
            case .elevenLabsScribe:
                return ElevenLabsSTTAdapter(
                    credentialStore: store,
                    healthRegistry: health
                )
            case .cartesiaDirect:
                return CartesiaDirectSTTAdapter(
                    credentialStore: store,
                    healthRegistry: health
                )
            case .qwen3LocalMLX:
                return Qwen3LocalSTTProvider(manager: manager) { preset }
            case .appleOnDevice:
                return LocalSpeechSTTProvider()
            }
        }
    }

    @MainActor
    public static var live: AppModelEnvironment {
        let isFixture = AppPreferences.fixture
        let dataDir = isFixture
            ? FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-QA", isDirectory: true)
            : FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("VoiceDraft", isDirectory: true)
        let keychain = KeychainStore()
        return AppModelEnvironment(
            isFixture: isFixture,
            dataDirectory: dataDir,
            credentialStore: keychain,
            llmPostProcessorFactory: { store in
                LiveKitGemmaClient(credentialStore: store)
            },
            llmProviderFactory: { store in
                LiveKitGemmaClient(credentialStore: store)
            },
            axBackend: AXWorker(),
            axSurroundingBackend: AXWorker(),
            axEditObservationBackend: AXWorker(),
            pasteboardFactory: { clipboard in
                LivePasteboardSessionFactory { changeCount in
                    clipboard?.markOwnChange(changeCount)
                }
            },
            externalHIDFactory: LiveExternalKeyboardHIDFactory(),
            coreAudioHALBackend: LiveCoreAudioHALBackend(),
            useSyntheticAudio: false,
            observeSystemDevicesAndActivation: !isFixture,
            presentFloatingPanels: !isFixture,
            clipboardRestoreDelayMs: AppPreferences.object("clipboardRestoreDelayMs") as? Int ?? 200
        )
    }
}

@MainActor public final class AppModel: ObservableObject {
    public enum Phase: Equatable, Sendable {
        case idle, authorizing, recording, transcribing, batchRecovering, polishing, committing, resultPopup
    }

    @Published public var phase: Phase = .idle {
        didSet {
            if phase == .idle && oldValue != .idle {
                installHotkey()
            }
        }
    }
    @Published public var rawTranscript = ""
    private var rawTranscriptDocumentID: UUID?
    private var rawTranscriptConfidentialLocalOnly = false

    func editRawTranscript(_ text: String) {
        guard text != rawTranscript else { return }
        if rawTranscript.isEmpty { rawTranscriptDocumentID = currentDocumentID }
        // Only loading another editor session resets the provenance of the text.
        if isEffectiveLocalOnly { rawTranscriptConfidentialLocalOnly = true }
        rawTranscript = text
    }

    func loadEditor(documentID: UUID, original: String, output: String, localOnly: Bool) {
        currentDocumentID = documentID
        rawTranscriptDocumentID = documentID
        rawTranscriptConfidentialLocalOnly = localOnly
        rawTranscript = original
        result = output
    }
    @Published public var result = ""
    @Published public var errorMessage: String?
    @Published public var notice = ""
    @Published public var settingsPresented = false
    @Published public var onboardingPresented = false
    @Published public var retryingDocumentID: UUID?
    @Published public var hotkeyReady = false
    @Published public var mode: DictationMode = .natural
    @Published public var dictionary = AppPreferences.string("dictionary") ?? "" {
        didSet { if !isFixture { UserDefaults.standard.set(dictionary, forKey: "dictionary") } }
    }
    @Published public var envPath = AppPreferences.string("groqEnvPath") ?? "" {
        didSet { if !isFixture { UserDefaults.standard.set(envPath, forKey: "groqEnvPath") } }
    }
    @Published public var autoInsert = AppPreferences.object("autoInsert") as? Bool ?? true {
        didSet { if !isFixture { UserDefaults.standard.set(autoInsert, forKey: "autoInsert") } }
    }

    public let qwen3ModelManager: Qwen3ModelManager
    @Published var isQwen3SelectedModelInstalled = false
    @Published public var qwen3ModelPreset: Qwen3ModelPreset {
        didSet {
            if !isFixture { UserDefaults.standard.set(qwen3ModelPreset.rawValue, forKey: "qwen3ModelPreset") }
            isQwen3SelectedModelInstalled = false
            Task { await settings.refreshQwen3Status() }
        }
    }
    @Published public var ollamaBaseURL: String {
        didSet {
            if !isFixture { UserDefaults.standard.set(ollamaBaseURL, forKey: "ollamaBaseURL") }
            settings.ollamaTags = []
            settings.ollamaStatusMessage = ""
        }
    }
    @Published public var ollamaModelName: String {
        didSet { if !isFixture { UserDefaults.standard.set(ollamaModelName, forKey: "ollamaModelName") } }
    }
    @Published public var ollamaAllowNonLoopback: Bool {
        didSet {
            if !isFixture { UserDefaults.standard.set(ollamaAllowNonLoopback, forKey: "ollamaAllowNonLoopback") }
            syncOllamaPolicy()
        }
    }
    @Published public var confidentialLocalOnly: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(confidentialLocalOnly, forKey: "confidentialLocalOnly")
            }
            syncOllamaPolicy()
            let effective = isEffectiveLocalOnly
            Task { await dictationSession.setConfidentialLocalOnly(effective) }
            syncEditMonitorConsent()
            if confidentialLocalOnly {
                enforceLocalOnlyMidSessionIfNeeded()
            }
        }
    }
    @Published public var selectedSTTProvider: STTProviderID {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(selectedSTTProvider.rawValue, forKey: "selectedSTTProvider")
            }
            syncOllamaPolicy()
            let effective = isEffectiveLocalOnly
            Task { await dictationSession.setConfidentialLocalOnly(effective) }
            syncEditMonitorConsent()
            if selectedSTTProvider.isLocalProvider {
                enforceLocalOnlyMidSessionIfNeeded()
            }
        }
    }
    @Published public var selectedLLMProvider: LLMProviderID {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(selectedLLMProvider.rawValue, forKey: "selectedLLMProvider")
            }
        }
    }
    @Published public var fnHoldOptIn: Bool {
        didSet {
            persistShortcutPreferences()
            syncHotkeyMode()
        }
    }
    @Published public var doubleTapOptIn: Bool {
        didSet {
            if doubleTapOptIn && handsFreeOptIn {
                handsFreeOptIn = false
            }
            persistShortcutPreferences()
            syncHotkeyMode()
        }
    }
    @Published public var handsFreeOptIn: Bool {
        didSet {
            if handsFreeOptIn && doubleTapOptIn {
                doubleTapOptIn = false
            }
            persistShortcutPreferences()
            syncHotkeyMode()
        }
    }
    @Published public var idleHUDVisible: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(idleHUDVisible, forKey: "idleHUDVisible")
            }
            if phase == .idle {
                hudPanel.update(idleHUDVisible ? .idleOptInPill : .hidden)
            }
        }
    }
    @Published public var wantsPartialHUDTranscript: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(wantsPartialHUDTranscript, forKey: "wantsPartialHUDTranscript")
            }
        }
    }
    @Published public var preferredMicUID: String {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(preferredMicUID, forKey: "preferredMicUID")
            }
        }
    }
    @Published public var preferBuiltInMicOverBluetooth: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(preferBuiltInMicOverBluetooth, forKey: "preferBuiltInMicOverBluetooth")
            }
        }
    }
    @Published public var audioDuckingEnabled: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(audioDuckingEnabled, forKey: "duckSystemAudioDuringDictation")
            }
            if !audioDuckingEnabled, systemAudioController.isDucked {
                _ = systemAudioController.restore(reason: .disabledByUser)
            }
        }
    }
    @Published public var lanShareEnabled: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(lanShareEnabled, forKey: "lanShareEnabled")
            }
        }
    }
    @Published public var clipboardRestoreDelayMs: Int {
        didSet {
            let clamped = min(1000, max(50, clipboardRestoreDelayMs))
            if clipboardRestoreDelayMs != clamped {
                clipboardRestoreDelayMs = clamped
                return
            }
            textInserter.clipboardRestoreDelayMs = clamped
            if !isFixture {
                UserDefaults.standard.set(clamped, forKey: "clipboardRestoreDelayMs")
            }
        }
    }

    @Published public private(set) var availableMicrophones: [AudioInputDevice] = []
    @Published public private(set) var lastCommittedText = ""
    @Published public private(set) var lastOperationID: UUID?
    @Published public private(set) var pendingRecoveryReceipt: RecoveryWAVReceipt?
    @Published public private(set) var pendingRecoveryRecord: RecoveryRetryRecord?
    @Published public private(set) var lastInsertionUndoRecord: VerifiedInsertionRecord?
    @Published public private(set) var undoInsertionExpiresAt: Date?
    @Published public private(set) var providerHealthStatuses: [STTProviderID: String] = [:]
    public var undoWindowSeconds: Double = 5.0

    public let library: WorkspaceStore
    public let recoveryStore: RecoveryAudioStore
    public let dictationSession = DictationSession()
    public let sttHealthRegistry = STTProviderHealthRegistry()
    public let credentialStore: any CredentialStore
    public let axWorker: any AXInsertionBackend
    public let dictationAudioEngine: DictationAudioEngine
    public let systemAudioController: SystemAudioController
    public private(set) var textInserter: TextInsertionCoordinator!
    public private(set) var editMonitor: EditMonitor!
    public let hotkeyEngine: HybridHotkeyEngine
    public let hudPanel = DictationHUDPanelController()
    public let resultPopup = ResultPopupPanelController()
    public let permissionsMonitor: PermissionsMonitor
    public let isFixture: Bool
    public let codex: CodexConfiguration

    lazy var studio = StudioModel(app: self)
    lazy var settings = SettingsController(app: self)
    public var previousTarget: AXTargetSnapshot?
    @Published public var requestedPage: String?
    @Published public var inputPolicy = InputPolicy(rawValue: AppPreferences.string("inputPolicy") ?? "") ?? .accessibility {
        didSet { if !isFixture { UserDefaults.standard.set(inputPolicy.rawValue, forKey: "inputPolicy") } }
    }
    @Published public var shortcutKey: Int {
        didSet {
            persistShortcutPreferences()
            installHotkey()
        }
    }
    @Published public var shortcutModifiers: Int {
        didSet {
            persistShortcutPreferences()
            installHotkey()
        }
    }
    public var currentDocumentID: UUID?
    @Published public var localRecognition: Bool {
        didSet {
            if !isFixture { UserDefaults.standard.set(localRecognition, forKey: "localRecognition") }
            syncOllamaPolicy()
            let effective = isEffectiveLocalOnly
            Task { await dictationSession.setConfidentialLocalOnly(effective) }
            syncEditMonitorConsent()
            if localRecognition {
                if !confidentialLocalOnly {
                    confidentialLocalOnly = true
                } else {
                    enforceLocalOnlyMidSessionIfNeeded()
                }
            }
        }
    }
    @Published public var inputLanguage = AppPreferences.string("inputLanguage") ?? "ko" {
        didSet { if !isFixture { UserDefaults.standard.set(inputLanguage, forKey: "inputLanguage") } }
    }
    @Published public var deepgramLanguageMode: String {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(deepgramLanguageMode, forKey: "deepgramLanguageMode")
            }
        }
    }
    @Published public var sttFallbackEnabled: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(sttFallbackEnabled, forKey: "sttFallbackEnabled")
            }
        }
    }
    @Published public var allowedCrossVendorFallbacks: Set<STTProviderID> {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(allowedCrossVendorFallbacks.map(\.rawValue).sorted(), forKey: "allowedCrossVendorFallbacks")
            }
        }
    }
    @Published public var llmPolishTimeoutMs: Int {
        didSet {
            let clamped = min(2_200, max(100, llmPolishTimeoutMs))
            if llmPolishTimeoutMs != clamped {
                llmPolishTimeoutMs = clamped
                return
            }
            if !isFixture {
                UserDefaults.standard.set(clamped, forKey: "llmPolishTimeoutMs")
            }
        }
    }
    @Published public var axCursorContextEnabled: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(axCursorContextEnabled, forKey: "axCursorContextEnabled")
            }
            if !axCursorContextEnabled {
                activeAppContext = nil
                for entry in activeAXContextGates.values {
                    entry.gate.block()
                }
                updateHUDContextIndicatorIfRecording(sending: false)
            }
        }
    }
    @Published public var editMonitorCandidateLearningEnabled: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(editMonitorCandidateLearningEnabled, forKey: "editMonitorCandidateLearningEnabled")
            }
            syncEditMonitorConsent()
            if !editMonitorCandidateLearningEnabled {
                editMonitor?.cancel()
            }
        }
    }
    @Published public var axCursorContextAllowedBundleIDs: Set<String> {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(Array(axCursorContextAllowedBundleIDs).sorted(), forKey: "axCursorContextAllowedBundleIDs")
            }
            syncEditMonitorConsent()
            for entry in activeAXContextGates.values {
                guard let bundle = entry.bundleID,
                      axCursorContextAllowedBundleIDs.contains(bundle) else {
                    entry.gate.block()
                    continue
                }
            }
            if let currentAX = activeAppContext {
                let stillAllowed = ProtectedAppRegistry.allowsSurroundingContextRead(
                    bundleIdentifier: currentAX.bundleIdentifier,
                    optInBundleIDs: axCursorContextAllowedBundleIDs,
                    confidentialLocalOnly: currentSessionConfidentialLocalOnly(),
                    secureEventInputEnabled: false
                )
                if !stillAllowed {
                    activeAppContext = nil
                    updateHUDContextIndicatorIfRecording(sending: false)
                }
            }
        }
    }
    @Published public var recentDictationContextEnabled: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(recentDictationContextEnabled, forKey: "recentDictationContextEnabled")
            }
        }
    }
    @Published public var maskKoreanRRNBeforeCloudLLM: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(maskKoreanRRNBeforeCloudLLM, forKey: "maskKoreanRRNBeforeCloudLLM")
            }
        }
    }
    @Published public var deleteTransientRecoveryWavOnSuccess: Bool {
        didSet {
            if !isFixture {
                UserDefaults.standard.set(deleteTransientRecoveryWavOnSuccess, forKey: "deleteTransientRecoveryWavOnSuccess")
            }
        }
    }
    @Published public var recoveryWavCrashTTLHours: Int {
        didSet {
            let clamped = min(168, max(1, recoveryWavCrashTTLHours))
            if recoveryWavCrashTTLHours != clamped {
                recoveryWavCrashTTLHours = clamped
                return
            }
            if !isFixture {
                UserDefaults.standard.set(clamped, forKey: "recoveryWavCrashTTLHours")
            }
        }
    }

    private struct ScopedActiveAppContext {
        let operationID: UUID
        let bundleIdentifier: String?
        let snapshot: ActiveAppContextSnapshot
    }

    private let environment: AppModelEnvironment
    private let idempotentGuard = IdempotentCommitGuard()
    private let deviceWatcher = AudioDeviceWatcher()
    private let localStatsDeviceID: UUID
    private var libraryObservation: AnyCancellable?
    private var shortcutSnapshot: [UUID: Int] = [:]
    private var previousTargetSequence = 0
    private var customInstruction: String?
    private var activeVoiceCommand: VoiceCommand?
    private var activeVoiceCommandSelectedText: String?
    private var preCapturedCommandTarget: AXTargetSnapshot?
    private var undoExpiryTask: Task<Void, Never>?
    private var activeToken: DictationSessionToken?
    private var sessionEpoch: UInt64 = 0
    private var activeTarget: AXTargetSnapshot?
    private var activeAppContext: ScopedActiveAppContext?
    // Unlike a batch request, a stream can keep sending queued audio after startStream returns.
    private var streamGate: CloudEgressGate? {
        didSet { oldValue?.block() }
    }
    private var activeStreamSession: (any STTStreamingSession)? {
        didSet { if activeStreamSession == nil { streamGate = nil } }
    }
    private var streamEventsTask: Task<Void, Never>?
    private var operationTask: Task<Void, Never>?
    private var activeRetryTask: Task<Bool, Never>?
    private var deadlineTask: Task<Void, Never>?
    private struct StreamingFinalWaiter {
        let epoch: UInt64
        let operationID: UUID
        let continuation: CheckedContinuation<String?, Never>
    }

    private var streamingFinalWaiter: StreamingFinalWaiter?
    private var confirmedStreamFinalText: String?
    private var streamFinalSegments: [String] = []
    private var streamTerminatedWithoutFinalization = false
    private var audioChunkContinuation: AsyncStream<Data>.Continuation?
    private var audioChunkPumpTask: Task<Void, Never>?
    private var activeCloudAudioGate: OSAllocatedUnfairLock<Bool>?
    private var activeCloudEgressGates: [UUID: CloudEgressGate] = [:]
    private var activeAXContextGates: [UUID: (gate: CloudEgressGate, bundleID: String?)] = [:]
    private let ollamaRequiresLoopback = OSAllocatedUnfairLock(initialState: true)
    private var activeSessionConfidentialLocalOnly = false {
        didSet { syncOllamaPolicy() }
    }
    private var activeActualSTTProvider: STTProviderID = .livekitDeepgram
    private var sttFinalReceivedAt: ContinuousClock.Instant?
    private var stopTimeInsertionRejection: FallbackReason?
    private var elapsedTimerTask: Task<Void, Never>?
    private var recordingStartDate: Date?
    private var activeMode: DictationMode = .natural
    private var shouldInsert = false
    private var bootCompleted = false
    private var isInitializingProperties = true

    public convenience init() {
        self.init(environment: .live)
    }

    public init(environment: AppModelEnvironment, qwen3ModelManager: Qwen3ModelManager? = nil) {
        self.qwen3ModelManager = qwen3ModelManager ?? Qwen3ModelManager(
            cacheDirectory: environment.dataDirectory.appendingPathComponent("Models/mlx-hub", isDirectory: true)
        )
        self.qwen3ModelPreset = environment.isFixture ? .qwen3ASR17B8Bit : AppPreferences.qwen3ModelPreset
        let defaults = OllamaLocalConfiguration()
        self.ollamaBaseURL = environment.isFixture ? defaults.baseURLString : (AppPreferences.string("ollamaBaseURL") ?? defaults.baseURLString)
        self.ollamaModelName = environment.isFixture ? defaults.modelName : (AppPreferences.string("ollamaModelName") ?? defaults.modelName)
        self.ollamaAllowNonLoopback = !environment.isFixture && AppPreferences.bool("ollamaAllowNonLoopback")
        self.environment = environment
        self.isFixture = environment.isFixture
        self.credentialStore = environment.credentialStore
        self.axWorker = environment.axBackend

        self.library = WorkspaceStore(
            directory: environment.dataDirectory,
            memoryOnly: environment.isFixture,
            seed: environment.isFixture ? FixtureData.workspace : WorkspaceState()
        )
        self.recoveryStore = RecoveryAudioStore(baseDirectory: environment.dataDirectory)
        self.dictationAudioEngine = DictationAudioEngine(recoveryStore: recoveryStore)
        self.systemAudioController = SystemAudioController(backend: environment.coreAudioHALBackend)
        self.permissionsMonitor = PermissionsMonitor(
            observeAppActivation: environment.observeSystemDevicesAndActivation,
            probe: environment.permissionProbe
        )

        let storedLocalOnly = !environment.isFixture && (AppPreferences.bool("confidentialLocalOnly") || AppPreferences.bool("localRecognition"))
        self.confidentialLocalOnly = storedLocalOnly
        self.localRecognition = !environment.isFixture && AppPreferences.bool("localRecognition")
        self.selectedSTTProvider = environment.isFixture ? .livekitDeepgram : STTProviderID(rawValue: AppPreferences.string("selectedSTTProvider") ?? "") ?? .livekitDeepgram
        self.selectedLLMProvider = environment.isFixture ? .livekitGemma4 : LLMProviderID(rawValue: AppPreferences.string("selectedLLMProvider") ?? "") ?? .livekitGemma4
        let shortcutPrefs = ShortcutPreferencesStore.load(directory: environment.dataDirectory, isFixture: environment.isFixture)
        self.shortcutKey = shortcutPrefs.shortcutKey
        self.shortcutModifiers = shortcutPrefs.shortcutModifiers
        self.fnHoldOptIn = shortcutPrefs.fnHoldOptIn
        self.doubleTapOptIn = shortcutPrefs.doubleTapOptIn
        self.handsFreeOptIn = shortcutPrefs.handsFreeOptIn && !shortcutPrefs.doubleTapOptIn
        self.idleHUDVisible = !environment.isFixture && AppPreferences.bool("idleHUDVisible")
        self.wantsPartialHUDTranscript = environment.isFixture ? true : (AppPreferences.object("wantsPartialHUDTranscript") as? Bool ?? true)
        self.preferredMicUID = environment.isFixture ? "" : (AppPreferences.string("preferredMicUID") ?? "")
        self.preferBuiltInMicOverBluetooth = environment.isFixture ? true : (AppPreferences.object("preferBuiltInMicOverBluetooth") as? Bool ?? true)
        self.audioDuckingEnabled = !environment.isFixture && AppPreferences.bool("duckSystemAudioDuringDictation")
        self.lanShareEnabled = !environment.isFixture && AppPreferences.bool("lanShareEnabled")
        self.clipboardRestoreDelayMs = environment.clipboardRestoreDelayMs
        self.deepgramLanguageMode = environment.isFixture ? "multi" : (AppPreferences.string("deepgramLanguageMode") ?? "multi")
        self.sttFallbackEnabled = environment.isFixture ? true : (AppPreferences.object("sttFallbackEnabled") as? Bool ?? true)
        let storedCross = environment.isFixture ? [] : ((AppPreferences.object("allowedCrossVendorFallbacks") as? [String]) ?? [])
        self.allowedCrossVendorFallbacks = Set(storedCross.compactMap(STTProviderID.init(rawValue:)))
        let rawPolishTimeout = environment.isFixture ? 2200 : (AppPreferences.object("llmPolishTimeoutMs") as? Int ?? 2200)
        self.llmPolishTimeoutMs = min(2_200, max(100, rawPolishTimeout))
        self.axCursorContextEnabled = !environment.isFixture && AppPreferences.bool("axCursorContextEnabled")
        self.editMonitorCandidateLearningEnabled = !environment.isFixture && AppPreferences.bool("editMonitorCandidateLearningEnabled")
        let storedAXBundles = environment.isFixture ? [] : ((AppPreferences.object("axCursorContextAllowedBundleIDs") as? [String]) ?? [])
        self.axCursorContextAllowedBundleIDs = Set(storedAXBundles)
        self.recentDictationContextEnabled = !environment.isFixture && AppPreferences.bool("recentDictationContextEnabled")
        self.maskKoreanRRNBeforeCloudLLM = !environment.isFixture && AppPreferences.bool("maskKoreanRRNBeforeCloudLLM")
        self.deleteTransientRecoveryWavOnSuccess = environment.isFixture ? true : (AppPreferences.object("deleteTransientRecoveryWavOnSuccess") as? Bool ?? true)
        let rawTTL = environment.isFixture ? 24 : (AppPreferences.object("recoveryWavCrashTTLHours") as? Int ?? 24)
        self.recoveryWavCrashTTLHours = min(168, max(1, rawTTL))
        if environment.isFixture {
            self.localStatsDeviceID = UUID()
        } else if let existingID = AppPreferences.string("localStatsDeviceID").flatMap(UUID.init(uuidString:)) {
            self.localStatsDeviceID = existingID
        } else {
            let freshID = UUID()
            UserDefaults.standard.set(freshID.uuidString, forKey: "localStatsDeviceID")
            self.localStatsDeviceID = freshID
        }

        let carbonBackend = environment.carbonBackend?() ?? LiveCarbonHotKeyBackend()
        let controller = HotkeyController(backend: carbonBackend)
        let initialHotkeyMode: HotkeyMode = shortcutPrefs.handsFreeOptIn
            ? .handsFreeToggleOptIn
            : (shortcutPrefs.doubleTapOptIn ? .doubleTapOptIn : (shortcutPrefs.fnHoldOptIn ? .carbonPlusFnHold : .carbonChordOnly))
        self.hotkeyEngine = HybridHotkeyEngine(
            carbonController: controller,
            tapFactory: environment.eventTapFactory,
            hidFactory: environment.externalHIDFactory,
            mode: initialHotkeyMode,
            fnTriggerEnabled: shortcutPrefs.fnHoldOptIn
        )

        let tempPasteFactory = LivePasteboardSessionFactory()
        self.textInserter = TextInsertionCoordinator(
            axBackend: environment.axBackend,
            pasteboardFactory: tempPasteFactory,
            keyPoster: environment.keyPoster,
            keyCodeResolver: environment.keyCodeResolver,
            permissions: environment.insertionPermissions,
            clipboardRestoreDelayMs: environment.clipboardRestoreDelayMs
        )

        self.codex = CodexConfiguration(
            executable: Bundle.main.object(forInfoDictionaryKey: "VoiceDraftCodexExecutable") as? String
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/codex").path,
            home: Bundle.main.object(forInfoDictionaryKey: "VoiceDraftCodexHome") as? String
                ?? ProcessInfo.processInfo.environment["CODEX_HOME"]
                ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex").path
        )

        let resolvedPasteFactory: any PasteboardSessionFactory
        if let factoryBuilder = environment.pasteboardFactory {
            resolvedPasteFactory = factoryBuilder(self.studio.clipboard)
        } else {
            resolvedPasteFactory = LivePasteboardSessionFactory { [weak self] changeCount in
                self?.studio.clipboard.markOwnChange(changeCount)
            }
        }
        self.textInserter = TextInsertionCoordinator(
            axBackend: environment.axBackend,
            pasteboardFactory: resolvedPasteFactory,
            keyPoster: environment.keyPoster,
            keyCodeResolver: environment.keyCodeResolver,
            permissions: environment.insertionPermissions,
            clipboardRestoreDelayMs: environment.clipboardRestoreDelayMs
        )
        let editBackend = environment.axEditObservationBackend
            ?? (environment.axBackend as? any AXEditObservationBackend)
            ?? NoOpAXEditObservationBackend()
        self.editMonitor = EditMonitor(
            backend: editBackend,
            windowSeconds: environment.editMonitorWindowSeconds,
            pollIntervalMs: environment.editMonitorPollIntervalMs,
            nowHostNs: environment.editMonitorNowHostNs,
            sleepNanoseconds: environment.editMonitorSleepNanoseconds,
            consentProvider: { [weak self] in
                guard let self else {
                    return EditMonitorConsentSnapshot(enabled: false, confidentialLocalOnly: true, allowedBundleIDs: [])
                }
                return EditMonitorConsentSnapshot(
                    enabled: self.editMonitorCandidateLearningEnabled,
                    confidentialLocalOnly: self.isEffectiveLocalOnly,
                    allowedBundleIDs: self.axCursorContextAllowedBundleIDs
                )
            }
        ) { [weak self] opID, appBundleID, evaluation in
            guard let self else { return }
            _ = self.recordEditMonitorCandidateIfConsented(
                operationID: opID,
                appBundleID: appBundleID,
                evaluation: evaluation
            )
        }

        self.isInitializingProperties = false
        syncOllamaPolicy()
        if !isFixture { Task { [weak self] in await self?.settings.refreshQwen3Status() } }
        self.hudPanel.suppressWindowPresentation = !environment.presentFloatingPanels
        self.resultPopup.suppressWindowPresentation = !environment.presentFloatingPanels
        wireHUDAndResultPopupCallbacks()

        if !isFixture, library.loadError == nil, !FileManager.default.fileExists(atPath: library.file.path) {
            do { try library.update { $0.commands = FixtureData.workspace.commands } }
            catch { errorMessage = ErrorSanitizer.userMessage(for: error) }
        }
        if !isFixture, !dictionary.isEmpty, !UserDefaults.standard.bool(forKey: "dictionaryMigrated") {
            do {
                let terms = dictionary.split(whereSeparator: { $0 == "," || $0.isNewline })
                    .map { String($0).trimmingCharacters(in: .whitespaces) }
                    .filter { !$0.isEmpty }
                try library.update { state in
                    for term in terms where !state.terms.contains(where: { $0.term == term }) {
                        state.terms.append(DictionaryTerm(term: term))
                    }
                }
                UserDefaults.standard.set(true, forKey: "dictionaryMigrated")
            } catch { errorMessage = ErrorSanitizer.userMessage(for: error) }
        }
        if isFixture {
            let arguments = ProcessInfo.processInfo.arguments
            if let fixtureIndex = arguments.firstIndex(of: "--qa-state"), arguments.indices.contains(fixtureIndex + 1) {
                let state = arguments[fixtureIndex + 1]
                rawTranscript = "내일 오후 세 시까지 계약서 초안을 검토해 주세요. 금액은 삼백만 원입니다."
                result = "내일 오후 3시까지 계약서 초안을 검토해 주세요.\n금액은 300만 원입니다."
                notice = "화면 검수용 예시 · 실제 API 호출 없음"
                if state == "processing" { phase = .polishing; result = "" }
                if state == "error" {
                    result = ""
                    errorMessage = "문장 다듬기에 실패했습니다. 전사 원문을 복사하거나 다듬기만 다시 시도할 수 있습니다."
                }
            }
        }
    }

    // MARK: - Derived State

    public var busy: Bool {
        phase != .idle && phase != .resultPopup
    }

    public var hasPendingAudio: Bool {
        canRecoverLatestAudio || (isFixture && errorMessage != nil)
    }

    public var canRecoverLatestAudio: Bool {
        guard let receipt = pendingRecoveryReceipt,
              FileManager.default.fileExists(atPath: receipt.url.path) else {
            return false
        }
        let diskRecord = (try? recoveryStore.loadRetryRecords(now: .distantPast))?
            .first(where: { $0.operationID == receipt.operationID })
        let record = (pendingRecoveryRecord?.operationID == receipt.operationID ? pendingRecoveryRecord : nil)
            ?? diskRecord
        if let record, record.ttlExpiresAt <= Date() {
            return false
        }
        if let docID = record?.documentID
            ?? library.state.documents.first(where: { $0.lastOperationID == receipt.operationID })?.id {
            if library.state.deleted[docID] != nil {
                return false
            }
            if let doc = library.state.documents.first(where: { $0.id == docID }),
               doc.status == .completed {
                return false
            }
        }
        return true
    }

    public var canUndoLastInsertion: Bool {
        guard let record = lastInsertionUndoRecord,
              record.tier == .axDirect,
              record.operationID == lastOperationID,
              let expiresAt = undoInsertionExpiresAt else {
            return false
        }
        return Date() < expiresAt
    }

    public func registerUndoableInsertion(_ record: VerifiedInsertionRecord?) {
        undoExpiryTask?.cancel()
        undoExpiryTask = nil
        guard let record, record.tier == .axDirect else {
            lastInsertionUndoRecord = nil
            undoInsertionExpiresAt = nil
            return
        }
        lastInsertionUndoRecord = record
        lastOperationID = record.operationID
        let window = max(0.05, undoWindowSeconds)
        undoInsertionExpiresAt = Date().addingTimeInterval(window)
        let targetOpID = record.operationID
        undoExpiryTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(window))
            guard let self,
                  !Task.isCancelled,
                  self.lastInsertionUndoRecord?.operationID == targetOpID else {
                return
            }
            self.lastInsertionUndoRecord = nil
            self.undoInsertionExpiresAt = nil
            self.undoExpiryTask = nil
        }
    }

    public var isEffectiveLocalOnly: Bool {
        confidentialLocalOnly || localRecognition || selectedSTTProvider.isLocalProvider
    }

    var isSecureInputEnabled: Bool {
        environment.insertionPermissions.isSecureInputEnabled()
    }

    // AppKit's segmented picker can invoke its setter during the SwiftUI update pass.
    var modeBinding: Binding<DictationMode> {
        Binding(get: { self.mode }, set: { value in
            Task { @MainActor in
                if self.mode != value { self.mode = value }
            }
        })
    }

    var localOnlyBinding: Binding<Bool> {
        Binding(get: { self.isEffectiveLocalOnly }, set: { enabled in
            self.confidentialLocalOnly = enabled
            self.localRecognition = enabled
            if !enabled && self.selectedSTTProvider.isLocalProvider {
                self.selectedSTTProvider = .livekitDeepgram
            }
        })
    }

    private var localSTTProvider: STTProviderID {
        if selectedSTTProvider.isLocalProvider { return selectedSTTProvider }
        return isQwen3SelectedModelInstalled ? .qwen3LocalMLX : .appleOnDevice
    }

    public var effectiveSTTProvider: STTProviderID {
        isEffectiveLocalOnly ? localSTTProvider : selectedSTTProvider
    }

    var isValidLoopbackOllamaConfigured: Bool {
        (try? OllamaEndpointValidator.validateBaseURL(ollamaBaseURL, requireLoopback: true)) != nil
    }

    var canUseLocalOllama: Bool {
        !isFixture && selectedLLMProvider == .ollamaLocal && isValidLoopbackOllamaConfigured
            && OllamaEndpointValidator.isLocalModelName(ollamaModelName)
    }

    public var effectiveLLMProvider: LLMProviderID {
        if mode == .verbatim { return .none }
        if isEffectiveLocalOnly { return canUseLocalOllama ? .ollamaLocal : .localOnlyRaw }
        return selectedLLMProvider
    }

    public var effectiveHotkeyMode: HotkeyMode {
        if handsFreeOptIn { return .handsFreeToggleOptIn }
        if doubleTapOptIn { return .doubleTapOptIn }
        if fnHoldOptIn { return .carbonPlusFnHold }
        return .carbonChordOnly
    }

    private func syncHotkeyMode() {
        guard !isInitializingProperties && !isFixture else { return }
        hotkeyEngine.setMode(effectiveHotkeyMode, toggleBehavior: false, fnTriggerEnabled: fnHoldOptIn)
    }

    private func persistShortcutPreferences() {
        guard !isInitializingProperties else { return }
        ShortcutPreferencesStore.save(
            ShortcutPreferences(
                shortcutKey: shortcutKey,
                shortcutModifiers: shortcutModifiers,
                fnHoldOptIn: fnHoldOptIn,
                doubleTapOptIn: doubleTapOptIn,
                handsFreeOptIn: handsFreeOptIn
            ),
            directory: environment.dataDirectory,
            isFixture: isFixture
        )
    }

    func currentSessionConfidentialLocalOnly() -> Bool {
        activeSessionConfidentialLocalOnly || isEffectiveLocalOnly
    }

    private func clearEphemeralAXContext() {
        activeAppContext = nil
        activeTarget = nil
        for entry in activeAXContextGates.values {
            entry.gate.block()
        }
    }

    private func updateHUDContextIndicatorIfRecording(sending: Bool) {
        guard phase == .recording,
              case .recording(let opID, let elapsed, let partial, let interim, let wantsPartial, _, _) = hudPanel.viewModel.state else {
            return
        }
        hudPanel.update(
            .recording(
                operationID: opID,
                elapsedSeconds: elapsed,
                partialText: partial,
                interimSupported: interim,
                wantsPartialSubtitle: wantsPartial,
                confidentialLocalOnly: currentSessionConfidentialLocalOnly(),
                sendingAXContext: sending
            ),
            targetWindowFrame: activeTarget?.windowFrame
        )
    }

    @discardableResult
    func recordEditMonitorCandidateIfConsented(
        operationID: UUID,
        appBundleID: String,
        evaluation: EditMonitorEvaluation,
        ancestorChain: [AXNodeMetadata] = []
    ) -> DictionaryCandidate? {
        guard !isFixture,
              editMonitorCandidateLearningEnabled,
              !isEffectiveLocalOnly,
              !currentSessionConfidentialLocalOnly(),
              evaluation.allGuardsPassed,
              ProtectedAppRegistry.allowsSurroundingContextRead(
                  bundleIdentifier: appBundleID,
                  optInBundleIDs: axCursorContextAllowedBundleIDs,
                  confidentialLocalOnly: isEffectiveLocalOnly,
                  secureEventInputEnabled: false,
                  ancestorChain: ancestorChain
              ) else {
            return nil
        }
        return try? library.recordEditMonitorCandidate(
            operationID: operationID,
            appBundleID: appBundleID,
            rawSpan: evaluation.rawSpan,
            polishedSpan: evaluation.polishedSpan,
            replacement: evaluation.replacement,
            guardPassedMask: evaluation.guardMask.rawValue
        )
    }

    private func syncEditMonitorConsent() {
        guard !isInitializingProperties else { return }
        editMonitor?.updateConsent(
            enabled: editMonitorCandidateLearningEnabled,
            confidentialLocalOnly: isEffectiveLocalOnly,
            allowedBundleIDs: axCursorContextAllowedBundleIDs
        )
    }

    // Protect both stores before starting work. A failed write must not downgrade a later retry.
    func requireLocalOnly(documentID: UUID?, record: RecoveryRetryRecord? = nil) throws {
        var failure: Error?
        let document = library.state.documents.first { $0.id == documentID }
        if let document {
            do { try library.requireLocalOnly(document.id) } catch { failure = error }
        }
        if var locked = record ?? document.flatMap({ recoveryRecord(for: $0) }) {
            locked.confidentialLocalOnly = true
            if STTProviderID(rawValue: locked.providerID)?.isLocalProvider != true {
                locked.providerID = document.flatMap { STTProviderID(rawValue: $0.sttProvider) }
                    .flatMap { $0.isLocalProvider ? $0.rawValue : nil } ?? localSTTProvider.rawValue
            }
            if pendingRecoveryReceipt?.operationID == locked.operationID { pendingRecoveryRecord = locked }
            try recoveryStore.saveRetryRecord(locked)
        }
        if let failure { throw failure }
    }

    private func enforceLocalOnlyMidSessionIfNeeded() {
        guard !isInitializingProperties, isEffectiveLocalOnly else { return }
        streamGate?.block()
        for gate in activeCloudEgressGates.values {
            gate.block()
        }
        for entry in activeAXContextGates.values {
            entry.gate.block()
        }
        editMonitor?.cancel()
        if studio.busy {
            studio.enforceLocalOnly()
            if !busy { return }
        }
        guard phase != .idle && phase != .resultPopup || activeToken != nil || retryingDocumentID != nil else {
            return
        }
        activeSessionConfidentialLocalOnly = true
        activeActualSTTProvider = localSTTProvider
        activeCloudAudioGate?.withLock { $0 = false }
        activeCloudAudioGate = nil
        abortAudioChunkPipeline()
        Task { await dictationSession.setConfidentialLocalOnly(true) }

        let streamToCancel = activeStreamSession
        activeStreamSession = nil
        streamEventsTask?.cancel()
        streamEventsTask = nil
        confirmedStreamFinalText = nil
        streamFinalSegments = []
        streamTerminatedWithoutFinalization = true
        activeAppContext = nil

        do {
            if let retryingDocumentID {
                try requireLocalOnly(documentID: retryingDocumentID)
            } else {
                rawTranscriptConfidentialLocalOnly = true
                let record = pendingRecoveryRecord.flatMap { record in
                    record.operationID == activeToken?.operationID || phase == .batchRecovering ? record : nil
                }
                try requireLocalOnly(documentID: currentDocumentID, record: record)
            }
        } catch {
            errorMessage = ErrorSanitizer.userMessage(for: error)
        }

        if phase == .recording,
           case .recording(let opID, let elapsed, _, let interim, let wantsPartial, _, _) = hudPanel.viewModel.state {
            hudPanel.update(
                .recording(
                    operationID: opID,
                    elapsedSeconds: elapsed,
                    partialText: "",
                    interimSupported: interim,
                    wantsPartialSubtitle: wantsPartial,
                    confidentialLocalOnly: true,
                    sendingAXContext: false
                ),
                targetWindowFrame: activeTarget?.windowFrame
            )
        }

        if let waiter = streamingFinalWaiter {
            streamingFinalWaiter = nil
            waiter.continuation.resume(returning: nil)
        }
        if let streamToCancel {
            Task { await streamToCancel.cancel() }
        }
    }

    func withCloudRequestGuards<T>(
        hasAXContext: Bool = false,
        axOperationID: UUID? = nil,
        axBundleID: String? = nil,
        _ body: () async throws -> T
    ) async rethrows -> T {
        let gateID = UUID()
        let cloudGate = CloudEgressGate(allowed: !currentSessionConfidentialLocalOnly())
        activeCloudEgressGates[gateID] = cloudGate

        let axGate: CloudEgressGate?
        let axCheck: (@Sendable () async -> Bool)?
        if hasAXContext {
            let initialChain = (activeTarget?.bundleIdentifier == axBundleID)
                ? (activeTarget?.ancestorChain ?? [])
                : []
            let initialAXAllowed = axCursorContextEnabled
                && !currentSessionConfidentialLocalOnly()
                && !environment.insertionPermissions.isSecureInputEnabled()
                && activeAppContext?.operationID == axOperationID
                && (activeAppContext?.snapshot.isSendingSurroundingContext ?? false)
                && ProtectedAppRegistry.allowsSurroundingContextRead(
                    bundleIdentifier: axBundleID,
                    optInBundleIDs: axCursorContextAllowedBundleIDs,
                    confidentialLocalOnly: false,
                    secureEventInputEnabled: false,
                    ancestorChain: initialChain
                )
            let gate = CloudEgressGate(allowed: initialAXAllowed)
            activeAXContextGates[gateID] = (gate: gate, bundleID: axBundleID)
            axGate = gate
            axCheck = { @MainActor [weak self, weak gate] in
                guard let self else {
                    gate?.block()
                    return false
                }
                guard let gate, gate.isAllowed else {
                    return false
                }
                guard self.axCursorContextEnabled,
                      !self.currentSessionConfidentialLocalOnly(),
                      !self.environment.insertionPermissions.isSecureInputEnabled(),
                      self.activeAppContext?.operationID == axOperationID,
                      let snapshot = self.activeAppContext?.snapshot,
                      snapshot.isSendingSurroundingContext else {
                    gate.block()
                    return false
                }
                let chain = (self.activeTarget?.bundleIdentifier == axBundleID)
                    ? (self.activeTarget?.ancestorChain ?? [])
                    : []
                let allowed = ProtectedAppRegistry.allowsSurroundingContextRead(
                    bundleIdentifier: axBundleID,
                    optInBundleIDs: self.axCursorContextAllowedBundleIDs,
                    confidentialLocalOnly: false,
                    secureEventInputEnabled: false,
                    ancestorChain: chain
                )
                if !allowed {
                    gate.block()
                }
                return allowed
            }
        } else {
            axGate = nil
            axCheck = nil
        }

        defer {
            activeCloudEgressGates.removeValue(forKey: gateID)
            activeAXContextGates.removeValue(forKey: gateID)
        }

        let guards = CloudRequestGuards(
            cloudGate: cloudGate,
            axContextGate: axGate,
            hasAXContext: hasAXContext,
            axContextAllowedCheck: axCheck
        )
        return try await CloudRequestPolicy.$current.withValue(guards) {
            try await body()
        }
    }

    func withCancellableCloudRequest<T: Sendable>(
        blockedError: any Error = LLMProviderError.localOnlyBlocked,
        _ body: @escaping @MainActor @Sendable () async throws -> T
    ) async throws -> T {
        try await withCloudRequestGuards {
            try await CloudRequestPolicy.runCancellableCloudOperation(blockedError: blockedError, body)
        }
    }

    // Ollama checks this synchronous policy again immediately before and after transport.
    private func syncOllamaPolicy() {
        let required = currentSessionConfidentialLocalOnly() || !ollamaAllowNonLoopback
        ollamaRequiresLoopback.withLock { $0 = required }
    }

    func makeOllamaClient(forceLoopback: Bool = false) -> OllamaLocalClient {
        let requireLoopback = forceLoopback || currentSessionConfidentialLocalOnly()
        return OllamaLocalClient(
            configuration: OllamaLocalConfiguration(
                baseURLString: ollamaBaseURL, modelName: ollamaModelName,
                allowNonLoopback: ollamaAllowNonLoopback && !requireLoopback
            ),
            requireLoopbackProvider: { [ollamaRequiresLoopback] in
                requireLoopback || ollamaRequiresLoopback.withLock { $0 }
            },
            networkAllowed: !isFixture,
            transport: environment.ollamaTransport
        )
    }

    private struct RawOnlyProvider: LLMProvider {
        let id = LLMProviderID.localOnlyRaw
        let supportsVision = false
        func polish(text: String, mode: DictationMode, context: DictationContext, style: String) async throws -> String {
            text
        }
        func generate(task: String, input: String, images: [URL]) async throws -> String {
            throw LLMProviderError.localOnlyBlocked
        }
    }

    func makeLLMProvider() -> any LLMProvider {
        guard !isFixture else { return RawOnlyProvider() }
        if selectedLLMProvider == .ollamaLocal { return makeOllamaClient() }
        if let factory = environment.llmProviderFactory {
            return factory(credentialStore)
        }
        if selectedLLMProvider == .codexCLI {
            return CodexPolisher(configuration: codex)
        }
        if let provider = environment.llmPostProcessorFactory(credentialStore) as? any LLMProvider {
            return provider
        }
        return LiveKitGemmaClient(credentialStore: credentialStore)
    }

    private var sttProviderFactory: @Sendable (STTProviderID) -> any STTProvider {
        let factory = environment.sttProviderFactory ?? AppModelEnvironment.defaultSTTProviderFactory(
            manager: qwen3ModelManager, preset: qwen3ModelPreset
        )
        return { [credentialStore, sttHealthRegistry, envPath] id in
            factory(id, credentialStore, sttHealthRegistry, envPath)
        }
    }

    private func currentSTTFallbackPolicy(effectiveLocalOnly: Bool) -> STTFallbackPolicy {
        if effectiveLocalOnly || selectedSTTProvider.isLocalProvider {
            return STTFallbackPolicy(
                primary: localSTTProvider,
                sameVendorFallback: nil,
                allowedCrossVendorFallbacks: [],
                confidentialLocalOnly: true
            )
        }
        let sameVendor: STTProviderID?
        switch selectedSTTProvider {
        case .livekitDeepgram:
            sameVendor = sttFallbackEnabled ? .livekitCartesia : nil
        case .livekitCartesia:
            sameVendor = sttFallbackEnabled ? .livekitDeepgram : nil
        case .elevenLabsScribe, .cartesiaDirect, .groqWhisperLegacy, .appleOnDevice, .qwen3LocalMLX:
            sameVendor = nil
        }
        return STTFallbackPolicy(
            primary: selectedSTTProvider,
            sameVendorFallback: sameVendor,
            allowedCrossVendorFallbacks: sttFallbackEnabled ? allowedCrossVendorFallbacks : [],
            confidentialLocalOnly: false
        )
    }

    private func effectiveSTTLanguage(for provider: any STTProvider) -> String {
        if provider.id == .livekitDeepgram {
            let trimmed = deepgramLanguageMode.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if trimmed == "custom" || trimmed == "input" {
                    return inputLanguage.isEmpty ? "multi" : inputLanguage
                }
                return trimmed
            }
        }
        return inputLanguage.isEmpty ? provider.capabilities.defaultLanguage : inputLanguage
    }

    public var resolvedMicrophoneRoute: ResolvedMicrophoneRoute {
        AudioRouteController.resolvePreferredInput(
            preferredMicUID: preferredMicUID,
            preferBuiltInOverBluetooth: preferBuiltInMicOverBluetooth,
            availableInputs: availableMicrophones,
            defaultOutput: systemAudioController.currentDefaultOutputDevice()
        )
    }

    public var effectiveMicrophoneUID: String? {
        resolvedMicrophoneRoute.uid
    }

    public var activeMicrophoneDisplayName: String {
        resolvedMicrophoneRoute.displayName
    }

    public var isAvoidingBluetoothHFP: Bool {
        resolvedMicrophoneRoute.avoidingBluetoothHFP
    }

    internal func setAvailableMicrophonesForTesting(_ devices: [AudioInputDevice]) {
        availableMicrophones = devices
    }

    public var hasAnyProviderError: Bool {
        !providerHealthStatuses.isEmpty
    }

    var effectiveLLMDisplayTitle: String {
        if effectiveLLMProvider == .ollamaLocal && !isValidLoopbackOllamaConfigured {
            return ollamaAllowNonLoopback ? "Ollama (외부 서버)" : "Ollama (주소 차단)"
        }
        return effectiveLLMProvider.displayTitle
    }

    public var menuStatusSummary: String {
        if isEffectiveLocalOnly {
            return "로컬 전용 (외부 전송 차단) · \(effectiveSTTProvider.menuDisplayName) · \(effectiveLLMProvider.displayTitle)"
        }
        return "\(effectiveSTTProvider.menuDisplayName) → \(effectiveLLMDisplayTitle)"
    }

    public var sanitizedMenuHealthSummary: String? {
        guard let first = providerHealthStatuses.sorted(by: { $0.key.rawValue < $1.key.rawValue }).first else {
            return nil
        }
        return "\(first.key.menuDisplayName): \(first.value)"
    }

    public var activePipelineNotice: String {
        if isEffectiveLocalOnly {
            return "로컬 전용 모드: 음성과 전사문은 이 Mac 밖으로 전송되지 않습니다."
        }
        if effectiveLLMProvider == .ollamaLocal {
            return "음성: \(effectiveSTTProvider.menuDisplayName) · 다듬기: \(effectiveLLMDisplayTitle)"
        }
        return "음성: \(effectiveSTTProvider.menuDisplayName) · 다듬기: \(effectiveLLMProvider.displayTitle) (ZDR 적용)"
    }

    public var status: String {
        if errorMessage != nil { return "문장을 완료하지 못했습니다" }
        switch phase {
        case .idle: return result.isEmpty ? "녹음할 준비가 되었어요" : "문장을 확인해 주세요"
        case .authorizing: return "마이크 권한을 확인하고 있어요"
        case .recording: return "듣고 있어요"
        case .transcribing: return "\(effectiveSTTProvider.menuDisplayName)로 전사하고 있어요"
        case .batchRecovering: return "로컬 복구 오디오로 다시 전사하고 있어요"
        case .polishing: return "문장을 다듬고 있어요"
        case .committing: return "결과를 입력하고 있어요"
        case .resultPopup: return "결과 창에서 직접 복사해 주세요"
        }
    }

    public var needsAsyncTeardown: Bool {
        studio.recordingID != nil
            || phase == .recording
            || phase == .transcribing
            || phase == .batchRecovering
            || phase == .polishing
            || phase == .committing
            || textInserter.hasActivePasteboardTransaction
            || systemAudioController.isDucked
    }

    // MARK: - Lifecycle

    public func bootstrapRuntime() {
        guard !bootCompleted, !isFixture else { return }
        bootCompleted = true
        _ = try? recoveryStore.sweepExpired(ttlHours: Double(recoveryWavCrashTTLHours))
        _ = try? library.pruneExpiredEditMonitorCandidates(ttlDays: 14)
        restorePendingRecoveryFromDisk()
        refreshMicrophones()
        if environment.observeSystemDevicesAndActivation {
            deviceWatcher.start { [weak self] in
                Task { @MainActor in
                    self?.refreshMicrophones()
                }
            }
        }
        hudPanel.prewarm()
        hudPanel.update(idleHUDVisible ? .idleOptInPill : .hidden)
        permissionsMonitor.refresh()
        installHotkey()
    }

    public func refreshMicrophones() {
        availableMicrophones = AudioInputDiscovery.listInputDevices()
    }

    public func restorePendingRecoveryFromDisk() {
        guard !isFixture,
              pendingRecoveryReceipt == nil,
              let record = (try? recoveryStore.loadRetryRecords())?.first else {
            return
        }
        pendingRecoveryRecord = record
        pendingRecoveryReceipt = record.receipt(in: recoveryStore.directory)
        if rawTranscript.isEmpty && result.isEmpty {
            currentDocumentID = record.documentID
        }
    }

    public func capturePreviousTarget(pid: pid_t, bundleIdentifier: String?, appName: String, sequence: Int) async {
        guard sequence >= previousTargetSequence else { return }
        previousTargetSequence = sequence
        if let snapshot = await axWorker.capture(
            pid: pid,
            bundleIdentifier: bundleIdentifier,
            appName: appName,
            confidentialLocalOnly: isEffectiveLocalOnly
        ), sequence == previousTargetSequence {
            previousTarget = snapshot
        }
    }

    public func setShortcutRecordingActive(_ active: Bool) {
        hotkeyEngine.setPaused(active)
    }

    // MARK: - Hotkeys

    public func installHotkey(commands selectedCommands: [VoiceCommand]? = nil) {
        guard !isFixture, phase == .idle else { return }

        let controller = hotkeyEngine.carbonController
        controller.mainKeyCode = UInt32(shortcutKey)
        controller.mainModifiers = UInt32(shortcutModifiers)
        controller.commands = [:]
        for command in selectedCommands ?? library.state.commands {
            guard let shortcut = command.shortcut, (1...9).contains(shortcut) else { continue }
            controller.commands[shortcut] = { [weak self] in
                guard let self, let current = self.library.state.commands.first(where: { $0.id == command.id }) else { return }
                self.studio.runCommand(current)
            }
        }
        controller.onTranslate = { [weak self] in
            self?.studio.runCommand(
                VoiceCommand(title: "선택 글 번역", instruction: "한국어는 영어로, 다른 언어는 한국어로 번역하세요. 번역문만 반환하세요."),
                voice: false
            )
        }
        controller.onClipboard = { [weak self] in
            self?.requestedPage = "clipboard"
            NSApp.activate(ignoringOtherApps: true)
        }
        controller.onAssistant = { [weak self] in
            guard let self else { return }
            Task { @MainActor in
                self.previousTarget = await self.axWorker.captureFrontmost(
                    confidentialLocalOnly: self.isEffectiveLocalOnly
                )
                self.requestedPage = "assistant"
                NSApp.activate(ignoringOtherApps: true)
            }
        }

        if libraryObservation == nil {
            shortcutSnapshot = Dictionary(
                uniqueKeysWithValues: library.state.commands.compactMap { command in
                    command.shortcut.map { (command.id, $0) }
                }
            )
            libraryObservation = library.$state.dropFirst().sink { [weak self] state in
                guard let self else { return }
                let snapshot = Dictionary(
                    uniqueKeysWithValues: state.commands.compactMap { command in
                        command.shortcut.map { (command.id, $0) }
                    }
                )
                if snapshot != self.shortcutSnapshot {
                    self.shortcutSnapshot = snapshot
                    self.installHotkey(commands: state.commands)
                }
            }
        }

        hotkeyEngine.onStartRecording = { [weak self] in
            self?.begin(fromShortcut: true)
        }
        hotkeyEngine.onStopRecording = { [weak self] in
            self?.stop()
        }
        hotkeyEngine.onCancelRecording = { [weak self] in
            self?.cancel()
        }
        hotkeyEngine.onFailOpen = { [weak self] reason in
            guard let self else { return }
            self.notice = "단축키 입력 탭이 안전 모드(\(reason))로 전환되었습니다."
        }

        hotkeyEngine.setMode(effectiveHotkeyMode, toggleBehavior: false, fnTriggerEnabled: fnHoldOptIn)
        hotkeyReady = hotkeyEngine.install()
        if !hotkeyReady && !fnHoldOptIn {
            notice = "단축키를 등록하지 못했습니다. 창의 녹음 버튼을 이용해 주세요."
        }
    }

    public func toggleRecording() {
        switch phase {
        case .idle, .resultPopup:
            begin(fromShortcut: false)
        case .recording, .authorizing:
            stop()
        case .transcribing, .batchRecovering, .polishing, .committing:
            break
        }
    }

    // MARK: - Core Dictation Pipeline

    public func begin(fromShortcut: Bool, instruction: String? = nil) {
        beginInternal(
            fromShortcut: fromShortcut,
            instruction: instruction,
            command: nil,
            selectedText: nil,
            preCapturedTarget: nil
        )
    }

    public func beginVoiceCommand(_ command: VoiceCommand, selectedText: String?, target: AXTargetSnapshot?) {
        guard !isFixture, phase == .idle || phase == .resultPopup, !studio.busy else { return }
        guard !currentSessionConfidentialLocalOnly() || canUseLocalOllama else {
            errorMessage = ErrorSanitizer.userMessage(for: LLMProviderError.localOnlyBlocked)
            notice = "로컬 전용 모드에서는 사용자 명령의 클라우드 처리를 실행하지 않습니다."
            return
        }
        beginInternal(
            fromShortcut: true,
            instruction: command.instruction,
            command: command,
            selectedText: selectedText,
            preCapturedTarget: target
        )
    }

    private func beginInternal(
        fromShortcut: Bool,
        instruction: String?,
        command: VoiceCommand?,
        selectedText: String?,
        preCapturedTarget: AXTargetSnapshot?
    ) {
        guard !isFixture, phase == .idle || phase == .resultPopup, !studio.busy else { return }

        let requiresAccessibility = (command == nil) ? (fromShortcut && autoInsert) : (command?.outputTarget == .autoInsertOrPopup && autoInsert)
        if case .blocked(let kind, let message, let settingsURL) = permissionsMonitor.checkPreDictation(
            requiresAccessibility: requiresAccessibility,
            fnHoldOptIn: fnHoldOptIn,
            inputMonitoringProvenByEvents: hotkeyEngine.inputMonitoringProvenByEvents
        ) {
            errorMessage = message
            hudPanel.update(.tccRequired(kind: kind, message: message, settingsURL: settingsURL))
            hotkeyEngine.setSessionActive(false)
            return
        }

        registerUndoableInsertion(nil)
        customInstruction = instruction
        activeVoiceCommand = command
        activeVoiceCommandSelectedText = selectedText
        preCapturedCommandTarget = preCapturedTarget
        currentDocumentID = nil
        shouldInsert = (command != nil) ? true : (fromShortcut && autoInsert)
        activeMode = mode
        rawTranscriptDocumentID = nil
        rawTranscriptConfidentialLocalOnly = isEffectiveLocalOnly
        rawTranscript = ""
        result = ""
        errorMessage = nil
        notice = ""
        confirmedStreamFinalText = nil
        streamFinalSegments = []
        streamTerminatedWithoutFinalization = false
        stopTimeInsertionRejection = nil
        clearEphemeralAXContext()
        editMonitor.cancel()
        sttFinalReceivedAt = nil
        abortAudioChunkPipeline()
        activeCloudAudioGate?.withLock { $0 = false }
        activeCloudAudioGate = nil
        recordingStartDate = Date()

        let effectiveLocalOnly = isEffectiveLocalOnly
        activeSessionConfidentialLocalOnly = effectiveLocalOnly
        activeActualSTTProvider = effectiveSTTProvider
        sessionEpoch &+= 1
        let capturedEpoch = sessionEpoch
        phase = .authorizing

        operationTask?.cancel()
        operationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let token = await self.dictationSession.startRecording(
                confidentialLocalOnly: effectiveLocalOnly,
                teardown: DictationTeardownHandlers(
                    closeWebSocket: { [weak self] in
                        let streamToClose: (any STTStreamingSession)? = await MainActor.run {
                            guard let self, self.sessionEpoch == capturedEpoch else { return nil }
                            self.activeCloudAudioGate?.withLock { $0 = false }
                            self.activeCloudAudioGate = nil
                            self.abortAudioChunkPipeline()
                            let stream = self.activeStreamSession
                            self.activeStreamSession = nil
                            return stream
                        }
                        await streamToClose?.cancel()
                    },
                    closeWAV: { [weak self] in
                        await MainActor.run {
                            guard let self, self.sessionEpoch == capturedEpoch else { return }
                            self.dictationAudioEngine.abortSession()
                            _ = self.systemAudioController.restore(reason: .recordingCancelled)
                        }
                    },
                    resetHUD: { [weak self] in
                        await MainActor.run {
                            guard let self, self.sessionEpoch == capturedEpoch else { return }
                            self.hudPanel.update(self.idleHUDVisible ? .idleOptInPill : .hidden)
                        }
                    }
                )
            )
            guard !Task.isCancelled, self.sessionEpoch == capturedEpoch else {
                await self.dictationSession.cancel(matching: token)
                return
            }
            if self.currentSessionConfidentialLocalOnly() {
                await self.dictationSession.setConfidentialLocalOnly(true)
            }
            self.activeToken = token
            self.lastOperationID = token.operationID

            self.hudPanel.update(.opening(confidentialLocalOnly: self.currentSessionConfidentialLocalOnly()))
            self.hotkeyEngine.setSessionActive(true)

            let capturedTarget: AXTargetSnapshot?
            if let preCaptured = self.preCapturedCommandTarget {
                capturedTarget = preCaptured
            } else if self.shouldInsert {
                capturedTarget = await self.axWorker.captureFrontmost(confidentialLocalOnly: self.currentSessionConfidentialLocalOnly())
            } else {
                capturedTarget = nil
            }
            let capturedContext: ActiveAppContextSnapshot?
            if self.activeVoiceCommand == nil, let capturedTarget, !self.currentSessionConfidentialLocalOnly() {
                let surroundingBackend = self.environment.axSurroundingBackend
                    ?? (self.axWorker as? any AXSurroundingTextBackend)
                    ?? NoOpAXSurroundingTextBackend()
                let secureInputEnabled = self.environment.insertionPermissions.isSecureInputEnabled()
                let reader = ActiveAppContextReader(
                    backend: surroundingBackend,
                    secureInputChecker: { secureInputEnabled }
                )
                capturedContext = await reader.captureContext(
                    target: capturedTarget,
                    axCursorContextEnabled: self.axCursorContextEnabled,
                    allowedBundleIDs: self.axCursorContextAllowedBundleIDs,
                    confidentialLocalOnly: self.currentSessionConfidentialLocalOnly()
                )
            } else {
                capturedContext = nil
            }
            guard await self.isOperationActive(token, epoch: capturedEpoch) else { return }
            self.activeTarget = capturedTarget
            if let capturedContext, !self.currentSessionConfidentialLocalOnly() {
                self.activeAppContext = ScopedActiveAppContext(
                    operationID: token.operationID,
                    bundleIdentifier: capturedContext.bundleIdentifier,
                    snapshot: capturedContext
                )
            } else {
                self.activeAppContext = nil
            }

            let sessionLocalOnly = self.currentSessionConfidentialLocalOnly()
            let policy = self.currentSTTFallbackPolicy(effectiveLocalOnly: sessionLocalOnly)
            let router = MultiSTTProviderRouter(healthRegistry: self.sttHealthRegistry)
            let provider = await router.resolveActiveProvider(policy: policy, providerFactory: self.sttProviderFactory)
            guard await self.isOperationActive(token, epoch: capturedEpoch) else { return }
            let providerID = self.currentSessionConfidentialLocalOnly() ? self.localSTTProvider : provider.id
            self.activeActualSTTProvider = providerID

            var streamSession: (any STTStreamingSession)?
            if !self.currentSessionConfidentialLocalOnly() && providerID.isCloudProvider && provider.capabilities.supportsStreaming {
                let context = self.scopedDictationContext(
                    effectiveLocalOnly: false,
                    operationID: token.operationID,
                    documentBundleID: capturedTarget?.bundleIdentifier,
                    allowEphemeralAXContext: true
                )
                let sttConfig = STTConfig(
                    operationID: token.operationID,
                    language: self.effectiveSTTLanguage(for: provider),
                    spokenLanguages: context.spokenLanguages,
                    vocabulary: context.vocabulary,
                    recentText: context.recentText,
                    wantsPartialResults: self.wantsPartialHUDTranscript
                )
                let gate = CloudEgressGate()
                self.streamGate = gate
                do {
                    let started = try await CloudRequestPolicy.$current.withValue(CloudRequestGuards(cloudGate: gate)) {
                        try await provider.startStream(config: sttConfig)
                    }
                    guard await self.isOperationActive(token, epoch: capturedEpoch) else {
                        await started.cancel()
                        return
                    }
                    if !gate.isAllowed || self.currentSessionConfidentialLocalOnly() {
                        await started.cancel()
                    } else {
                        streamSession = started
                        self.activeStreamSession = started
                        self.listenToStreamingSession(
                            started,
                            token: token,
                            epoch: capturedEpoch,
                            provider: provider,
                            effectiveLocalOnly: false
                        )
                    }
                } catch {
                    guard await self.isOperationActive(token, epoch: capturedEpoch) else { return }
                    self.streamGate = nil
                    self.recordProviderHealthError(providerID: providerID, error: error)
                }
            }

            guard await self.isOperationActive(token, epoch: capturedEpoch) else {
                await streamSession?.cancel()
                return
            }

            if self.currentSessionConfidentialLocalOnly(), let orphanedStream = streamSession {
                streamSession = nil
                self.activeStreamSession = nil
                await orphanedStream.cancel()
            }

            do {
                let engine = self.dictationAudioEngine
                let chunkSink: @Sendable (Data) -> Void
                if let activeStream = streamSession, !self.currentSessionConfidentialLocalOnly() {
                    let cloudAudioGate = OSAllocatedUnfairLock<Bool>(initialState: true)
                    self.activeCloudAudioGate = cloudAudioGate
                    let (chunkStream, chunkContinuation) = AsyncStream.makeStream(
                        of: Data.self,
                        bufferingPolicy: .bufferingOldest(600)
                    )
                    self.audioChunkContinuation = chunkContinuation
                    let session = self.dictationSession
                    self.audioChunkPumpTask = Task.detached(priority: .userInitiated) {
                        for await chunk in chunkStream {
                            guard !Task.isCancelled,
                                  cloudAudioGate.withLock({ $0 }),
                                  await session.isCurrent(token),
                                  await !session.confidentialLocalOnly else {
                                break
                            }
                            do {
                                try await activeStream.sendAudio(chunk)
                            } catch {
                                break
                            }
                        }
                    }
                    chunkSink = { chunk in
                        guard cloudAudioGate.withLock({ $0 }) else { return }
                        _ = chunkContinuation.yield(chunk)
                    }
                } else {
                    self.activeCloudAudioGate = nil
                    chunkSink = { _ in }
                }
                let meterSink: @Sendable (Float, Bool) -> Void = { [weak self] level, _ in
                    Task { @MainActor [weak self] in
                        guard let self, self.sessionEpoch == capturedEpoch, self.phase == .recording else { return }
                        let elapsed = self.recordingStartDate.map { Date().timeIntervalSince($0) } ?? 0
                        self.hudPanel.updateRMS(level, elapsedSeconds: elapsed)
                    }
                }

                _ = self.systemAudioController.duckIfNeeded(enabled: self.audioDuckingEnabled)
                if self.environment.useSyntheticAudio {
                    try engine.startSyntheticSession(
                        operationID: token.operationID,
                        sampleRate: 16_000,
                        onChunk: chunkSink,
                        onMeter: meterSink
                    )
                } else {
                    try engine.start(
                        operationID: token.operationID,
                        preferredDeviceUID: self.effectiveMicrophoneUID,
                        onChunk: chunkSink,
                        onMeter: meterSink
                    )
                }
            } catch {
                await streamSession?.cancel()
                _ = self.systemAudioController.restore(reason: .recordingStartFailed)
                guard self.sessionEpoch == capturedEpoch else { return }
                self.activeCloudAudioGate?.withLock { $0 = false }
                self.activeCloudAudioGate = nil
                self.abortAudioChunkPipeline()
                self.clearEphemeralAXContext()
                self.hotkeyEngine.setSessionActive(false)
                self.errorMessage = ErrorSanitizer.userMessage(for: error)
                self.hudPanel.update(.error(message: self.errorMessage ?? "오디오 시작 실패", operationID: token.operationID, canRetry: false))
                await self.dictationSession.cancel(matching: token)
                if self.sessionEpoch == capturedEpoch {
                    self.activeToken = nil
                    self.activeSessionConfidentialLocalOnly = false
                    self.phase = .idle
                }
                return
            }

            guard !Task.isCancelled,
                  self.sessionEpoch == capturedEpoch,
                  self.activeToken == token else {
                self.dictationAudioEngine.abortSession()
                _ = self.systemAudioController.restore(reason: .recordingStartFailed)
                await streamSession?.cancel()
                return
            }

            let liveLocalOnly = self.currentSessionConfidentialLocalOnly()
            self.phase = .recording
            let interimSupported = !liveLocalOnly && provider.capabilities.supportsInterim
            self.hudPanel.update(
                .recording(
                    operationID: token.operationID,
                    elapsedSeconds: 0,
                    partialText: "",
                    interimSupported: interimSupported,
                    wantsPartialSubtitle: self.wantsPartialHUDTranscript,
                    confidentialLocalOnly: liveLocalOnly,
                    sendingAXContext: !liveLocalOnly && (self.activeAppContext?.snapshot.isSendingSurroundingContext ?? false)
                ),
                targetWindowFrame: self.activeTarget?.windowFrame
            )
            self.startElapsedTimer(token: token, interimSupported: interimSupported, effectiveLocalOnly: liveLocalOnly)

            self.deadlineTask?.cancel()
            self.deadlineTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(600))
                guard let self, await self.isOperationActive(token, epoch: capturedEpoch) else { return }
                self.stop()
            }
        }
    }

    public func stop() {
        guard !isFixture else { return }
        if phase == .authorizing {
            cancel()
            return
        }
        guard phase == .recording, let token = activeToken else { return }
        deadlineTask?.cancel()
        elapsedTimerTask?.cancel()
        hotkeyEngine.setSessionActive(false)

        let speechDetected = dictationAudioEngine.currentStats.speechDetected
        let receipt: RecoveryWAVReceipt
        do {
            receipt = try dictationAudioEngine.finish()
            _ = systemAudioController.restore(reason: .recordingStopped)
            pendingRecoveryReceipt = receipt
            let sessionLocalOnly = currentSessionConfidentialLocalOnly()
            let retryRecord = RecoveryRetryRecord(
                receipt: receipt,
                documentID: currentDocumentID,
                providerID: activeActualSTTProvider.rawValue,
                language: inputLanguage.isEmpty ? "ko" : inputLanguage,
                confidentialLocalOnly: sessionLocalOnly,
                lastErrorCode: nil,
                ttlHours: Double(recoveryWavCrashTTLHours)
            )
            pendingRecoveryRecord = retryRecord
            try recoveryStore.saveRetryRecord(retryRecord)
            // Close the chunk stream only after DictationAudioEngine.finish() flushes any remainder chunk.
            audioChunkContinuation?.finish()
            audioChunkContinuation = nil
        } catch {
            _ = systemAudioController.restore(reason: .recordingStopped)
            sessionEpoch &+= 1
            activeCloudAudioGate?.withLock { $0 = false }
            activeCloudAudioGate = nil
            abortAudioChunkPipeline()
            clearEphemeralAXContext()
            let streamToCancel = activeStreamSession
            activeToken = nil
            activeStreamSession = nil
            activeSessionConfidentialLocalOnly = false
            Task {
                await streamToCancel?.cancel()
                await self.dictationSession.cancel(matching: token)
            }
            errorMessage = ErrorSanitizer.userMessage(for: error)
            hudPanel.update(.error(message: errorMessage ?? "녹음 저장 실패", operationID: token.operationID, canRetry: false))
            phase = .idle
            return
        }

        let capturedEpoch = sessionEpoch
        phase = .transcribing
        hudPanel.update(.thinking, targetWindowFrame: activeTarget?.windowFrame)

        operationTask?.cancel()
        operationTask = Task { @MainActor [weak self] in
            guard let self, await self.isOperationActive(token, epoch: capturedEpoch) else { return }
            guard await self.dictationSession.beginTranscribing(token: token),
                  await self.isOperationActive(token, epoch: capturedEpoch) else {
                return
            }
            if self.shouldInsert, let target = self.activeTarget {
                let rebaselineResult = await self.axWorker.rebaselineKeyboardCounterAfterStop(original: target)
                guard await self.isOperationActive(token, epoch: capturedEpoch) else { return }
                switch rebaselineResult {
                case .valid(let refreshed):
                    self.activeTarget = refreshed
                case .rejected(let reason):
                    self.stopTimeInsertionRejection = reason
                    self.activeAppContext = nil
                }
            }
            guard await self.isOperationActive(token, epoch: capturedEpoch) else { return }
            await self.completeTranscriptionAndCommit(
                token: token,
                epoch: capturedEpoch,
                receipt: receipt,
                speechDetected: speechDetected,
                forceBatchOnly: false
            )
        }
    }

    public func retry() {
        recoverPendingAudio()
    }

    public func recoverPendingAudio() {
        guard !isFixture, !busy, !studio.busy, let receipt = pendingRecoveryReceipt else { return }
        let diskRecords = (try? recoveryStore.loadRetryRecords(now: .distantPast)) ?? []
        let existingRecord = diskRecords.first(where: { $0.operationID == receipt.operationID })
            ?? (pendingRecoveryRecord?.operationID == receipt.operationID ? pendingRecoveryRecord : nil)
        let linkedDocID = existingRecord?.documentID
            ?? library.state.documents.first(where: { $0.lastOperationID == receipt.operationID })?.id
        let linkedDoc = linkedDocID.flatMap { id in library.state.documents.first(where: { $0.id == id }) }
        let isDeletedDoc = linkedDocID.map { library.state.deleted[$0] != nil } ?? false
        let isExpired = existingRecord.map { $0.ttlExpiresAt <= Date() } ?? false
        let wavExists = FileManager.default.fileExists(atPath: receipt.url.path)

        if !wavExists || isExpired || isDeletedDoc || linkedDoc?.status == .completed {
            try? recoveryStore.delete(operationID: receipt.operationID)
            pendingRecoveryReceipt = nil
            pendingRecoveryRecord = nil
            if let linkedDocID, currentDocumentID == linkedDocID {
                currentDocumentID = nil
            }
            hudPanel.update(idleHUDVisible ? .idleOptInPill : .hidden)
            if isExpired {
                notice = "복구 오디오 보관 기간이 만료되어 정리했습니다."
            }
            return
        }

        let recordProvider = existingRecord.flatMap { STTProviderID(rawValue: $0.providerID) }
        let documentProvider = linkedDoc.flatMap { STTProviderID(rawValue: $0.sttProvider) }
        let storedLocalProvider = [recordProvider, documentProvider].compactMap { $0 }.first(where: \.isLocalProvider)
        let stickyLocalOnly = isEffectiveLocalOnly
            || (pendingRecoveryRecord?.operationID == receipt.operationID && pendingRecoveryRecord?.confidentialLocalOnly == true)
            || (existingRecord?.confidentialLocalOnly == true)
            || (linkedDoc?.confidentialLocalOnly == true)
            || storedLocalProvider != nil

        if stickyLocalOnly {
            do { try requireLocalOnly(documentID: linkedDocID, record: existingRecord) }
            catch {
                errorMessage = ErrorSanitizer.userMessage(for: error)
                return
            }
        }
        let opID = receipt.operationID
        shouldInsert = false
        clearEphemeralAXContext()
        sttFinalReceivedAt = nil
        activeMode = mode
        errorMessage = nil
        notice = ""
        if currentDocumentID != linkedDocID {
            rawTranscript = ""
            result = ""
            rawTranscriptDocumentID = linkedDocID
        }
        currentDocumentID = linkedDocID
        activeSessionConfidentialLocalOnly = stickyLocalOnly
        activeActualSTTProvider = stickyLocalOnly
            ? (storedLocalProvider ?? localSTTProvider)
            : (recordProvider ?? selectedSTTProvider)
        sessionEpoch &+= 1
        let capturedEpoch = sessionEpoch
        phase = .batchRecovering
        hudPanel.update(.batchRecovering(operationID: opID))

        operationTask?.cancel()
        operationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let token = await self.dictationSession.startRecording(confidentialLocalOnly: stickyLocalOnly)
            guard !Task.isCancelled, self.sessionEpoch == capturedEpoch else {
                await self.dictationSession.cancel(matching: token)
                return
            }
            if self.currentSessionConfidentialLocalOnly() {
                await self.dictationSession.setConfidentialLocalOnly(true)
            }
            self.activeToken = token
            let targetURL = self.recoveryStore.fileURL(for: token.operationID)
            var activeReceipt = receipt
            if targetURL != receipt.url {
                do {
                    try self.recoveryStore.prepareDirectory()
                    try PrivateAtomicFileIO.copyOwnedRegularFile(
                        from: receipt.url,
                        to: targetURL,
                        permissions: 0o600,
                        trustedSourceBase: self.recoveryStore.directory,
                        trustedDestBase: self.recoveryStore.directory
                    )
                    activeReceipt = RecoveryWAVReceipt(
                        operationID: token.operationID,
                        url: targetURL,
                        pcmByteCount: receipt.pcmByteCount,
                        sampleCount: receipt.sampleCount,
                        pcmSHA256Hex: receipt.pcmSHA256Hex,
                        durationSeconds: receipt.durationSeconds
                    )
                } catch {
                    try? self.recoveryStore.delete(operationID: token.operationID)
                    activeReceipt = receipt
                }
            }
            self.pendingRecoveryReceipt = activeReceipt
            let preservedProvider = self.activeActualSTTProvider.rawValue
            let preservedLanguage = (existingRecord?.language.isEmpty == false)
                ? existingRecord!.language
                : (self.inputLanguage.isEmpty ? "ko" : self.inputLanguage)
            let retryRecord = RecoveryRetryRecord(
                operationID: activeReceipt.operationID,
                documentID: self.currentDocumentID,
                fileName: activeReceipt.url.lastPathComponent,
                pcmByteCount: activeReceipt.pcmByteCount,
                sampleCount: activeReceipt.sampleCount,
                pcmSHA256Hex: activeReceipt.pcmSHA256Hex,
                durationSeconds: activeReceipt.durationSeconds,
                providerID: preservedProvider,
                language: preservedLanguage,
                confidentialLocalOnly: self.currentSessionConfidentialLocalOnly(),
                attemptCount: existingRecord?.attemptCount ?? 0,
                lastErrorCode: existingRecord?.lastErrorCode,
                ttlExpiresAt: existingRecord?.ttlExpiresAt ?? Date().addingTimeInterval(Double(self.recoveryWavCrashTTLHours) * 3600)
            )
            self.pendingRecoveryRecord = retryRecord
            do {
                try self.recoveryStore.saveRetryRecord(retryRecord)
                if let docID = self.currentDocumentID {
                    try self.library.editDocument(docID) { doc in
                        doc.lastOperationID = activeReceipt.operationID
                        if retryRecord.confidentialLocalOnly { doc.confidentialLocalOnly = true }
                    }
                }
                if activeReceipt.operationID != receipt.operationID {
                    try? self.recoveryStore.delete(operationID: receipt.operationID)
                }
            } catch {
                if activeReceipt.operationID != receipt.operationID {
                    try? self.recoveryStore.delete(operationID: activeReceipt.operationID)
                }
                self.pendingRecoveryReceipt = receipt
                self.pendingRecoveryRecord = existingRecord
                self.errorMessage = ErrorSanitizer.userMessage(for: error)
                self.activeToken = nil
                self.activeSessionConfidentialLocalOnly = false
                self.phase = .idle
                await self.dictationSession.cancel(matching: token)
                return
            }
            guard await self.dictationSession.beginBatchRecovering(token: token),
                  await self.isOperationActive(token, epoch: capturedEpoch) else {
                return
            }
            await self.completeTranscriptionAndCommit(
                token: token,
                epoch: capturedEpoch,
                receipt: activeReceipt,
                speechDetected: true,
                forceBatchOnly: true
            )
        }
    }

    public func clearProviderHealthStatus(for providerID: STTProviderID) {
        providerHealthStatuses.removeValue(forKey: providerID)
    }

    public func clearAllProviderHealthStatuses() {
        providerHealthStatuses.removeAll()
    }

    public func clearPendingRecoveryStateAfterPurge() {
        pendingRecoveryReceipt = nil
        pendingRecoveryRecord = nil
    }

    public func deleteDocumentWithRecovery(_ documentID: UUID) throws {
        let existingDoc = library.state.documents.first(where: { $0.id == documentID })
        try library.deleteDocument(documentID)
        let records = (try? recoveryStore.loadRetryRecords(now: .distantPast)) ?? []
        var removedOpIDs: Set<UUID> = []
        if let docOpID = existingDoc?.lastOperationID {
            removedOpIDs.insert(docOpID)
        }
        for rec in records where rec.documentID == documentID {
            removedOpIDs.insert(rec.operationID)
        }
        for opID in removedOpIDs {
            try? recoveryStore.delete(operationID: opID)
        }
        if let pending = pendingRecoveryReceipt,
           removedOpIDs.contains(pending.operationID) || currentDocumentID == documentID {
            pendingRecoveryReceipt = nil
            pendingRecoveryRecord = nil
            if currentDocumentID == documentID {
                currentDocumentID = nil
            }
        }
    }

    public func recoveryRecord(for document: LibraryDocument, now: Date = Date()) -> RecoveryRetryRecord? {
        guard document.status == .error || document.status == .cancelled || document.status == .uploadFailed else {
            return nil
        }
        guard library.state.documents.contains(where: { $0.id == document.id }),
              library.state.deleted[document.id] == nil else {
            return nil
        }
        guard let records = try? recoveryStore.loadRetryRecords(now: now) else { return nil }
        if let match = records.first(where: { $0.documentID == document.id }) {
            return match
        }
        if let operationID = document.lastOperationID {
            return records.first(where: { $0.operationID == operationID })
        }
        return nil
    }

    @discardableResult
    public func retryDocumentRecovery(documentID: UUID) async -> Bool {
        guard !isFixture, !busy, !studio.busy, retryingDocumentID == nil else { return false }
        guard let document = library.state.documents.first(where: { $0.id == documentID }),
              let record = recoveryRecord(for: document) else {
            return false
        }

        let recordProvider = STTProviderID(rawValue: record.providerID)
        let documentProvider = STTProviderID(rawValue: document.sttProvider)
        let storedLocalProvider = [recordProvider, documentProvider].compactMap { $0 }.first(where: \.isLocalProvider)
        let effectiveLocalOnly = isEffectiveLocalOnly
            || document.confidentialLocalOnly
            || record.confidentialLocalOnly
            || storedLocalProvider != nil
        if effectiveLocalOnly {
            do { try requireLocalOnly(documentID: documentID, record: record) }
            catch {
                errorMessage = ErrorSanitizer.userMessage(for: error)
                return false
            }
        }
        let receipt = record.receipt(in: recoveryStore.directory)
        let recoveryLanguage = record.language.trimmingCharacters(in: .whitespacesAndNewlines)
        let sttLang = effectiveLocalOnly
            ? (recoveryLanguage.isEmpty ? "ko-KR" : recoveryLanguage)
            : (recoveryLanguage.isEmpty ? (inputLanguage.isEmpty ? "ko" : inputLanguage) : recoveryLanguage)

        sessionEpoch &+= 1
        let capturedEpoch = sessionEpoch
        retryingDocumentID = documentID
        activeActualSTTProvider = effectiveLocalOnly ? (storedLocalProvider ?? localSTTProvider) : (recordProvider ?? selectedSTTProvider)
        phase = .batchRecovering
        activeSessionConfidentialLocalOnly = effectiveLocalOnly
        clearEphemeralAXContext()
        sttFinalReceivedAt = nil
        errorMessage = nil
        notice = ""

        let task = Task<Bool, Never> { @MainActor [weak self] in
            guard let self else { return false }
            let token = await self.dictationSession.startRecording(confidentialLocalOnly: effectiveLocalOnly)
            guard !Task.isCancelled, self.sessionEpoch == capturedEpoch else {
                await self.dictationSession.cancel(matching: token)
                return false
            }
            self.activeToken = token
            guard await self.dictationSession.beginBatchRecovering(token: token),
                  await self.isOperationActive(token, epoch: capturedEpoch) else {
                return false
            }

            defer {
                if self.sessionEpoch == capturedEpoch && (self.activeToken == nil || self.activeToken == token) {
                    self.clearEphemeralAXContext()
                    self.retryingDocumentID = nil
                    self.activeToken = nil
                    self.activeRetryTask = nil
                    self.activeSessionConfidentialLocalOnly = false
                    if self.phase == .batchRecovering || self.phase == .polishing || self.phase == .committing {
                        self.phase = .idle
                    }
                }
            }

            let sessionLocalOnly = effectiveLocalOnly || self.currentSessionConfidentialLocalOnly()
            var policy = self.currentSTTFallbackPolicy(effectiveLocalOnly: sessionLocalOnly)
            if sessionLocalOnly, let storedLocalProvider {
                policy.primary = storedLocalProvider
            } else if !sessionLocalOnly, let recordProvider {
                policy.primary = recordProvider
            }

            let router = MultiSTTProviderRouter(healthRegistry: self.sttHealthRegistry)
            let context = self.scopedDictationContext(
                effectiveLocalOnly: sessionLocalOnly,
                operationID: token.operationID,
                documentBundleID: document.appBundleID,
                allowEphemeralAXContext: false
            )
            let config = STTConfig(
                operationID: record.operationID,
                language: sttLang,
                spokenLanguages: context.spokenLanguages,
                vocabulary: context.vocabulary,
                recentText: context.recentText,
                wantsPartialResults: false
            )

            do {
                let session = self.dictationSession
                let recovered = try await self.withCloudRequestGuards {
                    try await router.recoverWithWAV(
                        receipt: receipt,
                        config: config,
                        policy: policy,
                        recoveryStore: self.recoveryStore,
                        isLocalOnly: { await session.confidentialLocalOnly },
                        beforeLocalBatch: { provider in
                            try await self.prepareLocalBatch(provider: provider, token: token, epoch: capturedEpoch,
                                                             historyRecord: record)
                        },
                        providerFactory: self.sttProviderFactory
                    )
                }

                guard await self.isOperationActive(token, epoch: capturedEpoch) else {
                    return false
                }
                let finalSTTInstant = ContinuousClock.now
                self.sttFinalReceivedAt = finalSTTInstant

                let rawText = recovered.result.text.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !rawText.isEmpty else {
                    try? self.recoveryStore.recordRetryAttempt(operationID: record.operationID, errorCode: "empty_transcript")
                    self.errorMessage = "재시도 결과에서 음성을 인식하지 못했습니다."
                    await self.dictationSession.cancel(matching: token)
                    return false
                }

                let correctedRaw = TextProcessing.applyingDictionary(rawText, terms: self.library.state.terms)
                guard await self.dictationSession.beginPolishing(token: token),
                      await self.isOperationActive(token, epoch: capturedEpoch) else {
                    return false
                }
                self.phase = .polishing
                let finalLocalOnly = sessionLocalOnly || recovered.provider.isLocalProvider || self.currentSessionConfidentialLocalOnly()
                let polishOutcome: PolishOutcome
                if let snippetMatch = SnippetEngine.match(correctedRaw, rules: self.library.state.snippets)
                    ?? SnippetEngine.match(rawText, rules: self.library.state.snippets) {
                    try? self.library.recordSnippetUse(snippetMatch.rule.id)
                    polishOutcome = PolishOutcome(
                        text: snippetMatch.expandedText,
                        rawTranscript: correctedRaw,
                        polishedCandidate: nil,
                        usedFallback: false,
                        fallbackReason: .none,
                        providerID: .none
                    )
                } else {
                    let candidateOutcome = await self.runPostProcessing(
                        rawText: correctedRaw,
                        mode: self.activeMode,
                        effectiveLocalOnly: finalLocalOnly,
                        documentBundleID: document.appBundleID,
                        allowEphemeralAXContext: false,
                        sttFinalInstant: finalSTTInstant
                    )
                    let postPolishLocalOnly = finalLocalOnly || self.currentSessionConfidentialLocalOnly()
                    if postPolishLocalOnly,
                       !(finalLocalOnly && candidateOutcome.providerID == .ollamaLocal),
                       candidateOutcome.providerID != .localOnlyRaw,
                       candidateOutcome.providerID != .none {
                        polishOutcome = PolishOutcome(
                            text: correctedRaw,
                            rawTranscript: correctedRaw,
                            polishedCandidate: nil,
                            usedFallback: false,
                            fallbackReason: .none,
                            providerID: .localOnlyRaw
                        )
                    } else {
                        polishOutcome = candidateOutcome
                    }
                }

                guard await self.isOperationActive(token, epoch: capturedEpoch) else {
                    return false
                }

                let finalLocalAfterPolish = finalLocalOnly || self.currentSessionConfidentialLocalOnly()
                let finalText = polishOutcome.text.trimmingCharacters(in: .whitespacesAndNewlines)
                let effectiveDocConfidential = finalLocalAfterPolish || document.confidentialLocalOnly
                let commitPayload = DictationCommitPayload(
                    operationID: token.operationID,
                    text: finalText,
                    rawTranscript: correctedRaw,
                    providerID: recovered.provider,
                    confidentialLocalOnly: effectiveDocConfidential,
                    usedBatchRecovery: true
                )
                let retrySink = HistoryRetryCommitSink(
                    owner: self,
                    documentID: documentID,
                    recordOperationID: record.operationID,
                    polishOutcome: polishOutcome,
                    epoch: capturedEpoch
                )
                let commitOutcome = await self.dictationSession.commitOnce(
                    token: token,
                    payload: commitPayload,
                    sink: retrySink
                )
                return commitOutcome != .duplicateIgnored
            } catch is CancellationError {
                return false
            } catch {
                guard await self.isOperationActive(token, epoch: capturedEpoch) else {
                    return false
                }
                let code = ErrorSanitizer.diagnosticCode(for: error)
                self.recordProviderHealthError(
                    providerID: policy.primary,
                    error: error
                )
                try? self.recoveryStore.recordRetryAttempt(operationID: record.operationID, errorCode: code)
                self.errorMessage = ErrorSanitizer.userMessage(for: error)
                await self.dictationSession.cancel(matching: token)
                return false
            }
        }
        activeRetryTask = task
        return await task.value
    }

    fileprivate func commitHistoryRetryPayload(
        _ payload: DictationCommitPayload,
        documentID: UUID,
        recordOperationID: UUID,
        polishOutcome: PolishOutcome,
        epoch: UInt64
    ) async -> DictationCommitOutcome {
        guard !Task.isCancelled,
              sessionEpoch == epoch,
              activeToken?.operationID == payload.operationID,
              idempotentGuard.tryAcquire(payload.operationID) else {
            return .duplicateIgnored
        }
        phase = .committing
        let finalText = payload.text
        let wordCount = finalText.split(whereSeparator: { $0.isWhitespace }).count
        let charCount = finalText.count
        do {
            try library.editDocument(documentID) { doc in
                doc.original = payload.rawTranscript
                doc.result = finalText
                doc.sttProvider = payload.providerID.rawValue
                doc.llmProvider = polishOutcome.providerID.rawValue
                doc.status = .completed
                doc.confidentialLocalOnly = doc.confidentialLocalOnly || payload.confidentialLocalOnly
                doc.wordCount = wordCount
                doc.characterCount = charCount
                doc.lastOperationID = nil
            }
        } catch {
            errorMessage = ErrorSanitizer.userMessage(for: error)
            return .duplicateIgnored
        }
        lastCommittedText = finalText
        loadEditor(documentID: documentID, original: payload.rawTranscript, output: finalText,
                   localOnly: payload.confidentialLocalOnly || payload.providerID.isLocalProvider)

        if pendingRecoveryReceipt?.operationID == recordOperationID {
            pendingRecoveryReceipt = nil
            pendingRecoveryRecord = nil
        }
        try? recoveryStore.removeRetryRecord(operationID: recordOperationID)
        if deleteTransientRecoveryWavOnSuccess {
            try? recoveryStore.delete(operationID: recordOperationID)
        }
        notice = "오디오 복구를 완료했습니다."
        return .inserted
    }

    public func cancel() {
        let wasIdleDiscard = (phase == .idle && activeToken == nil && retryingDocumentID == nil && pendingRecoveryReceipt != nil)
        if wasIdleDiscard, let pending = pendingRecoveryReceipt {
            try? recoveryStore.delete(operationID: pending.operationID)
            pendingRecoveryReceipt = nil
            pendingRecoveryRecord = nil
            currentDocumentID = nil
            notice = "대기 중인 복구 녹음을 삭제했습니다."
            return
        }

        let cancelledFromPostStop = (phase == .transcribing || phase == .batchRecovering || phase == .polishing)
        let cancelledOpID = activeToken?.operationID
        let cancelledDocID = retryingDocumentID ?? currentDocumentID
        let cancelledProvider = activeActualSTTProvider
        let cancelledLocalOnly = currentSessionConfidentialLocalOnly()

        sessionEpoch &+= 1
        for gate in activeCloudEgressGates.values {
            gate.block()
        }
        for entry in activeAXContextGates.values {
            entry.gate.block()
        }
        activeCloudEgressGates.removeAll()
        activeAXContextGates.removeAll()
        deadlineTask?.cancel()
        elapsedTimerTask?.cancel()
        operationTask?.cancel()
        activeRetryTask?.cancel()
        streamEventsTask?.cancel()
        deadlineTask = nil
        elapsedTimerTask = nil
        operationTask = nil
        activeRetryTask = nil
        streamEventsTask = nil
        retryingDocumentID = nil

        activeCloudAudioGate?.withLock { $0 = false }
        activeCloudAudioGate = nil
        abortAudioChunkPipeline()

        let waiterToResume = streamingFinalWaiter
        streamingFinalWaiter = nil
        waiterToResume?.continuation.resume(returning: nil)

        let cancelledToken = activeToken
        let streamToCancel = activeStreamSession
        activeToken = nil
        activeStreamSession = nil
        activeVoiceCommand = nil
        activeVoiceCommandSelectedText = nil
        preCapturedCommandTarget = nil
        registerUndoableInsertion(nil)
        activeSessionConfidentialLocalOnly = false
        sttFinalReceivedAt = nil
        clearEphemeralAXContext()
        editMonitor.cancel()
        confirmedStreamFinalText = nil
        streamFinalSegments = []
        streamTerminatedWithoutFinalization = false
        stopTimeInsertionRejection = nil
        hotkeyEngine.setSessionActive(false)

        dictationAudioEngine.abortSession()
        _ = systemAudioController.restore(reason: .recordingCancelled)
        if cancelledFromPostStop,
           let cancelledOpID,
           let receipt = pendingRecoveryReceipt,
           receipt.operationID == cancelledOpID,
           FileManager.default.fileExists(atPath: receipt.url.path) {
            let linkedID = persistRecoverableHistoryDocument(
                existingDocumentID: cancelledDocID,
                operationID: cancelledOpID,
                status: .cancelled,
                providerID: cancelledProvider,
                confidentialLocalOnly: cancelledLocalOnly,
                errorCode: "CANCELLED",
                receipt: receipt
            )
            if currentDocumentID == nil {
                currentDocumentID = linkedID
            }
        }

        let canRecover: Bool = {
            guard cancelledFromPostStop,
                  let cancelledOpID,
                  let receipt = pendingRecoveryReceipt,
                  receipt.operationID == cancelledOpID else {
                return false
            }
            return FileManager.default.fileExists(atPath: receipt.url.path)
        }()
        phase = .idle
        errorMessage = nil
        notice = "취소했습니다. 이미 전송된 요청은 사용량에 포함될 수 있습니다."
        if let cancelledOpID {
            hudPanel.update(.cancelled(operationID: cancelledOpID, canRecoverAudio: canRecover))
        } else {
            hudPanel.update(idleHUDVisible ? .idleOptInPill : .hidden)
        }

        Task { [weak self] in
            if let cancelledToken {
                await self?.dictationSession.cancel(matching: cancelledToken)
            }
            await streamToCancel?.cancel()
        }
    }

    public func copyLastCommittedText() {
        guard !isFixture, !lastCommittedText.isEmpty else { return }
        _ = ClipboardModel.writeManualCopy(lastCommittedText) { [weak self] count in
            self?.studio.clipboard.markOwnChange(count)
        }
        notice = "클립보드에 복사했습니다."
    }

    public func copy(_ text: String) {
        guard !isFixture else { return }
        _ = ClipboardModel.writeManualCopy(text) { [weak self] count in
            self?.studio.clipboard.markOwnChange(count)
        }
        notice = "클립보드에 복사했습니다."
    }

    public func undoLastInsertion() async {
        guard let opID = lastOperationID else { return }
        let windowNs = UInt64(max(0.05, undoWindowSeconds) * 1_000_000_000)
        switch await textInserter.undoLastInsertion(operationID: opID, windowNanoseconds: windowNs) {
        case .undone:
            registerUndoableInsertion(nil)
            notice = "방금 입력한 문장을 되돌렸습니다."
        case .expired:
            registerUndoableInsertion(nil)
            notice = "5초가 지나 입력 되돌리기를 사용할 수 없습니다."
        case .contentModified:
            registerUndoableInsertion(nil)
            notice = "사용자가 내용을 수정해 되돌릴 수 없습니다."
        case .targetMismatch, .operationNotFound, .unsupported:
            registerUndoableInsertion(nil)
            notice = "원래 입력 대상을 찾을 수 없어 되돌릴 수 없습니다."
        }
    }

    public func presentResultPopup(
        operationID: UUID,
        activeText: String,
        rawTranscript: String,
        polishedTranscript: String?,
        fallbackReason: FallbackReason,
        polarDiffDetected: Bool,
        targetAppName: String,
        canRecoverAudio: Bool,
        windowFrame: CGRect?
    ) {
        hudPanel.update(idleHUDVisible ? .idleOptInPill : .hidden)
        resultPopup.show(
            ResultPopupState(
                operationID: operationID,
                activeText: activeText,
                rawTranscript: rawTranscript,
                polishedTranscript: polishedTranscript,
                fallbackReason: fallbackReason,
                polarDiffDetected: polarDiffDetected,
                targetAppName: targetAppName,
                canRecoverAudio: canRecoverAudio
            ),
            targetWindowFrame: windowFrame
        )
    }

    private var editorMatchesDocument: Bool {
        rawTranscriptDocumentID == nil || rawTranscriptDocumentID == currentDocumentID
    }

    public func saveEdits() {
        guard !isFixture, !busy, editorMatchesDocument, let id = currentDocumentID else { return }
        let localOnly = isEffectiveLocalOnly || rawTranscriptConfidentialLocalOnly
        do {
            try library.editDocument(id) {
                if localOnly || $0.requiresLocalOnly { $0.confidentialLocalOnly = true }
                $0.replaceTranscript(rawTranscript)
                $0.result = result
            }
            notice = "수정 내용을 보관함에 저장했습니다."
        } catch {
            errorMessage = ErrorSanitizer.userMessage(for: error)
        }
    }

    public var correctionSuggestion: DictionaryTerm? {
        guard let document = library.state.documents.first(where: { $0.id == currentDocumentID }) else { return nil }
        return TextProcessing.correction(original: document.result, edited: result)
    }

    public func learnCorrection() {
        guard !isFixture, let correction = correctionSuggestion else { return }
        do {
            try library.update { state in
                if let index = state.terms.firstIndex(where: { $0.term == correction.term }) {
                    state.terms[index].replacement = correction.replacement
                    state.terms[index].updatedAt = Date()
                } else {
                    state.terms.append(correction)
                }
            }
            saveEdits()
        } catch {
            errorMessage = ErrorSanitizer.userMessage(for: error)
        }
    }

    public func refineCurrent() {
        guard !isFixture, !busy, !studio.busy, editorMatchesDocument, !rawTranscript.isEmpty else { return }
        if mode == .verbatim {
            result = rawTranscript
            saveEdits()
            return
        }
        clearEphemeralAXContext()
        sessionEpoch &+= 1
        let capturedEpoch = sessionEpoch
        phase = .polishing
        let original = rawTranscript
        let requestedMode = mode
        let docID = currentDocumentID
        let currentDoc = docID.flatMap { id in library.state.documents.first(where: { $0.id == id }) }
        let effectiveLocal = isEffectiveLocalOnly || rawTranscriptConfidentialLocalOnly
            || currentDoc?.requiresLocalOnly == true || (docID != nil && currentDoc == nil)
        rawTranscriptConfidentialLocalOnly = effectiveLocal
        operationTask?.cancel()
        operationTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.runPostProcessing(
                rawText: original,
                mode: requestedMode,
                effectiveLocalOnly: effectiveLocal,
                documentBundleID: currentDoc?.appBundleID,
                allowEphemeralAXContext: false,
                sttFinalInstant: nil
            )
            guard !Task.isCancelled, self.sessionEpoch == capturedEpoch else { return }
            self.activeSessionConfidentialLocalOnly = false
            guard self.currentDocumentID == docID, self.rawTranscript == original else {
                self.phase = .idle
                return
            }
            let becameLocal = effectiveLocal || outcome.providerID == .localOnlyRaw
                || self.isEffectiveLocalOnly || self.rawTranscriptConfidentialLocalOnly
            self.rawTranscriptConfidentialLocalOnly = becameLocal
            let useLocalPolish = effectiveLocal && outcome.providerID == .ollamaLocal
            self.result = becameLocal && !useLocalPolish ? original : outcome.text
            self.phase = .idle
            if docID != nil {
                self.saveEdits()
                if becameLocal, let docID {
                    try? self.library.editDocument(docID) {
                        $0.confidentialLocalOnly = true
                        $0.llmProvider = (useLocalPolish ? LLMProviderID.ollamaLocal : .localOnlyRaw).rawValue
                    }
                }
            }
        }
    }

    public func chooseEnvFile() {
        guard !isFixture else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.message = "GROQ_API_KEY가 들어 있는 env 파일을 선택하세요."
        if panel.runModal() == .OK, let url = panel.url {
            envPath = url.path
        }
    }

    public func transcribe(_ file: URL, context: DictationContext, forceLocalOnly: Bool = false) async throws -> TranscriptionResult {
        guard !isFixture else { throw STTProviderError.localOnlyBlocked }
        func transcribeLocally() async throws -> TranscriptionResult {
            let preferQwen = localSTTProvider == .qwen3LocalMLX
            let factory = sttProviderFactory
            var providers: [STTProviderID: any STTProvider] = [.appleOnDevice: factory(.appleOnDevice)]
            if preferQwen { providers[.qwen3LocalMLX] = factory(.qwen3LocalMLX) }
            return try await STTFallbackChain.transcribeLocalBatch(
                wavURL: file,
                config: STTConfig(
                    language: context.language.isEmpty ? "ko-KR" : context.language,
                    spokenLanguages: context.spokenLanguages, wantsPartialResults: false
                ),
                preferQwen: preferQwen,
                batchProviders: providers
            ).result
        }
        if forceLocalOnly || currentSessionConfidentialLocalOnly() || !CloudRequestPolicy.isCloudAllowedNow() {
            return try await transcribeLocally()
        }
        do {
            return try await withCancellableCloudRequest(blockedError: STTProviderError.localOnlyBlocked) { [self] in
                try await transcribeCloudBatch(file, context: context)
            }
        } catch STTProviderError.localOnlyBlocked {
            return try await transcribeLocally()
        }
    }

    private func transcribeCloudBatch(_ file: URL, context: DictationContext) async throws -> TranscriptionResult {
        let policy = currentSTTFallbackPolicy(effectiveLocalOnly: false)
        var candidates: [STTProviderID] = [effectiveSTTProvider]
        if let sameVendor = policy.sameVendorFallback, !candidates.contains(sameVendor) {
            candidates.append(sameVendor)
        }
        for fallback in [STTProviderID.elevenLabsScribe, .cartesiaDirect, .groqWhisperLegacy]
            where policy.allowedCrossVendorFallbacks.contains(fallback) && !candidates.contains(fallback) {
            candidates.append(fallback)
        }
        for id in candidates {
            if await sttHealthRegistry.isDisabled(id) { continue }
            let provider = sttProviderFactory(id)
            if provider.capabilities.supportsBatch {
                try CloudRequestPolicy.ensureCloudAllowed()
                return try await provider.transcribeBatch(
                    wavURL: file,
                    config: STTConfig(
                        language: context.language.isEmpty ? provider.capabilities.defaultLanguage : context.language,
                        spokenLanguages: context.spokenLanguages,
                        vocabulary: context.vocabulary,
                        recentText: context.recentText,
                        wantsPartialResults: false
                    )
                )
            }
        }
        try CloudRequestPolicy.ensureCloudAllowed()
        let creds = try await credentialStore.load()
        try CloudRequestPolicy.ensureCloudAllowed()
        let key: String
        if let storedKey = creds.groqAPIKey, !storedKey.isEmpty {
            key = storedKey
        } else {
            key = try GroqCredential.load(from: envPath)
        }
        let audio = try PrivateAtomicFileIO.readRegularFileNoFollow(file, maxBytes: 25_000_000)
        try CloudRequestPolicy.ensureCloudAllowed()
        return try await GroqTranscriber().transcribeDetailed(audio: audio, key: key, context: context)
    }

    public func prepareForTermination() async {
        _ = systemAudioController.restoreImmediatelyForTermination()
        textInserter.flushActivePasteboardRestoresNow()
        if studio.recordingID != nil {
            await studio.stopMeeting(waitForTranscription: false)
        }
        await dictationSession.terminateForAppQuit(timeoutSeconds: 1.2)
        await credentialStore.clearMemoryCache()
        await qwen3ModelManager.unloadModel()
    }

    public func shutdown() {
        sessionEpoch &+= 1
        for gate in activeCloudEgressGates.values {
            gate.block()
        }
        for entry in activeAXContextGates.values {
            entry.gate.block()
        }
        activeCloudEgressGates.removeAll()
        activeAXContextGates.removeAll()
        deadlineTask?.cancel()
        deadlineTask = nil
        elapsedTimerTask?.cancel()
        elapsedTimerTask = nil
        operationTask?.cancel()
        operationTask = nil
        activeRetryTask?.cancel()
        activeRetryTask = nil
        streamEventsTask?.cancel()
        streamEventsTask = nil
        libraryObservation?.cancel()
        libraryObservation = nil
        activeCloudAudioGate?.withLock { $0 = false }
        activeCloudAudioGate = nil
        let streamToCancel = activeStreamSession
        activeStreamSession = nil
        activeToken = nil
        activeVoiceCommand = nil
        activeVoiceCommandSelectedText = nil
        preCapturedCommandTarget = nil
        registerUndoableInsertion(nil)
        retryingDocumentID = nil
        activeSessionConfidentialLocalOnly = false
        sttFinalReceivedAt = nil
        clearEphemeralAXContext()
        editMonitor.cancel()
        if let waiter = streamingFinalWaiter {
            streamingFinalWaiter = nil
            waiter.continuation.resume(returning: nil)
        }
        deviceWatcher.stop()
        textInserter.flushActivePasteboardRestoresNow()
        abortAudioChunkPipeline()
        resultPopup.close()
        hudPanel.close()
        hotkeyEngine.shutdown()
        dictationAudioEngine.abortSession()
        _ = systemAudioController.restoreImmediatelyForTermination()
        settings.shutdown()
        studio.shutdown()
        Task {
            await qwen3ModelManager.unloadModel()
            await streamToCancel?.cancel()
            await credentialStore.clearMemoryCache()
        }
    }

    // MARK: - Internal Pipeline Execution

    private func isOperationActive(_ token: DictationSessionToken, epoch: UInt64) async -> Bool {
        guard !Task.isCancelled, sessionEpoch == epoch, activeToken == token else {
            return false
        }
        let actorCurrent = await dictationSession.isCurrent(token)
        return actorCurrent && !Task.isCancelled && sessionEpoch == epoch && activeToken == token
    }

    private func abortAudioChunkPipeline() {
        audioChunkContinuation?.finish()
        audioChunkContinuation = nil
        audioChunkPumpTask?.cancel()
        audioChunkPumpTask = nil
    }

    private func finishAndDrainAudioChunkPipeline() async {
        audioChunkContinuation?.finish()
        audioChunkContinuation = nil
        if let pump = audioChunkPumpTask {
            audioChunkPumpTask = nil
            await pump.value
        }
    }

    private func completeTranscriptionAndCommit(
        token: DictationSessionToken,
        epoch: UInt64,
        receipt: RecoveryWAVReceipt,
        speechDetected: Bool,
        forceBatchOnly: Bool
    ) async {
        var usedBatchRecovery = forceBatchOnly
        var finalTranscript: String?

        if !forceBatchOnly {
            await finishAndDrainAudioChunkPipeline()
            guard await isOperationActive(token, epoch: epoch) else { return }
            if !currentSessionConfidentialLocalOnly(), let streamSession = activeStreamSession {
                finalTranscript = await finishAndAwaitStreamingTranscript(streamSession, token: token, epoch: epoch)
            }
        }

        guard await isOperationActive(token, epoch: epoch) else { return }

        if finalTranscript == nil || finalTranscript?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            usedBatchRecovery = true
            if !forceBatchOnly {
                guard await dictationSession.beginBatchRecovering(token: token),
                      await isOperationActive(token, epoch: epoch) else {
                    return
                }
            } else {
                guard await isOperationActive(token, epoch: epoch) else { return }
            }
            phase = .batchRecovering
            hudPanel.update(.batchRecovering(operationID: token.operationID), targetWindowFrame: activeTarget?.windowFrame)

            do {
                let batchLocalOnly = currentSessionConfidentialLocalOnly()
                let recovered = try await performSingleShotBatchRecovery(
                    receipt: receipt,
                    token: token,
                    epoch: epoch,
                    effectiveLocalOnly: batchLocalOnly
                )
                guard await isOperationActive(token, epoch: epoch) else { return }
                finalTranscript = recovered.text
                activeActualSTTProvider = recovered.provider
                sttFinalReceivedAt = ContinuousClock.now
            } catch is CancellationError {
                return
            } catch {
                guard await isOperationActive(token, epoch: epoch) else { return }
                let failedLocalOnly = currentSessionConfidentialLocalOnly()
                let failedProvider = activeActualSTTProvider
                let code = ErrorSanitizer.diagnosticCode(for: error)
                recordProviderHealthError(providerID: failedProvider, error: error)
                let docStatus = Self.failedDocumentStatus(for: error)
                let linkedDocID = persistRecoverableHistoryDocument(
                    existingDocumentID: currentDocumentID,
                    operationID: receipt.operationID,
                    status: docStatus,
                    providerID: failedProvider,
                    confidentialLocalOnly: failedLocalOnly,
                    errorCode: code,
                    receipt: receipt
                )
                if currentDocumentID == nil {
                    currentDocumentID = linkedDocID
                }
                clearEphemeralAXContext()
                activeToken = nil
                activeSessionConfidentialLocalOnly = false
                sttFinalReceivedAt = nil
                await dictationSession.cancel(matching: token)
                let msg = ErrorSanitizer.userMessage(for: error)
                errorMessage = msg
                phase = .idle
                hudPanel.update(.error(message: msg, operationID: token.operationID, canRetry: true), targetWindowFrame: activeTarget?.windowFrame)
                return
            }
        }

        guard await isOperationActive(token, epoch: epoch) else { return }
        let rawText = (finalTranscript ?? "").trimmingCharacters(in: .whitespacesAndNewlines)

        // VAD + non-empty transcript validity (replaces naive <700ms duration drop).
        guard HotkeyStateMachine.isValidUtterance(hasVADVoice: speechDetected, finalTranscript: rawText) else {
            errorMessage = nil
            notice = "음성이 감지되지 않았습니다."
            if !forceBatchOnly, let id = currentDocumentID {
                try? library.update { state in
                    state.documents.removeAll { $0.id == id && $0.lastOperationID == receipt.operationID && $0.status == .cancelled }
                }
                currentDocumentID = nil
            }
            cleanupRecoveryWAVAfterSettlement(operationID: receipt.operationID)
            clearEphemeralAXContext()
            await dictationSession.cancel(matching: token)
            guard sessionEpoch == epoch else { return }
            activeToken = nil
            activeSessionConfidentialLocalOnly = false
            sttFinalReceivedAt = nil
            phase = .idle
            hudPanel.update(.notice(message: "음성이 감지되지 않았습니다"), targetWindowFrame: activeTarget?.windowFrame)
            return
        }

        let correctedRaw = TextProcessing.applyingDictionary(rawText, terms: library.state.terms)
        rawTranscriptDocumentID = currentDocumentID
        rawTranscriptConfidentialLocalOnly = currentSessionConfidentialLocalOnly() || activeActualSTTProvider.isLocalProvider
        rawTranscript = correctedRaw

        guard await dictationSession.beginPolishing(token: token),
              await isOperationActive(token, epoch: epoch) else {
            return
        }
        phase = .polishing
        hudPanel.update(.thinking, targetWindowFrame: activeTarget?.windowFrame)

        let effectiveLocalOnly = currentSessionConfidentialLocalOnly() || rawTranscriptConfidentialLocalOnly
        let currentDocBundleID = currentDocumentID.flatMap { id in
            library.state.documents.first(where: { $0.id == id })?.appBundleID
        }
        let polishOutcome: PolishOutcome
        if let snippetMatch = SnippetEngine.match(correctedRaw, rules: library.state.snippets)
            ?? SnippetEngine.match(rawText, rules: library.state.snippets) {
            try? library.recordSnippetUse(snippetMatch.rule.id)
            polishOutcome = PolishOutcome(
                text: snippetMatch.expandedText,
                rawTranscript: correctedRaw,
                polishedCandidate: nil,
                usedFallback: false,
                fallbackReason: .none,
                providerID: .none
            )
        } else {
            let candidateOutcome = await runPostProcessing(
                rawText: correctedRaw,
                mode: activeMode,
                effectiveLocalOnly: effectiveLocalOnly,
                operationID: token.operationID,
                documentBundleID: currentDocBundleID,
                allowEphemeralAXContext: !forceBatchOnly,
                sttFinalInstant: sttFinalReceivedAt
            )
            let postPolishLocalOnly = effectiveLocalOnly || currentSessionConfidentialLocalOnly()
            if postPolishLocalOnly,
               !(effectiveLocalOnly && candidateOutcome.providerID == .ollamaLocal),
               candidateOutcome.providerID != .localOnlyRaw,
               candidateOutcome.providerID != .none {
                polishOutcome = PolishOutcome(
                    text: correctedRaw,
                    rawTranscript: correctedRaw,
                    polishedCandidate: nil,
                    usedFallback: false,
                    fallbackReason: .none,
                    providerID: .localOnlyRaw
                )
            } else {
                polishOutcome = candidateOutcome
            }
        }

        guard await isOperationActive(token, epoch: epoch) else { return }
        result = polishOutcome.text

        let finalLocalOnly = effectiveLocalOnly || currentSessionConfidentialLocalOnly()
        let commitPayload = DictationCommitPayload(
            operationID: token.operationID,
            text: polishOutcome.text,
            rawTranscript: correctedRaw,
            providerID: activeActualSTTProvider,
            confidentialLocalOnly: finalLocalOnly,
            usedBatchRecovery: usedBatchRecovery
        )

        let outcome = await dictationSession.commitOnce(
            token: token,
            payload: commitPayload,
            sink: AppModelCommitSink(owner: self, polishOutcome: polishOutcome, receipt: receipt, epoch: epoch)
        )

        if outcome == .duplicateIgnored {
            return
        }
    }

    private func resumeStreamingFinalWaiter(
        matchingEpoch epoch: UInt64,
        operationID: UUID,
        returning value: String?
    ) {
        guard let waiter = streamingFinalWaiter,
              waiter.epoch == epoch,
              waiter.operationID == operationID else {
            return
        }
        streamingFinalWaiter = nil
        waiter.continuation.resume(returning: value)
    }

    private func finishAndAwaitStreamingTranscript(
        _ streamSession: any STTStreamingSession,
        token: DictationSessionToken,
        epoch: UInt64
    ) async -> String? {
        guard await isOperationActive(token, epoch: epoch) else { return nil }
        if let confirmed = confirmedStreamFinalText, !confirmed.isEmpty {
            return confirmed
        }
        if streamTerminatedWithoutFinalization {
            return nil
        }
        return await withCheckedContinuation { continuation in
            guard !Task.isCancelled, self.sessionEpoch == epoch, self.activeToken == token else {
                continuation.resume(returning: nil)
                return
            }
            if let confirmed = self.confirmedStreamFinalText, !confirmed.isEmpty {
                continuation.resume(returning: confirmed)
                return
            }
            if self.streamTerminatedWithoutFinalization {
                continuation.resume(returning: nil)
                return
            }
            self.streamingFinalWaiter = StreamingFinalWaiter(
                epoch: epoch,
                operationID: token.operationID,
                continuation: continuation
            )
            Task {
                do {
                    try await streamSession.finishAudio()
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, self.sessionEpoch == epoch, self.activeToken == token else { return }
                        self.resumeStreamingFinalWaiter(
                            matchingEpoch: epoch,
                            operationID: token.operationID,
                            returning: self.confirmedStreamFinalText
                        )
                    }
                }
            }
        }
    }

    private func listenToStreamingSession(
        _ session: any STTStreamingSession,
        token: DictationSessionToken,
        epoch: UInt64,
        provider: any STTProvider,
        effectiveLocalOnly: Bool
    ) {
        streamEventsTask?.cancel()
        streamEventsTask = Task { @MainActor [weak self, streamGate] in
            defer { streamGate?.block() }
            for await event in session.events {
                guard let self, await self.isOperationActive(token, epoch: epoch),
                      !effectiveLocalOnly, !self.currentSessionConfidentialLocalOnly() else { break }
                switch event {
                case .partial(let partial):
                    if case .recording(let opID, let elapsed, _, let interim, let wantsPartial, let local, let sending) = self.hudPanel.viewModel.state {
                        self.hudPanel.update(
                            .recording(
                                operationID: opID,
                                elapsedSeconds: elapsed,
                                partialText: partial,
                                interimSupported: interim,
                                wantsPartialSubtitle: wantsPartial,
                                confidentialLocalOnly: local || self.currentSessionConfidentialLocalOnly(),
                                sendingAXContext: sending
                            ),
                            targetWindowFrame: self.activeTarget?.windowFrame
                        )
                    }
                case .final(let partialFinal):
                    if !partialFinal.isEmpty {
                        self.streamFinalSegments.append(partialFinal)
                        if case .recording(let opID, let elapsed, _, let interim, let wantsPartial, let local, let sending) = self.hudPanel.viewModel.state,
                           wantsPartial {
                            let accumulatedPreview = LiveKitSTTAdapter.joinFinalFragments(
                                self.streamFinalSegments,
                                rule: provider.capabilities.fragmentJoinRule
                            )
                            self.hudPanel.update(
                                .recording(
                                    operationID: opID,
                                    elapsedSeconds: elapsed,
                                    partialText: accumulatedPreview,
                                    interimSupported: interim,
                                    wantsPartialSubtitle: wantsPartial,
                                    confidentialLocalOnly: local || self.currentSessionConfidentialLocalOnly(),
                                    sendingAXContext: sending
                                ),
                                targetWindowFrame: self.activeTarget?.windowFrame
                            )
                        }
                    }
                case .transcriptFinalized(let finalText):
                    // Trigger post-processing immediately without waiting for background socket drain!
                    self.sttFinalReceivedAt = ContinuousClock.now
                    self.confirmedStreamFinalText = finalText
                    self.resumeStreamingFinalWaiter(
                        matchingEpoch: epoch,
                        operationID: token.operationID,
                        returning: finalText
                    )
                case .error(let err):
                    self.recordProviderHealthError(providerID: provider.id, error: err)
                    if self.confirmedStreamFinalText == nil {
                        self.streamTerminatedWithoutFinalization = true
                    }
                    self.resumeStreamingFinalWaiter(
                        matchingEpoch: epoch,
                        operationID: token.operationID,
                        returning: self.confirmedStreamFinalText
                    )
                case .closed:
                    if self.confirmedStreamFinalText == nil {
                        self.streamTerminatedWithoutFinalization = true
                    }
                    self.resumeStreamingFinalWaiter(
                        matchingEpoch: epoch,
                        operationID: token.operationID,
                        returning: self.confirmedStreamFinalText
                    )
                case .audioAccepted:
                    break
                }
            }
            if let self, await self.isOperationActive(token, epoch: epoch) {
                if self.confirmedStreamFinalText == nil {
                    self.streamTerminatedWithoutFinalization = true
                }
                self.resumeStreamingFinalWaiter(
                    matchingEpoch: epoch,
                    operationID: token.operationID,
                    returning: self.confirmedStreamFinalText
                )
            }
        }
    }

    // A failed stream can select Apple or Qwen even when the original session was cloud.
    // Persist that transition before the first local adapter runs, including automatic fallback.
    private func prepareLocalBatch(
        provider: STTProviderID, token: DictationSessionToken, epoch: UInt64,
        historyRecord: RecoveryRetryRecord? = nil
    ) throws {
        guard !Task.isCancelled, sessionEpoch == epoch, activeToken == token else { throw CancellationError() }
        activeActualSTTProvider = provider
        activeSessionConfidentialLocalOnly = true
        guard var record = historyRecord ?? pendingRecoveryRecord else { throw WorkspaceError.missingAsset }
        record.providerID = provider.rawValue
        record.confidentialLocalOnly = true
        if let id = retryingDocumentID ?? currentDocumentID {
            record.documentID = id
            try requireLocalOnly(documentID: id, record: record)
            return
        }

        // A new recording has a retry receipt but no history row yet. Reuse the row on
        // success, failure and cancellation, so an interruption leaves a local retry.
        var draft = LibraryDocument(
            kind: activeVoiceCommand == nil ? .dictation : .assistant,
            title: activeVoiceCommand?.title ?? Date.now.formatted(date: .abbreviated, time: .shortened),
            appBundleID: activeTarget?.bundleIdentifier ?? previousTarget?.bundleIdentifier ?? "",
            appName: activeTarget?.appName ?? previousTarget?.appName ?? "",
            sttProvider: provider.rawValue, status: .cancelled, confidentialLocalOnly: true,
            lastOperationID: record.operationID
        )
        draft.language = inputLanguage
        record.documentID = draft.id
        pendingRecoveryRecord = record
        try recoveryStore.saveRetryRecord(record)
        try library.update { $0.documents.append(draft) }
        currentDocumentID = draft.id
    }

    private func performSingleShotBatchRecovery(
        receipt: RecoveryWAVReceipt,
        token: DictationSessionToken,
        epoch: UInt64,
        effectiveLocalOnly: Bool
    ) async throws -> (provider: STTProviderID, text: String) {
        let localLocked = effectiveLocalOnly || currentSessionConfidentialLocalOnly()
        var policy = currentSTTFallbackPolicy(effectiveLocalOnly: localLocked)
        if localLocked && activeActualSTTProvider.isLocalProvider { policy.primary = activeActualSTTProvider }
        let router = MultiSTTProviderRouter(healthRegistry: sttHealthRegistry)
        let context = scopedDictationContext(
            effectiveLocalOnly: localLocked,
            operationID: token.operationID,
            allowEphemeralAXContext: false
        )
        let config = STTConfig(
            operationID: token.operationID,
            language: localLocked ? (inputLanguage.isEmpty ? "ko-KR" : inputLanguage) : (inputLanguage.isEmpty ? "ko" : inputLanguage),
            spokenLanguages: context.spokenLanguages,
            vocabulary: context.vocabulary,
            recentText: context.recentText,
            wantsPartialResults: false
        )
        guard await isOperationActive(token, epoch: epoch) else {
            throw CancellationError()
        }
        let session = dictationSession
        let recovered = try await withCloudRequestGuards {
            try await router.recoverWithWAV(
                receipt: receipt,
                config: config,
                policy: policy,
                recoveryStore: recoveryStore,
                isLocalOnly: { await session.confidentialLocalOnly },
                beforeLocalBatch: { provider in
                    try await self.prepareLocalBatch(provider: provider, token: token, epoch: epoch)
                },
                providerFactory: sttProviderFactory
            )
        }
        return (recovered.provider, recovered.result.text)
    }

    func runPostProcessing(
        rawText: String,
        mode: DictationMode,
        effectiveLocalOnly: Bool,
        operationID: UUID? = nil,
        documentBundleID: String? = nil,
        allowEphemeralAXContext: Bool = false,
        sttFinalInstant: ContinuousClock.Instant? = nil
    ) async -> PolishOutcome {
        guard !isFixture else {
            return PolishOutcome(text: rawText, rawTranscript: rawText, providerID: .localOnlyRaw)
        }
        let localOnly = effectiveLocalOnly || currentSessionConfidentialLocalOnly()
        // An earlier voice instruction must not affect standalone document reruns.
        let activeVoiceCommand = operationID == nil ? nil : self.activeVoiceCommand
        let customInstruction = operationID == nil ? nil : self.customInstruction
        let isExplicitCommand = (activeVoiceCommand != nil)
        if (localOnly && !canUseLocalOllama) || selectedLLMProvider == .localOnlyRaw
            || selectedLLMProvider == .none || (!isExplicitCommand && mode == .verbatim) {
            return PolishOutcome(
                text: rawText,
                rawTranscript: rawText,
                usedFallback: false,
                fallbackReason: .none,
                providerID: localOnly ? .localOnlyRaw : .none
            )
        }

        let contextWithAX = scopedDictationContextWithAXInfo(
            effectiveLocalOnly: localOnly,
            operationID: operationID,
            documentBundleID: documentBundleID,
            allowEphemeralAXContext: allowEphemeralAXContext && !localOnly
        )
        let context = contextWithAX.context
        let trimmedDocBundle = documentBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyDocBundle = (trimmedDocBundle?.isEmpty == false) ? trimmedDocBundle : nil
        let scopedAXBundle = (!localOnly && allowEphemeralAXContext && activeAppContext?.operationID == operationID)
            ? activeAppContext?.bundleIdentifier
            : nil
        let styleBundleID = allowEphemeralAXContext
            ? (nonEmptyDocBundle ?? scopedAXBundle ?? activeTarget?.bundleIdentifier ?? previousTarget?.bundleIdentifier)
            : nonEmptyDocBundle
        let resolvedStyle = AppStyleRuleEngine.resolve(
            bundleID: styleBundleID,
            mode: mode,
            confidentialLocalOnly: localOnly,
            rules: library.state.appStyles,
            profiles: library.state.profiles,
            selectedProfileID: studio.profileID,
            allowLocalLLMStyle: canUseLocalOllama
        )
        let styleInstruction = resolvedStyle?.instruction.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let hint = (selectedLLMProvider == .codexCLI) ? library.memoryHint : library.cloudMemoryHint
        let combinedStyle = [
            styleInstruction.isEmpty ? "" : "문체 지침: " + styleInstruction,
            hint.isEmpty ? "" : "개인 메모(관련 있을 때만): " + hint
        ]
        .filter { !$0.isEmpty }
        .joined(separator: "\n")

        if let activeVoiceCommand {
            do {
                let payloadContent = activeVoiceCommandSelectedText ?? rawText
                let userPromptText = activeVoiceCommandSelectedText != nil ? rawText : nil
                let isolated = try StudioPromptIsolation.build(
                    kind: .runUserCommand,
                    payload: StudioUntrustedPayload(
                        content: payloadContent,
                        commandInstruction: activeVoiceCommand.instruction,
                        profileInstruction: styleInstruction.isEmpty ? nil : styleInstruction,
                        memoryHint: hint.isEmpty ? nil : hint,
                        userPrompt: userPromptText
                    )
                )
                let commandProvider = selectedLLMProvider
                let generated = try await studio.generate(
                    isolated.trustedTask,
                    input: isolated.untrustedJSONInput,
                    documentConfidentialLocalOnly: localOnly
                )
                if currentSessionConfidentialLocalOnly() && !localOnly {
                    return PolishOutcome(text: rawText, rawTranscript: rawText, usedFallback: false, fallbackReason: .none, providerID: .localOnlyRaw)
                }
                return PolishOutcome(
                    text: generated,
                    rawTranscript: rawText,
                    polishedCandidate: generated,
                    usedFallback: false,
                    fallbackReason: .none,
                    providerID: commandProvider
                )
            } catch let error as LLMProviderError where error == .localOnlyBlocked {
                return PolishOutcome(text: rawText, rawTranscript: rawText, polishedCandidate: nil, usedFallback: false, fallbackReason: .none, providerID: .localOnlyRaw)
            } catch let error as STTProviderError where error == .localOnlyBlocked {
                return PolishOutcome(text: rawText, rawTranscript: rawText, polishedCandidate: nil, usedFallback: false, fallbackReason: .none, providerID: .localOnlyRaw)
            } catch {
                return PolishOutcome(text: rawText, rawTranscript: rawText, polishedCandidate: nil, usedFallback: true, fallbackReason: .llmError, providerID: selectedLLMProvider)
            }
        }

        if selectedLLMProvider == .codexCLI {
            do {
                let candidate: String
                if let customInstruction {
                    let isolated = try StudioPromptIsolation.build(
                        kind: .runUserCommand,
                        payload: StudioUntrustedPayload(
                            content: rawText,
                            commandInstruction: customInstruction,
                            profileInstruction: styleInstruction.isEmpty ? nil : styleInstruction,
                            memoryHint: hint.isEmpty ? nil : hint
                        )
                    )
                    candidate = try await studio.generate(isolated.trustedTask, input: isolated.untrustedJSONInput)
                } else {
                    candidate = try await withCancellableCloudRequest { [self] in
                        try await studio.ai.polish(
                            text: rawText,
                            mode: mode,
                            context: context,
                            style: combinedStyle
                        )
                    }
                }
                if currentSessionConfidentialLocalOnly() {
                    return PolishOutcome(text: rawText, rawTranscript: rawText, usedFallback: false, fallbackReason: .none, providerID: .localOnlyRaw)
                }
                let guardResult = ProtectedTokenGuard.validate(
                    raw: rawText,
                    polished: candidate,
                    mode: mode,
                    allowedVocabulary: context.vocabulary
                )
                if guardResult.passed {
                    return PolishOutcome(text: candidate, rawTranscript: rawText, polishedCandidate: candidate, providerID: .codexCLI)
                }
                return PolishOutcome(
                    text: rawText,
                    rawTranscript: rawText,
                    polishedCandidate: candidate,
                    usedFallback: true,
                    fallbackReason: guardResult.fallbackReason,
                    providerID: .codexCLI
                )
            } catch let error as LLMProviderError where error == .localOnlyBlocked {
                return PolishOutcome(text: rawText, rawTranscript: rawText, polishedCandidate: nil, usedFallback: false, fallbackReason: .none, providerID: .localOnlyRaw)
            } catch let error as STTProviderError where error == .localOnlyBlocked {
                return PolishOutcome(text: rawText, rawTranscript: rawText, polishedCandidate: nil, usedFallback: false, fallbackReason: .none, providerID: .localOnlyRaw)
            } catch {
                return PolishOutcome(text: rawText, rawTranscript: rawText, polishedCandidate: nil, usedFallback: true, fallbackReason: .llmError, providerID: .codexCLI)
            }
        }

        let targetLanguage: String
        if let overrideLang = resolvedStyle?.languageOverride?.trimmingCharacters(in: .whitespacesAndNewlines),
           !overrideLang.isEmpty {
            targetLanguage = overrideLang
        } else {
            targetLanguage = inputLanguage.isEmpty ? "ko" : inputLanguage
        }
        let ollama = selectedLLMProvider == .ollamaLocal
        let client: any DictationPostProcessor = ollama
            ? makeOllamaClient(forceLoopback: localOnly)
            : environment.llmPostProcessorFactory(credentialStore)
        let deadlineSeconds = ollama ? Double.infinity : Double(min(2_200, llmPolishTimeoutMs)) / 1000.0
        return await withCloudRequestGuards(
            hasAXContext: contextWithAX.hasAXContext,
            axOperationID: operationID,
            axBundleID: contextWithAX.axBundleID
        ) {
            await client.polishDetailed(
                rawTranscript: rawText,
                mode: mode,
                language: targetLanguage,
                spokenLanguages: context.spokenLanguages,
                vocabulary: context.vocabulary,
                recentText: context.recentText,
                style: combinedStyle,
                customInstruction: customInstruction,
                maskKoreanRRN: ollama || maskKoreanRRNBeforeCloudLLM,
                deadlineSeconds: deadlineSeconds,
                sttFinalInstant: sttFinalInstant
            )
        }
    }

    fileprivate func commitSynchronizedPayload(
        _ payload: DictationCommitPayload,
        polishOutcome: PolishOutcome,
        receipt: RecoveryWAVReceipt,
        epoch: UInt64
    ) async -> DictationCommitOutcome {
        guard !Task.isCancelled,
              sessionEpoch == epoch,
              activeToken?.operationID == payload.operationID,
              idempotentGuard.tryAcquire(payload.operationID) else {
            return .duplicateIgnored
        }

        phase = .committing
        let trimmedResult = payload.text.trimmingCharacters(in: .whitespacesAndNewlines)
        let wordCount = trimmedResult.split(whereSeparator: { $0.isWhitespace }).count
        let charCount = trimmedResult.count
        let scopedAX = (activeAppContext?.operationID == payload.operationID) ? activeAppContext?.snapshot : nil
        let resolvedBundleID = scopedAX?.bundleIdentifier ?? activeTarget?.bundleIdentifier ?? previousTarget?.bundleIdentifier ?? ""
        let resolvedAppName = scopedAX?.appName ?? activeTarget?.appName ?? previousTarget?.appName ?? ""
        let existingDocID = currentDocumentID ?? pendingRecoveryRecord?.documentID
        let existingRecoverableDoc = existingDocID.flatMap { id in
            library.state.documents.first(where: { $0.id == id && $0.status != .completed })
        }

        let settledCommand = activeVoiceCommand
        let settledCommandSelection = activeVoiceCommandSelectedText
        activeVoiceCommand = nil
        activeVoiceCommandSelectedText = nil
        preCapturedCommandTarget = nil

        let savedDocID: UUID
        var doc = LibraryDocument(
            kind: settledCommand != nil ? .assistant : .dictation,
            title: settledCommand?.title ?? Date.now.formatted(date: .abbreviated, time: .shortened),
            original: settledCommandSelection ?? payload.rawTranscript,
            result: payload.text,
            appBundleID: resolvedBundleID,
            appName: resolvedAppName,
            wordCount: wordCount,
            characterCount: charCount,
            sttProvider: payload.providerID.rawValue,
            llmProvider: polishOutcome.providerID.rawValue,
            status: .completed,
            confidentialLocalOnly: payload.confidentialLocalOnly,
            lastOperationID: payload.operationID
        )
        doc.language = inputLanguage
        savedDocID = existingRecoverableDoc?.id ?? doc.id

        let deviceID = localStatsDeviceID
        let durationSeconds = receipt.durationSeconds
        let historySaved = (try? library.update { state in
            if let existingIdx = state.documents.firstIndex(where: { $0.id == savedDocID && $0.status != .completed }) {
                state.documents[existingIdx].original = doc.original
                state.documents[existingIdx].result = payload.text
                state.documents[existingIdx].sttProvider = payload.providerID.rawValue
                state.documents[existingIdx].llmProvider = polishOutcome.providerID.rawValue
                state.documents[existingIdx].status = .completed
                state.documents[existingIdx].confidentialLocalOnly = state.documents[existingIdx].confidentialLocalOnly || payload.confidentialLocalOnly
                state.documents[existingIdx].wordCount = wordCount
                state.documents[existingIdx].characterCount = charCount
                state.documents[existingIdx].lastOperationID = nil
                state.documents[existingIdx].updatedAt = Date()
            } else {
                state.documents.append(doc)
            }
            state.stats.recordSession(
                deviceID: deviceID,
                characters: charCount,
                words: wordCount,
                durationSeconds: durationSeconds,
                at: Date()
            )
        }) != nil
        loadEditor(documentID: savedDocID, original: payload.rawTranscript, output: payload.text,
                   localOnly: payload.confidentialLocalOnly || payload.providerID.isLocalProvider)
        lastCommittedText = payload.text
        lastOperationID = payload.operationID

        let polishForcedReason: FallbackReason? = (polishOutcome.usedFallback && polishOutcome.fallbackReason != .none)
            ? polishOutcome.fallbackReason
            : nil
        let forcedReason = stopTimeInsertionRejection ?? polishForcedReason
        let forceCommandPopup = (settledCommand?.outputTarget == .forceResultPopup) || (settledCommand != nil && payload.confidentialLocalOnly)
        let popupWindowFrame = activeTarget?.windowFrame

        let outcome: InsertionOutcome
        if forceCommandPopup {
            outcome = InsertionOutcome(
                operationID: payload.operationID,
                tier: .resultPopupManualCopy,
                fallbackReason: .none,
                targetAppName: activeTarget?.appName ?? "VoiceDraft",
                userMessage: (settledCommand != nil && payload.confidentialLocalOnly)
                    ? "로컬 전용 모드에서 처리한 결과를 확인한 뒤 복사해 주세요."
                    : "결과 창에서 확인한 뒤 복사해 주세요.",
                verifiedRecord: nil
            )
        } else if shouldInsert || forcedReason != nil {
            outcome = await textInserter.insert(
                text: payload.text,
                operationID: payload.operationID,
                target: activeTarget,
                policy: inputPolicy,
                replacedText: settledCommandSelection ?? "",
                forcedFallbackReason: forcedReason
            )
        } else {
            outcome = InsertionOutcome(
                operationID: payload.operationID,
                tier: .resultPopupManualCopy,
                fallbackReason: .none,
                targetAppName: "VoiceDraft",
                userMessage: "완료했습니다. 확인한 뒤 복사해 주세요.",
                verifiedRecord: nil
            )
        }

        registerUndoableInsertion(outcome.verifiedRecord)
        let verifiedOrPreservedInPopup = outcome.routedToResultPopup || outcome.verifiedRecord != nil
        if (shouldInsert && verifiedOrPreservedInPopup) || (!shouldInsert && (historySaved || !result.isEmpty)) {
            cleanupRecoveryWAVAfterSettlement(operationID: receipt.operationID)
        }
        if settledCommand == nil,
           editMonitorCandidateLearningEnabled,
           !payload.confidentialLocalOnly,
           !currentSessionConfidentialLocalOnly(),
           !isFixture,
           let verifiedRecord = outcome.verifiedRecord,
           verifiedRecord.tier == .axDirect {
            editMonitor.beginMonitoring(
                record: verifiedRecord,
                rawTranscript: payload.rawTranscript,
                polishedText: payload.text,
                confidentialLocalOnly: false,
                allowedBundleIDs: axCursorContextAllowedBundleIDs
            )
        }

        guard !Task.isCancelled,
              sessionEpoch == epoch,
              activeToken?.operationID == payload.operationID else {
            return outcome.routedToResultPopup ? .shownInResultPopup : .inserted
        }

        clearEphemeralAXContext()
        activeSessionConfidentialLocalOnly = false
        sttFinalReceivedAt = nil
        notice = outcome.userMessage

        if outcome.routedToResultPopup && (forceCommandPopup || shouldInsert || polishForcedReason != nil) {
            let popupTargetName = shouldInsert ? outcome.targetAppName : "VoiceDraft"
            phase = .resultPopup
            presentResultPopup(
                operationID: payload.operationID,
                activeText: payload.text,
                rawTranscript: settledCommandSelection ?? payload.rawTranscript,
                polishedTranscript: polishOutcome.polishedCandidate,
                fallbackReason: outcome.fallbackReason,
                polarDiffDetected: outcome.fallbackReason == .polarityShiftDetected,
                targetAppName: popupTargetName,
                canRecoverAudio: false,
                windowFrame: popupWindowFrame
            )
            return .shownInResultPopup
        }

        activeToken = nil
        phase = .idle
        hudPanel.update(idleHUDVisible ? .idleOptInPill : .hidden)
        return .inserted
    }

    private func cleanupRecoveryWAVAfterSettlement(operationID: UUID) {
        if deleteTransientRecoveryWavOnSuccess {
            try? recoveryStore.delete(operationID: operationID)
        } else {
            try? recoveryStore.removeRetryRecord(operationID: operationID)
        }
        if pendingRecoveryReceipt?.operationID == operationID {
            pendingRecoveryReceipt = nil
            pendingRecoveryRecord = nil
        }
    }

    private static func failedDocumentStatus(for error: any Error) -> DocumentStatus {
        if error is CancellationError {
            return .cancelled
        }
        if error is URLError {
            return .uploadFailed
        }
        if let sttError = error as? STTProviderError {
            switch sttError {
            case .httpStatus, .connectionTimeout, .finalizeTimeout, .sendQueueOverflow, .transportDropped, .providerDisabled:
                return .uploadFailed
            default:
                return .error
            }
        }
        return .error
    }

    private func persistRecoverableHistoryDocument(
        existingDocumentID: UUID?,
        operationID: UUID,
        status: DocumentStatus,
        providerID: STTProviderID,
        confidentialLocalOnly docLocalOnly: Bool,
        errorCode: String?,
        receipt: RecoveryWAVReceipt
    ) -> UUID? {
        let existingRecords = (try? recoveryStore.loadRetryRecords(now: .distantPast)) ?? []
        let existingRecord = existingRecords.first(where: { $0.operationID == operationID })
            ?? (pendingRecoveryRecord?.operationID == operationID ? pendingRecoveryRecord : nil)

        let targetDocID: UUID?
        if let existingDocumentID,
           let match = library.state.documents.first(where: { $0.id == existingDocumentID && $0.status != .completed }) {
            targetDocID = match.id
        } else if let match = library.state.documents.first(where: { $0.lastOperationID == operationID && $0.status != .completed }) {
            targetDocID = match.id
        } else {
            let scopedAX = (activeAppContext?.operationID == operationID) ? activeAppContext?.snapshot : nil
            let resolvedBundleID = scopedAX?.bundleIdentifier ?? activeTarget?.bundleIdentifier ?? ""
            let resolvedAppName = scopedAX?.appName ?? activeTarget?.appName ?? ""
            var doc = LibraryDocument(
                kind: .dictation,
                title: Date.now.formatted(date: .abbreviated, time: .shortened),
                original: "",
                result: "",
                appBundleID: resolvedBundleID,
                appName: resolvedAppName,
                wordCount: 0,
                characterCount: 0,
                sttProvider: providerID.rawValue,
                llmProvider: "",
                status: status,
                confidentialLocalOnly: docLocalOnly,
                lastOperationID: operationID
            )
            doc.language = inputLanguage.isEmpty ? "ko" : inputLanguage
            if (try? library.update { $0.documents.append(doc) }) != nil {
                targetDocID = doc.id
            } else {
                targetDocID = nil
            }
        }

        if let targetDocID {
            try? library.editDocument(targetDocID) { doc in
                doc.status = status
                doc.lastOperationID = operationID
                doc.sttProvider = providerID.rawValue
                doc.confidentialLocalOnly = doc.confidentialLocalOnly || docLocalOnly
            }
        }

        let nextAttempts = (existingRecord?.attemptCount ?? 0) + (status == .cancelled ? 0 : 1)
        let updatedRecord = RecoveryRetryRecord(
            operationID: operationID,
            documentID: targetDocID,
            fileName: receipt.url.lastPathComponent,
            pcmByteCount: receipt.pcmByteCount,
            sampleCount: receipt.sampleCount,
            pcmSHA256Hex: receipt.pcmSHA256Hex,
            durationSeconds: receipt.durationSeconds,
            providerID: docLocalOnly && providerID.isCloudProvider ? localSTTProvider.rawValue : providerID.rawValue,
            language: existingRecord?.language ?? (inputLanguage.isEmpty ? "ko" : inputLanguage),
            confidentialLocalOnly: (existingRecord?.confidentialLocalOnly ?? false) || docLocalOnly,
            attemptCount: nextAttempts,
            lastErrorCode: errorCode,
            createdAt: existingRecord?.createdAt ?? Date(),
            updatedAt: Date(),
            ttlExpiresAt: existingRecord?.ttlExpiresAt ?? Date().addingTimeInterval(Double(recoveryWavCrashTTLHours) * 3600)
        )
        pendingRecoveryRecord = updatedRecord
        try? recoveryStore.saveRetryRecord(updatedRecord)
        return targetDocID
    }

    private func scopedDictationContext(
        effectiveLocalOnly: Bool,
        operationID: UUID? = nil,
        documentBundleID: String? = nil,
        allowEphemeralAXContext: Bool = false
    ) -> DictationContext {
        scopedDictationContextWithAXInfo(
            effectiveLocalOnly: effectiveLocalOnly,
            operationID: operationID,
            documentBundleID: documentBundleID,
            allowEphemeralAXContext: allowEphemeralAXContext
        ).context
    }

    private func scopedDictationContextWithAXInfo(
        effectiveLocalOnly: Bool,
        operationID: UUID? = nil,
        documentBundleID: String? = nil,
        allowEphemeralAXContext: Bool = false
    ) -> (context: DictationContext, hasAXContext: Bool, axBundleID: String?) {
        let localOnly = effectiveLocalOnly || currentSessionConfidentialLocalOnly()
        if localOnly {
            return (DictationContext(language: inputLanguage, vocabulary: [], recentText: ""), false, nil)
        }
        let scopedAXSnapshot: ActiveAppContextSnapshot?
        let axAncestorChain = (activeAppContext?.bundleIdentifier == activeTarget?.bundleIdentifier)
            ? (activeTarget?.ancestorChain ?? [])
            : []
        let axSecureInput = (activeTarget?.isSecure ?? false) || environment.insertionPermissions.isSecureInputEnabled()
        if allowEphemeralAXContext,
           axCursorContextEnabled,
           let opID = operationID,
           let scoped = activeAppContext,
           scoped.operationID == opID,
           ProtectedAppRegistry.allowsSurroundingContextRead(
               bundleIdentifier: scoped.bundleIdentifier,
               optInBundleIDs: axCursorContextAllowedBundleIDs,
               confidentialLocalOnly: false,
               secureEventInputEnabled: axSecureInput,
               ancestorChain: axAncestorChain
           ) {
            scopedAXSnapshot = scoped.snapshot
        } else {
            scopedAXSnapshot = nil
        }

        let trimmedDocBundle = documentBundleID?.trimmingCharacters(in: .whitespacesAndNewlines)
        let nonEmptyDocBundle = (trimmedDocBundle?.isEmpty == false) ? trimmedDocBundle : nil
        let appBundleID = nonEmptyDocBundle
            ?? scopedAXSnapshot?.bundleIdentifier
            ?? (allowEphemeralAXContext ? activeTarget?.bundleIdentifier : nil)
        let hasAppScope = !(appBundleID?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)
        let base = library.dictationContext(
            language: inputLanguage,
            excluding: currentDocumentID,
            includeRecentText: recentDictationContextEnabled && hasAppScope,
            appBundleID: appBundleID
        )
        let mergedRecent = ActiveAppContextReader.cloudRecentText(
            snapshot: scopedAXSnapshot,
            sameAppRecentDictation: base.recentText
        )
        return (
            DictationContext(
                language: base.language,
                vocabulary: base.vocabulary,
                recentText: mergedRecent
            ),
            scopedAXSnapshot?.isSendingSurroundingContext == true,
            scopedAXSnapshot?.bundleIdentifier
        )
    }

    private func startElapsedTimer(token: DictationSessionToken, interimSupported: Bool, effectiveLocalOnly: Bool) {
        elapsedTimerTask?.cancel()
        elapsedTimerTask = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(250))
                guard let self, self.phase == .recording, self.activeToken == token else { break }
                let elapsed = self.recordingStartDate.map { Date().timeIntervalSince($0) } ?? 0
                if case .recording(let opID, _, let partial, let interim, let wantsPartial, let local, let sending) = self.hudPanel.viewModel.state {
                    self.hudPanel.update(
                        .recording(
                            operationID: opID,
                            elapsedSeconds: elapsed,
                            partialText: partial,
                            interimSupported: interim,
                            wantsPartialSubtitle: wantsPartial,
                            confidentialLocalOnly: local || self.currentSessionConfidentialLocalOnly(),
                            sendingAXContext: sending
                        ),
                        targetWindowFrame: self.activeTarget?.windowFrame
                    )
                }
            }
        }
    }

    private func recordProviderHealthError(providerID: STTProviderID, error: Error) {
        let code = ErrorSanitizer.diagnosticCode(for: error)
        providerHealthStatuses[providerID] = code
    }

    private func wireHUDAndResultPopupCallbacks() {
        hudPanel.onCancelSession = { [weak self] _ in
            self?.cancel()
        }
        hudPanel.onRecoverAudio = { [weak self] _ in
            self?.recoverPendingAudio()
        }
        hudPanel.onOpenLibrary = { [weak self] in
            self?.requestedPage = "history"
            NSApp.activate(ignoringOtherApps: true)
        }
        hudPanel.onStartFromPill = { [weak self] in
            self?.begin(fromShortcut: false)
        }

        resultPopup.onManualCopy = { [weak self] text in
            self?.copy(text)
        }
        resultPopup.onRetryRecovery = { [weak self] _ in
            self?.recoverPendingAudio()
        }
        resultPopup.onRegisterShortcuts = { [weak self] copyAndClose, focusEdit, dismiss in
            guard let self else { return false }
            return self.hotkeyEngine.carbonController.installResultPopupShortcuts(
                onCopyAndClose: copyAndClose,
                onFocusEdit: focusEdit,
                onDismiss: dismiss
            )
        }
        resultPopup.onUnregisterShortcuts = { [weak self] in
            self?.hotkeyEngine.carbonController.removeResultPopupShortcuts()
        }
    }
}

private final class AppModelCommitSink: DictationCommitSink, @unchecked Sendable {
    private weak var owner: AppModel?
    private let polishOutcome: PolishOutcome
    private let receipt: RecoveryWAVReceipt
    private let epoch: UInt64

    init(owner: AppModel, polishOutcome: PolishOutcome, receipt: RecoveryWAVReceipt, epoch: UInt64) {
        self.owner = owner
        self.polishOutcome = polishOutcome
        self.receipt = receipt
        self.epoch = epoch
    }

    func commit(_ payload: DictationCommitPayload) async -> DictationCommitOutcome {
        guard let owner else { return .duplicateIgnored }
        return await owner.commitSynchronizedPayload(payload, polishOutcome: polishOutcome, receipt: receipt, epoch: epoch)
    }
}

private final class HistoryRetryCommitSink: DictationCommitSink, @unchecked Sendable {
    private weak var owner: AppModel?
    private let documentID: UUID
    private let recordOperationID: UUID
    private let polishOutcome: PolishOutcome
    private let epoch: UInt64

    init(
        owner: AppModel,
        documentID: UUID,
        recordOperationID: UUID,
        polishOutcome: PolishOutcome,
        epoch: UInt64
    ) {
        self.owner = owner
        self.documentID = documentID
        self.recordOperationID = recordOperationID
        self.polishOutcome = polishOutcome
        self.epoch = epoch
    }

    func commit(_ payload: DictationCommitPayload) async -> DictationCommitOutcome {
        guard let owner else { return .duplicateIgnored }
        return await owner.commitHistoryRetryPayload(
            payload,
            documentID: documentID,
            recordOperationID: recordOperationID,
            polishOutcome: polishOutcome,
            epoch: epoch
        )
    }
}

private struct NoOpAXSurroundingTextBackend: AXSurroundingTextBackend {
    func readSurroundingText(for target: AXTargetSnapshot, maxCharacters: Int) async -> (before: String, after: String)? {
        nil
    }
}

private struct NoOpAXEditObservationBackend: AXEditObservationBackend {
    func observeEditSnapshot(for target: AXTargetSnapshot) async -> AXEditObservationSnapshot? {
        nil
    }
}
