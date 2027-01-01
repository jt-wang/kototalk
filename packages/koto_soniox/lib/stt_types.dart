import 'dart:async';
import 'dart:math';
import 'dart:typed_data';

enum SttDisplayMode { transcription, translation, conversation }

enum SonioxTranslationKind { none, oneWay, twoWay }

class SonioxTranslationConfig {
  const SonioxTranslationConfig.none()
    : kind = SonioxTranslationKind.none,
      targetLanguage = null,
      languageA = null,
      languageB = null;

  const SonioxTranslationConfig.oneWay(this.targetLanguage)
    : kind = SonioxTranslationKind.oneWay,
      languageA = null,
      languageB = null;

  const SonioxTranslationConfig.twoWay(this.languageA, this.languageB)
    : kind = SonioxTranslationKind.twoWay,
      targetLanguage = null;

  final SonioxTranslationKind kind;
  final String? targetLanguage;
  final String? languageA;
  final String? languageB;

  Map<String, dynamic>? toApiJson() {
    switch (kind) {
      case SonioxTranslationKind.none:
        return null;
      case SonioxTranslationKind.oneWay:
        final target = targetLanguage?.trim().toLowerCase();
        if (target == null || target.isEmpty) return null;
        return {'type': 'one_way', 'target_language': target};
      case SonioxTranslationKind.twoWay:
        final a = languageA?.trim().toLowerCase();
        final b = languageB?.trim().toLowerCase();
        if (a == null || a.isEmpty || b == null || b.isEmpty || a == b) {
          return null;
        }
        return {'type': 'two_way', 'language_a': a, 'language_b': b};
    }
  }
}

enum SttFileStage { preparing, uploading, queued, processing, fetching }

class SttFileProgress {
  const SttFileProgress(
    this.stage, {
    this.uploadedBytes,
    this.totalBytes,
    this.processed,
    this.total,
    this.realtimePaced = false,
  });

  final SttFileStage stage;
  final int? uploadedBytes;
  final int? totalBytes;
  final Duration? processed, total;
  final bool realtimePaced;

  double? get fraction {
    final uploaded = processed?.inMicroseconds ?? uploadedBytes;
    final total = this.total?.inMicroseconds ?? totalBytes;
    if (uploaded == null || total == null || total <= 0) return null;
    return (uploaded / total).clamp(0.0, 1.0);
  }
}

typedef SttFileProgressCallback = void Function(SttFileProgress progress);

/// One diarized speaker found in a completed transcript.
class TranscriptSpeaker {
  const TranscriptSpeaker({
    required this.id,
    required this.defaultLabel,
    required this.displayLabel,
  });

  /// Provider-assigned identifier, scoped to one recording.
  final String id;
  final String defaultLabel;
  final String displayLabel;
}

final RegExp _transcriptSpeakerPrefix = RegExp(
  r'^((?:【暂定】)?(?:【无时标】)?)说话人\s+([^：\r\n]+)：',
  multiLine: true,
);

/// Extract diarized speakers in first-appearance order.
List<TranscriptSpeaker> extractTranscriptSpeakers(
  String transcript, {
  Map<String, String> aliases = const {},
}) {
  final seen = <String>{};
  final speakers = <TranscriptSpeaker>[];
  for (final match in _transcriptSpeakerPrefix.allMatches(transcript)) {
    final id = match.group(2)!.trim();
    if (id.isEmpty || !seen.add(id)) continue;
    final defaultLabel = '说话人 $id';
    final alias = aliases[id]?.trim();
    speakers.add(
      TranscriptSpeaker(
        id: id,
        defaultLabel: defaultLabel,
        displayLabel: alias == null || alias.isEmpty ? defaultLabel : alias,
      ),
    );
  }
  return speakers;
}

