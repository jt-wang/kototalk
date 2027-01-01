# Changelog

## v0.6.2

Migrate memory to `flutter_agent_memory` with auto-save nudges, replace Ask AI tabs and static prompts with a unified bottom dock and dynamic suggestions, and reorganize Settings around Voxt iOS.

<!-- lang:zh -->
## 中文

将个人记忆迁至 `flutter_agent_memory` 并加入自动保存轻提醒；记录页改为底部常驻提问栏与内容动态推荐问题；设置和模型选择对齐 Voxt iOS。

- **个人记忆升级与自动保存提醒**：接入 `flutter_agent_memory`（自动去重、删除墓碑防复活、离线检索与旧数据无损迁移），并接通通话中、纪要复盘和问 AI 三路自动读写；自动记住新内容时显示轻提醒条，支持随时修改、撤销或关闭。
- **记录页统一提问栏**：去掉顶栏重复的「问 AI」标签页与操作条按钮，改为底部常驻提问输入框与可继续的对话胶囊；推荐问题改为按本次内容动态生成，不再写死固定文案。
- **设置对齐 Voxt iOS**：重组为「通用、模型、数据、关于」四组清晰结构，新增中立的「提供方」管理页与按已配置账号分组的模型选择器（不预设 Soniox 或本地离线模型），「开发者选项」直接放在「关于」中。
- **统一提供方状态源**：引入单向数据流的 `ProviderModelStore`（对齐 Voxt iOS），支持多个语言模型提供方并存并在切换时保留各自 API Key；移除账号或退出 ChatGPT 登录会一次性清理关联凭证并自动回退当前模型。

<!-- lang:en -->
## English

Migrate persistent memory to `flutter_agent_memory` with subtle auto-save nudges, unify Record Ask AI into a bottom dock with dynamic suggestions, and align Settings with Voxt iOS.

- **Upgraded memory with auto-save nudges**: Moves storage onto `flutter_agent_memory` with fingerprint deduplication, deletion tombstones so forgotten items stay forgotten, offline English/CJK search, and lossless legacy migration. Live calls, post-call reflection, and Ask AI share memory automatically and show a non-blocking nudge with Edit, Undo, and Dismiss.
- **Unified Record Ask AI dock**: Removes the duplicate top Ask AI tab and action button in favor of a persistent bottom composer and active-thread pill. Starter prompts are now generated from the recording's own content instead of static strings.
- **Voxt iOS-aligned Settings**: Reorganizes Settings into four clean groups (General, Models, Data, About) with a neutral Providers Hub and configured-only model picker sheets that make no assumptions about Soniox or local offline models. Developer options are directly accessible under About.
- **Unified ProviderModelStore**: Adds a unidirectional single source of truth for provider accounts and active models (matching Voxt iOS). Multiple language model providers now coexist with per-provider API keys preserved across switches, and removing an account or signing out of ChatGPT clears linked credentials atomically while reconciling the active model.

## v0.6.1

Fix ChatGPT OAuth model list, enable Soniox speaker diarization, auto-hide and drag floating captions, and switch live transcripts to continuous speaker-grouped flow.

<!-- lang:zh -->
## 中文

修复 ChatGPT 登录模型名报错，打通说话人区分，改进悬浮字幕避让与拖动，并将实时记录改为连续排版。

- **修复 ChatGPT 登录模型名**：对齐 Voxt 上游 `codex` 模型列表（默认 `gpt-6.1-sol`，可选 `gpt-6-astra`、`gpt-6.1-terra`、`gpt-6-luna`），并自动迁移旧的 `gpt-4`、`gpt-4.1` 等缓存配置，解决总结报错。
- **区分说话人**：单麦克风模式透传 Soniox 说话人编号，界面与导出 Markdown 显示「说话人 1」「说话人 2」；双通道通话仍保留「我」和「对方」。
- **连续文字流排版**：去掉每句话独立的边框卡片，按说话人分组紧凑排列并附带时间戳，仅「对助手说的私密备注」和要点卡片保留边框。
- **悬浮字幕自动避让与全状态拖动**：回到 KotoTalk 前台时自动隐藏实时悬浮字幕并保留内容（设置预览仍常显）；紧凑条、展开面板顶部和收起后的「字」圆球均可自由拖动并记住位置。

