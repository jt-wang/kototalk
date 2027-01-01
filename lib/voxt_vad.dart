// Adapted from Voxt (https://github.com/sgl-project/sglang-omni),
// Copyright 2026 ActNow and the SGLang-Omni Team, Apache License 2.0.
// Sources:
//   - Voxt/internal/vad/vad.go (energy VAD with hysteresis & digital-silence guard)
//   - Voxt/internal/dsp/params.go & level.go (VAD-gated Leveler, GainFor, limiter)
//   - Voxt/internal/meeting/cutter.go (quietestCutOffset)
//   - Voxt/internal/asr/split.go (CJK-aware JoinText)
//   - VoxtMobileKit/Sources/VoxtMobileKit/SpeechGate.swift (20 ms percentile gate)

import 'dart:math';
import 'dart:typed_data';

const double _minDb = -120.0;
const double _digitalSilenceDb = -96.0;
const double _fullScale = 32768.0;

double _dbToGain(double db) => pow(10.0, db / 20.0).toDouble();

double _rmsDbOfPcm16(Uint8List pcm, int byteOffset, int byteLength) {
  final sampleCount = byteLength ~/ 2;
  if (sampleCount <= 0) return _minDb;
  final bd = ByteData.sublistView(pcm, byteOffset, byteOffset + sampleCount * 2);
  var sumSq = 0.0;
  for (var i = 0; i < sampleCount; i++) {
    final v = bd.getInt16(i * 2, Endian.little).toDouble();
    sumSq += v * v;
  }
  if (sumSq <= 0) return _minDb;
  final ms = sumSq / sampleCount / (_fullScale * _fullScale);
  return max(10.0 * log(ms) / ln10, _minDb);
}

double _peakDbOfPcm16(Uint8List pcm, int byteOffset, int byteLength) {
  final sampleCount = byteLength ~/ 2;
  if (sampleCount <= 0) return _minDb;
  final bd = ByteData.sublistView(pcm, byteOffset, byteOffset + sampleCount * 2);
  var maxAbs = 0;
  for (var i = 0; i < sampleCount; i++) {
    final v = bd.getInt16(i * 2, Endian.little).abs();
    if (v > maxAbs) maxAbs = v;
  }
  if (maxAbs == 0) return _minDb;
  return max(20.0 * log(maxAbs / _fullScale) / ln10, _minDb);
}

double _powerDb(double p) => p <= 0 ? _minDb : max(10.0 * log(p) / ln10, _minDb);

/// Streaming energy-based voice activity detector ported from Voxt's
/// `internal/vad/vad.go` (Apache-2.0).
///
/// Key invariants preserved from Voxt:
/// - 20 ms analysis frames (320 samples / 640 bytes at 16 kHz)
/// - 60 ms onset confirmation (rejects transient keyboard/table clicks)
/// - 300 ms hangover (keeps short intra-word pauses continuous)
/// - Hysteresis: onset at `min(floor + 10, onsetCapDb)`, offset at `min(floor + 6, offsetCapDb)`
/// - Digital silence (`<= -96 dBFS`) never drags the noise floor down
/// - Fast downward / slow upward noise floor tracking (`750 ms` rise tau)
/// - Anti-latch drift if speaking stays continuously active on flat noise > 20 s
class VoxtEnergyVad {
  VoxtEnergyVad({
    this.sampleRate = 16000,
    this.frameMs = 20,
    this.onsetDb = 10.0,
    this.offsetDb = 6.0,
    this.minLevelDb = -60.0,
    this.onsetCapDb = -28.0,
    this.offsetCapDb = -32.0,
    this.onsetMs = 60,
    this.hangoverMs = 300,
    this.initFloorDb = -50.0,
    this.riseTauMs = 750.0,
    this.fallRate = 0.5,
  }) : _frameBytes = max(1, (sampleRate * frameMs) ~/ 1000) * 2,
       _onsetN = max((onsetMs + frameMs ~/ 2) ~/ frameMs, 1),
       _hangN = max((hangoverMs + frameMs ~/ 2) ~/ frameMs, 1),
       _riseAlpha = 1.0 - exp(-frameMs / riseTauMs),
       _floorDb = initFloorDb;

