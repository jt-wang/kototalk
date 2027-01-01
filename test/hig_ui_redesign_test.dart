import 'dart:convert';
import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/fake.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/onboarding.dart';
import 'package:kototalk/pages.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:kototalk/updater.dart';

import 'fakes.dart';

void main() {
  late FakeEngine engine;
  late FakePhone phone;
  late CallSettings settings;
  late Directory dir;
  late Call call;

  setUp(() async {
    engine = FakeEngine();
    phone = FakePhone()..set({...readyPhone, 'mic': true});
    settings = CallSettings(MemoryStorage());
    await settings.load();
    await settings.setCaptureMode(CaptureMode.mic);
    await settings.setSpeechProvider(preset: 'siliconflow', key: 'sk-test');
    await settings.setConsent(true);
    await settings.setTranslate(false);
    dir = Directory.systemTemp.createTempSync('hig_ui_test_');
    call = Call(
      engine: engine,
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (_, _, ctx) => FakeStt(ctx),
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => FakeLlm(const []),
      log: (_) {},
    );
  });

  tearDown(() {
    call.dispose();
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  AppUpdater makeUpdaterWithV060() {
    final client = MockClient((_) async {
      return http.Response(
        jsonEncode([
          {
            'tag_name': 'v0.6.0',
            'draft': false,
            'prerelease': false,
            'body': '优化收音稳定性，修复字幕同步。',
            'html_url': 'https://github.com/jt-wang/kototalk/releases/tag/v0.6.0',
            'assets': [
              {
                'name': 'KotoTalk-v0.6.0-android-arm64-v8a.apk',
                'browser_download_url': 'https://example.com/arm64.apk',
              },
            ],
          },
        ]),
        200,
        headers: {'content-type': 'application/json; charset=utf-8'},
      );
    });
    return AppUpdater(
      settings: settings,
      client: client,
      currentVersion: '0.5.0',
      isDevBuild: false,
    );
  }

  testWidgets('Home keeps 3-tab bar, removes mode pill and sparkle, and shows dismissible update banner', (tester) async {
    final updater = makeUpdaterWithV060();
    await tester.runAsync(() => updater.checkNow());

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: HomePage(
          native: phone,
          settings: settings,
          call: call,
          updater: updater,
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('nav-tab-talk')), findsOneWidget);
    expect(find.byKey(const ValueKey('nav-tab-records')), findsOneWidget);
    expect(find.byKey(const ValueKey('nav-tab-settings')), findsOneWidget);
    expect(find.byKey(const ValueKey('hero-start-button')), findsOneWidget);
    expect(find.text('开始记录'), findsOneWidget);
    expect(find.byKey(const ValueKey('pill-mode-lang')), findsNothing);
    expect(find.text('仅记录'), findsNothing);
    expect(find.byKey(const ValueKey('home-appbar-ask-ai')), findsNothing);
    expect(find.byKey(const ValueKey('home-update-banner')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('home-update-banner-dismiss')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('home-update-banner')), findsNothing);
    expect(settings.updateDismissedVersion, '0.6.0');
  });

  testWidgets('RunningView hides通话功能开关 in plain meeting mode and toggles translation on demand', (tester) async {
    await tester.runAsync(() async {
      await call.start();
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: Scaffold(
          body: RunningView(call: call, settings: settings, phone: phone),
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('live-translate-toggle')), findsOneWidget);
    expect(find.byKey(const ValueKey('live-parts-sheet-btn')), findsNothing);

    await tester.tap(find.byKey(const ValueKey('live-translate-toggle')));
    await tester.pumpAndSettle();
    expect(settings.translate, isTrue);
    expect(find.byKey(const ValueKey('live-lang-pill')), findsOneWidget);
  });

  testWidgets('Settings main screen has 3 calm cards and 10 rows with progressive drill-down subpages', (tester) async {
    final updater = makeUpdaterWithV060();
    await tester.runAsync(() => updater.checkNow());

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: SettingsPage(
          settings: settings,
          phone: phone,
          memory: call.memory,
          updater: updater,
          onReplayOnboarding: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('通用'), findsOneWidget);
    expect(find.text('收音场景'), findsOneWidget);
    expect(find.text('语言和翻译'), findsOneWidget);
    expect(find.text('悬浮字幕'), findsOneWidget);
    expect(find.text('锁屏实时查看'), findsOneWidget);
    expect(find.text('外观'), findsOneWidget);
    expect(find.text('模型'), findsOneWidget);
    expect(find.text('提供方'), findsOneWidget);
    expect(find.text('识别模型'), findsOneWidget);
    expect(find.text('语言模型'), findsOneWidget);

    // No noisy flat developer rows on main Settings screen.
    expect(find.text('允许发送语音'), findsNothing);
    expect(find.text('允许发送文字'), findsNothing);
    expect(find.text('服务地址'), findsNothing);
    expect(find.text('锁屏卡片'), findsNothing);

    final dataGroup = find.text('数据');
    await tester.scrollUntilVisible(dataGroup, 200);
    expect(dataGroup, findsOneWidget);
    expect(find.text('个人记忆'), findsOneWidget);
    expect(find.text('外部连接'), findsOneWidget);

    // Open 检查更新 subpage and verify website/contact/update entries.
    final aboutRow = find.byKey(const ValueKey('settings-about-updates'));
    await tester.scrollUntilVisible(aboutRow, 200);
    await tester.ensureVisible(aboutRow);
    await tester.pumpAndSettle();
    expect(find.text('关于'), findsOneWidget);
    expect(find.text('开发者选项'), findsOneWidget);
    await tester.tap(aboutRow);
    await tester.pumpAndSettle();
    expect(find.text('检查更新'), findsOneWidget);
    expect(find.text('自动检查更新'), findsOneWidget);
    expect(find.text('源代码'), findsOneWidget);
    expect(find.text('kototalk.jingtao.io'), findsOneWidget);
    expect(find.text('@thejingtao'), findsOneWidget);
    expect(find.text('hi@jingtao.io'), findsOneWidget);
    await tester.scrollUntilVisible(find.text('开源许可'), 200);
    expect(find.text('重新引导'), findsOneWidget);
    expect(find.text('开源许可'), findsOneWidget);
  });

  testWidgets('SpeechSettingsPage auto-enables consent on key save and collapses advanced config', (tester) async {
    final fresh = CallSettings(MemoryStorage());
    await fresh.load();
    await fresh.setSpeechProvider(preset: 'siliconflow', key: '');
    await fresh.setConsent(false);

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: SpeechSettingsPage(settings: fresh),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('服务地址'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('speech-advanced-toggle')));
    await tester.pumpAndSettle();
    expect(find.text('服务地址'), findsOneWidget);

    await tester.enterText(
      find.byKey(const ValueKey('speech-api-key-field')),
      'sk-valid-cloud-key',
    );
    await tester.tap(find.byKey(const ValueKey('speech-api-key-save')));
    await tester.pumpAndSettle();
    expect(fresh.effectiveSpeechKey, 'sk-valid-cloud-key');
    expect(fresh.consent, isTrue);
  });

  testWidgets('Onboarding is 2 steps with visual demo and minimal setup', (tester) async {
    final fresh = CallSettings(MemoryStorage());
    await fresh.load();

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: OnboardingFlowPage(
          native: phone,
          settings: fresh,
          call: call,
          onFinished: () {},
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('开会、通话'), findsOneWidget);
    expect(find.text('开始使用'), findsOneWidget);
    expect(find.text('先逛逛'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('onboarding-primary-btn')));
    await tester.pumpAndSettle();
    expect(find.text('只需两项准备'), findsOneWidget);
    expect(find.text('麦克风权限'), findsOneWidget);
    expect(find.text('用 ChatGPT 登录'), findsOneWidget);
    expect(find.text('分别配置语音和 AI'), findsOneWidget);
    expect(find.text('个人记忆'), findsNothing);
    expect(find.text('进入 KotoTalk'), findsOneWidget);
  });

  testWidgets('Full Home canvas tap starts recording immediately and VoIP call shows one-tap prompt', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: HomePage(native: phone, settings: settings, call: call),
      ),
    );
    await tester.pumpAndSettle();

    // Tapping empty space on the Home canvas starts recording.
    expect(find.byKey(const ValueKey('hero-start-canvas')), findsOneWidget);
    await tester.runAsync(() async {
      await tester.tapAt(const Offset(40, 200));
      await Future<void>.delayed(const Duration(milliseconds: 80));
    });
    await tester.pumpAndSettle();
    expect(call.running, isTrue);

    await tester.runAsync(() async {
      await call.stop();
    });
    await tester.pumpAndSettle();
    expect(call.running, isFalse);

    // Emit VoIP call detected event for 微信.
    phone.eventsOut.add({
      'event': 'state',
      ...readyPhone,
      'mic': true,
      'inPhoneCall': false,
      'inVoipCall': true,
      'activeCallApp': '微信',
    });
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('call-detected-strip')), findsOneWidget);
    expect(find.text('检测到微信通话'), findsOneWidget);
    expect(find.byKey(const ValueKey('call-detected-start')), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('call-detected-dismiss')));
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('call-detected-strip')), findsNothing);
  });
}
