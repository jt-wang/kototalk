import 'record.dart';

/// Builds up to [maxCount] concise, content-grounded follow-up questions for
/// Ask AI chips. Never falls back to hardcoded generic boilerplate strings.
List<String> buildContextualSuggestions(
  List<CallRecord> records, {
  int maxCount = 3,
}) {
  if (records.isEmpty || maxCount <= 0) return const [];

  final out = <String>[];
  final seen = <String>{};

  void add(String raw) {
    if (out.length >= maxCount) return;
    final trimmed = raw.trim().replaceAll(RegExp(r'\s+'), ' ');
    if (trimmed.isEmpty) return;
    final key = trimmed.toLowerCase();
    if (!seen.add(key)) return;
    out.add(trimmed);
  }

  if (records.length == 1) {
    final r = records.single;
    final m = r.minutes;
    if (m != null) {
      for (final q in m.suggestedQuestions) {
        add(q);
      }
      for (final q in m.openQuestions) {
        final snippet = _clip(q.text, 16);
        if (snippet.isNotEmpty) add('「$snippet」怎么推进？');
      }
      for (final a in m.actions) {
        final task = _clip(a.task, 14);
        if (task.isEmpty) continue;
        final owner = a.owner?.trim() ?? '';
        add(owner.isNotEmpty ? '$owner负责的「$task」有哪些细节？' : '「$task」怎么落地？');
      }
      for (final d in m.decisions) {
        final snippet = _clip(d.text, 14);
        if (snippet.isNotEmpty) add('围绕「$snippet」当时怎么讨论的？');
      }
      for (final k in m.keyPoints) {
        final snippet = _clip(k.text, 14);
        if (snippet.isNotEmpty) add('展开看看「$snippet」的原话');
      }
    }

    if (out.length < maxCount) {
      final substantive = _substantiveLines(r);
      for (final line in substantive) {
        final snippet = _clip(line, 16);
        if (snippet.isNotEmpty) add('关于「$snippet」具体说了什么？');
        if (out.length >= maxCount) break;
      }
    }
    return out;
  }

  // Multi-record cross-call suggestions derived strictly from actual content.
  final distinctTitles = <String>[];
  for (final r in records) {
    final t = _clip(r.title, 12);
    if (t.isNotEmpty && !distinctTitles.contains(t)) {
      distinctTitles.add(t);
    }
  }
  if (distinctTitles.length >= 2) {
    add('对比「${distinctTitles[0]}」和「${distinctTitles[1]}」的结论变化');
  }
  for (final r in records) {
    final m = r.minutes;
    if (m == null) continue;
    for (final q in m.openQuestions) {
      final snippet = _clip(q.text, 14);
      if (snippet.isNotEmpty) add('跨记录核对「$snippet」是否已解决');
    }
    for (final a in m.actions) {
      final snippet = _clip(a.task, 14);
      if (snippet.isNotEmpty) add('汇总「$snippet」相关的后续进展');
    }
    if (out.length >= maxCount) break;
  }
  if (out.length < maxCount) {
    for (final t in distinctTitles) {
      add('「$t」里有哪些值得跟进的点？');
      if (out.length >= maxCount) break;
    }
  }
  return out;
}

final _fillerOnly = RegExp(r'^[\s嗯啊哦呃好行吧是的对唔嘿哈okOK，,。.！!？?~～]+$');

List<String> _substantiveLines(CallRecord r) {
  final candidates = <String>[];
  for (final l in r.lines) {
    if (l.toAgent) continue;
    final text = l.translation.trim().isNotEmpty ? l.translation.trim() : l.text.trim();
    if (text.length < 6 || _fillerOnly.hasMatch(text)) continue;
    candidates.add(text);
  }
  candidates.sort((a, b) => b.length.compareTo(a.length));
  return candidates;
}

String _clip(String raw, int maxChars) {
  final cleaned = raw
      .trim()
      .replaceAll(RegExp(r'\s+'), ' ')
      .replaceAll(RegExp(r'[。！？；，,.!?;:：]+$'), '');
  if (cleaned.isEmpty) return '';
  if (cleaned.runes.length <= maxChars) return cleaned;
  return cleaned.runes.take(maxChars).map(String.fromCharCode).join();
}
