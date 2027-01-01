import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/fake.dart';
import 'package:kototalk/agent.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/cost.dart';
import 'package:kototalk/live_summary.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/memory.dart';
import 'package:kototalk/pages.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';

import 'fakes.dart';

Uint8List _constantLoudPcm(int ms, {int amplitude = 6000}) {
  final samples = 16 * ms;
  final data = ByteData(samples * 2);
  for (var i = 0; i < samples; i++) {
    // Alternating high-amplitude square-ish tone -> stationary floor > -32 dBFS, DR ~ 0 dB.
    final v = (i % 4 < 2) ? amplitude : -amplitude;
    data.setInt16(i * 2, v, Endian.little);
  }
  return data.buffer.asUint8List();
}

void main() {
  group('1. Domestic Chinese + Global LLM Presets & JSON Fallback', () {
    test('all major Chinese and global presets have valid https endpoints and prices', () {
      final ids = llmPresets.map((p) => p.id).toSet();
      expect(
        ids,
        containsAll([
          'deepseek',
          'qwen_cn',
          'doubao',
          'zhipu',
          'moonshot',
          'minimax',
          'siliconflow',
          'qwen',
          'openai',
        ]),
      );
      for (final p in llmPresets) {
        expect(p.detail, isNotEmpty, reason: p.id);
        if (llmMetaFor(p.id).keyOptional) continue;
        final uri = OpenAiCompatibleClient.endpoint(p.baseUrl);
        expect(uri.scheme, 'https', reason: '${p.id} must use https');
        expect(uri.path, endsWith('/chat/completions'), reason: p.id);
        expect(llmPriceOf(p.model), isNotNull, reason: '${p.id} (${p.model}) price');
      }
    });

    test('OpenAiCompatibleClient retries once without response_format on HTTP 400', () async {
      final sentBodies = <Map<String, dynamic>>[];
      final mockClient = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        sentBodies.add(body);
        if (body.containsKey('response_format')) {
          return http.Response(
            jsonEncode({'error': {'message': 'response_format not supported'}}),
            400,
          );
        }
        return http.Response(
          jsonEncode({
            'choices': [
              {
                'message': {'content': '{"ok":true}'},
              },
            ],
            'usage': {'prompt_tokens': 12, 'completion_tokens': 6},
          }),
          200,
          headers: {'content-type': 'application/json'},
        );
      });

      final llm = OpenAiCompatibleClient(
        baseUrl: 'https://ark.cn-beijing.volces.com/api/v3',
        apiKey: 'test-key',
        model: 'ep-20260101-abc',
        client: mockClient,
      );
      final reply = await llm.chat(
        [
          {'role': 'system', 'content': 'Output JSON'},
          {'role': 'user', 'content': 'hi'},
        ],
        responseFormat: const {'type': 'json_object'},
      );
      expect(sentBodies, hasLength(2));
      expect(sentBodies[0].containsKey('response_format'), isTrue);
      expect(sentBodies[1].containsKey('response_format'), isFalse);
      expect(reply.text, '{"ok":true}');
      expect(reply.inputTokens, 12);
    });

    testWidgets('SettingsPage lets user pick Doubao and edit Ark endpoint ID', (tester) async {
      final settings = CallSettings(MemoryStorage());
      final phone = FakePhone();
      await tester.pumpWidget(
        MaterialApp(
          theme: uiTheme(Brightness.light),
          home: SettingsPage(settings: settings, phone: phone),
        ),
      );
      final providerCell = find.byKey(const ValueKey('settings-llm-provider'));
      await tester.tap(providerCell);
      await tester.pumpAndSettle();
      await tester.tap(find.text('当前模型'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('choice-doubao')));
      await tester.pumpAndSettle();
      expect(settings.llmPreset, 'doubao');
      expect(settings.llmBaseUrl, 'https://ark.cn-beijing.volces.com/api/v3');

      final modelCell = find.byKey(const ValueKey('settings-llm-model'));
      await tester.ensureVisible(modelCell);
      await tester.pumpAndSettle();
      await tester.tap(modelCell);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.byType(TextField),
        ),
        'ep-20261230-demo',
      );
      await tester.tap(
        find.descendant(
          of: find.byType(AlertDialog),
          matching: find.text('保存'),
        ),
      );
      await tester.pumpAndSettle();
      expect(settings.llmModel, 'ep-20261230-demo');
    });
  });

  group('2. Progressive Categorized User Memory & Post-Call Reflection', () {
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('mem_v020'));
    tearDown(() => dir.deleteSync(recursive: true));

    test('persists category, loads legacy JSON safely, and formats promptBlock', () async {
      final file = File('${dir.path}/memory.json');
      await file.writeAsString(
        jsonEncode({
          'on': true,
          'next': 2,
          'items': [
            {'id': 1, 't': '旧记录没有分类', 'at': '2026-12-01T00:00:00.000'},
          ],
        }),
      );
      final mem = Memory(file);
      await mem.load();
      expect(mem.items.single.category, MemoryCategory.fact);

      await mem.remember('做跨端语音产品经理', category: MemoryCategory.profile);
      await mem.remember('技术架构理解快', category: MemoryCategory.strength);
      await mem.remember('容易忘问付款账期', category: MemoryCategory.watchout);

      final reloaded = Memory(file);
      await reloaded.load();
      expect(reloaded.grouped.keys, containsAll([
        MemoryCategory.profile,
        MemoryCategory.strength,
        MemoryCategory.watchout,
        MemoryCategory.fact,
      ]));
      final block = reloaded.promptBlock();
      expect(block, contains('[身份与工作]'));
      expect(block, contains('[强项]'));
      expect(block, contains('[弱点与易忽略点]'));
      expect(block, contains('容易忘问付款账期'));
    });

    test('reflectOnUserMemory saves categorized insights and respects memory.on=false', () async {
      final file = File('${dir.path}/memory.json');
      final mem = Memory(file);
      final llm = FakeLlm([
        LlmReply(
          jsonEncode({
            'updates': [
              {'text': '负责日本市场 B2B 拓展', 'category': 'profile', 'replaces': null},
              {'text': '谈判时容易忽略交付SLA条款', 'category': 'watchout', 'replaces': null},
            ],
          }),
          const [],
          120,
          45,
        ),
      ]);
      const turns = [
        Turn(Who.me, '我们团队主要跑日本 B2B 客户。', '', 1000),
        Turn(Who.them, '明白，下个月可以开始试点。', '', 2000),
        Turn(Who.me, '太好了，那我们就定下周五启动。', '', 3000),
        Turn(Who.them, '好的，没问题。', '', 4000),
      ];
      final count = await reflectOnUserMemory(
        client: llm,
        memory: mem,
        turns: turns,
        language: 'zh',
        callId: 'c-100',
        onUsage: (_, _, _) {},
      );
      expect(count, 2);
      expect(mem.items[0].category, MemoryCategory.profile);
      expect(mem.items[1].category, MemoryCategory.watchout);
      expect(mem.items[1].createdIn, 'c-100');
      expect('${llm.asked.single.first['content']}', contains('JSON'));

      await mem.setOn(false);
      final countWhenOff = await reflectOnUserMemory(
        client: FakeLlm([const LlmReply('{"updates":[{"text":"不应保存","category":"fact"}]}', [], 10, 5)]),
        memory: mem,
        turns: turns,
        language: 'zh',
        callId: 'c-101',
        onUsage: (_, _, _) {},
      );
      expect(countWhenOff, 0);
      expect(mem.items, hasLength(2));
    });

    testWidgets('MemoryPage shows grouped categories and adds categorized item', (tester) async {
      final mem = Memory(File('${dir.path}/memory.json'));
      final settings = CallSettings(MemoryStorage());
      await tester.runAsync(() async {
        await mem.add('独立开发者', category: MemoryCategory.profile);
        await mem.add('容易忽略定价锚点', category: MemoryCategory.watchout);
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: uiTheme(Brightness.light),
          home: MemoryPage(memory: mem, settings: settings),
        ),
      );
      expect(find.text('AI 对你的了解'), findsOneWidget);
      expect(find.text('身份与工作'), findsOneWidget);
      expect(find.text('弱点与易忽略点'), findsOneWidget);
      expect(find.text('独立开发者'), findsOneWidget);
      expect(find.text('容易忽略定价锚点'), findsOneWidget);

      await tester.tap(find.byKey(const ValueKey('memory-add-btn')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('强项'));
      await tester.pump();
      await tester.enterText(find.byType(TextField), '快速原型落地');
      await tester.runAsync(() async {
        await tester.tap(find.text('保存'));
        await Future<void>.delayed(const Duration(milliseconds: 50));
      });
      await tester.pumpAndSettle();
      expect(
        mem.items.any((i) => i.text == '快速原型落地' && i.category == MemoryCategory.strength),
        isTrue,
      );
    });
  });

  group('3. Non-Translation Record Mode, Live Summary & Adaptive Denoise', () {
    late Directory dir;
    late FakeEngine engine;
    late FakePhone phone;
    late CallSettings settings;
    late List<FakeStt> them;
    late List<FakeStt> me;
    late List<FakeTts> tts;
    late List<FakeLlm> llms;
    late Memory memory;
    late Call call;

    setUp(() {
      dir = Directory.systemTemp.createTempSync('live_v020');
      engine = FakeEngine();
      phone = FakePhone()..set(readyPhone);
      settings = CallSettings(MemoryStorage())
        ..sonioxKey = 'k'
        ..consent = true
        ..llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;
      memory = Memory(File('${dir.path}/memory.json'));
      them = [];
      me = [];
      tts = [];
      llms = [];
      final summaryReply = LlmReply(
        jsonEncode({
          'topic': 'Q1 产品交付排期讨论',
          'key_points': ['下周五先发布内测版'],
          'decisions': ['暂缓移动端离线包'],
          'action_items': [
            {'task': '整理接口文档', 'owner': '林工', 'due': '周三'},
          ],
          'open_questions': ['验收标准是否包含弱网测试'],
          'suggested_questions': ['是否确认了付款账期与违约条款？'],
        }),
        const [],
        200,
        90,
      );
      call = Call(
        engine: engine,
        settings: settings,
        apps: fakeApps(),
        kit: FakeVoiceKit(),
        store: CallStore(dir),
        memory: memory,
        newStt: (s, side, context) {
          final f = FakeStt(context);
          if (side == Side.them) {
            them.add(f);
          } else {
            me.add(f);
          }
          return f;
        },
        newTts: (s, voice, language, {speed = 1.0}) {
          final t = FakeTts();
          tts.add(t);
          return t;
        },
        newLlm: (s) {
          final f = FakeLlm([summaryReply]);
          llms.add(f);
          return f;
        },
        log: (_) {},
      );
    });

    tearDown(() => dir.deleteSync(recursive: true));

    testWidgets('record-only call skips TTS, auto-updates live summary, and triggers denoise pill', (tester) async {
      await tester.runAsync(() async {
        await memory.remember('容易忘问付款账期', category: MemoryCategory.watchout);
      });
      await settings.setTranslate(false);
      await settings.setSpeakForMe(false);

      tester.view
        ..physicalSize = const Size(1080, 2424)
        ..devicePixelRatio = 2.625;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: uiTheme(Brightness.light),
          home: HomePage(native: phone, settings: settings, call: call),
        ),
      );
      await tester.pump();
      expect(find.text('开始记录'), findsOneWidget);
      // No pricing leak on Home.
      expect(find.textContaining('\$0.04'), findsNothing);

      // Start record-only call via Hero Orb.
      await tester.tap(find.byKey(const ValueKey('hero-start-button')));
      await tester.pump();
      expect(call.running, isTrue);
      // Pure record-only call hides voice-injection control bar.
      expect(find.byKey(const ValueKey('call-authority-bar')), findsNothing);
      expect(find.byKey(const ValueKey('live-denoise-pill')), findsNothing);

      // Feed 1.2s of loud stationary noise -> adaptive denoise pill appears.
      for (var i = 0; i < 12; i++) {
        engine.audioOut.add(AudioBlock(_constantLoudPcm(100), hush()));
      }
      await tester.pump();
      expect(call.adaptiveDenoiseActive, isTrue);
      expect(find.byKey(const ValueKey('live-denoise-pill')), findsOneWidget);
      expect(find.text('已开启自适应降噪'), findsOneWidget);

      // Feed speech energy on each side separately so both lazy SttLinks open
      // cleanly past the open-air EchoGate, then emit 3 finalized turns.
      for (var i = 0; i < 6; i++) {
        engine.audioOut.add(AudioBlock(hush(), tone()));
      }
      for (var i = 0; i < 10; i++) {
        engine.audioOut.add(AudioBlock(tone(), hush()));
      }
      await tester.pump();
      // 3 finalized turns trigger LiveSummaryController automatically; ZERO TTS!
      them.single.say('下周五我们先发内测版。', language: 'zh');
      me.single.say('好，离线包先暂缓。', language: 'zh');
      them.single.say('林工周三前整理好接口文档。', language: 'zh');
      await tester.pump();
      await tester.pump();

      expect(tts, isEmpty);
      expect(call.liveSummary?.current, isNotNull);

      // Unified live timeline renders live summary & watchout question inline without tab switching.
      expect(find.byKey(const ValueKey('live-tab-summary')), findsNothing);
      expect(find.byKey(const ValueKey('live-summary-inline-card')), findsOneWidget);
      expect(find.text('Q1 产品交付排期讨论'), findsOneWidget);
      expect(find.textContaining('下周五先发布内测版'), findsOneWidget);
      expect(find.textContaining('暂缓移动端离线包'), findsOneWidget);
      expect(find.textContaining('整理接口文档'), findsOneWidget);
      expect(find.byKey(const ValueKey('live-coaching-inline-card')), findsOneWidget);
      expect(find.textContaining('是否确认了付款账期与违约条款'), findsOneWidget);

      await tester.runAsync(() => call.stop());
      await tester.pump();
    });

    testWidgets('Story-First HomePage 3-tab nav, call-detected strip, Dark mode & 320dp 1.3x zero overflow', (tester) async {
      phone.set({...readyPhone, 'inPhoneCall': true});
      tester.view
        ..physicalSize = const Size(320, 700)
        ..devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.pumpWidget(
        MaterialApp(
          theme: uiTheme(Brightness.dark),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(context).copyWith(
              textScaler: const TextScaler.linear(1.3),
            ),
            child: child!,
          ),
          home: HomePage(native: phone, settings: settings, call: call),
        ),
      );
      await tester.pumpAndSettle();

      // Call detected strip offers one-tap start or dismiss.
      expect(find.byKey(const ValueKey('call-detected-strip')), findsOneWidget);
      expect(find.text('检测到通话中'), findsOneWidget);
      expect(find.byKey(const ValueKey('call-detected-start')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('call-detected-dismiss')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('call-detected-strip')), findsNothing);

      // Zero overflow & zero centered middots in rendered UI.
      expect(tester.takeException(), isNull);
      for (final el in find.byType(RichText).evaluate()) {
        final ro = el.renderObject;
        if (ro is RenderParagraph) {
          final text = ro.text.toPlainText();
          expect(text.contains('·'), isFalse, reason: 'Unexpected middot in: $text');
        }
      }

      // 3-tab bottom navigation switches cleanly.
      await tester.tap(find.byKey(const ValueKey('nav-tab-records')));
      await tester.pumpAndSettle();
      expect(find.text('记录'), findsWidgets);

      await tester.tap(find.byKey(const ValueKey('nav-tab-settings')));
      await tester.pumpAndSettle();
      expect(find.text('设置'), findsWidgets);
    });
  });
}
