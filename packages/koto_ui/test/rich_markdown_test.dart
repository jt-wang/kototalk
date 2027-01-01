import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_ui/koto_ui.dart';

void main() {
  testWidgets(
    'RichAiMarkdown renders headings, CJK bold, bullets, deduped clickable timestamps, quotes, code, and tables without raw syntax',
    (tester) async {
      final tapped = <String>[];
      const sample = '''
## 会议纪要

- **发布计划：** 本周五先发测试版。[01:30][01:35]
- **测试核对：** 确认浅色和深色主题正常。[14:58][14:58]

> 重点：先把核心流程跑通。

```
retry = min(3, max(1, attempts))
```

| 项目 | 状态 |
|---|---|
| 语音识别 | 就绪 |
| 字幕显示 | 就绪 |
''';

      await tester.pumpWidget(
        MaterialApp(
          theme: uiTheme(Brightness.dark),
          home: Scaffold(
            body: SingleChildScrollView(
              child: RichAiMarkdown(
                text: sample,
                onTimestampTap: tapped.add,
              ),
            ),
          ),
        ),
      );

      // Raw markdown syntax must NOT appear anywhere
      expect(find.textContaining('##'), findsNothing);
      expect(find.textContaining('**'), findsNothing);

      // Rendered content & heading present
      expect(find.text('会议纪要'), findsOneWidget);
      expect(find.textContaining('发布计划：'), findsOneWidget);
      expect(find.textContaining('语音识别'), findsOneWidget);
      expect(find.textContaining('retry = min(3, max(1, attempts))'), findsOneWidget);

      // Duplicate [14:58][14:58] collapsed into a single pill
      expect(find.byKey(const ValueKey('inline-ts-14:58')), findsOneWidget);

      // Inline timestamp pill triggers callback on tap
      await tester.tap(find.byKey(const ValueKey('inline-ts-01:30')));
      await tester.pump();
      expect(tapped, ['01:30']);
    },
  );
}
