import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

void main() {
  test('UI copy contains no defensive, repetitive, or AI-slop phrasing', () {
    const forbidden = [
      '不花翻译的钱',
      '不产生翻译费用',
      '不花钱',
      '按时长计费',
      '没人说话时不计费',
      '不识别、不上传、不计费',
      '（不翻译）',
      '开箱即用',
      '随时可改、可删、可关',
      '在同一条时间线',
      '在同一时间线',
      '翻译按需开启',
      '实时翻译默认关闭',
      '默认关闭；',
      '默认仅记录',
      '仅记录',
      '免去会前手动选择',
      '无需手动选择',
      '无需提前选语言',
      '等 16 家',
      '内置 24 家',
      ' · ',
    ];

    const files = [
      'lib/pages.dart',
      'lib/onboarding.dart',
      'lib/live_summary_view.dart',
      'lib/mcp_ui.dart',
      'lib/diagnostics_ui.dart',
      'lib/ask_ai_ui.dart',
    ];

    final violations = <String>[];
    for (final rel in files) {
      final f = File(rel);
      if (!f.existsSync()) continue;
      final lines = f.readAsLinesSync();
      for (var i = 0; i < lines.length; i++) {
        final line = lines[i];
        final trimmed = line.trimLeft();
        if (trimmed.startsWith('//') || trimmed.startsWith('///')) continue;
        for (final phrase in forbidden) {
          if (line.contains(phrase)) {
            violations.add('$rel:${i + 1} contains "$phrase"');
          }
        }
      }
    }

    expect(
      violations,
      isEmpty,
      reason: 'Found banned repetitive/defensive copy:\n${violations.join('\n')}',
    );
  });
}