/// Apply recording-specific aliases only to canonical line-start prefixes.
String applyTranscriptSpeakerAliases(
  String transcript,
  Map<String, String> aliases,
) {
  if (transcript.isEmpty || aliases.isEmpty) return transcript;
  return transcript.replaceAllMapped(_transcriptSpeakerPrefix, (match) {
    final id = match.group(2)!.trim();
    final alias = aliases[id]?.trim();
    return alias == null || alias.isEmpty
        ? match.group(0)!
        : '${match.group(1)}$alias：';
  });
}

/// Normalize provider-specific markers in transcript text.
///
/// Soniox endpoint detection emits `<end>` tokens; convert those to newlines
/// and tidy surrounding whitespace.
String normalizeSttText(String raw) {
  var t = raw;
  // Soniox endpoint marker → paragraph break.
  t = t.replaceAll(RegExp(r'\s*<end>\s*', caseSensitive: false), '\n');
  // Collapse spaces/tabs within a line (keep newlines).
  t = t.replaceAll(RegExp(r'[^\S\n]+'), ' ');
  // Trim spaces at line edges; collapse 3+ blank lines to one blank line.
  t = t
      .split('\n')
      .map((line) => line.trim())
      .join('\n')
      .replaceAll(RegExp(r'\n{3,}'), '\n\n')
      .trim();
  return t;
}

/// Render Soniox tokens as readable, speaker-attributed text.
///
/// Tokens without a speaker continue under the most recent speaker. Translation
/// tokens are excluded because the app displays the source transcript.
String renderSonioxTokens(Iterable<dynamic> tokens) {
  final buffer = StringBuffer();
  String? currentSpeaker;

  for (final token in tokens) {
    if (token is! Map) continue;
    if (token['translation_status'] == 'translation') continue;

    var text = '${token['text'] ?? ''}';
    if (text.isEmpty) continue;
    if (_sonioxBoundary(text)) {
      buffer.write('\n');
      continue;
    }

    final rawSpeaker = token['speaker'];
    final speaker = rawSpeaker == null ? null : '$rawSpeaker'.trim();
    if (speaker != null && speaker.isNotEmpty && speaker != currentSpeaker) {
      if (buffer.isNotEmpty) buffer.write('\n');
      buffer.write('说话人 $speaker：');
      currentSpeaker = speaker;
      text = text.trimLeft();
    }
    buffer.write(text);
  }

  return normalizeSttText(buffer.toString());
}

bool _sonioxBoundary(String text) =>
    const {'<end>', '<fin>'}.contains(text.trim().toLowerCase());

List<TranscriptSegment> sonioxTokenSegments(
  Iterable<dynamic> tokens, {
  int? durationMs,
}) => [
  for (final s in sonioxSegments(
    tokens.whereType<Map<String, dynamic>>(),
    file: true,
    durationMs: durationMs,
  ).finals)
    TranscriptSegment(
      startMs: s.startMs!,
      endMs: s.endMs,
      text: s.text,
      speaker: s.speaker,
      translation: s.translation,
      translationStatus: s.translationStatus,
      approximate: s.approximate,
    ),
];

/// One cumulative translated turn in a Soniox real-time result snapshot.
class SttTranslationTurn {
  const SttTranslationTurn({
    required this.targetLanguage,
    required this.sourceLanguage,
    required this.text,
    required this.isFinal,
    this.sourceText = '',
  });

  final String targetLanguage;
  final String sourceLanguage;
  final String text;
  final bool isFinal;
  final String sourceText;
}

class SttSourceChunk {
  const SttSourceChunk({required this.language, required this.text});

  final String language;
  final String text;
}

