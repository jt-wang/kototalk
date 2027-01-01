import 'dart:convert';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart' show ThemeMode;
import 'package:koto_app_picker/app_picker.dart';
import 'package:koto_caption_bar/bar_style.dart';
import 'package:koto_meeting_notes/chatgpt_oauth.dart';
import 'package:koto_meeting_notes/mcp_client.dart';
import 'package:koto_secure_store/koto_secure_store.dart';
import 'package:koto_voice/koto_voice.dart'
    show MonitorSettings, micAuto, micChoices, speeds;

import 'cost.dart';
import 'languages.dart';
import 'llm.dart';
import 'memory.dart';
import 'provider_store.dart';
import 'speech_providers.dart';

/// How KotoTalk captures audio on Android.
/// - [mic]: zero-Shizuku everyday microphone with Voxt-inspired DSP front-end.
/// - [playback]: zero-Shizuku `MediaProjection` + `AudioPlaybackCapture` + mic.
/// - [accessibilityMic]: optional `AccessibilityService` + `VOICE_RECOGNITION`
///   concurrent capture for same-phone speakerphone VoIP calls.
/// - [shizuku]: optional advanced `uid 2000` capture & injection (headsets).
enum CaptureMode { mic, playback, accessibilityMic, shizuku }

abstract interface class SecretStorage {
  Future<String?> read(String key);
  Future<void> write(String key, String value);
  Future<void> delete(String key);
}

/// Android Keystore-backed storage (packages/koto_secure_store).
class KeystoreStorage implements SecretStorage {
  @override
  Future<String?> read(String key) => SecureStore.read(key);
  @override
  Future<void> write(String key, String value) => SecureStore.write(key, value);
  @override
  Future<void> delete(String key) => SecureStore.delete(key);
}

/// Built-in Soniox voices (tts-rt-v2); any of them speaks every language.
const sonioxVoices = {
  'Kenji': '男声，沉稳',
  'Daniel': '男声，成熟',
  'Mina': '女声，柔和',
  'Maya': '女声，清晰',
};

/// [CallSettings.localSide]: 手机本地 hears the user, or the other side.
const localMe = 'me', localThem = 'them';

/// The app's settings: one copy, read by every page and the call.
/// The names of a call's parts in its record.
const partCaptions = 'captions',
    partMine = 'mine',
    partSpeak = 'speak',
    partSuggest = 'suggest',
    partRead = 'read';

class CallSettings extends ChangeNotifier implements MonitorSettings {
  CallSettings(this._store);
  final SecretStorage _store;

  /// The consent texts' versions; a new text asks again. The model's v3
  /// covers what the agent remembers and finds in earlier calls.
  static const consentVersion = 'v1', llmConsentVersion = 'v3';

  String sonioxKey = '';
  bool consent = false;

  /// Active audio capture source (defaults to [CaptureMode.shizuku] for
  /// backward compatibility with pre-0.4 tests; first-run Onboarding immediately
  /// selects [CaptureMode.mic] for zero-Shizuku everyday use).
  CaptureMode captureMode = CaptureMode.shizuku;

  /// Selected cloud speech provider preset (full Voxt 16-provider catalog).
  String speechPreset = 'soniox';
  String speechBaseUrl = '';
  String speechModel = '';
  String speechKey = '';
  bool shareSpeechLlmKey = false;

  /// Persisted resumable 6-step Onboarding state (auto-skipped for existing
  /// users who already have keys, calls, or configured models).
  bool onboardingCompleted = false;
  int onboardingStep = 0;
  Set<String> seenSpotlights = {};

  /// Universal Android lock-screen glance controls.
  bool lockScreenShowContent = true;
  bool lockScreenCompanion = false;

  /// Voxt-style GitHub Releases update check state.
  bool autoCheckUpdates = true;
  String updateEtag = '';
  int updateLastCheckMs = 0;
  String updateDismissedVersion = '';

  /// Unlocked by tapping Version 7 times (mirrors Voxt iOS Developer options).
  bool developerOptionsUnlocked = false;

  /// True when a brand-new user should enter the 6-step Onboarding flow.
  bool get shouldShowOnboarding =>
      loaded &&
      !onboardingCompleted &&
      sonioxKey.isEmpty &&
      speechKey.isEmpty &&
      !agentConfigured &&
      calls == 0;

  /// Per-preset saved cloud ASR API keys so switching providers never leaks
  /// or wipes another vendor's credentials.
  final Map<String, String> _speechKeys = {};

  /// Per-preset saved LLM API keys (symmetric to [_speechKeys]) so multiple
  /// language model providers coexist without overwriting each other.
  final Map<String, String> _llmKeys = {};

  ProviderModelStore? _providerStore;

  /// Single Source of Truth store for provider accounts and active models.
  ProviderModelStore get providerStore =>
      _providerStore ??= ProviderModelStore(this);

  /// Returns the saved LLM key for [presetId] without falling back across vendors.
  String llmKeyFor(String presetId) {
    if (presetId == chatgptPresetId) return '';
    return _llmKeys[presetId] ?? (presetId == llmPreset ? llmKey : '');
  }

