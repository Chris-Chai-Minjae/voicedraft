@preconcurrency import AVFoundation
import Combine
import Foundation
@preconcurrency import ScreenCaptureKit

enum CaptureSource: String, CaseIterable, Identifiable, Sendable {
    case microphone, system, both
    var id: String { rawValue }
    var title: String {
        switch self { case .microphone: "마이크"; case .system: "시스템 오디오"; case .both: "마이크 + 시스템 오디오" }
    }
}

struct CapturedChunk: Sendable {
    let url: URL
    let source: String
    let offset: Double
    let duration: Double
    let master: Bool
    init(url: URL, source: String, offset: Double, duration: Double, master: Bool) {
        self.url = url; self.source = source; self.offset = offset
        self.duration = duration; self.master = master
    }
}

enum MediaError: LocalizedError {
    case busy, permission, noDisplay, noAudio, invalidFile, invalidInterval, invalidFormat, emptyCapture
    case failed(String)
    var errorDescription: String? {
        switch self {
        case .busy: "녹음이 진행 중이거나 이전 임시 파일이 남아 있습니다. 먼저 중지하고 파일을 보관해 주세요."
        case .permission: "마이크 사용 권한이 없습니다. 시스템 설정의 개인정보 보호 및 보안에서 허용해 주세요."
        case .noDisplay: "녹화할 화면을 찾지 못했습니다. 화면 기록 권한과 디스플레이 연결을 확인해 주세요."
        case .noAudio: "파일에 읽을 수 있는 오디오 트랙이 없습니다."
        case .invalidFile: "가져올 파일은 1 GiB 이하의 일반 로컬 파일이어야 합니다."
        case .invalidInterval: "오디오 분할 시간은 표현 가능한 0초보다 큰 값이어야 합니다."
        case .invalidFormat: "오디오 형식을 변환하지 못했습니다."
        case .emptyCapture: "저장된 오디오 또는 영상 프레임이 없습니다. 입력 장치를 확인해 주세요."
        case .failed(let message): message
        }
    }
}

@MainActor final class MediaCapture: ObservableObject {
    @Published private(set) var recording = false
    @Published private(set) var paused = false
    @Published private(set) var errorMessage: String?
    var onChunk: (@Sendable (CapturedChunk) -> Void)? {
        didSet { session?.setHandler(onChunk) }
    }
    private(set) var videoURL: URL?
    private var directory: URL?
    private var session: MediaCaptureSession?
    private var engine: AVAudioEngine?
    private var stream: SCStream?
    private var starting = false
    private var stopping = false
    private var completed: [CapturedChunk] = []

    func start(source: CaptureSource, includeVideo: Bool = false) async throws {
        guard !starting, !stopping, !recording, directory == nil else { throw MediaError.busy }
        starting = true
        defer { starting = false }
        errorMessage = nil
        do {
            try Task.checkCancellation()
            if source != .system {
                let authorized: Bool
                switch AVCaptureDevice.authorizationStatus(for: .audio) {
                case .authorized: authorized = true
                case .notDetermined: authorized = await AVCaptureDevice.requestAccess(for: .audio)
                default: authorized = false
                }
                guard authorized else { throw MediaError.permission }
            }
            try Task.checkCancellation()
            var display: SCDisplay?
            if source != .microphone || includeVideo {
                let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
                display = content.displays.first { $0.displayID == CGMainDisplayID() } ?? content.displays.first
                guard display != nil else { throw MediaError.noDisplay }
            }
            try Task.checkCancellation()
            let root = try MediaTemporaryDirectory.create(prefix: "VoiceDraft-Capture-")
            directory = root
            let session = try MediaCaptureSession(directory: root, source: source, video: includeVideo ? display : nil)
            self.session = session
            session.setHandler(onChunk)
            session.onFailure = { [weak self] message in
                Task { @MainActor [weak self] in self?.errorMessage = message }
            }
            if source != .system {
                let engine = AVAudioEngine()
                self.engine = engine
                let input = engine.inputNode
                let format = input.outputFormat(forBus: 0)
                guard format.sampleRate > 0, format.channelCount > 0 else { throw MediaError.noAudio }
                input.installTap(onBus: 0, bufferSize: 4096, format: format) { [session] buffer, time in
                    session.receiveMicrophone(buffer, time: time)
                }
                engine.prepare()
            }
            if let display {
                let config = SCStreamConfiguration()
                config.capturesAudio = source != .microphone
                config.excludesCurrentProcessAudio = true
                config.sampleRate = 48000; config.channelCount = 2
                config.width = includeVideo ? session.videoWidth : 2
                config.height = includeVideo ? session.videoHeight : 2
                config.minimumFrameInterval = CMTime(value: 1, timescale: includeVideo ? 30 : 1)
                config.queueDepth = 3
                config.pixelFormat = kCVPixelFormatType_32BGRA
                config.showsCursor = includeVideo
                let filter = SCContentFilter(display: display, excludingWindows: [])
                let stream = SCStream(filter: filter, configuration: config, delegate: session)
                self.stream = stream
                if source != .microphone { try stream.addStreamOutput(session, type: .audio, sampleHandlerQueue: session.queue) }
                if includeVideo { try stream.addStreamOutput(session, type: .screen, sampleHandlerQueue: session.queue) }
            }
            session.begin()
            try engine?.start()
            if let stream { try await stream.startCapture() }
            try Task.checkCancellation()
            videoURL = includeVideo ? root.appendingPathComponent("screen.mp4") : nil
            recording = true; paused = false
        } catch {
            engine?.stop(); engine?.inputNode.removeTap(onBus: 0); engine = nil
            if let stream { try? await stream.stopCapture() }
            stream = nil
            if let session {
                _ = try? await session.finish()
                completed = session.retainedMasters()
            }
            recording = false; paused = false; errorMessage = error.localizedDescription
            throw error
        }
    }

    func setPaused(_ value: Bool) {
        guard recording, !stopping else { return }
        session?.setPaused(value)
        paused = value
    }

    /// The caller must copy returned masters and emitted parts before calling discard().
    func stop() async throws -> [CapturedChunk] {
        guard !starting, !stopping else { throw MediaError.busy }
        guard recording else { return completed }
        stopping = true
        defer { stopping = false; recording = false; paused = false }
        engine?.stop(); engine?.inputNode.removeTap(onBus: 0); engine = nil
        var stopError: Error?
        if let stream {
            do { try await stream.stopCapture() } catch { stopError = error }
        }
        stream = nil
        do {
            if let session { completed = try await session.finish() }
            if let stopError { throw stopError }
            return completed
        } catch {
            completed = session?.retainedMasters() ?? completed
            errorMessage = error.localizedDescription
            throw error
        }
    }

    func discard() throws {
        guard !recording, !starting, !stopping else { throw MediaError.busy }
        if let directory { try FileManager.default.removeItem(at: directory) }
        directory = nil; session = nil; videoURL = nil; completed = []
    }
}
