import 'package:flutter/services.dart';

/// The Android side of this package (VoicePlugin.kt). [events] carries maps
/// with an `event` key: `local` and `localDownload` (手机本地, LocalEngine.kt)
/// and `check` (试音, SoundCheck.kt: state audio with `pcm`; recorded; error
/// with `message`). Neither uses Shizuku.
abstract class VoiceKit {
  Stream<Map<Object?, Object?>> get events;

  /// 试音: records the phone's microphone with the app's own permission,
  /// 16 kHz PCM16 mono in `check` events. Null when recording started,
  /// otherwise why not.
  Future<String?> checkRecord();
  Future<void> checkStop();

  /// Plays to the user where no recording captures it; returns when played.
  Future<CheckPlayed> checkPlay(Uint8List pcm, int rate);
  Future<void> checkPlayStop();

  /// 手机本地. Status: `system` (the recognizer's language pack for
  /// [source]) and `translation` (`downloaded` languages or `error`).
  Future<Map<Object?, Object?>> localStatus(String source);

  /// [what]: `system` or `translate`; progress in `localDownload` events.
  Future<void> localDownload(String what, String source, String target);

  /// Deletes a translation language; null when deleted, otherwise why not.
  Future<String?> localDeleteModel(String language);

  /// Opens the system's offline speech page; which one opened, null when none.
  Future<String?> localOpenSpeechSettings();

  /// Null when started, otherwise an error code; results in `local` events.
  Future<String?> localStart(String session, String source, String target);
  Future<void> localPcm(String session, Uint8List pcm);
  Future<void> localFinish(String session);
  Future<void> localCancel(String session);
}

/// Where 试音 played, or why it did not.
class CheckPlayed {
  const CheckPlayed({
    required this.played,
    this.device = '',
    this.product = '',
    this.reason = '',
  });
  factory CheckPlayed.fromMap(Map<Object?, Object?> m) => CheckPlayed(
    played: m['played'] == true,
    device: m['device'] as String? ?? '',
    product: m['product'] as String? ?? '',
    reason: m['reason'] as String? ?? '',
  );
  final bool played;
  final String device, product, reason;
}

/// Where the phone plays (a device code from the Android side), as the user
/// knows it.
String outputLabel(String? code) => switch (code) {
  'builtin_speaker' => '外放（手机扬声器）',
  'builtin_earpiece' => '听筒',
  'bluetooth_sco' || 'ble_headset' || 'bluetooth_a2dp' => '蓝牙耳机',
  'wired_headset' || 'wired_headphones' => '有线耳机',
  'usb_headset' || 'usb_device' => 'USB 耳机',
  'hearing_aid' => '助听器',
  null || '' || 'none' => '未知',
  _ => code,
};

/// [VoiceKit] on `dev.kototalk/voice`.
class ChannelVoiceKit implements VoiceKit {
  static const _methods = MethodChannel('dev.kototalk/voice');
  static const _events = EventChannel('dev.kototalk/voice/events');

  @override
  late final Stream<Map<Object?, Object?>> events = _events
      .receiveBroadcastStream()
      .map((e) => e as Map<Object?, Object?>);

  @override
  Future<String?> checkRecord() => _methods.invokeMethod<String>('checkRecord');
  @override
  Future<void> checkStop() => _methods.invokeMethod<void>('checkStop');
  @override
  Future<CheckPlayed> checkPlay(Uint8List pcm, int rate) async =>
      CheckPlayed.fromMap(
        await _methods.invokeMethod<Map<Object?, Object?>>('checkPlay', {
              'pcm': pcm,
              'rate': rate,
            }) ??
            const {},
      );
  @override
  Future<void> checkPlayStop() => _methods.invokeMethod<void>('checkPlayStop');
  @override
  Future<Map<Object?, Object?>> localStatus(String source) async =>
      await _methods.invokeMethod<Map<Object?, Object?>>('localStatus', {
        'source': source,
      }) ??
      const {};
  @override
  Future<void> localDownload(String what, String source, String target) =>
      _methods.invokeMethod<void>('localDownload', {
        'what': what,
        'source': source,
        'target': target,
      });
  @override
  Future<String?> localDeleteModel(String language) =>
      _methods.invokeMethod<String>('localDeleteModel', {'language': language});
  @override
  Future<String?> localOpenSpeechSettings() =>
      _methods.invokeMethod<String>('localOpenSpeechSettings');
  @override
  Future<String?> localStart(String session, String source, String target) =>
      _methods.invokeMethod<String>('localStart', {
        'session': session,
        'source': source,
        'target': target,
      });
  @override
  Future<void> localPcm(String session, Uint8List pcm) => _methods
      .invokeMethod<void>('localPcm', {'session': session, 'bytes': pcm});
  @override
  Future<void> localFinish(String session) =>
      _methods.invokeMethod<void>('localFinish', {'session': session});
  @override
  Future<void> localCancel(String session) =>
      _methods.invokeMethod<void>('localCancel', {'session': session});
}
