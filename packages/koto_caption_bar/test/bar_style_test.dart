import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_caption_bar/bar_settings.dart';
import 'package:koto_caption_bar/bar_style.dart';
import 'package:koto_ui/koto_ui.dart';

void main() {
  test('a style saved before width existed keeps its values, full width', () {
    final old = decodeBarStyle('{"lines":5,"fontSize":20.0,"opacity":0.7}');
    expect(old, (lines: 5, fontSize: 20.0, opacity: 0.7, width: 1.0));
    expect(decodeBarStyle('not json'), defaultBarStyle);
    expect(decodeBarStyle(null), defaultBarStyle);
    // Out of range is pulled back in, on the way in and out.
    const wild = (lines: 9, fontSize: 40.0, opacity: 0.1, width: 0.2);
    expect(decodeBarStyle(encodeBarStyle(wild)), (
      lines: 6,
      fontSize: 28.0,
      opacity: 0.5,
      width: 0.6,
    ));
  });

  test('A− and A+ step the font by 2 within range; other actions do not', () {
    const s = (lines: 2, fontSize: 16.0, opacity: 0.8, width: 0.7);
    expect(styleForBarAction(s, 'smaller'), (
      lines: 2,
      fontSize: 14.0,
      opacity: 0.8,
      width: 0.7,
    ));
    expect(
      styleForBarAction((
        lines: 2,
        fontSize: 28.0,
        opacity: 0.8,
        width: 0.7,
      ), 'larger')!.fontSize,
      28.0,
    );
    expect(styleForBarAction(s, 'stop'), isNull);
  });

  testWidgets('the preview row opens the preview, and is off without one', (
    t,
  ) async {
    var opened = 0;
    Widget page(VoidCallback? onPreview, {bool previewing = false}) =>
        MaterialApp(
          theme: uiTheme(Brightness.light),
          home: Scaffold(
            body: ListView(
              children: [
                Group(
                  children: captionBarCells(
                    style: defaultBarStyle,
                    onStyle: (_) {},
                    previewing: previewing,
                    onPreview: onPreview,
                  ),
                ),
              ],
            ),
          ),
        );
    await t.pumpWidget(page(() => opened++));
    await t.tap(find.text('预览字幕条'));
    expect(opened, 1);
    await t.pumpWidget(page(() => opened++, previewing: true));
    expect(find.text('关闭预览'), findsOneWidget);
    await t.pumpWidget(page(null));
    await t.tap(find.text('预览字幕条'));
    expect(opened, 1);
  });

  testWidgets('宽度 is saved once, when the drag ends; the other rows as they move', (
    t,
  ) async {
    final saved = <BarStyle>[];
    await t.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: Scaffold(
          body: ListView(
            children: [
              Group(
                children: captionBarCells(
                  style: defaultBarStyle,
                  onStyle: saved.add,
                  previewing: false,
                  onPreview: null,
                ),
              ),
            ],
          ),
        ),
      ),
    );
    final width = find.byType(Slider).at(1);
    expect(find.text('100%'), findsOneWidget);
    final g = await t.startGesture(t.getTopRight(width) - const Offset(30, -24));
    await g.moveBy(const Offset(-2000, 0));
    await t.pump();
    // The row shows where the drag is, and nothing is saved yet.
    expect(find.text('60%'), findsOneWidget);
    expect(saved, isEmpty);
    await g.up();
    await t.pump();
    expect(saved.map((s) => s.width), [0.6]);

    // 字号 still reports every step.
    saved.clear();
    final font = find.byType(Slider).at(2);
    final f = await t.startGesture(t.getCenter(font));
    await f.moveBy(const Offset(40, 0));
    await t.pump();
    expect(saved, isNotEmpty);
    await f.up();
  });
}