  final int sampleRate;
  final int frameMs;
  final double onsetDb;
  final double offsetDb;
  final double minLevelDb;
  final double onsetCapDb;
  final double offsetCapDb;
  final int onsetMs;
  final int hangoverMs;
  final double initFloorDb;
  final double riseTauMs;
  final double fallRate;

  final int _frameBytes;
  final int _onsetN;
  final int _hangN;
  final double _riseAlpha;

  double _floorDb;
  bool _speaking = false;
  int _run = 0;
  int _hang = 0;
  int _speakingFrames = 0;
  double _speakingEma = -60.0;
  Uint8List _rem = Uint8List(0);

  double get floorDb => _floorDb;
  bool get speaking => _speaking;

  void reset() {
    _floorDb = initFloorDb;
    _speaking = false;
    _run = 0;
    _hang = 0;
    _speakingFrames = 0;
    _speakingEma = -60.0;
    _rem = Uint8List(0);
  }

  /// Feeds PCM16 mono LE audio and returns `true` if speech was active during
  /// any 20 ms frame inside [pcm16le] (or remains active at the end).
  bool push(Uint8List pcm16le) {
    if (pcm16le.isEmpty) return _speaking;
    final Uint8List combined;
    if (_rem.isNotEmpty) {
      combined = Uint8List(_rem.length + pcm16le.length);
      combined.setRange(0, _rem.length, _rem);
      combined.setRange(_rem.length, combined.length, pcm16le);
    } else {
      combined = pcm16le;
    }

    var anySpeaking = _speaking;
    var off = 0;
    while (off + _frameBytes <= combined.length) {
      final level = _rmsDbOfPcm16(combined, off, _frameBytes);
      _step(level);
      if (_speaking) anySpeaking = true;
      off += _frameBytes;
    }
    _rem = off < combined.length
        ? Uint8List.fromList(combined.sublist(off))
        : Uint8List(0);
    return anySpeaking;
  }

  void _step(double e) {
    final onsetThresh = min(_floorDb + onsetDb, onsetCapDb);
    final offsetThresh = min(_floorDb + offsetDb, offsetCapDb);

    if (_speaking) {
      _speakingFrames++;
      _speakingEma = _speakingEma * 0.96 + e * 0.04;
      if (e >= offsetThresh && e > minLevelDb) {
        _hang = 0;
      } else {
        _hang++;
        if (_hang >= _hangN) {
          _speaking = false;
          _run = 0;
          _speakingFrames = 0;
        }
      }
      if (e < _floorDb && e > _digitalSilenceDb) {
        _floorDb += (e - _floorDb) * fallRate;
      } else if (_speakingFrames > 1000 &&
          (e - _speakingEma).abs() < 3.0 &&
          e > _floorDb) {
        // Sudden constant background noise jump (>20 s flat): gently drift
        // floor upward so _speaking cannot latch open permanently.
        _floorDb += (e - _floorDb) * (_riseAlpha * 0.1);
      }
      return;
    }

    if (e > onsetThresh && e > minLevelDb) {
      _run++;
      if (_run >= _onsetN) {
        _speaking = true;
        _hang = 0;
        _speakingFrames = 0;
        _speakingEma = e;
      }
      // Candidate onset does not raise the noise floor.
      return;
    }

    _run = 0;
    if (e <= _digitalSilenceDb) {
      return;
    } else if (e < _floorDb) {
      _floorDb += (e - _floorDb) * fallRate;
    } else {
      _floorDb += (e - _floorDb) * _riseAlpha;
    }
  }
}

