import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'settings.dart';

/// Event categories for structured troubleshooting logs (inspired by Voxt's
/// `DiagnosticsLog.swift`, Apache-2.0).
enum DiagCategory { app, audio, stt, session, llm, mcp, ui }

enum DiagTimeRange {
  last5Minutes('最近 5 分钟', Duration(minutes: 5)),
  last30Minutes('最近 30 分钟', Duration(minutes: 30)),
  last2Hours('最近 2 小时', Duration(hours: 2)),
  today('今天', null),
  all('全部', null);

  const DiagTimeRange(this.label, this.duration);
  final String label;
  final Duration? duration;

  DateTime? cutoff([DateTime? now]) {
    final ref = now ?? DateTime.now();
    if (this == DiagTimeRange.all) return null;
    if (this == DiagTimeRange.today) {
      return DateTime(ref.year, ref.month, ref.day);
    }
    return ref.subtract(duration!);
  }
}

/// Privacy-tiered configuration for [DiagnosticsLog].
/// Metadata-only capture is enabled by default so intermittent audio failures
/// are immediately diagnosable without asking users to reproduce twice, while
/// secrets and transcript text are never stored unless explicitly opted in.
class DiagConfig {
  const DiagConfig({
    this.enabled = true,
    this.includeTextContent = false,
  });

  final bool enabled;
  final bool includeTextContent;

  DiagConfig copyWith({bool? enabled, bool? includeTextContent}) => DiagConfig(
    enabled: enabled ?? this.enabled,
    includeTextContent: includeTextContent ?? this.includeTextContent,
  );
}

class DiagEvent {
  const DiagEvent({
    required this.timestamp,
    required this.category,
    required this.name,
    this.durationMs,
    this.fields = const {},
  });

  final DateTime timestamp;
  final DiagCategory category;
  final String name;
  final int? durationMs;
  final Map<String, String> fields;

  Map<String, Object?> toJson() => {
    'ts': timestamp.toUtc().toIso8601String(),
    'cat': category.name,
    'name': name,
    if (durationMs != null) 'durMs': durationMs,
    if (fields.isNotEmpty) 'fields': fields,
  };

  static DiagEvent? fromJson(Map<String, Object?> map) {
    final rawTs = map['ts'];
    final rawCat = map['cat'];
    final rawName = map['name'];
    if (rawTs is! String || rawCat is! String || rawName is! String) {
      return null;
    }
    final ts = DateTime.tryParse(rawTs);
    if (ts == null) return null;
    final cat = DiagCategory.values.where((c) => c.name == rawCat).firstOrNull;
    if (cat == null) return null;
    final dur = (map['durMs'] as num?)?.toInt();
    final rawFields = map['fields'];
    final fields = <String, String>{};
    if (rawFields is Map) {
      for (final entry in rawFields.entries) {
        fields['${entry.key}'] = '${entry.value}';
      }
    }
    return DiagEvent(
      timestamp: ts,
      category: cat,
      name: rawName,
      durationMs: dur,
      fields: fields,
    );
  }
}

/// Thread-safe, privacy-redacted, crash-safe JSONL ring-buffer diagnostics log.
class DiagnosticsLog extends ChangeNotifier {
  DiagnosticsLog({this.maxEvents = 2000});

  static final DiagnosticsLog shared = DiagnosticsLog();

  static const _secretKeyFragments = [
    'key',
    'token',
    'secret',
    'auth',
    'password',
    'cookie',
    'bearer',
  ];
  static const _textKeys = {
    'text',
    'speech',
    'transcript',
    'prompt',
    'result',
    'partial',
    'rules',
    'system',
  };
  static const _maxFieldLen = 512;

  static final _bearerRe = RegExp(r'Bearer\s+[A-Za-z0-9._\-]+', caseSensitive: false);
  static final _skRe = RegExp(r'sk-[A-Za-z0-9_\-]{16,}');
  static final _emailRe = RegExp(r'[A-Za-z0-9._%+\-]+@[A-Za-z0-9.\-]+\.[A-Za-z]{2,}');
  static final _absPathRe = RegExp(
    '(/${'Users'}/[^\\s,;"]+|/${'Volumes'}/[^\\s,;"]+)',
  );

