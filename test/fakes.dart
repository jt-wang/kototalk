import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

import 'package:kototalk/engine.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/native.dart';
import 'package:kototalk/settings.dart';
import 'package:koto_app_picker/app_picker.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_caption_bar/bar_style.dart';
import 'package:koto_caption_bar/caption_bar.dart';
import 'package:koto_core/koto_core.dart';
import 'package:koto_soniox/soniox_tts.dart';
import 'package:koto_soniox/stt_types.dart';

/// 100 ms of a 440 Hz tone at about -15 dBFS, 16 kHz PCM16 LE.
Uint8List tone() {
  final b = ByteData(3200);
  for (var i = 0; i < 1600; i++) {
    b.setInt16(
      2 * i,
      (8000 * sin(2 * pi * 440 * i / 16000)).round(),
      Endian.little,
    );
  }
  return b.buffer.asUint8List();
}

Uint8List hush() => Uint8List(3200);

const wechat = InstalledApp(
  pkg: 'com.tencent.mm',
  uid: 10123,
  profile: 'personal',
  label: '微信',
);
const workWechat = InstalledApp(
  pkg: 'com.tencent.mm',
  uid: 1010123,
  profile: 'work',
  label: '微信',
  badgedLabel: '工作微信',
);
const zoom = InstalledApp(
  pkg: 'us.zoom.videomeetings',
  uid: 10300,
  profile: 'personal',
  label: 'Zoom',
);
const music = InstalledApp(
  pkg: 'com.example.music',
  uid: 10400,
  profile: 'personal',
  label: '音乐',
);

/// A phone with WeChat in both profiles, Zoom and a music app.
AppCatalog fakeApps() =>
    AppCatalog(apps: () async => const [wechat, workWechat, zoom, music]);

class FakeEngine implements CallEngine {
  final audioOut = StreamController<AudioBlock>.broadcast(sync: true);
  final statusOut = StreamController<EngineStatus>.broadcast(sync: true);
  final spoken = <Uint8List>[], monitored = <Uint8List>[];
  final bars = <List<CaptionLine>>[];

  /// The bar's title with each of [bars].
  final barTitles = <String>[];
  String? refuse;
  String? stoppedWith;
  bool headset = false;

  @override
  Stream<AudioBlock> get audio => audioOut.stream;
  @override
  Stream<EngineStatus> get status => statusOut.stream;

  /// The uids of each start and of each switch, in order.
  final starts = <List<int>>[], switches = <List<int>>[];
  final micModes = <int>[];
  final captureModes = <String>[];
  final glances = <LiveGlanceSnapshot>[];
  final monitorVolumes = <double>[];
  @override
  Future<void> setMonitor(double volume) async => monitorVolumes.add(volume);

  /// Why the next switches fail.
  String? refuseApps;

  /// While set, switches wait in [heldApps] for their answer.
  bool holdApps = false;
  final heldApps = <Completer<String?>>[];

  @override
  Future<String?> start({
    List<int> uids = const [],
    int micMode = 0,
    String captureMode = 'shizuku',
  }) async {
    starts.add(uids);
    micModes.add(micMode);
    captureModes.add(captureMode);
    return refuse;
  }

  @override
  Future<void> updateGlance(LiveGlanceSnapshot glance) async {
    glances.add(glance);
  }

  @override
  Future<String?> setApps(List<int> uids) async {
    switches.add(uids);
    if (!holdApps) return refuseApps;
    final c = Completer<String?>();
    heldApps.add(c);
    return c.future;
  }

  @override
  Future<void> stop(String reason) async => stoppedWith = reason;
  @override
  Future<void> speak(Uint8List pcm) async => spoken.add(pcm);
  int clearedSpeech = 0;
  @override
  Future<void> clearSpeech() async => clearedSpeech++;

  /// setInject calls, in order.
  final injects = <bool>[];
  @override
  Future<void> setInject(bool on) async => injects.add(on);
  @override
  Future<void> monitor(Uint8List pcm) async {
    if (!headset) throw StateError('not on a headset');
    monitored.add(pcm);
  }

