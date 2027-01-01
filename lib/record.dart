import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:path/path.dart' as p;
import 'package:koto_meeting_notes/meeting_markdown.dart';
import 'package:koto_meeting_notes/recording_snapshot.dart';
import 'package:koto_meeting_notes/summary_mindmap.dart';
import 'package:koto_meeting_notes/summary_model.dart';
import 'package:koto_soniox/soniox_stt_stream.dart'
    show sonioxRealtimeModel;
import 'package:koto_meeting_notes/tags.dart';

import 'agent.dart';
import 'cost.dart';
import 'languages.dart';

/// Shown in the export's app_version.
const appVersion =
    '0.6.2 (${String.fromEnvironment('GIT_COMMIT', defaultValue: 'dev')})';

/// One sentence of the call.
class Line {
  Line(this.who, this.key, this.atMs, {this.endMs = 0});
  Who who;
  final String key;
  int atMs, endMs;

  /// What was said, and its translation: into the user's language for the
  /// other side, into theirs for the user.
  String text = '', translation = '';

  /// The language it was said in, as recognized.
  String language = '';

  /// Diarized speaker id from Soniox in single-mic sessions (e.g. `'1'`, `'2'`).
  /// Empty in dual-channel call sessions where [who] identifies `我` vs `对方`.
  String speaker = '';

  /// Stable grouping key for consecutive lines spoken by the same person.
  String get speakerKey => speaker.isNotEmpty
      ? 'spk:$speaker'
      : (who == Who.me ? 'me' : 'them');

  /// Display name matching [speakerKey].
  String get speakerLabel => speaker.isNotEmpty
      ? '说话人 $speaker'
      : (who == Who.me ? '我' : '对方');

  /// Recognition will not change it any more.
  bool done = false;

  /// The user's line went into the call; the other side's was read to the
  /// user.
  bool spoken = false;

  /// Why the user's line did not go into the call, in the user's words.
  String? note;

  /// A suggestion of the agent the user confirmed.
  bool fromAgent = false;

  /// The user's private request to the agent, typed or spoken while
  /// holding the microphone; never said in the call.
  bool toAgent = false;

  /// Its meaning in the user's language is still on its way (an edited
  /// suggestion); not kept.
  bool glossing = false;

  Map<String, Object?> toJson() => {
    'who': who.name,
    'key': key,
    'at': atMs,
    'end': endMs,
    't': text,
    'tr': translation,
    'lang': language,
    if (speaker.isNotEmpty) 'spk': speaker,
    'spoken': spoken,
    'note': ?note,
    if (fromAgent) 'agent': true,
    if (toAgent) 'ask': true,
  };

  static Line fromJson(Map<String, dynamic> j) =>
      Line(
          j['who'] == 'me' ? Who.me : Who.them,
          '${j['key']}',
          (j['at'] as num?)?.toInt() ?? 0,
          endMs: (j['end'] as num?)?.toInt() ?? 0,
        )
        ..text = '${j['t'] ?? ''}'
        ..translation = '${j['tr'] ?? ''}'
        ..language = '${j['lang'] ?? ''}'
        ..speaker = '${j['spk'] ?? ''}'.trim()
        ..done = true
        ..spoken = j['spoken'] == true
        ..note = j['note'] as String?
        ..fromAgent = j['agent'] == true
        ..toAgent = j['ask'] == true;
}

/// Minutes of a call; each item points at the start times of the lines it
/// rests on.
class Minutes {
  const Minutes({
    required this.model,
    required this.language,
    required this.generatedAt,
    this.keyPoints = const [],
    this.decisions = const [],
    this.actions = const [],
    this.openQuestions = const [],
    this.suggestedQuestions = const [],
  });
  final String model, language;
  final DateTime generatedAt;
  final List<SummaryItem> keyPoints, decisions, openQuestions;
  final List<SummaryAction> actions;
  final List<String> suggestedQuestions;

