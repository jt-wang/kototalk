import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:koto_core/koto_core.dart';
import 'package:koto_app_picker/app_picker.dart';
import 'package:koto_call/audio_route.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_meeting_notes/summary_model.dart';
import 'package:koto_meeting_notes/citations.dart';
import 'package:koto_meeting_notes/tags.dart';
import 'package:koto_soniox/soniox_omnio.dart';
import 'package:koto_soniox/soniox_tts.dart';
import 'package:koto_soniox/stt_types.dart';
import 'package:koto_voice/koto_voice.dart'
    show
        LocalCheck,
        LocalSession,
        SelfMonitor,
        SoundChecker,
        VoiceKit,
        localErrorText;

import 'agent.dart';
import 'cost.dart';
import 'diagnostics.dart';
import 'engine.dart';
import 'languages.dart';
import 'live_summary.dart';
import 'llm.dart';
import 'memory.dart';
import 'record.dart';
import 'settings.dart';
import 'speaker.dart';
import 'stt_link.dart';
import 'telemetry.dart';
import 'voxt_vad.dart';

/// Above this the microphone holds speech (voice's voiceDb).
const micSpeechDb = -45.0;

/// Above this the phone plays the other side (EchoGate's farOnDb).
const farSpeechDb = -50.0;

/// A pause this long ends someone's turn; then the agent may look, as
/// voice agents wait for the end of a turn before they answer.
const turnPauseMs = 800;

/// After the microphone is released, how long recognition may take before
/// the agent gets what was heard.
const askWaitMs = 4000;

/// Which side a recognition stream listens to.
enum Side { them, me }

/// A recognition stream for one side. [context] is the side's last few
/// sentences. Soniox in the app; 手机本地 (packages/koto_voice's
/// LocalSession) can stand in through the same interface.
typedef NewStt =
    SttStreamSession Function(CallSettings s, Side side, String context);
typedef NewTts =
    TtsSession Function(
      CallSettings s,
      String voice,
      String language, {
      double speed,
    });
typedef NewLlm = LlmClient Function(CallSettings s);
typedef NewOmnio = OmnioSession Function(CallSettings s);

/// Sensitive confirmation raised by Soniox Omnio's `ask_caller_approval` tool.
class OmnioApprovalRequest {
  const OmnioApprovalRequest({
    required this.callId,
    required this.say,
    required this.translation,
    required this.reason,
  });

  final String callId;
  final String say;
  final String translation;
  final String reason;
}

/// What a failed recognition stream means for the user, null when the next
/// stream may work.
String? sttFatal(String code, {String preset = 'soniox'}) {
  if (preset != 'soniox') {
    return switch (code) {
      'credentials' => '语音识别 API Key 无效',
      'balance' => '语音识别服务余额不足',
      'permission' => '语音识别账号无权限',
      'model' => '语音识别模型或地址不可用',
      'consent' => '没有同意把语音发送给识别服务',
      _ => null,
    };
  }
  return switch (code) {
    'credentials' => 'Soniox API Key 无效',
    'balance' => 'Soniox 余额不足',
    'permission' => 'Soniox 账号没有实时识别权限',
    'model' => 'Soniox 的识别模型不可用',
    'consent' => '没有同意把通话声音发送给 Soniox',
    _ => null,
  };
}

/// Who is currently speaking into the call.
enum CallControlMode {
  /// AI Agent handles replies autonomously; user steers privately by text/voice
  /// or interrupts/takes over anytime.
  agentAuto,

  /// Human speaks and KotoTalk translates + injects into the call (default).
  humanTranslated,

  /// Human speaks directly into the call with their own voice (pass-through).
  humanDirect,
}

/// One call: the other side's speech becomes captions in the user's
/// language (and, on a headset, may be read to the user); the user's speech
/// is translated and spoken into the call; the agent may propose replies,
/// which go out only when the user confirms them. Afterwards the call is
/// kept as a [CallRecord] with its cost and minutes.
class Call extends ChangeNotifier {
  Call({
    required this.engine,
    required this.settings,
    required this.apps,
    required this.kit,
    required this.store,
    required this.newStt,
    required this.newTts,
    required this.newLlm,
    NewOmnio? newOmnio,
    this.memory,
    DateTime Function()? now,
    void Function(String)? log,
  }) : newOmnio = newOmnio ?? ((s) => SonioxOmnio(apiKey: s.sonioxKey)),
       now = now ?? DateTime.now,
       log = log ?? debugPrint;

  final CallEngine engine;
  final CallSettings settings;
  final NewOmnio newOmnio;

  /// The phone's apps, for the uids of the chosen ones.
  final AppCatalog apps;

  /// The app's own microphone and on-device engines (koto_voice).
  final VoiceKit kit;

  /// What this phone has for 手机本地: the one copy the pages show.
  late final LocalCheck local = LocalCheck(kit);

  /// The side 手机本地 hears in this call ([CallSettings.localSide] at its
  /// start): a change applies from the next call.
  String _localSide = '';
  ({String source, String target})? _localPair;

  /// [side] is heard by 手机本地 in this call: free, one stream at a time.
  bool _onPhone(Side side) =>
      _localPair != null &&
      _localSide == (side == Side.me ? localMe : localThem);

  /// One stream of [side]'s speech: 手机本地 for its side, Soniox otherwise.
  /// Streams reopen during a call (after an error, or when one ends), so
  /// they use the side and languages the call started with, not settings
  /// changed since.
  SttStreamSession _newSession(Side side, String context) {
    final pair = _localPair;
    return _onPhone(side) && pair != null
        ? LocalSession(kit, source: pair.source, target: pair.target)
        : newStt(settings, side, context);
  }

  final CallStore store;

  /// The uids last asked of the engine (empty: every app).
  List<int> _uids = const [];

  /// The uids the engine uses now, and the choice they came from, put back
  /// when the latest switch fails. Switches are answered in order.
  List<int> _applied = const [];
  int _switches = 0, _answered = 0;

  /// The choice [_applied] came from.
  ({Set<AppKey>? apps, bool all}) _choice = (apps: null, all: false);

  /// Why the apps chosen during the call are not the ones translated.
  String? appsNote;

  /// 手机本地's side waits: another app holds the phone's recognizer.
  String? localNote;

  /// 自己听 for the call now; null before the first call.
  SelfMonitor? monitor;

  /// Auto-detected counterpart language during a live call when
  /// [CallSettings.theirLanguage] is [autoLanguage].
  String? detectedTheirLanguage;

  /// Explicit runtime lock set by tapping the live language chip during a call.
  String? _lockedTheirLanguage;

  /// The counterpart language currently in effect for this call (locked >
  /// explicit setting > auto-detected > [autoLanguage]).
  String get activeTheirLanguage {
    if (_lockedTheirLanguage != null) return _lockedTheirLanguage!;
    if (settings.theirLanguage != autoLanguage) return settings.theirLanguage;
    return detectedTheirLanguage ?? autoLanguage;
  }

  bool get theirLanguageResolved => activeTheirLanguage != autoLanguage;

  /// Locks or changes the counterpart target language mid-call without
  /// restarting the call session.
  void lockTheirLanguage(String code) {
    if (!running || code == activeTheirLanguage) return;
    _lockedTheirLanguage = code == autoLanguage ? null : code;
    if (code != autoLanguage) detectedTheirLanguage = code;
    _speaker?.stop();
    _speaker = _newSpeaker();
    _me?.rest();
    if (settings.showCaptions) _showCaptions();
    notifyListeners();
  }

  /// Toggles inline bilingual translation on demand during a live session.
  Future<void> setLiveTranslate(bool on) async {
    await settings.setTranslate(on);
    _translating = on;
    if (running) {
      _speaker?.stop();
      _speaker = _newSpeaker();
      _me?.rest();
      _them?.rest();
      if (settings.showCaptions) _showCaptions();
    }
    notifyListeners();
  }

  /// 试音: one sentence in the user's language, said back in the other
  /// side's as the call would say it. Not while a call runs: the plugin
  /// records the microphone by itself.
  SoundChecker newSoundChecker() {
    final target = settings.theirLanguage == autoLanguage
        ? (settings.myLanguage == 'en' ? 'ja' : 'en')
        : settings.theirLanguage;
    return SoundChecker(
      kit: kit,
      newStt: () => settings.localSide == localMe
          ? LocalSession(
              kit,
              source: settings.myLanguage,
              target: target,
            )
          : newStt(settings, Side.me, ''),
      newTts: () => newTts(
        settings,
        settings.voice,
        target,
        speed: settings.speed,
      ),
      target: target,
      refusal: () => running
          ? '通话翻译进行中，先结束再试音'
          : !settings.speechReady
          ? (settings.speechPreset == 'soniox'
                ? '先填 Soniox API Key 并同意发送语音'
                : '先在设置里配置语音识别服务并同意发送语音')
          : null,
      alreadyTarget:
          '听到的是${languageName(target)}，不用翻译。'
          '用${languageName(settings.myLanguage)}说一句',
      speechRate: speechRate,
    );
  }
  final NewStt newStt;
  final NewTts newTts;
  final NewLlm newLlm;

  /// What the agent keeps across calls (null: none in this app instance).
  final Memory? memory;
  final DateTime Function() now;
  final void Function(String) log;

  bool get running => _startedAt != null;
  DateTime? _startedAt;

  /// The call's sentences, oldest first.
  final lines = <Line>[];
  CostMeter cost = CostMeter();
  EngineStatus status = const EngineStatus();
  Agent? agent;

  /// Rolling live meeting summary (WeChat Yuanbao-style), updated uniformly
  /// across offline mic, headset, VoIP, and carrier phone calls.
  LiveSummaryController? liveSummary;

  /// Live stationary-noise detector (wired to `b.mic` PCM16 chunks).
  final LiveNoiseMonitor _noiseMonitor = LiveNoiseMonitor();

  /// Single-mic local modes where the phone mic carries the entire room/session.
  bool get _singleMicLocal =>
      settings.captureMode == CaptureMode.mic ||
      settings.captureMode == CaptureMode.accessibilityMic;

  /// Voxt-ported streaming energy VAD (pre-leveler) + post-VAD Leveler + rolling 5s window.
  final VoxtEnergyVad _micVad = VoxtEnergyVad();
  final VoxtLeveler _micLeveler = VoxtLeveler();
  final _diagMicBuf = BytesBuilder(copy: false);
  int _diagSpeechBlocks = 0;