/// Group contiguous Soniox translation tokens into directional turns.
///
/// Original tokens separate translated runs. This is intentional: Soniox
/// translations follow their source chunk but are not aligned token-for-token.
List<SttTranslationTurn> renderSonioxTranslationTurns(
  Iterable<dynamic> tokens,
) {
  final turns = <_MutableTranslationTurn>[];
  _MutableTranslationTurn? current;
  final source = StringBuffer();
  String sourceLanguage = '';
  var previousWasTranslation = false;

  for (final token in tokens) {
    if (token is! Map) {
      current = null;
      source.clear();
      sourceLanguage = '';
      previousWasTranslation = false;
      continue;
    }

    final text = '${token['text'] ?? ''}';
    if (_sonioxBoundary(text)) {
      current = null;
      source.clear();
      sourceLanguage = '';
      previousWasTranslation = false;
      continue;
    }

    if (token['translation_status'] != 'translation') {
      current = null;
      final language = '${token['language'] ?? ''}'.trim().toLowerCase();
      if (text.isEmpty || language.isEmpty) {
        previousWasTranslation = false;
        continue;
      }
      if (previousWasTranslation || sourceLanguage != language) {
        source.clear();
        sourceLanguage = language;
      }
      source.write(text);
      previousWasTranslation = false;
      continue;
    }

    final targetLanguage = '${token['language'] ?? ''}'.trim().toLowerCase();
    final translatedSourceLanguage = '${token['source_language'] ?? ''}'
        .trim()
        .toLowerCase();
    if (text.isEmpty ||
        targetLanguage.isEmpty ||
        translatedSourceLanguage.isEmpty) {
      current = null;
      previousWasTranslation = true;
      continue;
    }

    if (current == null ||
        current.targetLanguage != targetLanguage ||
        current.sourceLanguage != translatedSourceLanguage) {
      current = _MutableTranslationTurn(
        targetLanguage: targetLanguage,
        sourceLanguage: translatedSourceLanguage,
        sourceText: sourceLanguage == translatedSourceLanguage
            ? normalizeSttText(source.toString())
            : '',
      );
      turns.add(current);
    }
    current.text.write(text);
    current.isFinal = current.isFinal && token['is_final'] == true;
    previousWasTranslation = true;
  }

  return [
    for (final turn in turns)
      if (normalizeSttText(turn.text.toString()).isNotEmpty)
        SttTranslationTurn(
          targetLanguage: turn.targetLanguage,
          sourceLanguage: turn.sourceLanguage,
          text: normalizeSttText(turn.text.toString()),
          isFinal: turn.isFinal,
          sourceText: turn.sourceText,
        ),
  ];
}

/// Return source speech at the tail of a snapshot that has not received any
/// translation tokens yet.
SttSourceChunk? findSonioxPendingTranslationSource(Iterable<dynamic> tokens) {
  final source = StringBuffer();
  String language = '';

  for (final token in tokens) {
    if (token is! Map) {
      source.clear();
      language = '';
      continue;
    }
    final text = '${token['text'] ?? ''}';
    if (_sonioxBoundary(text) || token['translation_status'] == 'translation') {
      source.clear();
      language = '';
      continue;
    }
    final tokenLanguage = '${token['language'] ?? ''}'.trim().toLowerCase();
    if (text.isEmpty || tokenLanguage.isEmpty) continue;
    if (language != tokenLanguage) {
      source.clear();
      language = tokenLanguage;
    }
    source.write(text);
  }

  final text = normalizeSttText(source.toString());
  return text.isEmpty ? null : SttSourceChunk(language: language, text: text);
}

class _MutableTranslationTurn {
  _MutableTranslationTurn({
    required this.targetLanguage,
    required this.sourceLanguage,
    required this.sourceText,
  });

  final String targetLanguage;
  final String sourceLanguage;
  final String sourceText;
  final StringBuffer text = StringBuffer();
  bool isFinal = true;
}

/// One timed piece of a transcript. Times are milliseconds from the start of the recording.
class TranscriptSegment {
  const TranscriptSegment({
    required this.startMs,
    this.endMs,
    this.speaker,
    required this.text,
    this.translation,
    this.translationStatus = 'none',
    this.provisional = false,
    this.alternate = false,
    this.namespace,
    this.language,
    this.approximate = false,
  });

  final int startMs;
  final String? namespace, language;
  final bool approximate;
  final bool provisional;
  final bool alternate;
  final int? endMs;
  final String? speaker;
  final String text;
  final String? translation;
  final String translationStatus;

