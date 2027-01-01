import 'package:koto_soniox/stt_types.dart';

// Shared by 实时字幕 and 通话翻译; the bar itself is
// CaptionOverlay.kt in this package.

/// One line pair of the caption bar: [translation] is the main line;
/// [draft] while it may still change.
typedef CaptionLine = ({
  String key,
  String original,
  String translation,
  bool draft,
});

/// The bar's lines for one session's sentences. A sentence already in the
/// target language gets no translation and shows as the main line.
List<CaptionLine> linesFor(
  List<SttSentence> sentences,
  String target, {
  required String key,
  bool done = false,
}) => [
  for (final (i, s) in sentences.indexed)
    if (s.translation == null && s.language == target)
      (
        key: '$key-$i',
        original: '',
        translation: s.text,
        draft: !done && !s.sourceFinal,
      )
    else
      (
        key: '$key-$i',
        original: s.text,
        translation: s.translation ?? '',
        draft: !done && !s.isFinal,
      ),
];
