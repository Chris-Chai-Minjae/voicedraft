@preconcurrency import FluidAudio
import Foundation

struct SpeakerSpan: Sendable {
    let start: Double
    let end: Double
    let speaker: String
}

actor DiarizationService {
    private var models: OfflineDiarizerModels?
    private var preparation: Task<OfflineDiarizerModels, Error>?

    /// Loading/downloading happens only through an explicit prepare() or speakers(for:) call.
    func prepare() async throws {
        try Task.checkCancellation()
        if models != nil { return }
        if let preparation {
            models = try await preparation.value
            try Task.checkCancellation()
            return
        }
        let preparation = Task { try await OfflineDiarizerModels.load() }
        self.preparation = preparation
        defer { self.preparation = nil }
        models = try await preparation.value
        try Task.checkCancellation()
    }

    func speakers(for url: URL) async throws -> [SpeakerSpan] {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        guard url.isFileURL, FileManager.default.fileExists(atPath: url.path) else { throw MediaError.invalidFile }
        try await prepare()
        guard let models else { throw MediaError.failed("화자 분리 모델을 불러오지 못했습니다.") }
        try Task.checkCancellation()
        // A manager per operation avoids reentrant actor calls mutating a shared manager during an await.
        let manager = OfflineDiarizerManager()
        manager.initialize(models: models)
        let result = try await manager.process(url)
        try Task.checkCancellation()
        return try result.segments.map { segment in
            let start = Double(segment.startTimeSeconds), end = Double(segment.endTimeSeconds)
            guard start.isFinite, end.isFinite, start >= 0, end >= start, !segment.speakerId.isEmpty else {
                throw MediaError.failed("화자 분리 모델에서 유효하지 않은 구간을 반환했습니다.")
            }
            return SpeakerSpan(start: start, end: end, speaker: segment.speakerId)
        }.sorted { $0.start == $1.start ? $0.end < $1.end : $0.start < $1.start }
    }
}
