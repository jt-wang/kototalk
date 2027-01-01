import 'dart:async';
import 'dart:collection';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:koto_soniox/speech_engine.dart';
import 'package:koto_soniox/stt_types.dart';
import 'package:koto_voice/koto_voice.dart'
    show LocalEngineError, localErrorText;

/// 16 kHz PCM16 mono.
const bytesPerMs = 32;

/// A Soniox stream is billed for as long as it is open, silence included
/// (docs.soniox.com/stt/rt/connection-keepalive). So a stream opens when
/// someone speaks and ends after this long without speech.
const closeAfterSilenceMs = 10000;

/// Audio from before the first loud block, sent when a stream opens so the
/// start of the sentence is not lost.
const prerollMs = 1000;

/// Soniox caps a stream at 300 minutes; end ours before that.
const maxStreamMs = 280 * 60000;

/// Errors that a new stream will not fix: stop this direction.
/// (SonioxSttStreamSession's failure codes: 401, 402, 403, an unknown
/// model, no consent.)
const fatalSttCodes = {
  'credentials',
  'balance',
  'permission',
  'model',
  'consent',
};

/// A sentence placed on the call's timeline.
class TimedSentence {
  const TimedSentence(
    this.burst,
    this.index,
    this.sentence,
    this.startMs,
    this.endMs,
  );
  final int burst, index;
  final SttSentence sentence;
  final int startMs, endMs;
  String get key => '$burst-$index';
}

class _Burst {
  _Burst(this.id, this.session, this.openedAt);
  final int id;
  final SttStreamSession session;
  final DateTime openedAt;
  StreamSubscription<SttStreamEvent>? sub;

  /// (milliseconds of audio sent in this stream, call time) at each point
  /// where sending resumed after a pause.
  final anchors = <(int, int)>[];
  int sentMs = 0;
  int speakingWithoutEventMs = 0;
  bool paused = false, ending = false;
  Future<void>? endFuture;

  /// The session took the audio: both Soniox and 手机本地 drop what comes
  /// before. Until then audio and cuts wait in [queued], in order (null: a
  /// cut).
  bool started = false;
  final queued = <Uint8List?>[];
  int finals = 0;
  List<TimedSentence> sentences = const [];

  int callTime(int streamMs) {
    var a = anchors.first;
    for (final x in anchors) {
      if (x.$1 > streamMs) break;
      a = x;
    }
    return a.$2 + streamMs - a.$1;
  }
}

/// One direction's recognition: opens a stream when there is speech, ends
/// it after [closeAfterSilenceMs] of silence, and reports its sentences on
/// the call's timeline.
class SttLink {
  SttLink({
    required this.newSession,
    required this.onUpdate,
    required this.onStreamMs,
    required this.onError,
    this.onNote,
    this.onePerTime = false,
    DateTime Function()? now,
    void Function(String)? log,
  }) : now = now ?? DateTime.now,
       log = log ?? debugPrint;

  /// A new stream, given the last few sentences as context.
  final SttStreamSession Function(String context) newSession;

  /// One stream's update: its sentences so far on the call's timeline (the
  /// last one possibly still open) and the event they came from.
  final void Function(int burst, List<TimedSentence>, SttStreamEvent) onUpdate;

  /// Time a stream was open, for the cost meter.
  final void Function(int ms) onStreamMs;

  /// A stream failed; [fatal] when a new one would fail too.
  final void Function(String code, {required bool fatal}) onError;

  /// Non-fatal transient status note (e.g., single HTTP chunk retry failed).
  final void Function(String note)? onNote;

  /// The sessions cannot overlap and cost nothing open (手机本地): a stream
  /// stays open through silence, and the next one starts only after the
  /// last one has ended.
  final bool onePerTime;
  final DateTime Function() now;
  final void Function(String) log;

  final _preroll = Queue<(Uint8List, int)>();
  final _recent = Queue<String>();
  _Burst? _open;
  int _bursts = 0, _silentMs = 0;
  bool _stopped = false;

  /// No new stream until this time, after a failure.
  DateTime? _retryAt;
  int _failures = 0;

  bool get streaming => _open != null && !_open!.ending;

  /// How long the open stream has been open; 0 when none is. It is billed
  /// once the stream ends ([onStreamMs]).
  int get openMs {
    final b = _open;
    return b == null || b.ending
        ? 0
        : now().difference(b.openedAt).inMilliseconds;
  }

  /// Ends the sentence being said now, so what follows starts a new one.
  /// With no stream open, the next one starts here: the audio held for its
  /// preroll so far belongs before the cut.
  void cut() {
    final b = _open;
    if (b == null || b.ending) {
      _preroll.clear();
    } else if (!b.paused) {
      _finalize(b);
    }
  }

  /// One block of audio at call time [atMs]. [speech]: someone is talking.
  /// [withhold]: do not send it (the echo gate holds it back); it counts as
  /// silence.
  void push(
    Uint8List pcm,
    int atMs, {
    required bool speech,
    bool withhold = false,
  }) {
    if (_stopped) return;
    final ms = pcm.length ~/ bytesPerMs;
    final b = _open;
    if (b == null || b.ending) {
      _preroll.add((pcm, atMs));
      var held = 0;
      for (final x in _preroll) {
        held += x.$1.length ~/ bytesPerMs;
      }
      while (held > prerollMs && _preroll.length > 1) {
        held -= _preroll.removeFirst().$1.length ~/ bytesPerMs;
      }
      if (speech && !withhold && !_waiting && (b == null || !onePerTime)) {
        _start();
      }
      return;
    }
    _silentMs = speech && !withhold ? 0 : _silentMs + ms;
    if (speech && !withhold) {
      b.speakingWithoutEventMs += ms;
    } else {
      b.speakingWithoutEventMs = 0;
    }
    if (withhold) {
      if (!b.paused) {
        b.paused = true;
        // Close the sentence Soniox is in; nothing follows until we resume.
        _finalize(b);
      }
    } else {
      _send(b, pcm, atMs);
    }
    if (b.speakingWithoutEventMs >= 30000) {
      // Voxt stalePartial watchdog: rotate silently stalled stream after 30 s.
      log('stt: stream ${b.id} stale (30s without transcript), rotating');
      b.speakingWithoutEventMs = 0;
      unawaited(_end(b, failed: false));
      return;
    }
    if ((!onePerTime && _silentMs >= closeAfterSilenceMs) ||
        now().difference(b.openedAt).inMilliseconds >= maxStreamMs) {
      unawaited(_end(b));
    }
  }