  Map<String, Object?> toJson({bool includeLiveMetadata = false}) => {
    's': startMs,
    't': text,
    if (endMs != null) 'e': endMs,
    if (speaker != null) 'spk': speaker,
    if (translation != null) 'tr': translation,
    if (includeLiveMetadata) 'translationStatus': translationStatus,
    if (provisional) 'provisional': true,
    if (includeLiveMetadata && alternate) 'alternate': true,
    if (includeLiveMetadata && namespace != null) 'namespace': namespace,
    if (includeLiveMetadata && language != null) 'language': language,
    if (approximate) 'approximate': true,
  };

  static TranscriptSegment? decode(Object? json) {
    if (json is! Map) return null;
    final start = json['s'];
    final text = json['t'];
    if (start is! int || start < 0 || text is! String) return null;
    final end = json['e'];
    final speaker = json['spk'];
    final translation = json['tr'];
    return TranscriptSegment(
      startMs: start,
      endMs: end is int ? end : null,
      speaker: speaker is String ? speaker : null,
      text: text,
      translation: translation is String ? translation : null,
      translationStatus: json['translationStatus'] == 'original'
          ? 'original'
          : 'none',
      provisional: json['provisional'] == true,
      alternate: json['alternate'] == true,
      namespace: json['namespace'] as String?,
      language: json['language'] as String?,
      approximate: json['approximate'] == true,
    );
  }
}

/// Batch / file transcription result.
class SttResult {
  const SttResult({
    required this.text,
    this.durationSec,
    this.language,
    this.sourcePath,
    this.segments = const [],
  });

  final String text;
  final double? durationSec;
  final String? language;
  final String? sourcePath;
  final List<TranscriptSegment> segments;
}

class SttLiveSegment {
  const SttLiveSegment({
    required this.text,
    this.startMs,
    this.endMs,
    this.speaker,
    this.translation,
    this.translationStatus = 'none',
    this.language,
    this.approximate = false,
  });
  final bool approximate;
  final String text;
  final int? startMs, endMs;
  final String? speaker, translation, language;
  final String translationStatus;
}

/// Place whole untimed speaker/utterance runs without changing token order.
List<SttLiveSegment> _placeFinals(List<SttLiveSegment> runs, int? duration) {
  bool timed(SttLiveSegment s) =>
      s.startMs != null && s.endMs != null && s.endMs! > s.startMs!;
  SttLiveSegment estimate(
    SttLiveSegment owner,
    Iterable<SttLiveSegment> parts,
    int start,
    int end,
  ) {
    final tr = parts.map((s) => s.translation).whereType<String>().join();
    return SttLiveSegment(
      startMs: start,
      endMs: end,
      speaker: owner.speaker,
      language: owner.language,
      text: parts.map((s) => s.text).join(),
      approximate: true,
      translation: tr.isEmpty ? null : tr,
      translationStatus: parts.any((s) => s.translationStatus == 'original')
          ? 'original'
          : 'none',
    );
  }

  final placed = <SttLiveSegment>[];
  for (var i = 0; i < runs.length;) {
    if (timed(runs[i])) {
      placed.add(runs[i++]);
      continue;
    }
    final first = i;
    while (i < runs.length && !timed(runs[i])) {
      i++;
    }
    final count = i - first, previous = placed.lastOrNull;
    final next = i == runs.length ? null : runs[i];
    final limit = next?.startMs ?? duration ?? previous?.endMs ?? count;
    final start = next != null
        ? limit - count
        : min(previous?.endMs ?? 0, limit - count);
    if (start > (previous?.startMs ?? -1)) {
      for (var j = 0; j < count; j++) {
        final run = runs[first + j];
        placed.add(estimate(run, [run], start + j, start + j + 1));
      }
    } else if (previous != null) {
      placed[placed.length - 1] = estimate(
        previous,
        [previous, ...runs.getRange(first, i)],
        previous.startMs!,
        previous.endMs!,
      );
    } else if (next != null) {
      placed.add(
        estimate(next, runs.getRange(first, ++i), next.startMs!, next.endMs!),
      );
    } else {
      // More untimed runs than milliseconds, and no timed neighbour at all.
      placed.add(estimate(runs[first], runs.getRange(first, i), 0, 1));
    }
  }
  return placed;
}

