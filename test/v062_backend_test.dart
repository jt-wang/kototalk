import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:koto_meeting_notes/summary_model.dart';
import 'package:koto_voice/fake.dart';
import 'package:kototalk/agent.dart';
import 'package:kototalk/ask_ai_suggestions.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/cost.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/memory.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';

import 'fakes.dart';

void main() {
  late Directory dir;

  setUp(() {
    dir = Directory.systemTemp.createTempSync('kototalk-v062-');
  });

  tearDown(() {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  });

  group('Memory on flutter_agent_memory (KBMemoryStore)', () {
    test('migrates legacy memory.json into .kb preserving ids, categories, calls, and on flag', () async {
      final file = File('${dir.path}/memory.json');
      await file.writeAsString(
        jsonEncode({
          'on': false,
          'next': 9,
          'items': [
            {
              'id': 3,
              't': '负责移动端语音产品发布排期',
              'cat': 'profile',
              'at': '2026-12-10T08:30:00.000Z',
              'calls': ['call-1'],
              'from': 'call-1',
            },
            {
              'id': 7,
              't': '容易漏问灰度回滚条件',
              'cat': 'watchout',
              'at': '2026-12-12T09:15:00.000Z',
            },
          ],
        }),
      );

      final mem = Memory(file);
      await mem.load();
      addTearDown(mem.dispose);

      expect(mem.on, isFalse);
      expect(mem.items, hasLength(2));
      expect(Directory('${file.path}.kb').existsSync(), isTrue);

      final p = mem.items.firstWhere((i) => i.id == 3);
      expect(p.text, '负责移动端语音产品发布排期');
      expect(p.category, MemoryCategory.profile);
      expect(p.createdIn, 'call-1');
      expect(p.calls, contains('call-1'));
      expect(p.kbId, isNotNull);

      final w = mem.items.firstWhere((i) => i.id == 7);
      expect(w.category, MemoryCategory.watchout);

      // Next id stays monotonic (> 8).
      final added = await mem.add('偏好先给结论再展开细节', category: MemoryCategory.preference);
      expect(added.id, greaterThanOrEqualTo(9));

      // Reload from .kb keeps all items and state.
      final reloaded = Memory(file);
      await reloaded.load();
      addTearDown(reloaded.dispose);
      expect(reloaded.on, isFalse);
      expect(reloaded.items, hasLength(3));
      expect(reloaded.items.map((i) => i.id), containsAll([3, 7, added.id]));
    });

    test('deduplicates repeated auto-captures and suppresses duplicate nudges', () async {
      final file = File('${dir.path}/memory.json');
      final mem = Memory(file);
      await mem.load();
      addTearDown(mem.dispose);

      final nudges = <MemoryAutoSaveNudge>[];
      mem.autoSaves.listen(nudges.add);

      final first = await mem.remember(
        '报价默认使用美元结算',
        category: MemoryCategory.preference,
        source: MemorySaveSource.liveCall,
      );
      final second = await mem.remember(
        '报价默认使用美元结算',
        category: MemoryCategory.preference,
        source: MemorySaveSource.postCall,
      );
      await Future<void>.delayed(Duration.zero);

      expect(first, isNotNull);
      expect(second, isNull);
      expect(mem.items, hasLength(1));
      expect(nudges, hasLength(1));
      expect(nudges.single.source, MemorySaveSource.liveCall);
    });

    test('tombstones forgotten entries across restarts while allowing explicit user re-add', () async {
      final file = File('${dir.path}/memory.json');
      final mem = Memory(file);
      await mem.load();
      addTearDown(mem.dispose);

      final saved = await mem.remember(
        '每周五同步测试排期',
        category: MemoryCategory.openLoop,
        source: MemorySaveSource.postCall,
      );
      expect(saved, isNotNull);
      await mem.forget(saved!.item.id);
      expect(mem.items, isEmpty);

      // Reload from disk and verify auto-capture cannot resurrect forgotten text.
      final reloaded = Memory(file);
      await reloaded.load();
      addTearDown(reloaded.dispose);

      final nudges = <MemoryAutoSaveNudge>[];
      reloaded.autoSaves.listen(nudges.add);
      final resurrected = await reloaded.remember(
        '每周五同步测试排期',
        category: MemoryCategory.openLoop,
        source: MemorySaveSource.postCall,
      );
      await Future<void>.delayed(Duration.zero);

      expect(resurrected, isNull);
      expect(reloaded.items, isEmpty);
      expect(nudges, isEmpty);

      // Explicit user add is still allowed if the user changes their mind.
      final manual = await reloaded.add(
        '每周五同步测试排期',
        category: MemoryCategory.openLoop,
      );
      expect(manual.text, '每周五同步测试排期');
      expect(reloaded.items, hasLength(1));
    });

    test('auto-save nudge supports undo for new (tombstoned) and updated items plus dismiss', () async {
      final file = File('${dir.path}/memory.json');
      final mem = Memory(file);
      await mem.load();
      addTearDown(mem.dispose);

      final events = <MemoryAutoSaveNudge>[];
      mem.autoSaves.listen(events.add);

      final created = await mem.remember(
        '发布前必须核对灰度回滚方案',
        category: MemoryCategory.watchout,
        source: MemorySaveSource.postCall,
      );
      await Future<void>.delayed(Duration.zero);

      expect(created, isNotNull);
      expect(mem.pendingNudge, isNotNull);
      expect(mem.pendingNudge!.previousText, isNull);
      expect(mem.pendingNudge!.source, MemorySaveSource.postCall);
      expect(events, hasLength(1));

      // Undo newly created item deletes & tombstones it.
      await mem.undoAutoSave(mem.pendingNudge!);
      expect(mem.pendingNudge, isNull);
      expect(mem.items, isEmpty);
      final retry = await mem.remember(
        '发布前必须核对灰度回滚方案',
        category: MemoryCategory.watchout,
        source: MemorySaveSource.postCall,
      );
      expect(retry, isNull);

      // Undo updated item restores previousText.
      final base = await mem.add('接口超时阈值 3 秒', category: MemoryCategory.fact);
      await mem.remember(
        '接口超时阈值 5 秒',
        category: MemoryCategory.fact,
        replaces: base.id,
        source: MemorySaveSource.askAi,
      );
      expect(mem.pendingNudge, isNotNull);
      expect(mem.pendingNudge!.previousText, '接口超时阈值 3 秒');
      expect(mem.pendingNudge!.source, MemorySaveSource.askAi);

      await mem.undoAutoSave(mem.pendingNudge!);
      expect(mem.pendingNudge, isNull);
      expect(mem.items.single.text, '接口超时阈值 3 秒');

      // Dismiss clears nudge without deleting the entry.
      await mem.remember(
        '评审会议尽量控制在半小时',
        category: MemoryCategory.preference,
        source: MemorySaveSource.liveCall,
      );
      expect(mem.pendingNudge, isNotNull);
      mem.dismissNudge();
      expect(mem.pendingNudge, isNull);
      expect(mem.items, hasLength(2));
    });

    test('offline search supports English BM25 and Chinese CJK fallback', () async {
      final file = File('${dir.path}/memory.json');
      final mem = Memory(file);
      await mem.load();
      addTearDown(mem.dispose);

      await mem.add('Monitor API latency spikes before release', category: MemoryCategory.watchout);
      await mem.add('供应商交付周期通常为两周', category: MemoryCategory.fact);
      await mem.add('偏好简洁的要点列表', category: MemoryCategory.preference);

      final enHits = await mem.search('API latency');
      expect(enHits, isNotEmpty);
      expect(enHits.first.text, contains('API latency'));

      final zhHits = await mem.search('交付周期');
      expect(zhHits, isNotEmpty);
      expect(zhHits.first.text, contains('交付周期'));
    });

    test('corrupt legacy memory.json sets error and renames to .bad; unwritable path sets error', () async {
      final badFile = File('${dir.path}/bad-memory.json');
      await badFile.writeAsString('{broken json');
      final mem = Memory(badFile);
      await mem.load();
      addTearDown(mem.dispose);

      expect(mem.error, isNotNull);
      expect(File('${badFile.path}.bad').existsSync(), isTrue);

      final broken = Memory(File('/proc/nope/memory.json'));
      await broken.load();
      await broken.add('不能写入');
      addTearDown(broken.dispose);
      expect(broken.error, isNotNull);
    });
  });

  group('Ask AI memory read/write integration', () {
    CallRecord sampleRecord() => CallRecord(
      id: 'rec-release-1',
      startedAt: DateTime.utc(2026, 12, 20, 10, 0),
      durationMs: 120000,
      theirLanguage: 'en',
      myLanguage: 'zh',
      cost: CostMeter(),
      lines: [
        Line(Who.them, 'l1', 5000)
          ..text = 'We need to finalize the rollout schedule by Friday.'
          ..translation = '我们需要在周五前确认发布排期。'
          ..done = true,
      ],
    );

    test('injects memory, runs remember tool with askAi source, and returns final reply', () async {
      final memFile = File('${dir.path}/ask-mem.json');
      final mem = Memory(memFile);
      await mem.load();
      await mem.add('担任发布协调负责人', category: MemoryCategory.profile);
      addTearDown(mem.dispose);

      final settings = CallSettings(MemoryStorage())
        ..sonioxKey = 'sk'
        ..consent = true
        ..llmKey = 'sk-llm';
      settings.llmConsent = settings.llmConsentId;

      final llm = FakeLlm([
        const LlmReply(
          '',
          [
            (
              id: 'tc-1',
              name: 'remember',
              args: {'text': '发布通知默认使用中文', 'category': 'preference'},
            ),
          ],
          50,
          20,
        ),
        const LlmReply(
          '<reason>已记住你的偏好并核对记录。</reason>\n好的，周五前需确认发布排期。',
          [],
          60,
          25,
        ),
      ]);

      final call = Call(
        engine: FakeEngine(),
        settings: settings,
        apps: fakeApps(),
        kit: FakeVoiceKit(),
        store: CallStore(dir),
        memory: mem,
        newStt: (_, _, ctx) => FakeStt(ctx),
        newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
        newLlm: (_) => llm,
      );
      addTearDown(call.dispose);

      final answer = await call.askRecords(
        [sampleRecord()],
        const [(role: 'user', text: '记住我以后发布通知默认用中文，另外排期什么时候确认？')],
      );

      expect(answer, contains('周五前需确认发布排期'));
      expect('${llm.asked.first.first['content']}', contains('担任发布协调负责人'));
      expect(llm.offered.first, containsAll(['remember', 'forget']));
      expect(llm.asked, hasLength(2));
      expect(mem.items.map((i) => i.text), contains('发布通知默认使用中文'));
      expect(mem.pendingNudge?.source, MemorySaveSource.askAi);
    });

    test('direct reply takes 1 LLM call and memory.on=false hides memory and tools', () async {
      final memFile = File('${dir.path}/ask-mem-off.json');
      final mem = Memory(memFile);
      await mem.load();
      await mem.add('私密测试偏好', category: MemoryCategory.preference);
      await mem.setOn(false);
      addTearDown(mem.dispose);

      final settings = CallSettings(MemoryStorage())
        ..sonioxKey = 'sk'
        ..consent = true
        ..llmKey = 'sk-llm';
      settings.llmConsent = settings.llmConsentId;

      final llm = FakeLlm([
        const LlmReply('周五前需要确认发布排期。', [], 40, 12),
      ]);

      final call = Call(
        engine: FakeEngine(),
        settings: settings,
        apps: fakeApps(),
        kit: FakeVoiceKit(),
        store: CallStore(dir),
        memory: mem,
        newStt: (_, _, ctx) => FakeStt(ctx),
        newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
        newLlm: (_) => llm,
      );
      addTearDown(call.dispose);

      final answer = await call.askRecords(
        [sampleRecord()],
        const [(role: 'user', text: '排期何时确认？')],
      );
      expect(answer, '周五前需要确认发布排期。');
      expect(llm.asked, hasLength(1));
      expect('${llm.asked.first.first['content']}', isNot(contains('私密测试偏好')));
      expect(llm.offered.first, isEmpty);
    });
  });

  group('Dynamic content-derived Ask AI suggestions', () {
    test('summarize parses suggested_questions and Minutes round-trips legacy JSON', () async {
      final llm = FakeLlm([
        LlmReply(
          jsonEncode({
            'key_points': [
              {'text': '完成测试排期核对', 'refs': [1]},
            ],
            'decisions': [],
            'action_items': [],
            'open_questions': [
              {'text': '灰度回滚阈值未确定', 'refs': [1]},
            ],
            'suggested_questions': [
              '灰度回滚阈值应该按哪项指标定？',
              '  灰度回滚阈值应该按哪项指标定？ ',
              '测试排期还缺哪些确认项？',
              '发布窗口选在周几更稳妥？',
              '多出来的第四条应被截断',
            ],
          }),
          const [],
          100,
          50,
        ),
      ]);

      final result = await summarize(
        llm,
        const [Turn(Who.me, '我们先核对测试排期和灰度回滚方案。', '', 1000)],
        'zh',
      );
      expect(result.suggestedQuestions, [
        '灰度回滚阈值应该按哪项指标定？',
        '测试排期还缺哪些确认项？',
        '发布窗口选在周几更稳妥？',
      ]);

      final minutes = Minutes(
        model: 'fake',
        language: 'zh',
        generatedAt: DateTime.utc(2026, 12, 20),
        suggestedQuestions: result.suggestedQuestions,
      );
      final decoded = Minutes.fromJson(jsonDecode(jsonEncode(minutes.toJson())) as Map<String, dynamic>);
      expect(decoded.suggestedQuestions, result.suggestedQuestions);

      final legacy = Minutes.fromJson({
        'model': 'old',
        'language': 'zh',
        'generatedAt': '2026-12-01T00:00:00Z',
        'keyPoints': [],
        'decisions': [],
        'actions': [],
        'openQuestions': [],
      });
      expect(legacy.suggestedQuestions, isEmpty);
    });

    test('buildContextualSuggestions derives concrete prompts with zero boilerplate', () {
      const banned = [
        '这段里有哪些待办和负责人？',
        '核心结论和分歧是什么？',
        '帮我起草一封跟进邮件',
      ];

      expect(buildContextualSuggestions(const []), isEmpty);

      final withModelSuggestions = CallRecord(
        id: 'r1',
        startedAt: DateTime.utc(2026, 12, 20),
        durationMs: 60000,
        theirLanguage: 'en',
        myLanguage: 'zh',
        cost: CostMeter(),
        lines: const [],
        minutes: Minutes(
          model: 'fake',
          language: 'zh',
          generatedAt: DateTime.utc(2026, 12, 20),
          suggestedQuestions: const ['灰度回滚条件是什么？', '谁负责上线前核对？'],
          openQuestions: [SummaryItem(text: '测试环境容量是否足够', atMs: [1000])],
        ),
      );
      final s1 = buildContextualSuggestions([withModelSuggestions]);
      expect(s1, hasLength(3));
      expect(s1.first, '灰度回滚条件是什么？');
      expect(s1.last, contains('测试环境容量'));

      final legacyWithMinutes = CallRecord(
        id: 'r2',
        startedAt: DateTime.utc(2026, 12, 20),
        durationMs: 60000,
        theirLanguage: 'en',
        myLanguage: 'zh',
        cost: CostMeter(),
        lines: const [],
        minutes: Minutes(
          model: 'old',
          language: 'zh',
          generatedAt: DateTime.utc(2026, 12, 20),
          openQuestions: [SummaryItem(text: '性能压测报告何时发出', atMs: [2000])],
          actions: [
            SummaryAction(task: '更新上线检查清单', owner: '王工', atMs: [3000]),
          ],
          decisions: [SummaryItem(text: '采用分批灰度发布', atMs: [4000])],
        ),
      );
      final s2 = buildContextualSuggestions([legacyWithMinutes]);
      expect(s2, hasLength(3));
      for (final q in s2) {
        expect(banned, isNot(contains(q)));
      }
      expect(s2.join(' '), contains('性能压测'));
      expect(s2.join(' '), contains('王工'));

      final rawOnly = CallRecord(
        id: 'r3',
        startedAt: DateTime.utc(2026, 12, 20),
        durationMs: 60000,
        theirLanguage: 'en',
        myLanguage: 'zh',
        cost: CostMeter(),
        lines: [
          Line(Who.me, 'l0', 1000)..text = '嗯',
          Line(Who.me, 'l1', 2000)..text = '下周二完成支付接口回归测试并确认回滚脚本。',
        ],
      );
      final s3 = buildContextualSuggestions([rawOnly]);
      expect(s3, isNotEmpty);
      expect(s3.first, contains('支付接口回归测试'));

      final emptyRec = CallRecord(
        id: 'r4',
        startedAt: DateTime.utc(2026, 12, 20),
        durationMs: 1000,
        theirLanguage: 'en',
        myLanguage: 'zh',
        cost: CostMeter(),
        lines: const [],
      );
      expect(buildContextualSuggestions([emptyRec]), isEmpty);

      final multi = buildContextualSuggestions([withModelSuggestions, legacyWithMinutes]);
      expect(multi, isNotEmpty);
      expect(multi.length, lessThanOrEqualTo(3));
      for (final q in multi) {
        expect(banned, isNot(contains(q)));
      }
    });
  });

  group('Voxt iOS-aligned settings helpers', () {
    test('configured providers reflect only actually configured accounts and deduplicate shared vendors', () async {
      final storage = MemoryStorage();
      final settings = CallSettings(storage);
      await settings.load();

      expect(settings.configuredSpeechPresets, isEmpty);
      expect(settings.configuredLlmPresets, isEmpty);
      expect(settings.configuredProviderCount, 0);

      // Configuring siliconflow speech key + siliconflow LLM key counts as 1 shared provider.
      await settings.setSpeechProvider(preset: 'siliconflow', key: 'sf-key');
      await settings.setLlm(
        preset: 'siliconflow',
        baseUrl: 'https://api.siliconflow.cn/v1',
        model: 'deepseek-ai/DeepSeek-V3',
        key: 'sf-key',
      );
      expect(settings.configuredSpeechPresets.map((p) => p.id), ['siliconflow']);
      expect(settings.configuredLlmPresets.map((p) => p.id), ['siliconflow']);
      expect(settings.configuredProviderCount, 1);

      // Switching speech preset without entering a key does not count unconfigured Soniox.
      await settings.setSpeechProvider(preset: 'soniox', key: '');
      expect(settings.configuredSpeechPresets.map((p) => p.id), ['siliconflow']);
    });

    test('developerOptionsUnlocked defaults false and persists across load()', () async {
      final storage = MemoryStorage();
      final settings = CallSettings(storage);
      await settings.load();
      expect(settings.developerOptionsUnlocked, isFalse);

      await settings.setDeveloperOptionsUnlocked(true);
      expect(settings.developerOptionsUnlocked, isTrue);

      final reloaded = CallSettings(storage);
      await reloaded.load();
      expect(reloaded.developerOptionsUnlocked, isTrue);
    });
  });
}
