import Foundation

public struct ResolvedAppStyle: Equatable, Sendable {
    public let ruleID: UUID?
    public let preset: StylePreset
    public let instruction: String
    public let languageOverride: String?

    public init(
        ruleID: UUID? = nil,
        preset: StylePreset,
        instruction: String,
        languageOverride: String? = nil
    ) {
        self.ruleID = ruleID
        self.preset = preset
        self.instruction = instruction
        self.languageOverride = languageOverride
    }
}

public extension StylePreset {
    var displayTitle: String {
        switch self {
        case .conciseDirect: "간결한 핵심 요약"
        case .casualWithEmoji: "친근한 대화체"
        case .formalBusiness: "격식 있는 비즈니스"
        case .warmSupportive: "따뜻한 공감형"
        case .bilingualMixed: "한영 혼용 유지"
        case .custom: "사용자 문체 프로필"
        }
    }

    var defaultInstruction: String {
        switch self {
        case .conciseDirect:
            return "불필요한 미사여구와 군더더기를 줄이고 핵심 의미가 선명한 간결한 문장으로 다듬으세요."
        case .casualWithEmoji:
            return "친근하고 자연스러운 대화체(해요체)로 다듬고 문맥에 자연스러운 경우에만 절제된 표현을 사용하세요."
        case .formalBusiness:
            return "정중하고 명확한 격식체(합쇼체) 비즈니스 문서 어조로 다듬으세요."
        case .warmSupportive:
            return "상대를 배려하는 따뜻하고 차분한 어조를 유지하며 문장을 자연스럽게 정돈하세요."
        case .bilingualMixed:
            return "한국어 문장 구조 안에서 영어 전문 용어, 약어, 고유명사를 원어 그대로 자연스럽게 유지하세요."
        case .custom:
            return ""
        }
    }
}

public enum AppStyleRuleEngine {
    /// Resolves effective style instructions respecting strict safety precedence:
    /// Verbatim bypasses style. Confidential mode requires explicit local LLM opt-in.
    /// Otherwise priority order: pinned enabled rule -> bundleID-matched enabled rule -> active/default WritingProfile.
    public static func resolve(
        bundleID: String?,
        mode: DictationMode,
        confidentialLocalOnly: Bool,
        rules: [AppStyleRule],
        profiles: [WritingProfile],
        selectedProfileID: String = "",
        allowLocalLLMStyle: Bool = false
    ) -> ResolvedAppStyle? {
        guard (!confidentialLocalOnly || allowLocalLLMStyle), mode != .verbatim else {
            return nil
        }

        let enabledRules = rules.filter(\.enabled)

        if let pinned = enabledRules
            .filter(\.pinned)
            .sorted(by: { $0.updatedAt > $1.updatedAt })
            .first {
            return buildStyle(from: pinned, profiles: profiles)
        }

        let normalizedBundle = ProtectedAppRegistry.normalizedBundleID(bundleID)
        if !normalizedBundle.isEmpty,
           let matchedRule = enabledRules
            .filter({ ProtectedAppRegistry.normalizedBundleID($0.bundleID) == normalizedBundle })
            .sorted(by: { $0.updatedAt > $1.updatedAt })
            .first {
            return buildStyle(from: matchedRule, profiles: profiles)
        }

        if let selectedUUID = UUID(uuidString: selectedProfileID),
           let selectedProfile = profiles.first(where: { $0.id == selectedUUID }),
           !selectedProfile.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ResolvedAppStyle(
                preset: .custom,
                instruction: selectedProfile.instruction,
                languageOverride: selectedProfile.languageOverride
            )
        }

        if let defaultProfile = profiles.first(where: { $0.isDefault }),
           !defaultProfile.instruction.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return ResolvedAppStyle(
                preset: .custom,
                instruction: defaultProfile.instruction,
                languageOverride: defaultProfile.languageOverride
            )
        }

        return nil
    }

    private static func buildStyle(from rule: AppStyleRule, profiles: [WritingProfile]) -> ResolvedAppStyle? {
        var parts: [String] = []
        let presetInstruction = rule.preset.defaultInstruction
        if !presetInstruction.isEmpty {
            parts.append(presetInstruction)
        }
        var languageOverride: String?
        if let profileID = rule.profileID,
           let profile = profiles.first(where: { $0.id == profileID }) {
            let trimmedProfile = profile.instruction.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmedProfile.isEmpty {
                parts.append(trimmedProfile)
            }
            languageOverride = profile.languageOverride
        }
        let custom = rule.customInstruction.trimmingCharacters(in: .whitespacesAndNewlines)
        if !custom.isEmpty {
            parts.append(custom)
        }
        let combined = parts.joined(separator: "\n")
        guard !combined.isEmpty else { return nil }
        return ResolvedAppStyle(
            ruleID: rule.id,
            preset: rule.preset,
            instruction: combined,
            languageOverride: languageOverride
        )
    }
}
