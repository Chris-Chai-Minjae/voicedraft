import Foundation
import Testing
@testable import VoiceDraftCore

@Suite struct AppStyleRuleTests {
    @Test func allPresetsProvideNonEmptyInstructionsAndDisplayTitles() {
        for preset in [StylePreset.conciseDirect, .casualWithEmoji, .formalBusiness, .warmSupportive, .bilingualMixed] {
            #expect(!preset.displayTitle.isEmpty)
            #expect(!preset.defaultInstruction.isEmpty)
        }
    }

    @Test func resolvesPinnedThenBundleThenSelectedOrDefaultProfile() {
        let mailProfile = WritingProfile(name: "메일 기본", instruction: "공손한 메일 문체", isDefault: true)
        let selectedProfile = WritingProfile(name: "보고서", instruction: "개조식 보고 문체", languageOverride: "en")
        let slackRule = AppStyleRule(
            updatedAt: Date(timeIntervalSince1970: 100),
            bundleID: "com.tinyspeck.slackmacgap",
            appName: "Slack",
            preset: .casualWithEmoji
        )
        let pinnedRule = AppStyleRule(
            updatedAt: Date(timeIntervalSince1970: 200),
            bundleID: "com.apple.Notes",
            appName: "Notes",
            preset: .conciseDirect,
            customInstruction: "핵심만 2줄",
            pinned: true
        )

        // 1. Pinned rule overrides even when bundleID matches Slack.
        let pinnedResolved = AppStyleRuleEngine.resolve(
            bundleID: "com.tinyspeck.slackmacgap",
            mode: .natural,
            confidentialLocalOnly: false,
            rules: [slackRule, pinnedRule],
            profiles: [mailProfile, selectedProfile],
            selectedProfileID: selectedProfile.id.uuidString
        )
        #expect(pinnedResolved?.ruleID == pinnedRule.id)
        #expect(pinnedResolved?.preset == .conciseDirect)
        #expect(pinnedResolved?.instruction.contains("핵심만 2줄") == true)

        // 2. Unpinned bundleID matches Slack when pinned rule is disabled.
        var disabledPinned = pinnedRule
        disabledPinned.enabled = false
        let bundleResolved = AppStyleRuleEngine.resolve(
            bundleID: "com.tinyspeck.slackmacgap",
            mode: .natural,
            confidentialLocalOnly: false,
            rules: [slackRule, disabledPinned],
            profiles: [mailProfile, selectedProfile],
            selectedProfileID: selectedProfile.id.uuidString
        )
        #expect(bundleResolved?.ruleID == slackRule.id)
        #expect(bundleResolved?.preset == .casualWithEmoji)

        // 3. Unknown app falls back to selectedProfileID, then default profile.
        let profileResolved = AppStyleRuleEngine.resolve(
            bundleID: "com.unknown.app",
            mode: .natural,
            confidentialLocalOnly: false,
            rules: [slackRule],
            profiles: [mailProfile, selectedProfile],
            selectedProfileID: selectedProfile.id.uuidString
        )
        #expect(profileResolved?.preset == .custom)
        #expect(profileResolved?.instruction == "개조식 보고 문체")
        #expect(profileResolved?.languageOverride == "en")

        let defaultResolved = AppStyleRuleEngine.resolve(
            bundleID: "com.unknown.app",
            mode: .natural,
            confidentialLocalOnly: false,
            rules: [slackRule],
            profiles: [mailProfile, selectedProfile],
            selectedProfileID: ""
        )
        #expect(defaultResolved?.instruction == "공손한 메일 문체")
    }

    @Test func verbatimAndConfidentialLocalOnlyAlwaysBypassStyleInjection() {
        let pinnedRule = AppStyleRule(
            bundleID: "com.tinyspeck.slackmacgap",
            appName: "Slack",
            preset: .formalBusiness,
            pinned: true,
            enabled: true
        )
        let profile = WritingProfile(name: "기본", instruction: "항상 적용", isDefault: true)

        #expect(
            AppStyleRuleEngine.resolve(
                bundleID: "com.tinyspeck.slackmacgap",
                mode: .verbatim,
                confidentialLocalOnly: false,
                rules: [pinnedRule],
                profiles: [profile],
                selectedProfileID: profile.id.uuidString
            ) == nil
        )
        #expect(
            AppStyleRuleEngine.resolve(
                bundleID: "com.tinyspeck.slackmacgap",
                mode: .natural,
                confidentialLocalOnly: true,
                rules: [pinnedRule],
                profiles: [profile],
                selectedProfileID: profile.id.uuidString
            ) == nil
        )
    }
}
