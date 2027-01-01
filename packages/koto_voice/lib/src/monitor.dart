import 'dart:async';

import 'package:flutter/foundation.dart';

import 'kit.dart';

/// Where the call plays and what the self-monitor does, from a VoiceEngine
/// status snapshot (koto_call_audio, `statusJson`): the `mic` object's
/// `comm` and `commProduct`, and the `monitor` object.
class MonitorStatus {
  const MonitorStatus({
    this.output = '',
    this.outputProduct = '',
    this.on = false,
    this.off = '',
    this.requests = 0,
    this.routed = '',
    this.routedProduct = '',
    this.droppedMs = 0,
  });

  factory MonitorStatus.fromStatus(Map<String, dynamic> m) {
    final mic = m['mic'] as Map<String, dynamic>? ?? const {};
    final mon = m['monitor'] as Map<String, dynamic>? ?? const {};
    int n(Object? v) => v is num ? v.toInt() : 0;
    return MonitorStatus(
      output: '${mic['comm'] ?? ''}',
      outputProduct: '${mic['commProduct'] ?? ''}',
      on: mon['on'] == true,
      off: '${mon['off'] ?? ''}',
      requests: n(mon['requests']),
      routed: '${mon['routed'] ?? ''}',
      routedProduct: '${mon['routedProduct'] ?? ''}',
      droppedMs: n(mon['droppedMs']),
    );
  }

  /// Where the phone plays the call (VoiceEngine.deviceName of the
  /// communication device).
  final String output;

  /// The call device's product name (a USB or Bluetooth speakerphone shows
  /// up as a headset type; its name tells), empty when unknown.
  final String outputProduct;

  /// The self-monitor plays now; why it stopped itself (empty when it did
  /// not); where the system sends it.
  final bool on;
  final String off, routed, routedProduct;

  /// How many setMonitor calls the Android side had received.
  final int requests;

  /// Frames the self-monitor could not keep up with.
  final int droppedMs;

  bool get speaker => output == 'builtin_speaker';

  /// The call device as the user knows it: its name, or its kind.
  String get outputName =>
      outputProduct.isEmpty || output.startsWith('builtin_')
      ? outputLabel(output)
      : outputProduct;

  /// The call plays on a headset (Bluetooth, wired, USB, hearing aid): the far
  /// end does not come out of the phone's speaker, so it cannot leak into the
  /// microphone. Anything else (speaker, earpiece, unknown) counts as open air.
  bool get headset => const {
    'bluetooth_sco',
    'ble_headset',
    'bluetooth_a2dp',
    'wired_headset',
    'wired_headphones',
    'usb_headset',
    'usb_device',
    'hearing_aid',
  }.contains(output);
}

/// The self-monitor's two settings, kept by the app.
abstract interface class MonitorSettings {
  /// Off by default, and turned off whenever the call is not on a headset.
  bool get monitor;

  /// 0.1 to 1 of the call's volume.
  double get monitorVolume;

  /// Takes effect at once (read in the same turn), then is saved.
  Future<void> setMonitor(bool value);
  Future<void> setMonitorVolume(double value);
}

