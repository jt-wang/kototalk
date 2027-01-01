import 'dart:typed_data';

import 'package:koto_call/call_audio.dart';
import 'package:koto_caption_bar/caption_bar.dart';
import 'package:koto_core/koto_core.dart';
import 'package:koto_voice/koto_voice.dart' show MonitorStatus;

/// What the phone's call audio looks like now, from the Android side.
class EngineStatus {
  const EngineStatus({
    this.running = false,
    this.injecting = false,
    this.pstn = false,
    this.pstnPath = '',
    this.headset = false,
    this.outputName = '',
    this.farOk = true,
    this.ended = false,
    this.error,
    this.monitor = const MonitorStatus(),
    this.bufferedMs,
    this.droppedMs,
    this.speechMs,
    this.injectUnderruns,
    this.monitorUnderruns,
    this.playedMs,
  });

  /// 自己听 as the engine reports it.
  final MonitorStatus monitor;

  /// Optional hardware-level injection & playback telemetry from VoiceEngine.
  /// Strictly `null` when unavailable (never faked as `0`).
  final int? bufferedMs;
  final int? droppedMs;
  final int? speechMs;
  final int? injectUnderruns;
  final int? monitorUnderruns;
  final int? playedMs;

  /// The session is on: microphone, far-end capture and injection.
  final bool running;

  /// A meeting app records from us instead of the microphone (or PSTN call redirect is active).
  final bool injecting;

  /// True when redirecting a cellular PSTN call (Android 13+ MODE_CALL_REDIRECT).
  final bool pstn;

  /// Active PSTN uplink backend ("call_redirect" or "telephony_track"), empty for VoIP.
  final String pstnPath;

  /// The call plays on a headset, so the far end cannot echo into the
  /// microphone and reading it to the user stays private.
  final bool headset;

  /// The call's output device, in the user's words ("Jabra SPEAK 510", "手机扬声器").
  final String outputName;
  final bool farOk;

  /// The session ended on the phone's side: it failed ([error] says why),
  /// or the user stopped it from the notification (no [error]).
  final bool ended;

  /// Why the session stopped by itself, in the user's words.
  final String? error;
}

/// The phone side of a call: Shizuku, the microphone, what the phone plays,
/// injection into meeting apps (packages/koto_call_audio), the private
/// playback to the user and the caption bar (packages/koto_caption_bar).
abstract interface class CallEngine {
  /// 100 ms blocks: our microphone and what the phone played meanwhile.
  Stream<AudioBlock> get audio;
  Stream<EngineStatus> get status;

  /// Starts the session for the apps with these [uids] (empty: every app),
  /// hearing the user on the microphone [micMode] picks (VoiceEngine.MIC_*);
  /// [captureMode] selects `mic`, `playback`, `accessibilityMic`, or `shizuku`.
  /// Returns why it could not, in the user's words.
  Future<String?> start({
    List<int> uids = const [],
    int micMode = 0,
    String captureMode = 'shizuku',
  });

  /// Updates the universal lock-screen / Live Activity glance surface.
  Future<void> updateGlance(LiveGlanceSnapshot glance);

  /// 自己听: our speech in the call also plays on the user's headset at
  /// [volume] (0 off); the status says what the engine does.
  Future<void> setMonitor(double volume);

  /// During the session, listens to and speaks into these apps instead
  /// (empty: every app); the call app never falls back to the real
  /// microphone meanwhile. Returns why not, keeping the old apps.
  Future<String?> setApps(List<int> uids);
  Future<void> stop(String reason);

  /// Speaks into the meeting (48 kHz PCM16 mono).
  Future<void> speak(Uint8List pcm);

  /// Immediately drops queued speech and flushes the injection track (barge-in / takeover).
  Future<void> clearSpeech();

  /// [on]: the call app gets our speech, silence between (the default once
  /// started). Off: between our speech it gets the user's own voice, at
  /// least 150 ms late, never what the microphone heard in the first 200 ms
  /// after the switch (the end of anything said privately before it);
  /// switching on again drops what is not through yet, so nothing said after
  /// the switch reaches the call. Speech is never cut.
  Future<void> setInject(bool on);

  /// Plays to the user only, on the headset (48 kHz PCM16 mono). The engine
  /// refuses when the call is not on a headset.
  Future<void> monitor(Uint8List pcm);

  /// The other side's lines on the floating caption bar (shared with
  /// 实时字幕) and in the call notification: [lines] replace the bar's
  /// lines from index [from] on.
  Future<void> captions(String title, int from, List<CaptionLine> lines);
  Future<void> hideCaptions();
}

/// Sample rate of [CallEngine.speak] and [CallEngine.monitor].
const speechRate = 48000;