  bool get isEmpty =>
      keyPoints.isEmpty &&
      decisions.isEmpty &&
      actions.isEmpty &&
      openQuestions.isEmpty;

  Map<String, Object?> toJson() => {
    'model': model,
    'language': language,
    'generatedAt': generatedAt.toUtc().toIso8601String(),
    'keyPoints': [for (final i in keyPoints) i.toJson()],
    'decisions': [for (final i in decisions) i.toJson()],
    'actions': [for (final a in actions) a.toJson()],
    'openQuestions': [for (final i in openQuestions) i.toJson()],
    if (suggestedQuestions.isNotEmpty) 'suggestedQuestions': suggestedQuestions,
  };

  static Minutes fromJson(Map<String, dynamic> j) {
    List<int> at(Map m) => [
      for (final n in (m['atMs'] as List? ?? const []).whereType<num>())
        if (n >= 0) n.toInt(),
    ];
    List<SummaryItem> items(String k) => [
      for (final m in (j[k] as List? ?? const []).whereType<Map>())
        if (at(m).isNotEmpty) SummaryItem(text: '${m['text']}', atMs: at(m)),
    ];
    return Minutes(
      model: '${j['model'] ?? ''}',
      language: '${j['language'] ?? ''}',
      generatedAt:
          DateTime.tryParse('${j['generatedAt']}') ?? DateTime.utc(1970),
      keyPoints: items('keyPoints'),
      decisions: items('decisions'),
      openQuestions: items('openQuestions'),
      suggestedQuestions: [
        for (final q in (j['suggestedQuestions'] as List? ?? const []))
          if ('$q'.trim().isNotEmpty) '$q'.trim(),
      ],
      actions: [
        for (final m in (j['actions'] as List? ?? const []).whereType<Map>())
          if (at(m).isNotEmpty)
            SummaryAction(
              task: '${m['task']}',
              owner: m['owner'] as String?,
              due: m['due'] as String?,
              atMs: at(m),
            ),
      ],
    );
  }
}

/// One finished call.
class CallRecord {
  CallRecord({
    required this.id,
    required this.startedAt,
    required this.durationMs,
    required this.theirLanguage,
    required this.myLanguage,
    required this.lines,
    required this.cost,
    this.stopReason,
    this.minutes,
    this.minutesError,
    this.unremembered = false,
    this.parts = const [],
    this.translated = true,
    this.agentLog = const [],
    List<String> tags = const [],
  }) : tags = List<String>.from(VoiceTagPolicy.normalizeTags(tags));
  final String id;
  final DateTime startedAt;
  final int durationMs;
  final String theirLanguage, myLanguage;
  final List<Line> lines;
  final CostMeter cost;

  /// Why the call stopped by itself; null when the user stopped it.
  final String? stopReason;

  /// Memory was off during the call: the assistant does not look it up
  /// later.
  final bool unremembered;

  /// Which parts were on (settings' part names), from each call time on.
  final List<({int atMs, List<String> on})> parts;

  /// Translated, or only transcribed (只转写).
  final bool translated;

  /// What the agent did in the call, and what the user did with it.
  final List<AgentEvent> agentLog;
  List<String> tags;
  Minutes? minutes;

  /// Why there are no minutes, in the user's words; null while none were
  /// tried.
  String? minutesError;

  /// What the call was about: the minutes' first key point, else the
  /// other side's first words in the user's language.
  String get title {
    final sorted = [...lines]..sort((a, b) => a.atMs.compareTo(b.atMs));
    String mine(Line l) => l.who == Who.them ? l.translation : l.text;
    // Not the user's notes to the agent: the title goes into the export.
    final said = [
      ...sorted.where((l) => l.who == Who.them),
      ...sorted.where((l) => !l.toAgent),
    ].map((l) => mine(l).trim().isEmpty ? l.text : mine(l));
    final t =
        (minutes?.keyPoints.firstOrNull?.text ??
                said.where((t) => t.trim().isNotEmpty).firstOrNull)
            ?.trim();
    if (t == null) return '没有人说话的通话';
    final runes = t.runes.toList();
    return runes.length <= 28 ? t : '${String.fromCharCodes(runes.take(27))}…';
  }