/// Streaming VAD-gated leveler with peak limiter ported from Voxt's
/// `internal/dsp/params.go` and `internal/dsp/level.go` (Apache-2.0).
///
/// Always run AFTER VAD so gain changes never shift VAD thresholds:
/// - Target deadband: boosts speech below `-23 dBFS` (<= `+12 dB`), cuts speech
///   above `-12 dBFS` (<= `-6 dB`), leaves `-23..-12 dBFS` untouched.
/// - Caps boost by `noiseCeilDb - floorDb` (`-50 dBFS`) and peak headroom
///   `ceilingDb + limitDb - peakDb`, so noisy rooms are NEVER pumped up.
/// - Holds gain across pauses/silence (never drops back to 0 dB and clips onsets).
/// - Uses 10 ms fast ramp on the very first speech onset.
class VoxtLeveler {
  VoxtLeveler({
    this.sampleRate = 16000,
    this.frameMs = 20,
    this.targetDb = -23.0,
    this.maxGainDb = 12.0,
    this.loudDb = -12.0,
    this.maxCutDb = 6.0,
    this.noiseCeilDb = -50.0,
    this.ceilingDb = -1.0,
    this.limitDb = 6.0,
    this.riseMs = 500,
    this.fallMs = 100,
    this.trackMs = 3000,
    this.releaseMs = 50,
    this.minGainDb = 0.5,
  }) : _frameBytes = max(1, (sampleRate * frameMs) ~/ 1000) * 2,
       _det = VoxtEnergyVad(sampleRate: sampleRate, frameMs: frameMs),
       _onsetN = max((60 + frameMs ~/ 2) ~/ frameMs, 1),
       _initN = max((1000 / frameMs).floor(), 1),
       _track = 1.0 - exp(-frameMs / trackMs),
       _peakFall = frameMs / 1000.0,
       _rise = 1.0 - exp(-1000.0 / (riseMs * sampleRate)),
       _fall = 1.0 - exp(-1000.0 / (fallMs * sampleRate)),
       _fast = 1.0 - exp(-1000.0 / (10.0 * sampleRate)),
       _limCeil = _fullScale * _dbToGain(ceilingDb),
       _limRel = exp(-1000.0 / (releaseMs * sampleRate));

  static const int _minSpeechFrames = 3;

  final int sampleRate;
  final int frameMs;
  final double targetDb;
  final double maxGainDb;
  final double loudDb;
  final double maxCutDb;
  final double noiseCeilDb;
  final double ceilingDb;
  final double limitDb;
  final int riseMs;
  final int fallMs;
  final int trackMs;
  final int releaseMs;
  final double minGainDb;

  final int _frameBytes;
  final VoxtEnergyVad _det;
  final int _onsetN;
  final int _initN;
  final double _track;
  final double _peakFall;
  final double _rise;
  final double _fall;
  final double _fast;
  final double _limCeil;
  final double _limRel;

  final List<double> _recentE = [];
  final List<double> _recentPk = [];
  Uint8List _pend = Uint8List(0);
  bool _speaking = false;
  int _n = 0;
  double _pow = 0.0;
  double _peak = _minDb;
  double _wantDb = 0.0;
  double _gDb = 0.0;
  bool _started = false;
  double _limG = 1.0;
  int _limited = 0;

  double get currentGainDb => _gDb;
  double get floorDb => _det.floorDb;
  int get limitedSamples => _limited;

  void reset() {
    _det.reset();
    _recentE.clear();
    _recentPk.clear();
    _pend = Uint8List(0);
    _speaking = false;
    _n = 0;
    _pow = 0.0;
    _peak = _minDb;
    _wantDb = 0.0;
    _gDb = 0.0;
    _started = false;
    _limG = 1.0;
    _limited = 0;
  }

