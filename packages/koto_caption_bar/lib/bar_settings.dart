import 'package:flutter/material.dart';
import 'package:koto_ui/koto_ui.dart';

import 'bar_style.dart';

/// The rows that set up the caption bar, for one [Group] under a 字幕条
/// label: 显示句数 (the bar's height), 宽度, 字号 and 不透明度, then 预览字幕条. Each change goes to
/// [onStyle] already clamped; the app saves it and sends it to the bar. 宽度 goes once, when the
/// drag ends: each width lays the bar out again, so the row only shows the value while dragging.
/// [onPreview] opens or closes the preview; null greys the row out (no
/// overlay permission, or the bar is in use).
List<Widget> captionBarCells({
  required BarStyle style,
  required ValueChanged<BarStyle> onStyle,
  required bool previewing,
  required VoidCallback? onPreview,
}) {
  void set({int? lines, double? fontSize, double? opacity, double? width}) =>
      onStyle(
        clampStyle((
          lines: lines ?? style.lines,
          fontSize: fontSize ?? style.fontSize,
          opacity: opacity ?? style.opacity,
          width: width ?? style.width,
        )),
      );
  return [
    _SliderCell(
      title: '显示句数',
      value: style.lines.toDouble(),
      min: barLinesRange.min.toDouble(),
      max: barLinesRange.max.toDouble(),
      divisions: barLinesRange.max - barLinesRange.min,
      text: (v) => '${v.round()} 句',
      onChanged: (v) => set(lines: v.round()),
    ),
    _SliderCell(
      title: '宽度',
      value: style.width,
      min: barWidthRange.min,
      max: barWidthRange.max,
      divisions: 4,
      text: (v) => '${(v * 100).round()}%',
      onEnd: true,
      onChanged: (v) => set(width: v),
    ),
    _SliderCell(
      title: '字号',
      value: style.fontSize,
      min: barFontRange.min,
      max: barFontRange.max,
      divisions: ((barFontRange.max - barFontRange.min) / 2).round(),
      text: (v) => '${v.round()}',
      onChanged: (v) => set(fontSize: v),
    ),
    _SliderCell(
      title: '不透明度',
      value: style.opacity,
      min: barOpacityRange.min,
      max: barOpacityRange.max,
      divisions: 10,
      text: (v) => '${(v * 100).round()}%',
      onChanged: (v) => set(opacity: v),
    ),
    Cell(
      title: previewing ? '关闭预览' : '预览字幕条',
      enabled: onPreview != null,
      onTap: onPreview,
    ),
  ];
}

class _SliderCell extends StatefulWidget {
  const _SliderCell({
    required this.title,
    required this.value,
    required this.min,
    required this.max,
    required this.divisions,
    required this.text,
    required this.onChanged,
    this.onEnd = false,
  });

  final String title;
  final String Function(double value) text;
  final double value, min, max;
  final int divisions;
  final ValueChanged<double> onChanged;

  /// Report the value only when the drag ends.
  final bool onEnd;

  @override
  State<_SliderCell> createState() => _SliderCellState();
}

class _SliderCellState extends State<_SliderCell> {
  /// The value being dragged, until the saved value catches up.
  double? _drag;

  @override
  void didUpdateWidget(_SliderCell old) {
    super.didUpdateWidget(old);
    if (old.value != widget.value) _drag = null;
  }

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final w = widget;
    final value = _drag ?? w.value;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 12, 16, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  w.title,
                  style: TextStyle(fontSize: UiType.item, color: c.text),
                ),
              ),
              Text(
                w.text(value),
                style: TextStyle(fontSize: UiType.body, color: c.muted),
              ),
            ],
          ),
          Slider(
            value: value.clamp(w.min, w.max),
            min: w.min,
            max: w.max,
            divisions: w.divisions,
            onChanged: w.onEnd ? (v) => setState(() => _drag = v) : w.onChanged,
            onChangeEnd: w.onEnd
                ? (v) {
                    // Dropped where it was: nothing to save.
                    if (v == w.value) return setState(() => _drag = null);
                    w.onChanged(v);
                  }
                : null,
          ),
        ],
      ),
    );
  }
}
