import Foundation

public enum DictationMode: String, CaseIterable, Identifiable, Sendable {
    case verbatim, natural, professional, english

    public var id: String { rawValue }
    public var title: String {
        switch self {
        case .verbatim: "전사 그대로"
        case .natural: "자연스럽게"
        case .professional: "업무 문장"
        case .english: "영어로 번역"
        }
    }
    public var instruction: String {
        switch self {
        case .verbatim: ""
        case .natural: "원래 언어와 한영 혼용을 유지하며 말버릇과 반복만 정리하고, 자연스러운 문장과 문단으로 다듬으세요."
        case .professional: "원래 언어를 유지하며 간결하고 정중한 업무 문장으로 다듬으세요."
        case .english: "의미를 빠뜨리지 않고 자연스러운 영어로 번역하세요."
        }
    }
}

public enum VoiceDraftError: Error, Equatable, LocalizedError, Sendable {
    case emptyAudio, uploadTooLarge, invalidResponse, emptyTranscript, incompleteResponse
    case http(Int)

    public var errorDescription: String? {
        switch self {
        case .emptyAudio: "녹음된 오디오가 없습니다."
        case .uploadTooLarge: "오디오가 API 업로드 한도(25 MB)를 초과했습니다. 녹음을 나누어 주세요."
        case .invalidResponse: "AI 응답을 읽지 못했습니다. 녹음은 다시 시도할 때까지 보관됩니다."
        case .emptyTranscript: "음성을 인식하지 못했습니다. 마이크와 입력 장치를 확인해 주세요."
        case .incompleteResponse: "문장 다듬기가 완료되지 않았습니다. 원문을 확인해 주세요."
        case .http(401): "API 키를 확인해 주세요."
        case .http(429): "API 사용 한도 또는 잔액을 확인한 뒤 다시 시도해 주세요."
        case .http(let status): "AI 요청에 실패했습니다 (HTTP \(status)). 다시 시도할 수 있습니다."
        }
    }
}