  /// Exact port of Voxt `Params.GainFor`.
  double gainFor(double speechDb, double floorDb, double peakDb) {
    if (speechDb <= _minDb || speechDb.isNaN) return 0.0;
    var g = 0.0;
    if (speechDb < targetDb) {
      g = [
        targetDb - speechDb,
        maxGainDb,
        noiseCeilDb - floorDb,
        ceilingDb + limitDb - peakDb,
      ].reduce(min);
      if (g < 0.0) g = 0.0;
    } else if (speechDb > loudDb) {
      g = max(loudDb - speechDb, -maxCutDb);
    }
    return g.abs() < minGainDb ? 0.0 : g;
  }

  Uint8List process(Uint8List chunk) {
    if (chunk.isEmpty) return chunk;
    _measure(chunk);
    var fast = false;
    if (!_started && _n >= _minSpeechFrames) {
      _started = true;
      fast = true;
    }
    final sampleCount = chunk.length ~/ 2;
    final inBd = ByteData.sublistView(chunk, 0, sampleCount * 2);
    final out = Uint8List(sampleCount * 2);
    final outBd = ByteData.sublistView(out);
    for (var i = 0; i < sampleCount; i++) {
      final c = fast
          ? _fast
          : (_wantDb < _gDb ? _fall : _rise);
      _gDb += (_wantDb - _gDb) * c;
      var x = inBd.getInt16(i * 2, Endian.little).toDouble() * _dbToGain(_gDb);
      _limG = 1.0 - (1.0 - _limG) * _limRel;
      final ax = x.abs();
      if (ax * _limG > _limCeil && ax > 0.0) {
        _limG = _limCeil / ax;
        _limited++;
      }
      x *= _limG;
      final clamped = x.round().clamp(-32768, 32767);
      outBd.setInt16(i * 2, clamped, Endian.little);
    }
    return out;
  }

  void _measure(Uint8List chunk) {
    final Uint8List combined;
    if (_pend.isNotEmpty) {
      combined = Uint8List(_pend.length + chunk.length);
      combined.setRange(0, _pend.length, _pend);
      combined.setRange(_pend.length, combined.length, chunk);
    } else {
      combined = chunk;
    }

    var off = 0;
    while (off + _frameBytes <= combined.length) {
      final e = _rmsDbOfPcm16(combined, off, _frameBytes);
      final pk = _peakDbOfPcm16(combined, off, _frameBytes);
      final frameBytes = Uint8List.sublistView(combined, off, off + _frameBytes);
      _det.push(frameBytes);
      final sp = _det.speaking;
      final floor = _det.floorDb;
      if (sp && !_speaking) {
        for (var i = 0; i < _recentE.length; i++) {
          if (_isSpeechFrame(_recentE[i], floor)) {
            _add(_recentE[i], _recentPk[i]);
          }
        }
      }
      _speaking = sp;
      if (sp) {
        _recentE.clear();
        _recentPk.clear();
        if (_isSpeechFrame(e, floor)) _add(e, pk);
      } else {
        _recentE.add(e);
        _recentPk.add(pk);
        if (_recentE.length > _onsetN) {
          _recentE.removeAt(0);
          _recentPk.removeAt(0);
        }
      }
      off += _frameBytes;
    }
    _pend = off < combined.length
        ? Uint8List.fromList(combined.sublist(off))
        : Uint8List(0);

    if (_n >= _minSpeechFrames) {
      final speechDb = _powerDb(_pow);
      _wantDb = gainFor(speechDb, _det.floorDb, _peak);
    }
  }

  bool _isSpeechFrame(double e, double floor) =>
      e >= floor + _det.offsetDb && e > _det.minLevelDb;

  void _add(double e, double pk) {
    final p = pow(10.0, e / 10.0).toDouble();
    _n++;
    if (_n <= _initN) {
      _pow += (p - _pow) / _n;
    } else {
      _pow += (p - _pow) * _track;
    }
    _peak = max(_peak - _peakFall, pk);
  }
}