<!-- lang:en -->
## English

Align ChatGPT sign-in models with Voxt, enable Soniox speaker labels, improve floating caption suppression and dragging, and simplify live transcripts into a continuous flow.

- **ChatGPT OAuth model fix**: Matches Voxt upstream `codex` models (`gpt-6.1-sol` default, plus `gpt-6-astra`, `gpt-6.1-terra`, and `gpt-6-luna`) and automatically migrates legacy cached defaults (`gpt-4`, `gpt-4.1`, etc.) so summaries no longer fail with unknown model errors.
- **Speaker diarization**: Preserves Soniox speaker IDs in single-mic sessions (`Speaker 1`, `Speaker 2`) across live view, archives, and Markdown exports, while dual-channel calls continue to label `Me` and `Other`.
- **Continuous transcript flow**: Removes per-sentence bordered cards in favor of clean speaker-grouped text runs with right-aligned timestamps; bordered cards are reserved for private notes to the assistant and summary cards.
- **Floating caption auto-hide & dragging**: Automatically suppresses the live floating overlay while KotoTalk is in the foreground without clearing lines (Settings preview remains visible), and enables dragging across compact, expanded, and collapsed bubble states with saved positions.

## v0.6.0

Card-grouped UX overhaul, full-canvas Home tap, on-demand live translation, smart call detection, and built-in GitHub Releases auto-update.

<!-- lang:zh -->
## 中文

重做卡片式界面，首页轻点即开始记录，按需开启实时翻译，支持通话自动检测与内置更新。

- **首页轻点即记**：保留底部「开始、记录、设置」三栏，去掉前置模式切换，点击首页空白处或主按钮即可开始记录。
- **按需实时翻译**：普通会议默认隐藏通话专属控件，右上角新增「翻译」开关，记录中可随时开启双语翻译。
- **通话检测提醒**：自动识别系统来电与微信、腾讯会议、飞书、Zoom、WhatsApp、钉钉、Telegram、Teams 通话，后台发送静默通知，回到首页一键开始。
- **设置分组与两步引导**：设置精简为「核心、辅助、应用」三张卡片共 10 项，保存云端 Key 时自动启用权限，首次引导简化为两步。
- **应用内更新**：每日一次静默检查 GitHub 新版本，支持 `SHA256SUMS.txt` 校验并调起系统安装器，新增官网与作者联系入口。

<!-- lang:en -->
## English

Card-grouped UX overhaul, full-canvas Home tap, on-demand live translation, smart call detection, and built-in GitHub Releases auto-update.

- **Full-canvas Home & 3-tab navigation**: Keeps the bottom Start, Records, and Settings tabs with Material 3 pill indicators, removes upfront mode switching, and makes the entire Home canvas tappable to start recording.
- **On-demand live translation**: Plain meetings hide call-specific controls; a top-right Translate toggle enables inline bilingual translation inside the active timeline without restarting the session.
- **Phone & VoIP call detection**: Detects cellular calls and `MODE_IN_COMMUNICATION` VoIP calls (WeChat, Tencent Meeting, Feishu, Zoom, WhatsApp, DingTalk, Telegram, Teams), posts a quiet auto-cancel notification in the background, and offers a dismissible one-tap Start prompt on Home.
- **Grouped Settings & 2-step onboarding**: Organizes Settings into 3 calm cards (10 rows total) with dedicated subpages, auto-consent on saving cloud API keys, a unified lock-screen toggle, and collapsed advanced fields. Condenses onboarding to 2 visual steps.
- **Built-in auto-update & contact links**: Checks GitHub Releases once every 24 hours with ETag caching, shows a dismissible Home banner, verifies `SHA256SUMS.txt` before launching Android's in-place installer, and adds build commit, `kototalk.jingtao.io`, and author contact links.

