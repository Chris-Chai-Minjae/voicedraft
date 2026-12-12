@preconcurrency import AVFoundation
import Foundation
@preconcurrency import ScreenCaptureKit

/// Mutable media state is confined to queue. The mic tap copies samples before enqueueing; SCStream uses the same queue.
final class MediaCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, @unchecked Sendable {
    let queue = DispatchQueue(label: "VoiceDraft.MediaCapture", qos: .userInitiated)
    let videoWidth: Int
    let videoHeight: Int
    var onFailure: (@Sendable (String) -> Void)?
    private var microphone: MediaAudioWriter?
    private var system: MediaAudioWriter?
    private var microphoneConverter = MediaPCMConverter()
    private var systemConverter = MediaPCMConverter()
    private var video: MediaVideoWriter?
    private var timeline = MediaTimeline()
    private var active = false
    private var failure: Error?
    private var finished: [CapturedChunk] = []
    private let microphoneSlots = DispatchSemaphore(value: 16)

    init(directory: URL, source: CaptureSource, video display: SCDisplay?) throws {
        if source != .system { microphone = try MediaAudioWriter(directory: directory, source: "microphone") }
        if source != .microphone { system = try MediaAudioWriter(directory: directory, source: "system") }
        if let display {
            let scale = min(1, 1920.0 / Double(max(display.width, display.height)))
            videoWidth = max(2, Int(Double(display.width) * scale) / 2 * 2)
            videoHeight = max(2, Int(Double(display.height) * scale) / 2 * 2)
            video = try MediaVideoWriter(url: directory.appendingPathComponent("screen.mp4"), width: videoWidth, height: videoHeight)
        } else { videoWidth = 2; videoHeight = 2 }
        super.init()
    }

    private static var now: Double { CMClockGetTime(CMClockGetHostTimeClock()).seconds }
    func begin() { queue.sync { timeline.begin(at: Self.now); active = true } }
    func setHandler(_ handler: (@Sendable (CapturedChunk) -> Void)?) {
        queue.sync { microphone?.onChunk = handler; system?.onChunk = handler }
    }
    func setPaused(_ value: Bool) { queue.sync { timeline.setPaused(value, at: Self.now) } }
    func retainedMasters() -> [CapturedChunk] { queue.sync { finished } }

    func receiveMicrophone(_ buffer: AVAudioPCMBuffer, time: AVAudioTime) {
        guard microphoneSlots.wait(timeout: .now()) == .success else {
            queue.async { self.fail(MediaError.failed("오디오 저장 속도가 입력을 따라가지 못했습니다. 녹음을 중지하고 디스크 상태를 확인해 주세요.")) }
            return
        }
        // AVAudioEngine owns/reuses its tap buffer after this callback returns.
        guard let copy = AVAudioPCMBuffer(pcmFormat: buffer.format, frameCapacity: buffer.frameLength) else {
            microphoneSlots.signal()
            queue.async { self.fail(MediaError.invalidFormat) }; return
        }
        copy.frameLength = buffer.frameLength
        let source = UnsafeMutableAudioBufferListPointer(buffer.mutableAudioBufferList)
        let destination = UnsafeMutableAudioBufferListPointer(copy.mutableAudioBufferList)
        for index in source.indices {
            guard let from = source[index].mData, let to = destination[index].mData else { continue }
            memcpy(to, from, Int(source[index].mDataByteSize))
        }
        let host = time.isHostTimeValid ? AVAudioTime.seconds(forHostTime: time.hostTime) : Self.now
        queue.async { [self] in
            defer { microphoneSlots.signal() }
            guard active, failure == nil,
                  let offset = timeline.offset(at: host, duration: Double(copy.frameLength) / copy.format.sampleRate) else { return }
            do { try microphone?.append(microphoneConverter.convert(copy), at: offset) } catch { fail(error) }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of outputType: SCStreamOutputType) {
        let span = sampleBuffer.duration.seconds
        guard active, failure == nil, sampleBuffer.isValid,
              let offset = timeline.offset(at: sampleBuffer.presentationTimeStamp.seconds,
                                           duration: span.isFinite ? max(0, span) : 0) else { return }
        do {
            switch outputType {
            case .audio:
                let pcm = try MediaPCM.buffer(sampleBuffer)
                try system?.append(systemConverter.convert(pcm), at: offset)
            case .screen:
                if let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
                   let status = attachments.first?[.status] as? Int, status != SCFrameStatus.complete.rawValue { return }
                try video?.append(sampleBuffer, at: offset)
            default: break // macOS 14 mic capture uses AVAudioEngine; other output types are not registered.
            }
        } catch { fail(error) }
    }

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        queue.async { self.fail(error) }
    }
    private func fail(_ error: Error) {
        guard failure == nil else { return }
        failure = error
        onFailure?(error.localizedDescription)
    }

    func finish() async throws -> [CapturedChunk] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async { [self] in
                guard active else {
                    if let failure { continuation.resume(throwing: failure) } else { continuation.resume(returning: finished) }
                    return
                }
                active = false
                let duration = timeline.duration(at: Self.now)
                var masters: [CapturedChunk] = []
                // Finalize both sources even if one failed, retaining every recoverable asset.
                for writer in [microphone, system].compactMap({ $0 }) {
                    do { if let master = try writer.finish(at: duration) { masters.append(master) } } catch { fail(error) }
                }
                finished = masters
                guard let video else { settle(continuation); return }
                video.finish(duration: duration) { [self] result in
                    queue.async {
                        switch result {
                        case .success(let chunk): if let chunk { self.finished.append(chunk) }
                        case .failure(let error): self.fail(error)
                        }
                        self.settle(continuation)
                    }
                }
            }
        }
    }

    private func settle(_ continuation: CheckedContinuation<[CapturedChunk], Error>) {
        if let failure { continuation.resume(throwing: failure) }
        else if finished.isEmpty { continuation.resume(throwing: MediaError.emptyCapture) }
        else { continuation.resume(returning: finished) }
    }
}
