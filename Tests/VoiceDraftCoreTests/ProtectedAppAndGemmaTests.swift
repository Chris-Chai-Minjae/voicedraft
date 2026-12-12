import Foundation
import Testing
@testable import VoiceDraftCore

private actor MockGemmaCredentialStore: CredentialStore {
    let credentials: BYOKCredentials
    init(credentials: BYOKCredentials) { self.credentials = credentials }
    func load() async throws -> BYOKCredentials { credentials }
    func save(_ credentials: BYOKCredentials) async throws {}
    func deleteAll() async throws {}
    func clearMemoryCache() async {}
    func isConfigured(_ slot: ProviderCredentialSlot) async -> Bool { true }
}

private actor ScriptedHTTPTransport: HTTPDataTransport {
    enum Behavior: Sendable {
        case success(String)
        case httpStatus(Int)
        case delayAndSucceed(seconds: Double, text: String)
        case malformedJSON
    }

    private let behavior: Behavior
    private(set) var requestCount = 0
    private(set) var lastRequest: URLRequest?

    init(behavior: Behavior) {
        self.behavior = behavior
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requestCount += 1
        lastRequest = request
        switch behavior {
        case .success(let content):
            let json = #"{"choices":[{"message":{"content":\#(jsonStringLiteral(content))}}]}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
        case .httpStatus(let code):
            let resp = HTTPURLResponse(url: request.url!, statusCode: code, httpVersion: nil, headerFields: nil)!
            return (Data(), resp)
        case .delayAndSucceed(let seconds, let content):
            try await Task.sleep(for: .seconds(seconds))
            let json = #"{"choices":[{"message":{"content":\#(jsonStringLiteral(content))}}]}"#
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data(json.utf8), resp)
        case .malformedJSON:
            let resp = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            return (Data("not-json".utf8), resp)
        }
    }

    private func jsonStringLiteral(_ str: String) -> String {
        let data = try! JSONEncoder().encode(str)
        return String(decoding: data, as: UTF8.self)
    }
}

