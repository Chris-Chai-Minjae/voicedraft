// Portions adapted from humanitas-labs/parrot (Sources/ParrotCore/App/LatencyLog.swift @ 473bdee11c017cac084af24d63381207d7a3437b)
// Copyright (c) 2026 Humanitas Labs
// Licensed under MIT — see THIRD_PARTY_NOTICES.md
// Modified for VoiceDraft: central secret/path/transcript ErrorSanitizer and zero-PII latency formatting.

import Foundation

public enum ErrorSanitizer {
    public static func sanitize(_ raw: String) -> String {
        var output = raw
        let patterns: [(String, String)] = [
            ("Bearer\\s+[A-Za-z0-9._~+/=-]+", "Bearer [REDACTED]"),
            ("eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+", "[REDACTED_JWT]"),
            ("\\b(?:gsk_|sk_|sk-|lk_|cartesia_|el_)[A-Za-z0-9._-]{8,}", "[REDACTED_KEY]"),
            ("X-VoiceDraft-PIN\\s*:\\s*\\S+", "X-VoiceDraft-PIN: [REDACTED]"),
            ("\\bpin\\s*[:=]\\s*[^\\s\"'<>&;]+", "pin=[REDACTED]"),
            ("\\?[^\\s\"'<>]+", "?[REDACTED_QUERY]"),
            ("file://[^\\s\"'<>]+", "[REDACTED_PATH]"),
            ("/(?:Users|var|private|tmp|Library|Applications)/[^\\s\"'<>]+", "[REDACTED_PATH]")
        ]
        for (pattern, replacement) in patterns {
            if let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) {
                let range = NSRange(output.startIndex..<output.endIndex, in: output)
                output = regex.stringByReplacingMatches(in: output, options: [], range: range, withTemplate: replacement)
            }
        }
        return output
    }

    public static func diagnosticCode(for error: any Error) -> String {
        if error is CancellationError {
            return "CANCELLED"
        }
        if let draftError = error as? VoiceDraftError {
            switch draftError {
            case .emptyAudio: return "AUDIO_EMPTY"
            case .uploadTooLarge: return "UPLOAD_TOO_LARGE"
            case .invalidResponse: return "INVALID_RESPONSE"
            case .emptyTranscript: return "EMPTY_TRANSCRIPT"
            case .incompleteResponse: return "INCOMPLETE_RESPONSE"
            case .http(let status): return "HTTP_\(status)"
            }
        }
        if let sttError = error as? STTProviderError {
            switch sttError {
            case .httpStatus(let status): return "HTTP_\(status)"
            case .modelDenied: return "MODEL_DENIED"
            case .invalidHost: return "INVALID_HOST"
            case .missingCredentials: return "MISSING_CREDENTIALS"
            case .providerDisabled: return "PROVIDER_DISABLED"
            case .protocolError(let code, _): return code.map { "PROTO_\($0)" } ?? "PROTO_ERROR"
            case .localOnlyBlocked: return "LOCAL_ONLY_BLOCKED"
            case .localModelNotInstalled: return "LOCAL_MODEL_NOT_INSTALLED"
            case .connectionTimeout: return "CONNECT_TIMEOUT"
            case .finalizeTimeout: return "FINALIZE_TIMEOUT"
            case .sendQueueOverflow: return "SEND_QUEUE_OVERFLOW"
            case .transportDropped: return "TRANSPORT_DROPPED"
            case .emptyTranscript: return "EMPTY_TRANSCRIPT"
            case .invalidWAVIntegrity: return "WAV_INTEGRITY_ERROR"
            case .batchUnsupported: return "BATCH_UNSUPPORTED"
            case .streamingUnsupported: return "STREAMING_UNSUPPORTED"
            }
        }
        if let workspaceError = error as? WorkspaceError {
            switch workspaceError {
            case .unsupportedVersion: return "WORKSPACE_VERSION"
            case .invalidArchive: return "WORKSPACE_INVALID"
            case .storageUnavailable: return "STORAGE_UNAVAILABLE"
            case .invalidAsset: return "INVALID_ASSET"
            case .missingAsset: return "MISSING_ASSET"
            case .emptyInput: return "EMPTY_INPUT"
            case .assetsBusy: return "ASSETS_BUSY"
            }
        }
        if let credentialError = error as? GroqCredential.CredentialError {
            switch credentialError {
            case .unreadable: return "CREDENTIAL_UNREADABLE"
            case .invalid: return "CREDENTIAL_INVALID"
            case .unsafeFile: return "CREDENTIAL_UNSAFE_FILE"
            }
        }
        if let llmError = error as? LLMProviderError {
            switch llmError {
            case .missingCredentials: return "LLM_MISSING_CREDENTIALS"
            case .invalidHost: return "LLM_INVALID_HOST"
            case .httpStatus(let code): return "LLM_HTTP_\(code)"
            case .timedOut: return "LLM_TIMEOUT"
            case .invalidResponse: return "LLM_INVALID_RESPONSE"
            case .visionUnsupported: return "LLM_VISION_UNSUPPORTED"
            case .localOnlyBlocked: return "LOCAL_ONLY_BLOCKED"
            case .guardRejected: return "LLM_GUARD_REJECTED"
            }
        }
        if let polishError = error as? CodexPolisher.PolishError {
            switch polishError {
            case .timeout: return "CODEX_TIMEOUT"
            case .failed(let code): return "CODEX_EXIT_\(code)"
            case .unsafeExecutable: return "CODEX_UNSAFE_EXECUTABLE"
            }
        }
        if let vaultError = error as? VaultCryptoError {
            switch vaultError {
            case .invalidKeyLength: return "VAULT_INVALID_KEY"
            case .notEncryptedArchive: return "VAULT_NOT_ENCRYPTED"
            case .unsupportedVersion: return "VAULT_UNSUPPORTED_VERSION"
            case .corruptedArchive: return "VAULT_CORRUPTED"
            case .authenticationFailed: return "VAULT_AUTH_FAILED"
            case .missingVaultKey: return "VAULT_KEY_MISSING"
            case .encryptionFailed: return "VAULT_ENCRYPT_FAILED"
            }
        }
        if let lanError = error as? LANShareError {
            switch lanError {
            case .disabledByDefault: return "LAN_SHARE_DISABLED"
            case .confidentialBlocked: return "LAN_SHARE_CONFIDENTIAL"
            case .tlsIdentityRequired: return "LAN_TLS_IDENTITY_REQUIRED"
            case .tlsSetupFailed: return "LAN_TLS_SETUP_FAILED"
            case .pinExpired: return "LAN_PIN_EXPIRED"
            case .pinLockedOut: return "LAN_PIN_LOCKED"
            case .pinAlreadyUsed: return "LAN_PIN_USED"
            }
        }
        if let urlError = error as? URLError {
            switch urlError.code {
            case .notConnectedToInternet, .networkConnectionLost: return "NETWORK_OFFLINE"
            case .timedOut: return "NETWORK_TIMEOUT"
            case .cannotFindHost, .cannotConnectToHost: return "HOST_UNREACHABLE"
            case .serverCertificateUntrusted, .secureConnectionFailed: return "TLS_ERROR"
            default: return "URL_\(urlError.errorCode)"
            }
        }
        return "INTERNAL_ERROR"
    }

    public static func userMessage(for error: any Error) -> String {
        let code = diagnosticCode(for: error)
        if let draftError = error as? VoiceDraftError, let description = draftError.errorDescription {
            return "\(description) [\(code)]"
        }
        if let workspaceError = error as? WorkspaceError, let description = workspaceError.errorDescription {
            return "\(description) [\(code)]"
        }
        if let vaultError = error as? VaultCryptoError, let description = vaultError.errorDescription {
            return "\(description) [\(code)]"
        }
        if let lanError = error as? LANShareError, let description = lanError.errorDescription {
            return "\(description) [\(code)]"
        }
        if let credentialError = error as? GroqCredential.CredentialError, let description = credentialError.errorDescription {
            return "\(description) [\(code)]"
        }
        if let polishError = error as? CodexPolisher.PolishError, let description = polishError.errorDescription {
            return "\(description) [\(code)]"
        }
        if let llmError = error as? LLMProviderError {
            switch llmError {
            case .missingCredentials:
                return "AI 다듬기 API 키가 설정되지 않았습니다. 설정에서 키를 확인해 주세요. [\(code)]"
            case .invalidHost:
                return "허용되지 않은 LiveKit 호스트 주소입니다. [\(code)]"
            case .httpStatus(401), .httpStatus(403):
                return "AI 다듬기 인증에 실패했습니다. 설정에서 키를 확인해 주세요. [\(code)]"
            case .httpStatus:
                return "AI 다듬기 요청에 실패했습니다. 다시 시도해 주세요. [\(code)]"
            case .timedOut:
                return "AI 다듬기 응답 시간이 초과되었습니다. [\(code)]"
            case .invalidResponse:
                return "AI 다듬기 응답 형식을 해석하지 못했습니다. [\(code)]"
            case .visionUnsupported:
                return "선택한 AI 모델은 이미지 첨부를 지원하지 않습니다. [\(code)]"
            case .localOnlyBlocked:
                return "로컬 전용 모드에서는 외부 클라우드 AI 호출이 차단됩니다. [\(code)]"
            case .guardRejected:
                return "숫자·핵심 표현 보호 검사로 원문을 유지했습니다. [\(code)]"
            }
        }
        if let sttError = error as? STTProviderError {
            switch sttError {
            case .httpStatus(401), .httpStatus(403):
                return "제공자 인증에 실패했습니다. 설정에서 API 키를 확인해 주세요. [\(code)]"
            case .httpStatus(404):
                return "요청한 음성 인식 모델을 찾을 수 없습니다. 설정을 확인해 주세요. [\(code)]"
            case .httpStatus:
                return "음성 인식 서버가 요청을 거절했습니다. 다시 시도하거나 설정을 확인해 주세요. [\(code)]"
            case .modelDenied:
                return "선택한 모델은 한국어 정확도 문제로 차단되어 있습니다. 다른 모델을 선택해 주세요. [\(code)]"
            case .invalidHost:
                return "허용되지 않은 LiveKit 호스트 주소입니다. 설정을 확인해 주세요. [\(code)]"
            case .missingCredentials:
                return "API 키가 설정되지 않았습니다. 설정에서 키를 입력하거나 로컬 전용 모드를 사용해 주세요. [\(code)]"
            case .providerDisabled:
                return "오류로 인해 해당 음성 인식 제공자가 일시 비활성화되었습니다. 설정에서 키를 확인해 주세요. [\(code)]"
            case .protocolError:
                return "음성 인식 연결 프로토콜 오류가 발생했습니다. 녹음은 안전하게 보관됩니다. [\(code)]"
            case .localOnlyBlocked:
                return "로컬 전용 모드에서는 외부 클라우드 전송이 차단됩니다. [\(code)]"
            case .localModelNotInstalled:
                return "로컬 음성 인식 모델이 설치되지 않았습니다. 모델을 설치하거나 Apple 온디바이스를 선택해 주세요. [\(code)]"
            case .connectionTimeout, .finalizeTimeout, .sendQueueOverflow, .transportDropped:
                return "네트워크 연결이 불안정합니다. 로컬 복구 오디오로 다시 시도할 수 있습니다. [\(code)]"
            case .emptyTranscript:
                return "음성을 인식하지 못했습니다. 마이크와 입력 장치를 확인해 주세요. [\(code)]"
            case .invalidWAVIntegrity:
                return "복구 오디오 파일 무결성 확인에 실패했습니다. [\(code)]"
            case .batchUnsupported, .streamingUnsupported:
                return "선택한 제공자가 해당 모드를 지원하지 않습니다. [\(code)]"
            }
        }
        if error is CancellationError {
            return "작업이 취소되었습니다. [\(code)]"
        }
        if error is URLError {
            return "네트워크 연결을 확인한 뒤 다시 시도해 주세요. [\(code)]"
        }
        return "작업을 완료하지 못했습니다. 다시 시도해 주세요. [\(code)]"
    }
}

public enum LatencyLog {
    public static func format(
        releaseToTextMs: Int,
        audioSeconds: Double,
        firstSampleMs: Int? = nil,
        provider: String
    ) -> String {
        let clampedMs = max(0, releaseToTextMs)
        let clampedAudio = max(0, audioSeconds)
        let safeProvider = provider
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .filter { $0.isLetter || $0.isNumber || $0 == "_" || $0 == "-" || $0 == "/" }
        let formattedAudio = String(format: "%.1fs", clampedAudio)
        if let firstSampleMs {
            return "⏱ \(clampedMs)ms release->text · \(formattedAudio) audio · press->firstSample \(max(0, firstSampleMs))ms · provider=\(safeProvider)"
        }
        return "⏱ \(clampedMs)ms release->text · \(formattedAudio) audio · provider=\(safeProvider)"
    }
}
