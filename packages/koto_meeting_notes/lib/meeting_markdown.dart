// Renders one recording as a self-contained Markdown file (and the Notion
// page body). Format: docs/meeting-markdown.md.
import 'recording_snapshot.dart';
import 'summary_model.dart';

/// Changes whenever the file layout changes in a way a parser would notice.
const meetingMarkdownFormat = 'koto-meeting/1';

enum SummaryStatus {
  done,
  stale,
  pending,
  running,
  failed,
  notConfigured,
  needsConsent,
  off,
  noText,
  // No summary was ever generated (e.g. recorded before auto-summary).
  none,
}

class MeetingDocument {
  const MeetingDocument({
    required this.snapshot,
    required this.title,
    this.startedAt,
    this.summary,
    required this.summaryStatus,
    this.summaryError,
    this.speakerNames = const {},
    this.backfillOff = false,
    required this.appVersion,
    this.audioFileName,
    required this.exportedAt,
    this.source,
  });

  /// The transcript; [RecordingSnapshot.recordingId] is the stable id.
  final RecordingSnapshot snapshot;
  final String title;

  /// Local wall time of the recording start.
  final DateTime? startedAt;
  final RecordingSummary? summary;
  final SummaryStatus summaryStatus;

  /// Human-readable reason when [summaryStatus] is failed or notConfigured.
  final String? summaryError;

  /// Speaker id -> display name; falls back to [snapshotSpeakerLabels].
  final Map<String, String> speakerNames;
  final bool backfillOff;
  final String appVersion;

  /// Basename of the audio file exported next to the Markdown file.
  final String? audioFileName;

  /// UTC time of the export.
  final DateTime exportedAt;

  /// Where the audio came from: "recorder" or "playback-capture" (实时字幕).
  /// Null leaves the key out, which readers take as "recorder".
  final String? source;
}

/// Offset from the recording start as hh:mm:ss.
String formatTimestamp(int ms) {
  final s = ms ~/ 1000;
  String pad(int n) => n.toString().padLeft(2, '0');
  return '${pad(s ~/ 3600)}:${pad(s ~/ 60 % 60)}:${pad(s % 60)}';
}

String renderMeetingMarkdown(MeetingDocument doc, {bool notion = false}) {
  final title = doc.title.trim().isEmpty
      ? '录音 ${doc.snapshot.recordingId}'
      : doc.title;
  final audio = doc.audioFileName;
  return '${[
    if (!notion) ...[_frontMatter(doc), _readerNote],
    if (!notion) '# ${_text(title)}',
    '## 总结',
    ..._summary(doc),
    '## 转写',
    ..._transcript(doc),
    if (audio != null) ...['## 音频', '[${_text(audio)}](./${_url(audio)})'],
  ].join('\n\n')}\n';
}

String meetingMarkdownFileName(MeetingDocument doc) {
  final start = doc.startedAt;
  final prefix = start == null
      ? _fileSafe(doc.snapshot.recordingId, '-')
      : '${_date(start)} ${_pad(start.hour)}${_pad(start.minute)}';
  final title = _fileSafe(doc.title, '');
  final runes = (title.isEmpty ? prefix : '$prefix $title').runes;
  var base = String.fromCharCodes(runes.take(80));
  base = base.replaceFirst(RegExp(r'[ .]+$'), '');
  return '${base.isEmpty ? 'meeting' : base}.md';
}

const _readerNote =
    '''<!--
$meetingMarkdownFormat 会议记录。时间均为距录音开始的偏移（时:分:秒）。
“（暂定）”标记断线前识别的文字，可能不完整。
“待核对补转写”是同一时段的第二次识别结果，不是另外的发言，不要重复计入。
斜体的缺口行表示该时段没有转写。“译：”是参考译文，与原文不一致时以原文为准。
正文中的反斜杠是 Markdown 转义符，不属于原文。
-->''';

String _frontMatter(MeetingDocument doc) {
  final snap = doc.snapshot, summary = doc.summary, start = doc.startedAt;
  final lines = <String>['---'];
  void field(String key, Object? value) => lines.add('$key: ${_yaml(value)}');
  field('format', meetingMarkdownFormat);
  field('recording_id', snap.recordingId);
  field('title', doc.title);
  field('started_at', start == null ? null : _iso(start));
  field(
    'ended_at',
    start == null
        ? null
        : _iso(start.add(Duration(milliseconds: snap.durationMs))),
  );
  field('duration_ms', snap.durationMs);
  field('duration_estimated', snap.durationEstimated);
  field('source_language', snap.sourceLanguage);
  field('target_language', snap.targetLanguage);
  field('asr_provider', snap.asrProvider);
  field('asr_model', snap.asrModel);
  field('firmware_version', snap.firmwareVersion);
  field('snapshot_version', snap.version);
  field('published_at', _validPublishedAt(snap.publishedAt));
  field('complete', snap.complete);
  field('backfill_pending', snap.backfillPending);
  field('estimated_times', snap.estimatedTimes);
  if (snap.gaps.isEmpty) {
    lines.add('gaps: []');
  } else {
    lines.add('gaps:');
    for (final gap in snap.gaps) {
      final values = <String, Object?>{
        'start_ms': gap.s,
        'end_ms': gap.e,
        'start': formatTimestamp(gap.s),
        'end': formatTimestamp(gap.e),
        'kind': gap.kind.name,
        'reason': gap.reason.name,
        'recoverable': gap.recoverable,
        'label': gapLabel(gap, backfillOff: doc.backfillOff),
      };
      for (final (i, MapEntry(:key, :value)) in values.entries.indexed) {
        lines.add('${i == 0 ? '  - ' : '    '}$key: ${_yaml(value)}');
      }
    }
  }
  field(
    'summary_status',
    doc.summaryStatus.name.replaceAllMapped(
      RegExp('[A-Z]'),
      (m) => '_${m[0]!.toLowerCase()}',
    ),
  );
  field('summary_model', summary?.model);
  field('summary_language', summary?.language);
  field('summary_snapshot_version', summary?.snapshotVersion);
  field('summary_generated_at', summary?.generatedAt);
  field('app_version', doc.appVersion);
  field('exported_at', doc.exportedAt.toUtc().toIso8601String());
  field('audio_file', doc.audioFileName);
  if (doc.source case final source?) field('source', source);
  lines.add('---');
  return lines.join('\n');
}