/// 自己听: the synthesized speech also plays to the user in their headset,
/// never from the phone's own speaker or earpiece. The app passes every status
/// snapshot to [onStatus] and sends the volume through its own Bridge
/// ([send], VoiceEngine.setMonitor, 0 for off).
class SelfMonitor extends ChangeNotifier {
  SelfMonitor({
    required this.settings,
    required this.send,
    required this.running,
    this.log,
    this.into = '会议',
    this.targetName = '日语',
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;

  final MonitorSettings settings;
  final Future<void> Function(double volume) send;

  /// The session runs (its microphone and injection are on).
  final bool Function() running;
  final void Function(String)? log;

  /// Where the speech goes, as the note names it: 会议 or 通话.
  final String into;

  /// The language it speaks, as the note names it.
  final String targetName;
  final DateTime Function() now;

  /// A call the Android side has not seen after this long is taken as lost.
  static const deliveryTimeout = Duration(seconds: 3);

  /// The last snapshot this session; null before the first.
  MonitorStatus? status;

  // The volume last sent, and what the Android side reported last (for the log).
  double _sent = 0;
  String _last = '';

  /// Volumes sent this session. A snapshot that has not seen the last one
  /// (an old stop reason right after the user turned it on) is not acted on,
  /// until [deliveryTimeout] says the call was lost on the way.
  int _calls = 0;
  DateTime? _calledAt;
  bool get _unseen => _calls > (status?.requests ?? 0);
  bool get _pending =>
      _unseen && now().difference(_calledAt!) < deliveryTimeout;

  /// Why this side turned it off itself; empty otherwise.
  String _lost = '';

  /// A new session starts.
  void reset() {
    status = null;
    _sent = 0;
    _last = '';
    _calls = 0;
    _lost = '';
  }

  /// It can be turned on: the session runs and the call plays on a headset
  /// (otherwise the room and the microphone would hear it).
  bool get available => running() && status?.headset == true;

  /// What its row says under the switch.
  String get note {
    final s = status;
    if (s == null || !running()) return '开始后，连着耳机时可以打开';
    if (!s.headset) {
      return const {'', 'none'}.contains(s.output)
          ? '只在耳机上可用，还没认出现在的输出设备'
          : '只在耳机上可用，现在是${s.outputName}';
    }
    if (settings.monitor && (_pending || !s.on)) return '正在打开…';
    final off = _lost.isNotEmpty ? _lost : s.off;
    if (off.isNotEmpty) return '已自动关闭：$off';
    if (!settings.monitor) return '在这个设备里听到送进$into的$targetName，不进$into，不影响识别';
    final where = s.routedProduct.isNotEmpty
        ? s.routedProduct
        : outputLabel(s.routed);
    return '正在播放：$where，和送进$into的声音同时播放';
  }

  Future<void> setOn(bool on) async {
    if (on && !available) return;
    await settings.setMonitor(on);
    _lost = '';
    log?.call(on ? '打开自己听，音量 ${percent(settings.monitorVolume)}' : '关闭自己听');
    _sync();
    notifyListeners();
  }

  Future<void> setVolume(double v) async {
    await settings.setMonitorVolume(v);
    _sync();
    notifyListeners();
  }

  static String percent(double v) => '${(v * 100).round()}%';

  /// Sends the volume the setting calls for (the setting is on only while the
  /// call is on a headset).
  void _sync() {
    final want = settings.monitor ? settings.monitorVolume : 0.0;
    if (want == _sent) return;
    _sent = want;
    _calls++;
    _calledAt = now();
    unawaited(send(want));
  }

  /// Turns it off when the call leaves the headset or the Android side
  /// stopped it, and logs where it really plays.
  void onStatus(MonitorStatus s) {
    status = s;
    final stopped = s.off.isNotEmpty && !_pending;
    final lost = _unseen && !_pending;
    if (settings.monitor && (!s.headset || stopped || lost)) {
      unawaited(settings.setMonitor(false));
      if (lost) _lost = '没有打开成功，可以再试一次';
      log?.call(
        lost
            ? '自己听已自动关闭：${deliveryTimeout.inSeconds} 秒内 Android 端没有收到设置'
            : s.off.isNotEmpty
            ? '自己听已自动关闭：${s.off}'
            : '切到${s.outputName}：自己听已自动关闭',
      );
    }
    _sync();
    final playing = s.on
        ? '自己听：播放到 ${s.routed}'
              '${s.routedProduct.isEmpty ? '' : '（${s.routedProduct}）'}，'
              '通话设备 ${s.output}'
              '${s.outputProduct.isEmpty ? '' : '（${s.outputProduct}）'}'
        : '';
    if (playing != _last) {
      if (playing.isNotEmpty) log?.call(playing);
      _last = playing;
    }
  }
}
