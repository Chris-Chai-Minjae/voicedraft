import Foundation
import VoiceDraftCore

// Explicit operator-invoked provider & QA spike check; accepts paths or spike subcommands, never credential arguments.
@main struct VoiceDraftProbe {
    static func main() async {
        let args = CommandLine.arguments
        if args.count >= 2 {
            switch args[1] {
            case "exp02-vad":
                exit(HotkeySpikeCommand.run())
            case "exp03-matrix":
                exit(InsertionMatrixSpike.run())
            case "termination-probe":
                exit(await TerminationProbeCommand.run())
            default:
                break
            }
        }
        guard args.count == 4, let codexHome = ProcessInfo.processInfo.environment["CODEX_HOME"] else {
            print("Usage: VoiceDraftProbe [exp02-vad | exp03-matrix | termination-probe | AUDIO.wav ~/.config/voicedraft/groq.env /absolute/path/to/codex]")
            exit(2)
        }
        do {
            let clock = ContinuousClock()
            let start = clock.now
            let key = try GroqCredential.load(from: args[2])
            let audio = try Data(contentsOf: URL(fileURLWithPath: args[1]))
            let transcript = try await GroqTranscriber().transcribe(audio: audio, key: key)
            let transcriptionTime = start.duration(to: clock.now)
            let polishStart = clock.now
            let text = try await CodexPolisher(configuration: CodexConfiguration(executable: args[3], home: codexHome))
                .polish(text: transcript, mode: .professional)
            struct Report: Encodable {
                let transcriptionModel = "whisper-large-v3"
                let polishingModel = "gpt-5"
                let transcription: String
                let polished: String
                let transcriptionElapsed: String
                let polishingElapsed: String
            }
            let report = Report(transcription: transcript, polished: text,
                                transcriptionElapsed: transcriptionTime.description,
                                polishingElapsed: polishStart.duration(to: clock.now).description)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            print(String(decoding: try encoder.encode(report), as: UTF8.self))
        } catch {
            fputs("Provider verification failed: \(error.localizedDescription)\n", stderr)
            exit(1)
        }
    }
}