  /// Returns the saved key for [presetId] without falling back across vendors.
  String speechKeyFor(String presetId) {
    if (presetId == 'soniox') return sonioxKey;
    return _speechKeys[presetId] ?? '';
  }

  /// Effective API key for the active speech provider (supports same-vendor
  /// key reuse with the selected LLM provider).
  String get effectiveSpeechKey {
    if (speechPreset == 'soniox') return sonioxKey;
    final stored = _speechKeys[speechPreset] ?? speechKey;
    if (stored.trim().isNotEmpty) return stored.trim();
    if (shareSpeechLlmKey &&
        speechPresetById(speechPreset).sharedLlmPresetId == llmPreset) {
      return llmKeyFor(llmPreset).trim();
    }
    return '';
  }

  bool get _isSingleMicLocal =>
      captureMode == CaptureMode.mic ||
      captureMode == CaptureMode.accessibilityMic;

  /// True when the active speech provider is ready to transcribe.
  bool get speechReady {
    if (_isSingleMicLocal && localSide == localMe) return true;
    final preset = speechPresetById(speechPreset);
    if (!consent) return false;
    if (preset.id == 'custom') {
      final uri = Uri.tryParse(speechBaseUrl.trim());
      return uri != null &&
          uri.host.isNotEmpty &&
          (uri.scheme == 'https' ||
              (uri.scheme == 'http' &&
                  (uri.host == 'localhost' || uri.host == '127.0.0.1')));
    }
    if (preset.keyOptional) return true;
    return effectiveSpeechKey.isNotEmpty;
  }

  /// The other side's language and the user's. Online Soniox defaults to
  /// [autoLanguage] so users never have to pick a language before a call.
  String theirLanguage = autoLanguage, myLanguage = 'zh';

  /// What speaks for the user: a cloned voice's ID or a built-in voice.
  String voice = 'Kenji';
  String cloneName = '';

  /// The call's parts, each on or off by itself, before and during a call:
  /// the other side's words on the caption bar, the user's own words in the
  /// call's transcript ([transcribeMe]), the user's translated into the call,
  /// the agent's suggestions ([agentProactive]) and reading the other side's
  /// translation to the user ([readToMe]). A direction nothing needs is not
  /// recognized, sent or billed.
  bool showCaptions = true, transcribeMe = true, speakForMe = true;

  /// Translate both ways (the default), or only write down what each side
  /// says, in their own language: no translation is asked for or paid, and
  /// the parts that need one ([speaking], [reading]) are off. From the next
  /// call.
  bool translate = true;

  /// 说进通话 and 念给我听 as the call uses them: both need a translation.
  bool get speaking => translate && speakForMe;
  bool get reading => translate && readToMe;

  /// The parts on now, by the names a call record keeps.
  List<String> get parts => [
    if (showCaptions) partCaptions,
    if (transcribeMe) partMine,
    if (speaking) partSpeak,
    if (agentProactive) partSuggest,
    if (reading) partRead,
  ];

  /// Read the other side's words, translated, to the user on the headset.
  bool readToMe = false;
  String readVoice = 'Mina';

  String llmPreset = llmPresets.first.id;
  String llmBaseUrl = llmPresets.first.baseUrl;
  String llmModel = llmPresets.first.model;
  String llmKey = '';

  /// Official "Sign in with ChatGPT" session, dynamic client ID, and host ID.
  ChatGptOAuthTokens? chatGptTokens;
  String chatGptModel = defaultChatGptModel;
  String chatGptClientId = '';
  String chatGptHostId = '';

  /// Configured external MCP servers (Bearer tokens stored separately in
  /// [SecretStorage] under `server.tokenKey`).
  List<McpServerConfig> mcpServers = [];

  bool get usingChatGpt => llmPreset == chatgptPresetId;
  bool get chatGptSignedIn => chatGptTokens != null;
  bool get theirAuto => theirLanguage == autoLanguage;
  String get effectiveLlmModel => usingChatGpt ? chatGptModel : llmModel;

  /// Which model service the user agreed to send call text and what the
  /// agent remembers to ([llmConsentId] when it is the chosen one).
  String llmConsent = '';

  /// The agent looks at the conversation by itself and proposes replies.
  bool agentProactive = true;

  /// Allow the live meeting/call agent to search the web (keyless DuckDuckGo)
  /// and fetch pages to verify claims with source citations.
  bool webSearchEnabled = true;

  /// Optional real-time full-duplex Soniox Omnio (`omnio-v1`) engine for
  /// AI 代打 calls ($0.04/min, single Soniox API key). Off by default so the
  /// classic cascade pipeline (STT + LLM + TTS) remains the default fallback.
  bool useOmnio = false;

  /// The apps whose calls are translated: null until the user chooses (the
  /// installed call apps then); ignored while [allApps].
  Set<AppKey>? apps;
  bool allApps = false;

  /// Apps of recent calls, latest first, for the picker's order.
  List<AppKey> recent = [];

  /// How fast the voice said into the call speaks (Soniox 0.7 to 1.3).
  double speed = 1.0;