## v0.5.0

Clean Voxt-inspired UI overhaul focused on single-action capture, a unified live meeting timeline, a 3-step onboarding walkthrough, and plain-language Settings.

- **Single-focus Home (`lib/pages.dart`)**: Simplified Home to one centered primary action (`开始记录`) and one top mode pill (`仅记录` / `翻译`), moving call history exclusively to the `记录` tab and renaming the bottom tabs to `开始`, `记录`, and `设置`.
- **Unified live timeline (`lib/pages.dart`, `lib/live_summary_view.dart`)**: Removed the split `实况` / `实时总结` tab toggle during active sessions; spoken turns, inline live takeaways (`实时要点`), decisions, follow-ups, web verification notes, and coaching prompts (`可追问点`) now stream together in a single timeline.
- **3-step onboarding (`lib/onboarding.dart`)**: Condensed first-run onboarding from 6 steps to 3 (`欢迎`, `连接识别和 AI`, `收音和记忆`) with record-only default, optional translation, and clean generic examples.
- **Plain-language Settings (`lib/pages.dart`)**: Reorganized Settings into 4 everyday groups (`声音和场景`, `识别和 AI`, `外部连接`, `其他`) and moved advanced/experimental options (cross-device audio relay, carrier audio probe, Soniox Omnio, caption bar preview, sound check, and cumulative cost) into `高级实验功能`.

## v0.4.5

Fixed **Sign in with ChatGPT** (`auth.openai.com` `invalid_authorize_request`) by porting Voxt's tested SIWC OAuth, loopback, rotation, and plan-error stack, and wired all 7 `packages/*` test suites into CI.

- **OpenAI SIWC authorize fix (`packages/koto_meeting_notes/lib/chatgpt_oauth.dart`, `lib/chatgpt_ui.dart`, `lib/settings.dart`)**: Switched `redirect_uri` to RFC 8252 loopback IP literal `http://127.0.0.1:<port>/auth/callback` (bound before constructing the URL, preferring ports `1455`/`1457` with automatic ephemeral fallback), prefixed `ext_agent_host_id` with `urn:uuid:` (auto-upgrading legacy bare UUIDs), and added `agent_name_hint=KotoTalk` strictly on initial `dynamic_agent_client` registration (omitted on re-auth with issued `oaiapp_...` client IDs).
- **Voxt OAuth session hardening & plan errors (`chatgpt_oauth.dart`, `lib/llm.dart`, `lib/main.dart`)**: Ported single-flight concurrent token refresh rotation, constant-time state verification with replay/error guards, secret scrubbing before 300-character clipping, and HTTP/SSE plan-error classification (`quota`, `not_eligible`, `signed_out` auto-clear).
- **Full package test coverage in CI (`.github/workflows/ci.yml`, `.github/workflows/release-apk.yml`)**: Ported 25 Voxt `oauthpkce`/`codexauth`/`siwc`/`plan_errors` tests (`packages/koto_meeting_notes/test/chatgpt_oauth_test.dart`), updated `test/overhaul_test.dart`, and gated every push and release on all 7 `packages/*` test suites.

## v0.4.4

Fixed intermittent offline microphone capture end-to-end, ported Voxt's acoustic DSP/VAD pipeline, hardened all 16 cloud speech providers, and added a Voxt-style privacy-tiered diagnostics log system.