/// Keep the stable source prefix even when its tentative continuation or
/// translation arrives in a later cumulative snapshot.
({List<SttLiveSegment> finals, SttLiveSegment? partial}) sonioxSegments(
  Iterable<Map<String, dynamic>> tokens, {
  bool file = false,
  int? durationMs,
}) {
  final finals = <SttLiveSegment>[], tail = <SttLiveSegment>[];
  final source = StringBuffer();
  final translation = StringBuffer();
  String? speaker, language;
  int? start, end;
  var boundary = false;
  var allFinal = true;
  var translationFinal = true;
  var status = 'none';
  void flush() {
    final text = source.toString();
    if (text.isNotEmpty) {
      (allFinal && tail.isEmpty ? finals : tail).add(
        SttLiveSegment(
          text: text,
          startMs: start,
          endMs: end,
          speaker: speaker,
          language: language,
          translationStatus: status,
          translation: translation.isEmpty || !translationFinal
              ? null
              : translation.toString(),
        ),
      );
    }
    source.clear();
    translation.clear();
    language = null;
    start = end = null;
    boundary = false;
    allFinal = true;
    translationFinal = true;
    status = 'none';
  }

  for (final token in tokens) {
    final text = '${token['text'] ?? ''}';
    if (text.isEmpty) continue;
    if (_sonioxBoundary(text)) {
      boundary = true;
    } else if (token['translation_status'] == 'translation') {
      // Draft translations remain available in the UI turns, not in the
      // source segment's final translation coverage.
      translationFinal =
          translationFinal && (file || token['is_final'] == true);
      translation.write(text);
      boundary = true;
    } else {
      final id = token['speaker']?.toString();
      if (boundary ||
          (id != null && id != speaker) ||
          (!file &&
              source.isNotEmpty &&
              allFinal &&
              token['is_final'] != true)) {
        flush();
      }
      allFinal = allFinal && (file || token['is_final'] == true);
      if (token['translation_status'] == 'original') status = 'original';
      speaker = id ?? speaker;
      language ??= token['language'] as String?;
      final a = token['start_ms'], b = token['end_ms'];
      if (a is int && b is int && a >= 0 && b > a) {
        start ??= a;
        end = b;
      }
      source.write(text);
    }
  }
  flush();
  final placed = _placeFinals(finals, tail.firstOrNull?.startMs ?? durationMs);
  if (tail.length < 2) return (finals: placed, partial: tail.firstOrNull);
  final text = StringBuffer(tail.first.text);
  var lastSpeaker = tail.first.speaker;
  for (final segment in tail.skip(1)) {
    text.write('\n');
    if (segment.speaker != null && segment.speaker != lastSpeaker) {
      lastSpeaker = segment.speaker;
      text.write('说话人 $lastSpeaker：');
    }
    text.write(segment.text);
  }
  final translations = tail.map((s) => s.translation).whereType<String>();
  return (
    finals: placed,
    partial: SttLiveSegment(
      text: text.toString(),
      startMs: tail.first.startMs,
      endMs: tail.last.endMs,
      language: tail.first.language,
      speaker: tail.first.speaker,
      translationStatus: tail.any((s) => s.translationStatus == 'original')
          ? 'original'
          : 'none',
      translation: translations.isEmpty ? null : translations.join('\n'),
    ),
  );
}

/// One spoken sentence with its whole translation. Soniox streams the
/// translation chunk by chunk in the middle of a sentence; a sentence runs
/// from one endpoint (`<end>`) or speaker change to the next, and collects
/// every original and translation chunk in between.
class SttSentence {
  const SttSentence({
    required this.text,
    this.translation,
    this.startMs,
    this.endMs,
    this.speaker,
    this.language,
    required this.closed,
    required this.sourceFinal,
    required this.translationFinal,
  });