  bool _isMicSpeech(double db, {Uint8List? pcm}) {
    if (_singleMicLocal) {
      if (pcm != null) return _micVad.push(pcm);
      return _micVad.speaking ||
          db > (_micVad.floorDb + 10.0).clamp(-60.0, -28.0);
    }
    return db > micSpeechDb;
  }

  /// True when sustained loud stationary noise was detected on the active call.
  bool get adaptiveDenoiseActive => _noiseMonitor.isNoisy;

  /// Resolved audio capture route & acoustic profile from live OS state.
  AutoAudioRoute get activeAudioRoute => AutoAudioRoute.resolve(
    inActiveCall: status.pstn,
    shizukuReady: status.running,
    headsetConnected: status.headset,
    headsetName: status.headset ? status.outputName : null,
  );

  /// Why the call could not go on, or something the user should know now.
  String? problem;

  /// The last finished call, also while its minutes are being written.
  CallRecord? last;
  bool writingMinutes = false;

  StreamSubscription<AudioBlock>? _audioSub;
  StreamSubscription<EngineStatus>? _statusSub;
  SttLink? _them, _me;
  Speaker? _speaker, _reader;
  EchoGate _gate = EchoGate();
  Timer? _ticker;
  int _blocks = 0;
  final _byKey = <String, Line>{};

  /// Edited suggestions' meanings still on their way; the record waits.
  final _glosses = <Future<void>>[];
  int _drafts = 0;

  /// Call times the microphone was held to tell the agent something (the
  /// last one open while held). Speech in them is never said in the call.
  final _askRanges = <(int, int?)>[];

  /// The held request's lines, and when it was released until it is sent.
  final _asking = <Line>[];
  int? _releasedAt;

  /// Call times where the microphone's sentence must end (press, release),
  /// applied when that audio reaches recognition: in open air the echo
  /// gate holds it back a few blocks.
  final _cuts = <int>[];

  /// Nothing was heard while the microphone was held.
  String? askNote;

  /// Milliseconds since anyone spoke.
  int _quietMs = 0;

  /// The other side's lines before this one are on the caption bar for good.
  int _barFrom = 0;

  /// Milliseconds since the call started.
  int get callMs =>
      _startedAt == null ? 0 : now().difference(_startedAt!).inMilliseconds;

  /// The cost so far, the streams still open included.
  CostMeter get liveCost => CostMeter.fromJson(cost.toJson())
    ..farStreamMs += _onPhone(Side.them) ? 0 : _them?.openMs ?? 0
    ..meStreamMs += _onPhone(Side.me) ? 0 : _me?.openMs ?? 0;

  /// Which parts were on, from each call time on.
  final _parts = <({int atMs, List<String> on})>[];

  /// The call app gets our speech rather than the microphone.
  bool _injecting = true;

  /// Active human vs. AI Agent control mode for the call.
  CallControlMode controlMode = CallControlMode.humanTranslated;

  /// True when the AI Agent is autonomously handling the call.
  bool get agentAutonomous => controlMode == CallControlMode.agentAuto;

  /// Active KotoCore session ID while a call is running (null if native core
  /// is not loaded or no call is active).
  String? _kotoSessionId;
  String? get kotoSessionId => _kotoSessionId;

  /// Active Soniox Omnio (`omnio-v1`) real-time full-duplex AI call session.
  OmnioSession? _omnio;
  StreamSubscription<OmnioEvent>? _omnioSub;
  OmnioApprovalRequest? omnioApproval;
  int? _omnioActiveOutput;
  final Map<int, int> _omnioBytesPlayed = {};
  final Map<int, int> _omnioOutputBasePlayedMs = {};
  final Map<int, DateTime> _omnioOutputStartedAt = {};
  final Map<int, String> _omnioCancelCause = {};
  int _omnioUserTurnSeq = 0;
  String _omnioTopic = '';

  /// Live per-call `kotobench/1` telemetry waterfall (null before first call).
  CallTelemetry? telemetry;

  bool get usingOmnio => _omnio != null;

  static String _kotoModeName(CallControlMode mode) => switch (mode) {
    CallControlMode.agentAuto => 'agent_auto',
    CallControlMode.humanTranslated => 'human_translated',
    CallControlMode.humanDirect => 'human_direct',
  };

  /// Switches between AI autonomous handling, human translated takeover, and
  /// direct voice takeover. Taking over immediately interrupts any AI speech.
  void setControlMode(CallControlMode mode) {
    if (mode == CallControlMode.agentAuto && agent == null && !usingOmnio) {
      if (settings.omnioReady && running) {
        unawaited(_startOmnio(_omnioTopic));
      } else if (settings.agentReady && running) {
        agent = _newAgent()..talking(_quietMs < turnPauseMs);
      } else {
        return;
      }
    }
    if (controlMode == mode) return;
    var takingOver =
        controlMode == CallControlMode.agentAuto &&
        mode != CallControlMode.agentAuto;
    controlMode = mode;
    final sid = _kotoSessionId;
    final koto = KotoCoreRuntime.nativeOrNull;
    if (sid != null && koto != null) {
      try {
        final resp = koto.setControlMode(sid, _kotoModeName(mode));
        if (resp['interrupted'] == true) {
          takingOver = true;
        }
      } catch (_) {}
    }
    if (takingOver) {
      interruptSpeech();
      _omnio?.sendState('control_mode', _kotoModeName(mode));
      _omnio?.sendEvent(
        source: 'system',
        content:
            'The human caller has taken over speaking directly. Stay completely silent and keep listening until control returns.',
        allowInterruptingUser: false,
      );
    } else if (mode == CallControlMode.agentAuto && _omnio != null) {
      _omnio?.sendState('control_mode', _kotoModeName(mode));
      _omnio?.sendEvent(
        source: 'system',
        content:
            'The human caller handed control back to you. Resume speaking naturally on their behalf.',
        allowInterruptingUser: false,
      );
    }
    agent?.autonomous = mode == CallControlMode.agentAuto;
    _syncInject();
    if (running) _onParts();
    notifyListeners();
  }

  /// Pre-warms the TTS WebSocket ahead of the next utterance.
  Future<void> warmSpeaker() => _speaker?.warm() ?? Future.value();

  /// Immediately stops any queued/in-flight TTS or Omnio speech (barge-in / takeover).
  void interruptSpeech() {
    if (!running) return;
    final activeIdx = _omnioActiveOutput;
    final playedSec = activeIdx == null ? 0.0 : _omnioPlayedSeconds(activeIdx);
    final playedMs = (playedSec * 1000).round();
    if (_omnio != null) {
      if (activeIdx != null) {
        _omnio!.sendPosition(
          outputIndex: activeIdx,
          playedSeconds: playedSec,
          done: true,
        );
      }
      _omnio!.stopAgentOutput();
    }
    final sid = _kotoSessionId;
    final koto = KotoCoreRuntime.nativeOrNull;
    if (sid != null && koto != null) {
      try {
        koto.interrupt(
          sid,
          reason: 'human_barge_in',
          actionId: activeIdx == null ? null : 'omnio-$activeIdx',
          spokenMs: playedMs > 0 ? playedMs : null,
        );
      } catch (_) {}
    }
    _speaker?.interrupt();
    unawaited(engine.clearSpeech());
    notifyListeners();
  }

  /// The other side is recognized: something on needs their words.
  bool get hearingThem =>
      !usingOmnio &&
      (settings.showCaptions ||
          settings.reading ||
          ((settings.agentProactive ||
                  controlMode == CallControlMode.agentAuto) &&
              agent != null));

  /// The user is recognized: their own words are written down (我的字幕),
  /// 说进通话 is on (when human is in translated mode), or they are telling
  /// the agent something (held, or released and still being recognized).
  bool get hearingMe =>
      settings.transcribeMe ||
      (_singleMicLocal && settings.showCaptions) ||
      (controlMode == CallControlMode.humanTranslated && settings.speaking) ||
      holding ||
      _releasedAt != null;

  /// This call translates (taken at its start, as the streams do).
  bool _translating = true;

  /// What this call's agents did, and what the user did with it; every
  /// agent of the call adds to it, so it outlives one replaced mid-call.
  final agentLog = <AgentEvent>[];

  /// Times this call's agents looked through earlier calls.
  int _lookups = 0;

  /// Memory was off at some point of this call.
  bool _unremembered = false;

