# Third-Party Notices

KotoTalk incorporates or links against the following open-source software:

## Shizuku-API

- Source: https://github.com/RikkaApps/Shizuku-API (commit `aaba9928f50f9df62c5e429318de14a0ed473480`)
- License: MIT (`packages/koto_call_audio/LICENSE-Shizuku-API.txt`)
- Copyright (c) 2021 RikkaW
- Used for the trimmed Shizuku IPC AIDL interfaces and `moe.shizuku.api.BinderContainer` parcelable inside `packages/koto_call_audio/`.

## KotoCore

- Source: https://github.com/jt-wang/kotocore
- License: MIT
- Copyright (c) 2026 Jingtao Wang
- Built separately from source via `./scripts/build-kotocore.sh` (not committed as prebuilt binaries in this repository).

## GTCRN (Speech Enhancement Model & Weights)

- Source: https://github.com/Xiaobin-Rong/gtcrn
- Paper: Xiaobin Rong et al., *"GTCRN: A Speech Enhancement Model Requiring Ultralow Computational Resources"*, ICASSP 2024.
- License: MIT
- Used for the 44 KB folded FP16 weights (`native/koto_dsp/gtcrn/weights.f16.gz`) and pure-Go streaming inference engine.

## Voxt (SGLang-Omni)

- Source: https://github.com/sgl-project/sglang-omni
- License: Apache-2.0
- Copyright 2026 ActNow and the SGLang-Omni Team
- Used for the provider and connector directory patterns, bundled offline brand icon assets (`assets/brands/`), privacy-tiered `DiagnosticsLog` architecture, energy VAD and mobile `SpeechGate` (`lib/voxt_vad.dart`), ASR provider wire-protocol and error-classification helpers (`lib/speech_providers.dart`), and open-source license / trademark notice UI patterns.

## flutter_agent_harness

- Source: https://github.com/IstiN/flutter_agent_harness (pinned `1.0.927`)
- License: MIT
- Used for the pure-Dart Pi-style agent loop (`Agent`), `steer()` / `followUp()` queues, `CancelToken`, tool execution guardrails, and keyless `web_search` / `web_fetch` tools.

## flutter_agent_memory

- Source: https://github.com/IstiN/flutter_agent_memory (pinned `0.3.2`)
- License: MIT
- Used for the local persistent agent memory store (`KBMemoryStore`), capture-time fingerprint deduplication, deletion tombstones (`DELETIONS.md` / `deleted/`), and offline BM25 search.

## Third-Party Trademarks

All product names, logos, and brands displayed in KotoTalk's provider and connector directories are the property of their respective owners. They are used solely to identify supported services and do not imply any affiliation, sponsorship, or endorsement. See **Settings → About → 开源许可与商标声明** inside the app for the complete 35-brand owner directory.