  final String text;
  final String? translation, speaker, language;
  final int? startMs, endMs;

  /// Ended by an endpoint or a speaker change: no more speech joins it.
  final bool closed;
  final bool sourceFinal, translationFinal;

  /// Nothing in it will change any more.
  bool get isFinal => closed && sourceFinal && translationFinal;
}

List<SttSentence> sonioxSentences(Iterable<Map<String, dynamic>> tokens) {
  final out = <SttSentence>[];
  final text = StringBuffer(), tr = StringBuffer();
  String? speaker, language;
  int? start, end;
  var ended = false, sourceFinal = true, trFinal = true;
  void flush({required bool closed}) {
    final t = normalizeSttText(text.toString());
    if (t.isNotEmpty) {
      final translated = normalizeSttText(tr.toString());
      out.add(
        SttSentence(
          text: t,
          translation: translated.isEmpty ? null : translated,
          startMs: start,
          endMs: end,
          speaker: speaker,
          language: language,
          closed: closed,
          sourceFinal: sourceFinal,
          translationFinal: trFinal,
        ),
      );
    }
    text.clear();
    tr.clear();
    language = null;
    start = end = null;
    ended = false;
    sourceFinal = trFinal = true;
  }

  for (final token in tokens) {
    final t = '${token['text'] ?? ''}';
    if (t.isEmpty) continue;
    if (_sonioxBoundary(t)) {
      ended = true;
    } else if (token['translation_status'] == 'translation') {
      // Translations follow their source, also after its endpoint.
      tr.write(t);
      trFinal = trFinal && token['is_final'] == true;
    } else {
      final id = token['speaker']?.toString();
      if (text.isNotEmpty && (ended || (id != null && id != speaker))) {
        flush(closed: true);
      }
      speaker = id ?? speaker;
      language ??= token['language'] as String?;
      sourceFinal = sourceFinal && token['is_final'] == true;
      final a = token['start_ms'], b = token['end_ms'];
      if (a is int && b is int && a >= 0 && b > a) {
        start ??= a;
        end = b;
      }
      text.write(t);
    }
  }
  // A trailing endpoint closes the last sentence: nobody spoke after it.
  flush(closed: ended);
  return out;
}

/// Live transcript event from a streaming STT session.
class SttStreamEvent {
  const SttStreamEvent({
    required this.type,
    this.text = '',
    this.isFinal = false,
    this.speechFinal = false,
    this.durationSec,
    this.error,
    this.failureCode,
    this.translationTurns = const [],
    this.pendingTranslationSource,
    this.finals,
    this.partial,
    this.finalAudioProcMs,
    this.totalAudioProcMs,
    this.endpoint = false,
    this.sentences = const [],
  });

  /// `created` | `partial` | `done` | `error` | `closed`
  final String type;
  final String text;
  final bool isFinal;
  final bool speechFinal;
  final double? durationSec;
  final String? error;

  /// Normalized service code, when the provider also supplies a raw error.
  final String? failureCode;
  final List<SttTranslationTurn> translationTurns;
  final SttSourceChunk? pendingTranslationSource;
  final List<SttLiveSegment>? finals;
  final SttLiveSegment? partial;
  final int? finalAudioProcMs, totalAudioProcMs;
  final bool endpoint;

  /// Every sentence so far, the last one possibly still open.
  final List<SttSentence> sentences;
}

abstract interface class OpusFrameSession implements SttStreamSession {
  void sendOpus(Uint8List frame);
}

/// Common interface for PCM16 LE streaming STT.
abstract class SttStreamSession {
  Stream<SttStreamEvent> get events;
  bool get isOpen;
  bool get isServerReady;

  Future<void> start({Duration timeout = const Duration(seconds: 15)});
  void sendPcm(Uint8List pcm16le);
  void finalizeUtterance();
  Future<SttStreamEvent?> finish({
    Duration timeout = const Duration(seconds: 20),
  });
  Future<void> close();
  Future<void> dispose();
}