  final int maxEvents;
  final List<DiagEvent> _events = [];
  DiagConfig _config = const DiagConfig();
  File? _file;
  int _appendsSinceCompact = 0;
  Future<void> _ioChain = Future<void>.value();

  /// Waits for queued async log appends, compactions, or deletions to finish.
  Future<void> flush() => _ioChain;

  DiagConfig get config => _config;
  int get count => _events.length;
  List<DiagEvent> get events => List.unmodifiable(_events);

  /// Updates privacy/logging toggles. Disabling logging clears buffered events.
  void setConfig(DiagConfig next) {
    final disabled = _config.enabled && !next.enabled;
    _config = next;
    if (disabled) {
      clear();
      return;
    }
    notifyListeners();
  }

  /// Attaches a persistent JSONL file for O(1) crash-safe appends across
  /// app restarts and unexpected process deaths.
  Future<void> attachFile(File file) async {
    _file = file;
    try {
      await file.parent.create(recursive: true);
      if (await file.exists()) {
        final lines = await file.readAsLines();
        final loaded = <DiagEvent>[];
        for (final line in lines) {
          final trimmed = line.trim();
          if (trimmed.isEmpty) continue;
          try {
            final decoded = jsonDecode(trimmed);
            if (decoded is Map<String, Object?>) {
              final ev = DiagEvent.fromJson(decoded);
              if (ev != null) loaded.add(ev);
            }
          } catch (_) {
            // Skip any truncated trailing line after an abrupt crash.
          }
        }
        _events
          ..clear()
          ..addAll(
            loaded.length > maxEvents
                ? loaded.sublist(loaded.length - maxEvents)
                : loaded,
          );
        notifyListeners();
      }
    } catch (_) {}
  }

