# VoiceDraft

[한국어](README.md) · [Build from source](#build-from-source) · [License](LICENSE)

VoiceDraft brings dictation and meeting notes together on Apple Silicon Macs. When you dictate “피고가 300만 원을 지급하지 않았다” (“The defendant did not pay three million won”), the app checks whether editing changed the party, amount, or negation. If a check fails, it keeps the original transcript.

| Workflow | Speech recognition | Text processing |
| --- | --- | --- |
| **Local only, zero API keys** | Run Qwen3-ASR-1.7B-8bit or Qwen3-ASR-0.6B-8bit with MLX. If Qwen is unavailable, VoiceDraft automatically tries Apple On-Device. | Keep the transcript as spoken or connect Ollama running on this Mac. |
| **Bring your own keys (BYOK) for professional Korean writing** | Stream with LiveKit Deepgram Nova-3 or Cartesia Ink Whisper, ElevenLabs Scribe, or Cartesia Direct. | Check edits against Korean legal and business terminology. Choose which cloud providers to use. |

For meetings, [FluidAudio](https://github.com/FluidInference/FluidAudio) separates speakers locally. Export **DOCX, PDF, SRT, Markdown, or plain text**. SRT requires timed segments.

## Transcript integrity and privacy

- [ProtectedTokenGuard](Sources/VoiceDraftCore/ProtectedTokenGuard.swift) compares case numbers, statutory references, dates, amounts, and Korean case particles attached to legal parties. If it detects a change in negation, tense, or the speaker’s stance, it falls back to the original transcript. Korean semantic checks skip English conversion mode. These checks cannot correct mistakes already present in the transcript.
- [GuardedPolish](Sources/VoiceDraftCore/GuardedPolish.swift) masks Korean resident registration numbers written with a hyphen, a space, or continuous digits. It restores the original numbers after validating the result. This is automatic for dictation cleanup with Ollama. Enable **클라우드 LLM 전송 전 주민등록번호 마스킹** in Settings for the LiveKit LLM. Text masking covers this processing step only. Cloud speech recognition still sends audio to the provider.
- [ProtectedAppRegistry](Sources/VoiceDraftCore/ProtectedAppRegistry.swift) blocks cursor context capture and automatic insertion for recognized terminals, password managers, secure fields, and Secure Input.
- Switching to local only closes `CloudEgressGate` to new cloud requests and requests cancellation of active operations. Previously transmitted data cannot be recalled. Text edited in local-only mode stays protected when you turn off the global setting.
- If a stream breaks, VoiceDraft [verifies the PCM bytes of the local WAV with SHA-256](Sources/VoiceDraftCore/RecoveryAudioStore.swift) and uses an allowed provider for single-shot recovery of the recording. It discards partial streaming text when using the recovered transcript.
- Folder sync stores plaintext. Locked documents stay out of new uploads. Previously shared audio can remain in the folder while other devices reference it.

## Build from source

Use an Apple Silicon Mac, macOS 14 or later, Swift 6 or later, full Xcode, and the Metal compiler. Your Xcode version may require a newer build host than the app’s deployment target. The first build needs network access for dependencies.

Run these commands from the repository root. If `xcrun metal --version` fails, install the compiler with `xcodebuild -downloadComponent MetalToolchain`.

```sh
xcrun metal --version
./scripts/setup-local-cert.sh
./scripts/build-app.sh
open ./dist/VoiceDraft.app
```

The one-time signing setup generates a local development certificate in a dedicated keychain and asks you to trust it for code signing in your user account. For a test build you can skip certificate setup and use the commands below. macOS may require you to grant permissions again after an ad-hoc rebuild.

```sh
./scripts/build-app.sh --allow-adhoc
open ./dist/VoiceDraft.app
```

The build script compiles and bundles MLX’s `default.metallib`, runs a Metal operation, verifies the signature, and runs the app self-check. Run `swift test` for the full regression suite.

## First run

1. **Grant permissions.** Allow Microphone for recording and Accessibility for automatic insertion. Grant Speech Recognition when using Apple speech recognition.
2. **Choose a shortcut.** To hold Fn (Globe) by itself, set the Globe key action to *Do Nothing* in System Settings under Keyboard and allow Input Monitoring. A regular key combination also works.
3. **Choose local only.** Select and download a Qwen3-ASR model in onboarding or Settings. Dictation does not trigger a Qwen download. Apple On-Device requires local language support. Speaker separation may download its own models on first use.
4. **Try a short sentence.** Use your shortcut in an editor, then compare the transcript with the edited result. For important documents, check the recording as well.

### Optional local cleanup with Ollama

Install [Ollama](https://ollama.com/) and quit any running Ollama server. In one terminal, run `OLLAMA_NO_CLOUD=1 ollama serve`. In another, run `ollama pull qwen3:8b`. The model download requires network access. If you run the menu bar app, [configure the server environment](https://docs.ollama.com/faq#how-do-i-disable-ollamas-cloud-features) and restart Ollama.

Select Ollama for text cleanup in VoiceDraft, enter `http://127.0.0.1:11434`, and choose the installed model name. Local-only mode blocks non-loopback hosts and `:cloud` models. For an incomplete listing, VoiceDraft sends only the model name to `/api/show` to check local metadata. It withholds the transcript if verification fails. Connect only to a local daemon you trust.

### Optional cloud streaming with BYOK

In cloud mode, enter credentials for your chosen providers in Settings and save them to macOS Keychain. For LiveKit, supply the project URL, API key, and secret. **Zero data retention (ZDR) depends on your provider, plan, and agreement.** VoiceDraft requests `enable_logging=false` for ElevenLabs. Verify your account’s retention settings before sending sensitive material.

## Comparing open-source tools

These are representative workflows documented by each project. The table does not rank speed or cover every feature.

| Tool | Example speech engines | Workflow |
| --- | --- | --- |
| VoiceDraft | MLX Qwen3-ASR, Apple On-Device, BYOK streaming | Korean legal text checks, document-level local protection, speaker-labeled minutes and document export |
| [VoiceInk](https://github.com/Beingpax/VoiceInk#readme) | Whisper, Parakeet | macOS dictation with screen context and writing modes |
| [Handy](https://github.com/cjpais/Handy#readme) | Whisper, Parakeet V3 | Offline transcription and shortcut-driven insertion across desktop platforms |
| [FluidVoice](https://github.com/altic-dev/FluidVoice#readme) | Fluid Speech, Apple Speech | On-device text cleanup and searchable meetings with speaker labels |
| [OpenSuperWhisper](https://github.com/Starmel/OpenSuperWhisper#readme) | Whisper, Parakeet | Hold a key or mouse button to record, or queue audio files for transcription |

## License

VoiceDraft source is available under the [MIT License](LICENSE). See [third-party notices](THIRD_PARTY_NOTICES.md) for included components. Separately downloaded models and external services have their own terms.
