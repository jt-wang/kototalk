import 'dart:io';

import 'package:kototalk/agent.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/cost.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/pages.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/fake.dart';

import 'fakes.dart';

void main() {
  testWidgets(
    'VoiceCore Grounded Agent Eval (kototalk): #tag persistence, <reason> + [[cite:...]] parsing, and click-to-highlight jump',
    (tester) async {
      final dir = Directory.systemTemp.createTempSync('ct_voicecore_eval');
      addTearDown(() => dir.deleteSync(recursive: true));

      final engine = FakeEngine();
      final phone = FakePhone();
      final settings = CallSettings(MemoryStorage())
        ..sonioxKey = 'k'
        ..consent = true
        ..llmKey = 'sk-test';
      settings.llmConsent = settings.llmConsentId;
      final store = CallStore(dir);

      final call = Call(
        engine: engine,
        settings: settings,
        apps: fakeApps(),
        kit: FakeVoiceKit(),
        store: store,
        newStt: (s, side, ctx) => FakeStt(ctx),
        newTts: (s, voice, lang, {speed = 1.0}) => FakeTts(),
        newLlm: (s) => FakeLlm([
          const LlmReply(
            '<reason>先核对预算表态，再确认签字节点。</reason>\n'
            '最终预算锁定在 50 万 [[cite:call-1|00:45|预算锁定在 50 万]]。',
            [],
            120,
            60,
          ),
        ]),
      );
      addTearDown(call.dispose);

      final rec = CallRecord(
        id: 'call-1',
        startedAt: DateTime.utc(2026, 12, 14, 10, 0),
        durationMs: 120000,
        theirLanguage: 'en',
        myLanguage: 'zh',
        cost: CostMeter(),
        lines: [
          Line(Who.them, 'l1', 10000)
            ..text = 'Welcome everyone'
            ..translation = '欢迎大家',
          Line(Who.them, 'l2', 45000)
            ..text = 'Budget is locked at 500k'
            ..translation = '预算锁定在 50 万',
        ],
      );
      await tester.runAsync(() => store.save(rec));

      await tester.pumpWidget(
        MaterialApp(
          theme: uiTheme(Brightness.light),
          home: RecordPage(
            record: rec,
            call: call,
            settings: settings,
            native: phone,
          ),
        ),
      );

      // 1. Add and persist #周会 tag via VoiceCore tag normalization.
      await tester.tap(find.byKey(const ValueKey('record-add-tag')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('record-tag-option-周会')));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('保存标签'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(rec.tags, contains('周会'));
      expect(find.text('#周会'), findsOneWidget);

      // 2. Ask AI inside RecordPage -> verify <reason> + [[cite:...]] parsed cleanly.
      await tester.tap(find.byKey(const ValueKey('record-ask-ai')));
      await tester.pumpAndSettle();
      await tester.enterText(
        find.byKey(const ValueKey('ask-ai-input')),
        '预算最终定在多少？',
      );
      await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
      await tester.pumpAndSettle();

      expect(find.textContaining('[[cite:'), findsNothing);
      expect(find.textContaining('<reason>'), findsNothing);
      expect(find.byKey(const ValueKey('ask-reason-toggle')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('ask-reason-toggle')));
      await tester.pumpAndSettle();
      expect(find.textContaining('先核对预算表态'), findsOneWidget);

      // 3. Tap grounded citation -> closes sheet and highlights turn on RecordPage.
      final citeKey = const ValueKey('ask-cite-call-1-45000');
      expect(find.byKey(citeKey), findsOneWidget);
      await tester.tap(find.byKey(citeKey));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('record-citation-banner')), findsOneWidget);
      expect(find.textContaining('[00:45]'), findsOneWidget);
    },
  );
}
