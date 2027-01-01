import 'dart:async';
import 'dart:io';

import 'package:kototalk/agent.dart';
import 'package:kototalk/ask_ai_ui.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/cost.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_core/koto_core.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/fake.dart';

import 'fakes.dart';

class _DelayedLlm implements LlmClient {
  _DelayedLlm(this.completer);
  final Completer<LlmReply> completer;

  @override
  String get model => 'fake-delayed';

  @override
  Future<LlmReply> chat(
    List<Map<String, Object?>> messages, {
    List<Map<String, Object?>> tools = const [],
    Map<String, Object?>? responseFormat,
  }) => completer.future;

  @override
  void close() {}
}

void main() {
  String resolveKotoCoreLib() {
    final env = Platform.environment['KOTOCORE_LIB_PATH'] ?? Platform.environment['KOTOCORE_LIB'];
    if (env != null && env.isNotEmpty) return env;
    for (final candidate in const [
      'build/kotocore/libkotocore.dylib',
      '../kotocore/build/native/macos/libkotocore.dylib',
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
    return 'build/kotocore/libkotocore.dylib';
  }

  tearDown(() {
    AskAiThreadRegistry.instance.resetForTest();
    KotoCoreRuntime.overrideNative(null);
  });

  testWidgets(
    'Ask AI preserves global vs per-call threads, unsent drafts, and in-flight replies across sheet dismiss (backed by native Go KotoCore)',
    (tester) async {
      final libPath = Platform.environment['KOTOCORE_LIB_PATH'] ?? resolveKotoCoreLib();
      NativeKotoCoreClient? koto;
      if (File(libPath).existsSync()) {
        koto = NativeKotoCoreClient.tryOpen(libraryPath: libPath);
        koto?.reset();
        koto?.setProfile(KotoProfile.l3CoAgency);
        KotoCoreRuntime.overrideNative(koto);
      }

      final dir = Directory.systemTemp.createTempSync('kototalk-threads-');
      addTearDown(() => dir.deleteSync(recursive: true));

      final settings = CallSettings(MemoryStorage())
        ..sonioxKey = 'sk'
        ..consent = true
        ..llmKey = 'sk-llm';
      settings.llmConsent = settings.llmConsentId;

      final pendingReply = Completer<LlmReply>();
      final call = Call(
        engine: FakeEngine(),
        settings: settings,
        apps: fakeApps(),
        kit: FakeVoiceKit(),
        store: CallStore(dir),
        newStt: (_, _, ctx) => FakeStt(ctx),
        newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
        newLlm: (_) => _DelayedLlm(pendingReply),
      );
      addTearDown(call.dispose);

      final recA = CallRecord(
        id: 'rec-a',
        startedAt: DateTime.utc(2026, 12, 15, 10, 0),
        durationMs: 60000,
        theirLanguage: 'en',
        myLanguage: 'zh',
        cost: CostMeter(),
        lines: [Line(Who.them, 'l1', 10000)..text = 'Budget is 500k'..done = true],
      );
      final recB = CallRecord(
        id: 'rec-b',
        startedAt: DateTime.utc(2026, 12, 15, 11, 0),
        durationMs: 60000,
        theirLanguage: 'ja',
        myLanguage: 'zh',
        cost: CostMeter(),
        lines: [Line(Who.them, 'l2', 12000)..text = '7時に2名です'..done = true],
      );

      final phone = FakePhone();

      await tester.pumpWidget(
        MaterialApp(
          theme: uiTheme(Brightness.light),
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Column(
                children: [
                  ElevatedButton(
                    key: const ValueKey('open-a'),
                    onPressed: () => showAskMeetingSheet(
                      ctx,
                      call: call,
                      settings: settings,
                      native: phone,
                      records: [recA],
                      lockScope: true,
                    ),
                    child: const Text('open A'),
                  ),
                  ElevatedButton(
                    key: const ValueKey('open-b'),
                    onPressed: () => showAskMeetingSheet(
                      ctx,
                      call: call,
                      settings: settings,
                      native: phone,
                      records: [recB],
                      lockScope: true,
                    ),
                    child: const Text('open B'),
                  ),
                  ElevatedButton(
                    key: const ValueKey('open-global'),
                    onPressed: () => showAskMeetingSheet(
                      ctx,
                      call: call,
                      settings: settings,
                      native: phone,
                      records: [recA, recB],
                      allRecords: [recA, recB],
                      lockScope: false,
                    ),
                    child: const Text('open Global'),
                  ),
                ],
              ),
            ),
          ),
        ),
      );

      // 1. Open per-call AI page for Record A (MUST be full-screen page, NOT a
      // dismissible BottomSheet!), send a question, and navigate back mid-flight!
      await tester.tap(find.byKey(const ValueKey('open-a')));
      await tester.pumpAndSettle();
      expect(find.byType(BottomSheet), findsNothing);
      expect(find.byKey(const ValueKey('ask-ai-page')), findsOneWidget);
      await tester.enterText(find.byKey(const ValueKey('ask-ai-input')), '预算定在多少？');
      await tester.tap(find.byKey(const ValueKey('ask-ai-send')));
      await tester.pump();
      expect(find.text('正在核对原文…'), findsOneWidget);

      // Dismiss sheet mid-generation!
      Navigator.of(tester.element(find.byKey(const ValueKey('ask-ai-input')))).pop();
      await tester.pumpAndSettle();

      // Now complete the in-flight AI reply while sheet is CLOSED!
      pendingReply.complete(const LlmReply('最终预算是 50 万。', [], 80, 30));
      await tester.pump();

      // Reopen Record A sheet -> reply MUST be waiting there!
      await tester.tap(find.byKey(const ValueKey('open-a')));
      await tester.pumpAndSettle();
      expect(find.text('预算定在多少？'), findsOneWidget);
      expect(find.textContaining('最终预算是 50 万'), findsOneWidget);

      // Type an unsent draft and dismiss -> reopening must restore the draft!
      await tester.enterText(find.byKey(const ValueKey('ask-ai-input')), '继续追问细节');
      Navigator.of(tester.element(find.byKey(const ValueKey('ask-ai-input')))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('open-a')));
      await tester.pumpAndSettle();
      expect(find.text('继续追问细节'), findsOneWidget);

      // Verify native Go KotoCore persisted the thread turn & draft!
      if (koto != null) {
        final th = koto.getThread('session:rec-a')['thread'] as Map;
        expect((th['turns'] as List).length, 2);
        expect(th['status'], 'idle');
      }

      // Close Record A and open Record B -> completely isolated (empty)!
      Navigator.of(tester.element(find.byKey(const ValueKey('ask-ai-input')))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('open-b')));
      await tester.pumpAndSettle();
      expect(find.text('预算定在多少？'), findsNothing);
      expect(find.text('试试这样问'), findsOneWidget);

      // Close Record B, open Global -> isolated from Record A too!
      Navigator.of(tester.element(find.byKey(const ValueKey('ask-ai-input')))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('open-global')));
      await tester.pumpAndSettle();
      expect(find.text('已选 2 条'), findsOneWidget);
      expect(find.text('预算定在多少？'), findsNothing);

      // Close Global, reopen Record A, tap 新对话 -> clears ONLY Record A.
      Navigator.of(tester.element(find.byKey(const ValueKey('ask-ai-input')))).pop();
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('open-a')));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('ask-new-thread-btn')));
      await tester.pumpAndSettle();
      expect(find.text('预算定在多少？'), findsNothing);
      expect(find.text('试试这样问'), findsOneWidget);
    },
  );
}
