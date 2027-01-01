// The transcript snapshot of one recording, shared by KotoTalk and
// companion meeting apps.

class MsRange {
  const MsRange({required this.s, required this.e}) : assert(s >= 0 && s < e);
  final int s, e;
  Map<String, Object?> toJson() => {'s': s, 'e': e};
  static MsRange? decode(Object? json) => switch (json) {
    {'s': final int s, 'e': final int e} when s >= 0 && s < e => MsRange(
      s: s,
      e: e,
    ),
    _ => null,
  };
}

enum GapReason {
  bluetooth,
  network,
  process,
  // ignore: constant_identifier_names
  device_missing,
  // 实时字幕: playback capture through Shizuku stopped.
  capture,
  // The ASR service refused the stream (key or balance).
  // ignore: constant_identifier_names
  asr_service,
  // 录音管理: the far end of a meeting was not heard; the recorder's own audio is
  // unaffected.
  // ignore: constant_identifier_names
  far_end,
}

enum GapKind {
  // Audio is on the phone and can be backfilled.
  // ignore: constant_identifier_names
  subtitle_pending,
  // Audio is still on the recorder or is missing.
  // ignore: constant_identifier_names
  audio_pending,
}

class SnapshotGap extends MsRange {
  const SnapshotGap({
    required super.s,
    required super.e,
    required this.kind,
    required this.reason,
    required this.recoverable,
  });
  final GapKind kind;
  final GapReason reason;
  // Whether the gap is still expected to be recovered.
  final bool recoverable;
  @override
  Map<String, Object?> toJson() => {
    ...super.toJson(),
    'kind': kind.name,
    'reason': reason.name,
    'recoverable': recoverable,
  };
  static SnapshotGap? decode(Object? json) {
    final range = MsRange.decode(json);
    if (range == null || json is! Map || json['recoverable'] is! bool) {
      return null;
    }
    final reason = GapReason.values.asNameMap()[json['reason']];
    return reason == null
        ? null
        : SnapshotGap(
            s: range.s,
            e: range.e,
            kind:
                GapKind.values.asNameMap()[json['kind']] ??
                (reason == GapReason.network
                    ? GapKind.subtitle_pending
                    : GapKind.audio_pending),
            reason: reason,
            recoverable: json['recoverable'],
          );
  }
}

enum SegmentOrigin {
  live,
  backfill,
  file,
  estimated,
  // Backfill overlapping live text, awaiting review.
  alternate,
}

class SnapshotSegment extends MsRange {
  const SnapshotSegment({
    required this.id,
    required super.s,
    required super.e,
    this.spk,
    required this.t,
    this.tr,
    required this.origin,
  });
  final String id, t;
  final String? spk, tr;
  final SegmentOrigin origin;
  @override
  Map<String, Object?> toJson() => {
    'id': id,
    ...super.toJson(),
    if (spk != null) 'spk': spk,
    't': t,
    if (tr != null) 'tr': tr,
    'origin': origin.name,
  };
  static SnapshotSegment? decode(Object? json) {
    final range = MsRange.decode(json);
    if (range == null ||
        json is! Map ||
        json['id'] is! String ||
        json['t'] is! String ||
        json['spk'] is! String? ||
        json['tr'] is! String?) {
      return null;
    }
    final origin = SegmentOrigin.values.asNameMap()[json['origin']];
    return origin == null
        ? null
        : SnapshotSegment(
            id: json['id'],
            s: range.s,
            e: range.e,
            spk: json['spk'],
            t: json['t'],
            tr: json['tr'],
            origin: origin,
          );
  }
}