  /// Which microphone hears the user (VoiceEngine.MIC_*), from the next call.
  int micMode = micAuto;

  /// Which side 手机本地 recognizes and translates, from the next call:
  /// [localMe], [localThem], or '' for Soniox on both. The phone's offline
  /// recognizer hears one stream at a time, so the other side stays on Soniox.
  String localSide = '';

  /// 自己听: our voice in the call also plays in the user's headset.
  @override
  bool monitor = false;
  @override
  double monitorVolume = 0.5;

  /// How the caption bar looks (shared with 实时字幕).
  BarStyle barStyle = defaultBarStyle;

  /// 外观: follow the system, or always light or dark.
  ThemeMode appearance = ThemeMode.system;

  /// Every call's cost added up.
  CostMeter total = CostMeter();
  int calls = 0;

  /// Remote Gateway mode (iPhone connecting to Mac mini or nearby Pixel 10a
  /// over Tailscale/LAN with native CallKit + AirPods).
  bool gatewayEnabled = false;
  String gatewayHost = '';
  int gatewayPort = 8470;
  String gatewayToken = '';
  bool gatewayPlayFar = true;
  String gatewayServerToken = '';

  bool loaded = false;

  Future<void> load() async {
    final values = <String, String?>{};
    for (final k in _keys) {
      values[k] = await _store.read(k);
    }
    String? s(String k) => values[k];
    sonioxKey = s('soniox_api_key') ?? '';
    consent = s('soniox_consent') == consentVersion;
    final cmRaw = s('capture_mode');
    if (cmRaw != null) {
      captureMode = CaptureMode.values.asNameMap()[cmRaw] ?? captureMode;
    }
    final spRaw = s('speech_preset');
    if (spRaw != null && spRaw.trim().isNotEmpty) {
      speechPreset = spRaw.trim();
    }
    speechBaseUrl = s('speech_base_url') ?? '';
    speechModel = s('speech_model') ?? '';
    speechKey = s('speech_key') ?? '';
    _speechKeys.clear();
    for (final p in speechPresets) {
      if (p.id == 'soniox') continue;
      final saved = s('speech_key_${p.id}');
      if (saved != null && saved.trim().isNotEmpty) {
        _speechKeys[p.id] = saved.trim();
      }
    }
    // Migrate legacy single speech_key slot into the active non-Soniox preset.
    if (speechPreset != 'soniox' &&
        speechKey.trim().isNotEmpty &&
        !_speechKeys.containsKey(speechPreset)) {
      _speechKeys[speechPreset] = speechKey.trim();
    }
    if (speechPreset != 'soniox') {
      speechKey = _speechKeys[speechPreset] ?? '';
    }
    shareSpeechLlmKey = s('share_speech_llm_key') == 'true';
    onboardingCompleted = s('onboarding_completed') == 'true';
    onboardingStep = int.tryParse(s('onboarding_step') ?? '') ?? 0;
    final spotRaw = s('seen_spotlights') ?? '';
    seenSpotlights = spotRaw
        .split(',')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toSet();
    lockScreenShowContent = s('lock_screen_show_content') != 'false';
    lockScreenCompanion = s('lock_screen_companion') == 'true';
    autoCheckUpdates = s('auto_check_updates') != 'false';
    updateEtag = s('update_etag') ?? '';
    updateLastCheckMs = int.tryParse(s('update_last_check_ms') ?? '') ?? 0;
    updateDismissedVersion = s('update_dismissed_version') ?? '';
    developerOptionsUnlocked = s('developer_options_unlocked') == 'true';
    theirLanguage = s('their_language') ?? theirLanguage;
    myLanguage = s('my_language') ?? myLanguage;
    voice = s('voice') ?? voice;
    cloneName = s('clone_name') ?? '';
    readToMe = s('read_to_me') == 'true';
    showCaptions = s('show_captions') != 'false';
    speakForMe = s('speak_for_me') != 'false';
    transcribeMe = s('transcribe_me') != 'false';
    translate = s('translate') != 'false';
    readVoice = s('read_voice') ?? readVoice;
    llmPreset = s('llm_preset') ?? llmPreset;
    llmBaseUrl = s('llm_base_url') ?? llmBaseUrl;
    llmModel = s('llm_model') ?? llmModel;
    llmKey = s('llm_key') ?? '';
    _llmKeys.clear();
    for (final p in llmPresets) {
      if (p.id == chatgptPresetId) continue;
      final saved = s('llm_key_${p.id}');
      if (saved != null && saved.trim().isNotEmpty) {
        _llmKeys[p.id] = saved.trim();
      }
    }
    // Migrate legacy single llm_key slot into the active non-ChatGPT preset.
    if (llmPreset != chatgptPresetId &&
        llmKey.trim().isNotEmpty &&
        !_llmKeys.containsKey(llmPreset)) {
      _llmKeys[llmPreset] = llmKey.trim();
    }
    if (llmPreset != chatgptPresetId) {
      llmKey = _llmKeys[llmPreset] ?? '';
    }
    llmConsent = s('llm_consent') ?? '';
    final cgModel = s('chatgpt_model');
    if (cgModel != null && cgModel.trim().isNotEmpty) {
      chatGptModel = normalizeChatGptModel(cgModel);
    }
    final rawClientId = (s('chatgpt_client_id') ?? '').trim();
    chatGptClientId = rawClientId == chatGptDynamicClientId ? '' : rawClientId;
    chatGptHostId = normalizeChatGptHostId(s('chatgpt_host_id'));
    final cgRaw = s('chatgpt_oauth_tokens');
    if (cgRaw != null && cgRaw.trim().isNotEmpty) {
      try {
        chatGptTokens = ChatGptOAuthTokens.fromJson(jsonDecode(cgRaw));
        if (chatGptClientId.isEmpty && chatGptTokens!.hasIssuedClientId) {
          chatGptClientId = chatGptTokens!.clientId.trim();
        }
        if (chatGptHostId.isEmpty && chatGptTokens!.hostId.isNotEmpty) {
          chatGptHostId = normalizeChatGptHostId(chatGptTokens!.hostId);
        }
      } catch (_) {}
    }
    final mcpRaw = s('mcp_servers');
    if (mcpRaw != null && mcpRaw.trim().isNotEmpty) {
      try {
        final decoded = jsonDecode(mcpRaw);
        if (decoded is List) {
          mcpServers = [for (final item in decoded) ?McpServerConfig.fromJson(item)];
        }
      } catch (_) {}
    }
    agentProactive = s('agent_proactive') != 'false';
    webSearchEnabled = s('web_search_enabled') != 'false';
    useOmnio = s('use_omnio') == 'true';
    appearance = ThemeMode.values.asNameMap()[s('appearance')] ?? appearance;
    final a = s('apps');
    apps = a == null ? null : _appKeys(a).toSet();
    allApps = (!kIsWeb && Platform.isIOS) ? true : s('all_apps') == 'true';
    recent = _appKeys(s('recent_apps') ?? '');
    barStyle = decodeBarStyle(s('bar_style'));
    // Only values the rows offer: the pickers look the stored value up.
    final sp = double.tryParse(s('speed') ?? '');
    if (speeds.containsKey(sp)) speed = sp!;
    final mm = int.tryParse(s('mic_mode') ?? '');
    if (micChoices.any((c) => c.value == mm)) micMode = mm!;
    final ls = s('local_side');
    if (ls == localMe || ls == localThem) localSide = ls!;
    monitor = s('monitor') == 'true';
    final mv = double.tryParse(s('monitor_volume') ?? '');
    if (mv != null && mv >= 0.1 && mv <= 1) monitorVolume = mv;
    final t = s('total_cost');
    if (t != null) {
      try {
        final j = jsonDecode(t) as Map<String, Object?>;
        total = CostMeter.fromJson(j);
        calls = (j['calls'] as num?)?.toInt() ?? 0;
      } catch (_) {}
    }
    gatewayEnabled = s('gateway_enabled') == 'true';
    final gh = s('gateway_host');
    if (gh != null && gh.trim().isNotEmpty) gatewayHost = gh.trim();
    final gp = int.tryParse(s('gateway_port') ?? '');
    if (gp != null && gp > 0 && gp <= 65535) gatewayPort = gp;
    gatewayToken = s('gateway_token') ?? '';
    gatewayPlayFar = s('gateway_play_far') != 'false';
    gatewayServerToken = s('gateway_server_token') ?? '';
    loaded = true;
    notifyListeners();
  }