  /// Strips credentials and query parameters from URLs before logging/export.
  static String sanitizeUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri == null || !uri.hasScheme) return redactString(trimmed);
    return Uri(
      scheme: uri.scheme,
      host: uri.host,
      port: uri.hasPort ? uri.port : null,
      path: uri.path,
    ).toString();
  }

  /// Redacts obvious tokens, API keys, local machine paths, and emails.
  static String redactString(String raw) {
    var s = raw;
    s = s.replaceAll(_bearerRe, 'Bearer [REDACTED]');
    s = s.replaceAll(_skRe, '[REDACTED]');
    s = s.replaceAll(_emailRe, '[EMAIL]');
    s = s.replaceAll(_absPathRe, '[PATH]');
    if (s.length > _maxFieldLen) {
      s = '${s.substring(0, _maxFieldLen)}…';
    }
    return s;
  }

  static bool _isSecretKey(String key) =>
      _secretKeyFragments.any((f) => key.contains(f));

  /// Records a structured event, redacting secrets unconditionally and
  /// redacting text fields unless `includeTextContent` is explicitly enabled.
  void record(
    DiagCategory category,
    String name, {
    int? durationMs,
    Map<String, Object?> fields = const {},
    DateTime? timestamp,
  }) {
    if (!_config.enabled) return;
    final sanitized = <String, String>{};
    for (final entry in fields.entries) {
      final key = entry.key;
      final lower = key.toLowerCase();
      final val = entry.value?.toString() ?? '';
      if (_isSecretKey(lower)) {
        sanitized[key] = '[REDACTED]';
      } else if (_textKeys.contains(lower)) {
        sanitized[key] = _config.includeTextContent
            ? redactString(val)
            : '<redacted len=${val.length}>';
      } else if (lower.contains('url') || lower.contains('endpoint')) {
        sanitized[key] = sanitizeUrl(val);
      } else {
        sanitized[key] = redactString(val);
      }
    }

    final ev = DiagEvent(
      timestamp: (timestamp ?? DateTime.now()).toUtc(),
      category: category,
      name: name,
      durationMs: durationMs,
      fields: sanitized,
    );
    _events.add(ev);
    if (_events.length > maxEvents) {
      _events.removeRange(0, _events.length - maxEvents);
    }

    final f = _file;
    if (f != null) {
      final encoded = '${jsonEncode(ev.toJson())}\n';
      _appendsSinceCompact++;
      String? compactedSnapshot;
      if (_appendsSinceCompact >= 250 && _events.length >= maxEvents) {
        _appendsSinceCompact = 0;
        compactedSnapshot =
            '${_events.map((e) => jsonEncode(e.toJson())).join('\n')}\n';
      }
      _ioChain = _ioChain
          .then((_) async {
            if (compactedSnapshot != null) {
              await f.writeAsString(
                compactedSnapshot,
                mode: FileMode.write,
                flush: false,
              );
            } else {
              await f.writeAsString(
                encoded,
                mode: FileMode.append,
                flush: false,
              );
            }
          })
          .catchError((_) {});
    }
    notifyListeners();
  }

  /// Returns events within [range], oldest first.
  List<DiagEvent> filtered(DiagTimeRange range, {DateTime? now}) {
    final cut = range.cutoff(now);
    if (cut == null) return List.unmodifiable(_events);
    final cutUtc = cut.toUtc();
    return _events.where((e) => !e.timestamp.isBefore(cutUtc)).toList();
  }

  /// Clears both in-memory events and the attached persistent log file.
  void clear() {
    _events.clear();
    _appendsSinceCompact = 0;
    final f = _file;
    if (f != null) {
      _ioChain = _ioChain
          .then((_) async {
            if (await f.exists()) await f.delete();
          })
          .catchError((_) {});
    }
    notifyListeners();
  }

  /// Summarizes the latest `audio.window_stats` event for quick health display.
  ({String label, String detail, bool healthy}) latestAudioHealth() {
    for (var i = _events.length - 1; i >= 0; i--) {
      final ev = _events[i];
      if (ev.category == DiagCategory.audio && ev.name == 'window_stats') {
        final warn = ev.fields['warn'] ?? '';
        final p90 = ev.fields['p90SpeechDB'] ?? '?';
        final snr = ev.fields['estSNRDB'] ?? '?';
        final zeroPct = ev.fields['exactZeroPct'] ?? '0%';
        if (warn.contains('zeroGated')) {
          return (
            label: '检测到静音零帧',
            detail: '零帧占比 $zeroPct，系统可能屏蔽了麦克风输入',
            healthy: false,
          );
        }
        if (warn.contains('lowVolume')) {
          return (
            label: '音量偏低',
            detail: '人声电平 $p90 dBFS，信噪比 $snr dB',
            healthy: false,
          );
        }
        if (warn.contains('clipping')) {
          return (
            label: '出现爆音削波',
            detail: '请稍微远离麦克风或调低外放音量',
            healthy: false,
          );
        }
        if (warn.contains('lowSNR')) {
          return (
            label: '环境底噪较大',
            detail: '信噪比仅 $snr dB，识别准确度可能下降',
            healthy: false,
          );
        }
        return (
          label: '收音正常',
          detail: '人声电平 $p90 dBFS，信噪比 $snr dB',
          healthy: true,
        );
      }
    }
    return (
      label: '暂无收音数据',
      detail: '开始一次录音或会议后，这里会显示实时电平与健康状态',
      healthy: true,
    );
  }

  /// Renders a secret-free diagnostic report ready to copy or share.
  String exportReport({
    required String appVersion,
    required CallSettings settings,
    DiagTimeRange range = DiagTimeRange.all,
    DateTime? now,
  }) {
    final ts = (now ?? DateTime.now()).toUtc().toIso8601String();
    final rows = filtered(range, now: now);
    final buf = StringBuffer()
      ..writeln('# KotoTalk Diagnostics Report')
      ..writeln('generated_at: $ts')
      ..writeln('app_version: $appVersion')
      ..writeln('time_range: ${range.name}')
      ..writeln('include_text_content: ${_config.includeTextContent}')
      ..writeln('events_count: ${rows.length}')
      ..writeln()
      ..writeln('## Config Snapshot (Sanitized)')
      ..writeln('capture_mode: ${settings.captureMode.name}')
      ..writeln('speech_preset: ${settings.speechPreset}')
      ..writeln('speech_model: ${settings.speechModel}')
      ..writeln('speech_endpoint: ${sanitizeUrl(settings.speechBaseUrl)}')
      ..writeln('speech_key_set: ${settings.effectiveSpeechKey.isNotEmpty}')
      ..writeln('llm_preset: ${settings.llmPreset}')
      ..writeln('llm_model: ${settings.effectiveLlmModel}')
      ..writeln('llm_base_url: ${sanitizeUrl(settings.llmBaseUrl)}')
      ..writeln('translate: ${settings.translate}')
      ..writeln('my_language: ${settings.myLanguage}')
      ..writeln('their_language: ${settings.theirLanguage}')
      ..writeln('local_side: ${settings.localSide.isEmpty ? "none" : settings.localSide}')
      ..writeln('consent_speech: ${settings.consent}')
      ..writeln()
      ..writeln('## Events');
    for (final ev in rows) {
      final dur = ev.durationMs != null ? ' (${ev.durationMs}ms)' : '';
      final fieldsStr = ev.fields.entries
          .map((e) => '${e.key}=${e.value}')
          .join(' ');
      buf.writeln(
        '${ev.timestamp.toIso8601String()} [${ev.category.name}] ${ev.name}$dur'
        '${fieldsStr.isEmpty ? '' : ' $fieldsStr'}',
      );
    }
    return buf.toString();
  }

  /// Writes a timestamped report file under `<temp>/exports/` for sharing.
  Future<File> exportToFile({
    required String appVersion,
    required CallSettings settings,
    DiagTimeRange range = DiagTimeRange.all,
    Directory? directory,
    DateTime? now,
  }) async {
    await flush();
    final ref = (now ?? DateTime.now()).toUtc();
    Directory dir;
    if (directory != null) {
      dir = directory;
    } else {
      try {
        final cacheDir = await getTemporaryDirectory();
        dir = Directory(p.join(cacheDir.path, 'exports'));
      } on MissingPluginException {
        dir = Directory(p.join(Directory.systemTemp.path, 'exports'));
      } catch (_) {
        dir = Directory(p.join(Directory.systemTemp.path, 'exports'));
      }
    }
    await dir.create(recursive: true);
    final stamp = ref
        .toIso8601String()
        .replaceAll(':', '-')
        .replaceAll('.', '-');
    final file = File(p.join(dir.path, 'kototalk-diagnostics-$stamp.txt'));
    final report = exportReport(
      appVersion: appVersion,
      settings: settings,
      range: range,
      now: ref,
    );
    await file.writeAsString(report, flush: true);
    return file;
  }
}