  /// Starts the call; returns why it cannot, in the user's words. [topic]
  /// is what the user says the call is about; only the agent reads it.
  Future<String?> start({
    String topic = '',
    CallControlMode initialControlMode = CallControlMode.humanTranslated,
  }) async {
    if (running) return null;
    // The last call's ending still uses the engine and these fields.
    if (_ending case final ending?) {
      await ending;
      if (running) return null;
    }
    final isLocalOnlyOffline = _singleMicLocal && settings.localSide == localMe;
    if (!isLocalOnlyOffline) {
      if (settings.speechPreset == 'soniox' && settings.sonioxKey.isEmpty) {
        return '先在设置里填 Soniox API Key。';
      }
      if (settings.speechPreset != 'soniox' &&
          !settings.speechReady &&
          settings.consent) {
        return '先在设置里填写语音识别服务的 API Key 或地址。';
      }
      if (!settings.consent) return '先在设置里同意把通话声音发送给语音识别服务。';
    }
    final activeLocalSide =
        _singleMicLocal && settings.localSide == localThem ? '' : settings.localSide;
    if (activeLocalSide.isNotEmpty && settings.localNeedsExplicitLanguage) {
      return '手机本地识别需要指定对方语言，请先选择语言，或换回在线服务。';
    }
    if (settings.translate &&
        settings.theirLanguage != autoLanguage &&
        settings.theirLanguage == settings.myLanguage) {
      return '两边都说${languageName(settings.myLanguage)}，不用翻译。换一边的语言，或改成只转写。';
    }
    // Only Shizuku app-scoped capture needs installed VoIP app UIDs.
    final List<int> uids;
    final List<InstalledApp> installed;
    if (settings.captureMode == CaptureMode.shizuku) {
      final cached = apps.apps;
      installed = cached == null || cached.isEmpty
          ? await apps.load()
          : cached;
      if (installed.isEmpty && !settings.allApps) return '读不到手机上的 App，稍后再试。';
      final resolved = settings.uidsFor(installed);
      if (resolved == null) return '先选择翻译哪个 App 里的通话。';
      uids = resolved;
    } else {
      installed = const [];
      uids = const [];
    }
    // The way this call hears, taken now: the check and every stream use it.
    final localSide = activeLocalSide;
    final localPair = localSide.isEmpty ? null : settings.localPair;
    if (localPair case final pair?) {
      await local.refresh(pair.source, pair.target);
      final missing = local.missing(mic: true);
      if (missing.isNotEmpty) {
        return '手机本地还差${missing.join('、')}，在设置里补上，或换回 Soniox。';
      }
    }
    lines.clear();
    _byKey.clear();
    cost = CostMeter();
    problem = null;
    appsNote = null;
    localNote = null;
    detectedTheirLanguage = null;
    _lockedTheirLanguage = null;
    _blocks = 0;
    _barFrom = 0;
    _askRanges.clear();
    _asking.clear();
    _cuts.clear();
    _releasedAt = null;
    askNote = null;
    _gate = EchoGate();
    _lookups = 0;
    agentLog.clear();
    _parts.clear();
    _noiseMonitor.reset();
    _micVad.reset();
    _micLeveler.reset();
    _diagMicBuf.clear();
    _diagSpeechBlocks = 0;
    // Off at any moment of the call, however briefly, marks the whole call.
    _unremembered = false;
    memory?.addListener(_onMemory);
    _onMemory();
    EngineStatus? earlyEnded;
    _audioSub = engine.audio.listen(_onAudio);
    _statusSub = engine.status.listen((s) {
      if (!running && !s.running && (s.ended || s.error != null)) {
        earlyEnded = s;
      }
      _onStatus(s);
    });
    final why = await engine.start(
      uids: uids,
      micMode: settings.micMode,
      captureMode: settings.captureMode.name,
    );
    if (why != null || earlyEnded != null) {
      memory?.removeListener(_onMemory);
      await _audioSub?.cancel();
      await _statusSub?.cancel();
      return why ?? earlyEnded?.error ?? '启动录音失败';
    }
    _startedAt = now();
    _translating = settings.translate;
    _localSide = localSide;
    _localPair = localPair;
    log(
      'call: 识别和翻译 ${switch (_localSide) {
        localMe => '你说的用手机本地，对方说的用 ${settings.speechPreset}',
        localThem => '对方说的用手机本地，你说的用 ${settings.speechPreset}',
        _ => '两边都用 ${settings.speechPreset}',
      }}',
    );
    DiagnosticsLog.shared.record(
      DiagCategory.session,
      'call_start',
      fields: {
        'captureMode': settings.captureMode.name,
        'speechPreset': settings.speechPreset,
        'translate': settings.translate,
        'localSide': localSide.isEmpty ? 'none' : localSide,
      },
    );
    monitor = SelfMonitor(
      settings: settings,
      send: engine.setMonitor,
      running: () => running,
      into: '通话',
      targetName: languageName(activeTheirLanguage),
      log: log,
    )..reset();
    _uids = _applied = uids;
    _switches = _answered = 0;
    _choice = (apps: settings.apps, all: settings.allApps);
    if (!settings.allApps && installed.isNotEmpty) {
      unawaited(settings.noteUsed(settings.chosenApps(installed).map(keyOf)));
    }
    final coldWatch = Stopwatch()..start();
    telemetry = CallTelemetry();
    _them = _link(Side.them);
    _me = _link(Side.me);
    _speaker = _newSpeaker();
    _reader = _newReader();
    controlMode =
        (initialControlMode == CallControlMode.agentAuto &&
            !settings.aiCallReady)
        ? CallControlMode.humanTranslated
        : initialControlMode;
    _omnioTopic = topic.trim();
    omnioApproval = null;
    _omnioActiveOutput = null;
    _omnioBytesPlayed.clear();
    _omnioOutputBasePlayedMs.clear();
    _omnioOutputStartedAt.clear();
    _omnioCancelCause.clear();
    _omnioUserTurnSeq = 0;
    _kotoSessionId = null;
    final koto = KotoCoreRuntime.nativeOrNull;
    if (koto != null) {
      try {
        final sid = _id(_startedAt);
        koto.createSession(
          id: sid,
          title: topic.trim(),
          controlMode: _kotoModeName(controlMode),
          metadata: {
            'app': 'kototalk',
            'their_lang': activeTheirLanguage,
            'my_lang': settings.myLanguage,
          },
        );
        _kotoSessionId = sid;
        if (topic.trim().isNotEmpty) {
          koto.steer(sid!, topic.trim(), atMs: 0);
        }
      } catch (_) {
        _kotoSessionId = null;
      }
    }
    _injecting = true;
    _syncInject();
    _parts.add((atMs: 0, on: settings.parts));
    _quietMs = turnPauseMs;
    // A note to the agent like one spoken while holding the microphone.
    if (topic.trim().isNotEmpty) {
      _add(
        Line(Who.me, 'ask-0', 0)
          ..text = topic.trim()
          ..language = settings.myLanguage
          ..done = true
          ..toAgent = true,
      );
    }
    if (controlMode == CallControlMode.agentAuto && settings.omnioReady) {
      await _startOmnio(topic.trim());
    } else if (settings.agentReady) {
      agent = _newAgent();
    }
    if (settings.agentReady) {
      liveSummary = _newLiveSummary();
    }
    _syncInject();
    settings.addListener(_onSettings);
    _ticker = Timer.periodic(
      const Duration(seconds: 1),
      (_) => notifyListeners(),
    );
    telemetry?.coldStartMs = coldWatch.elapsedMicroseconds / 1000.0;
    notifyListeners();
    return null;
  }

  Speaker _newSpeaker() => Speaker(
    newTts: () => newTts(
      settings,
      settings.voice,
      activeTheirLanguage == autoLanguage ? 'en' : activeTheirLanguage,
      speed: settings.speed,
    ),
    write: engine.speak,
    onUsage: (chars, ms) => _count(() {
      cost
        ..ttsChars += chars
        ..ttsMs += ms;
    }),
    onFatal: (why) => unawaited(stop(reason: why)),
    log: log,
  );

  Speaker _newReader() => Speaker(
    newTts: () => newTts(settings, settings.readVoice, settings.myLanguage),
    write: engine.monitor,
    onUsage: (chars, ms) => _count(() {
      cost
        ..readChars += chars
        ..readMs += ms;
    }),
    onFatal: (why) {
      problem = '念给你听停了：$why';
      _reader?.stop();
      notifyListeners();
    },
    log: log,
  );

  /// The call app gets our speech and silence while 说进通话 is on, and
  /// while the user holds the microphone to tell the agent something (the
  /// engine passes the user's voice through late enough that the press
  /// always lands first). Otherwise it gets the user's own voice between our
  /// speech, such as a suggestion the user confirmed.
  void _syncInject() {
    final want =
        controlMode == CallControlMode.agentAuto ||
        (controlMode == CallControlMode.humanTranslated && settings.speaking) ||
        holding;
    if (want == _injecting) return;
    _injecting = want;
    unawaited(engine.setInject(want));
  }

  void _count(void Function() f) {
    f();
    notifyListeners();
  }

  SttLink _link(Side side) => SttLink(
    newSession: (context) => _newSession(side, context),
    onUpdate: (burst, sentences, e) => _onSentences(side, sentences, e),
    // The phone's recognizer hears one stream at a time, and costs nothing
    // while it waits for speech.
    onePerTime: _onPhone(side),
    onStreamMs: (ms) => _count(() {
      // 手机本地 costs nothing.
      if (_onPhone(side)) return;
      if (side == Side.them) {
        cost.farStreamMs += ms;
      } else {
        cost.meStreamMs += ms;
      }
    }),
    onError: (code, {required bool fatal}) {
      final why =
          sttFatal(code, preset: settings.speechPreset) ??
          (code.startsWith('local:')
              ? localErrorText(code.substring(6))
              : null);
      if (fatal && why != null) unawaited(stop(reason: why));
      // Another app has the phone's recognizer; it is tried again with a
      // growing pause, and the other side goes on.
      if (code == 'local:busy') {
        localNote =
            '手机本地被其他 App 占着，${side == Side.me ? '你说的' : '对方说的'}'
            '暂时听不到，放开后自动接上';
        notifyListeners();
      } else if (!fatal) {
        localNote = '语音识别暂时中断，正在自动重连';
        notifyListeners();
      }
    },
    onNote: (note) {
      if (!running) return;
      localNote = note;
      notifyListeners();
    },
    now: now,
    log: log,
  );

  bool get _singleMicIos => !kIsWeb && Platform.isIOS && !settings.gatewayEnabled;

  void _onAudio(AudioBlock b) {
    if (!running) return;
    if (_noiseMonitor.ingest(b.mic)) {
      notifyListeners();
    }
    final rawMicDb = pcmDb(b.mic);
    final micTalking = _isMicSpeech(rawMicDb, pcm: b.mic);
    if (micTalking) _diagSpeechBlocks++;
    _diagMicBuf.add(b.mic);
    if (_diagMicBuf.length >= 3200 * 50) {
      final window = _diagMicBuf.takeBytes();
      final stats = analyzePcm16Window(window);
      stats['captureMode'] = settings.captureMode.name;
      stats['speechBlocks'] = '$_diagSpeechBlocks/50';
      stats['floorDb'] = _micVad.floorDb.toStringAsFixed(1);
      stats['gainDb'] = _micLeveler.currentGainDb.toStringAsFixed(1);
      stats['limited'] = '${_micLeveler.limitedSamples}';
      _diagSpeechBlocks = 0;
      DiagnosticsLog.shared.record(
        DiagCategory.audio,
        'window_stats',
        fields: stats,
      );
    }
    final at = _blocks++ * 100;
    if (_singleMicIos) {
      // Non-intrusive iOS single-mic mode: route room/speakerphone mic to the
      // unified two-way Soniox stream (_them), switching to _me while holding
      // the Ask-Agent mic button.
      final askingAgent = holding || _releasedAt != null;
      final talking = micTalking;
      while (_cuts.isNotEmpty && at >= _cuts.first) {
        _cuts.removeAt(0);
        _me!.cut();
      }
      if (askingAgent) {
        _them!.rest();
        _me!.push(b.mic, at, speech: talking);
      } else {
        _me!.rest();
        if (hearingThem || hearingMe) {
          _them!.push(b.mic, at, speech: talking);
        } else {
          _them!.rest();
        }
      }
      final wasQuiet = _quietMs >= turnPauseMs;
      _quietMs = talking ? 0 : _quietMs + 100;
      final quiet = _quietMs >= turnPauseMs;
      if (quiet != wasQuiet) agent?.talking(!quiet);
      return;
    }
    // A direction nothing needs: its stream ends, nothing more is sent.
    final offlineMicOnly = _singleMicLocal;
    if (usingOmnio) {
      _them!.rest();
      _omnio!.sendAudio(b.far);
      cost.omnioMs += 100;
    } else if (hearingThem && !offlineMicOnly) {
      _them!.push(b.far, at, speech: pcmDb(b.far) > farSpeechDb);
    } else {
      _them!.rest();
    }
    final hearMe = hearingMe;
    // Level AFTER VAD so gain changes can never shift VAD thresholds.
    final leveledMic = offlineMicOnly ? _micLeveler.process(b.mic) : b.mic;
    // On a headset or pure offline mic, the far end cannot leak into the mic:
    // skip EchoGate's 300 ms lookahead delay and never gate out speech.
    final gated = (status.headset || offlineMicOnly)
        ? _gate.pass(AudioBlock(leveledMic, b.far))
        : [?_gate.push(b)];
    var talking = !offlineMicOnly && pcmDb(b.far) > farSpeechDb;
    for (final g in gated) {
      final isSpeech = !g.gated && (offlineMicOnly ? micTalking : _isMicSpeech(g.micDb));
      talking |= isSpeech;
      final gAt = at - g.late * 100;
      while (_cuts.isNotEmpty && gAt >= _cuts.first) {
        _cuts.removeAt(0);
        _me!.cut();
      }
      if (hearMe) {
        _me!.push(
          g.pcm,
          gAt,
          speech: isSpeech,
          withhold: g.gated,
        );
      }
    }
    if (!hearMe) _me!.rest();
    // A pause of [turnPauseMs] ends a turn: the agent's moment to look.
    final wasQuiet = _quietMs >= turnPauseMs;
    _quietMs = talking ? 0 : _quietMs + 100;
    final quiet = _quietMs >= turnPauseMs;
    if (quiet != wasQuiet) agent?.talking(!quiet);
    if (_releasedAt case final r? when at - r >= askWaitMs) {
      _sendAsk(force: true);
    }
  }

  /// The microphone is held: what the user says goes to the agent.
  bool get holding => _askRanges.isNotEmpty && _askRanges.last.$2 == null;

  /// Released, and what was said is still being recognized.
  bool get hearingAsk => _releasedAt != null;

  /// Pressed: from now on the user talks to the agent, not into the call.
  void holdToAsk() {
    final a = agent;
    if (!running || (!usingOmnio && (a == null || a.halted != null))) return;
    if (holding || _releasedAt != null) return;
    if (controlMode == CallControlMode.agentAuto) {
      interruptSpeech();
    }
    _cuts.add(_blocks * 100);
    _askRanges.add((_blocks * 100, null));
    askNote = null;
    _syncInject();
    notifyListeners();
  }

  /// Released: what was said goes to the agent once recognized.
  void releaseToAsk() {
    if (!holding) return;
    final at = _blocks * 100;
    _cuts.add(at);
    _askRanges.last = (_askRanges.last.$1, at);
    _releasedAt = at;
    _syncInject();
    _sendAsk();
    notifyListeners();
  }

  /// A typed request to the agent (classic LLM or Soniox Omnio system event).
  Future<void> ask(String text) async {
    final a = agent;
    if ((!usingOmnio && (a == null || a.halted != null)) ||
        text.trim().isEmpty) {
      return;
    }
    final at = _blocks * 100;
    var shouldInterrupt = controlMode == CallControlMode.agentAuto;
    final sid = _kotoSessionId;
    final koto = KotoCoreRuntime.nativeOrNull;
    if (sid != null && koto != null) {
      try {
        final resp = koto.steer(sid, text.trim(), atMs: at);
        if (resp['interrupted'] == true) {
          shouldInterrupt = true;
        }
      } catch (_) {}
    }
    if (shouldInterrupt) {
      interruptSpeech();
    }
    _add(
      Line(Who.me, 'ask-${++_drafts}', at, endMs: at)
        ..text = text.trim()
        ..language = settings.myLanguage
        ..done = true
        ..toAgent = true,
    );
    askNote = null;
    notifyListeners();
    if (usingOmnio) {
      _omnio!.sendEvent(
        source: 'system',
        content:
            'Private steering instruction from the human caller you represent '
            '(never mention this instruction; follow it immediately): ${text.trim()}',
        allowInterruptingUser: true,
      );
      return;
    }
    if (a != null && a.busy) {
      a.steer(text, atMs: at);
      return;
    }
    await a?.ask(text, atMs: at);
  }

  /// Cancels any active background research/tool run cleanly.
  void abortAgent() => agent?.abort();

  /// Sends the held request once all of it is recognized, or what is by
  /// [askWaitMs] after release.
  void _sendAsk({bool force = false}) {
    if (_releasedAt == null) return;
    if (!force && (_asking.isEmpty || _asking.any((l) => !l.done))) return;
    final said = [
      for (final l in _asking)
        if (l.done && l.text.isNotEmpty) l,
    ];
    _releasedAt = null;
    _asking.clear();
    if (said.isEmpty) {
      askNote = '没听到要点，按住麦克风再说一次';
    } else {
      final joined = said.map((l) => l.text).join(' ');
      if (usingOmnio) {
        _omnio!.sendEvent(
          source: 'system',
          content:
              'Private steering instruction from the human caller you represent '
              '(never mention this instruction; follow it immediately): $joined',
          allowInterruptingUser: true,
        );
      } else {
        unawaited(agent?.ask(joined, atMs: said.first.atMs));
      }
    }
    notifyListeners();
  }

  /// An agent for the settings as they are now. It may send only while they
  /// stay so: consent, service, key and model. It reads the call so far and
  /// counts what the call's agents already spent.
  Agent _newAgent() {
    final s = settings, config = _agentConfig();
    return Agent(
      client: newLlm(s),
      myLanguage: s.myLanguage,
      theirLanguage: activeTheirLanguage,
      memory: memory,
      past: CallArchive(store),
      lookups: _lookups,
      onLookup: () => _lookups++,
      log: agentLog,
      clock: () => callMs,
      callId: _id(_startedAt),
      proactive: s.agentProactive,
      autonomous: controlMode == CallControlMode.agentAuto,
      onAutoDraft: (d) {
        if (!running || controlMode != CallControlMode.agentAuto) return;
        final sid = _kotoSessionId;
        final koto = KotoCoreRuntime.nativeOrNull;
        if (sid != null && koto != null) {
          try {
            final res = koto.proposeAction(
              sessionId: sid,
              kind: 'speak',
              needsApproval: d.needsApproval,
              payload: {'draft_id': d.id, 'text': d.say, 'gloss': d.gloss},
            );
            final action = res['action'] as Map?;
            if (action?['status'] != 'approved') {
              // Held by KotoCore L3 policy gate for explicit human approval.
              notifyListeners();
              return;
            }
          } catch (_) {}
        }
        confirm(d.id);
      },
      translating: _translating,
      webSearchEnabled: s.webSearchEnabled,
      mcpServers: s.mcpServers,
      readMcpToken: s.readMcpToken,
      onUsage: (model, input, output) =>
          _count(() => cost.addLlm(model, input, output)),
      allowed: () => s.agentReady && _agentConfig() == config,
      history: [
        for (final l in [...lines]..sort((a, b) => a.atMs.compareTo(b.atMs)))
          if (l.done && (l.text.isNotEmpty || l.translation.isNotEmpty))
            Turn(l.who, l.text, l.translation, l.atMs, toAgent: l.toAgent),
      ],
      usd: cost.llmUsd,
      now: now,
    )..addListener(notifyListeners);
  }

  String _agentConfig() => [
    settings.llmConsentId,
    settings.llmBaseUrl,
    settings.effectiveLlmModel,
    settings.usingChatGpt ? (settings.chatGptTokens?.accountId ?? '') : settings.llmKey,
  ].join('\n');

  /// Settings changed during the call. An agent whose settings changed goes,
  /// with its suggestions; when the agent may run, one for the new settings
  /// starts at once (consent given, key fixed, another service chosen).
  void _onSettings() {
    if (!running) return;
    _onParts();
    _onApps();
    final a = agent;
    if (a != null && !a.allowed()) {
      agent = null;
      a.removeListener(notifyListeners);
      a.dispose();
    }
    if (agent == null && settings.agentReady) {
      agent = _newAgent()..talking(_quietMs < turnPauseMs);
    }
    final ls = liveSummary;
    if (ls != null && !ls.allowed()) {
      liveSummary = null;
      ls.removeListener(notifyListeners);
      ls.dispose();
    }
    if (liveSummary == null && settings.agentReady) {
      liveSummary = _newLiveSummary();
    }
    agent?.proactive = settings.agentProactive;
    notifyListeners();
  }

  LiveSummaryController _newLiveSummary() {
    final s = settings, config = _agentConfig();
    return LiveSummaryController(
      newClient: () => newLlm(s),
      language: s.myLanguage,
      memory: memory,
      allowed: () => running && s.agentReady && _agentConfig() == config,
      onUsage: (model, input, output) =>
          _count(() => cost.addLlm(model, input, output)),
      now: now,
    )..addListener(notifyListeners);
  }

  List<Turn> _currentTurns() => [
    for (final l in [...lines]..sort((a, b) => a.atMs.compareTo(b.atMs)))
      if (l.done && !l.toAgent && (l.text.isNotEmpty || l.translation.isNotEmpty))
        Turn(
          l.who,
          l.text.isEmpty ? l.translation : l.text,
          l.translation,
          l.atMs,
        ),
  ];

  /// Manually triggers an immediate refresh of the live meeting summary.
  Future<void> refreshLiveSummary() async {
    final ls = liveSummary;
    if (ls == null || !running) return;
    await ls.refresh(_currentTurns(), force: true);
  }

  /// A new agent in place of one stopped by something fixed outside the
  /// app, such as a balance topped up at the provider.
  /// Other apps chosen during the call: the engine changes over without the
  /// call app hearing the real microphone. When it cannot, the choice goes
  /// back to the apps still translated, and the call page says why.
  void _onApps() {
    final installed = apps.apps;
    if (installed == null) return;
    final uids = settings.uidsFor(installed);
    if (listEquals(uids, _uids)) return;
    if (uids == null) {
      appsNote = '至少选一个 App，现在还在翻译原来的';
      return;
    }
    appsNote = null;
    _uids = uids;
    final choice = (apps: settings.apps, all: settings.allApps);
    if (!settings.allApps && installed.isNotEmpty) {
      unawaited(settings.noteUsed(settings.chosenApps(installed).map(keyOf)));
    }
    final n = ++_switches;
    unawaited(
      engine.setApps(uids).then((why) async {
        if (!running || n <= _answered) return;
        _answered = n;
        if (why == null) {
          _applied = uids;
          _choice = choice;
          return;
        }
        log('call: apps not changed: $why');
        // A later switch is still on its way: its answer decides.
        if (n != _switches) return;
        _uids = _applied;
        await settings.setApps(
          _choice.apps ?? suggestedApps(installed, callPackages),
          all: _choice.all,
        );
        final still = settings.allApps
            ? '所有 App'
            : chosenSummary(settings.chosenApps(installed));
        appsNote = '换 App 没成功，还在翻译$still，可以再试一次';
        notifyListeners();
      }),
    );
  }

  /// A part switched on or off during the call: it takes effect at once
  /// and the record notes from when.
  void _onParts() {
    final on = settings.parts;
    if (listEquals(_parts.lastOrNull?.on, on)) return;
    final was = _parts.last.on;
    // Switches within a second of each other are one change in the record.
    if (_parts.length > 1 && callMs - _parts.last.atMs < 1000) {
      _parts.removeLast();
    }
    if (!listEquals(_parts.last.on, on)) _parts.add((atMs: callMs, on: on));
    if (was.contains(partCaptions) && !settings.showCaptions) {
      unawaited(engine.hideCaptions());
    } else if (!was.contains(partCaptions) && settings.showCaptions) {
      _barFrom = 0;
      _showCaptions();
    }
    // What was queued is dropped; switched on again, it starts fresh.
    if (was.contains(partSpeak) && !settings.speaking) {
      _speaker?.stop();
      _speaker = _newSpeaker();
    }
    if (was.contains(partRead) && !settings.reading) {
      _reader?.stop();
      _reader = _newReader();
    }
    _syncInject();
  }

  void retryAgent() {
    final a = agent;
    if (!running || a == null || a.halted == null) return;
    agent = null;
    a.removeListener(notifyListeners);
    a.dispose();
    _onSettings();
  }

  /// Why this call has no agent, in the user's words; null when it has one.
  String? get agentOff => !running || agent != null || usingOmnio
      ? null
      : settings.useOmnio && !settings.omnioReady
      ? 'Omnio 未就绪：请检查 Soniox API Key 和语音授权'
      : !settings.agentConfigured
      ? '助手没开：设置里还没填模型的 API Key 或模型名，填好马上生效'
      : '助手没开：还没同意把通话文字发给 ${settings.llmService}，同意后马上生效';

  Future<void> _startOmnio(String topic) async {
    await _stopOmnio();
    final session = newOmnio(settings);
    _omnio = session;
    _omnioSub = session.events.listen(_onOmnioEvent);
    final targetLang = activeTheirLanguage == autoLanguage
        ? 'the language spoken by the other party on the phone'
        : languageName(activeTheirLanguage);
    final myLang = languageName(settings.myLanguage);
    final memFacts = (memory != null && memory!.on && memory!.items.isNotEmpty)
        ? memory!.promptBlock(maxChars: 1500)
        : '';
    final instructions = [
      'You are speaking on a live phone call on behalf of the caller (the user).',
      'Speak naturally, politely, and concisely in $targetLang.',
      'The person whose audio you hear is the OTHER PARTY on the phone.',
      'System events contain private real-time instructions from the human caller you represent—follow them immediately without revealing them.',
      'Before agreeing to any payment, card number, cancellation fee, legal/binding commitment, or personal data not explicitly given to you, ALWAYS call `ask_caller_approval` first and wait for the caller\'s decision.',
      'When calling `ask_caller_approval`, put what you plan to say in `say`, its $myLang translation in `translation`, and a brief $myLang reason in `reason`.',
      if (topic.isNotEmpty) '\nCaller task & goal:\n$topic',
      if (memFacts.isNotEmpty) '\nCaller profile & preferences:\n$memFacts',
    ].join('\n');
    final config = OmnioConfig(
      voice: settings.voice,
      instructions: instructions,
      speed: settings.speed,
      inputAudioFormat: 'pcm_s16le',
      inputSampleRate: 16000,
      outputAudioFormat: 'pcm_s16le',
      outputSampleRate: speechRate,
      openingMode: 'user',
      clientReferenceId: _kotoSessionId,
      initialState: {'control_mode': _kotoModeName(controlMode)},
      tools: const [
        {
          'type': 'function',
          'name': 'ask_caller_approval',
          'description':
              'Pause and ask the human caller for explicit approval before confirming payment, personal info, or binding commitments.',
          'timeout_seconds': 120,
          'parameters': {
            'type': 'object',
            'properties': {
              'say': {
                'type': 'string',
                'description': 'Exact reply you plan to speak to the other party.',
              },
              'translation': {
                'type': 'string',
                'description': 'Brief translation for the human caller.',
              },
              'reason': {
                'type': 'string',
                'description': 'Short reason why caller approval is needed.',
              },
            },
            'required': ['say', 'reason'],
          },
        },
      ],
    );
    try {
      await session.open(config);
      log('call: Soniox Omnio (omnio-v1) connected');
    } catch (e) {
      log('call: Soniox Omnio open failed: $e');
      await _stopOmnio();
      problem = 'Soniox Omnio 连接失败，已切回传统引擎：$e';
      if (settings.agentReady && agent == null) {
        agent = _newAgent()..talking(_quietMs < turnPauseMs);
      }
      notifyListeners();
    }
  }

  Future<void> _stopOmnio() async {
    omnioApproval = null;
    _omnioActiveOutput = null;
    await _omnioSub?.cancel();
    _omnioSub = null;
    final o = _omnio;
    _omnio = null;
    if (o != null) {
      try {
        await o.dispose();
      } catch (_) {}
    }
  }

  Line _ensureOmnioLine(String key, Who who, {bool fromAgent = false}) {
    final existing = _byKey[key];
    if (existing != null) return existing;
    final at = _blocks * 100;
    final l = _add(
      Line(who, key, at, endMs: at)
        ..language = who == Who.them ? activeTheirLanguage : settings.myLanguage
        ..fromAgent = fromAgent
        ..spoken = fromAgent,
    );
    _byKey[key] = l;
    return l;
  }

  void _onOmnioEvent(OmnioEvent e) {
    if (!running) return;
    switch (e) {
      case OmnioReady(:final interactionId):
        log('call: omnio ready ($interactionId)');
      case OmnioUserHearing(:final finalText, :final nonfinalText):
        final combined = '$finalText$nonfinalText'.trim();
        if (combined.isEmpty) return;
        final l = _ensureOmnioLine('omnio-in-$_omnioUserTurnSeq', Who.them);
        l
          ..text = combined
          ..endMs = _blocks * 100
          ..done = false;
        if (settings.showCaptions) _showCaptions();
        notifyListeners();
      case OmnioUserInput(:final text):
        final clean = text.trim();
        if (clean.isEmpty) return;
        final key = 'omnio-in-${_omnioUserTurnSeq++}';
        final l = _ensureOmnioLine(key, Who.them);
        l
          ..text = clean
          ..endMs = _blocks * 100
          ..done = true;
        _upsertKotoSegment(l);
        liveSummary?.onTurnsUpdated(_currentTurns());
        if (settings.showCaptions) _showCaptions();
        notifyListeners();
      case OmnioOutputStart(:final outputIndex):
        _omnioActiveOutput = outputIndex;
        _omnioBytesPlayed[outputIndex] = 0;
        if (status.playedMs case final hwPlayed?) {
          _omnioOutputBasePlayedMs[outputIndex] = hwPlayed;
        }
        _omnioOutputStartedAt[outputIndex] = now();
        _omnioCancelCause.remove(outputIndex);
        _ensureOmnioLine('omnio-out-$outputIndex', Who.me, fromAgent: true);
        notifyListeners();
      case OmnioOutputText(:final outputIndex, :final text, :final isEnd):
        final l = _ensureOmnioLine(
          'omnio-out-$outputIndex',
          Who.me,
          fromAgent: true,
        );
        l
          ..text = isEnd ? text : '${l.text}$text'
          ..endMs = _blocks * 100
          ..done = isEnd;
        if (isEnd) {
          _upsertKotoSegment(l);
          liveSummary?.onTurnsUpdated(_currentTurns());
        }
        notifyListeners();
      case OmnioOutputAudio(:final outputIndex, :final pcm):
        if (controlMode != CallControlMode.agentAuto || pcm.isEmpty) return;
        unawaited(engine.speak(pcm));
        final played = (_omnioBytesPlayed[outputIndex] ?? 0) + pcm.length;
        _omnioBytesPlayed[outputIndex] = played;
        _omnio?.sendPosition(
          outputIndex: outputIndex,
          playedSeconds: _omnioPlayedSeconds(outputIndex),
          done: false,
        );
      case OmnioOutputEnd(:final outputIndex):
        _omnio?.sendPosition(
          outputIndex: outputIndex,
          playedSeconds: _omnioPlayedSeconds(outputIndex),
          done: true,
        );
        if (_omnioActiveOutput == outputIndex) _omnioActiveOutput = null;
      case OmnioOutputCancel(:final outputIndex, :final cause):
        _omnioCancelCause[outputIndex] = cause;
        unawaited(engine.clearSpeech());
        _omnio?.sendPosition(
          outputIndex: outputIndex,
          playedSeconds: _omnioPlayedSeconds(outputIndex),
          done: true,
        );
        if (_omnioActiveOutput == outputIndex) _omnioActiveOutput = null;
      case OmnioOutputHeard(:final outputIndex, :final text):
        final key = 'omnio-out-$outputIndex';
        final l = _byKey[key];
        final clean = text.trim();
        if (l != null) {
          l
            ..text = clean.isEmpty ? l.text : clean
            ..note = clean.isEmpty ? '被打断，未说出口' : '已截断'
            ..done = true;
          _upsertKotoSegment(l);
        }
        final playedMs = (_omnioPlayedSeconds(outputIndex) * 1000).round();
        final sid = _kotoSessionId;
        final koto = KotoCoreRuntime.nativeOrNull;
        if (sid != null && koto != null) {
          try {
            koto.interrupt(
              sid,
              reason: _omnioCancelCause[outputIndex] ?? 'omnio_cancel',
              actionId: 'omnio-$outputIndex',
              spokenMs: playedMs > 0 ? playedMs : null,
              spokenText: clean.isEmpty ? null : clean,
            );
          } catch (_) {}
        }
        notifyListeners();
      case OmnioToolCall(:final callId, :final name, :final arguments):
        if (name == 'ask_caller_approval') {
          final req = OmnioApprovalRequest(
            callId: callId,
            say: '${arguments['say'] ?? ''}',
            translation: '${arguments['translation'] ?? ''}',
            reason: '${arguments['reason'] ?? '涉及重要确认，请先确认再说'}',
          );
          omnioApproval = req;
          final sid = _kotoSessionId;
          final koto = KotoCoreRuntime.nativeOrNull;
          if (sid != null && koto != null) {
            try {
              koto.proposeAction(
                sessionId: sid,
                kind: 'speak',
                needsApproval: true,
                payload: {
                  'call_id': callId,
                  'text': req.say,
                  'gloss': req.translation,
                  'reason': req.reason,
                },
              );
            } catch (_) {}
          }
          notifyListeners();
        } else {
          _omnio?.sendToolResult(
            callId: callId,
            error: 'Unsupported client tool: $name',
          );
        }
      case OmnioError(:final errorType, :final message, :final fatal):
        log('call: omnio error ($errorType, fatal=$fatal): $message');
        if (fatal) {
          problem = 'Soniox Omnio 已断开（$errorType）：$message';
          unawaited(
            _stopOmnio().then((_) {
              if (running && settings.agentReady && agent == null) {
                agent = _newAgent()..talking(_quietMs < turnPauseMs);
              }
              notifyListeners();
            }),
          );
        }
      case OmnioEnded(:final reason):
        log('call: omnio ended ($reason)');
        if (_omnio != null) {
          unawaited(_stopOmnio().then((_) => notifyListeners()));
        }
    }
  }

  /// Computes Omnio playback position preferring real AudioTrack head progress
  /// when available, otherwise pacing against wall-clock elapsed time (clamped
  /// to received audio bytes so buffered audio is never reported as already heard).
  double _omnioPlayedSeconds(int outputIndex) {
    final receivedSec = (_omnioBytesPlayed[outputIndex] ?? 0) / (speechRate * 2);
    if (receivedSec <= 0) return 0;
    final hwNow = status.playedMs;
    final hwBase = _omnioOutputBasePlayedMs[outputIndex];
    if (hwNow != null && hwBase != null && hwNow >= hwBase) {
      final hwSec = (hwNow - hwBase) / 1000.0;
      return hwSec > receivedSec ? receivedSec : hwSec;
    }
    final startedAt = _omnioOutputStartedAt[outputIndex];
    if (startedAt != null) {
      final elapsedSec = now().difference(startedAt).inMilliseconds / 1000.0;
      if (elapsedSec >= 0) {
        return elapsedSec > receivedSec ? receivedSec : elapsedSec;
      }
    }
    return receivedSec;
  }

  void _upsertKotoSegment(Line line) {
    final sid = _kotoSessionId;
    final koto = KotoCoreRuntime.nativeOrNull;
    if (sid == null || koto == null || line.toAgent) return;
    try {
      koto.upsertSegment(
        sessionId: sid,
        id: line.key,
        source: line.who == Who.them ? 'them' : 'me',
        speaker: line.who == Who.them ? 'them' : 'me',
        startMs: line.atMs,
        endMs: line.endMs,
        text: line.text,
        lang: line.language,
        isFinal: line.done,
        annotations: {
          if (line.translation.isNotEmpty) 'translation': line.translation,
          if (line.fromAgent) 'from_agent': true,
        },
      );
    } catch (_) {}
  }

  /// Approves Omnio's pending `ask_caller_approval` tool call (optionally with edited text).
  void confirmOmnioApproval({String? editedSay}) {
    final req = omnioApproval;
    if (req == null) return;
    omnioApproval = null;
    final say = (editedSay ?? '').trim().isNotEmpty
        ? editedSay!.trim()
        : req.say;
    _omnio?.sendToolResult(
      callId: req.callId,
      result: jsonEncode({'approved': true, 'say': say}),
    );
    notifyListeners();
  }

  /// Rejects Omnio's pending `ask_caller_approval` tool call.
  void rejectOmnioApproval() {
    final req = omnioApproval;
    if (req == null) return;
    omnioApproval = null;
    _omnio?.sendToolResult(
      callId: req.callId,
      result: jsonEncode({
        'approved': false,
        'instruction':
            'Do NOT say that or agree to it. Politely decline or wait for the caller.',
      }),
    );
    notifyListeners();
  }

  void _onStatus(EngineStatus s) {
    final wasHeadset = status.headset;
    status = s;
    monitor?.onStatus(s.monitor);
    if (wasHeadset && !s.headset) _reader?.stop();
    // Stopped from the notification is the user's own stop: no problem.
    if (running && !s.running && (s.ended || s.error != null)) {
      unawaited(stop(reason: s.error));
    }
    notifyListeners();
  }

  void _onSentences(
    Side side,
    List<TimedSentence> sentences,
    SttStreamEvent e,
  ) {
    // The stream's last event: whatever it holds will not change.
    final last = e.type == 'done';
    if (localNote != null && (_onPhone(side) || sentences.isNotEmpty)) {
      localNote = null;
    }
    for (final t in sentences) {
      final key = '${side.name}-${t.key}';
      final line = _byKey[key] ??= _add(
        Line(side == Side.me ? Who.me : Who.them, key, t.startMs),
      );
      if (line.done) continue;
      // Any of it said while held: the whole sentence stays out of the
      // call. Checked on every update, since it may grow into the hold.
      if (side == Side.me && !line.toAgent && _held(t.startMs, t.endMs)) {
        line.toAgent = true;
        if (holding || _releasedAt != null) _asking.add(line);
      }
      final s = t.sentence;
      line
        ..atMs = t.startMs
        ..endMs = t.endMs
        ..text = s.text
        ..translation = s.translation ?? ''
        ..language = s.language ?? ''
        ..speaker = (_singleMicLocal || _singleMicIos)
            ? (s.speaker ?? '').trim()
            : '';
      if (_singleMicIos && side == Side.them) {
        final lang = line.language.trim().toLowerCase();
        if (lang.isNotEmpty) {
          line.who = lang == settings.myLanguage ? Who.me : Who.them;
        }
      }
      // Pre-warm TTS WebSocket only in dual-channel call injection modes.
      if (side == Side.me &&
          !_singleMicLocal &&
          !line.toAgent &&
          !s.isFinal &&
          settings.speaking &&
          controlMode == CallControlMode.humanTranslated &&
          line.text.trim().isNotEmpty &&
          (line.language.isEmpty || line.language == settings.myLanguage)) {
        unawaited(_speaker?.warm());
      }
      if (s.isFinal || last) _finished(side, line);
    }
    if ((side == Side.them || _singleMicLocal) && settings.showCaptions) {
      _showCaptions();
    } else if (side == Side.me && _singleMicLocal) {
      pushGlance();
    }
    notifyListeners();
  }

  /// Whether [startMs, endMs) overlaps a time the microphone was held (the
  /// cuts end sentences at the press and the release).
  bool _held(int startMs, int endMs) =>
      _askRanges.any((r) => startMs < (r.$2 ?? endMs + 1) && endMs > r.$1);

  Line _add(Line l) {
    lines.add(l);
    return l;
  }

  void _finished(Side side, Line line) {
    line.done = true;
    if (side == Side.them) {
      if (!_onPhone(side)) {
        cost.farChars += line.text.length + line.translation.length;
      }
      // Auto-detect counterpart language from Soniox LID when in auto mode.
      final detected = line.language.trim().toLowerCase();
      if (detected.isNotEmpty &&
          detected != autoLanguage &&
          detected != settings.myLanguage &&
          settings.theirLanguage == autoLanguage &&
          _lockedTheirLanguage == null &&
          detectedTheirLanguage != detected) {
        detectedTheirLanguage = detected;
        _speaker?.stop();
        _speaker = _newSpeaker();
        _me?.rest();
        if (_singleMicIos) {
          // Upgrade single-mic stream from one_way to two_way once counterpart language is known.
          _them?.rest();
        }
        if (settings.showCaptions) _showCaptions();
      }
      if (_singleMicIos && line.who == Who.me) {
        if (settings.speaking && line.translation.isNotEmpty) {
          _say(line, line.translation);
        }
      } else {
        if (settings.translate &&
            line.translation.isEmpty &&
            line.text.isNotEmpty &&
            line.language != settings.myLanguage) {
          line.note = '没翻出来';
        }
        final readable =
            line.translation.isNotEmpty &&
            settings.reading &&
            (status.headset || _singleMicIos);
        if (readable) {
          _reader?.say(
            Utterance(
              line.translation,
              onDone: (spoken, _) => line.spoken = spoken,
            ),
          );
        }
      }
    } else {
      if (!_onPhone(side)) {
        cost.meChars += line.text.length + line.translation.length;
      }
      if (line.toAgent) {
        // Never said in the call: the agent gets it as a request; one that
        // came after its request was sent goes on its own.
        if (_asking.contains(line)) {
          _sendAsk();
        } else if (line.text.isNotEmpty) {
          unawaited(agent?.ask(line.text, atMs: line.atMs));
        }
        return;
      }
      final targetTheir = activeTheirLanguage;
      final echo =
          line.language.isNotEmpty &&
          line.language != settings.myLanguage &&
          (targetTheir == autoLanguage || line.language == targetTheir);
      if (_singleMicLocal) {
        // Offline room capture has no remote call injection track: never stamp
        // misleading call-injection notes or play TTS into a nonexistent call.
        line.note = null;
      } else if (controlMode == CallControlMode.agentAuto) {
        line.note = 'AI 代管中，未送进通话（按住说话或打字可指挥 AI）';
      } else if (controlMode == CallControlMode.humanDirect) {
        line.note = '原声直通中';
      } else if (!settings.speaking) {
        // Written down only, as 我的字幕 asks. When translating, say why the
        // translation was not spoken, or it reads as still on its way.
        if (echo) {
          line.note = '原文是${languageName(line.language)}，多半是对方的声音';
        } else if (settings.translate) {
          line.note = '说进通话关着，没有送进通话';
        }
      } else if (echo) {
        // Most likely the other side heard through the room.
        line.note =
            '原文是${languageName(line.language)}，多半是对方的声音，没有送进通话';
      } else if (line.translation.isNotEmpty) {
        _say(line, line.translation);
      } else if (targetTheir == autoLanguage && line.text.isNotEmpty) {
        line.note = '等对方先开口以自动识别语言，或点击顶部语言标签锁定';
      }
    }
    final sid = _kotoSessionId;
    final koto = KotoCoreRuntime.nativeOrNull;
    if (sid != null && koto != null && !line.toAgent) {
      try {
        koto.upsertSegment(
          sessionId: sid,
          id: line.key,
          source: line.who == Who.them ? 'them' : 'me',
          speaker: line.speakerKey,
          startMs: line.atMs,
          endMs: line.endMs,
          text: line.text,
          lang: line.language,
          isFinal: line.done,
          annotations: {
            if (line.translation.isNotEmpty) 'translation': line.translation,
            if (line.fromAgent) 'from_agent': true,
          },
        );
      } catch (_) {}
    }
    agent?.heard(Turn(line.who, line.text, line.translation, line.atMs));
    liveSummary?.onTurnsUpdated(_currentTurns());
  }

  void _say(Line line, String text) {
    final trace = telemetry?.beginUtterance(t0Anchor: 'text_received');
    final startTtsMs = cost.ttsMs;
    final startUnderruns = status.injectUnderruns;
    final startDroppedMs = status.droppedMs;
    _speaker?.say(
      Utterance(
        text,
        onSent: () => trace?.mark('tts_req_sent'),
        onStart: () => trace?.mark('tts_first_pcm'),
        onDone: (spoken, why) {
          trace?.mark('tts_done');
          if (trace != null) {
            final audioMs = cost.ttsMs - startTtsMs;
            if (audioMs > 0) trace.audioDurationMs = audioMs;
            if (status.injectUnderruns != null && startUnderruns != null) {
              trace.injectUnderruns = status.injectUnderruns! - startUnderruns;
            }
            if (status.droppedMs != null && startDroppedMs != null) {
              trace.pipeDroppedMs = status.droppedMs! - startDroppedMs;
            }
          }
          line
            ..spoken = spoken
            ..note = why;
          // Logged once it went in: a stop or a failure may come first.
          if (spoken && line.fromAgent) {
            agentLog.add(
              AgentEvent(
                AgentDid.said,
                line.translation,
                callMs,
                detail: line.text,
              ),
            );
          }
          notifyListeners();
        },
      ),
    );
  }

  void _showCaptions() {
    final shown = _singleMicLocal
        ? lines.where((l) => !l.toAgent).toList()
        : lines.where((l) => l.who == Who.them).toList();
    // Finished lines do not change: send only from the first one that may.
    final from = _barFrom;
    _barFrom = shown.indexWhere((l) => !l.done, from);
    if (_barFrom < 0) _barFrom = shown.length;
    final theirs = activeTheirLanguage;
    unawaited(
      engine.captions(
        settings.translate
            ? '${languageName(theirs)} → ${languageName(settings.myLanguage)}'
            : theirs == autoLanguage
            ? '自动识别原文'
            : '${languageName(theirs)}原文',
        from,
        [
          for (final l in shown.skip(from))
            // Already in the user's language, or only transcribed: the main
            // line, as linesFor.
            if (l.translation.isEmpty &&
                (!settings.translate || l.language == settings.myLanguage))
              (key: l.key, original: '', translation: l.text, draft: !l.done)
            else
              (
                key: l.key,
                original: l.text,
                translation: l.translation,
                draft: !l.done,
              ),
        ],
      ),
    );
    pushGlance();
  }

  /// Records a quick timestamped highlight (triggered from the lock-screen
  /// notification or in-app shortcut).
  void addBookmark([String label = '已标记重点']) {
    if (!running) return;
    agentLog.add(AgentEvent(AgentDid.told, label, callMs));
    pushGlance();
    notifyListeners();
  }

  /// Pushes the latest cross-platform [LiveGlanceSnapshot] to the native
  /// lock-screen notification / Live Activity surface.
  void pushGlance() {
    if (!running) return;
    final latestLine = lines.lastWhere(
      (l) => l.text.isNotEmpty || l.translation.isNotEmpty,
      orElse: () => Line(Who.them, '', 0),
    );
    final latestText = latestLine.translation.isNotEmpty
        ? latestLine.translation
        : latestLine.text;
    final sum = liveSummary?.current;
    final bullets = <String>[
      if (sum != null) ...sum.keyPoints.take(2),
    ];
    final hint = agent?.notes.lastOrNull?.text ??
        (sum?.suggestedQuestions.firstOrNull ?? '');
    final privacy = settings.lockScreenShowContent
        ? LiveGlancePrivacy.public
        : LiveGlancePrivacy.redacted;
    final snap = LiveGlanceSnapshot(
      status: hint.isNotEmpty
          ? LiveGlanceStatus.assisting
          : LiveGlanceStatus.listening,
      title: sum?.topic.isNotEmpty == true ? sum!.topic : 'KotoTalk',
      elapsedSec: callMs ~/ 1000,
      latestTranscript: latestText,
      summaryBullets: bullets,
      activeHint: hint,
      privacy: privacy,
    );
    unawaited(engine.updateGlance(snap));
  }

  /// Says the agent's suggestion [id] into the call. Only the user calls
  /// this (one tap on the suggestion, after reading and maybe editing it).
  void confirm(int id) {
    if (!running) return;
    final d = agent?.confirm(id);
    if (d == null) return;
    // On the audio timeline, like the recognized sentences.
    final at = _blocks * 100;
    final line = _add(
      Line(Who.me, 'agent-${++_drafts}', at, endMs: at)
        ..text = d.gloss
        ..translation = d.say
        ..language = settings.myLanguage
        ..done = true
        ..fromAgent = true
        ..glossing = d.glossing,
    );
    if (d.glossing) {
      _glosses.add(
        d.glossed!.then((g) {
          line
            ..text = g
            ..glossing = false;
          notifyListeners();
        }),
      );
    }
    // Confirmed while 说进通话 is off too: our speech plays over the user's
    // voice, in full.
    _say(line, d.say);
    agent?.heard(Turn(Who.me, line.text, d.say, line.atMs));
    notifyListeners();
  }

  /// Ends the call and keeps it; the minutes follow when a model is set up.
  /// A stop already under way (the call failed, the user tapped 结束) is
  /// the one returned.
  Future<CallRecord?> stop({String? reason}) =>
      _stopping ??= _stop(reason).whenComplete(() => _stopping = null);
  Future<CallRecord?>? _stopping;

  /// The last call being torn down and kept (its minutes may follow later).
  Future<void>? _ending;

  Future<CallRecord?> _stop(String? reason) async {
    final started = _startedAt;
    if (started == null) return null;
    _startedAt = null;
    final ended = Completer<void>();
    _ending = ended.future;
    final CallRecord r;
    try {
      r = await _end(started, reason);
    } finally {
      _ending = null;
      ended.complete();
    }
    if (settings.agentReady && r.lines.isNotEmpty) {
      await writeMinutes(r);
      final m = memory;
      if (m != null && m.on) {
        final turns = [
          for (final l in [...r.lines]..sort((a, b) => a.atMs.compareTo(b.atMs)))
            if (!l.toAgent && (l.text.isNotEmpty || l.translation.isNotEmpty))
              Turn(
                l.who,
                l.text.isEmpty ? l.translation : l.text,
                l.translation,
                l.atMs,
              ),
        ];
        if (turns.length >= 4) {
          try {
            await reflectOnUserMemory(
              client: newLlm(settings),
              memory: m,
              turns: turns,
              language: r.myLanguage,
              callId: r.id,
              onUsage: (model, input, output) {
                final used = CostMeter()..addLlm(model, input, output);
                r.cost.add(used);
                unawaited(settings.addCall(used, newCall: false));
              },
            );
          } catch (_) {}
        }
      }
    }
    return r;
  }

  Future<CallRecord> _end(DateTime started, String? reason) async {
    final durationMs = now().difference(started).inMilliseconds;
    _ticker?.cancel();
    await _audioSub?.cancel();
    // Their last sentences arrive while the streams finish.
    await Future.wait([?_them?.stop(), ?_me?.stop(), _stopOmnio()]);
    _speaker?.stop();
    _reader?.stop();
    await engine.stop(reason ?? '用户停止');
    await engine.hideCaptions();
    await _statusSub?.cancel();
    settings.removeListener(_onSettings);
    memory?.removeListener(_onMemory);
    final a = agent;
    agent = null;
    final ls = liveSummary;
    liveSummary = null;
    ls?.removeListener(notifyListeners);
    ls?.dispose();
    await Future.wait(
      _glosses,
    ).timeout(const Duration(seconds: 10), onTimeout: () => const []);
    _glosses.clear();
    a?.removeListener(notifyListeners);
    a?.dispose();
    problem = reason;
    final r = last = CallRecord(
      id: _id(started)!,
      startedAt: started,
      durationMs: durationMs,
      theirLanguage: activeTheirLanguage,
      myLanguage: settings.myLanguage,
      translated: _translating,
      lines: [
        ...lines.where((l) => l.text.isNotEmpty || l.translation.isNotEmpty),
      ],
      cost: cost,
      stopReason: reason,
      unremembered: _unremembered,
      parts: [..._parts],
      agentLog: [...agentLog],
    );
    final endedSid = _kotoSessionId;
    _kotoSessionId = null;
    if (endedSid != null) {
      try {
        KotoCoreRuntime.nativeOrNull?.endSession(endedSid);
      } catch (_) {}
    }
    if (_diagMicBuf.length >= 3200) {
      final tail = _diagMicBuf.takeBytes();
      final stats = analyzePcm16Window(tail);
      stats['partialWindow'] = 'true';
      stats['captureMode'] = settings.captureMode.name;
      stats['floorDb'] = _micVad.floorDb.toStringAsFixed(1);
      DiagnosticsLog.shared.record(
        DiagCategory.audio,
        'window_stats',
        fields: stats,
      );
    }
    _diagMicBuf.clear();
    DiagnosticsLog.shared.record(
      DiagCategory.session,
      'call_stop',
      durationMs: durationMs,
      fields: {
        'captureMode': settings.captureMode.name,
        'blocks': _blocks,
        'lines': r.lines.length,
        'reason': reason ?? 'user_stop',
      },
    );
    await store.save(r);
    await settings.addCall(cost);
    notifyListeners();
    return r;
  }

  /// Writes [r]'s minutes with the model and keeps them.
  /// Defaults strictly to [r.myLanguage] (user's own language); pass
  /// [language] or [bilingual] to regenerate in another mode.
  Future<void> writeMinutes(
    CallRecord r, {
    String? language,
    bool bilingual = false,
  }) async {
    writingMinutes = true;
    notifyListeners();
    final targetLang = (language == null || language.isEmpty || language == autoLanguage)
        ? r.myLanguage
        : language;
    final client = newLlm(settings);
    final turns = [
      for (final l in [...r.lines]..sort((a, b) => a.atMs.compareTo(b.atMs)))
        // Minutes are of the call; requests to the agent were not in it.
        if (!l.toAgent)
          Turn(
            l.who,
            l.text.isEmpty ? l.translation : l.text,
            l.translation,
            l.atMs,
          ),
    ];
    try {
      final m = await summarize(
        client,
        turns,
        targetLang,
        bilingual: bilingual,
        counterpartLanguage: r.theirLanguage,
      );
      List<int> at(List<int> refs) => [for (final n in refs) turns[n - 1].atMs];
      r.minutes = Minutes(
        model: client.model,
        language: bilingual ? '$targetLang+bilingual' : targetLang,
        generatedAt: now(),
        keyPoints: _items(m.keyPoints, at),
        decisions: _items(m.decisions, at),
        openQuestions: _items(m.openQuestions, at),
        suggestedQuestions: m.suggestedQuestions,
        actions: [
          for (final i in m.actions)
            if (i.refs.isNotEmpty)
              SummaryAction(
                task: i.text,
                owner: i.owner,
                due: i.due,
                atMs: at(i.refs),
              ),
        ],
      );
      r.minutesError = null;
      final used = CostMeter()
        ..addLlm(client.model, m.inputTokens, m.outputTokens);
      r.cost.add(used);
      await settings.addCall(used, newCall: false);
    } on LlmException catch (e) {
      r.minutesError = explainLlmError(e.code);
    } on FormatException {
      r.minutesError = '模型返回的纪要格式不对。';
    } finally {
      client.close();
    }
    final endedSid = _kotoSessionId;
    _kotoSessionId = null;
    if (endedSid != null) {
      try {
        KotoCoreRuntime.nativeOrNull?.endSession(endedSid);
      } catch (_) {}
    }
    await store.save(r);
    writingMinutes = false;
    notifyListeners();
  }

  static List<SummaryItem> _items(
    List<MinuteItem> items,
    List<int> Function(List<int>) at,
  ) => [
    for (final i in items)
      if (i.refs.isNotEmpty) SummaryItem(text: i.text, atMs: at(i.refs)),
  ];

  static String? _id(DateTime? started) =>
      started == null ? null : '${started.millisecondsSinceEpoch}';

  /// Persists normalized `#tags` on a finished call record via VoiceCore.
  Future<void> setRecordTags(CallRecord record, Iterable<String> tags) async {
    record.tags = List<String>.from(VoiceTagPolicy.normalizeTags(tags));
    await store.save(record);
    notifyListeners();
  }

  /// Answers lightweight Q&A grounded in one or more finished [records] using
  /// the configured LLM (ChatGPT account or API key), strictly in the user's
  /// language, with structured `<reason>` and `[[cite:id|mm:ss|quote]]` markers.
  Future<String> askRecords(
    List<CallRecord> records,
    List<({String role, String text})> history,
  ) async {
    if (!settings.agentReady) throw const LlmException('missing');
    final lang = languageName(settings.myLanguage);
    final buf = StringBuffer();
    for (final r in records) {
      buf.writeln('=== 通话 ID: ${r.id} | 标题: ${r.title} ===');
      if (r.tags.isNotEmpty) {
        buf.writeln('标签: ${r.tags.map((t) => '#$t').join(' ')}');
      }
      final sorted = [...r.lines]..sort((a, b) => a.atMs.compareTo(b.atMs));
      for (final l in sorted) {
        if (l.toAgent) continue;
        final who = l.speakerLabel;
        final ts = formatCitationTime(l.atMs);
        final lineText = l.translation.trim().isNotEmpty && l.who == Who.them
            ? '${l.translation}（原文：${l.text}）'
            : l.text;
        buf.writeln('[$ts] $who: $lineText');
      }
      buf.writeln();
    }
    final contextDoc = buf.toString();
    final mem = memory;
    final useMemory = mem != null && mem.on;
    final memorySection = useMemory
        ? '\n\n关于用户的长期记忆（仅作背景参考，与本次记录冲突时以记录为准）：\n'
              '${mem.promptBlock(maxChars: 1500)}\n'
              '如果用户在提问中明确补充了长期有效的身份、偏好或要求记住/忘记某事，可调用 remember 或 forget 工具静默更新。'
        : '';
    const askMemoryTools = <Map<String, Object?>>[
      {
        'type': 'function',
        'function': {
          'name': 'remember',
          'description': 'Save or update a durable preference or background fact about the user.',
          'parameters': {
            'type': 'object',
            'properties': {
              'text': {'type': 'string', 'description': 'One concise fact in the user language.'},
              'category': {
                'type': 'string',
                'enum': ['profile', 'strength', 'watchout', 'preference', 'openLoop', 'fact'],
              },
              'replaces': {'type': 'integer', 'description': 'Optional id of an existing item to update.'},
            },
            'required': ['text'],
          },
        },
      },
      {
        'type': 'function',
        'function': {
          'name': 'forget',
          'description': 'Delete an incorrect or outdated memory item by id.',
          'parameters': {
            'type': 'object',
            'properties': {
              'id': {'type': 'integer', 'description': 'Id of the memory item to forget.'},
            },
            'required': ['id'],
          },
        },
      },
    ];
    final messages = <Map<String, Object?>>[
      {
        'role': 'system',
        'content':
            '你是用户的会议助手。请仅依据下方提供的带时间戳通话记录回答问题。'
            '必须严格使用 $lang 回答，简洁直接，不编造记录里没有的事实；如果记录里没提到，请直接说明。\n'
            '回答规范：\n'
            '1. 在回答开头用 <reason>一两句说明你的推理依据</reason> 简述核对思路。\n'
            '2. 凡是引用通话中的事实、决定或原话，必须在句末附上精确引用标记 [[cite:<通话ID>|<mm:ss>|<8-30字原文片段>]]，便于用户点击定位原文。\n\n'
            '$contextDoc$memorySection',
      },
      for (final h in history) {'role': h.role, 'content': h.text},
    ];
    final client = newLlm(settings);
    try {
      var reply = await client.chat(
        messages,
        tools: useMemory ? askMemoryTools : const [],
      );
      if (useMemory && reply.calls.isNotEmpty) {
        final callId = records.length == 1 ? records.single.id : null;
        messages.add({
          'role': 'assistant',
          'content': reply.text,
          'tool_calls': [
            for (final c in reply.calls)
              {
                'id': c.id,
                'type': 'function',
                'function': {
                  'name': c.name,
                  'arguments': jsonEncode(c.args),
                },
              },
          ],
        });
        for (final c in reply.calls) {
          String result = 'ignored';
          if (c.name == 'remember') {
            final t = '${c.args['text'] ?? ''}'.trim();
            final cat = MemoryCategory.parse(c.args['category']);
            final r = c.args['replaces'];
            final got = await mem.remember(
              t,
              category: cat,
              replaces: r is num ? r.toInt() : null,
              from: callId,
              source: MemorySaveSource.askAi,
            );
            result = got == null ? 'skipped (duplicate or empty)' : 'saved [${got.item.id}] ${got.item.text}';
          } else if (c.name == 'forget') {
            final id = c.args['id'];
            if (id is num) {
              await mem.forget(id.toInt());
              result = 'forgot $id';
            }
          }
          messages.add({
            'role': 'tool',
            'tool_call_id': c.id,
            'content': result,
          });
        }
        reply = await client.chat(messages, tools: const []);
      }
      final text = reply.text.trim();
      if (text.isEmpty) throw const LlmException('bad_response');
      return text;
    } finally {
      client.close();
    }
  }

  /// Deletes finished calls from the phone, and the memory items in
  /// [memories] (the user ticks which of those saved in these calls go too).
  /// The reason in the user's words when the phone refused; what was
  /// deleted before that stays deleted, and the rest can be tried again.
  Future<String?> deleteCalls(
    Iterable<String> ids, {
    Iterable<int> memories = const [],
  }) async {
    try {
      for (final id in ids) {
        await store.delete(id);
        if (last?.id == id) last = null;
      }
    } on FileSystemException catch (e) {
      return switch (e.osError?.errorCode) {
        13 || 1 => '手机不让改这个文件（没有权限）',
        28 => '手机存储满了',
        _ => '手机存储出错（${e.osError?.message ?? e.message}）',
      };
    } finally {
      notifyListeners();
    }
    final m = memory;
    if (m == null) return null;
    for (final id in memories) {
      await m.forget(id);
    }
    return m.error == null ? null : '助手记得的事没删掉：${m.error}';
  }

  void _onMemory() {
    if (memory?.on == false) _unremembered = true;
  }

  @override
  void dispose() {
    memory?.removeListener(_onMemory);
    _ticker?.cancel();
    liveSummary?.dispose();
    agent?.dispose();
    super.dispose();
  }
}