  @override
  Future<void> captions(String title, int from, List<CaptionLine> lines) async {
    barTitles.add(title);
    bars.add([...?bars.lastOrNull?.take(from), ...lines]);
  }

  @override
  Future<void> hideCaptions() async {}

  void report({required bool headset}) {
    this.headset = headset;
    statusOut.add(
      EngineStatus(running: true, injecting: true, headset: headset),
    );
  }
}

class FakeStt implements SttStreamSession {
  FakeStt(this.context);
  final String context;
  final _events = StreamController<SttStreamEvent>.broadcast();
  final pcm = BytesBuilder();
  bool open = false, disposed = false;
  int finalizes = 0;

  /// Set to keep [finish] waiting, as a slow server does.
  Completer<void>? holdFinish;

  /// Set to keep [start] waiting, as a slow connection does.
  Completer<void>? holdStart;
  List<SttSentence> _said = [];

  @override
  Stream<SttStreamEvent> get events => _events.stream;
  @override
  bool get isOpen => open;
  @override
  bool get isServerReady => open;
  @override
  Future<void> start({Duration timeout = const Duration(seconds: 15)}) async {
    await holdStart?.future;
    open = true;
  }

  /// Like Soniox's and 手机本地's sessions: audio before [start] is lost.
  @override
  void sendPcm(Uint8List pcm16le) {
    if (open) pcm.add(pcm16le);
  }

  @override
  void finalizeUtterance() => finalizes++;
  @override
  Future<SttStreamEvent?> finish({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    await holdFinish?.future;
    return SttStreamEvent(type: 'done', sentences: _said);
  }

  @override
  Future<void> close() async => open = false;
  @override
  Future<void> dispose() async {
    open = false;
    disposed = true;
    await _events.close();
  }

  /// Adds a sentence to the stream's transcript.
  void say(
    String text, {
    String? translation,
    String? speaker,
    String language = 'zh',
    bool done = true,
    int startMs = 0,
    int endMs = 900,
  }) {
    _said = [
      ..._said,
      SttSentence(
        text: text,
        translation: translation,
        speaker: speaker,
        language: language,
        startMs: startMs,
        endMs: endMs,
        closed: done,
        sourceFinal: done,
        translationFinal: done,
      ),
    ];
    _events.add(SttStreamEvent(type: 'partial', sentences: _said));
  }

  void fail(String code) => _events.add(
    SttStreamEvent(type: 'error', failureCode: code, error: code),
  );
}

class FakeTts implements TtsSession {
  /// [msPerChar] 0: every sentence is 200 ms of audio.
  FakeTts([this.msPerChar = 0]);
  final int msPerChar;
  final _events = StreamController<TtsEvent>.broadcast();
  final texts = <String>[];
  int _n = 0;
  bool _open = false;

  /// Set to make the service reject every sentence with this error type.
  String? fail;

  @override
  Stream<TtsEvent> get events => _events.stream;
  @override
  bool get isOpen => _open;
  @override
  Future<void> open({Duration timeout = const Duration(seconds: 10)}) async =>
      _open = true;
  @override
  String begin() => 's${++_n}';
  @override
  void text(String streamId, String text, {bool end = false}) {
    texts.add(text);
    if (fail case final type?) {
      _events.add(TtsEvent.error(streamId, 400, type, 'rejected'));
      return;
    }
    // The sentence's audio (48 kHz PCM16), then the end.
    final ms = msPerChar == 0 ? 200 : text.length * msPerChar;
    _events.add(TtsEvent.audio(streamId, Uint8List(48 * ms * 2)));
    _events.add(TtsEvent.ended(streamId));
  }

  @override
  void cancel(String streamId) {}
  @override
  Future<void> close() async => _open = false;
  @override
  Future<void> dispose() async {
    _open = false;
    await _events.close();
  }
}

class FakeLlm implements LlmClient {
  FakeLlm(this.replies);

  /// Answers in order; the last one repeats.
  final List<LlmReply> replies;
  final asked = <List<Map<String, Object?>>>[];