/// Decides whether an audio chunk contains speech before sending it to a
/// remote HTTP ASR service, preventing Whisper/Qwen-ASR silence hallucinations
/// and wasted billing.
///
/// Ported from `VoxtMobileKit/Sources/VoxtMobileKit/SpeechGate.swift` (Apache-2.0).
class VoxtSpeechGate {
  const VoxtSpeechGate._();

  static double _decibels(double linear) =>
      20.0 * log(max(linear, 1e-9)) / ln10;

  /// Original strict close-mic dictation gate (`SpeechGate.swift`).
  static bool containsSpeech(Uint8List pcm16le, {int sampleRate = 16000}) {
    final sampleCount = pcm16le.length ~/ 2;
    if (sampleCount <= 0 || sampleRate <= 0) return false;
    final frameLength = max(1, (sampleRate * 0.02).round());
    if (sampleCount / sampleRate < 0.25 || sampleCount < frameLength) {
      return false;
    }

    final bd = ByteData.sublistView(pcm16le, 0, sampleCount * 2);
    var peakAbs = 0.0;
    var totalSumSq = 0.0;
    final frames = <double>[];

    var start = 0;
    while (start + frameLength <= sampleCount) {
      var frameSumSq = 0.0;
      for (var i = 0; i < frameLength; i++) {
        final s =
            bd.getInt16((start + i) * 2, Endian.little).toDouble() / _fullScale;
        final absS = s.abs();
        if (absS > peakAbs) peakAbs = absS;
        final sq = s * s;
        frameSumSq += sq;
        totalSumSq += sq;
      }
      frames.add(_decibels(sqrt(frameSumSq / frameLength)));
      start += frameLength;
    }
    for (var i = start; i < sampleCount; i++) {
      final s = bd.getInt16(i * 2, Endian.little).toDouble() / _fullScale;
      final absS = s.abs();
      if (absS > peakAbs) peakAbs = absS;
      totalSumSq += s * s;
    }

    if (frames.isEmpty) return false;
    final peakDb = _decibels(peakAbs);
    if (peakDb < -48.0) return false;

    final sorted = [...frames]..sort();
    final floor = sorted[sorted.length ~/ 5];
    final threshold = (floor + 10.0).clamp(-48.0, -30.0);
    final speechFrames = frames.where((f) => f >= threshold).length;
    final speechMs = speechFrames * 20;
    final ratio = speechFrames / frames.length;
    final avgDb = _decibels(sqrt(totalSumSq / max(1, sampleCount)));

    return !(speechMs < 160 && ratio < 0.08 && peakDb < -34.0 && avgDb < -45.0);
  }

  /// Far-field offline-room chunk gate: preserves quiet `-50 dBFS` voices and
  /// short 120-160 ms replies ("好的" / "对") while still blocking pure digital
  /// silence and steady flat background noise.
  static ({bool hasSpeech, double peakDb, int speechMs, double floorDb})
  hasUploadableSpeech(Uint8List pcm16le, {int sampleRate = 16000}) {
    final sampleCount = pcm16le.length ~/ 2;
    if (sampleCount <= 0 || sampleRate <= 0) {
      return (hasSpeech: false, peakDb: _minDb, speechMs: 0, floorDb: _minDb);
    }
    final frameLength = max(1, (sampleRate * 0.02).round());
    final durationMs = (sampleCount * 1000) ~/ sampleRate;
    final bd = ByteData.sublistView(pcm16le, 0, sampleCount * 2);
    var peakAbs = 0.0;
    final frames = <double>[];

    var start = 0;
    while (start + frameLength <= sampleCount) {
      var frameSumSq = 0.0;
      for (var i = 0; i < frameLength; i++) {
        final s =
            bd.getInt16((start + i) * 2, Endian.little).toDouble() / _fullScale;
        final absS = s.abs();
        if (absS > peakAbs) peakAbs = absS;
        frameSumSq += s * s;
      }
      frames.add(_decibels(sqrt(frameSumSq / frameLength)));
      start += frameLength;
    }
    for (var i = start; i < sampleCount; i++) {
      final s = bd.getInt16(i * 2, Endian.little).toDouble() / _fullScale;
      final absS = s.abs();
      if (absS > peakAbs) peakAbs = absS;
    }

    final peakDb = _decibels(peakAbs);
    if (frames.isEmpty) {
      return (
        hasSpeech: peakDb >= -50.0 && durationMs >= 60,
        peakDb: peakDb,
        speechMs: 0,
        floorDb: _minDb,
      );
    }

    final nonZero = frames.where((f) => f > _digitalSilenceDb).toList()..sort();
    final floor = nonZero.isEmpty
        ? _minDb
        : nonZero[(nonZero.length * 0.15).floor().clamp(0, nonZero.length - 1)];
    final threshold = min(max(floor + 6.0, -58.0), -34.0);
    final speechFrames = frames.where((f) => f >= threshold).length;
    final speechMs = speechFrames * 20;

    final hasSpeech =
        (peakDb >= -58.0 && speechMs >= 60) ||
        (peakDb >= -42.0 && durationMs >= 100);
    return (
      hasSpeech: hasSpeech,
      peakDb: peakDb,
      speechMs: speechMs,
      floorDb: floor,
    );
  }
}