  bool get _waiting {
    final at = _retryAt;
    return at != null && now().isBefore(at);
  }

  void _send(_Burst b, Uint8List pcm, int atMs) {
    if (b.anchors.isEmpty || b.paused) {
      b.anchors.add((b.sentMs, atMs));
      b.paused = false;
    }
    if (b.started) {
      b.session.sendPcm(pcm);
    } else {
      b.queued.add(pcm);
    }
    b.sentMs += pcm.length ~/ bytesPerMs;
  }

  void _finalize(_Burst b) {
    if (b.started) {
      b.session.finalizeUtterance();
    } else {
      b.queued.add(null);
    }
  }

  void _start() {
    final id = ++_bursts;
    final session = newSession(_recent.join('\n'));
    final b = _open = _Burst(id, session, now());
    _silentMs = 0;
    log('stt: stream $id opens');
    b.sub = session.events.listen((e) => _onEvent(b, e));
    for (final (pcm, at) in _preroll) {
      _send(b, pcm, at);
    }
    _preroll.clear();
    session.start().then<void>(
      (_) {
        if (b.ending) return;
        // The preroll and what came while connecting, as it came.
        b.started = true;
        for (final pcm in b.queued) {
          if (pcm == null) {
            session.finalizeUtterance();
          } else {
            session.sendPcm(pcm);
          }
        }
        b.queued.clear();
      },
      onError: (Object e) => _fail(b, switch (e) {
        SttServiceException(:final code) => code,
        LocalEngineError(:final code) => 'local:$code',
        _ => 'network',
      }),
    );
  }

  void _onEvent(_Burst b, SttStreamEvent e) {
    if (e.sentences.isNotEmpty) {
      // It hears: the pause after a failure starts over. Not when it starts,
      // since 手机本地 says it is busy only after that.
      _failures = 0;
      b.speakingWithoutEventMs = 0;
      final out = <TimedSentence>[];
      for (final (i, s) in e.sentences.indexed) {
        final start = b.callTime(s.startMs ?? 0);
        out.add(
          TimedSentence(
            b.id,
            i,
            s,
            start,
            max(start, b.callTime(s.endMs ?? s.startMs ?? 0)),
          ),
        );
      }
      b.sentences = out;
      _count(b);
      onUpdate(b.id, out, e);
    }
    // 手机本地 or non-fatal chunk error notes.
    if (e.type == 'note' && e.error != null) {
      log('stt: ${e.error}');
      onNote?.call(e.error!);
    }
    if (e.type == 'error') _fail(b, e.failureCode ?? e.error ?? 'error');
    // The server ended the stream; the next speech opens a new one.
    if (e.type == 'done') unawaited(_end(b, failed: true));
  }

  /// Remember finished sentences as context for the next stream.
  void _count(_Burst b) {
    while (b.finals < b.sentences.length &&
        b.sentences[b.finals].sentence.isFinal) {
      final s = b.sentences[b.finals++].sentence;
      _recent.add(s.text);
      while (_recent.length > 4) {
        _recent.removeFirst();
      }
    }
  }

  void _fail(_Burst b, String code) {
    if (b.ending) return;
    // 手机本地's own errors that a new stream will not fix either; busy
    // passes once the other app lets go of the recognizer.
    final fatal =
        fatalSttCodes.contains(code) ||
        (code.startsWith('local:') &&
            code != 'local:busy' &&
            localErrorText(code.substring(6)) != null);
    log('stt: stream ${b.id} failed: $code');
    _failures++;
    // 1, 2, 4 … 30 s: Soniox allows 100 new streams a minute.
    _retryAt = now().add(
      Duration(seconds: min(30, 1 << min(5, _failures - 1))),
    );
    unawaited(_end(b, failed: true));
    onError(code, fatal: fatal);
    if (fatal) _stopped = true;
  }

  Future<void> _end(_Burst b, {bool failed = false}) {
    if (b.endFuture != null) return b.endFuture!;
    b.ending = true;
    return b.endFuture = _runEnd(b, failed: failed);
  }

  Future<void> _runEnd(_Burst b, {bool failed = false}) async {
    if (!failed) {
      try {
        final done = await b.session.finish();
        if (done != null && done.sentences.isNotEmpty) _onEvent(b, done);
      } catch (_) {}
    }
    await b.sub?.cancel();
    await b.session.dispose();
    onStreamMs(now().difference(b.openedAt).inMilliseconds);
    log('stt: stream ${b.id} ends');
    if (_open == b) _open = null;
  }

  /// Nothing needs this direction for now: the open stream ends (its last
  /// sentences still come) and audio held for the next one is dropped. The
  /// next [push] may open a new one.
  void rest() {
    _preroll.clear();
    final b = _open;
    if (b != null && !b.ending) unawaited(_end(b));
  }

  /// Ends the open stream, waiting for its last sentences.
  Future<void> stop() async {
    _stopped = true;
    _preroll.clear();
    final b = _open;
    if (b != null) await _end(b);
  }
}