  /// The tools offered with each request, by name.
  final offered = <List<String>>[];

  /// Set to make every request fail like this.
  LlmException? fail;

  /// Set to keep answers waiting, as a slow model does.
  Completer<void>? hold;

  @override
  String get model => 'deepseek-flash';

  @override
  Future<LlmReply> chat(
    List<Map<String, Object?>> messages, {
    List<Map<String, Object?>> tools = const [],
    Map<String, Object?>? responseFormat,
  }) async {
    asked.add(messages);
    offered.add([for (final t in tools) '${(t['function'] as Map)['name']}']);
    await hold?.future;
    if (fail case final e?) throw e;
    return replies[min(asked.length, replies.length) - 1];
  }

  @override
  void close() {}
}

class MemoryStorage implements SecretStorage {
  final values = <String, String>{};
  @override
  Future<String?> read(String key) async => values[key];
  @override
  Future<void> write(String key, String value) async => values[key] = value;
  @override
  Future<void> delete(String key) async => values.remove(key);
}

Future<void> pump([int times = 5]) async {
  for (var i = 0; i < times; i++) {
    await Future<void>.delayed(Duration.zero);
  }
}

class FakePhone implements Phone {
  FakePhone([this.current = const NativeState()]);
  NativeState current;
  final eventsOut = StreamController<Map<Object?, Object?>>.broadcast();
  final shared = <String>[];
  final sharedFiles = <({List<String> paths, String mimeType, String? subject})>[];
  final copied = <String>[];
  final openedUrls = <String>[];
  bool openUrlResult = true;
  int openedShizuku = 0, askedShizuku = 0, openedOverlay = 0;

  void set(Map<String, Object?> m) {
    current = NativeState.fromMap(m);
    eventsOut.add({'event': 'state', ...m});
  }

  @override
  Stream<Map<Object?, Object?>> get events => eventsOut.stream;
  @override
  Future<NativeState> state() async => current;
  @override
  Future<void> openShizuku() async => openedShizuku++;
  @override
  Future<void> requestShizukuPermission() async => askedShizuku++;
  @override
  Future<void> requestNotifications() async {}
  int askedMic = 0, openedAppSettings = 0;
  @override
  Future<void> requestMic() async => askedMic++;
  @override
  Future<void> openAppSettings() async => openedAppSettings++;
  @override
  Future<void> openOverlaySettings() async => openedOverlay++;

  /// Styles sent to the bar and preview switches, in order.
  final styles = <BarStyle>[];
  final previews = <bool>[];
  @override
  Future<void> barStyle(BarStyle style) async => styles.add(style);
  @override
  Future<void> preview(bool on) async => previews.add(on);
  @override
  Future<void> share(String subject, String text) async => shared.add(text);
  @override
  Future<void> shareFiles(
    List<String> paths, {
    String mimeType = 'text/markdown',
    String? subject,
  }) async => sharedFiles.add((paths: paths, mimeType: mimeType, subject: subject));
  @override
  Future<bool> openUrl(String url) async {
    openedUrls.add(url);
    return openUrlResult;
  }
  @override
  Future<void> copy(String text) async => copied.add(text);
  @override
  Future<String> probePstn() async =>
      '{"ok":true,"summary":"Fake PSTN probe OK"}';
  final dialed = <String>[];
  int openedAccessibility = 0;
  final lockScreenViews = <bool>[];
  final installedApks = <String>[];
  @override
  Future<bool> dialPhone(String number) async {
    dialed.add(number);
    return true;
  }
  @override
  Future<void> openAccessibilitySettings() async => openedAccessibility++;
  @override
  Future<void> setLockScreenView(bool on) async => lockScreenViews.add(on);
  @override
  Future<bool> installApk(String filePath) async {
    installedApks.add(filePath);
    return true;
  }
}

/// Shizuku ready; notifications and the caption bar allowed.
const readyPhone = {
  'shizukuInstalled': true,
  'shizukuRunning': true,
  'shizukuGranted': true,
  'shizukuReady': true,
  'notifications': true,
  'overlay': true,
};
