# VoiceDraft

[English](README.en.md) · [소스 빌드](#소스-빌드) · [라이선스](LICENSE)

VoiceDraft는 Apple Silicon Mac에서 한국어 받아쓰기와 회의록을 한곳에서 관리하는 앱입니다. **“피고가 300만 원을 지급하지 않았다”**를 다듬을 때 당사자, 금액 또는 부정 표현이 바뀌는지 검사합니다. 위험한 변경을 감지하면 전사 원문을 남깁니다.

| 사용 방식 | 음성 인식 | 문장 다듬기 |
| --- | --- | --- |
| **API 키 0개 · 로컬 전용** | MLX로 Qwen3-ASR-1.7B-8bit 또는 0.6B-8bit를 실행합니다. Qwen을 사용할 수 없으면 Apple On-Device로 자동 전환합니다. | 원문을 그대로 쓰거나 이 Mac의 Ollama를 연결합니다. |
| **한국어 전문 문서 · BYOK** | 개인 키로 LiveKit의 Deepgram Nova-3 또는 Cartesia Ink Whisper, ElevenLabs Scribe, Cartesia Direct를 사용합니다. | 한국어 법률·업무 문서에 맞춘 검사를 적용합니다. 클라우드 사용 범위는 사용자가 선택합니다. |

회의 음성은 [FluidAudio](https://github.com/FluidInference/FluidAudio)로 Mac에서 화자를 구분합니다. 회의록을 **DOCX, PDF, SRT, Markdown, 일반 텍스트**로 내보낼 수 있습니다. SRT에는 시간 정보가 있는 구간이 필요합니다.

## 원문과 기밀 정보 보호

- [ProtectedTokenGuard](Sources/VoiceDraftCore/ProtectedTokenGuard.swift)는 사건번호, 법령 조문, 날짜, 금액과 법률 당사자의 격조사를 대조합니다. 부정의 극성, 시제, 태도어가 달라졌다고 판단하면 원문으로 돌아갑니다. 한국어 의미 규칙은 영어 변환 모드에서 제외됩니다. 이 검사는 음성 인식 단계에서 생긴 오류까지 잡아내지는 못합니다.
- [GuardedPolish](Sources/VoiceDraftCore/GuardedPolish.swift)는 하이픈, 공백, 연속 숫자로 표기한 주민등록번호를 마스킹하고, 검증을 통과한 결과에 원문 번호를 복원합니다. Ollama로 받아쓰기를 다듬을 때 자동 적용됩니다. LiveKit LLM에는 설정에서 **클라우드 LLM 전송 전 주민등록번호 마스킹**을 켜세요. 마스킹 범위는 해당 텍스트 처리 단계에 한정됩니다. 클라우드 음성 인식을 선택하면 음성이 제공자에게 전송됩니다.
- [ProtectedAppRegistry](Sources/VoiceDraftCore/ProtectedAppRegistry.swift)는 터미널, 비밀번호 관리자, 보안 입력란, Secure Input을 감지해 주변 문맥 읽기와 자동 입력을 차단합니다.
- `CloudEgressGate`는 로컬 전용 모드로 전환하면 새 클라우드 요청을 막고 진행 중인 작업의 취소를 요청합니다. 이미 전송한 데이터는 회수할 수 없습니다. 로컬 전용 상태에서 편집한 원문은 전역 설정을 꺼도 보호됩니다.
- 스트리밍이 끊기면 [로컬 WAV의 PCM 바이트를 SHA-256으로 검증](Sources/VoiceDraftCore/RecoveryAudioStore.swift)하고, 허용된 경로로 전체 녹음을 한 번에 재전사합니다. 부분 전사와 복구 결과를 이어 붙이지 않습니다.
- 폴더 동기화는 평문입니다. 잠긴 문서는 공유 대상에서 빠집니다. 다른 기기가 참조하는 기존 공유 음성은 잠금 후에도 남을 수 있습니다.

## 소스 빌드

Apple Silicon Mac, macOS 14 이상, Swift 6 이상, 전체 Xcode와 Metal 컴파일러가 필요합니다. 최신 Xcode가 요구하는 빌드 호스트 버전은 앱의 최소 실행 버전보다 높을 수 있습니다. 첫 빌드에는 의존성을 받기 위한 네트워크 연결이 필요합니다.

저장소 루트에서 다음 명령을 실행하세요. `xcrun metal --version`이 실패하면 `xcodebuild -downloadComponent MetalToolchain`으로 Metal 도구를 설치하세요.

```sh
xcrun metal --version
./scripts/setup-local-cert.sh
./scripts/build-app.sh
open ./dist/VoiceDraft.app
```

첫 번째 서명 설정은 전용 Keychain에 로컬 개발 인증서를 만들고 사용자 계정에서 코드 서명을 신뢰하도록 요청합니다. 인증서 설정을 건너뛰는 테스트 빌드에는 다음 명령을 사용하세요. 임시 서명으로 다시 빌드하면 macOS 권한을 다시 부여해야 할 수 있습니다.

```sh
./scripts/build-app.sh --allow-adhoc
open ./dist/VoiceDraft.app
```

빌드 스크립트는 MLX에 필요한 `default.metallib`를 컴파일해 앱에 넣고 Metal 연산, 서명, 앱 자체 검사를 실행합니다. 전체 회귀 테스트는 `swift test`로 실행합니다.

## 처음 사용하기

1. **권한을 설정합니다.** 마이크를 허용하세요. 자동 입력에는 손쉬운 사용이 필요합니다. Apple 음성 인식을 사용할 때는 음성 인식 권한도 허용하세요.
2. **단축키를 정합니다.** Fn(Globe)만 길게 누르려면 시스템 설정의 키보드에서 지구본 키 동작을 ‘아무 작업 안 함’으로 바꾸고 입력 모니터링을 허용하세요. 일반 키 조합도 쓸 수 있습니다.
3. **로컬 전용을 선택합니다.** 온보딩이나 설정에서 Qwen3-ASR 모델을 선택하고 다운로드하세요. 받아쓰기 도중에는 Qwen 모델을 내려받지 않습니다. Apple On-Device는 해당 언어의 온디바이스 지원이 필요합니다. 화자 분리 모델도 처음 사용할 때 내려받을 수 있습니다.
4. **짧은 문장으로 확인합니다.** 편집기에서 단축키를 누르고 말한 뒤 원문과 결과를 대조하세요. 중요한 문서는 녹음과도 대조하세요.

### 선택 사항 · Ollama

[Ollama](https://ollama.com/)를 설치하세요. 이미 실행 중인 서버를 종료한 뒤 터미널 하나에서 `OLLAMA_NO_CLOUD=1 ollama serve`를 실행하고, 다른 터미널에서 `ollama pull qwen3:8b`를 실행하세요. 모델 다운로드에는 네트워크가 필요합니다. 메뉴 막대 앱으로 실행한다면 [공식 설정 안내](https://docs.ollama.com/faq#how-do-i-disable-ollamas-cloud-features)에 따라 서버 쪽 환경 변수를 설정하고 Ollama를 재시작하세요.

VoiceDraft의 문장 다듬기에서 Ollama를 선택하고 `http://127.0.0.1:11434`와 설치한 모델명을 입력하세요. 로컬 전용에서는 loopback 이외의 주소와 `:cloud` 모델을 차단합니다. 설치 목록이 불완전하면 모델명만 `/api/show`로 보내 로컬 메타데이터를 확인합니다. 확인할 수 없으면 원문을 보내지 않습니다. 신뢰할 수 있는 로컬 데몬만 연결하세요.

### 선택 사항 · 클라우드와 BYOK

클라우드 모드에서 사용할 제공자의 키만 설정에 입력해 macOS Keychain에 저장하세요. LiveKit에는 프로젝트 URL과 API 키·시크릿을 사용합니다. **ZDR(데이터 무보관) 적용 범위는 제공자, 요금제, 계약에 따라 다릅니다.** ElevenLabs 요청에는 `enable_logging=false`를 지정합니다. 민감한 자료를 전송하기 전에 해당 계정의 보관 조건을 확인하세요.

## 다른 오픈소스 도구와 비교

각 프로젝트가 문서화한 대표 기능을 비교했습니다. 성능 순위나 기능 전체 목록을 뜻하지 않습니다.

| 도구 | 음성 인식 예시 | 주된 작업 방식 |
| --- | --- | --- |
| VoiceDraft | MLX Qwen3-ASR, Apple On-Device, BYOK 스트리밍 | 한국어 법률 문구 검증, 문서별 로컬 보호, 화자별 회의록과 문서 내보내기 |
| [VoiceInk](https://github.com/Beingpax/VoiceInk#readme) | Whisper, Parakeet | 화면 문맥을 활용하고 글쓰기 모드를 전환하는 macOS 받아쓰기 |
| [Handy](https://github.com/cjpais/Handy#readme) | Whisper, Parakeet V3 | 여러 데스크톱 OS에서 단축키로 오프라인 전사 후 입력 |
| [FluidVoice](https://github.com/altic-dev/FluidVoice#readme) | Fluid Speech, Apple Speech | 기기 내 문장 정리와 검색 가능한 화자별 회의 기록 |
| [OpenSuperWhisper](https://github.com/Starmel/OpenSuperWhisper#readme) | Whisper, Parakeet | 키나 마우스를 누르는 동안 녹음하고 여러 파일을 대기열에서 전사 |

## 라이선스

VoiceDraft 소스에는 [MIT License](LICENSE)가 적용됩니다. [제3자 고지](THIRD_PARTY_NOTICES.md)를 함께 확인하세요. 별도로 받는 모델과 외부 서비스에는 각 제공자의 조건이 적용됩니다.