/// Drops empty or invalid epoch-0 (`1970-01-01`) timestamps on legacy takes.
String? _validPublishedAt(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return null;
  final parsed = DateTime.tryParse(trimmed);
  if (parsed == null || parsed.millisecondsSinceEpoch <= 0) return null;
  return trimmed;
}

List<String> _summary(MeetingDocument doc) {
  final summary = doc.summary, status = doc.summaryStatus;
  final error = doc.summaryError?.trim();
  String withError(String base) =>
      error == null || error.isEmpty ? base : '$base：${_text(error)}';
  if (summary == null ||
      (status != SummaryStatus.done && status != SummaryStatus.stale)) {
    return [
      switch (status) {
        SummaryStatus.done || SummaryStatus.stale => '暂无总结',
        SummaryStatus.pending || SummaryStatus.running => '总结生成中',
        SummaryStatus.failed => withError('总结生成失败'),
        SummaryStatus.notConfigured => withError('未配置总结模型'),
        SummaryStatus.needsConsent => '未同意发送转写文本',
        SummaryStatus.off => '已关闭自动总结',
        SummaryStatus.noText => '没有可总结的转写文本',
        SummaryStatus.none => '尚未生成总结',
      },
    ];
  }
  final current = doc.snapshot.version;
  final blocks = [
    if (status == SummaryStatus.stale)
      '此总结基于较早的转写版本 v${summary.snapshotVersion}，当前转写为 v$current，可能与下方转写不一致。',
    if (!summary.complete ||
        summary.gaps.isNotEmpty ||
        (status == SummaryStatus.done && !doc.snapshot.complete))
      '此总结依据的转写不完整，缺口期间的内容未计入。',
  ];
  if (summary.isEmpty) return [...blocks, '总结没有条目。'];
  void section(String heading, List<String> items) {
    if (items.isNotEmpty) blocks.addAll(['### $heading', items.join('\n')]);
  }

  String item(SummaryItem i) => '- ${_text(i.text)}${_cites(i.atMs)}';
  section('要点', summary.keyPoints.map(item).toList());
  section('决定', summary.decisions.map(item).toList());
  section('待办', [
    for (final a in summary.actions)
      '- [ ] ${_text(a.task)}${_actionMeta(a)}${_cites(a.atMs)}',
  ]);
  section('未决问题', summary.openQuestions.map(item).toList());
  return blocks;
}

String _actionMeta(SummaryAction a) {
  final parts = [
    if (a.owner case final owner? when owner.trim().isNotEmpty)
      '负责人：${_text(owner)}',
    if (a.due case final due? when due.trim().isNotEmpty) '期限：${_text(due)}',
  ];
  return parts.isEmpty ? '' : '（${parts.join('，')}）';
}

String _cites(List<int> atMs) =>
    atMs.isEmpty ? '' : ' (${atMs.map(formatTimestamp).join(', ')})';

