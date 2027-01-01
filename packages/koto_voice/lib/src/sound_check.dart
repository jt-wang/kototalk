import 'dart:async';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:koto_soniox/soniox_tts.dart';
import 'package:koto_soniox/stt_types.dart';

import 'kit.dart';
import 'local.dart';

enum CheckPhase {
  idle,
  connecting,
  listening,
  translating,
  synthesizing,
  playing,
}

/// 试音: the user says one sentence and hears its translation, with the voice
/// and speed chosen now, through the same recognition, translation and
/// synthesis a session uses. Recorded with the app's own microphone
/// permission and played where no recording captures it (SoundCheck.kt), so
/// nothing reaches a meeting or a call.
class SoundChecker extends ChangeNotifier {
  SoundChecker({
    required this.kit,
    required this.newStt,
    required this.newTts,
    required this.target,
    required this.refusal,
    this.ttsError = _ttsError,
    this.alreadyTarget = '听到的是日语，不用翻译。用中文或英文说一句',
    this.speechRate = 48000,
  });

  final VoiceKit kit;

  /// A new recognition session and a new synthesis, each with the settings
  /// as they are now.
  final SttStreamSession Function() newStt;
  final TtsSession Function() newTts;

  /// The language spoken back (`ja`): its turns are the translation, and a
  /// sentence already in it is not translated.
  final String target;

  /// Why 试音 cannot start now (no key, no consent, a session running), in
  /// the user's words; null when it can.
  final String? Function() refusal;

  /// A synthesis error (its type, status and message) in the user's words.
  final String Function(String type, int status, String message) ttsError;

  /// Why a sentence already in [target] is not spoken.
  final String alreadyTarget;

  /// The rate [newTts] speaks at.
  final int speechRate;

  static String _ttsError(String type, int status, String message) =>
      'Soniox 语音合成出错（$status${type.isEmpty ? '' : ' $type'}${message.isEmpty ? '' : ' $message'}），稍后再试';

  CheckPhase phase = CheckPhase.idle;
  String original = '', translation = '';

  /// What happened last: an error, or why it was not played. Null when it played.
  String? message;

  /// Where the last one played, in the user's words; empty when it did not.
  String playedOn = '';

  bool get busy => phase != CheckPhase.idle;

  int _run = 0;
  SttStreamSession? _stt;
  StreamSubscription<Object?>? _sttSub, _kitSub;
  List<SttTranslationTurn> _turns = const [];
  bool _finishing = false;

  /// Null when it started listening, otherwise why not (also in [message]).
  Future<String?> start() async {
    if (busy) return null;
    final why = refusal();
    if (why != null) return _refuse(why);
    final run = ++_run;
    phase = CheckPhase.connecting;
    original = translation = playedOn = '';
    message = null;
    _turns = const [];
    _finishing = false;
    notifyListeners();
    final stt = newStt();
    _stt = stt;
    _sttSub = stt.events.listen((e) => _onStt(run, e));
    try {
      await stt.start();
    } catch (e) {
      if (run == _run) {
        _fail(e is LocalEngineError ? '$e' : '连不上 Soniox 识别，检查网络后再试');
      }
      return message;
    }
    if (run != _run) return null;
    _kitSub = kit.events.listen((e) {
      if (e['event'] == 'check') _onNative(run, e);
    });
    final refused = await kit.checkRecord();
    if (run != _run) {
      // Cancelled while the recording started: stop it again.
      if (refused == null) unawaited(kit.checkStop());
      return null;
    }
    if (refused != null) {
      _fail(refused);
      return refused;
    }
    phase = CheckPhase.listening;
    notifyListeners();
    return null;
  }

  String _refuse(String why) {
    message = why;
    notifyListeners();
    return why;
  }

  /// The user is done talking (also when Soniox hears the sentence end).
  Future<void> finishSpeaking() async {
    if (phase != CheckPhase.listening || _finishing) return;
    _finishing = true;
    await kit.checkStop();
  }

  /// Stops whatever it is doing; nothing is played afterwards.
  Future<void> cancel() async {
    if (!busy) return;
    final was = phase;
    _end();
    if (was == CheckPhase.listening || was == CheckPhase.connecting) {
      await kit.checkStop();
    }
    if (was == CheckPhase.playing) await kit.checkPlayStop();
  }

