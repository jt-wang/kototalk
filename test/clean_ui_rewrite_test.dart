import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/fake.dart';
import 'package:kototalk/agent.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/cost.dart';
import 'package:kototalk/gateway.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/onboarding.dart';
import 'package:kototalk/pages.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';

import 'fakes.dart';

void main() {
  late FakeEngine engine;
  late FakePhone phone;
  late CallSettings settings;
  late Directory dir;
  late List<FakeStt> them;
  late List<FakeStt> me;
  late List<LlmReply> replies;
  late Call call;

  setUp(() async {
    engine = FakeEngine();
    phone = FakePhone();
    settings = CallSettings(MemoryStorage());
    await settings.load();
    await settings.setSpeechProvider(preset: 'siliconflow', key: 'sk-test');
    await settings.setConsent(true);
    await settings.setTranslate(false);
    await settings.setLlm(
      preset: 'deepseek',
      baseUrl: 'https://api.deepseek.com/v1',
      model: 'deepseek-chat',
      key: 'sk-llm',
    );
    await settings.setLlmConsent(true);
    dir = Directory.systemTemp.createTempSync('clean_ui_rewrite_');
    them = [];
    me = [];
    replies = [
      LlmReply(
        jsonEncode({
          'topic': '周二发布回归核对',
          'key_points': ['发布前完成登录页和支付回调回归测试', 'API 限流暂按每分钟 120 次配置'],
          'decisions': ['先观察一天监控再放量'],
          'action_items': [
            {'task': '核对接口限流阈值', 'owner': '我', 'due': '周二前'},
          ],
          'open_questions': const <String>[],
          'suggested_questions': ['灰度比例是否先从 10% 起步？'],
        }),
        const [],
        120,
        60,
      ),
    ];
    call = Call(
      engine: engine,
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (s, side, context) {
        final f = FakeStt(context);
        if (side == Side.them) {
          them.add(f);
        } else {
          me.add(f);
        }
        return f;
      },
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => FakeLlm(replies),
      log: (_) {},
    );
  });

  tearDown(() {
    call.dispose();
    dir.deleteSync(recursive: true);
  });

  CallRecord sampleRecord(String id, String title) => CallRecord(
    id: id,
    startedAt: DateTime(2026, 12, 10, 14, int.parse(id)),
    durationMs: 90000,
    theirLanguage: 'zh',
    myLanguage: 'zh',
    lines: [
      Line(Who.them, 't1', 1000, endMs: 2500)
        ..text = title
        ..language = 'zh'
        ..done = true,
    ],
    cost: CostMeter(),
  );

  testWidgets('Clean Home removes history list & cluttered CTAs and uses calm 3-tab nav', (tester) async {
    await tester.runAsync(() async {
      await call.store.save(sampleRecord('1', '产品周会演示'));
      await call.store.save(sampleRecord('2', '测试核对通话'));
    });
    phone.set(readyPhone);

    for (final brightness in [Brightness.light, Brightness.dark]) {
      tester.view
        ..physicalSize = const Size(320, 700)
        ..devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: uiTheme(brightness),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.3),
              ),
              child: child!,
            ),
            home: HomePage(native: phone, settings: settings, call: call),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 80));
      });
      await tester.pumpAndSettle();

      // Single hero start action + full-canvas tap, zero mode pill.
      expect(find.byKey(const ValueKey('hero-start-canvas')), findsOneWidget);
      expect(find.byKey(const ValueKey('hero-start-button')), findsOneWidget);
      expect(find.byKey(const ValueKey('pill-mode-lang')), findsNothing);
      expect(find.byKey(const ValueKey('home-appbar-ask-ai')), findsNothing);
      expect(find.text('开始'), findsOneWidget);
      expect(find.text('记录'), findsOneWidget);
      expect(find.text('设置'), findsOneWidget);

      // No history list or extra competing buttons on Home.
      expect(find.byKey(const ValueKey('recent-call-1')), findsNothing);
      expect(find.byKey(const ValueKey('recent-call-2')), findsNothing);
      expect(find.text('最近对话'), findsNothing);
      expect(find.byKey(const ValueKey('hero-dial-phone-button')), findsNothing);
      expect(find.byKey(const ValueKey('pill-parts')), findsNothing);
      expect(tester.takeException(), isNull);
    }

    // History lives cleanly in the 记录 tab.
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('nav-tab-records')));
      await tester.pump();
      await Future<void>.delayed(const Duration(milliseconds: 150));
    });
    await tester.pumpAndSettle();
    expect(find.textContaining('测试核对通话'), findsWidgets);
  });

  testWidgets('Unified Live Timeline shows transcript and live summary inline without tab switching', (tester) async {
    tester.view
      ..physicalSize = const Size(411, 860)
      ..devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    phone.set(readyPhone);
    await settings.setCaptureMode(CaptureMode.mic);

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: Scaffold(
          body: RunningView(call: call, settings: settings, phone: phone),
        ),
      ),
    );
    await tester.runAsync(() => call.start());
    await tester.pump();

    // No segmented tab switching between transcript and summary.
    expect(find.byKey(const ValueKey('live-tab-summary')), findsNothing);
    expect(find.byKey(const ValueKey('live-tab-transcript')), findsNothing);
    expect(find.byKey(const ValueKey('unified-live-timeline')), findsOneWidget);

    // Emit speech energy on mic (`AudioBlock(me, them)`) & 3 finalized turns.
    for (var i = 0; i < 10; i++) {
      engine.audioOut.add(AudioBlock(tone(), hush()));
    }
    await tester.pump();
    me.single.say('周二发布前，确认登录页和支付回调回归测试。', language: 'zh');
    me.single.say('好，我同时核对 API 限流配置。', language: 'zh');
    me.single.say('先按每分钟 120 次配置，观察一天后再决定。', language: 'zh');
    await tester.pump();
    await tester.runAsync(() => call.refreshLiveSummary());
    await tester.pumpAndSettle();

    expect(call.liveSummary?.current, isNotNull);
    // Spoken turns AND live summary + coaching question appear inline together!
    expect(find.textContaining('先按每分钟 120 次配置'), findsWidgets);
    expect(find.byKey(const ValueKey('live-summary-inline-card')), findsOneWidget);
    expect(find.text('周二发布回归核对'), findsOneWidget);
    expect(find.byKey(const ValueKey('live-coaching-inline-card')), findsOneWidget);
    expect(find.textContaining('灰度比例是否先从 10% 起步'), findsOneWidget);

    await tester.runAsync(() => call.stop());
    await tester.pump();
  });

  testWidgets('OnboardingFlowPage is a crisp 2-step flow with generic synthetic copy', (tester) async {
    final freshSettings = CallSettings(MemoryStorage());
    await freshSettings.load();
    var finished = false;

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: OnboardingFlowPage(
          native: phone,
          settings: freshSettings,
          call: call,
          onFinished: () => finished = true,
        ),
      ),
    );

    // Step 1: Welcome
    expect(find.textContaining('开会、通话'), findsOneWidget);
    expect(find.text('开始使用'), findsOneWidget);
    expect(find.textContaining('登录页和支付回调回归测试'), findsOneWidget);
    expect(find.textContaining('步骤 1 / 6'), findsNothing);

    // Step 1 -> Step 2 (Mic + voice/AI connect)
    await tester.tap(find.byKey(const ValueKey('onboarding-primary-btn')));
    await tester.pumpAndSettle();
    expect(find.text('只需两项准备'), findsOneWidget);
    expect(find.text('进入 KotoTalk'), findsOneWidget);

    // Finish on Step 2!
    await tester.tap(find.byKey(const ValueKey('onboarding-primary-btn')));
    await tester.pumpAndSettle();
    expect(finished, isTrue);
    expect(freshSettings.onboardingCompleted, isTrue);
    expect(freshSettings.captureMode, CaptureMode.mic);
    expect(freshSettings.translate, isFalse);
  });

  testWidgets('Plain-language Settings hides gateway jargon inside AdvancedExperimentsPage', (tester) async {
    final gw = PixelGatewayServer(
      localEngine: engine,
      token: '123456',
      deviceName: 'Test Gateway',
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: SettingsPage(
          settings: settings,
          phone: phone,
          gatewayServer: gw,
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Top-level Voxt iOS 4-section layout visible, developer items tucked under 开发者选项.
    expect(find.text('通用'), findsOneWidget);
    expect(find.text('模型'), findsOneWidget);
    expect(find.text('数据'), findsOneWidget);
    expect(find.text('作为 iPhone 网关运行'), findsNothing);
    expect(find.textContaining('通话网关'), findsNothing);
    expect(find.textContaining('免 Root 只读探针'), findsNothing);

    // 开发者选项 is directly accessible without 7-tap unlock.
    final dev = find.byKey(const ValueKey('settings-developer-options'));
    await tester.scrollUntilVisible(dev, 400);
    await tester.ensureVisible(dev);
    await tester.pumpAndSettle();
    expect(find.text('关于'), findsOneWidget);
    await tester.tap(dev);
    await tester.pumpAndSettle();

    expect(find.text('开发者选项'), findsOneWidget);
    expect(find.text('作为 iPhone 网关运行'), findsOneWidget);
  });
}