  String get languages => translated
      ? theirLanguage == autoLanguage
            ? '自动识别 → ${languageName(myLanguage)}'
            : '${languageName(theirLanguage)} ⇄ ${languageName(myLanguage)}'
      : theirLanguage == autoLanguage
      ? '只转写（自动识别）'
      : theirLanguage == myLanguage
      ? '只转写，${languageName(myLanguage)}'
      : '只转写，${languageName(theirLanguage)}和${languageName(myLanguage)}';

  Map<String, Object?> toJson() => {
    'id': id,
    'startedAt': startedAt.toIso8601String(),
    'durationMs': durationMs,
    'their': theirLanguage,
    'mine': myLanguage,
    'lines': [for (final l in lines) l.toJson()],
    'cost': cost.toJson(),
    'stopReason': ?stopReason,
    'minutes': ?minutes?.toJson(),
    'minutesError': ?minutesError,
    if (unremembered) 'noMemory': true,
    if (!translated) 'translated': false,
    if (parts.isNotEmpty)
      'parts': [
        for (final p in parts) {'at': p.atMs, 'on': p.on},
      ],
    if (agentLog.isNotEmpty) 'agent': [for (final e in agentLog) e.toJson()],
    if (tags.isNotEmpty) 'tags': VoiceTagPolicy.normalizeTags(tags),
  };

  static CallRecord fromJson(Map<String, dynamic> j) => CallRecord(
    id: '${j['id']}',
    startedAt: DateTime.parse('${j['startedAt']}'),
    durationMs: (j['durationMs'] as num?)?.toInt() ?? 0,
    theirLanguage: '${j['their'] ?? 'ja'}',
    myLanguage: '${j['mine'] ?? 'zh'}',
    lines: [
      for (final l
          in (j['lines'] as List? ?? const [])
              .whereType<Map<String, dynamic>>())
        Line.fromJson(l),
    ],
    cost: CostMeter.fromJson(
      (j['cost'] as Map?)?.cast<String, dynamic>() ?? const {},
    ),
    stopReason: j['stopReason'] as String?,
    minutes: j['minutes'] is Map
        ? Minutes.fromJson((j['minutes'] as Map).cast<String, dynamic>())
        : null,
    minutesError: j['minutesError'] as String?,
    unremembered: j['noMemory'] == true,
    translated: j['translated'] != false,
    agentLog: [
      for (final e in (j['agent'] as List? ?? const []).whereType<Map>())
        ?AgentEvent.fromJson(e.cast<String, dynamic>()),
    ],
    parts: [
      for (final p in (j['parts'] as List? ?? const []).whereType<Map>())
        (
          atMs: (p['at'] as num?)?.toInt() ?? 0,
          on: [for (final o in (p['on'] as List? ?? const [])) '$o'],
        ),
    ],
    tags: [
      for (final t in (j['tags'] as List? ?? const []))
        if (t is String) t,
    ],
  );
}

/// Finished calls, one JSON file each, in the app's own storage (per
/// profile: the work profile's copy of the app keeps its own).
class CallStore {
  CallStore(this.dir);
  final Directory dir;

  File _file(String id) => File(p.join(dir.path, '$id.json'));

  /// Calls deleted while the app runs. A save still under way for one,
  /// such as the minutes of a call that just ended, must not bring it back.
  final _deleted = <String>{};

  Future<void> save(CallRecord r) async {
    if (_deleted.contains(r.id)) return;
    await dir.create(recursive: true);
    final tmp = File('${_file(r.id).path}.tmp');
    try {
      await tmp.writeAsString(jsonEncode(r.toJson()), flush: true);
      await tmp.rename(_file(r.id).path);
    } on FileSystemException {
      // The delete took the half-written file away: nothing to keep.
      if (_deleted.contains(r.id)) return;
      rethrow;
    }
    // Deleted while it was being written.
    if (_deleted.contains(r.id)) await delete(r.id);
  }