  void _onNative(int run, Map<Object?, Object?> e) {
    if (run != _run || phase != CheckPhase.listening) return;
    switch (e['state']) {
      case 'audio':
        _stt?.sendPcm(e['pcm'] as Uint8List);
      case 'recorded':
        unawaited(_translate(run));
      case 'error':
        _fail(e['message'] as String? ?? '录音出错');
    }
  }

  void _onStt(int run, SttStreamEvent e) {
    if (run != _run) return;
    switch (e.type) {
      case 'error':
        _fail(
          localFailure(e) ??
              switch (e.failureCode) {
                'credentials' => 'Soniox API Key 无效',
                'balance' => 'Soniox 余额不足',
                'permission' => 'Soniox 账号没有实时识别权限',
                'consent' => '没有同意发送给 Soniox',
                _ => '识别出错（${e.failureCode ?? e.error ?? '未知'}），再试一次',
              },
        );
      case 'partial' || 'done':
        _show(e.translationTurns);
        // Soniox heard the sentence end: no need to tap 说完了.
        if (e.endpoint && original.isNotEmpty) unawaited(finishSpeaking());
    }
  }

  void _show(List<SttTranslationTurn> turns) {
    if (turns.isEmpty) return;
    _turns = turns;
    final said = turns.where((t) => t.targetLanguage == target);
    original = said.map((t) => t.sourceText).join();
    translation = said.map((t) => t.text).join();
    notifyListeners();
  }

  Future<void> _translate(int run) async {
    phase = CheckPhase.translating;
    notifyListeners();
    final stt = _stt!;
    SttStreamEvent? last;
    try {
      last = await stt.finish(timeout: const Duration(seconds: 8));
    } catch (_) {
      // What arrived so far still counts.
    }
    if (run != _run) return;
    if (last != null) _show(last.translationTurns);
    _closeStt();
    final said = _turns.where((t) => t.targetLanguage == target);
    // Japanese needs no translation (the meeting drops it the same way).
    if (said.isNotEmpty && said.every((t) => t.sourceLanguage == target)) {
      return _fail(alreadyTarget);
    }
    if (translation.trim().isEmpty) return _fail('没有听到说话，再试一次');
    await _speak(run);
  }

  Future<void> _speak(int run) async {
    phase = CheckPhase.synthesizing;
    notifyListeners();
    final tts = newTts();
    final pcm = BytesBuilder();
    final done = Completer<String?>();
    final sub = tts.events.listen((e) {
      if (e.pcm != null) pcm.add(e.pcm!);
      if (done.isCompleted) return;
      if (e.ended) done.complete(null);
      if (e.errorCode != null || e.errorType != null) {
        done.complete(
          ttsError(e.errorType ?? '', e.errorCode ?? 0, e.message ?? ''),
        );
      }
    });
    String? error;
    try {
      await tts.open();
      final id = tts.begin();
      tts.text(id, translation, end: true);
      error = await done.future.timeout(
        const Duration(seconds: 20),
        onTimeout: () => '合成超时，检查网络后再试',
      );
    } on Exception catch (e) {
      error = '连不上 Soniox 语音合成（$e）';
    } finally {
      await sub.cancel();
      await tts.dispose();
    }
    if (run != _run) return;
    if (error != null) return _fail(error);
    phase = CheckPhase.playing;
    notifyListeners();
    final r = await kit.checkPlay(pcm.takeBytes(), speechRate);
    if (run != _run) return;
    if (r.played) {
      playedOn = r.product.isNotEmpty ? r.product : outputLabel(r.device);
    } else {
      message = r.reason;
    }
    _end();
  }

  void _fail(String why) {
    message = why;
    // The microphone may still be on (a Soniox error while listening).
    final recording = phase == CheckPhase.listening;
    _end();
    if (recording) unawaited(kit.checkStop());
  }

  void _end() {
    _run++;
    phase = CheckPhase.idle;
    unawaited(_kitSub?.cancel());
    _kitSub = null;
    _closeStt();
    notifyListeners();
  }

  void _closeStt() {
    final stt = _stt;
    _stt = null;
    unawaited(_sttSub?.cancel());
    _sttSub = null;
    if (stt != null) unawaited(stt.dispose());
  }

  @override
  void dispose() {
    if (busy) unawaited(cancel());
    super.dispose();
  }
}
