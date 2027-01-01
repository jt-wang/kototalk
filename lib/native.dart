import 'dart:async';
import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_caption_bar/bar_style.dart';
import 'package:koto_caption_bar/caption_bar.dart';
import 'package:koto_core/koto_core.dart';
import 'package:koto_voice/koto_voice.dart' show MonitorStatus;

import 'engine.dart';
import 'settings.dart' show CaptureMode;

/// Shizuku and permission state as the Android side reports it (Bridge.kt).
class NativeState {
  const NativeState({
    this.shizukuInstalled = false,
    this.shizukuRunning = false,
    this.shizukuGranted = false,
    this.shizukuReady = false,
    this.shizukuRefused,
    this.shizukuError,
    this.notifications = false,
    this.mic = false,
    this.overlay = false,
    this.session = false,
    this.workProfile = false,
    this.inPhoneCall = false,
    this.inVoipCall = false,
    this.activeCallApp,
    this.accessibilityEnabled = false,
  });

  factory NativeState.fromMap(Map<Object?, Object?> m) => NativeState(
    shizukuInstalled: m['shizukuInstalled'] == true,
    shizukuRunning: m['shizukuRunning'] == true,
    shizukuGranted: m['shizukuGranted'] == true,
    shizukuReady: m['shizukuReady'] == true,
    shizukuRefused: m['shizukuRefused'] as String?,
    shizukuError: m['shizukuError'] as String?,
    notifications: m['notifications'] == true,
    mic: m['mic'] == true,
    overlay: m['overlay'] == true,
    session: m['session'] == true,
    workProfile: m['workProfile'] == true,
    inPhoneCall: m['inPhoneCall'] == true,
    inVoipCall: m['inVoipCall'] == true,
    activeCallApp: m['activeCallApp'] as String?,
    accessibilityEnabled: m['accessibilityEnabled'] == true,
  );

  final bool shizukuInstalled, shizukuRunning, shizukuGranted, shizukuReady;
  final String? shizukuRefused, shizukuError;
  final bool notifications, session;

  /// The app's own microphone permission, for 试音 and 手机本地 (calls
  /// record through Shizuku without it).
  final bool mic;

  /// The caption bar may float over the meeting app.
  final bool overlay;

  /// This copy of the app runs in the work profile.
  final bool workProfile;

  /// True when the phone currently has an active cellular voice call.
  final bool inPhoneCall;

  /// True when a VoIP voice/video call (WeChat, Tencent Meeting, etc.) is active.
  final bool inVoipCall;

  /// Friendly name of the active call app when detected (e.g. `微信`, `腾讯会议`).
  final String? activeCallApp;

  /// True when either a cellular or VoIP call is active.
  bool get hasActiveCall => inPhoneCall || inVoipCall;

  /// True when KotoTalk's optional AccessibilityService is enabled (allows
  /// concurrent `VOICE_RECOGNITION` capture during speakerphone VoIP calls).
  final bool accessibilityEnabled;

  /// What the user has to do before a call can start in [mode]; null when ready.
  String? missingFor(CaptureMode mode) => switch (mode) {
    CaptureMode.mic => mic ? null : '需要麦克风权限',
    CaptureMode.playback => mic ? null : '需要麦克风权限',
    CaptureMode.accessibilityMic =>
      !mic
          ? '需要麦克风权限'
          : !accessibilityEnabled
          ? '需要开启无障碍并发服务'
          : null,
    CaptureMode.shizuku => missing,
  };

  /// What the user has to do before a call can start, in their words; null
  /// when nothing.
  String? get missing => !shizukuInstalled
      ? '需要安装 Shizuku'
      : !shizukuRunning
      ? '需要在 Shizuku 里启动服务'
      : !shizukuGranted
      ? '需要允许通话翻译使用 Shizuku'
      : !shizukuReady
      ? (shizukuRefused ?? 'Shizuku 还没有就绪')
      : null;
}

/// Where the phone plays the call (VoiceEngine.deviceName), in the user's words.
String outputLabel(String? code) => switch (code) {
  'builtin_speaker' => '手机扬声器',
  'builtin_earpiece' => '听筒',
  'bluetooth_sco' || 'ble_headset' || 'bluetooth_a2dp' => '蓝牙耳机',
  'wired_headset' || 'wired_headphones' => '有线耳机',
  'usb_headset' || 'usb_device' => 'USB 耳机',
  'hearing_aid' => '助听器',
  _ => '未知',
};

const _headsets = {
  'bluetooth_sco',
  'ble_headset',
  'bluetooth_a2dp',
  'wired_headset',
  'wired_headphones',
  'usb_headset',
  'usb_device',
  'hearing_aid',
};

