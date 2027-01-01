import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_meeting_notes/summary_model.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/fake.dart';
import 'package:koto_voice/koto_voice.dart' show LocalCheck;
import 'package:kototalk/agent.dart';
import 'package:kototalk/ask_ai_ui.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/cost.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/memory.dart';
import 'package:kototalk/pages.dart';
import 'package:kototalk/provider_store.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';

import 'fakes.dart';

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('kototalk-v062-ui-');
  });

  tearDown(() {
    AskAiThreadRegistry.instance.resetForTest();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  testWidgets('RecordPage removes duplicate Ask AI tab, shows dynamic chips, and handles memory nudge undo/edit', (tester) async {
    final mem = Memory(File('${dir.path}/memory.json'));
    await tester.runAsync(() async {
      await mem.load();
      await mem.remember(
        '发布前核对灰度回滚方案',
        category: MemoryCategory.watchout,
        source: MemorySaveSource.postCall,
      );
    });
    addTearDown(mem.dispose);

    final settings = CallSettings(MemoryStorage())
      ..sonioxKey = 'sk'
      ..consent = true
      ..llmKey = 'sk-llm';
    settings.llmConsent = settings.llmConsentId;

    final call = Call(
      engine: FakeEngine(),
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      memory: mem,
      newStt: (_, _, ctx) => FakeStt(ctx),
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => FakeLlm([
        const LlmReply('灰度回滚阈值将在今晚整理完成。', [], 40, 15),
      ]),
    );
    addTearDown(call.dispose);

    final rec = CallRecord(
      id: 'rec-ui-1',
      startedAt: DateTime.utc(2026, 12, 20, 10, 0),
      durationMs: 120000,
      theirLanguage: 'en',
      myLanguage: 'zh',
      cost: CostMeter(),
      lines: [
        Line(Who.me, 'l1', 1000)..text = '今晚整理灰度回滚阈值。'..done = true,
      ],
      minutes: Minutes(
        model: 'fake',
        language: 'zh',
        generatedAt: DateTime.utc(2026, 12, 20, 10, 5),
        suggestedQuestions: const ['灰度回滚条件是什么？', '谁负责上线前核对？'],
        openQuestions: [SummaryItem(text: '测试排期还缺哪项确认', atMs: [1000])],
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: RecordPage(
          record: rec,
          call: call,
          settings: settings,
          native: FakePhone(),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Old duplicate tab and strip button are gone.
    expect(find.byKey(const ValueKey('record-tab-notes')), findsNothing);
    expect(find.byKey(const ValueKey('record-tab-ai')), findsNothing);
    expect(find.byKey(const ValueKey('record-ask-ai')), findsNothing);

    // Persistent bottom dock displays dynamic suggestions (zero hardcoded boilerplate).
    expect(find.byKey(const ValueKey('record-ask-dock')), findsOneWidget);
    expect(find.text('灰度回滚条件是什么？'), findsOneWidget);
    expect(find.text('谁负责上线前核对？'), findsOneWidget);
    expect(find.text('提炼最核心的 3 个结论和潜在风险'), findsNothing);

    // Subtle auto-save memory nudge appears with 修改 and 撤销.
    expect(find.byKey(const ValueKey('memory-nudge-bar')), findsOneWidget);
    expect(find.text('已自动记住（纪要复盘）'), findsOneWidget);
    expect(find.text('发布前核对灰度回滚方案'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('memory-nudge-undo')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('memory-nudge-bar')), findsNothing);
    expect(mem.items, isEmpty);

    // Tapping a dynamic suggestion opens AskAiPage and sends it immediately.
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('record-ask-chip-0')));
      await Future<void>.delayed(const Duration(milliseconds: 100));
    });
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('ask-ai-page')), findsOneWidget);
    expect(find.text('灰度回滚阈值将在今晚整理完成。'), findsOneWidget);
  });

  testWidgets('SettingsPage uses Voxt iOS 4 groups, neutral ProvidersHub, and direct Developer options', (tester) async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    final phone = FakePhone();

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: SettingsPage(settings: settings, phone: phone),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('通用'), findsOneWidget);
    expect(find.text('模型'), findsOneWidget);
    expect(find.text('数据'), findsOneWidget);
    final aboutSection = find.text('关于');
    await tester.scrollUntilVisible(aboutSection, 300);
    expect(aboutSection, findsOneWidget);

    // Neutral unconfigured state (never assumes Soniox or local offline models).
    expect(find.text('都用 Soniox'), findsNothing);
    expect(find.text('你说的用手机本地'), findsNothing);

    // 开发者选项 is directly visible without 7-tap unlock.
    final devRow = find.byKey(const ValueKey('settings-developer-options'));
    await tester.scrollUntilVisible(devRow, 300);
    await tester.ensureVisible(devRow);
    await tester.pumpAndSettle();
    await tester.tap(devRow);
    await tester.pumpAndSettle();
    expect(find.byType(AdvancedExperimentsPage), findsOneWidget);
    expect(find.text('开发者选项'), findsOneWidget);

    await tester.pageBack();
    await tester.pumpAndSettle();

    // Open ProvidersHubPage and verify empty state + add CTA.
    final providersRow = find.byKey(const ValueKey('settings-providers'));
    await tester.scrollUntilVisible(providersRow, -300);
    await tester.ensureVisible(providersRow);
    await tester.pumpAndSettle();
    await tester.tap(providersRow);
    await tester.pumpAndSettle();
    expect(find.text('还没有配置提供方'), findsOneWidget);
    expect(find.byKey(const ValueKey('providers-add-btn')), findsOneWidget);

    // Configure siliconflow and verify it appears cleanly as a single shared peer row.
    await settings.setSpeechProvider(preset: 'siliconflow', key: 'sf-key');
    await settings.setLlm(
      preset: 'siliconflow',
      baseUrl: 'https://api.siliconflow.cn/v1',
      model: 'deepseek-ai/DeepSeek-V3',
      key: 'sf-key',
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('provider-row-siliconflow')), findsOneWidget);
    expect(find.text('硅基流动'), findsOneWidget);
    expect(find.text('语音识别和语言模型共用 Key'), findsOneWidget);
  });

  testWidgets('ProvidersHubPage and active language picker reflect multi-provider coexistence and atomic removal', (tester) async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    final store = settings.providerStore;

    await store.dispatch(
      const SaveLanguageProviderAction(
        presetId: 'deepseek',
        baseUrl: 'https://api.deepseek.com',
        model: 'deepseek-chat',
        key: 'sk-ds',
      ),
    );
    await store.dispatch(
      const SaveLanguageProviderAction(
        presetId: 'fireworks',
        baseUrl: 'https://api.fireworks.ai/inference/v1',
        model: 'accounts/fireworks/models/deepseek-v3p1',
        key: 'sk-fw',
      ),
    );
    await store.dispatch(
      const SelectLanguageModelAction(
        presetId: 'deepseek',
        modelId: 'deepseek-chat',
      ),
    );

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: SettingsPage(settings: settings, phone: FakePhone()),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('2 个已配置'), findsOneWidget);
    expect(find.text('deepseek-chat'), findsOneWidget);

    // Language picker sheet lists both coexisting providers.
    await tester.tap(find.byKey(const ValueKey('settings-llm-provider')));
    await tester.pumpAndSettle();
    expect(find.textContaining('DeepSeek（'), findsOneWidget);
    expect(find.textContaining('Fireworks AI（'), findsOneWidget);
    // Close sheet by tapping outside / popping route.
    Navigator.of(tester.element(find.text('选择语言模型'))).pop();
    await tester.pumpAndSettle();

    // Open ProvidersHubPage and remove deepseek atomically.
    await tester.tap(find.byKey(const ValueKey('settings-providers')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('provider-row-deepseek')), findsOneWidget);
    expect(find.byKey(const ValueKey('provider-row-fireworks')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('provider-remove-deepseek')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('移除'));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('provider-row-deepseek')), findsNothing);
    expect(find.byKey(const ValueKey('provider-row-fireworks')), findsOneWidget);

    // Back on SettingsPage: reconciled to fireworks immediately.
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(find.text('1 个已配置'), findsOneWidget);
    expect(find.text('accounts/fireworks/models/deepseek-v3p1'), findsOneWidget);
  });

  testWidgets('AdvancedExperimentsPage offline recognition picker is provider-neutral', (tester) async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    final local = LocalCheck(FakeVoiceKit());
    addTearDown(local.dispose);

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: AdvancedExperimentsPage(
          settings: settings,
          phone: FakePhone(),
          local: local,
        ),
      ),
    );
    await tester.pumpAndSettle();

    final row = find.byKey(const ValueKey('dev-local-mode'));
    await tester.scrollUntilVisible(row, 300);
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();

    expect(find.text('离线识别方式'), findsOneWidget);
    expect(find.text('仅用云端'), findsOneWidget);
    expect(find.text('都用 Soniox'), findsNothing);
    expect(find.text('你说的用手机本地'), findsNothing);

    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text('我方用本机离线'), findsOneWidget);
    expect(find.text('对方用本机离线'), findsOneWidget);
    expect(find.textContaining('云端识别模型'), findsWidgets);
    expect(find.textContaining('Soniox'), findsNothing);

    Navigator.of(tester.element(find.text('我方用本机离线'))).pop();
    await tester.pumpAndSettle();

    await settings.providerStore.dispatch(
      const SaveSpeechProviderAction(
        presetId: 'siliconflow',
        key: 'sf-demo-key',
      ),
    );
    await tester.pumpAndSettle();

    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.textContaining('硅基流动'), findsWidgets);
    expect(find.textContaining('Soniox'), findsNothing);
  });
}