  static final _keys = [
    'soniox_api_key',
    'soniox_consent',
    'capture_mode',
    'speech_preset',
    'speech_base_url',
    'speech_model',
    'speech_key',
    'share_speech_llm_key',
    'onboarding_completed',
    'onboarding_step',
    'seen_spotlights',
    'lock_screen_show_content',
    'lock_screen_companion',
    'auto_check_updates',
    'update_etag',
    'update_last_check_ms',
    'update_dismissed_version',
    'developer_options_unlocked',
    'their_language',
    'my_language',
    'voice',
    'clone_name',
    'read_to_me',
    'show_captions',
    'speak_for_me',
    'transcribe_me',
    'translate',
    'read_voice',
    'llm_preset',
    'llm_base_url',
    'llm_model',
    'llm_key',
    'llm_consent',
    'chatgpt_oauth_tokens',
    'chatgpt_client_id',
    'chatgpt_host_id',
    'chatgpt_model',
    'mcp_servers',
    'agent_proactive',
    'web_search_enabled',
    'use_omnio',
    'appearance',
    'total_cost',
    'apps',
    'all_apps',
    'recent_apps',
    'bar_style',
    'speed',
    'mic_mode',
    'local_side',
    'monitor',
    'monitor_volume',
    'gateway_enabled',
    'gateway_host',
    'gateway_port',
    'gateway_token',
    'gateway_play_far',
    'gateway_server_token',
    for (final p in speechPresets)
      if (p.id != 'soniox') 'speech_key_${p.id}',
    for (final p in llmPresets)
      if (p.id != chatgptPresetId) 'llm_key_${p.id}',
  ];