- **Android capture & lifecycle reliability (`android/app/.../LocalAudioFrontEnd.kt`, `LocalAudioCapture.kt`, `CallService.kt`, `Bridge.kt`)**: Replaced pre-VAD AGC with a DC-settled 80 Hz 4th-order Butterworth high-pass filter (adapted from Voxt, Apache-2.0) so room noise is never amplified before voice detection. Added `AudioRecordingCallback` silence awareness, multi-attempt `AudioRecord` recovery with `VOICE_RECOGNITION → MIC` fallback, `WifiLock` + scoped `PARTIAL_WAKE_LOCK`, and process-scoped `Bridge`/`CallService` startup ordering (fixing rapid stop/restart hangs).
- **Voxt acoustic DSP & VAD (`lib/voxt_vad.dart`)**: Ported Voxt's VAD-gated `VoxtLeveler` (post-VAD gain with pause hold, noise ceiling, and `-1 dBFS` peak limiter), anti-latch `VoxtEnergyVad`, `quietestCutOffset` boundary cutter, CJK-aware transcript joiner, and relaxed `VoxtSpeechGate` for quiet far-field (`-50 dBFS`) and short (`160 ms`) utterances.
- **ASR streaming resilience & 16-provider fixes (`lib/speech_providers.dart`, `lib/stt_link.dart`)**: Added silence-aware 500 ms pause flushing, non-fatal transient HTTP chunk retries (single failed chunks no longer tear down the session), 30 s stale-partial rotation, cumulative multi-chunk emission, and protocol/auth fixes across OpenAI, Doubao, Aliyun, Gemini, OpenRouter, MiniMax, Zhipu, MiMo, and custom endpoints.
- **Offline single-mic decoupling & per-preset key isolation (`lib/call.dart`, `lib/settings.dart`, `lib/pages.dart`)**: Offline microphone sessions no longer require an app-picker selection or trigger call-injection/TTS paths, speech API keys are isolated per preset (`speech_key_<id>`), and sound-check prompts adapt to the active speech provider.
- **Privacy-tiered diagnostics & log export (`lib/diagnostics.dart`, `lib/diagnostics_ui.dart`)**: Added Voxt-style crash-safe JSONL diagnostics with unconditional secret/path/email/URL redaction, opt-in transcript text toggle (default OFF), acoustic health metrics (`lowVolume`, `zeroGated`, `clipping`, `lowSNR`), and one-tap export under **Settings → 关于 → 诊断与日志**.

## v0.4.3

CI determinism fix for async memory saves and clean Go workflow setup.

- **Test reliability**: Wait for async memory persistence before asserting `agent.saved` in `test/call_test.dart` so slower CI runners never hit a disk-write race.
- **CI hygiene**: Set `cache: false` on `actions/setup-go@v5` to eliminate the missing root `go.sum` cache warning.

## v0.4.2

Adaptive multi-ABI Android APK releases, permanent open-source release signing (`CN=Jingtao Wang, OU=KotoTalk, O=jingtao.io`), author attribution, and mandatory CI behavioral, UI, and privacy gates.

- **Adaptive Android APK packaging & checksums**: Releases now publish both `KotoTalk-vX.Y.Z-android-universal.apk` (`arm64-v8a`, `armeabi-v7a`, and `x86_64`) for broad Android 12+ device compatibility and `KotoTalk-vX.Y.Z-android-arm64-v8a.apk` for smaller modern phone installs, along with `SHA256SUMS.txt`.
- **Permanent isolated open-source signing**: Releases are signed with a dedicated KotoTalk keystore carrying only public attribution (`CN=Jingtao Wang, OU=KotoTalk, O=jingtao.io`, zero personal contact details) stored solely in GitHub Actions Secrets so users can upgrade seamlessly.
- **Author attribution**: Added `Jingtao Wang` and `https://jingtao.io` to Settings → 关于, `README.md`, and the bundled KotoTalk license entry.
- **CI behavioral, UI & privacy gates**: Added `.github/workflows/ci.yml` and gated `.github/workflows/release-apk.yml` behind `flutter analyze`, full Flutter behavioral and UI widget tests, `koto_core` tests, `bench-kototalk.sh`, Go DSP tests, a privacy leak scan, and `apksigner verify --print-certs`.

## v0.4.1

Bundled offline brand icons, in-app open-source licenses and third-party trademark notices, Android 15 emulator screenshots in `README.md`, and Ubuntu CI Gradle build fix.