  /// Newest first; unreadable files are skipped.
  Future<List<CallRecord>> list() async {
    if (!await dir.exists()) return [];
    final out = <CallRecord>[];
    await for (final f in dir.list()) {
      if (f is! File || !f.path.endsWith('.json')) continue;
      try {
        out.add(
          CallRecord.fromJson(
            jsonDecode(await f.readAsString()) as Map<String, dynamic>,
          ),
        );
      } catch (_) {}
    }
    return out..sort((a, b) => b.startedAt.compareTo(a.startedAt));
  }

  /// Removes the call's file, and a half-written one; a call keeps nothing
  /// else on the phone (its audio goes through pipes, not files). Throws
  /// [FileSystemException] when the phone refuses.
  Future<void> delete(String id) async {
    _deleted.add(id);
    for (final f in [_file(id), File('${_file(id).path}.tmp')]) {
      if (await f.exists()) await f.delete();
    }
  }
}

/// Finished calls as the agent looks through them ([PastCalls]).
class CallArchive implements PastCalls {
  CallArchive(this.store);
  final CallStore store;

  static String _said(Line l) =>
      l.translation.isEmpty || l.translation == l.text
      ? l.text
      : '${l.text} (${l.translation})';

  static String _when(CallRecord r) =>
      '${r.startedAt.toIso8601String().substring(0, 16).replaceFirst('T', ' ')}'
      ', ${languageName(r.theirLanguage)}';

  static List<String> _notes(CallRecord r) => [
    for (final l in r.lines)
      if (l.toAgent && l.text.isNotEmpty) l.text,
  ];

  @override
  Future<String> search({
    String query = '',
    DateTime? after,
    DateTime? before,
  }) async {
    final words = query.toLowerCase().split(RegExp(r'\s+'))
      ..removeWhere((w) => w.isEmpty);
    final out = <String>[];
    for (final r in await store.list()) {
      if (r.unremembered) continue;
      if (after != null && r.startedAt.isBefore(after)) continue;
      if (before != null && !r.startedAt.isBefore(before)) continue;
      final m = r.minutes;
      final said = [for (final l in r.lines) _said(l)];
      final points = [
        if (m != null)
          for (final i in [...m.keyPoints, ...m.decisions]) i.text,
      ];
      final all = [..._notes(r), ...said, ...points].join('\n').toLowerCase();
      if (!words.every(all.contains)) continue;
      out.add(
        [
          'id ${r.id}: ${_when(r)}, ${r.title}',
          if (_notes(r).isNotEmpty)
            '  The user told you: ${_notes(r).join(' / ')}',
          for (final t in points.take(4)) '  - $t',
          for (final t
              in said.where((t) => words.any(t.toLowerCase().contains)).take(3))
            '  > $t',
        ].join('\n'),
      );
      if (out.length >= 10) break;
    }
    return out.isEmpty ? 'No earlier call matches.' : out.join('\n\n');
  }

  @override
  Future<String> read(String id) async {
    final r = (await store.list())
        .where((r) => r.id == id && !r.unremembered)
        .firstOrNull;
    if (r == null) return 'No earlier call has id $id.';
    final m = r.minutes;
    final sorted = [...r.lines]..sort((a, b) => a.atMs.compareTo(b.atMs));
    return [
      '${_when(r)}, ${r.title}',
      if (_notes(r).isNotEmpty) 'The user told you: ${_notes(r).join(' / ')}',
      if (m != null)
        for (final i in [...m.keyPoints, ...m.decisions, ...m.openQuestions])
          '- ${i.text}',
      if (m != null)
        for (final a in m.actions) '- To do: ${a.task}',
      for (final l in sorted)
        if (!l.toAgent && l.text.isNotEmpty)
          '${l.speaker.isNotEmpty ? l.speakerLabel : (l.who == Who.them ? 'Other side' : 'User')}: ${_said(l)}',
    ].join('\n');
  }
}