class RecordingSnapshot {
  RecordingSnapshot({
    required this.recordingId,
    required this.version,
    required this.publishedAt,
    required this.durationMs,
    required this.durationEstimated,
    required this.sourceLanguage,
    this.targetLanguage,
    required this.asrProvider,
    this.asrModel,
    this.firmwareVersion,
    required List<MsRange> audioAvailable,
    required List<MsRange> asrProcessed,
    required List<SnapshotGap> gaps,
    required this.complete,
    required this.backfillPending,
    required this.estimatedTimes,
    required List<SnapshotSegment> segments,
  }) : audioAvailable = List.unmodifiable(audioAvailable),
       asrProcessed = List.unmodifiable(asrProcessed),
       gaps = List.unmodifiable(
         gaps.toList()..sort((a, b) => a.s.compareTo(b.s)),
       ),
       segments = List.unmodifiable(
         segments.toList()..sort((a, b) => a.s.compareTo(b.s)),
       );
  final String recordingId, publishedAt, sourceLanguage, asrProvider;
  final int version, durationMs;
  final bool durationEstimated;
  final String? targetLanguage, asrModel, firmwareVersion;
  final List<MsRange> audioAvailable, asrProcessed;
  final List<SnapshotGap> gaps;
  final List<SnapshotSegment> segments;
  final bool complete, backfillPending, estimatedTimes;
  late final _alternates = segments
      .where((s) => s.origin == SegmentOrigin.alternate)
      .toList();

  List<SnapshotSegment> get mainSegments => [
    for (final segment in segments)
      if (segment.origin != SegmentOrigin.alternate) segment,
  ];

  List<SnapshotSegment> alternatesFor(SnapshotSegment live) => [
    for (final segment in _alternates)
      if (segment.s < live.e && live.s < segment.e) segment,
  ];

  List<SnapshotSegment> get orphanAlternates {
    final main = mainSegments;
    return [
      for (final segment in _alternates)
        if (!main.any((s) => segment.s < s.e && s.s < segment.e)) segment,
    ];
  }

  bool get hasText {
    final main = mainSegments;
    return (main.isEmpty ? segments : main).any((s) => s.t.trim().isNotEmpty);
  }

  /// Gaps are in the recorder's audio; the far end of a call (`far:` rows) is heard apart
  /// from it and is never provisional because of them.
  bool isProvisional(SnapshotSegment seg) => !seg.id.startsWith('far:') && gaps.any(
    (gap) =>
        gap.kind == GapKind.subtitle_pending && seg.s < gap.e && gap.s < seg.e,
  );

  Map<String, Object?> toJson() => {
    'recordingId': recordingId,
    'version': version,
    'publishedAt': publishedAt,
    'durationMs': durationMs,
    'durationEstimated': durationEstimated,
    'sourceLanguage': sourceLanguage,
    if (targetLanguage != null) 'targetLanguage': targetLanguage,
    'asrProvider': asrProvider,
    if (asrModel != null) 'asrModel': asrModel,
    if (firmwareVersion != null) 'firmwareVersion': firmwareVersion,
    'audioAvailable': [for (final r in audioAvailable) r.toJson()],
    'asrProcessed': [for (final r in asrProcessed) r.toJson()],
    'gaps': [for (final g in gaps) g.toJson()],
    'complete': complete,
    'backfillPending': backfillPending,
    'estimatedTimes': estimatedTimes,
    'segments': [for (final s in segments) s.toJson()],
  };

