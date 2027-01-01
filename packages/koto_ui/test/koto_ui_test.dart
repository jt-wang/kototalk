import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_ui/koto_ui.dart';

void main() {
  Future<void> show(WidgetTester t, Widget child, {Brightness brightness = Brightness.light}) =>
      t.pumpWidget(MaterialApp(theme: uiTheme(brightness), home: Scaffold(body: child)));

  testWidgets('a disabled row opens nothing and shows no chevron', (t) async {
    var taps = 0;
    await show(t, Group(children: [
      Cell(key: const ValueKey('on'), title: '转写服务', chevron: true, onTap: () => taps++),
      Cell(key: const ValueKey('off'), title: '连接录音豆后检查', chevron: true, enabled: false, onTap: () => taps++),
    ]));
    Finder chevronIn(String key) =>
        find.descendant(of: find.byKey(ValueKey(key)), matching: find.byIcon(Icons.chevron_right_rounded));
    expect(chevronIn('on'), findsOneWidget);
    expect(chevronIn('off'), findsNothing);
    await t.tap(find.text('连接录音豆后检查'));
    expect(taps, 0);
    await t.tap(find.text('转写服务'));
    expect(taps, 1);
  });

  testWidgets('tapping a switch row anywhere flips it; disabled, it stays', (t) async {
    var value = false;
    await show(t, StatefulBuilder(builder: (context, setState) => Group(children: [
      Cell(title: '录完自动转写', switchValue: value, onSwitch: (v) => setState(() => value = v)),
      Cell(title: '锁定', switchValue: true, enabled: false, onSwitch: (_) => value = false),
    ])));
    await t.tap(find.text('录完自动转写'));
    await t.pump();
    expect(value, isTrue);
    await t.tap(find.text('锁定'));
    await t.pump();
    expect(value, isTrue);
  });

  testWidgets('in dark mode groups and text take the dark colours', (t) async {
    await show(t, const Group(children: [Cell(title: '语言')]), brightness: Brightness.dark);
    final box = t.widget<ColoredBox>(find.descendant(of: find.byType(Group), matching: find.byType(ColoredBox)).first);
    expect(box.color, UiColors.dark.group);
    expect(t.widget<Text>(find.text('语言')).style!.color, UiColors.dark.text);
    expect(UiColors.dark.group, isNot(UiColors.light.group));
  });

  testWidgets('confirmAction is true only when the action is tapped', (t) async {
    late BuildContext context;
    await show(t, Builder(builder: (c) => Text('page', key: ValueKey(context = c))));
    final cancelled = confirmAction(context, title: '删除？', action: '删除', destructive: true);
    await t.pumpAndSettle();
    await t.tap(find.text('取消'));
    await t.pumpAndSettle();
    expect(await cancelled, isFalse);
    final confirmed = confirmAction(context, title: '删除？', action: '删除', destructive: true);
    await t.pumpAndSettle();
    expect(t.widget<TextButton>(find.widgetWithText(TextButton, '删除')).style!.foregroundColor!.resolve({}),
        UiColors.light.red);
    await t.tap(find.text('删除'));
    await t.pumpAndSettle();
    expect(await confirmed, isTrue);
  });

  testWidgets('a note says what failed and offers the next step', (t) async {
    var opened = false;
    await show(t, Note('AI 服务拒绝了 API Key', tone: NoteTone.error, action: '检查 AI 模型', onAction: () => opened = true));
    expect(t.widget<Text>(find.text('AI 服务拒绝了 API Key')).style!.color, UiColors.light.red);
    await t.tap(find.text('检查 AI 模型'));
    expect(opened, isTrue);
  });

  testWidgets('a long choice list stays above the keyboard while searching', (t) async {
    t.view.physicalSize = const Size(390, 844);
    t.view.devicePixelRatio = 1;
    addTearDown(t.view.reset);
    await show(t, Builder(builder: (context) => TextButton(
      onPressed: () => pickOption(context, title: '语言', selected: 0,
          choices: [for (var i = 0; i < 20; i++) Choice(i, '语言 $i')]),
      child: const Text('open'),
    )));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    t.view.viewInsets = const FakeViewPadding(bottom: 300);
    await t.pumpAndSettle();
    final list = t.getRect(find.descendant(of: find.byType(BottomSheet), matching: find.byType(ListView)));
    expect(list.bottom, lessThanOrEqualTo(844 - 300));
    expect(t.getRect(find.byKey(const ValueKey('choice-search'))).top, greaterThanOrEqualTo(0));
  });

  test('error red reads at 4.5:1 or more on every surface', () {
    double contrast(Color a, Color b) {
      final x = a.computeLuminance(), y = b.computeLuminance();
      return (([x, y]..sort()).last + 0.05) / (([x, y]..sort()).first + 0.05);
    }
    for (final c in [UiColors.light, UiColors.dark]) {
      for (final surface in [c.background, c.raised, c.group]) {
        expect(contrast(c.red, surface), greaterThanOrEqualTo(4.5));
        expect(contrast(c.muted, surface), greaterThanOrEqualTo(4.5));
      }
    }
  });

  testWidgets('a group in a dialog is as tall as its rows', (t) async {
    await show(t, Builder(builder: (context) => TextButton(
      onPressed: () => showDialog<void>(context: context, builder: (_) => const AlertDialog(
        title: Text('密钥'),
        content: Group(children: [FieldCell(label: 'API Key')]),
      )),
      child: const Text('open'),
    )));
    await t.tap(find.text('open'));
    await t.pumpAndSettle();
    expect(t.getSize(find.byType(Group)).height, t.getSize(find.byType(FieldCell)).height);
  });
}