- **Bundled offline brand icons (`assets/brands/`, `lib/brand_icon.dart`)**: Added 37 stripped offline PNG brand icons wired into speech presets, LLM presets, MCP connectors, onboarding steps, and Settings rows, with a calm monochrome fallback glyph for custom hosts.
- **In-app open-source licenses & trademark notices (`lib/licenses.dart`)**: Added a searchable Voxt-monochrome `开源许可与商标声明` screen under Settings → 关于 covering KotoTalk, KotoCore, Voxt (SGLang-Omni), Shizuku-API, GTCRN, `flutter_agent_harness`, all Flutter/Dart dependency licenses (`showLicensePage`), and 35 third-party trademark owners. Updated `THIRD_PARTY_NOTICES.md`.
- **Provider-neutral first-run Home prompt**: When record-only mode has no speech API key configured yet, Home now guides users to configure any of the 16 speech providers rather than naming a single vendor.
- **README screenshots & CI release fix**: Added 4 real Android 15 emulator screenshots to `README.md`, upgraded `setup-java` to `v5`, and removed macOS-pinned `android/gradle/verification-metadata.xml` inside the ephemeral Linux CI runner before building the release `arm64-v8a` APK.

## v0.4.0

Voxt monochrome paper-and-ink UI, zero-Shizuku Android audio capture, universal lock-screen glance, 6-step resumable onboarding, full 16 ASR / 24 LLM / 12 MCP provider parity, approval-gated live MCP actions, and GitHub Releases `arm64-v8a` APK workflow.

- **Voxt monochrome Paper & Ink theme (`packages/koto_ui`)**: Updated light (`#F7F7F7` paper canvas, `#FFFFFF` elevated cards, `#EBEBEB` `0.5pt` hairlines, `#111111` ink) and dark (`#151515` obsidian canvas, `#1C1C1C` cards, `#2B2B2B` hairlines, `#F2F2F2` ink) palettes for native Android Material 3 tonal clarity without fake blur overhead.
- **Self-contained zero-Shizuku Android capture**: Added everyday microphone capture (`VOICE_RECOGNITION` with pure-Kotlin 80 Hz 4th-order Butterworth HPF, speech-gated soft AGC, and `-1 dBFS` peak limiter), optional `MediaProjection` + `AudioPlaybackCapture` internal playback recording (media/courses/podcasts), and optional minimal `CallAccessibilityService` concurrent speakerphone VoIP capture (survives reboot, zero UI scraping). Existing Shizuku call-audio capture and injection remain available in Settings for advanced headphone VoIP users.
- **Universal Android lock-screen glance (`packages/koto_core` `LiveGlanceSnapshot`)**: Cross-platform glance snapshot rendered on Android via `InboxStyle` ongoing lock-screen notifications with privacy redaction (`锁屏显示实时内容`), `标重点` / `停止` actions, Android 16+ `Live Updates` promotion when supported, and optional read-only `setShowWhenLocked` companion mode.
- **Full Voxt-parity provider ecosystem**: Added 16 cloud ASR presets (`lib/speech_providers.dart` with chunked WAV multipart and chat-audio adapters plus live connection tests), 24 LLM presets (`lib/llm.dart` including Anthropic `/v1/messages`, OpenRouter headers, and keyless local servers), and 12 curated MCP connectors (`lib/connectors_catalog.dart` + quick-add presets in `McpServersPage`).
- **6-step resumable onboarding & approval-gated mid-meeting actions**: Added `OnboardingFlowPage` (auto-skipped for existing users, replayable from Settings) and `propose_action` in `Agent` so mid-meeting MCP tasks/schedule updates queue for explicit confirmation before executing.
- **Automated `arm64-v8a` APK releases**: Added `.github/workflows/release-apk.yml` to build and attach signed `arm64-v8a` APKs on every `v*` tag release.

## v0.3.0

Pi-style live agent loop, keyless web verification, read-only external MCP lookup, and live verification cards.

