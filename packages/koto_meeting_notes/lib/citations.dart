/// Grounded citation and reasoning parser for Koto app Agent replies.
///
/// Supports:
/// - Explicit inline citations: `[[cite:<recordingId>|<mm:ss>|<quote>]]` or
///   `[[cite:<mm:ss>|<quote>]]` (resolved against [defaultRecordingId]).
/// - Optional reasoning block: `<reason>...</reason>`.
/// - Graceful `[mm:ss]` timestamp fallback when a single recording is pinned.
class AgentCitation {
  const AgentCitation({
    required this.recordingId,
    required this.recordingTitle,
    required this.startMs,
    required this.quote,
  });

  final String recordingId;
  final String recordingTitle;
  final int startMs;
  final String quote;

  String get timeLabel => formatCitationTime(startMs);
}

class ParsedAgentReply {
  const ParsedAgentReply({
    required this.body,
    this.reasoning,
    this.citations = const [],
  });

  final String body;
  final String? reasoning;
  final List<AgentCitation> citations;
}

String formatCitationTime(int ms) {
  final totalSeconds = (ms < 0 ? 0 : ms) ~/ 1000;
  final hours = totalSeconds ~/ 3600;
  final mins = (totalSeconds % 3600) ~/ 60;
  final secs = totalSeconds % 60;
  String two(int n) => n.toString().padLeft(2, '0');
  return hours > 0
      ? '$hours:${two(mins)}:${two(secs)}'
      : '${two(mins)}:${two(secs)}';
}

int? parseCitationTimeMs(String raw) {
  final clean = raw.trim();
  final parts = clean.split(':');
  if (parts.length != 2 && parts.length != 3) return null;
  final nums = <int>[];
  for (final p in parts) {
    final v = int.tryParse(p);
    if (v == null || v < 0) return null;
    nums.add(v);
  }
  if (nums.length == 2) {
    return (nums[0] * 60 + nums[1]) * 1000;
  }
  return (nums[0] * 3600 + nums[1] * 60 + nums[2]) * 1000;
}

final _reasonTagRe = RegExp(
  r'<reason>([\s\S]*?)</reason>',
  caseSensitive: false,
);
final _citeTagRe = RegExp(r'\[\[cite:([^\]]+)\]\]');
final _bareTimeRe = RegExp(r'\[(\d{1,2}:\d{2}(?::\d{2})?)\]');

/// Parses structured citations & optional reasoning from an assistant reply.
ParsedAgentReply parseAgentReply(
  String raw, {
  String? defaultRecordingId,
  required String? Function(String recordingId) titleLookup,
  String Function(String recordingId, int startMs)? snippetLookup,
}) {
  return parseAgentReplyDart(
    raw,
    defaultRecordingId: defaultRecordingId,
    titleLookup: titleLookup,
    snippetLookup: snippetLookup,
  );
}

/// Pure-Dart reference implementation of [parseAgentReply].
ParsedAgentReply parseAgentReplyDart(
  String raw, {
  String? defaultRecordingId,
  required String? Function(String recordingId) titleLookup,
  String Function(String recordingId, int startMs)? snippetLookup,
}) {
  var working = raw;
  String? reasoning;

  final reasonMatches = _reasonTagRe.allMatches(working).toList();
  if (reasonMatches.isNotEmpty) {
    final pieces = [
      for (final m in reasonMatches)
        if ((m.group(1) ?? '').trim().isNotEmpty) (m.group(1) ?? '').trim(),
    ];
    if (pieces.isNotEmpty) reasoning = pieces.join('\n');
    working = working.replaceAll(_reasonTagRe, '').trim();
  }

  final citations = <AgentCitation>[];
  final seen = <String>{};

  void addCitation({
    required String? recordingId,
    required int startMs,
    required String quote,
  }) {
    final rid = (recordingId != null && recordingId.trim().isNotEmpty)
        ? recordingId.trim()
        : (defaultRecordingId ?? '');
    if (rid.isEmpty) return;
    final title = titleLookup(rid);
    if (title == null) return;
    final dedupKey = '$rid:${startMs ~/ 1000}';
    if (!seen.add(dedupKey)) return;
    var cleanQuote = quote.trim();
    if (cleanQuote.isEmpty && snippetLookup != null) {
      cleanQuote = snippetLookup(rid, startMs).trim();
    }
    citations.add(
      AgentCitation(
        recordingId: rid,
        recordingTitle: title,
        startMs: startMs,
        quote: cleanQuote,
      ),
    );
  }

  working = working.replaceAllMapped(_citeTagRe, (match) {
    final inner = (match.group(1) ?? '').trim();
    final parts = inner.split('|').map((s) => s.trim()).toList();
    if (parts.isEmpty) return '';

    String? rid;
    int? ms;
    var quote = '';

    final firstAsTime = parseCitationTimeMs(parts[0]);
    if (firstAsTime != null) {
      rid = defaultRecordingId;
      ms = firstAsTime;
      if (parts.length >= 2) quote = parts.sublist(1).join(' | ');
    } else if (parts.length >= 2) {
      rid = parts[0];
      ms = parseCitationTimeMs(parts[1]);
      if (parts.length >= 3) quote = parts.sublist(2).join(' | ');
    }

    if (ms != null) {
      addCitation(recordingId: rid, startMs: ms, quote: quote);
      return '[${formatCitationTime(ms)}]';
    }
    return '';
  });

  if (citations.isEmpty && defaultRecordingId != null) {
    for (final m in _bareTimeRe.allMatches(working)) {
      final ms = parseCitationTimeMs(m.group(1) ?? '');
      if (ms != null) {
        addCitation(recordingId: defaultRecordingId, startMs: ms, quote: '');
      }
    }
  }

  final cleanBody = working.replaceAll(RegExp(r'\n{3,}'), '\n\n').trim();

  return ParsedAgentReply(
    body: cleanBody,
    reasoning: reasoning,
    citations: List.unmodifiable(citations),
  );
}
