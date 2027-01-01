import 'dart:math';

/// Monotonic microsecond clock (defaults to [Stopwatch] elapsed microseconds).
typedef MicroClock = int Function();

final _defaultWatch = Stopwatch()..start();
int _defaultMicroClock() => _defaultWatch.elapsedMicroseconds;

/// Single-anchor stage waterfall for one utterance (`kotobench/1`), aligned
/// between KotoTalk (Android) and Voxt Mobile (iOS, Linear ).
///
/// Strict telemetry contract: unreadable/unobserved metrics MUST remain `null`
/// (rendered as `—`), NEVER faked as `0`.
class UtteranceTrace {
  UtteranceTrace({
    required this.id,
    this.t0Anchor = 'text_received',
    MicroClock? clockUs,
  }) : _clockUs = clockUs ?? _defaultMicroClock,
       _t0Us = (clockUs ?? _defaultMicroClock)();

  final String id;
  final String t0Anchor;
  final MicroClock _clockUs;
  final int _t0Us;

  final Map<String, double> _stagesMs = {};

  /// Optional external durations reported by native/local engines (e.g. LocalEngine.kt).
  double? recognizeMs;
  double? translateMs;

  /// Anti-cheating playback & jank invariants (null when unobserved).
  int? audioDurationMs;
  int? playedDurationMs;
  int? injectUnderruns;
  int? monitorUnderruns;
  int? pipeDroppedMs;
  int? jankFrames;

  /// Records a monotonic stage timestamp relative to `t0`, in milliseconds.
  double mark(String stage) {
    final ms = (_clockUs() - _t0Us) / 1000.0;
    _stagesMs[stage] = double.parse(ms.toStringAsFixed(2));
    return _stagesMs[stage]!;
  }

  /// Sets an explicit stage value in milliseconds (e.g., from native timestamps).
  void setStageMs(String stage, double ms) {
    _stagesMs[stage] = double.parse(ms.toStringAsFixed(2));
  }

  double? stageMs(String stage) => _stagesMs[stage];

  /// End-to-end Time-To-First-Audio (prefers true hardware `audio_hal_out`,
  /// falling back to `tts_first_pcm` when hardware clock is unavailable).
  double? get ttfaMs => _stagesMs['audio_hal_out'] ?? _stagesMs['tts_first_pcm'];

  /// Synthesis Real-Time Factor = `(tts_done - tts_req_sent) / audioDurationMs`.
  double? get synthRtf {
    final start = _stagesMs['tts_req_sent'];
    final end = _stagesMs['tts_done'];
    final dur = audioDurationMs;
    if (start == null || end == null || dur == null || dur <= 0) return null;
    final synthMs = max(0.0, end - start);
    return double.parse((synthMs / dur).toStringAsFixed(4));
  }

  Map<String, Object?> toJson() => {
    'id': id,
    't0_anchor': t0Anchor,
    'stages_ms': {
      'recognize_ms': recognizeMs,
      'translate_ms': translateMs,
      ..._stagesMs,
    },
    'ttfa_ms': ttfaMs,
    'synth_rtf': synthRtf,
    'audio_duration_ms': audioDurationMs,
    'played_duration_ms': playedDurationMs,
    'inject_underruns': injectUnderruns,
    'monitor_underruns': monitorUnderruns,
    'pipe_dropped_ms': pipeDroppedMs,
    'jank_frames': jankFrames,
  };
}

class GateResult {
  const GateResult({required this.ok, this.reasons = const []});
  final bool ok;
  final List<String> reasons;
}

/// Unified `kotobench/1` benchmark report shared across KotoTalk & Voxt Mobile.
class BenchReport {
  BenchReport({
    required this.app,
    required this.commit,
    required this.device,
    required this.mode,
    this.coldStartMs,
    this.utterances = const [],
    this.memory250ms,
  });

  final String app;
  final String commit;
  final String device;
  final String mode;
  final double? coldStartMs;
  final List<UtteranceTrace> utterances;
  final Map<String, Object?>? memory250ms;

  static double? _percentile(List<double> sorted, double p) {
    if (sorted.isEmpty) return null;
    final idx = ((sorted.length - 1) * p).round().clamp(0, sorted.length - 1);
    return sorted[idx];
  }

  Map<String, Object?> summaryJson() {
    final ttfas = [
      for (final u in utterances) ?u.ttfaMs,
    ]..sort();
    final rtfs = [
      for (final u in utterances) ?u.synthRtf,
    ]..sort();
    return {
      'utterance_count': utterances.length,
      'ttfa_p50_ms': _percentile(ttfas, 0.50),
      'ttfa_p95_ms': _percentile(ttfas, 0.95),
      'synth_rtf_p50': _percentile(rtfs, 0.50),
    };
  }

  /// Hard mechanical anti-cheat gate: rejects runs with audio underruns,
  /// truncated playback (<99%), dropped pipe audio, or UI jank frames.
  GateResult passesGate({
    double minPlayedRatio = 0.99,
    int maxJankFrames = 0,
  }) {
    final reasons = <String>[];
    for (final u in utterances) {
      if ((u.injectUnderruns ?? 0) > 0) {
        reasons.add('${u.id}: inject_underruns=${u.injectUnderruns}');
      }
      if ((u.pipeDroppedMs ?? 0) > 0) {
        reasons.add('${u.id}: pipe_dropped_ms=${u.pipeDroppedMs}');
      }
      if ((u.jankFrames ?? 0) > maxJankFrames) {
        reasons.add('${u.id}: jank_frames=${u.jankFrames}');
      }
      final dur = u.audioDurationMs;
      final played = u.playedDurationMs;
      if (dur != null && dur > 0 && played != null) {
        final ratio = played / dur;
        if (ratio < minPlayedRatio) {
          reasons.add(
            '${u.id}: truncated playback ($played/${dur}ms = ${(ratio * 100).toStringAsFixed(1)}%)',
          );
        }
      }
    }
    return GateResult(ok: reasons.isEmpty, reasons: reasons);
  }

  Map<String, Object?> toJson() => {
    'schema': 'kotobench/1',
    'app': app,
    'commit': commit,
    'device': device,
    'mode': mode,
    'cold_start_ms': coldStartMs,
    'summary': summaryJson(),
    'utterances': [for (final u in utterances) u.toJson()],
    'memory_250ms': memory250ms,
  };
}

/// Live per-call telemetry collector (kept in memory; exported on demand).
class CallTelemetry {
  CallTelemetry({MicroClock? clockUs}) : _clockUs = clockUs ?? _defaultMicroClock;

  final MicroClock _clockUs;
  final List<UtteranceTrace> utterances = [];
  double? coldStartMs;
  int _seq = 0;

  UtteranceTrace beginUtterance({String t0Anchor = 'text_received'}) {
    final t = UtteranceTrace(
      id: 'u${++_seq}',
      t0Anchor: t0Anchor,
      clockUs: _clockUs,
    );
    utterances.add(t);
    return t;
  }

  BenchReport toReport({
    required String commit,
    required String device,
    required String mode,
    Map<String, Object?>? memory250ms,
  }) => BenchReport(
    app: 'kototalk-android',
    commit: commit,
    device: device,
    mode: mode,
    coldStartMs: coldStartMs,
    utterances: List.unmodifiable(utterances),
    memory250ms: memory250ms,
  );
}