  Future<void> setGatewayEnabled(bool v) {
    gatewayEnabled = v;
    return _put('gateway_enabled', '$v');
  }

  Future<void> setGatewayEndpoint({
    required String host,
    int? port,
    String? token,
  }) async {
    gatewayHost = host.trim();
    if (port != null && port > 0 && port <= 65535) gatewayPort = port;
    if (token != null) gatewayToken = token.trim();
    await _put('gateway_host', gatewayHost);
    await _put('gateway_port', '$gatewayPort');
    await _put('gateway_token', gatewayToken);
  }

  Future<void> setGatewayPlayFar(bool v) {
    gatewayPlayFar = v;
    return _put('gateway_play_far', '$v');
  }

  Future<void> setGatewayServerToken(String v) {
    gatewayServerToken = v.trim();
    return _put('gateway_server_token', gatewayServerToken);
  }

  Future<void> setSpeed(double v) {
    speed = v;
    return _put('speed', '$v');
  }

  Future<void> setLocalSide(String v) {
    localSide = v;
    return _put('local_side', v);
  }

  /// True when 手机本地 is enabled but the counterpart language is still
  /// `auto` (on-device models require an explicit language).
  bool get localNeedsExplicitLanguage =>
      localSide.isNotEmpty &&
      theirLanguage == autoLanguage &&
      (translate || localSide == localThem);

  /// 手机本地's languages for [localSide]: what it hears and what it writes
  /// (the same language when only transcribing). Returns null when an
  /// explicit language is required but still set to [autoLanguage].
  ({String source, String target})? get localPair {
    if (localNeedsExplicitLanguage) return null;
    return switch (localSide) {
      localMe => (
        source: myLanguage,
        target: translate ? theirLanguage : myLanguage,
      ),
      localThem => (
        source: theirLanguage,
        target: translate ? myLanguage : theirLanguage,
      ),
      _ => null,
    };
  }

  Future<void> setMicMode(int v) {
    micMode = v;
    return _put('mic_mode', '$v');
  }

  @override
  Future<void> setMonitor(bool v) {
    monitor = v;
    return _put('monitor', v ? 'true' : '');
  }

  @override
  Future<void> setMonitorVolume(double v) {
    monitorVolume = v;
    return _put('monitor_volume', '$v');
  }

  Future<void> setBarStyle(BarStyle v) {
    barStyle = clampStyle(v);
    return _put('bar_style', encodeBarStyle(barStyle));
  }

  static List<AppKey> _appKeys(String s) =>
      s.split(',').map(parseAppKey).nonNulls.toList();

  /// An empty choice is kept as one, not as no choice.
  Future<void> setApps(Set<AppKey> v, {required bool all}) async {
    apps = {...v};
    allApps = all;
    await _store.write('apps', v.map(appKeyText).join(','));
    await _put('all_apps', all ? 'true' : '');
  }

  /// Puts the apps of a call that just started at the front of [recent].
  Future<void> noteUsed(Iterable<AppKey> used) {
    recent = [
      ...used,
      ...recent.where((k) => !used.contains(k)),
    ].take(20).toList();
    return _put('recent_apps', recent.map(appKeyText).join(','));
  }

  /// The chosen apps among [installed].
  List<InstalledApp> chosenApps(List<InstalledApp> installed) {
    final keys = apps ?? suggestedApps(installed, callPackages);
    return [
      for (final a in installed)
        if (keys.contains(keyOf(a))) a,
    ];
  }

  /// The uids a call listens to, in order: empty for every app, null when
  /// no app is chosen.
  List<int>? uidsFor(List<InstalledApp> installed) {
    if (allApps) return const [];
    final uids = chosenApps(installed).map((a) => a.uid).toList()..sort();
    return uids.isEmpty ? null : uids;
  }

  Future<void> _put(String k, String v) async {
    if (v.isEmpty) {
      await _store.delete(k);
    } else {
      await _store.write(k, v);
    }
    notifyListeners();
  }

  Future<void> setSonioxKey(String v) {
    sonioxKey = v.trim();
    return _put('soniox_api_key', sonioxKey);
  }

  Future<void> setConsent(bool v) {
    consent = v;
    return _put('soniox_consent', v ? consentVersion : '');
  }

  Future<void> setLanguages(String theirs, String mine) async {
    theirLanguage = theirs;
    myLanguage = mine;
    await _put('their_language', theirs);
    await _put('my_language', mine);
  }

  Future<void> setVoice(String id, {String cloneName = ''}) async {
    voice = id;
    this.cloneName = cloneName;
    await _put('voice', id);
    await _put('clone_name', cloneName);
  }

  Future<void> setReadVoice(String v) {
    readVoice = v;
    return _put('read_voice', v);
  }

  Future<void> setShowCaptions(bool v) {
    showCaptions = v;
    return _put('show_captions', '$v');
  }

  Future<void> setSpeakForMe(bool v) {
    speakForMe = v;
    return _put('speak_for_me', '$v');
  }

  Future<void> setTranscribeMe(bool v) {
    transcribeMe = v;
    return _put('transcribe_me', '$v');
  }