/// [EngineStatus] from VoiceEngine.statusJson.
EngineStatus parseStatus(String json) {
  final m = jsonDecode(json) as Map<String, dynamic>;
  final mic = m['mic'] as Map<String, dynamic>? ?? const {};
  final far = m['far'] as Map<String, dynamic>? ?? const {};
  final inj = m['inject'] as Map<String, dynamic>? ?? const {};
  final mon = m['monitor'] as Map<String, dynamic>? ?? const {};
  final output = '${mic['comm'] ?? ''}';
  final product = '${mic['commProduct'] ?? ''}';
  final pstn = m['pstn'] == true;
  int? optInt(Map<String, dynamic> map, String key) =>
      (map[key] as num?)?.toInt();
  return EngineStatus(
    running: m['running'] == true,
    injecting: (pstn && m['running'] == true) ||
        (m['recordings'] as List? ?? const [])
            .whereType<Map<String, dynamic>>()
            .any((r) => r['injected'] == true && r['self'] != true),
    pstn: pstn,
    pstnPath: '${m['pstnPath'] ?? ''}',
    // Anything else (speaker, earpiece, unknown) counts as open air.
    headset: _headsets.contains(output),
    outputName: product.isEmpty || output.startsWith('builtin_')
        ? outputLabel(output)
        : product,
    farOk: far['ok'] != false,
    error: m['running'] == false ? m['stopReason'] as String? : null,
    monitor: MonitorStatus.fromStatus(m),
    bufferedMs: optInt(inj, 'bufferedMs'),
    droppedMs: optInt(inj, 'droppedMs'),
    speechMs: optInt(inj, 'speechMs'),
    injectUnderruns: optInt(inj, 'underruns'),
    monitorUnderruns: optInt(mon, 'underruns'),
    playedMs: optInt(inj, 'playedMs'),
  );
}

/// What the pages need from the phone besides the call itself.
abstract interface class Phone {
  /// Maps with an `event` key; `state` carries a [NativeState] map.
  Stream<Map<Object?, Object?>> get events;
  Future<NativeState> state();
  Future<void> openShizuku();
  Future<void> requestShizukuPermission();
  Future<void> requestNotifications();

  /// Asks for the microphone; [openAppSettings] when Android no longer asks.
  Future<void> requestMic();
  Future<void> openAppSettings();

  /// Android's page for letting the caption bar float over other apps.
  Future<void> openOverlaySettings();

  /// How the caption bar looks, from now on (a call's bar and the preview).
  Future<void> barStyle(BarStyle style);

  /// Shows the caption bar with sample lines, outside a call, or hides it.
  /// The bar's 停止 hides it too: an `overlay` event with `previewEnded`.
  Future<void> preview(bool on);

  /// Android's share sheet with [text].
  Future<void> share(String subject, String text);

  /// Android's share sheet with one or more real file attachments via FileProvider.
  Future<void> shareFiles(
    List<String> paths, {
    String mimeType = 'text/markdown',
    String? subject,
  });

  /// Opens an https/http URL in the system browser (e.g. ChatGPT OAuth).
  Future<bool> openUrl(String url);

  Future<void> copy(String text);

  /// Read-only PSTN call audio capability probe via Shizuku (Android only).
  Future<String> probePstn();

  /// Opens the system phone dialer pre-filled with [number].
  Future<bool> dialPhone(String number);

  /// Opens Android Accessibility settings so users can enable concurrent
  /// speakerphone VoIP capture (zero Shizuku).
  Future<void> openAccessibilitySettings();

  /// Toggles `setShowWhenLocked` on Android so the read-only live transcript
  /// & summary surface stays visible above the lock screen during a session.
  Future<void> setLockScreenView(bool on);

  /// Launches Android's native in-place package installer for a verified APK file.
  Future<bool> installApk(String filePath);
}

/// The Android side (Bridge.kt) of a call.
class ChannelEngine implements CallEngine, Phone {
  static const _methods = MethodChannel('dev.kototalk.app/native');
  static const _events = EventChannel('dev.kototalk.app/state');
  static const _audio = EventChannel('dev.kototalk.app/audio');

  @override
  late final Stream<Map<Object?, Object?>> events = _events
      .receiveBroadcastStream()
      .map((e) => e as Map<Object?, Object?>);

  @override
  late final Stream<AudioBlock> audio = _audio.receiveBroadcastStream().map(
    (e) => AudioBlock.split(e as Uint8List),
  );

  @override
  late final Stream<EngineStatus> status = events.expand(
    (e) => switch (e['event']) {
      'status' => [parseStatus(e['json'] as String)],
      'ended' => [EngineStatus(ended: true, error: e['reason'] as String?)],
      // 停止 on the caption bar: the user's own stop.
      'overlay' when e['action'] == 'stop' => [const EngineStatus(ended: true)],
      _ => const <EngineStatus>[],
    },
  );

  @override
  Future<NativeState> state() async => NativeState.fromMap(
    await _methods.invokeMethod<Map<Object?, Object?>>('state') ?? const {},
  );

  @override
  Future<String?> start({
    List<int> uids = const [],
    int micMode = 0,
    String captureMode = 'shizuku',
  }) async {
    // Listen first: "started" may come before invokeMethod returns.
    final done = Completer<Map<Object?, Object?>>();
    final sub = events.listen((e) {
      if (!done.isCompleted &&
          (e['event'] == 'started' || e['event'] == 'ended')) {
        done.complete(e);
      }
    });
    try {
      final refused = await _methods.invokeMethod<String>('start', {
        'uids': uids,
        'mic': micMode,
        'captureMode': captureMode,
      });
      if (refused != null) return refused;
      final e = await done.future.timeout(
        const Duration(seconds: 30),
        onTimeout: () => const {'event': 'timeout'},
      );
      if (e['event'] == 'started') return null;
      if (e['event'] == 'timeout') await stop('启动超时');
      return e['event'] == 'timeout'
          ? '通话服务 30 秒没有启动'
          : e['reason'] as String? ?? '已从通知栏停止';
    } finally {
      await sub.cancel();
    }
  }

