import 'dart:math';
import 'dart:typed_data';

import 'package:koto_soniox/stt_types.dart';

// Shared by KotoTalk and 通话翻译.

/// 100 ms of the session's audio: the user's microphone and what the phone
/// played meanwhile (the far end, zeros when it could not be captured), each
/// PCM16 mono LE at `micRate`.
class AudioBlock {
  const AudioBlock(this.mic, this.far);

  /// Splits a block from the Android side: microphone bytes, then far-end bytes.
  factory AudioBlock.split(Uint8List b) => AudioBlock(
    Uint8List.sublistView(b, 0, b.length ~/ 2),
    Uint8List.sublistView(b, b.length ~/ 2),
  );
  final Uint8List mic, far;
}

/// RMS level of PCM16 mono LE in dBFS, -120 for silence.
double pcmDb(Uint8List pcm) {
  final n = pcm.length ~/ 2;
  if (n == 0) return -120;
  final d = ByteData.sublistView(pcm);
  var sum = 0.0;
  for (var i = 0; i < n; i++) {
    final v = d.getInt16(2 * i, Endian.little).toDouble();
    sum += v * v;
  }
  final rms = sqrt(sum / n);
  return rms <= 0 ? -120 : 20 * log(rms / 32768) / ln10;
}

/// One microphone block after the echo gate.
class GatedBlock {
  const GatedBlock(
    this.pcm,
    this.mic,
    this.gated,
    this.micDb,
    this.farDb, [
    this.late = 0,
  ]);

  /// What goes to recognition: the microphone, or silence when gated.
  final Uint8List pcm;

  /// The microphone as recorded, for when the gate does not apply.
  final Uint8List mic;
  final bool gated;
  final double micDb, farDb;

  /// Blocks between this block's arrival and its release.
  final int late;
}

/// Drops the microphone while the far end speaks. A block is silenced when the
/// phone played the far end (above [farOnDb]) in it, in the [hangBlocks]
/// blocks before it (the echo's tail in the room), or in the [aheadBlocks]
/// after it (the echo can reach the microphone before the far audio it is
/// paired with), so each block comes out [aheadBlocks] blocks late.
/// On a headset ([pass]) blocks go through at once; the gate still follows
/// the far end so it can take over when the call moves to the speaker.
///
/// The defaults come from a simulation of the far end played on the speaker
/// (REVIEW.md, Round 5): echo delayed -300 to +400 ms relative to its pairing,
/// rooms with RT60 0.3 to 0.8 s, levels after the system AEC from -6 to
/// -35 dB. No echo above -55 dBFS gets through there; a 500 ms tail cuts at
/// most 0.2 s of a reply that starts within 100 ms after the far end stops.
class EchoGate {
  EchoGate({this.farOnDb = -50, this.hangBlocks = 5, this.aheadBlocks = 3});
  final double farOnDb;
  final int hangBlocks, aheadBlocks;
  final _waiting = <(AudioBlock, double)>[];
  int _i = -1;
  int? _lastFarOn;

  /// The block [aheadBlocks] back, decided now; null until there is one.
  GatedBlock? push(AudioBlock b) {
    _i++;
    final farDb = pcmDb(b.far);
    if (farDb > farOnDb) _lastFarOn = _i;
    _waiting.add((b, farDb));
    if (_waiting.length <= aheadBlocks) return null;
    return _decide(_i - aheadBlocks);
  }

  /// The block at once, never gated (the call is on a headset). Blocks still
  /// held from before are decided first with what the gate has seen so far,
  /// so nothing is lost or sent twice when the call leaves the speaker.
  List<GatedBlock> pass(AudioBlock b) {
    // The new block's far end first: its echo can already be in the held ones.
    _i++;
    final farDb = pcmDb(b.far);
    if (farDb > farOnDb) _lastFarOn = _i;
    final out = [
      for (var at = _i - _waiting.length; _waiting.isNotEmpty; at++)
        _decide(at),
    ];
    return out..add(GatedBlock(b.mic, b.mic, false, pcmDb(b.mic), farDb));
  }

  GatedBlock _decide(int at) {
    final (prev, prevFarDb) = _waiting.removeAt(0);
    final gated = _lastFarOn != null && _lastFarOn! >= at - hangBlocks;
    return GatedBlock(
      gated ? Uint8List(prev.mic.length) : prev.mic,
      prev.mic,
      gated,
      pcmDb(prev.mic),
      prevFarDb,
      _i - at,
    );
  }
}

final _sentenceEnd = RegExp(r'[。！？!?]+[」』）)"]*');

/// Cuts the finished Japanese of each translated turn into whole sentences.
/// Soniox keeps appending to a turn until the speaker's next source words, so
/// a turn grows over several snapshots; only text up to a sentence end goes
/// out, the rest waits for more, for a later turn, or for [take] with flush.
class SentenceSplitter {
  final _taken = <int>[];

  /// Text of a finished turn not yet handed out.
  bool hasTail = false;

  List<({String source, String sourceLanguage, String text})> take(
    List<SttTranslationTurn> turns,
    String target, {
    bool flush = false,
  }) {
    final out = <({String source, String sourceLanguage, String text})>[];
    hasTail = false;
    for (var i = 0; i < turns.length; i++) {
      final t = turns[i];
      if (t.targetLanguage != target || !t.isFinal) continue;
      while (_taken.length <= i) {
        _taken.add(0);
      }
      if (t.text.length <= _taken[i]) continue;
      final rest = t.text.substring(_taken[i]);
      var cut = 0;
      for (final m in _sentenceEnd.allMatches(rest)) {
        cut = m.end;
      }
      // A later turn closes this one: its tail is a whole sentence too.
      if (flush || i < turns.length - 1) cut = rest.length;
      var from = 0;
      for (final m in _sentenceEnd.allMatches(rest.substring(0, cut))) {
        out.add(_piece(t, rest.substring(from, m.end)));
        from = m.end;
      }
      if (from < cut) out.add(_piece(t, rest.substring(from, cut)));
      _taken[i] += cut;
      if (cut < rest.length && rest.substring(cut).trim().isNotEmpty) {
        hasTail = true;
      }
    }
    return [
      for (final o in out)
        if (o.text
            .replaceAll(RegExp(r'[\s\p{P}]', unicode: true), '')
            .isNotEmpty)
          o,
    ];
  }

  static ({String source, String sourceLanguage, String text}) _piece(
    SttTranslationTurn t,
    String text,
  ) => (
    source: t.sourceText,
    sourceLanguage: t.sourceLanguage,
    text: text.trim(),
  );
}