/// Speaker ids in the export; [meetingDocument] names them.
const _me = 'call:me', _them = 'call:them';

/// A call in the format KotoTalk export
/// (docs/meeting-markdown.md, koto-meeting/1). Each line is a segment
/// of its speaker, with its translation.
MeetingDocument meetingDocument(CallRecord r, {required DateTime exportedAt}) {
  // Requests to the agent were never part of the call.
  final lines = [...r.lines.where((l) => l.text.isNotEmpty && !l.toAgent)]
    ..sort((a, b) => a.atMs.compareTo(b.atMs));
  final ms = max(r.durationMs, lines.fold(0, (m, l) => max(m, l.endMs)));
  final m = r.minutes;
  final speakerNames = <String, String>{_me: '我', _them: '对方'};
  for (final l in lines) {
    if (l.speaker.isNotEmpty) {
      speakerNames['spk:${l.speaker}'] = '说话人 ${l.speaker}';
    }
  }
  final snapshot = RecordingSnapshot(
    recordingId: 'call:${r.id}',
    version: 1,
    publishedAt: r.startedAt
        .add(Duration(milliseconds: ms))
        .toUtc()
        .toIso8601String(),
    durationMs: ms,
    durationEstimated: false,
    // Two languages, one per side.
    sourceLanguage: 'auto',
    asrProvider: 'soniox',
    asrModel: sonioxRealtimeModel,
    audioAvailable: const [],
    asrProcessed: [if (ms > 0) MsRange(s: 0, e: ms)],
    gaps: const [],
    complete: r.stopReason == null,
    backfillPending: false,
    estimatedTimes: false,
    segments: [
      for (final (i, l) in lines.indexed)
        SnapshotSegment(
          id: 'seg-${i + 1}',
          s: l.atMs,
          e: max(l.atMs + 1, l.endMs),
          spk: l.speaker.isNotEmpty
              ? 'spk:${l.speaker}'
              : (l.who == Who.me ? _me : _them),
          t: l.text,
          tr: l.translation.isEmpty || l.translation == l.text
              ? null
              : l.translation,
          origin: SegmentOrigin.live,
        ),
    ],
  );
  return MeetingDocument(
    snapshot: snapshot,
    title: r.title,
    startedAt: r.startedAt,
    summary: m == null
        ? null
        : RecordingSummary(
            snapshotVersion: 1,
            recordingId: snapshot.recordingId,
            gaps: const [],
            complete: snapshot.complete,
            model: m.model,
            generatedAt: m.generatedAt.toUtc().toIso8601String(),
            language: m.language,
            estimatedTimes: false,
            keyPoints: m.keyPoints,
            decisions: m.decisions,
            openQuestions: m.openQuestions,
            actions: m.actions,
          ),
    summaryStatus: m != null
        ? SummaryStatus.done
        : r.minutesError != null
        ? SummaryStatus.failed
        : SummaryStatus.none,
    summaryError: r.minutesError,
    speakerNames: speakerNames,
    appVersion: appVersion,
    exportedAt: exportedAt,
    source: 'call',
  );
}