List<String> _transcript(MeetingDocument doc) {
  final snap = doc.snapshot;
  final labels = snapshotSpeakerLabels(snap);
  final main = snap.mainSegments, orphans = snap.orphanAlternates;
  final blocks = <String>[
    if (snap.estimatedTimes ||
        snap.segments.any((s) => s.origin == SegmentOrigin.estimated))
      '以下时间为估算值，不是精确时间。',
    if (main.isEmpty && orphans.isEmpty) '没有转写文本。',
  ];
  var gap = 0, orphan = 0;
  // Gaps and orphan alternates starting at or before [start] (all when null).
  void unnumberedThrough(int? start) {
    while (gap < snap.gaps.length || orphan < orphans.length) {
      final nextGap = gap < snap.gaps.length ? snap.gaps[gap] : null;
      final nextOrphan = orphan < orphans.length ? orphans[orphan] : null;
      if (nextGap != null &&
          (nextOrphan == null || nextGap.s <= nextOrphan.s)) {
        if (start != null && nextGap.s > start) break;
        final label = gapLabel(nextGap, backfillOff: doc.backfillOff);
        if (label != null) {
          blocks.add(
            '*${formatTimestamp(nextGap.s)}–${formatTimestamp(nextGap.e)} $label*',
          );
        }
        gap++;
      } else if (nextOrphan != null) {
        if (start != null && nextOrphan.s > start) break;
        blocks.add(
          '*${formatTimestamp(nextOrphan.s)} 待核对补转写：${_alternate(nextOrphan)}*',
        );
        orphan++;
      }
    }
  }

  for (final seg in main) {
    unnumberedThrough(seg.s);
    final spk = seg.spk, name = doc.speakerNames[spk]?.trim();
    final label = name == null || name.isEmpty ? labels[spk] : name;
    final head =
        '**${formatTimestamp(seg.s)}${label == null ? '' : ' ${_text(label)}'}**'
        '${snap.isProvisional(seg) ? ' （暂定）' : ''}';
    final text = _text(seg.t), tr = _text(seg.tr ?? '');
    blocks.add(text.isEmpty ? head : '$head\n$text');
    if (tr.isNotEmpty) blocks.add('> 译：$tr');
    if (seg.origin == SegmentOrigin.live) {
      for (final alternate in snap.alternatesFor(seg)) {
        blocks.add('> 待核对补转写：${_alternate(alternate)}');
      }
    }
  }
  unnumberedThrough(null);
  return blocks;
}

String _alternate(SnapshotSegment s) {
  final tr = _text(s.tr ?? '');
  return '${_text(s.t)}${tr.isEmpty ? '' : '（译：$tr）'}';
}

/// One line of inline text that cannot open a block or inline structure.
String _text(String raw) {
  var s = raw
      .replaceAll(RegExp(r'[\r\n\v\f\u0085\u2028\u2029\t]'), ' ')
      .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '')
      .replaceAll(RegExp(' {2,}'), ' ')
      .trim();
  s = s
      .replaceAllMapped(RegExp(r'[\\`*_\[\]<|~$]'), (m) => '\\${m[0]}')
      .replaceAll(RegExp('&(?=#?[A-Za-z0-9]+;)'), r'\&')
      // ATX closing sequence ("议题 #").
      .replaceFirstMapped(RegExp(r' (#+)$'), (m) => ' \\${m[1]}')
      // Ordered list marker ("1. ", "2) ").
      .replaceFirstMapped(
        RegExp(r'^(\d{1,9})([.)])'),
        (m) => '${m[1]}\\${m[2]}',
      )
      // Heading, quote, bullet, thematic break, setext underline.
      .replaceFirstMapped(RegExp(r'^[#>\-+=]'), (m) => '\\${m[0]}');
  return s;
}

String _url(String name) =>
    Uri.encodeComponent(name).replaceAll('(', '%28').replaceAll(')', '%29');

String _fileSafe(String raw, String replacement) => raw
    .replaceAll(RegExp(r'[/\\:*?"<>|]'), replacement)
    .replaceAll(
      RegExp(r'[\x00-\x1f\x7f-\x9f\u200e\u200f\u202a-\u202e\u2066-\u2069]'),
      ' ',
    )
    .replaceAll(RegExp(r'\s+'), ' ')
    .trim();

String _yaml(Object? value) => switch (value) {
  null => 'null',
  bool() || int() => '$value',
  final String s => _quote(s),
  _ => throw ArgumentError.value(value),
};

/// YAML double-quoted scalar using only JSON-compatible escapes.
String _quote(String s) {
  final out = StringBuffer('"');
  for (final r in s.runes) {
    switch (r) {
      case 0x22:
        out.write(r'\"');
      case 0x5c:
        out.write(r'\\');
      case 0x0a:
        out.write(r'\n');
      case 0x0d:
        out.write(r'\r');
      case 0x09:
        out.write(r'\t');
      case < 0x20 || >= 0x7f && <= 0x9f || 0x2028 || 0x2029 || 0xfeff:
        out.write('\\u${r.toRadixString(16).padLeft(4, '0')}');
      case >= 0xd800 && <= 0xdfff: // Unpaired surrogate.
        out.write(r'\ufffd');
      default:
        out.writeCharCode(r);
    }
  }
  out.write('"');
  return out.toString();
}

String _pad(int n, [int width = 2]) => n.toString().padLeft(width, '0');

String _date(DateTime t) =>
    '${_pad(t.year, 4)}-${_pad(t.month)}-${_pad(t.day)}';

/// ISO-8601 with an explicit UTC offset, e.g. 2026-12-06T17:30:00+08:00.
String _iso(DateTime t) {
  final offset = t.isUtc ? Duration.zero : t.timeZoneOffset;
  final minutes = offset.inMinutes.abs();
  final ms = t.millisecond == 0 ? '' : '.${_pad(t.millisecond, 3)}';
  return '${_date(t)}T${_pad(t.hour)}:${_pad(t.minute)}:${_pad(t.second)}$ms'
      '${offset.isNegative ? '-' : '+'}${_pad(minutes ~/ 60)}:${_pad(minutes % 60)}';
}