  Future<void> setTranslate(bool v) {
    translate = v;
    return _put('translate', '$v');
  }

  Future<void> setReadToMe(bool v) {
    readToMe = v;
    return _put('read_to_me', '$v');
  }

  Future<void> setLlm({
    required String preset,
    required String baseUrl,
    required String model,
    required String key,
  }) async {
    final nextPreset = preset.trim();
    final presetChanged = nextPreset != llmPreset;
    final trimmedKey = key.trim();
    llmPreset = nextPreset;
    llmBaseUrl = baseUrl.trim();
    llmModel = model.trim();
    if (nextPreset == chatgptPresetId) {
      llmKey = '';
    } else if (trimmedKey.isNotEmpty) {
      _llmKeys[nextPreset] = trimmedKey;
      llmKey = trimmedKey;
      await _store.write('llm_key_$nextPreset', trimmedKey);
    } else if (presetChanged) {
      llmKey = _llmKeys[nextPreset] ?? '';
    } else {
      _llmKeys.remove(nextPreset);
      llmKey = '';
      await _store.delete('llm_key_$nextPreset');
    }
    await _put('llm_preset', llmPreset);
    await _put('llm_base_url', llmBaseUrl);
    await _put('llm_model', llmModel);
    await _put('llm_key', llmKey);
  }

  /// Clears stored credentials for one speech preset slot without affecting others.
  Future<void> clearSpeechCredentials(String presetId) async {
    final id = presetId.trim();
    if (id == 'soniox') {
      sonioxKey = '';
      await _store.delete('soniox_api_key');
    } else {
      _speechKeys.remove(id);
      await _store.delete('speech_key_$id');
    }
    if (speechPreset == id) {
      speechKey = '';
      if (id == 'custom') {
        speechBaseUrl = '';
        await _store.delete('speech_base_url');
      }
      if (speechPresetById(id).keyOptional) {
        speechModel = '';
        await _store.delete('speech_model');
      }
      await _store.delete('speech_key');
    }
    notifyListeners();
  }

  /// Clears stored credentials for one LLM preset slot without affecting others.
  Future<void> clearLlmCredentials(String presetId) async {
    final id = presetId.trim();
    if (id == chatgptPresetId) {
      chatGptTokens = null;
      await _store.delete('chatgpt_oauth_tokens');
      notifyListeners();
      return;
    }
    _llmKeys.remove(id);
    await _store.delete('llm_key_$id');
    if (llmPreset == id) {
      llmKey = '';
      if (id == 'custom') {
        llmBaseUrl = '';
        await _store.delete('llm_base_url');
      }
      if (llmMetaFor(id).keyOptional) {
        llmModel = '';
        await _store.delete('llm_model');
      }
      await _store.delete('llm_key');
    }
    notifyListeners();
  }

  Future<void> setAppearance(ThemeMode v) {
    appearance = v;
    return _put('appearance', v == ThemeMode.system ? '' : v.name);
  }

  Future<void> setAgentProactive(bool v) {
    agentProactive = v;
    return _put('agent_proactive', '$v');
  }

  Future<void> setWebSearchEnabled(bool v) {
    webSearchEnabled = v;
    return _put('web_search_enabled', '$v');
  }

  /// 0.1.3's 背景资料, one text for every call (who the user is, their
  /// company): it becomes something the assistant remembers, as if the user
  /// had written it there, and goes from settings only once that is saved.
  Future<void> moveBackgroundInto(Memory memory) async {
    // An unreadable memory file is not overwritten; it waits for next time.
    if (memory.error != null) return;
    final old = (await _store.read('background'))?.trim() ?? '';
    // Saved already, when only the delete below failed last time.
    if (old.isNotEmpty && !memory.items.any((i) => i.text == old)) {
      await memory.add(old);
      if (memory.error != null) return;
    }
    await _store.delete('background');
  }

  /// Adds a finished call's cost to the running total; [newCall] false adds
  /// to the last call (its minutes, written after it ended).
  Future<void> addCall(CostMeter m, {bool newCall = true}) {
    total.add(m);
    if (newCall) calls++;
    return _put('total_cost', jsonEncode({...total.toJson(), 'calls': calls}));
  }

  Future<String> ensureChatGptHostId() async {
    final normalized = normalizeChatGptHostId(chatGptHostId);
    if (normalized.isNotEmpty) {
      if (normalized != chatGptHostId) {
        chatGptHostId = normalized;
        await _put('chatgpt_host_id', chatGptHostId);
      }
      return chatGptHostId;
    }
    chatGptHostId = generateChatGptHostId();
    await _put('chatgpt_host_id', chatGptHostId);
    return chatGptHostId;
  }

  Future<void> setChatGptTokens(ChatGptOAuthTokens? tokens) async {
    chatGptTokens = tokens;
    if (tokens == null) {
      await _put('chatgpt_oauth_tokens', '');
    } else {
      if (tokens.hasIssuedClientId) {
        chatGptClientId = tokens.clientId.trim();
        await _put('chatgpt_client_id', chatGptClientId);
      }
      final normalizedHost = normalizeChatGptHostId(tokens.hostId);
      if (normalizedHost.isNotEmpty) {
        chatGptHostId = normalizedHost;
        await _put('chatgpt_host_id', chatGptHostId);
      }
      await _put('chatgpt_oauth_tokens', jsonEncode(tokens.toJson()));
    }
  }

