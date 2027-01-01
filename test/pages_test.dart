import 'dart:async';
import 'dart:io';

import 'package:kototalk/agent.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/cost.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/memory.dart';
import 'package:kototalk/pages.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_voice/fake.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_meeting_notes/summary_model.dart';

import 'fakes.dart';

void main() {
  late FakeEngine engine;
  late FakePhone phone;
  late CallSettings settings;
  late Directory dir;
  late List<FakeStt> them;
  late List<FakeTts> tts;
  late List<LlmReply> replies;
  LlmException? fail;
  Completer<void>? llmHold;
  late Call call;

  setUp(() {
    engine = FakeEngine();
    phone = FakePhone();
    settings = CallSettings(MemoryStorage())
      ..sonioxKey = 'k'
      ..consent = true;
    dir = Directory.systemTemp.createTempSync('pages_test');
    them = [];
    tts = [];
    replies = [const LlmReply('', [], 100, 10)];
    fail = null;
    llmHold = null;
    call = Call(
      engine: engine,
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (s, side, context) {
        final f = FakeStt(context);
        if (side == Side.them) them.add(f);
        return f;
      },
      newTts: (s, voice, language, {speed = 1.0}) {
        final t = FakeTts();
        tts.add(t);
        return t;
      },
      newLlm: (s) => FakeLlm(replies)
        ..fail = fail
        ..hold = llmHold,
      log: (_) {},
    );
  });

  tearDown(() => dir.deleteSync(recursive: true));

  Widget app() => MaterialApp(
    theme: uiTheme(Brightness.light),
    home: HomePage(native: phone, settings: settings, call: call),
  );

  /// The home page on a phone-sized screen (Pixel 9: 412 by 923).
  Future<void> pumpApp(WidgetTester tester) async {
    tester.view
      ..physicalSize = const Size(1080, 2424)
      ..devicePixelRatio = 2.625;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(app());
  }

  testWidgets('without Shizuku the call cannot start and says why', (
    tester,
  ) async {
    await pumpApp(tester);
    await tester.pump();
    expect(find.text('需要安装 Shizuku'), findsOneWidget);
    // Story-First Hero Orb stays interactive and directs user to Shizuku instead of a dead disabled button.
    await tester.tap(find.byKey(const ValueKey('hero-start-button')));
    await tester.pump();
    expect(call.running, isFalse);
    expect(phone.openedShizuku, 1);

    phone.set(readyPhone);
    await tester.pump();
    expect(find.text('需要安装 Shizuku'), findsNothing);
    await tester.tap(find.byKey(const ValueKey('hero-start-button')));
    await tester.pump();
    expect(call.running, isTrue);
    await tester.runAsync(() => call.stop());
    await tester.pump();
  });

  testWidgets("a suggestion is said only when the user taps 说出去", (
    tester,
  ) async {
    settings.llmKey = 'x';
    settings.llmConsent = settings.llmConsentId;
    replies = [
      const LlmReply(
        '',
        [
          (
            id: 'c1',
            name: 'suggest_reply',
            args: {'say': '来週お送りします。', 'gloss': '下周发给您。', 'why': ''},
          ),
        ],
        300,
        20,
      ),
    ];
    phone.set(readyPhone);
    await pumpApp(tester);
    await tester.pump();
    await tester.tap(find.text('开始通话翻译'));
    await tester.pump();
    expect(find.text('结束'), findsOneWidget);
    expect(find.textContaining('没人说话时不计费'), findsOneWidget);

    for (var i = 0; i < 10; i++) {
      engine.audioOut.add(AudioBlock(hush(), tone()));
    }
    them.single.say('資料はいつ届きますか。', translation: '资料什么时候到？', language: 'ja');
    // They stop talking: the agent's moment.
    for (var i = 0; i < 10; i++) {
      engine.audioOut.add(AudioBlock(hush(), hush()));
    }
    await tester.runAsync(() async {
      for (var i = 0; i < 20 && (call.agent?.busy ?? false); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pump();
    expect(find.text('资料什么时候到？'), findsOneWidget);
    expect(find.text('来週お送りします。'), findsOneWidget);
    expect(tts, isEmpty);

    await tester.tap(find.text('说出去'));
    await tester.pump();
    await tester.pump();
    expect(tts.single.texts, ['来週お送りします。']);
    expect(engine.spoken, isNotEmpty);
    expect(find.text('说出去'), findsNothing);
    // Said, which is the usual for the user's lines: no status under it.
    expect(find.text('下周发给您。'), findsOneWidget);
    expect(find.text('正在说…'), findsNothing);

    await tester.runAsync(() => call.stop());
    await tester.pump();
  });

  testWidgets('a declined suggestion shows on the call page and in the log', (
    tester,
  ) async {
    settings.llmKey = 'x';
    settings.llmConsent = settings.llmConsentId;
    replies = [
      const LlmReply(
        '',
        [
          (
            id: 'c1',
            name: 'suggest_reply',
            args: {'say': '来週お送りします。', 'gloss': '下周发给您。', 'why': ''},
          ),
          (id: 'c2', name: 'tell_user', args: {'text': '对方在问资料'}),
        ],
        300,
        20,
      ),
      const LlmReply('', [], 10, 1),
    ];
    phone.set(readyPhone);
    await pumpApp(tester);
    await tester.pump();
    await tester.tap(find.text('开始通话翻译'));
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      engine.audioOut.add(AudioBlock(hush(), tone()));
    }
    them.single.say('資料はいつ届きますか。', translation: '资料什么时候到？', language: 'ja');
    for (var i = 0; i < 10; i++) {
      engine.audioOut.add(AudioBlock(hush(), hush()));
    }
    await tester.runAsync(() async {
      for (var i = 0; i < 20 && (call.agent?.busy ?? false); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pump();
    expect(find.text('助手：对方在问资料'), findsOneWidget);

    await tester.tap(find.text('不用'));
    await tester.pump();
    expect(find.text('来週お送りします。'), findsNothing);
    // The newest entry takes the line; the note before it is in the log.
    expect(find.text('你没用的建议：下周发给您。'), findsOneWidget);
    expect(tts, isEmpty);

    await tester.tap(find.text('你没用的建议：下周发给您。'));
    await tester.pumpAndSettle();
    expect(find.text('助手做过的事'), findsOneWidget);
    expect(find.text('来週お送りします。'), findsNWidgets(2));
    expect(find.textContaining('，你没用'), findsOneWidget);
    expect(find.textContaining('，助手建议你说'), findsOneWidget);
    expect(find.text('对方在问资料'), findsOneWidget);

    await tester.runAsync(() => call.stop());
    await tester.pump();
  });

  testWidgets('a stopped agent says why, takes no requests, retries on a tap', (
    tester,
  ) async {
    settings.llmKey = 'x';
    settings.llmConsent = settings.llmConsentId;
    fail = const LlmException('quota', status: 402);
    phone.set(readyPhone);
    await pumpApp(tester);
    await tester.pump();
    await tester.tap(find.text('开始通话翻译'));
    await tester.pump();
    for (var i = 0; i < 10; i++) {
      engine.audioOut.add(AudioBlock(hush(), tone()));
    }
    them.single.say('資料はいつ届きますか。', translation: '资料什么时候到？', language: 'ja');
    for (var i = 0; i < 10; i++) {
      engine.audioOut.add(AudioBlock(hush(), hush()));
    }
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('余额不足'), findsOneWidget);
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);

    // Topping up happens outside the app: a tap tries again.
    expect(find.textContaining('马上恢复'), findsNothing);
    await tester.tap(find.textContaining('充值后点这里重试'));
    await tester.pump();
    expect(call.agent!.halted, isNull);
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);

    await tester.runAsync(() => call.stop());
    await tester.pump();
  });

  testWidgets(
    'hold the microphone to tell the agent; typing turns it to send',
    (tester) async {
      settings.llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;
      phone.set(readyPhone);
      await pumpApp(tester);
      await tester.pump();
      await tester.tap(find.text('开始通话翻译'));
      await tester.pump();

      final mic = find.bySemanticsLabel('按住对助手说');
      final hold = await tester.startGesture(tester.getCenter(mic));
      await tester.pump();
      expect(call.holding, isTrue);
      expect(find.text('松开就交给助手，对方听不到'), findsOneWidget);
      await hold.up();
      await tester.pump();
      expect(call.holding, isFalse);
      // Nothing said: after a moment of call audio, it says so.
      for (var i = 0; i < 45; i++) {
        engine.audioOut.add(AudioBlock(hush(), hush()));
      }
      await tester.pump();
      await tester.pump();
      expect(find.textContaining('没听到要点'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '更客气一点');
      await tester.pump();
      expect(mic, findsNothing);
      expect(find.byTooltip('发给助手'), findsOneWidget);

      await tester.runAsync(() => call.stop());
      await tester.pump();
    },
  );

  testWidgets('the release reaches the microphone while the agent is busy', (
    tester,
  ) async {
    settings.llmKey = 'x';
    settings.llmConsent = settings.llmConsentId;
    llmHold = Completer<void>();
    phone.set(readyPhone);
    await pumpApp(tester);
    await tester.pump();
    await tester.tap(find.text('开始通话翻译'));
    await tester.pump();
    final hold = await tester.startGesture(
      tester.getCenter(find.bySemanticsLabel('按住对助手说')),
    );
    await tester.pump();
    // A typed request in flight: the agent is busy while still held.
    unawaited(call.ask('更客气一点'));
    await tester.pump();
    expect(call.agent!.busy, isTrue);
    await hold.up();
    await tester.pump();
    expect(call.holding, isFalse);
    llmHold!.complete();
    // The minutes' model must not wait on this test's clock.
    llmHold = null;
    await tester.pump();
    await tester.pump();

    await tester.runAsync(() => call.stop());
    await tester.pump();
  });

  testWidgets('settings opened during a call offer 自己听, not 试音', (
    tester,
  ) async {
    phone.set(readyPhone);
    await pumpApp(tester);
    await tester.pump();
    await tester.tap(find.text('开始通话翻译'));
    await tester.pump();
    await tester.tap(find.byTooltip('设置'));
    for (var i = 0; i < 5; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    await tester.scrollUntilVisible(find.text('自己听'), 300);
    expect(find.textContaining('换麦克风从下一通电话起生效'), findsOneWidget);
    expect(find.text('试音'), findsNothing);

    await tester.runAsync(() => call.stop());
    await tester.pump();
  });

  testWidgets('手机本地: the start page says what is missing, settings get it', (
    tester,
  ) async {
    (call.kit as FakeVoiceKit).localState = const {
      'system': 'supported',
      'translation': {
        'downloaded': ['en'],
      },
    };
    await settings.setLanguages('ja', 'zh');
    await settings.setLocalSide(localThem);
    phone.set(readyPhone);
    await pumpApp(tester);
    await tester.pumpAndSettle();
    const missing = '手机本地还差离线语音识别、离线翻译、麦克风权限';
    expect(find.text(missing), findsOneWidget);
    // Hero Orb stays interactive and routes straight to Settings instead of starting.
    await tester.tap(find.byKey(const ValueKey('hero-start-button')));
    await tester.pumpAndSettle();
    expect(call.running, isFalse);
    final pack = find.text('离线语音识别（把对方的日语转成文字）');
    await tester.scrollUntilVisible(pack, 300);
    unawaited(Scrollable.ensureVisible(tester.element(pack), alignment: 0.3));
    await tester.pumpAndSettle();
    // The other side's language: its pack, then the pair's translation.
    await tester.tap(find.text('下载').first);
    await tester.tap(find.text('下载').last);
    await tester.pumpAndSettle();
    expect((call.kit as FakeVoiceKit).localDownloads, [
      (what: 'system', source: 'ja'),
      (what: 'translate', source: 'ja'),
    ]);
  });

  testWidgets('settings show the cumulative cost', (tester) async {
    settings
      ..calls = 3
      // 30 min of recognition, 10 min of speech: $0.03 + $0.1075.
      ..total = (CostMeter()
        ..farStreamMs = 30 * 60000
        ..ttsMs = 10 * 60000);
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: SettingsPage(settings: settings, phone: phone),
      ),
    );
    final adv = find.byKey(const ValueKey('settings-advanced-experiments'));
    await tester.scrollUntilVisible(adv, 300);
    await tester.ensureVisible(adv);
    await tester.pumpAndSettle();
    await tester.tap(adv);
    await tester.pumpAndSettle();
    await tester.scrollUntilVisible(find.text('合计'), 300);
    expect(find.textContaining('累计费用（3 通'), findsOneWidget);
    expect(find.text(r'$0.14'), findsOneWidget);
  });

  testWidgets("the agent's lines in a record name the user's language", (
    tester,
  ) async {
    final r = CallRecord(
      id: '2',
      startedAt: DateTime(2026, 12, 9, 11),
      durationMs: 30000,
      theirLanguage: 'ja',
      myLanguage: 'en',
      lines: [
        Line(Who.me, 'agent-1', 1000, endMs: 1000)
          ..text = 'We can extend by two weeks.'
          ..translation = '2週間延ばせます。'
          ..language = 'en'
          ..done = true
          ..spoken = true
          ..fromAgent = true,
        Line(Who.me, 'agent-2', 2000, endMs: 2000)
          ..translation = '来週お送りします。'
          ..language = 'en'
          ..done = true
          ..spoken = true
          ..fromAgent = true,
      ],
      cost: CostMeter(),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: RecordPage(
          record: r,
          call: call,
          settings: settings,
          native: phone,
        ),
      ),
    );
    expect(find.text('助手拟的，英语由模型翻译'), findsOneWidget);
    expect(find.text('英语没翻出来'), findsOneWidget);
    expect(find.textContaining('中文'), findsNothing);
  });

  testWidgets('a record shows its minutes and shares the Markdown', (
    tester,
  ) async {
    final r = CallRecord(
      id: '1',
      startedAt: DateTime(2026, 12, 9, 10),
      durationMs: 65000,
      theirLanguage: 'ja',
      myLanguage: 'zh',
      lines: [
        Line(Who.them, 'a', 1000, endMs: 2000)
          ..text = '見積もりをください。'
          ..translation = '请给报价。',
      ],
      cost: CostMeter()..farStreamMs = 60000,
      minutes: Minutes(
        model: 'deepseek-flash',
        language: 'zh',
        generatedAt: DateTime.utc(2026, 12, 9, 2),
        actions: [
          SummaryAction(task: '周五前发报价', atMs: [1000]),
        ],
      ),
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: RecordPage(
          record: r,
          call: call,
          settings: settings,
          native: phone,
        ),
      ),
    );
    expect(find.text('周五前发报价'), findsOneWidget);
    // No key point, so the title is their first words; the line is below.
    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('请给报价。')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: find.byType(ListView), matching: find.text('请给报价。')),
      findsOneWidget,
    );
    await tester.tap(find.byKey(const ValueKey('record-share')));
    await tester.pumpAndSettle();
    await tester.tap(find.text('转发文字'));
    await tester.pumpAndSettle();
    expect(phone.shared.single, contains('koto-meeting/1'));
    expect(phone.shared.single, contains('周五前发报价'));
  });

  testWidgets('one language bar: each side picks, the middle swaps', (
    tester,
  ) async {
    await settings.setLanguages('ja', 'zh');
    await pumpApp(tester);
    await tester.pump();
    // Mode & language live cleanly inside the quick-config bottom sheet.
    await tester.tap(find.byKey(const ValueKey('pill-mode-lang')));
    await tester.pumpAndSettle();
    expect(find.text('我说'), findsOneWidget);
    await tester.tap(find.byTooltip('对调'));
    await tester.pump();
    expect((settings.myLanguage, settings.theirLanguage), ('ja', 'zh'));
    await tester.tap(find.text('对方说'));
    await tester.pumpAndSettle();
    // The other side cannot speak the user's own language.
    final ja = find.byKey(const ValueKey('choice-ja'));
    expect(tester.widget<Cell>(ja).enabled, isFalse);
    await tester.tap(find.byKey(const ValueKey('choice-en')));
    await tester.pumpAndSettle();
    expect((settings.myLanguage, settings.theirLanguage), ('ja', 'en'));

    // 只转写: no part that needs a translation, and online auto-identifies all languages.
    await tester.tap(find.text('用法'));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('choice-false')));
    await tester.pumpAndSettle();
    expect(settings.translate, isFalse);
    expect(find.text('自动识别所有语言'), findsOneWidget);
    // Open Parts sheet directly from the mode sheet to verify speak/read are hidden.
    await tester.tap(find.byKey(const ValueKey('sheet-open-parts')));
    await tester.pumpAndSettle();
    for (final part in [partSpeak, partRead]) {
      expect(find.byKey(ValueKey('part-$part')), findsNothing);
    }
    expect(find.byKey(const ValueKey('part-mine')), findsOneWidget);
    expect(find.textContaining('两边都用 Soniox 识别'), findsOneWidget);
  });

  testWidgets('the memory page edits, deletes and turns memory off', (
    tester,
  ) async {
    final memory = Memory(File('${dir.path}/memory.json'));
    await tester.runAsync(() async {
      await memory.remember('对方叫我王先生');
      await memory.remember('报价用美元');
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: MemoryPage(memory: memory, settings: settings),
      ),
    );
    expect(find.text('记得 2 件事'), findsOneWidget);
    await tester.tap(find.text('报价用美元'));
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '报价用日元');
    await tester.runAsync(() async {
      await tester.tap(find.text('保存'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(memory.items.map((i) => i.text), ['对方叫我王先生', '报价用日元']);

    await tester.tap(find.text('对方叫我王先生'));
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.text('删除'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pumpAndSettle();
    expect(memory.items.single.text, '报价用日元');

    await tester.runAsync(() async {
      await tester.tap(find.text('让助手记住'));
      await Future<void>.delayed(const Duration(milliseconds: 50));
    });
    await tester.pump();
    expect(memory.on, isFalse);
    expect(find.textContaining('助手不读也不记'), findsOneWidget);
    // Off is not delete.
    expect(find.text('报价用日元'), findsOneWidget);
  });

  testWidgets(
    'records: swipe one, select several, clear all; each asks first',
    (tester) async {
      final memory = Memory(File('${dir.path}/memory.json'));
      final c = Call(
        engine: engine,
        settings: settings,
        apps: fakeApps(),
        kit: FakeVoiceKit(),
        store: CallStore(dir),
        newStt: (s, side, context) => FakeStt(context),
        newTts: (s, voice, language, {speed = 1.0}) => FakeTts(),
        newLlm: (s) => FakeLlm(replies),
        memory: memory,
        log: (_) {},
      );
      CallRecord rec(String id, String said) => CallRecord(
        id: id,
        startedAt: DateTime(2026, 12, int.parse(id), 10),
        durationMs: 60000,
        theirLanguage: 'ja',
        myLanguage: 'zh',
        lines: [
          Line(Who.them, 'a', 1000, endMs: 2000)
            ..text = said
            ..translation = said,
        ],
        cost: CostMeter(),
      );
      await tester.runAsync(() async {
        for (final (id, said) in [
          ('1', '第一通'),
          ('2', '第二通'),
          ('3', '第三通'),
          ('4', '第四通'),
        ]) {
          await c.store.save(rec(id, said));
        }
        await memory.remember('对方的账号是 7788', from: '2');
        final older = await memory.add('交期按工作日算');
        await memory.remember('交期按工作日算，不含周末', replaces: older.id, from: '3');
        await memory.add('报价用美元');
      });

      /// Lets the real file work started by a tap finish.
      Future<void> settle() async {
        for (var i = 0; i < 6; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 50)),
          );
          await tester.pump(const Duration(milliseconds: 300));
        }
      }

      Future<void> tapReal(Finder f) => tester.runAsync(() async {
        await tester.tap(f);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      Future<List<String>> left() async => (await tester.runAsync(
        () => c.store.list(),
      ))!.map((r) => r.id).toList();

      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: uiTheme(Brightness.light),
            home: RecordsPage(call: c, settings: settings, native: phone),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      expect(find.text('第四通'), findsOneWidget);

      // Swipe left: it asks, and cancel keeps it.
      await tester.drag(find.text('第一通'), const Offset(-500, 0));
      await tester.pumpAndSettle();
      expect(find.text('删除这通记录？'), findsOneWidget);
      expect(find.textContaining('没有录音要删'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('第一通'), findsOneWidget);
      await tester.drag(find.text('第一通'), const Offset(-500, 0));
      await tester.pumpAndSettle();
      await tapReal(find.text('删除').last);
      await settle();
      expect(find.text('第一通'), findsNothing);
      expect(await left(), ['4', '3', '2']);

      // Long press, tick another: what the assistant saved in them is listed,
      // ticked; the user keeps it.
      await tester.longPress(find.text('第二通'));
      await tester.pump();
      await tester.tap(find.text('第三通'));
      await tester.pump();
      expect(find.text('已选 2 通'), findsOneWidget);
      await tester.tap(find.byTooltip('删除所选'));
      await tester.pumpAndSettle();
      expect(find.text('删除这 2 通记录？'), findsOneWidget);
      // Written there: ticked. An older item changed there: not ticked.
      bool ticked(String text) => tester
          .widget<CheckboxListTile>(
            find.ancestor(
              of: find.text(text),
              matching: find.byType(CheckboxListTile),
            ),
          )
          .value!;
      expect(ticked('对方的账号是 7788'), isTrue);
      expect(ticked('交期按工作日算，不含周末'), isFalse);
      expect(find.text('报价用美元'), findsNothing);
      await tapReal(find.text('删除').last);
      await settle();
      await settle();
      expect(await left(), ['4']);
      expect(find.text('通话记录'), findsOneWidget);
      expect(memory.items.map((i) => i.text), ['交期按工作日算，不含周末', '报价用美元']);

      // Clear all: the empty page.
      await tester.tap(find.text('清空全部记录'));
      await tester.pumpAndSettle();
      expect(find.text('清空全部 1 通记录？'), findsOneWidget);
      await tapReal(find.text('全部删除'));
      await settle();
      expect(await left(), isEmpty);
      expect(find.text('还没有通话'), findsOneWidget);
    },
  );

  testWidgets(
    'the caption bar preview: on, closed by the bar, never during a call',
    (tester) async {
      phone.set(readyPhone);
      Future<void> open({bool inCall = false}) async {
        await tester.pumpWidget(
          MaterialApp(
            theme: uiTheme(Brightness.light),
            home: AdvancedExperimentsPage(
              settings: settings,
              phone: phone,
              inCall: inCall,
            ),
          ),
        );
        await tester.pumpAndSettle();
        await tester.scrollUntilVisible(find.text('不透明度'), 300);
        await tester.pumpAndSettle();
      }

      await open();
      await tester.tap(find.text('预览字幕条'));
      await tester.pumpAndSettle();
      expect(phone.previews, [true]);
      expect(find.text('关闭预览'), findsOneWidget);
      // 停止 on the bar closed it: nothing more to hide when the page goes.
      phone.eventsOut.add({'event': 'overlay', 'action': 'previewEnded'});
      await tester.pumpAndSettle();
      expect(find.text('预览字幕条'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
      expect(phone.previews, [true]);

      // Left open, it stays while the list scrolls far away from it, and
      // the page hides it as it goes.
      await open();
      await tester.tap(find.text('预览字幕条'));
      await tester.pumpAndSettle();
      await tester.drag(find.byType(ListView), const Offset(0, 5000));
      await tester.pumpAndSettle();
      expect(find.text('跨设备音频接力（实验）'), findsOneWidget);
      expect(find.text('预览字幕条'), findsNothing);
      expect(phone.previews, [true, true]);
      await tester.pumpWidget(const SizedBox());
      expect(phone.previews, [true, true, false]);

      // During a call the bar is the call's.
      await open(inCall: true);
      await tester.tap(find.text('预览字幕条'));
      await tester.pumpAndSettle();
      expect(phone.previews, hasLength(3));
    },
  );

  testWidgets('外观 is kept and follows the system by default', (tester) async {
    expect(settings.appearance, ThemeMode.system);
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: SettingsPage(settings: settings, phone: phone),
      ),
    );
    await tester.scrollUntilVisible(find.text('外观'), 300);
    await tester.ensureVisible(find.text('外观'));
    await tester.pumpAndSettle();
    expect(find.text('跟随系统'), findsOneWidget);
    await tester.tap(find.text('外观'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('深色'));
    await tester.pumpAndSettle();
    expect(settings.appearance, ThemeMode.dark);
    // Kept: read back from storage.
    settings.appearance = ThemeMode.system;
    await tester.runAsync(settings.load);
    expect(settings.appearance, ThemeMode.dark);
  });

  /// Verifies every rendered [RenderParagraph] under [scope] has no clipped
  /// lines and fits within its painted box, and that no layout overflow fired.
  void expectNoTruncationOrOverflow(
    WidgetTester tester, {
    Finder? scope,
  }) {
    expect(tester.takeException(), isNull);
    final finder = scope == null
        ? find.byType(RichText)
        : find.descendant(of: scope, matching: find.byType(RichText));
    for (final element in finder.evaluate()) {
      final ro = element.renderObject;
      if (ro is! RenderParagraph) continue;
      final plain = ro.text.toPlainText();
      if (plain.isEmpty) continue;
      // Intentional 2-line preview of the latest agent log entry.
      if (ro.maxLines == 2 && ro.overflow == TextOverflow.ellipsis) continue;
      expect(
        ro.didExceedMaxLines,
        isFalse,
        reason: 'Text clipped/truncated (didExceedMaxLines): "$plain"',
      );
      if (plain.length > 1) {
        final lastBox = ro.getBoxesForSelection(
          TextSelection(
            baseOffset: plain.length - 1,
            extentOffset: plain.length,
          ),
        );
        if (lastBox.isNotEmpty) {
          expect(
            lastBox.last.right,
            lessThanOrEqualTo(ro.size.width + 0.5),
            reason:
                'Last character overflows right edge (${lastBox.last.right} > ${ro.size.width}): "$plain"',
          );
          expect(
            lastBox.last.bottom,
            lessThanOrEqualTo(ro.size.height + 0.5),
            reason:
                'Last character overflows bottom edge (${lastBox.last.bottom} > ${ro.size.height}): "$plain"',
          );
        }
      }
    }
  }

  for (final (label, width, scale) in [
    ('320dp 1.0x', 320.0, 1.0),
    ('360dp 1.0x', 360.0, 1.0),
    ('412dp 1.0x', 412.0, 1.0),
    ('320dp 1.3x', 320.0, 1.3),
    ('360dp 1.3x', 360.0, 1.3),
  ]) {
    testWidgets(
      'Parts tiles never truncate 要先设置模型 or notes ($label)',
      (tester) async {
        tester.view
          ..physicalSize = Size(width, 900)
          ..devicePixelRatio = 1.0;
        addTearDown(tester.view.reset);

        // Configure worst-case notes simultaneously:
        // - 仍会识别 (transcribeMe off, speakForMe on)
        // - 要先设置模型 (agentReady false)
        // - 戴上耳机才念 (readToMe on, headset false)
        settings
          ..transcribeMe = false
          ..speakForMe = true
          ..readToMe = true
          ..llmKey = '';

        await tester.pumpWidget(
          MaterialApp(
            theme: uiTheme(Brightness.light),
            home: MediaQuery(
              data: MediaQueryData(
                size: Size(width, 900),
                textScaler: TextScaler.linear(scale),
              ),
              child: Scaffold(
                body: Padding(
                  padding: const EdgeInsets.symmetric(horizontal: UiSpace.l),
                  child: Parts(settings: settings, headset: false),
                ),
              ),
            ),
          ),
        );
        await tester.pumpAndSettle();

        expect(find.text('对方字幕'), findsOneWidget);
        expect(find.text('我的字幕'), findsOneWidget);
        expect(find.text('说进通话'), findsOneWidget);
        expect(find.text('助手建议'), findsOneWidget);
        expect(find.text('念给我听'), findsOneWidget);
        expect(find.text('仍会识别'), findsOneWidget);
        expect(find.text('要先设置模型'), findsOneWidget);
        expect(find.text('戴上耳机才念'), findsOneWidget);
        expectNoTruncationOrOverflow(tester, scope: find.byType(Parts));
      },
    );
  }

  testWidgets(
    'Home, Running, Settings, and Record pages fit 320dp at 1.3x scale without overflow',
    (tester) async {
      const size = Size(320, 720);
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      Widget scaled(Widget home) => MaterialApp(
        theme: uiTheme(Brightness.light),
        home: MediaQuery(
          data: const MediaQueryData(
            size: size,
            textScaler: TextScaler.linear(1.3),
          ),
          child: home,
        ),
      );

      // 1. Home page (idle, with agent unconfigured -> 要先设置模型 visible).
      phone.set(readyPhone);
      settings
        ..transcribeMe = false
        ..speakForMe = true
        ..readToMe = true
        ..llmKey = '';
      await tester.pumpWidget(
        scaled(HomePage(native: phone, settings: settings, call: call)),
      );
      await tester.pumpAndSettle();
      expectNoTruncationOrOverflow(tester);

      // 2. Running call view with suggestion card, agent log, and saved memory.
      settings
        ..llmKey = 'x'
        ..llmConsent = settings.llmConsentId;
      replies = [
        const LlmReply(
          '',
          [
            (
              id: 'c1',
              name: 'suggest_reply',
              args: {
                'say': '来週の水曜日までにお送りします。',
                'gloss': '下周三之前发给您。',
                'why': '确认交期',
              },
            ),
            (id: 'c2', name: 'tell_user', args: {'text': '对方在确认交付时间'}),
          ],
          200,
          20,
        ),
      ];
      await tester.runAsync(() => call.start());
      await tester.pump();
      for (var i = 0; i < 10; i++) {
        engine.audioOut.add(AudioBlock(hush(), tone()));
      }
      them.single.say('納期はいつですか。', translation: '交期是什么时候？', language: 'ja');
      for (var i = 0; i < 10; i++) {
        engine.audioOut.add(AudioBlock(hush(), hush()));
      }
      await tester.pump();
      await tester.pump();
      expectNoTruncationOrOverflow(tester);

      await tester.runAsync(() => call.stop());
      await tester.pumpAndSettle();

      // 3. Settings page.
      await tester.pumpWidget(
        scaled(SettingsPage(settings: settings, phone: phone)),
      );
      await tester.pumpAndSettle();
      expectNoTruncationOrOverflow(tester);

      // 4. Record page.
      final r = CallRecord(
        id: 'narrow-1',
        startedAt: DateTime(2026, 12, 11, 10, 0),
        durationMs: 90000,
        myLanguage: 'zh',
        theirLanguage: 'ja',
        lines: [
          Line(Who.them, 'them-1', 1000, endMs: 2000)
            ..text = 'よろしくお願いします。'
            ..translation = '请多关照。'
            ..language = 'ja'
            ..done = true,
        ],
        cost: CostMeter(),
      );
      await tester.pumpWidget(
        scaled(
          RecordPage(record: r, call: call, settings: settings, native: phone),
        ),
      );
      await tester.pumpAndSettle();
      expectNoTruncationOrOverflow(tester);
    },
  );
}