  @override
  Future<void> updateGlance(LiveGlanceSnapshot glance) => _methods
      .invokeMethod<void>('updateGlance', glance.toJson())
      .catchError((_) {});

  @override
  Future<void> stop(String reason) =>
      _methods.invokeMethod<void>('stop', {'reason': reason});

  @override
  Future<void> speak(Uint8List pcm) =>
      _methods.invokeMethod<void>('speak', pcm);

  @override
  Future<void> clearSpeech() =>
      _methods.invokeMethod<void>('clearSpeech').catchError((_) {});

  @override
  Future<void> setInject(bool on) => _methods.invokeMethod<void>('inject', on);

  @override
  Future<void> setMonitor(double volume) =>
      _methods.invokeMethod<void>('monitorVolume', volume);

  @override
  Future<String?> setApps(List<int> uids) =>
      _methods.invokeMethod<String>('setApps', uids);

  @override
  Future<void> monitor(Uint8List pcm) =>
      _methods.invokeMethod<void>('listen', pcm);

  /// Plays incoming 16 kHz PCM16 far-end audio from a remote Pixel / Mac
  /// gateway into the user's AirPods/earpiece on iOS.
  Future<void> playFar(Uint8List pcm) =>
      _methods.invokeMethod<void>('playFar', pcm).catchError((_) {});

  /// Starts / ends a native iOS CallKit VoIP call session for Gateway mode.
  Future<void> callKitStart(String peerName) => _methods
      .invokeMethod<void>('callKitStart', {'name': peerName})
      .catchError((_) {});

  Future<void> callKitEnd() =>
      _methods.invokeMethod<void>('callKitEnd').catchError((_) {});

  /// The bar gets the changed lines; the notification the latest one.
  @override
  Future<void> captions(String title, int from, List<CaptionLine> lines) {
    final last = lines.lastOrNull;
    return _methods.invokeMethod<void>('captions', {
      'title': title,
      'from': from,
      'lines': [
        for (final l in lines)
          {
            'key': l.key,
            'original': l.original,
            'translation': l.translation,
            'draft': l.draft,
          },
      ],
      if (last != null)
        'text': last.translation.isEmpty ? last.original : last.translation,
    });
  }

  @override
  Future<void> hideCaptions() => _methods.invokeMethod<void>('hideCaptions');

  @override
  Future<void> openShizuku() => _methods.invokeMethod<void>('openShizuku');
  @override
  Future<void> requestShizukuPermission() =>
      _methods.invokeMethod<void>('requestShizukuPermission');
  @override
  Future<void> requestNotifications() =>
      _methods.invokeMethod<void>('requestNotifications');
  @override
  Future<void> requestMic() => _methods.invokeMethod<void>('requestMic');
  @override
  Future<void> openAppSettings() =>
      _methods.invokeMethod<void>('openAppSettings');
  @override
  Future<void> barStyle(BarStyle style) =>
      _methods.invokeMethod<void>('style', barStyleArgs(style));
  @override
  Future<void> preview(bool on) => _methods.invokeMethod<void>('preview', on);
  @override
  Future<void> openOverlaySettings() =>
      _methods.invokeMethod<void>('openOverlaySettings');
  @override
  Future<void> share(String subject, String text) =>
      _methods.invokeMethod<void>('share', {'subject': subject, 'text': text});
  @override
  Future<void> shareFiles(
    List<String> paths, {
    String mimeType = 'text/markdown',
    String? subject,
  }) => _methods.invokeMethod<void>('shareFiles', {
    'paths': paths,
    'mimeType': mimeType,
    'subject': ?subject,
  });
  @override
  Future<bool> openUrl(String url) async =>
      await _methods.invokeMethod<bool>('openUrl', {'url': url}) == true;
  @override
  Future<void> copy(String text) => _methods.invokeMethod<void>('copy', text);

  @override
  Future<String> probePstn() async =>
      await _methods.invokeMethod<String>('probePstn') ??
      '{"ok":false,"error":"当前平台不支持 PSTN 探针"}';

  @override
  Future<bool> dialPhone(String number) async =>
      await _methods.invokeMethod<bool>('dialPhone', {'number': number}) ??
      false;

  @override
  Future<void> openAccessibilitySettings() => _methods
      .invokeMethod<void>('openAccessibilitySettings')
      .catchError((_) {});

  @override
  Future<void> setLockScreenView(bool on) => _methods
      .invokeMethod<void>('setLockScreenView', on)
      .catchError((_) {});

  @override
  Future<bool> installApk(String filePath) async =>
      await _methods.invokeMethod<bool>('installApk', {'path': filePath}) ==
      true;
}