  Future<void> setChatGptModel(String model) {
    final normalized = normalizeChatGptModel(model);
    chatGptModel = normalized;
    return _put('chatgpt_model', normalized);
  }

  Future<void> useChatGptPreset() async {
    llmPreset = chatgptPresetId;
    await _put('llm_preset', chatgptPresetId);
  }

  Future<void> saveMcpServer(
    McpServerConfig server, {
    String? bearerToken,
  }) async {
    final tokenTrimmed = bearerToken?.trim();
    final updatedHasToken = tokenTrimmed == null
        ? server.hasToken
        : tokenTrimmed.isNotEmpty;
    final clean = server.copyWith(hasToken: updatedHasToken);
    final next = [
      for (final s in mcpServers)
        if (s.id != clean.id) s,
      clean,
    ];
    mcpServers = next;
    if (tokenTrimmed != null) {
      if (tokenTrimmed.isEmpty) {
        await _store.delete(clean.tokenKey);
      } else {
        await _store.write(clean.tokenKey, tokenTrimmed);
      }
    }
    await _put(
      'mcp_servers',
      jsonEncode([for (final s in mcpServers) s.toJson()]),
    );
  }

  Future<void> deleteMcpServer(String id) async {
    final removed = mcpServers.where((s) => s.id == id).firstOrNull;
    mcpServers = [
      for (final s in mcpServers)
        if (s.id != id) s,
    ];
    if (removed != null) {
      await _store.delete(removed.tokenKey);
    }
    await _put(
      'mcp_servers',
      mcpServers.isEmpty
          ? ''
          : jsonEncode([for (final s in mcpServers) s.toJson()]),
    );
  }

  Future<String?> readMcpToken(McpServerConfig server) =>
      _store.read(server.tokenKey);

  /// The chosen model service, in the user's words.
  String get llmService => usingChatGpt
      ? 'ChatGPT 账号'
      : llmPresets.where((p) => p.id == llmPreset).firstOrNull?.label ??
            (Uri.tryParse(llmBaseUrl)?.host ?? llmBaseUrl);

  /// What the consent covers: this service at this address, this text. A
  /// different service asks again.
  String get llmConsentId => usingChatGpt
      ? 'chatgpt:api.openai.com:$llmConsentVersion'
      : '$llmPreset@${Uri.tryParse(llmBaseUrl)?.host ?? llmBaseUrl}:$llmConsentVersion';
  bool get llmConsented => llmConsent == llmConsentId;

  Future<void> setLlmConsent(bool v) {
    llmConsent = v ? llmConsentId : '';
    return _put('llm_consent', llmConsent);
  }

  /// A key (or ChatGPT OAuth session) and a model are filled in.
  bool get agentConfigured => usingChatGpt
      ? (chatGptTokens != null && chatGptModel.isNotEmpty)
      : (llmKey.isNotEmpty && llmModel.isNotEmpty);

  /// Call text may go to the model: configured and agreed to.
  bool get agentReady => agentConfigured && llmConsented;

  /// Soniox Omnio full-duplex AI call engine is enabled and ready (only needs
  /// the Soniox API key + Soniox voice consent).
  bool get omnioReady => useOmnio && sonioxKey.isNotEmpty && consent;

  /// Whether AI 代打 mode has at least one ready engine (Omnio or classic LLM).
  bool get aiCallReady => omnioReady || agentReady;

  Future<void> setCaptureMode(CaptureMode v) {
    captureMode = v;
    return _put('capture_mode', v.name);
  }

  Future<void> setSpeechProvider({
    required String preset,
    String? baseUrl,
    String? model,
    String? key,
  }) async {
    final nextPreset = preset.trim();
    final presetChanged = nextPreset != speechPreset;
    speechPreset = nextPreset;
    if (baseUrl != null) {
      speechBaseUrl = baseUrl.trim();
    } else if (presetChanged) {
      speechBaseUrl = speechPresetById(nextPreset).httpEndpoint;
    }
    if (model != null) {
      speechModel = model.trim();
    } else if (presetChanged) {
      speechModel = speechPresetById(nextPreset).defaultModel;
    }
    if (key != null) {
      final trimmed = key.trim();
      if (speechPreset == 'soniox') {
        sonioxKey = trimmed;
        await _put('soniox_api_key', sonioxKey);
      } else {
        if (trimmed.isEmpty) {
          _speechKeys.remove(speechPreset);
        } else {
          _speechKeys[speechPreset] = trimmed;
        }
        await _put('speech_key_$speechPreset', trimmed);
      }
    }
    speechKey = speechPreset == 'soniox'
        ? ''
        : (_speechKeys[speechPreset] ?? '');
    await _put('speech_preset', speechPreset);
    await _put('speech_base_url', speechBaseUrl);
    await _put('speech_model', speechModel);
    await _put('speech_key', speechKey);
  }