/// Computes non-sensitive acoustic metrics over mono PCM16 LE samples (mirroring
/// Voxt's `DiagnosticsLog.analyzeRawAudio`) without storing any audio content.
Map<String, String> analyzePcm16Window(
  Uint8List pcm16le, {
  int sampleRate = 16000,
}) {
  final sampleCount = pcm16le.length ~/ 2;
  if (sampleCount <= 0 || sampleRate <= 0) return const {'samples': '0'};

  const minDb = -120.0;
  const zeroThreshold = 1e-4; // ~ -80 dBFS hard digital-zero floor
  const clipThreshold = 0.99;

  final frameSamples = max(sampleRate * 20 ~/ 1000, 1); // 20 ms frames
  final zeroFrameSamples = max(sampleRate ~/ 100, 1); // 10 ms subframes
  final bd = ByteData.sublistView(pcm16le);

  final frameDbs = <double>[];
  var totalSq = 0.0;
  var maxAbs = 0.0;
  var clipped = 0;
  var exactZeroCount = 0;
  var maxZeroRunFrames = 0;
  var curZeroRunFrames = 0;

  var subPeak = 0.0;
  var subCount = 0;
  var frameSq = 0.0;
  var fCount = 0;

  for (var i = 0; i < sampleCount; i++) {
    final s = bd.getInt16(i * 2, Endian.little) / 32768.0;
    final a = s.abs();
    totalSq += s * s;
    frameSq += s * s;
    if (a > maxAbs) maxAbs = a;
    if (a < zeroThreshold) exactZeroCount++;
    if (a >= clipThreshold) clipped++;
    if (a > subPeak) subPeak = a;

    fCount++;
    if (fCount == frameSamples) {
      final rms = sqrt(frameSq / fCount);
      frameDbs.add(rms > 0 ? max(20.0 * log(rms) / ln10, minDb) : minDb);
      frameSq = 0.0;
      fCount = 0;
    }

    subCount++;
    if (subCount == zeroFrameSamples) {
      if (subPeak < zeroThreshold) {
        curZeroRunFrames++;
        if (curZeroRunFrames > maxZeroRunFrames) {
          maxZeroRunFrames = curZeroRunFrames;
        }
      } else {
        curZeroRunFrames = 0;
      }
      subPeak = 0.0;
      subCount = 0;
    }
  }
  if (fCount > 0) {
    final rms = sqrt(frameSq / fCount);
    frameDbs.add(rms > 0 ? max(20.0 * log(rms) / ln10, minDb) : minDb);
  }
  if (frameDbs.isEmpty) frameDbs.add(minDb);

  final rms = sqrt(totalSq / sampleCount);
  final rmsDb = rms > 0 ? max(20.0 * log(rms) / ln10, minDb) : minDb;
  final peakDb = maxAbs > 0 ? max(20.0 * log(maxAbs) / ln10, minDb) : minDb;
  final exactZeroPct = exactZeroCount / sampleCount * 100.0;
  final maxZeroRunMs = maxZeroRunFrames * 10;

  final sorted = [...frameDbs]..sort();
  double pct(double q) {
    final idx = ((sorted.length - 1) * q).round().clamp(0, sorted.length - 1);
    return sorted[idx];
  }

  final p10 = pct(0.10);
  final p90 = pct(0.90);
  final snr = max(0.0, p90 - p10);
  final speechThresh = max(p10 + 6.0, -58.0);
  final silentFrames = frameDbs.where((d) => d < speechThresh).length;
  final silencePct = (silentFrames / frameDbs.length * 100.0).round();

  final warnings = <String>[];
  if (p90 < -46.0) warnings.add('lowVolume');
  if (p10 > -36.0) warnings.add('highNoiseFloor');
  if (snr < 10.0 && p90 > -55.0) warnings.add('lowSNR');
  if (clipped > 0) warnings.add('clipping');
  if ((maxZeroRunMs >= 180 && exactZeroPct >= 10.0) || maxZeroRunMs >= 300) {
    warnings.add('zeroGated');
  }

  return {
    'durMs': '${sampleCount * 1000 ~/ sampleRate}',
    'rmsDB': rmsDb.toStringAsFixed(1),
    'peakDB': peakDb.toStringAsFixed(1),
    'p10FloorDB': p10.toStringAsFixed(1),
    'p90SpeechDB': p90.toStringAsFixed(1),
    'estSNRDB': snr.toStringAsFixed(1),
    'silencePct': '$silencePct%',
    'clipped': '$clipped',
    'exactZeroPct': '${exactZeroPct.toStringAsFixed(1)}%',
    'maxZeroRunMs': '$maxZeroRunMs',
    if (warnings.isNotEmpty) 'warn': warnings.join(','),
  };
}
