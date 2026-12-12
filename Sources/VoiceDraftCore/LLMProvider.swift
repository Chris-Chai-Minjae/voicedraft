import Foundation

public enum LLMProviderError: Error, Equatable, Sendable {
    case missingCredentials
    case invalidHost
    case httpStatus(Int)
    case timedOut
    case invalidResponse
    case visionUnsupported
    case localOnlyBlocked
    case guardRejected(FallbackReason, candidate: String)
}

public protocol LLMProvider: Sendable {
    var id: LLMProviderID { get }
    var supportsVision: Bool { get }
    func polish(text: String, mode: DictationMode, context: DictationContext, style: String) async throws -> String
    func generate(task: String, input: String, images: [URL]) async throws -> String
}