  Future<void> setShareSpeechLlmKey(bool v) {
    shareSpeechLlmKey = v;
    return _put('share_speech_llm_key', '$v');
  }

  Future<void> setOnboardingStep(int step) {
    onboardingStep = step;
    return _put('onboarding_step', '$step');
  }

  Future<void> setOnboardingCompleted(bool v) {
    onboardingCompleted = v;
    return _put('onboarding_completed', '$v');
  }

  Future<void> markSpotlightSeen(String id) {
    seenSpotlights = {...seenSpotlights, id};
    return _put('seen_spotlights', seenSpotlights.join(','));
  }

  Future<void> setLockScreenShowContent(bool v) {
    lockScreenShowContent = v;
    return _put('lock_screen_show_content', '$v');
  }

  Future<void> setLockScreenCompanion(bool v) {
    lockScreenCompanion = v;
    return _put('lock_screen_companion', '$v');
  }

  /// Unified lock-screen live glance toggle (replaces the two overlapping switches).
  Future<void> setLockScreenViewEnabled(bool v) async {
    lockScreenShowContent = v;
    lockScreenCompanion = v;
    await _put('lock_screen_show_content', '$v');
    await _put('lock_screen_companion', '$v');
  }

  Future<void> setAutoCheckUpdates(bool v) {
    autoCheckUpdates = v;
    return _put('auto_check_updates', '$v');
  }

  Future<void> setUpdateCache({
    required String etag,
    required int lastCheckMs,
  }) async {
    updateEtag = etag;
    updateLastCheckMs = lastCheckMs;
    await _put('update_etag', etag);
    await _put('update_last_check_ms', '$lastCheckMs');
  }

  Future<void> setUpdateDismissedVersion(String version) {
    updateDismissedVersion = version.trim();
    return _put('update_dismissed_version', updateDismissedVersion);
  }

  Future<void> setDeveloperOptionsUnlocked(bool v) {
    developerOptionsUnlocked = v;
    return _put('developer_options_unlocked', '$v');
  }

  /// Speech providers actually configured by the user (saved key, valid custom
  /// endpoint, or active key-optional preset). Never assumes Soniox or local.
  List<SpeechPreset> get configuredSpeechPresets {
    final out = <SpeechPreset>[];
    for (final p in speechPresets) {
      if (p.id == 'custom') {
        if (speechPreset == 'custom' && speechBaseUrl.trim().isNotEmpty) {
          out.add(p);
        }
        continue;
      }
      if (speechKeyFor(p.id).trim().isNotEmpty) {
        out.add(p);
        continue;
      }
      final sharedLlmId = p.sharedLlmPresetId;
      if (shareSpeechLlmKey &&
          sharedLlmId != null &&
          llmKeyFor(sharedLlmId).trim().isNotEmpty) {
        out.add(p);
        continue;
      }
      if (p.id == speechPreset && p.keyOptional && speechModel.trim().isNotEmpty) {
        out.add(p);
      }
    }
    return out;
  }

  /// LLM providers actually configured by the user (ChatGPT OAuth sign-in,
  /// saved API key across any preset, valid custom endpoint, or active key-optional preset).
  List<LlmPreset> get configuredLlmPresets {
    final out = <LlmPreset>[];
    if (chatGptSignedIn) {
      out.add((
        id: chatgptPresetId,
        label: 'ChatGPT 账号',
        baseUrl: '',
        model: chatGptModel,
        detail: '使用 ChatGPT 订阅额度',
        extra: const <String, Object?>{},
      ));
    }
    for (final p in llmPresets) {
      if (p.id == chatgptPresetId) continue;
      final meta = llmMetaFor(p.id);
      if (p.id == 'custom') {
        if (llmPreset == 'custom' && llmBaseUrl.trim().isNotEmpty) out.add(p);
      } else if (llmKeyFor(p.id).trim().isNotEmpty ||
          (p.id == llmPreset && meta.keyOptional && llmModel.trim().isNotEmpty)) {
        out.add(p);
      }
    }
    return out;
  }

  /// Deduplicated count of configured providers across Speech and LLM
  /// (merges vendors sharing credentials via [SpeechPreset.sharedLlmPresetId]).
  int get configuredProviderCount {
    final ids = <String>{};
    for (final p in configuredSpeechPresets) {
      ids.add(p.sharedLlmPresetId ?? p.id);
    }
    for (final p in configuredLlmPresets) {
      ids.add(p.id);
    }
    return ids.length;
  }

  Future<void> setUseOmnio(bool v) {
    useOmnio = v;
    return _put('use_omnio', '$v');
  }

  /// Provider-specific request fields of the chosen preset.
  Map<String, Object?> get llmExtra => usingChatGpt
      ? const {}
      : llmPresets
                .where((p) => p.id == llmPreset && p.extra.isNotEmpty)
                .firstOrNull
                ?.extra ??
            const {};

  @override
  void dispose() {
    _providerStore?.dispose();
    _providerStore = null;
    super.dispose();
  }
}
