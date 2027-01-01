import 'dart:convert';

/// How the caption bar looks: how many sentences it shows (its height), the
/// main line's font size, the background's opacity, and its [width] as a
/// fraction of the screen. The app keeps one copy in its settings; the bar
/// only shows what this says.
typedef BarStyle = ({int lines, double fontSize, double opacity, double width});

const defaultBarStyle = (lines: 3, fontSize: 16.0, opacity: 0.9, width: 1.0);
const barLinesRange = (min: 1, max: 6);
const barFontRange = (min: 12.0, max: 28.0);
const barOpacityRange = (min: 0.5, max: 1.0);
const barWidthRange = (min: 0.6, max: 1.0);

BarStyle clampStyle(BarStyle s) => (
  lines: s.lines.clamp(barLinesRange.min, barLinesRange.max),
  fontSize: s.fontSize.clamp(barFontRange.min, barFontRange.max),
  opacity: s.opacity.clamp(barOpacityRange.min, barOpacityRange.max),
  width: s.width.clamp(barWidthRange.min, barWidthRange.max),
);

/// The stored form; [decodeBarStyle] reads it back.
String encodeBarStyle(BarStyle s) {
  final c = clampStyle(s);
  return jsonEncode({
    'lines': c.lines,
    'fontSize': c.fontSize,
    'opacity': c.opacity,
    'width': c.width,
  });
}

/// The default when nothing is stored or what is stored cannot be read. A
/// style stored before width existed is full width.
BarStyle decodeBarStyle(String? stored) {
  if (stored == null) return defaultBarStyle;
  try {
    final m = jsonDecode(stored) as Map;
    return clampStyle((
      lines: (m['lines'] as num).toInt(),
      fontSize: (m['fontSize'] as num).toDouble(),
      opacity: (m['opacity'] as num).toDouble(),
      width: (m['width'] as num?)?.toDouble() ?? defaultBarStyle.width,
    ));
  } on Object {
    return defaultBarStyle;
  }
}

/// The method-call arguments that CaptionOverlay.Style.from reads.
Map<String, Object> barStyleArgs(BarStyle s) => {
  'lines': s.lines,
  'fontSize': s.fontSize,
  'opacity': s.opacity,
  'width': s.width,
};

/// The style after the bar's A− (`smaller`) or A+ (`larger`) button, or null
/// for any other bar action (such as `stop`).
BarStyle? styleForBarAction(BarStyle s, String action) {
  final step = switch (action) {
    'larger' => 2.0,
    'smaller' => -2.0,
    _ => null,
  };
  if (step == null) return null;
  return clampStyle((
    lines: s.lines,
    fontSize: s.fontSize + step,
    opacity: s.opacity,
    width: s.width,
  ));
}