/// Clean plain-text summary (or dialogue preview) for quick one-tap copy/share.
String renderCallSummaryText(CallRecord r) {
  final m = r.minutes;
  final buf = StringBuffer('# ${r.title}\n');
  final stamp = r.startedAt.toIso8601String().substring(0, 16).replaceFirst('T', ' ');
  buf.writeln('$stamp · ${r.languages}');
  if (m != null && !m.isEmpty) {
    void sec(String name, List<String> rows) {
      if (rows.isEmpty) return;
      buf.writeln('\n## $name');
      for (final row in rows) {
        buf.writeln('- $row');
      }
    }

    sec('要点', [for (final i in m.keyPoints) i.text]);
    sec('决定', [for (final i in m.decisions) i.text]);
    sec('待办', [
      for (final a in m.actions)
        [
          '[ ] ${a.task}',
          if (a.owner != null && a.owner!.isNotEmpty) '负责人：${a.owner}',
          if (a.due != null && a.due!.isNotEmpty) '期限：${a.due}',
        ].join(' · '),
    ]);
    sec('待确认', [for (final i in m.openQuestions) i.text]);
  } else {
    buf.writeln();
    final sorted = [...r.lines.where((l) => !l.toAgent && l.text.isNotEmpty)]
      ..sort((a, b) => a.atMs.compareTo(b.atMs));
    for (final l in sorted) {
      final who = l.who == Who.me ? '我' : '对方';
      final body = l.who == Who.them && l.translation.isNotEmpty
          ? '${l.translation}（${l.text}）'
          : l.text;
      buf.writeln('$who：$body');
    }
  }
  return buf.toString().trimRight();
}

/// Renders one call's structured minutes as a Markdown mind-map outline.
String renderCallMindMap(CallRecord r) {
  final m = r.minutes;
  final stamp = r.startedAt.toIso8601String().substring(0, 16).replaceFirst('T', ' ');
  return renderSummaryMindMap(
    title: r.title,
    metaLine: '$stamp · ${r.languages}',
    keyPoints: m?.keyPoints ?? const [],
    decisions: m?.decisions ?? const [],
    actions: m?.actions ?? const [],
    openQuestions: m?.openQuestions ?? const [],
  );
}

/// Merges multiple calls into one cleanly formatted Markdown document.
String renderMergedCallsMarkdown(
  List<CallRecord> records, {
  required DateTime exportedAt,
  bool summaryOnly = false,
}) {
  if (records.isEmpty) return '';
  if (records.length == 1) {
    return summaryOnly
        ? renderCallSummaryText(records.single)
        : renderMeetingMarkdown(
            meetingDocument(records.single, exportedAt: exportedAt),
          );
  }
  final parts = <String>[
    for (final r in records)
      summaryOnly
          ? renderCallSummaryText(r)
          : renderMeetingMarkdown(meetingDocument(r, exportedAt: exportedAt)),
  ];
  return parts.join('\n\n---\n\n');
}

/// Writes sanitized `<date>-<title>.md` files into `<cacheDir>/exports/`
/// for Android FileProvider sharing, automatically removing stale files older
/// than [staleAfter].
Future<List<String>> writeCallExportFiles(
  List<CallRecord> records,
  Directory cacheDir, {
  DateTime? exportedAt,
  Duration staleAfter = const Duration(hours: 1),
}) async {
  final now = (exportedAt ?? DateTime.now()).toUtc();
  final exportDir = Directory(p.join(cacheDir.path, 'exports'));
  await exportDir.create(recursive: true);
  // Best-effort cleanup of stale export files.
  final cutoff = DateTime.now().subtract(staleAfter);
  try {
    await for (final entity in exportDir.list()) {
      if (entity is File && entity.path.endsWith('.md')) {
        try {
          if ((await entity.stat()).modified.isBefore(cutoff)) {
            await entity.delete();
          }
        } catch (_) {}
      }
    }
  } catch (_) {}

  final paths = <String>[];
  final used = <String>{};
  for (final r in records) {
    final doc = meetingDocument(r, exportedAt: now);
    var name = meetingMarkdownFileName(doc);
    for (var n = 2; !used.add(name); n++) {
      name = '${p.basenameWithoutExtension(meetingMarkdownFileName(doc))} ($n).md';
    }
    final file = File(p.join(exportDir.path, name));
    await file.writeAsString(renderMeetingMarkdown(doc), flush: true);
    paths.add(file.path);
  }
  return paths;
}