/// Finds the quietest window inside the trailing [searchTailMs] of [pcm16le]
/// so continuous speech splits between words instead of chopping mid-syllable.
/// Ported from `Voxt/internal/meeting/cutter.go` (Apache-2.0).
int quietestCutOffset(
  Uint8List pcm16le, {
  int sampleRate = 16000,
  int searchTailMs = 1000,
  int windowMs = 100,
}) {
  final bytesPerMs = (sampleRate * 2) ~/ 1000;
  final totalBytes = (pcm16le.length ~/ 2) * 2;
  final winBytes = max(2, ((windowMs * bytesPerMs) ~/ 2) * 2);
  if (totalBytes <= winBytes) return totalBytes;

  final searchBytes = max(winBytes, ((searchTailMs * bytesPerMs) ~/ 2) * 2);
  final start = max(0, totalBytes - searchBytes) & ~1;
  final step = max(2, ((20 * bytesPerMs) ~/ 2) * 2);

  var bestOffset = totalBytes;
  var bestEnergy = double.infinity;
  for (var off = start; off + winBytes <= totalBytes; off += step) {
    final e = _rmsDbOfPcm16(pcm16le, off, winBytes);
    if (e < bestEnergy) {
      bestEnergy = e;
      bestOffset = off + (winBytes ~/ 2);
    }
  }
  return (bestOffset & ~1).clamp(2, totalBytes);
}

bool _isCjkRune(int r) =>
    (r >= 0x4E00 && r <= 0x9FFF) ||
    (r >= 0x3400 && r <= 0x4DBF) ||
    (r >= 0x3040 && r <= 0x30FF) ||
    (r >= 0xAC00 && r <= 0xD7AF) ||
    (r >= 0x3000 && r <= 0x303F) ||
    (r >= 0xFF00 && r <= 0xFFEF);

/// Joins transcript segments without inserting stray spaces between CJK
/// characters (ported from `Voxt/internal/asr/split.go`, Apache-2.0).
String joinTranscriptSegments(Iterable<String> parts) {
  final buf = StringBuffer();
  int? lastRune;
  for (final raw in parts) {
    final s = raw.trim();
    if (s.isEmpty) continue;
    final firstRune = s.runes.first;
    if (lastRune != null && !_isCjkRune(lastRune) && !_isCjkRune(firstRune)) {
      buf.write(' ');
    } else if (lastRune != null &&
        _isCjkRune(lastRune) &&
        !_isCjkRune(firstRune) &&
        buf.isNotEmpty) {
      buf.write(' ');
    }
    buf.write(s);
    lastRune = s.runes.last;
  }
  return buf.toString();
}
