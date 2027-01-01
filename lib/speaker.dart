import 'dart:async';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:koto_soniox/soniox_tts.dart';

import 'engine.dart';

/// One thing to say.
class Utterance {
  Utterance(this.text, {this.onSent, this.onStart, this.onDone});
  final String text;

  /// The synthesis request was sent to TTS.
  final void Function()? onSent;

  /// The first audio of it is written.
  final void Function()? onStart;

  /// It was all written ([spoken] true), or dropped with [why].
  final void Function(bool spoken, String? why)? onDone;
}

/// Says [Utterance]s cleanly in order through Soniox TTS:
/// - Supports [warm] pre-opening at call start (eliminates cold TLS/WS TTFA);
/// - Supports [interrupt] via `tts.cancel(streamId)` without tearing down the
///   open WebSocket;
/// - Pipelines synthesis of utterance `N+1` while utterance `N` streams audio,
///   buffering `N+1` PCM until `N` finishes so back-to-back utterances have zero
///   inter-sentence synthesis stall and zero overlap.
class Speaker {
  Speaker({
    required this.newTts,
    required this.write,
    required this.onUsage,
    required this.onFatal,
    this.gapMs = 80,
    void Function(String)? log,
  }) : log = log ?? debugPrint;

  final TtsSession Function() newTts;

  /// Where the audio goes: into the meeting or to the user's headset.
  final Future<void> Function(Uint8List pcm) write;

  /// Characters sent and milliseconds of audio received, for the cost meter.
  final void Function(int chars, int ms) onUsage;

  /// TTS cannot work (key, balance, voice), in the user's words.
  final void Function(String why) onFatal;
  final int gapMs;
  final void Function(String) log;

  final _queue = <Utterance>[];
  TtsSession? _tts;
  StreamSubscription<TtsEvent>? _sub;

  Utterance? _current;
  String? _currentId;
  bool _wrote = false;

  // Pipelined N+1 utterance prefetch state.
  Utterance? _prefetched;
  String? _prefetchedId;
  final _prefetchedPcm = <Uint8List>[];
  bool _prefetchedEnded = false;
  String? _prefetchedError;

  bool _stopped = false, _opening = false;
  int _attempt = 0;
  Timer? _retry;

  /// Utterances waiting, current + prefetched included.
  int get backlog =>
      _queue.length +
      (_current == null ? 0 : 1) +
      (_prefetched == null ? 0 : 1);
  bool get speaking => _current != null;

  /// Pre-opens the TTS WebSocket so the first utterance skips TLS/WS cold-open.
  Future<void> warm() => _open();

  void say(Utterance u) {
    if (_stopped) {
      u.onDone?.call(false, '已停止');
      return;
    }
    _queue.add(u);
    _next();
  }

  /// Immediately cancels active + prefetched TTS streams and drops queued
  /// utterances while keeping the WebSocket open and hot for the next turn.
  void interrupt() {
    if (_stopped) return;
    final tts = _tts;
    final curId = _currentId;
    final preId = _prefetchedId;
    if (tts != null && tts.isOpen) {
      if (curId != null) tts.cancel(curId);
      if (preId != null) tts.cancel(preId);
    }
    final left = [?_current, ?_prefetched, ..._queue];
    _queue.clear();
    _current = null;
    _currentId = null;
    _wrote = false;
    _clearPrefetch();
    for (final u in left) {
      u.onDone?.call(false, '已打断');
    }
  }

  void _clearPrefetch() {
    _prefetched = null;
    _prefetchedId = null;
    _prefetchedPcm.clear();
    _prefetchedEnded = false;
    _prefetchedError = null;
  }

  Future<void> _open() async {
    if (_opening || _tts != null || _stopped) return;
    _opening = true;
    final tts = newTts();
    _sub = tts.events.listen((e) => _onEvent(tts, e));
    try {
      await tts.open();
      if (_stopped) {
        await _sub?.cancel();
        _sub = null;
        unawaited(tts.close().then((_) => tts.dispose()));
        return;
      }
      _tts = tts;
      _attempt = 0;
    } catch (e) {
      await _sub?.cancel();
      _sub = null;
      unawaited(tts.dispose());
      _scheduleRetry('连不上语音合成（$e）');
    } finally {
      _opening = false;
    }
    _next();
  }

