import Foundation
import Testing
@testable import VoiceDraftCore

@Suite struct CodexAndCredentialTests {
    @Test(arguments: ["GROQ_API_KEY=synthetic-only", "export GROQ_API_KEY='synthetic-only' # comment",
                      "OTHER=ignored\nGROQ_API_KEY=\"synthetic-only\"\n"])
    func parsesOnlyTheNamedCredential(contents: String) throws {
        #expect(try GroqCredential.parse(contents) == "synthetic-only")
    }
    @Test(arguments: ["", "GROQ_API_KEY=", "GROQ_API_KEY='unterminated", "GROQ_API_KEY=a\nGROQ_API_KEY=b"])
    func malformedCredentialsFailClosed(contents: String) {
        #expect(throws: GroqCredential.CredentialError.invalid) { try GroqCredential.parse(contents) }
    }
    @Test func invocationUsesGPT5AndExistingAuthWithoutConfigOrSessionHistory() {
        let arguments = CodexInvocation.arguments(output: "/tmp/result", schema: "/tmp/schema", instructions: "/tmp/instructions")
        #expect(arguments.contains("gpt-5"))
        #expect(arguments.contains("--ignore-user-config"))
        #expect(arguments.contains("--ephemeral"))
        #expect(arguments.contains("read-only"))
        #expect(arguments.last == "-")
        #expect(arguments.contains("shell_tool"))
    }
    @Test func polishAcceptsOnlyStructuredNonemptyText() throws {
        #expect(try CodexInvocation.decode(Data(#"{"text":"안녕하세요."}"#.utf8)) == "안녕하세요.")
        #expect(throws: VoiceDraftError.invalidResponse) { try CodexInvocation.decode(Data("partial".utf8)) }
        #expect(throws: VoiceDraftError.invalidResponse) { try CodexInvocation.decode(Data(#"{"text":" "}"#.utf8)) }
    }
    @Test func verbatimNeverLaunchesCodex() async throws {
        let polisher = CodexPolisher(configuration: CodexConfiguration(executable: "/does/not/exist", home: "/does/not/exist"))
        #expect(try await polisher.polish(text: "제이컷인가? Can you check?", mode: .verbatim,
                                         context: DictationContext(vocabulary: ["J컷"]), style: "정중하게") == "제이컷인가? Can you check?")
    }
    @Test func mixedPolishCarriesGlossaryAndStyleThroughTheRealProcess() async throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("VoiceDraft-Mixed-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let executable = root.appendingPathComponent("codex")
        let script = #"""
        #!/bin/sh
        output=
        while [ "$#" -gt 0 ]; do
            if [ "$1" = "--output-last-message" ]; then shift; output="$1"; fi
            shift
        done
        cat > "$CODEX_HOME/request.txt"
        printf '%s' '{"text":"J컷인가 P컷인가 있잖아."}' > "$output"
        """#
        try Data(script.utf8).write(to: executable)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: executable.path)
        let original = "제이컷인가 픽컷인가 있잖아.\nCan you check the API?"
        let value = try await CodexPolisher(configuration: CodexConfiguration(executable: executable.path, home: root.path))
            .polish(text: original, mode: .natural,
                    context: DictationContext(vocabulary: ["J컷", "P컷", "API"], recentText: "PrismFlow에서 편집했어요."),
                    style: "간결하게\n문단 구분")
        #expect(value == "J컷인가 P컷인가 있잖아.")
        let request = try String(contentsOf: root.appendingPathComponent("request.txt"), encoding: .utf8)
        let json = try #require(request.split(separator: "\n").first { $0.hasPrefix("{") })
        struct Context: Decodable { let spokenLanguages: [String]; let vocabulary: [String]; let recentText: String }
        struct Input: Decodable { let transcript: String; let context: Context; let style: String }
        let input = try JSONDecoder().decode(Input.self, from: Data(json.utf8))
        #expect(input.transcript == original)
        #expect(input.context.vocabulary == ["J컷", "P컷", "API"])
        #expect(input.context.spokenLanguages == ["ko", "en"])
        #expect(input.context.recentText == "PrismFlow에서 편집했어요.")
        #expect(input.style == "간결하게\n문단 구분")
    }
}