  static RecordingSnapshot? decode(Object? json) {
    if (json is! Map ||
        json['recordingId'] is! String ||
        json['version'] is! int ||
        json['version'] < 1 ||
        json['durationMs'] is! int ||
        json['durationMs'] < 0 ||
        json['durationEstimated'] is! bool? ||
        json['publishedAt'] is! String ||
        json['sourceLanguage'] is! String ||
        json['asrProvider'] is! String ||
        json['targetLanguage'] is! String? ||
        json['asrModel'] is! String? ||
        json['firmwareVersion'] is! String? ||
        json['complete'] is! bool ||
        json['backfillPending'] is! bool ||
        json['estimatedTimes'] is! bool) {
      return null;
    }
    final published = DateTime.tryParse(json['publishedAt']);
    if (published == null || !published.isUtc) return null;
    List<T>? list<T>(String key, T? Function(Object?) decode) {
      final raw = json[key];
      if (raw is! List) return null;
      final result = <T>[];
      for (final item in raw) {
        final value = decode(item);
        if (value == null) return null;
        result.add(value);
      }
      return result;
    }

    final audio = list('audioAvailable', MsRange.decode),
        processed = list('asrProcessed', MsRange.decode),
        gaps = list('gaps', SnapshotGap.decode),
        segments = list('segments', SnapshotSegment.decode);
    if (audio == null ||
        processed == null ||
        gaps == null ||
        segments == null) {
      return null;
    }
    return RecordingSnapshot(
      recordingId: json['recordingId'],
      version: json['version'],
      publishedAt: published.toIso8601String(),
      durationMs: json['durationMs'],
      durationEstimated: json['durationEstimated'] ?? false,
      sourceLanguage: json['sourceLanguage'],
      targetLanguage: json['targetLanguage'],
      asrProvider: json['asrProvider'],
      asrModel: json['asrModel'],
      firmwareVersion: json['firmwareVersion'],
      audioAvailable: audio,
      asrProcessed: processed,
      gaps: gaps,
      complete: json['complete'],
      backfillPending: json['backfillPending'],
      estimatedTimes: json['estimatedTimes'],
      segments: segments,
    );
  }
}

Map<String, String> snapshotSpeakerLabels(RecordingSnapshot s) {
  final speakers = <String>{};
  final sources = <String>{};
  // The far end of a call (source `far`) is its own party.
  final far = <String>[];
  for (final segment in s.segments) {
    final speaker = segment.spk;
    if (speaker == null || speaker.isEmpty) continue;
    if (speaker.startsWith('far:')) {
      if (!far.contains(speaker)) far.add(speaker);
      continue;
    }
    if (!speakers.add(speaker)) continue;
    final separator = speaker.lastIndexOf(':');
    sources.add(separator < 0 ? '' : speaker.substring(0, separator));
  }
  final label = sources.length > 1
      ? '说话人未确认'
      : far.isEmpty
      ? '说话人'
      : '现场';
  return {
    for (final (i, speaker) in speakers.indexed) speaker: '$label ${i + 1}',
    for (final (i, speaker) in far.indexed) speaker: '对方 ${i + 1}',
  };
}

/// Audio the phone could not store: audio_pending + process + not
/// recoverable (needsReview gaps are subtitle_pending).
bool isUnsavedAudio(SnapshotGap g) =>
    g.kind == GapKind.audio_pending &&
    g.reason == GapReason.process &&
    !g.recoverable;

/// A subtitle gap the live text disputes (needsReview).
bool isDisputedGap(SnapshotGap g) =>
    g.kind == GapKind.subtitle_pending &&
    g.reason == GapReason.process &&
    !g.recoverable;

/// The label a gap carries on the live page and in every copy and export,
/// or null when the gap is too short to show.
String? gapLabel(SnapshotGap g, {required bool backfillOff}) {
  final shown =
      isUnsavedAudio(g) ||
      isDisputedGap(g) ||
      (g.reason == GapReason.bluetooth && g.recoverable) ||
      g.e - g.s >= 2000 ||
      backfillOff && g.kind == GapKind.subtitle_pending;
  if (!shown) return null;
  return isUnsavedAudio(g)
      ? '音频未保存'
      : g.reason == GapReason.device_missing
      ? '缺失'
      : g.reason == GapReason.capture
      ? '采集中断'
      : g.reason == GapReason.far_end
      ? '对方的声音中断'
      : g.reason == GapReason.asr_service
      ? '转写停止'
      // 实时字幕: the ASR service stayed unreachable; nothing kept the audio.
      // The recorder's network gaps are always recoverable.
      : g.reason == GapReason.network &&
            g.kind == GapKind.audio_pending &&
            !g.recoverable
      ? '网络中断'
      : isDisputedGap(g)
      ? '待核对'
      // A BLE dropout and a frame awaiting re-check look the same in the
      // snapshot; both are fetched from the recorder.
      : g.kind != GapKind.subtitle_pending
      ? '音频还在录音豆上'
      : backfillOff
      ? '未补转写'
      : '待补转写';
}