@Suite struct ProtectedAppAndGemmaTests {
    @Test func protectedAppRegistryBlocksTerminalsPasswordManagersSecureInputAndVSCodeXterm() {
        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.apple.Terminal", secureEventInputEnabled: false, ancestorChain: []) == .terminalApp)
        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.googlecode.iterm2", secureEventInputEnabled: false, ancestorChain: []) == .terminalApp)
        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.mitchellh.ghostty", secureEventInputEnabled: false, ancestorChain: []) == .terminalApp)

        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.1password.1password", secureEventInputEnabled: false, ancestorChain: []) == .passwordManagerApp)
        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.apple.keychainaccess", secureEventInputEnabled: false, ancestorChain: []) == .passwordManagerApp)
        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.bitwarden.desktop", secureEventInputEnabled: false, ancestorChain: []) == .passwordManagerApp)

        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.apple.TextEdit", secureEventInputEnabled: true, ancestorChain: []) == .secureInputEnabled)
        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.apple.Safari", secureEventInputEnabled: false, ancestorChain: [
            AXNodeMetadata(role: "AXTextField", subrole: "AXSecureTextField")
        ]) == .secureTextField)

        // VS Code integrated terminal xterm.js within depth <= 12 must be blocked.
        let xtermChain = [
            AXNodeMetadata(role: "AXTextArea", domClassList: ["xterm-helper-textarea"]),
            AXNodeMetadata(role: "AXGroup", identifier: "workbench.panel.terminal")
        ]
        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.microsoft.VSCode", secureEventInputEnabled: false, ancestorChain: xtermChain) == .terminalAncestorNode)

        // Regular VS Code Monaco editor must NOT be falsely blocked.
        let monacoChain = [
            AXNodeMetadata(role: "AXTextArea", domClassList: ["inputarea", "monaco-mouse-cursor-text"]),
            AXNodeMetadata(role: "AXGroup", identifier: "workbench.parts.editor")
        ]
        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.microsoft.VSCode", secureEventInputEnabled: false, ancestorChain: monacoChain) == nil)

        // Ancestor marker past maxDepth 12 is ignored.
        var deepChain = Array(repeating: AXNodeMetadata(role: "AXGroup"), count: 12)
        deepChain.append(AXNodeMetadata(role: "AXTextArea", domClassList: ["xterm"]))
        #expect(ProtectedAppRegistry.blockReason(bundleIdentifier: "com.microsoft.VSCode", secureEventInputEnabled: false, ancestorChain: deepChain) == nil)
    }

    @Test func axSurroundingContextDefaultsOffAndHardBlocksProtectedApps() {
        #expect(!ProtectedAppRegistry.allowsSurroundingContextRead(
            bundleIdentifier: "com.apple.Notes",
            optInBundleIDs: [],
            confidentialLocalOnly: false,
            secureEventInputEnabled: false
        ))

        #expect(ProtectedAppRegistry.allowsSurroundingContextRead(
            bundleIdentifier: "com.apple.Notes",
            optInBundleIDs: ["com.apple.Notes"],
            confidentialLocalOnly: false,
            secureEventInputEnabled: false
        ))

        // Confidential local-only blocks even explicit opt-in apps.
        #expect(!ProtectedAppRegistry.allowsSurroundingContextRead(
            bundleIdentifier: "com.apple.Notes",
            optInBundleIDs: ["com.apple.Notes"],
            confidentialLocalOnly: true,
            secureEventInputEnabled: false
        ))

        // Protected terminal/password manager blocks even if explicitly added to opt-in set.
        #expect(!ProtectedAppRegistry.allowsSurroundingContextRead(
            bundleIdentifier: "com.apple.Terminal",
            optInBundleIDs: ["com.apple.Terminal"],
            confidentialLocalOnly: false,
            secureEventInputEnabled: false
        ))
        #expect(!ProtectedAppRegistry.allowsSurroundingContextRead(
            bundleIdentifier: "com.1password.1password",
            optInBundleIDs: ["com.1password.1password"],
            confidentialLocalOnly: false,
            secureEventInputEnabled: false
        ))
    }

    @Test func protectedTokenGuardChecksCountAndOrder() {
        let raw = "금액은 5,000원이고 메일은 user@example.com이며 https://example.com/a 및 /tmp/voicedraft-test/file.txt 확인."
        let preserved = "금액은 5000원이고, 메일은 user@example.com이며, https://example.com/a 및 /tmp/voicedraft-test/file.txt를 확인했습니다."
        let reordered = "user@example.com 금액 5000원 https://example.com/a /tmp/voicedraft-test/file.txt"
        let alteredNumber = "금액은 500원이고 메일은 user@example.com이며 https://example.com/a 및 /tmp/voicedraft-test/file.txt"

        #expect(ProtectedTokenGuard.matchesCountAndOrder(raw: raw, polished: preserved))
        #expect(!ProtectedTokenGuard.matchesCountAndOrder(raw: raw, polished: reordered))
        #expect(!ProtectedTokenGuard.matchesCountAndOrder(raw: raw, polished: alteredNumber))
    }

    @Test func gemmaClientStripsThoughtParsesJSONEnforcesGuardAndFallbacks() async {
        let store = MockGemmaCredentialStore(credentials: BYOKCredentials(
            livekitURL: "wss://agent-gateway.livekit.cloud",
            livekitAPIKey: "lk_key",
            livekitAPISecret: "lk_secret"
        ))

        let goodTransport = ScriptedHTTPTransport(behavior: .success(#"<|channel>thought reasoning<channel|>{"text":"계약서 금액 5,000원을 확인했습니다."}"#))
        let goodClient = LiveKitGemmaClient(credentialStore: store, transport: goodTransport)
        let ok = await goodClient.polish(rawTranscript: "계약서 금액 5000원을 확인했습니다", mode: .natural, language: "ko", vocabulary: [], style: "")
        #expect(!ok.usedFallback)
        #expect(ok.fallbackReason == .none)
        #expect(ok.text == "계약서 금액 5,000원을 확인했습니다.")
        #expect(await goodTransport.requestCount == 1)

        // Protected token mismatch falls back to raw and preserves polished candidate for ResultPopup diff.
        let mismatchTransport = ScriptedHTTPTransport(behavior: .success(#"{"text":"계약서 금액 500원을 확인했습니다."}"#))
        let mismatchClient = LiveKitGemmaClient(credentialStore: store, transport: mismatchTransport)
        let mismatch = await mismatchClient.polish(rawTranscript: "계약서 금액 5000원을 확인했습니다", mode: .natural, language: "ko", vocabulary: [], style: "")
        #expect(mismatch.usedFallback)
        #expect(mismatch.fallbackReason == .protectedTokenMismatch)
        #expect(mismatch.text == "계약서 금액 5000원을 확인했습니다")
        #expect(mismatch.polishedCandidate == "계약서 금액 500원을 확인했습니다.")

        // HTTP 500 falls back immediately with 0 retries.
        let http500Transport = ScriptedHTTPTransport(behavior: .httpStatus(500))
        let http500Client = LiveKitGemmaClient(credentialStore: store, transport: http500Transport)
        let errOutcome = await http500Client.polish(rawTranscript: "원문", mode: .natural, language: "ko", vocabulary: [], style: "", deadlineSeconds: 2.2)
        #expect(errOutcome.usedFallback)
        #expect(errOutcome.text == "원문")
        #expect(await http500Transport.requestCount == 1)

        // Malformed JSON falls back immediately with 0 retries.
        let badJSONTransport = ScriptedHTTPTransport(behavior: .malformedJSON)
        let badJSONClient = LiveKitGemmaClient(credentialStore: store, transport: badJSONTransport)
        let badOutcome = await badJSONClient.polish(rawTranscript: "원문", mode: .natural, language: "ko", vocabulary: [], style: "")
        #expect(badOutcome.usedFallback)
        #expect(badOutcome.text == "원문")
        #expect(await badJSONTransport.requestCount == 1)

        // Deadline timeout returns Raw with .llmTimeout and 0 retries.
        let slowTransport = ScriptedHTTPTransport(behavior: .delayAndSucceed(seconds: 2.0, text: #"{"text":"늦음"}"#))
        let slowClient = LiveKitGemmaClient(credentialStore: store, transport: slowTransport)
        let timedOut = await slowClient.polish(rawTranscript: "원문", mode: .natural, language: "ko", vocabulary: [], style: "", deadlineSeconds: 0.12)
        #expect(timedOut.usedFallback)
        #expect(timedOut.fallbackReason == .llmTimeout)
        #expect(timedOut.text == "원문")
        #expect(await slowTransport.requestCount == 1)
    }
}