  void _next() {
    if (_stopped) return;
    final tts = _tts;
    if (tts == null || !tts.isOpen) {
      if (_current == null && (_prefetched != null || _queue.isNotEmpty)) {
        unawaited(_open());
      }
      return;
    }

    // Promote prefetched N+1 utterance immediately if current slot is free.
    if (_current == null && _prefetched != null) {
      final u = _current = _prefetched!;
      _currentId = _prefetchedId;
      _wrote = false;
      final buffered = List<Uint8List>.from(_prefetchedPcm);
      final ended = _prefetchedEnded;
      final err = _prefetchedError;
      _clearPrefetch();

      for (final chunk in buffered) {
        if (!_wrote) u.onStart?.call();
        _wrote = true;
        unawaited(write(chunk));
      }
      if (ended) {
        _finish(u, err == null || _wrote, _wrote ? null : err);
        return;
      }
    }

    if (_current == null && _queue.isNotEmpty) {
      final u = _current = _queue.removeAt(0);
      _wrote = false;
      final id = _currentId = tts.begin();
      u.onSent?.call();
      tts.text(id, u.text, end: true);
      onUsage(u.text.length, 0);
    }

    // Pipeline N+1 synthesis while N is streaming!
    if (_current != null && _prefetched == null && _queue.isNotEmpty) {
      final nextU = _prefetched = _queue.removeAt(0);
      _prefetchedPcm.clear();
      _prefetchedEnded = false;
      _prefetchedError = null;
      final nextId = _prefetchedId = tts.begin();
      nextU.onSent?.call();
      tts.text(nextId, nextU.text, end: true);
      onUsage(nextU.text.length, 0);
    }
  }

  void _onEvent(TtsSession tts, TtsEvent e) {
    if (tts != _tts && !_opening) return;
    final id = e.streamId;
    final u = _current;
    if (e.pcm != null) {
      final pcm = e.pcm!;
      if (id == _currentId && u != null) {
        if (!_wrote) u.onStart?.call();
        _wrote = true;
        onUsage(0, pcm.length ~/ 2 * 1000 ~/ speechRate);
        unawaited(write(pcm));
        return;
      }
      if (id == _prefetchedId && _prefetched != null) {
        _prefetchedPcm.add(pcm);
        onUsage(0, pcm.length ~/ 2 * 1000 ~/ speechRate);
        return;
      }
      return;
    }
    if (e.ended) {
      if (id == _currentId && u != null) {
        _finish(u, true, null);
      } else if (id == _prefetchedId && _prefetched != null) {
        _prefetchedEnded = true;
      }
      return;
    }
    final fatal = switch ((e.errorCode, e.errorType)) {
      (401, _) => 'Soniox API Key 无效',
      (402, _) => 'Soniox 余额不足',
      (403, _) => '这个 Soniox Key 没有语音合成权限',
      (_, 'voice_not_found' || 'voice_failed' || 'voice_not_prepared') =>
        '合成声音不可用（${e.errorType}），请在设置里换一个声音或重新克隆',
      _ => null,
    };
    if (fatal != null) {
      onFatal(fatal);
      stop();
      return;
    }
    if (id != null) {
      // One utterance failed; the connection is fine.
      if (id == _currentId && u != null) {
        _finish(
          u,
          _wrote,
          _wrote ? null : '合成出错（${e.errorType ?? e.errorCode}）',
        );
      } else if (id == _prefetchedId && _prefetched != null) {
        _prefetchedEnded = true;
        _prefetchedError = '合成出错（${e.errorType ?? e.errorCode}）';
      }
      return;
    }
    // The connection is gone: re-queue anything not yet started.
    _tts = null;
    unawaited(_sub?.cancel());
    _sub = null;
    if (_prefetched != null) {
      _queue.insert(0, _prefetched!);
      _clearPrefetch();
    }
    if (u != null) {
      if (_wrote) {
        _finish(u, true, null);
      } else {
        _queue.insert(0, u);
        _current = null;
        _currentId = null;
      }
    }
    _scheduleRetry('语音合成断开（${e.message ?? ''}）');
  }

  void _finish(Utterance u, bool spoken, String? why) {
    if (spoken && gapMs > 0) {
      unawaited(write(Uint8List(speechRate * gapMs ~/ 1000 * 2)));
    }
    _current = null;
    _currentId = null;
    u.onDone?.call(spoken, why);
    _next();
  }

  void _scheduleRetry(String why) {
    if (_stopped || _retry != null) return;
    final delay = Duration(seconds: min(8, 1 << min(_attempt++, 3)));
    log('$why，${delay.inSeconds} 秒后重连');
    _retry = Timer(delay, () {
      _retry = null;
      unawaited(_open());
    });
  }

  /// Drops everything not yet spoken and closes the connection.
  void stop() {
    if (_stopped) return;
    _stopped = true;
    _retry?.cancel();
    final left = [?_current, ?_prefetched, ..._queue];
    _queue.clear();
    _current = null;
    _currentId = null;
    _clearPrefetch();
    for (final u in left) {
      u.onDone?.call(false, '已停止');
    }
    unawaited(_sub?.cancel());
    final tts = _tts;
    _tts = null;
    if (tts != null) unawaited(tts.close().then((_) => tts.dispose()));
  }
}