- **Pi-style agent runtime (`flutter_agent_harness: 1.0.927`, MIT)**: Migrated KotoTalk's live call and meeting agent onto the pure-Dart `flutter_agent_harness` agent loop (zero native plugins, tree-shaken in release builds) for multi-step tool execution, mid-run `steer()` redirection, and immediate `abort()` cancellation.
- **Keyless live web verification**: Added `web_search` (keyless DuckDuckGo by default, with optional keyed provider support) and `web_fetch` with strict mobile guardrails (6s timeout, max 4 results, 128 KB page cap, 8,000-character excerpt cap, and 32K context window cap). Controlled via the `开会时允许联网核对` toggle in Settings.
- **Read-only external MCP lookup in live calls**: Exposed user-configured MCP servers as a read-only `query_mcp` tool during live calls and meetings (6s timeout, 4,000-character output cap) so the assistant can check workspace docs, CRM records, or calendars on demand.
- **Calm live status and verified reference cards**: Added a single-line micro-status bar (`正在联网搜索…`, `正在核对网页…`, `正在查阅历史通话…`, `正在查询外部资料…`) with one-tap cancellation, plus a `核对与参考` section in the live summary panel showing verified or disputed labels and source citation chips.
- **Immediate tool UI updates and test coverage**: Updated local action tools to notify listeners immediately when drafts or notes are created, capped exhausted past-call lookups cleanly, wrapped event stream cancellation for deterministic `FakeAsync` widget tests, and added end-to-end integration and 100-turn stress tests (`test/harness_integration_test.dart`).

## v0.2.0

Story-first monochrome redesign, live meeting summaries, domestic Chinese LLMs, progressive user memory, and adaptive noise suppression.

- **Story-first monochrome UI**: Clean 3-tab navigation (`对话`, `记录`, `设置`), calm top language pill, interactive Hero Orb, unified light/dark 10-step neutral palette with WCAG AA contrast, zero decorative status dots, and zero pricing clutter on primary screens.
- **Record and summarize without forced translation**: Single-language calls and offline meetings can record and generate live summaries directly without translating or injecting audio. Detected calls offer one-tap switching between record-only and two-way translation.
- **Live meeting summary**: Rolling summary tab (`实时总结`) inside every active conversation (offline mic, headset, VoIP, and carrier calls) showing topic, key points, decisions, action items, open questions, and personalized follow-up questions.
- **Domestic Chinese and global LLM presets**: Added DeepSeek, Qwen (China and international), Doubao (Volcengine Ark with editable endpoint ID), Zhipu GLM, Kimi (Moonshot), MiniMax, SiliconFlow, OpenAI, official Sign in with ChatGPT, and custom OpenAI-compatible endpoints, with automatic fallback when a gateway rejects `response_format`.
- **Progressive categorized user memory**: Structured categories (`身份与工作`, `强项`, `弱点与易忽略点`, `沟通偏好`, `长期关注`, `其他`), post-call reflection, private in-call coaching cues, and transparent grouped editing/deletion in Settings.
- **Adaptive audio DSP and routing**: Pure-Go `native/koto_dsp` (4th-order Butterworth HPF, lazy SNR-gated GTCRN denoiser, soft normalizer, and -1 dBFS peak limiter), Android hardware `NoiseSuppressor` attachment, `VOICE_RECOGNITION` vs `VOICE_COMMUNICATION` profile switching, and live stationary-noise detection (`LiveNoiseMonitor`) driving a conditional `已开启自适应降噪` pill.

## v0.1.0

Initial open-source release of KotoTalk under the Apache-2.0 License.

- Real-time bidirectional call translation, live bilingual caption overlay, and post-call summaries with clickable timestamp citations.
- Steerable AI call agent supporting both Soniox Omnio (`omnio-v1`) and OpenAI-compatible LLMs, with human steering, approval gates, one-tap takeover, and handback.
- Official **Sign in with ChatGPT** OAuth 2.0 + PKCE dynamic client registration flow calling the public OpenAI Responses API (`https://api.openai.com/v1/responses`).
- Android Shizuku call-audio engine (`packages/koto_call_audio/`) with low-latency pre-warmed TTS pipelining and `kotobench/1` telemetry waterfall.
- Streamable HTTP MCP client for pushing call notes and Markdown exports to external tools.
- Builds `libkotocore` from source via `./scripts/build-kotocore.sh` (no prebuilt native binaries checked in).
