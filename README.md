# KotoTalk

Real-time meeting companion, live transcript & summary, and optional bidirectional call translation for Android, plus a companion iOS client.

**Download Android APK**: Grab the latest release from [GitHub Releases](https://github.com/jt-wang/kototalk/releases/latest) — works out of the box with zero Shizuku required for everyday meetings, speakerphone calls, and internal playback recording.

- **`KotoTalk-vX.Y.Z-android-universal.apk`** — recommended for most Android 12+ phones, tablets, and emulators (`arm64-v8a`, `armeabi-v7a`, and `x86_64`).
- **`KotoTalk-vX.Y.Z-android-arm64-v8a.apk`** — smaller build for modern 64-bit ARM phones.
- **`SHA256SUMS.txt`** — SHA-256 checksums for both APKs, signed with the fixed KotoTalk release certificate (`CN=Jingtao Wang, OU=KotoTalk, O=jingtao.io`) for seamless upgrades.

Created by [Jingtao Wang](https://jingtao.io) ([kototalk.jingtao.io](https://kototalk.jingtao.io), [@thejingtao](https://x.com/thejingtao), `hi@jingtao.io`). Bring your own API keys (or use Sign in with ChatGPT). Audio routing, memory, and call records stay on your device.

## Screenshots

Captured on Android 15 emulator (`pool-api35`, light and dark monochrome themes):

| Welcome & Visual Preview | About & Auto-Update | Home (Light) | Settings (Dark) |
| :---: | :---: | :---: | :---: |
| <img src="docs/screenshots/01-welcome.png" width="210" alt="Welcome and visual preview"> | <img src="docs/screenshots/02-about-updates.png" width="210" alt="About and GitHub Releases auto-update"> | <img src="docs/screenshots/03-home-light.png" width="210" alt="Home screen in light mode"> | <img src="docs/screenshots/04-settings-dark.png" width="210" alt="Settings cards in dark mode"> |

## What It Does

- **One-tap recording and on-demand translation**: Keep the bottom `开始 / 记录 / 设置` bar for fast access to history and settings, tap anywhere on Home to start recording immediately, and toggle inline bilingual translation (`翻译`) only when you need it inside an active session.
- **Smart phone and VoIP call prompts**: Detects active cellular calls and Android VoIP calls (`微信`, `腾讯会议`, `飞书`, `Zoom`, `WhatsApp`, `钉钉`, `Telegram`, `Teams`) to surface a quiet one-tap prompt to start recording.
- **Live meeting summary and web verification**: An inline rolling summary inside the unified live timeline tracks the topic, key points, decisions, action items, open questions, and suggested follow-up questions as people speak. Powered by `flutter_agent_harness` (MIT), the live agent supports mid-run steering, instant cancellation, keyless DuckDuckGo web verification with source citations, and read-only external MCP lookup under strict mobile timeout and memory caps.
- **GitHub Releases auto-update**: Checks for new releases every 24 hours with ETag caching, displays a non-intrusive dismissible banner on Home, verifies `SHA256SUMS.txt` before installing signed APK updates in place, and links to the exact source commit.
- **Progressive user memory**: With your consent, the assistant gradually learns your role, strengths, blind spots, preferences, and ongoing priorities across conversations so it can surface sharper follow-up questions in the moment. Everything is categorized, visible, editable, and deletable.
- **Adaptive noise suppression and routing**: Automatic acoustic routing across call audio, headset mic, and built-in phone mic, backed by a pure-Go adaptive DSP front-end (`native/koto_dsp`, SNR-gated GTCRN), Android hardware `NoiseSuppressor`, and a conditional live denoise indicator.
- **Clean protocol separation**: Session lifecycle, AI turn isolation, interrupt truncation, and MCP tooling delegate to [KotoCore](https://github.com/jt-wang/kotocore) (MIT, zero Shizuku). All Android Shizuku audio routing lives strictly inside `packages/koto_call_audio/`.

## Requirements

- Flutter SDK `>=3.44.0` (Dart `^3.12.2`)
- Go toolchain + Android NDK / Xcode (for building `libkotocore` from source)
- **Android 12+ (API 31)** device:
  - **Everyday meetings & face-to-face**: works out of the box with the microphone (zero Shizuku required).
  - **Courses, podcasts & allowed app audio**: built-in `MediaProjection` playback capture (one-tap Android prompt).
  - **Speakerphone WeChat / Tencent Meeting**: optional minimal `AccessibilityService` concurrent mic mode (survives reboot, zero screen reading).
  - **Headphone VoIP capture & voice injection (advanced)**: optional [Shizuku](https://shizuku.rikka.app/) in Settings.
- API credentials (BYOK):
  - **16 cloud speech providers** (SiliconFlow, Doubao, Aliyun Bailian, Zhipu GLM-ASR, MiniMax, MOSS, StepFun, Xiaomi MiMo, OpenAI, Soniox, OpenRouter, Gemini, Groq, Mistral, Fireworks, custom OpenAI-compatible) plus optional on-device speech when supported.
  - **24 LLM providers** (DeepSeek, Qwen, Doubao, Zhipu GLM, Kimi, MiniMax, SiliconFlow, StepFun, Xiaomi MiMo, Hunyuan, OpenAI, **Sign in with ChatGPT**, Anthropic Claude, Gemini, OpenRouter, xAI, Groq, Mistral, Fireworks, Together, Ollama, oMLX, LM Studio, custom) and **12 curated MCP connectors** (Notion, Feishu, Lark, Linear, Confluence, Asana, Jira, GitHub, Todoist, ClickUp, monday.com, HubSpot).

## Quick Start

```bash
# 1. Build KotoCore native libraries from source
./scripts/build-kotocore.sh --macos     # for local FFI tests
./scripts/build-kotocore.sh --android   # installs libkotocore.so into jniLibs/

# 2. Fetch dependencies and verify
flutter pub get
flutter analyze
flutter test

# 3. Run the deterministic latency & telemetry benchmark gate
./scripts/bench-kototalk.sh

# 4. Build an Android APK (requires your own android/key.properties for release signing)
flutter build apk --release
```

To use a custom Android application ID when signing your own build, add `applicationId=com.example.kototalk` to `android/key.properties` (defaults to `dev.kototalk.app`).

## Architecture

```text
lib/                         Main Flutter app (story-first UI, live summary, AI steering, memory, MCP)
native/koto_dsp/             Pure-Go adaptive DSP front-end (Butterworth HPF, SNR-gated GTCRN, limiter)
packages/
  koto_call_audio/           Android Shizuku call-audio engine (AudioPolicy, uplink/downlink, NoiseSuppressor)
  koto_call/                 Audio block buffering, echo gate, sentence splitting, auto routing, noise monitor
  koto_soniox/               Soniox STT, real-time stream, TTS, cloned voices, Omnio client
  koto_voice/                On-device ML Kit translation, headset mic/monitor, voice checks
  koto_caption_bar/          Android floating bilingual caption overlay
  koto_app_picker/           Installed app selector for selective audio capture
  koto_meeting_notes/        Citations, markdown export, mind-map summaries, MCP, ChatGPT OAuth
  koto_secure_store/         Android Keystore / Apple Keychain encrypted storage
  koto_core/                 Dart FFI binding to KotoCore (MIT)
  koto_ui/                   Shared neutral light/dark design system and RichAiMarkdown renderer
scripts/
  build-kotocore.sh          Builds KotoCore native libs from source
  bench-kototalk.sh          kotobench/1 latency, pipelining, and telemetry gate
  mem_sampler.py             Optional 250ms Android RSS + DMA-BUF memory sampler
```

## Legal & Privacy Notice

- **Shizuku & Distribution**: Call-audio capture and injection rely on user-authorized Shizuku (`uid 2000`, shell) and hidden Android audio routing APIs. KotoTalk does not root your device or bypass permissions silently. Because of Google Play policies on non-SDK interfaces, Android builds are distributed outside Play (such as GitHub Releases).
- **Call Recording Consent**: Recording, transcribing, translating, or deploying an AI voice agent on a phone call is regulated by law in many jurisdictions. Ensure you inform participants and obtain required consent before using KotoTalk on any call.
- **No Built-in Telemetry**: KotoTalk sends audio and text only to the API providers you explicitly configure and consent to.

## License

Licensed under the [Apache License, Version 2.0](LICENSE). Copyright 2026 [Jingtao Wang](https://jingtao.io).
See [THIRD_PARTY_NOTICES.md](THIRD_PARTY_NOTICES.md) for attributions (`Voxt (SGLang-Omni)` Apache-2.0, `Shizuku-API` MIT, `KotoCore` MIT, `gtcrn` MIT, `flutter_agent_harness` MIT, and third-party trademark notices).
