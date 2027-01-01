import 'dart:async';
import 'dart:io';

import 'package:kototalk/agent.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/cost.dart';
import 'package:kototalk/engine.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/memory.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_voice/fake.dart';
import 'package:koto_voice/koto_voice.dart' show MonitorStatus;
import 'package:koto_app_picker/app_picker.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_meeting_notes/meeting_markdown.dart';

import 'fakes.dart';

void main() {
  late FakeEngine engine;
  late CallSettings settings;
  late Directory dir;
  late Map<Side, List<FakeStt>> stt;
  late List<FakeTts> tts;
  late List<double> ttsSpeeds;
  late PairKit kit;
  Completer<void>? sttHold;
  String? ttsFail;
  late List<FakeLlm> llms;
  late List<LlmReply> replies;
  Completer<void>? llmHold;
  late DateTime clock;
  late Memory memory;
  late Call call;

  setUp(() {
    engine = FakeEngine();
    settings = CallSettings(MemoryStorage())
      ..sonioxKey = 'k'
      ..consent = true;
    dir = Directory.systemTemp.createTempSync('call_test');
    stt = {Side.them: [], Side.me: []};
    tts = [];
    ttsFail = null;
    ttsSpeeds = [];
    kit = PairKit();
    llms = [];
    replies = [const LlmReply('', [], 100, 10)];
    llmHold = null;
    clock = DateTime(2026, 12, 9, 10);
    memory = Memory(File('${dir.path}-memory.json'), now: () => clock);
    call = Call(
      engine: engine,
      settings: settings,
      apps: fakeApps(),
      kit: kit,
      store: CallStore(dir),
      newStt: (s, side, context) {
        final f = FakeStt(context)..holdStart = sttHold;
        stt[side]!.add(f);
        return f;
      },
      newTts: (s, voice, language, {speed = 1.0}) {
        ttsSpeeds.add(speed);
        final t = FakeTts()..fail = ttsFail;
        tts.add(t);
        return t;
      },
      newLlm: (s) {
        final l = FakeLlm(replies)..hold = llmHold;
        llms.add(l);
        return l;
      },
      memory: memory,
      now: () => clock,
      log: (_) {},
    );
  });

  tearDown(() {
    dir.deleteSync(recursive: true);
    if (memory.file.existsSync()) memory.file.deleteSync();
  });

  /// [n] blocks of 100 ms: the microphone and what the phone played.
  Future<void> feed(int n, {bool mic = false, bool far = false}) async {
    for (var i = 0; i < n; i++) {
      clock = clock.add(const Duration(milliseconds: 100));
      engine.audioOut.add(
        AudioBlock(mic ? tone() : hush(), far ? tone() : hush()),
      );
    }
    await pump();
  }

  test('silence opens no stream, so nothing is billed', () async {
    expect(await call.start(), isNull);
    await feed(50);
    expect(stt[Side.them], isEmpty);
    expect(stt[Side.me], isEmpty);
    final r = await call.stop();
    expect(r!.cost.usd, 0);
  });

  test('自己听 follows the engine: on a headset only', () async {
    await call.start();
    EngineStatus on(String output) => EngineStatus(
      running: true,
      injecting: true,
      monitor: MonitorStatus(
        output: output,
        requests: engine.monitorVolumes.length,
      ),
    );
    engine.statusOut.add(on('wired_headset'));
    await call.monitor!.setOn(true);
    expect(engine.monitorVolumes, [settings.monitorVolume]);
    // The call moves to the speaker: the room would hear it, so it goes off.
    engine.statusOut.add(on('speaker'));
    await pump(1);
    expect(settings.monitor, isFalse);
    expect(engine.monitorVolumes.last, 0);
  });

  test(
    '手机本地 hears the other side for free, one stream through silence',
    () async {
      await settings.setLanguages('ja', 'zh');
      await settings.setLocalSide(localThem);
      await call.start();
      await feed(5);
      await feed(10, far: true);
      expect(stt[Side.them], isEmpty);
      final id = kit.localSessions.single;
      kit.local(id, {
        'type': 'final',
        'seq': 0,
        'text': '来週の打ち合わせは木曜でいいですか',
        'startMs': 500,
        'endMs': 1800,
      });
      kit.local(id, {'type': 'translation', 'seq': 0, 'text': '下周的会定在周四可以吗'});
      await pump();
      final line = call.lines.single;
      expect(
        (line.who, line.atMs, line.translation, line.done),
        (Who.them, 500, '下周的会定在周四可以吗', true),
      );
      // Silence does not end it: a new one would find the recognizer busy.
      await feed(150);
      expect(kit.calls, isNot(contains('localFinish')));
      expect(kit.localSessions, [id]);
      expect(call.liveCost.farUsd, 0);
      // The user's side stays on Soniox.
      await feed(10, mic: true);
      expect(stt[Side.me], hasLength(1));
      await call.stop();
      expect(call.last!.cost.farUsd, 0);
    },
  );

  test('a stream reopened mid-call keeps the way the call started', () async {
    await settings.setLanguages('ja', 'zh');
    await settings.setLocalSide(localMe);
    await call.start();
    await feed(10, mic: true);
    // Changed during the call: from the next call on.
    for (final side in [localThem, '']) {
      await settings.setLocalSide(side);
      kit.local(kit.localSessions.last, {
        'type': 'error',
        'code': 'system',
        'fatal': false,
      });
      await pump();
      await feed(20, mic: true);
    }
    expect(kit.pairs, [('zh', 'ja'), ('zh', 'ja'), ('zh', 'ja')]);
    expect(stt[Side.me], isEmpty);
    expect(call.liveCost.meUsd, 0);
  });

  test(
    '手机本地 says what it needs, waits while busy, stops when it cannot',
    () async {
      await settings.setLanguages('ja', 'zh');
      await settings.setLocalSide(localMe);
      kit.localState = const {
        'system': 'supported',
        'translation': {
          'downloaded': ['en'],
        },
      };
      expect(await call.start(), '手机本地还差离线语音识别、离线翻译，在设置里补上，或换回 Soniox。');
      kit.localState = FakeVoiceKit().localState;
      expect(await call.start(), isNull);
      await feed(10, mic: true);
      // Another app holds the recognizer: the call goes on, says so, and
      // tries again.
      kit.local(kit.localSessions.single, {
        'type': 'error',
        'code': 'busy',
        'fatal': true,
      });
      await pump(20);
      expect(call.running, isTrue);
      expect(call.localNote, contains('你说的暂时听不到'));
      await feed(20, mic: true);
      expect(kit.pairs, hasLength(2));
      // Still held: the pause grows, though that stream had started.
      kit.local(kit.localSessions.last, {
        'type': 'error',
        'code': 'busy',
        'fatal': true,
      });
      await pump(20);
      await feed(15, mic: true);
      expect(kit.pairs, hasLength(2));
      await feed(10, mic: true);
      expect(kit.pairs, hasLength(3));
      final again = kit.localSessions.last;
      kit.local(again, {'type': 'final', 'seq': 0, 'text': '好的'});
      await pump();
      expect(call.localNote, isNull);
      // What a new stream cannot fix ends the call, with the reason.
      kit.local(again, {'type': 'error', 'code': 'language', 'fatal': true});
      await pump(20);
      expect(call.running, isFalse);
      // The stop under way: its record is written to disk.
      await call.stop();
      expect(call.last!.stopReason, '这台手机的离线识别不支持这个语言');
    },
  );

  test('a stream gets its preroll and what came while it connected', () async {
    await call.start();
    sttHold = Completer<void>();
    await feed(5);
    await feed(10, far: true);
    final them = stt[Side.them]!.single;
    expect(them.pcm.length, 0);
    sttHold!.complete();
    await pump();
    await feed(2, far: true);
    final block = hush().length;
    final got = them.pcm.toBytes();
    // 500 ms of silence before the first speech, then 1.2 s of it.
    expect(got.length, 17 * block);
    expect(got.take(5 * block).every((b) => b == 0), isTrue);
    expect(got.skip(5 * block).take(block).any((b) => b != 0), isTrue);
  });

  test(
    'a stream ends after 10 s of silence and its open time is billed',
    () async {
      await call.start();
      await feed(10, mic: true);
      expect(stt[Side.me], hasLength(1));
      // Open air: the echo gate releases each block 300 ms late.
      await feed(99);
      expect(stt[Side.me]!.single.disposed, isFalse);
      await feed(5);
      expect(stt[Side.me]!.single.disposed, isTrue);
      // Open from the first loud block to 10 s after the last one.
      expect(call.cost.meStreamMs, inInclusiveRange(10000, 11200));
      expect(call.cost.farStreamMs, 0);
    },
  );

  test("the user's sentence is translated and spoken into the call", () async {
    await settings.setSpeed(1.2);
    await call.start();
    await feed(10, mic: true);
    stt[Side.me]!.single.say('我们下周交样机。', translation: '来週サンプルを納品します。');
    await pump(20);
    expect(tts.single.texts, ['来週サンプルを納品します。']);
    expect(ttsSpeeds.single, 1.2);
    expect(engine.spoken, isNotEmpty);
    final line = call.lines.single;
    expect(line.spoken, isTrue);
    expect(call.cost.ttsChars, '来週サンプルを納品します。'.length);
    expect(call.cost.ttsMs, greaterThanOrEqualTo(200));
  });

  test('speech in their language from the microphone is not sent', () async {
    await call.start();
    await feed(10, mic: true);
    stt[Side.me]!.single.say('はい、そうです。', translation: '是的。', language: 'ja');
    await pump(20);
    expect(tts, isEmpty);
    expect(call.lines.single.note, contains('对方的声音'));
  });

  test(
    'in open air the echo of the other side is held back from recognition',
    () async {
      await call.start();
      engine.report(headset: false);
      await feed(30, mic: true, far: true);
      expect(stt[Side.them], hasLength(1));
      expect(stt[Side.me], isEmpty);
      // After the far end stops and its tail passes, the user's voice goes through.
      await feed(15, mic: true);
      expect(stt[Side.me], hasLength(1));
    },
  );

  test('on a headset both sides are recognized at once', () async {
    await call.start();
    engine.report(headset: true);
    await feed(10, mic: true, far: true);
    expect(stt[Side.them], hasLength(1));
    expect(stt[Side.me], hasLength(1));
  });

  test(
    'the bar: their lines in my language lead, missed ones are marked',
    () async {
      await call.start();
      await feed(10, far: true);
      final them = stt[Side.them]!.single;
      them.say('你好。', language: 'zh', endMs: 400);
      them.say('どうぞ。', language: 'ja', startMs: 500, endMs: 900);
      await pump(20);
      expect(engine.bars.last.map((l) => (l.original, l.translation)), [
        ('', '你好。'),
        ('どうぞ。', ''),
      ]);
      expect(call.lines.map((l) => l.note), [null, '没翻出来']);
    },
  );

  test('the other side is read to the user only on a headset', () async {
    settings.readToMe = true;
    await call.start();
    engine.report(headset: false);
    await feed(10, far: true);
    stt[Side.them]!.single.say(
      '納期は大丈夫ですか。',
      translation: '交期没问题吗？',
      language: 'ja',
    );
    await pump(20);
    expect(engine.monitored, isEmpty);
    engine.report(headset: true);
    stt[Side.them]!.single.say(
      '価格は？',
      translation: '价格呢？',
      language: 'ja',
      startMs: 1000,
      endMs: 1500,
    );
    await pump(20);
    expect(engine.monitored, isNotEmpty);
    expect(tts.single.texts, ['价格呢？']);
    // Captions show the other side.
    expect(engine.bars.last.map((l) => l.translation), contains('价格呢？'));
  });

  test(
    'a side nothing needs is not recognized or billed, and comes back when switched on',
    () async {
      await settings.setShowCaptions(false);
      await call.start();
      await feed(30, far: true);
      expect(stt[Side.them], isEmpty);
      expect(call.liveCost.farStreamMs, 0);
      expect(engine.bars, isEmpty);

      // On during the call: the next words are recognized and on the bar.
      clock = clock.add(const Duration(seconds: 5));
      await settings.setShowCaptions(true);
      await feed(10, far: true);
      stt[Side.them]!.single.say('はい。', translation: '好的。', language: 'ja');
      await pump(20);
      expect(engine.bars.last.single.translation, '好的。');

      // Off again: the open stream ends at once, nothing more is sent.
      await settings.setShowCaptions(false);
      await feed(1, far: true);
      await pump(20);
      expect(stt[Side.them]!.single.disposed, isTrue);
      final billed = call.cost.farStreamMs;
      await feed(30, far: true);
      expect(stt[Side.them], hasLength(1));
      expect(call.liveCost.farStreamMs, billed);

      // Quick switches are one change in the record.
      clock = clock.add(const Duration(seconds: 5));
      await settings.setReadToMe(true);
      await settings.setReadToMe(false);

      final r = (await call.stop())!;
      expect(r.parts.map((p) => p.on), [
        [partMine, partSpeak, partSuggest],
        [partCaptions, partMine, partSpeak, partSuggest],
        [partMine, partSpeak, partSuggest],
      ]);
      expect(r.parts[1].atMs, greaterThanOrEqualTo(8000));
      // Kept in the record.
      final again = (await CallStore(dir).list()).single;
      expect(again.parts.map((p) => p.atMs), r.parts.map((p) => p.atMs));
    },
  );

  test(
    'only the chosen apps, any profile; switched mid-call or put back',
    () async {
      // No choice yet: the call apps installed, both profiles, not music.
      await settings.setMicMode(2);
      expect(call.newSoundChecker().refusal(), isNull);
      await call.start();
      expect(engine.starts.single, [wechat.uid, zoom.uid, workWechat.uid]);
      expect(engine.micModes.single, 2);
      // 试音 records the microphone by itself: never over a call.
      expect(call.newSoundChecker().refusal(), contains('通话翻译进行中'));
      expect(settings.recent.toSet(), {
        keyOf(wechat),
        keyOf(workWechat),
        keyOf(zoom),
      });

      await settings.setApps({keyOf(workWechat)}, all: false);
      expect(engine.switches, [
        [workWechat.uid],
      ]);
      expect(settings.recent.first, keyOf(workWechat));

      // The engine keeps the old apps: so does the choice.
      engine.refuseApps = '注册注入失败（-1）';
      await settings.setApps({keyOf(music)}, all: false);
      await pumpEventQueue();
      expect(engine.switches.last, [music.uid]);
      expect(settings.apps, {keyOf(workWechat)});
      expect(call.appsNote, '换 App 没成功，还在翻译工作微信，可以再试一次');
      expect(engine.switches, hasLength(2));

      // None chosen: the call goes on with the apps it has.
      await settings.setApps({}, all: false);
      expect(engine.switches, hasLength(2));
      expect(call.appsNote, contains('至少选一个'));
      engine.refuseApps = null;
      await settings.setApps({}, all: true);
      expect(engine.switches.last, isEmpty);
      expect(call.appsNote, isNull);

      await call.stop();
      await settings.setApps({}, all: false);
      expect(await call.start(), '先选择翻译哪个 App 里的通话。');
      expect(engine.starts, hasLength(1));
    },
  );

  test(
    'switches are answered in order; a failed one goes back to the apps in use',
    () async {
      await settings.setApps({keyOf(wechat)}, all: false);
      await call.start();
      engine.holdApps = true;
      await settings.setApps({keyOf(wechat), keyOf(zoom)}, all: false);
      await settings.setApps({keyOf(zoom)}, all: false);
      expect(engine.switches, [
        [wechat.uid, zoom.uid],
        [zoom.uid],
      ]);
      // The first fails while the second is on its way: nothing goes back yet.
      engine.heldApps[0].complete('忙');
      await pumpEventQueue();
      expect(settings.apps, {keyOf(zoom)});
      // The second fails too: back to WeChat, which the engine still uses, and
      // not to the first switch, which it never used. No switch is asked again.
      engine.heldApps[1].complete('忙');
      await pumpEventQueue();
      expect(settings.apps, {keyOf(wechat)});
      expect(engine.switches, hasLength(2));
      expect(call.appsNote, '换 App 没成功，还在翻译微信，可以再试一次');

      // One that worked, then one that failed: back to the one that worked.
      await settings.setApps({keyOf(zoom)}, all: false);
      await settings.setApps({keyOf(workWechat)}, all: false);
      engine.heldApps[2].complete(null);
      engine.heldApps[3].complete('忙');
      await pumpEventQueue();
      expect(settings.apps, {keyOf(zoom)});
      expect(engine.switches, hasLength(4));
    },
  );

  test(
    'with 说进通话 off the user is still written down, not said; with 我的字幕 off too, not heard',
    () async {
      await settings.setSpeakForMe(false);
      await call.start();
      expect(engine.injects, [false]);
      await feed(10, mic: true);
      stt[Side.me]!.single.say('我们下周交样机。', translation: '来週納品します。');
      await pump(20);
      final mine = call.lines.single;
      expect(
        (mine.who, mine.text, mine.spoken, mine.note),
        (Who.me, '我们下周交样机。', false, '说进通话关着，没有送进通话'),
      );
      expect(engine.spoken, isEmpty);

      // 我的字幕 off as well: the stream ends, nothing more is billed.
      await settings.setTranscribeMe(false);
      await feed(1, mic: true);
      await pump(20);
      expect(stt[Side.me]!.single.disposed, isTrue);
      final billed = call.cost.meStreamMs;
      await feed(30, mic: true);
      expect(stt[Side.me], hasLength(1));
      expect(call.liveCost.meStreamMs, billed);

      // Talking to the agent: the call gets silence from the press, the
      // user's voice again after the release.
      settings.llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;
      await settings.setAgentProactive(true);
      await pump(20);
      call.holdToAsk();
      expect(engine.injects, [false, true]);
      await feed(10, mic: true);
      expect(stt[Side.me], hasLength(2));
      call.releaseToAsk();
      expect(engine.injects, [false, true, false]);
      await feed(120);

      // 说进通话 on during the call: our speech goes in again, and the user
      // is heard for it although 我的字幕 is off.
      await settings.setSpeakForMe(true);
      expect(engine.injects, [false, true, false, true]);
      await feed(10, mic: true);
      stt[Side.me]!.last.say('价格不变。', translation: '価格は同じです。');
      await pump(20);
      expect(call.lines.last.spoken, isTrue);
      final r = (await call.stop())!;
      expect(
        r.lines.where((l) => l.who == Who.me && !l.toAgent).map((l) => l.text),
        ['我们下周交样机。', '价格不变。'],
      );
    },
  );

  test(
    '只转写: the original on the bar and in the record, nothing translated or said',
    () async {
      // Translating needs two languages; only transcribing does not.
      await settings.setLanguages('zh', 'zh');
      expect(await call.start(), contains('不用翻译'));
      await settings.setTranslate(false);
      expect(settings.parts, [partCaptions, partMine, partSuggest]);
      expect(await call.start(), isNull);
      expect(engine.injects, [false]);
      await feed(10, far: true);
      await feed(10, mic: true);
      stt[Side.them]!.single.say('下周三可以吗？');
      stt[Side.me]!.single.say('可以，下午两点。');
      await pump(20);
      expect(engine.barTitles.last, '中文原文');
      expect(
        [for (final l in engine.bars.last) (l.original, l.translation)],
        [('', '下周三可以吗？')],
      );
      expect([for (final l in call.lines) l.note], [null, null]);
      expect(engine.spoken, isEmpty);
      final r = (await call.stop())!;
      expect((r.translated, r.languages), (false, '只转写，中文'));
      final again = (await CallStore(dir).list()).single;
      expect(again.translated, isFalse);
      expect(r.parts.single.on, [partCaptions, partMine, partSuggest]);
    },
  );

  test(
    'a suggestion confirmed while 说进通话 is off is still said into the call',
    () async {
      settings.llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;
      await settings.setSpeakForMe(false);
      replies = [
        const LlmReply(
          '',
          [
            (
              id: 'c1',
              name: 'suggest_reply',
              args: {'say': '二週間延ばせます。', 'gloss': '可以延两周。', 'why': '对方问交期'},
            ),
          ],
          500,
          40,
        ),
        const LlmReply('', [], 10, 1),
      ];
      await call.start();
      await feed(10, far: true);
      stt[Side.them]!.single.say(
        '納期を延ばせますか。',
        translation: '交期能延吗？',
        language: 'ja',
      );
      await feed(10);
      await pump(20);
      final agent = call.agent!;
      call.confirm(agent.pending.single.id);
      await pump(20);
      expect(engine.spoken, isNotEmpty);
      expect(call.lines.last.spoken, isTrue);
      // Played over the user's own voice: no switch to wait for, none to cut.      expect(engine.injects, [false]);
      await call.stop();
    },
  );

  test(
    "the agent's suggestion is spoken only after the user confirms it",
    () async {
      settings.llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;
      replies = [
        const LlmReply(
          '',
          [
            (
              id: 'c1',
              name: 'suggest_reply',
              args: {'say': '二週間延ばせます。', 'gloss': '可以延两周。', 'why': '对方问交期'},
            ),
          ],
          500,
          40,
        ),
        // The edited wording, back in the user's language.
        const LlmReply('只要两周的话，可以延。', [], 30, 10),
      ];
      await call.start(topic: '交期最多再给两周。');
      await feed(10, far: true);
      stt[Side.them]!.single.say(
        '納期を延ばせますか。',
        translation: '交期能延吗？',
        language: 'ja',
      );
      await feed(10);
      await pump(20);
      final agent = call.agent!;
      expect(agent.pending.single.say, '二週間延ばせます。');
      // The call's topic reaches the agent as the user's private note.
      expect(
        llms.single.asked.single.last['content'],
        contains('User, privately to you: 交期最多再给两周。'),
      );
      expect(tts, isEmpty);
      expect(engine.spoken, isEmpty);

      agent.edit(agent.pending.single.id, '二週間なら延ばせます。');
      call.confirm(agent.drafts.single.id);
      // Tapped, not yet said: the log waits for the speech.
      expect(call.agentLog.map((e) => e.did), [AgentDid.suggested]);
      await pump(20);
      expect(
        [for (final e in call.agentLog) (e.did, e.text)],
        [(AgentDid.suggested, '二週間延ばせます。'), (AgentDid.said, '二週間なら延ばせます。')],
      );
      expect(tts.single.texts, ['二週間なら延ばせます。']);
      expect(engine.spoken, isNotEmpty);
      final said = call.lines.last;
      expect(said.fromAgent, isTrue);
      // Not the original suggestion's meaning: what the user actually said.
      expect(said.text, '只要两周的话，可以延。');
      expect(said.glossing, isFalse);
      expect(llms.single.asked.last.last['content'], '二週間なら延ばせます。');
      expect(call.cost.llmIn, 530);
    },
  );

  test('a suggestion that was not said is not logged as said', () async {
    settings.llmKey = 'x';
    settings.llmConsent = settings.llmConsentId;
    replies = [
      const LlmReply(
        '',
        [
          (
            id: 'c1',
            name: 'suggest_reply',
            args: {'say': '二週間延ばせます。', 'gloss': '可以延两周。'},
          ),
        ],
        500,
        40,
      ),
      const LlmReply('', [], 10, 1),
    ];
    await call.start();
    await feed(10, far: true);
    stt[Side.them]!.single.say(
      '納期を延ばせますか。',
      translation: '交期能延吗？',
      language: 'ja',
    );
    await feed(10);
    await pump(20);
    // The voice service rejects the sentence.
    ttsFail = 'invalid_request';
    call.confirm(call.agent!.pending.single.id);
    await pump(20);
    expect(call.lines.last.spoken, isFalse);
    await call.stop();
    final kept = (await call.store.list()).single;
    expect(kept.agentLog.map((e) => e.did), [AgentDid.suggested]);
  });

  test('without consent no call text goes to the model', () async {
    settings.llmKey = 'x';
    await call.start();
    await feed(10, far: true);
    stt[Side.them]!.single.say(
      '納期を延ばせますか。',
      translation: '交期能延吗？',
      language: 'ja',
    );
    await pump(20);
    expect(call.agent, isNull);
    final r = await call.stop();
    expect(llms.expand((l) => l.asked), isEmpty);
    expect(r!.minutes, isNull);
  });

  test('a rejected key stops the call with the reason', () async {
    await call.start();
    await feed(10, mic: true);
    stt[Side.me]!.single.fail('credentials');
    await pump(20);
    expect(call.running, isFalse);
    // A tap on 结束 now joins the stop the error started, if it still runs.
    await call.stop();
    expect(call.last!.stopReason, 'Soniox API Key 无效');
    expect(engine.stoppedWith, 'Soniox API Key 无效');
    expect((await call.store.list()).single.stopReason, 'Soniox API Key 无效');
  });

  test(
    'a stop from the notification is no problem; a lost service is',
    () async {
      await call.start();
      engine.statusOut.add(const EngineStatus(ended: true));
      expect(call.running, isFalse);
      await call.stop(); // joins the stop under way
      expect(call.problem, isNull);
      expect(call.last!.stopReason, isNull);

      await call.start();
      engine.statusOut.add(
        const EngineStatus(ended: true, error: 'Shizuku 或通话服务已断开'),
      );
      expect(call.running, isFalse);
      await call.stop();
      expect(call.problem, 'Shizuku 或通话服务已断开');
      expect(call.last!.stopReason, 'Shizuku 或通话服务已断开');
    },
  );

  test(
    'a call started while the last one is ending keeps its own state',
    () async {
      await call.start();
      await feed(10, far: true);
      final slow = stt[Side.them]!.single..holdFinish = Completer<void>();
      final stopping = call.stop();
      var started = false;
      final starting = call.start().then((why) {
        started = true;
        return why;
      });
      await pump(20);
      // Its ending would otherwise stop the engine under the new call.
      expect(started, isFalse);
      slow.holdFinish!.complete();
      await stopping;
      expect(await starting, isNull);
      expect(call.running, isTrue);
      // The new call still hears the phone.
      engine.statusOut.add(const EngineStatus(ended: true, error: '通话服务没有响应'));
      await pump(20);
      // The stop under way, saving the record.
      await call.stop();
      expect(call.running, isFalse);
      expect(call.problem, '通话服务没有响应');
    },
  );

  test(
    'consent withdrawn mid-call: no more call text goes to the model',
    () async {
      settings.llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;
      await call.start();
      await feed(10, far: true);
      final them = stt[Side.them]!.single;
      them.say('一つ目。', translation: '第一。', language: 'ja', endMs: 500);
      await feed(10); // a pause ends their turn
      await pump(20);
      final asked = llms.single.asked.length;
      expect(asked, 1);

      final agent = call.agent!;
      // Between the switch and the saved setting, the agent itself refuses.
      settings.llmConsent = '';
      await agent.ask('说得客气一点');
      expect(llms.single.asked.length, asked);

      await settings.setLlmConsent(false);
      expect(call.agent, isNull);
      expect(call.agentOff, contains('还没同意'));
      clock = clock.add(const Duration(seconds: 30));
      them.say(
        '二つ目。',
        translation: '第二。',
        language: 'ja',
        startMs: 600,
        endMs: 900,
      );
      await pump(20);
      expect(llms.expand((l) => l.asked).length, asked);
      // Nor the minutes.
      final r = await call.stop();
      expect(r!.minutes, isNull);
      expect(llms.expand((l) => l.asked).length, asked);
    },
  );

  group('agent', () {
    setUp(() {
      settings.llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;
    });

    test('looks once their turn is over, not after each sentence', () async {
      await call.start();
      await feed(10, far: true);
      final them = stt[Side.them]!.single;
      them.say('一つ目。', translation: '第一。', language: 'ja', endMs: 500);
      await pump(20);
      // Still talking: the second sentence of the same turn.
      await feed(10, far: true);
      them.say(
        '二つ目。',
        translation: '第二。',
        language: 'ja',
        startMs: 600,
        endMs: 900,
      );
      await pump(20);
      expect(llms.single.asked, isEmpty);
      await feed(10);
      await pump(20);
      expect(llms.single.asked, hasLength(1));
      expect(llms.single.asked.single.last['content'], contains('第二。'));
    });

    test('withdraws a suggestion that no longer fits', () async {
      replies = [
        const LlmReply(
          '',
          [
            (
              id: 'c1',
              name: 'suggest_reply',
              args: {'say': 'はい。', 'gloss': '好的。'},
            ),
          ],
          100,
          10,
        ),
        const LlmReply(
          '',
          [
            (id: 'c2', name: 'withdraw', args: {'id': 1}),
          ],
          100,
          10,
        ),
      ];
      await call.start();
      await feed(10, far: true);
      stt[Side.them]!.single.say('いいですか。', translation: '可以吗？', language: 'ja');
      await feed(10);
      await pump(20);
      expect(call.agent!.pending.single.say, 'はい。');
      // The user answers by themselves; at their pause the agent looks again.
      clock = clock.add(const Duration(seconds: 20));
      await feed(10, mic: true);
      stt[Side.me]!.single.say('可以。', translation: 'いいです。', language: 'zh');
      // The microphone gate holds blocks back, so the pause ends later.
      await feed(20);
      await pump(20);
      expect(llms.single.asked, hasLength(2));
      expect(call.agent!.pending, isEmpty);
    });

    test(
      'a declined suggestion stays where the agent reads it, and the record keeps the log',
      () async {
        replies = [
          const LlmReply(
            '',
            [
              (
                id: 'c1',
                name: 'suggest_reply',
                args: {'say': '来週です。', 'gloss': '下周。'},
              ),
              (
                id: 'c2',
                name: 'suggest_reply',
                args: {'say': '確認します。', 'gloss': '我确认一下。'},
              ),
            ],
            100,
            10,
          ),
          const LlmReply(
            '',
            [
              (
                id: 'c3',
                name: 'suggest_reply',
                args: {'say': '明日お返事します。', 'gloss': '明天回复您。', 'replaces': 2},
              ),
              (id: 'c4', name: 'tell_user', args: {'text': '对方第二次问交期'}),
            ],
            100,
            10,
          ),
          const LlmReply('', [], 100, 10),
        ];
        Future<void> them(String ja, String zh, int atMs) async {
          clock = clock.add(const Duration(seconds: 20));
          await feed(10, far: true);
          stt[Side.them]!.last.say(
            ja,
            translation: zh,
            language: 'ja',
            startMs: atMs,
            endMs: atMs + 300,
          );
          await feed(10);
          await pump(20);
        }

        await call.start();
        await them('納期は？', '交期呢？', 0);
        final agent = call.agent!;
        agent.dismiss(agent.pending.firstWhere((d) => d.say == '来週です。').id);
        await them('納期はいつですか。', '交期是什么时候？', 1000);
        await them('どうですか。', '怎么样？', 2000);
        expect(llms.first.asked, hasLength(3));
        final third = '${llms.first.asked[2].last['content']}';
        expect(
          third,
          contains('Suggestions the user declined:\n- 来週です。 (下周。)'),
        );
        // Taken back by the agent itself, not declined by the user.
        expect(third, isNot(contains('確認します。')));

        await call.stop();
        final kept = (await call.store.list()).single.agentLog;
        expect(
          [for (final e in kept) (e.did, e.text)],
          [
            (AgentDid.suggested, '来週です。'),
            (AgentDid.suggested, '確認します。'),
            (AgentDid.declined, '来週です。'),
            (AgentDid.withdrew, '確認します。'),
            (AgentDid.suggested, '明日お返事します。'),
            (AgentDid.told, '对方第二次问交期'),
          ],
        );
        expect(kept[2].detail, '下周。');
        // On the call's timeline, as the lines are.
        expect(kept.first.atMs, lessThan(kept.last.atMs));
      },
    );

    test('a rejected key stops the agent until the key changes', () async {
      await call.start();
      llms.single.fail = const LlmException('unauthorized', status: 401);
      await feed(10, far: true);
      final them = stt[Side.them]!.single;
      them.say('一つ目。', translation: '第一。', language: 'ja', endMs: 500);
      await feed(10);
      await pump(20);
      expect(call.agent!.halted, contains('失效'));
      clock = clock.add(const Duration(seconds: 30));
      await feed(10, far: true);
      them.say(
        '二つ目。',
        translation: '第二。',
        language: 'ja',
        startMs: 600,
        endMs: 900,
      );
      await feed(10);
      await pump(20);
      await call.agent!.ask('帮我回答');
      expect(llms.single.asked, hasLength(1));

      // A new key during the call: a new agent, which knows the call so far.
      await settings.setLlm(
        preset: settings.llmPreset,
        baseUrl: settings.llmBaseUrl,
        model: settings.llmModel,
        key: 'y',
      );
      settings.llmConsent = settings.llmConsentId;
      await call.agent!.ask('帮我回答');
      expect(llms, hasLength(2));
      expect(call.agent!.halted, isNull);
      expect(llms.last.asked.single.last['content'], contains('第二。'));
    });

    test(
      'said while holding the microphone: to the agent, never the call',
      () async {
        await call.start();
        await feed(10);
        call.holdToAsk();
        expect(call.holding, isTrue);
        await feed(10, mic: true);
        final me = stt[Side.me]!.single;
        me.say(
          '价格别低于 42 美元。',
          translation: '42ドルより下は難しいです。',
          // The stream opened at the press: its times start there.
          startMs: 100,
          endMs: 900,
        );
        call.releaseToAsk();
        await feed(10);
        await pump(20);
        expect(engine.spoken, isEmpty);
        expect(call.lines.single.toAgent, isTrue);
        final asked = llms.single.asked.single.last['content'];
        expect(asked, contains('User, privately to you: 价格别低于 42 美元。'));
        expect(asked, contains('asked you something privately'));

        // The request stays with the agent for the rest of the call.
        clock = clock.add(const Duration(seconds: 20));
        await feed(10, far: true);
        stt[Side.them]!.single.say(
          '40ドルでは?',
          translation: '40 美元呢？',
          language: 'ja',
          startMs: 4000,
          endMs: 4800,
        );
        await feed(10);
        await pump(20);
        expect(llms.single.asked, hasLength(2));
        expect(
          llms.single.asked.last.last['content'],
          contains('User, privately to you: 价格别低于 42 美元。'),
        );
        expect(engine.spoken, isEmpty);
      },
    );

    test(
      'in open air, a sentence begun just before the press stays out',
      () async {
        await call.start();
        // No headset: the echo gate holds the microphone back a few blocks.
        await feed(10);
        await feed(6, mic: true);
        final me = stt[Side.me]!.single;
        final press = 1600;
        call.holdToAsk();
        // The cut waits for the audio of the press to reach recognition.
        expect(me.finalizes, 0);
        await feed(10, mic: true);
        expect(me.finalizes, 1);
        // One sentence from 300 ms before the press into the hold. The
        // stream's times start at its preroll, call time 100 here.
        me.say(
          '好的，告诉他最低 42 美元。',
          translation: 'はい、最低42ドルと伝えて。',
          startMs: press - 300 - 100,
          endMs: press + 800 - 100,
        );
        await pump(5);
        expect(call.lines.single.atMs, press - 300);
        call.releaseToAsk();
        await feed(20);
        await pump(20);
        expect(engine.spoken, isEmpty);
        expect(call.lines.single.toAgent, isTrue);
        expect(llms.single.asked.single.last['content'], contains('42 美元'));
      },
    );

    test(
      'in open air, speech right after the release goes into the call',
      () async {
        await call.start();
        await feed(10);
        await feed(6, mic: true);
        final me = stt[Side.me]!.single;
        const press = 1600, release = 2600;
        call.holdToAsk();
        await feed(10, mic: true);
        // Stream times start at its preroll, call time 100 here.
        me.say(
          '告诉他最低 42 美元。',
          translation: '最低42ドルと伝えて。',
          startMs: press - 100,
          endMs: release - 200,
        );
        call.releaseToAsk();
        expect(me.finalizes, 1);
        // Still talking, now to the other side.
        await feed(10, mic: true);
        expect(me.finalizes, 2);
        me.say(
          '好的，没问题。',
          translation: 'はい、問題ありません。',
          startMs: release - 100,
          endMs: release + 700,
        );
        await feed(20);
        await pump(20);
        expect(call.lines.map((l) => l.toAgent), [true, false]);
        expect(engine.spoken, isNotEmpty);
      },
    );

    test(
      'a stream closed during a long hold: the next speech is for the call',
      () async {
        await call.start();
        engine.report(headset: true);
        await feed(5);
        call.holdToAsk();
        // Held, nothing said, long enough for the stream to close.
        await feed(10, mic: true);
        await feed(120);
        call.releaseToAsk();
        final release = call.callMs;
        await pump(5);
        await feed(10, mic: true);
        stt[Side.me]!.last.say(
          '好的，没问题。',
          translation: 'はい、問題ありません。',
          startMs: 0,
          endMs: 800,
        );
        await feed(20);
        await pump(20);
        final line = call.lines.last;
        expect(line.atMs, greaterThanOrEqualTo(release - 200));
        expect(line.toAgent, isFalse);
        expect(engine.spoken, isNotEmpty);
      },
    );

    test(
      'nothing heard says so; a late sentence still stays out of the call',
      () async {
        await call.start();
        await feed(10);
        call.holdToAsk();
        await feed(10, mic: true);
        call.releaseToAsk();
        await feed(45);
        await pump(20);
        expect(call.askNote, contains('没听到'));
        expect(llms.single.asked, isEmpty);

        // Recognition was slow: the sentence from the held time arrives now.
        stt[Side.me]!.single.say(
          '更客气一点。',
          translation: 'もう少し丁寧に。',
          startMs: 200,
          endMs: 800,
        );
        await pump(20);
        expect(engine.spoken, isEmpty);
        expect(llms.single.asked.single.last['content'], contains('更客气一点。'));
      },
    );

    test(
      'out of balance, it stops until the user says they topped up',
      () async {
        await call.start();
        llms.single.fail = const LlmException('quota', status: 402);
        await feed(10, far: true);
        stt[Side.them]!.single.say('一つ目。', translation: '第一。', language: 'ja');
        await feed(10);
        await pump(20);
        expect(call.agent!.halted, contains('余额不足'));
        await call.agent!.ask('帮我回答');
        expect(llms.single.asked, hasLength(1));

        call.retryAgent();
        await call.agent!.ask('帮我回答');
        expect(llms, hasLength(2));
        expect(llms.last.asked, hasLength(1));
        expect(call.agent!.halted, isNull);
      },
    );

    test(
      'a call without the agent says why; consent starts it at once',
      () async {
        settings.llmConsent = '';
        await call.start();
        expect(call.agent, isNull);
        expect(call.agentOff, contains('还没同意'));
        await settings.setLlmConsent(true);
        expect(call.agent, isNotNull);
        expect(call.agentOff, isNull);
        await call.stop();
        settings.llmKey = '';
        await call.start();
        expect(call.agentOff, contains('API Key'));
      },
    );
  });

  test('a finished call is kept with its cost, minutes and export', () async {
    settings.llmKey = 'x';
    settings.llmConsent = settings.llmConsentId;
    await call.start();
    await feed(10, far: true);
    stt[Side.them]!.single.say(
      '来週までに見積もりをください。',
      translation: '请在下周前给报价。',
      language: 'ja',
    );
    await pump(20);
    // A private request: kept with the call, not part of its minutes or
    // export.
    await call.ask('报价别低于 42 美元');
    replies = [
      const LlmReply(
        '{"key_points":[{"text":"对方要报价","refs":[1]}],"decisions":[],'
        '"action_items":[{"task":"下周前发报价","owner":"我","due":"下周","refs":[1]}],'
        '"open_questions":[]}',
        [],
        800,
        60,
      ),
    ];
    final r = await call.stop();
    expect(r!.minutes!.actions.single.task, '下周前发报价');
    expect(r.cost.farStreamMs, greaterThan(0));
    expect(r.cost.llmIn, greaterThanOrEqualTo(800));
    expect(settings.calls, 1);
    expect(settings.total.llmIn, r.cost.llmIn);

    final kept = await CallStore(dir).list();
    expect(kept.single.lines.first.translation, '请在下周前给报价。');
    expect(kept.single.lines.last.toAgent, isTrue);
    expect(llms.last.asked.last.last['content'], isNot(contains('42 美元')));
    expect(kept.single.minutes!.keyPoints.single.text, '对方要报价');

    final md = renderMeetingMarkdown(
      meetingDocument(kept.single, exportedAt: DateTime.utc(2026, 12, 9)),
    );
    expect(md, contains('format: "koto-meeting/1"'));
    expect(md, contains('来週までに見積もりをください。'));
    expect(md, contains('请在下周前给报价。'));
    expect(md, contains('下周前发报价'));
    expect(md, contains('对方'));
    expect(md, isNot(contains('42 美元')));
    // The export names the version that wrote it.
    final version = RegExp(
      r'^version: ([\d.]+)\+',
      multiLine: true,
    ).firstMatch(File('pubspec.yaml').readAsStringSync())![1]!;
    expect(appVersion, startsWith('$version '));
  });

  test('the agent stops looking on its own past the spending cap', () async {
    settings.llmKey = 'x';
    settings.llmConsent = settings.llmConsentId;
    // About $0.50 of deepseek-flash input per look.
    replies = [const LlmReply('', [], 1700000, 0)];
    await call.start();
    await feed(10, far: true);
    final them = stt[Side.them]!.single;
    them.say('一つ目。', translation: '第一。', language: 'ja');
    await feed(10);
    await pump(20);
    clock = clock.add(const Duration(minutes: 1));
    them.say(
      '二つ目。',
      translation: '第二。',
      language: 'ja',
      startMs: 1000,
      endMs: 1500,
    );
    await pump(20);
    expect(llms.single.asked, hasLength(1));
    // The user is told why the suggestions stopped.
    expect(call.agent!.held, contains('上限'));
    // The user's own request still goes through.
    await call.agent!.ask('帮我总结一下');
    expect(llms.single.asked, hasLength(2));
    expect(call.agent!.busy, isFalse);
  });

  test(
    'the agent remembers across calls, and with memory off reads and saves nothing',
    () async {
      settings.llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;

      /// The agent's request (not the minutes') in the last call.
      List<Map<String, Object?>> lastLook() => llms
          .expand((l) => l.asked)
          .where((m) => '${m.first['content']}'.startsWith('You assist'))
          .last;
      Future<void> talk() async {
        await feed(10, far: true);
        stt[Side.them]!.last.say(
          '納期はいつですか。',
          translation: '交期是什么时候？',
          language: 'ja',
        );
        await feed(10);
        await pump(20);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      const remember = LlmReply(
        '',
        [
          (id: 'c1', name: 'remember', args: {'text': '用户在山田工业做采购，对方叫他王先生'}),
        ],
        100,
        10,
      );
      replies = [remember];
      await call.start(topic: '和山田确认交期');
      await talk();
      expect(llms.first.offered.first, containsAll(['remember', 'forget']));
      expect(memory.items.single.text, '用户在山田工业做采购，对方叫他王先生');
      // Shown in the call, where the user can take it back (wait for async save).
      for (var i = 0; i < 50 && call.agent!.saved.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(call.agent!.saved.single.item, memory.items.single);
      await call.stop();
      clock = clock.add(const Duration(minutes: 5));

      // The next call: what it remembers is in the prompt; earlier calls
      // only when the agent looks them up, and the result comes back to it.
      const search = LlmReply(
        '',
        [
          (id: 's1', name: 'search_calls', args: {'query': '山田  交期'}),
        ],
        100,
        10,
      );
      replies = [search, const LlmReply('', [], 100, 10)];
      await call.start();
      await talk();
      var system = '${lastLook().first['content']}';
      expect(system, contains('[1] 用户在山田工业做采购，对方叫他王先生'));
      expect(system, isNot(contains('和山田确认交期')));
      final agentLlm = llms.lastWhere((l) => l.offered.first.isNotEmpty);
      expect(
        agentLlm.offered.first,
        containsAll(['search_calls', 'read_call']),
      );
      final found = lastLook().where((m) => m['role'] == 'tool').single;
      expect('${found['content']}', contains('The user told you: 和山田确认交期'));
      expect(call.agent!.looked, ['查了以前的通话：山田、交期']);
      await call.stop();
      clock = clock.add(const Duration(minutes: 5));

      // Off: nothing read, nothing saved, no memory tools offered, even
      // when the model asks for them anyway.
      await memory.setOn(false);
      replies = [
        LlmReply('', [...remember.calls, ...search.calls], 100, 10),
      ];
      await call.start();
      await talk();
      final asked = lastLook().map((m) => '${m['content']}').join('\n');
      expect(asked, isNot(contains('山田工业')));
      expect(asked, isNot(contains('和山田确认交期')));
      final offLlm = llms.lastWhere((l) => l.offered.first.isNotEmpty);
      expect(offLlm.offered.first, isNot(contains('remember')));
      expect(offLlm.offered.first, isNot(contains('search_calls')));
      expect(offLlm.asked, hasLength(1));
      expect(call.agent!.saved, isEmpty);
      expect(call.agent!.looked, isEmpty);
      await call.stop();
      clock = clock.add(const Duration(minutes: 5));

      // Kept on the phone, off included; what was saved stays.
      final again = Memory(memory.file);
      await again.load();
      expect(again.on, isFalse);
      expect(again.items.single.text, '用户在山田工业做采购，对方叫他王先生');

      // A call made with memory off is not looked up later either.
      final calls = await CallArchive(CallStore(dir)).search(query: '納期');
      expect(RegExp(r'^id ', multiLine: true).allMatches(calls), hasLength(2));
    },
  );

  test(
    'taking back a save restores what it changed and nothing else',
    () async {
      settings.llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;
      Future<void> talk() async {
        await feed(10, far: true);
        stt[Side.them]!.last.say('値段は？', translation: '价格呢？', language: 'ja');
        await feed(10);
        await pump(20);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      LlmReply remember(String text, {int? replaces}) => LlmReply(
        '',
        [
          (
            id: 'c1',
            name: 'remember',
            args: {'text': text, 'replaces': ?replaces},
          ),
        ],
        100,
        10,
      );

      // The agent changes an older item; the undo brings the old text back.
      final usd = await memory.add('报价默认用美元');
      replies = [remember('报价默认用美元，含税', replaces: usd.id)];
      await call.start();
      await talk();
      expect(memory.items.single.text, '报价默认用美元，含税');
      for (var i = 0; i < 50 && call.agent!.saved.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      await call.agent!.unsave(call.agent!.saved.single);
      expect(memory.items.single.text, '报价默认用美元');
      await call.stop();
      clock = clock.add(const Duration(minutes: 5));

      // The user deletes the agent's new item in the memory page and adds
      // another: the call's undo, still shown, leaves the new one alone.
      replies = [remember('对方叫我王先生')];
      await call.start();
      await talk();
      for (var i = 0; i < 50 && call.agent!.saved.isEmpty; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      final shown = call.agent!.saved.single;
      await memory.forget(shown.item.id);
      final mine = await memory.add('交期按工作日算');
      expect(mine.id, isNot(shown.item.id));
      await call.agent!.unsave(shown);
      expect(memory.items.map((i) => i.text), ['报价默认用美元', '交期按工作日算']);
      await call.stop();
      clock = clock.add(const Duration(minutes: 5));

      // Ids stay unique after a restart too.
      final again = Memory(memory.file);
      await again.load();
      await again.forget(mine.id);
      expect((await again.add('新的')).id, greaterThan(mine.id));
    },
  );

  test('0.1.3 背景资料 becomes something the assistant remembers', () async {
    final storage = MemoryStorage()..values['background'] = '我是山田工业的采购王';
    final s = CallSettings(storage);
    await s.load();

    // Not saved: it stays in settings for the next start.
    final broken = Memory(File('/proc/nope/memory.json'));
    await s.moveBackgroundInto(broken);
    expect(storage.values['background'], '我是山田工业的采购王');

    // Saved, while memory is off too; then it leaves settings.
    await memory.setOn(false);
    await s.moveBackgroundInto(memory);
    expect(memory.items.single.text, '我是山田工业的采购王');
    expect(storage.values.containsKey('background'), isFalse);
    final again = Memory(memory.file);
    await again.load();
    expect(again.items.single.text, '我是山田工业的采购王');
  });

  test('lookups are bounded per call and in length', () async {
    settings.llmKey = 'x';
    settings.llmConsent = settings.llmConsentId;
    Future<void> talk(String ja, String zh) async {
      await feed(10, far: true);
      stt[Side.them]!.last.say(ja, translation: zh, language: 'ja');
      await feed(10);
      await pump(20);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    // An earlier call with a long line.
    await call.start();
    await talk('山田${'あ' * 5000}', '山田');
    await call.stop();
    clock = clock.add(const Duration(minutes: 5));

    // A model that keeps searching.
    replies = [
      const LlmReply(
        '',
        [
          (id: 's1', name: 'search_calls', args: {'query': '山田'}),
        ],
        100,
        10,
      ),
    ];
    await call.start();
    await talk('今日は。', '你好。');
    final l = llms.lastWhere((l) => l.offered.first.isNotEmpty);
    final limit = const AgentLimits().lookupsPerCall;
    expect(call.agent!.looked, hasLength(limit));
    expect(l.offered[limit - 1], contains('search_calls'));
    expect(l.offered[limit], isNot(contains('search_calls')));
    final results = l.asked.last.where((m) => m['role'] == 'tool');
    expect(results, hasLength(limit));
    final first = '${results.first['content']}';
    expect(
      first,
      hasLength(const AgentLimits().lookupChars + '\n(cut off)'.length),
    );
    expect(first, endsWith('(cut off)'));
    await call.stop();
    clock = clock.add(const Duration(minutes: 5));
  });

  test(
    'a deleted call leaves the phone, the lookups and what came from it',
    () async {
      settings.llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;
      Future<void> talk(String ja, String zh) async {
        await feed(10, far: true);
        stt[Side.them]!.last.say(ja, translation: zh, language: 'ja');
        await feed(10);
        await pump(20);
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }

      // Call A: the agent saves something; call B is kept.
      replies = [
        const LlmReply(
          '',
          [
            (id: 'c1', name: 'remember', args: {'text': '对方的账号是 7788'}),
          ],
          100,
          10,
        ),
        const LlmReply('', [], 100, 10),
      ];
      await call.start();
      await talk('口座は7788です。', '账号是7788。');
      final a = (await call.stop())!;
      clock = clock.add(const Duration(minutes: 5));
      replies = [const LlmReply('', [], 100, 10)];
      await call.start();
      await talk('見積もりをください。', '请给报价。');
      final b = (await call.stop())!;
      await memory.add('交期按工作日算');

      final saved = memory.createdIn([a.id]);
      expect(saved.map((i) => i.text), ['对方的账号是 7788']);
      expect(memory.createdIn([b.id]), isEmpty);

      expect(
        await call.deleteCalls([a.id], memories: {saved.single.id}),
        isNull,
      );
      // Gone from the disk, nothing half-written left.
      expect(dir.listSync().map((f) => f.uri.pathSegments.last), [
        '${b.id}.json',
      ]);
      // The assistant cannot find it, nor what it saved there.
      final archive = CallArchive(CallStore(dir));
      expect(await archive.search(query: '7788'), 'No earlier call matches.');
      expect(await archive.read(a.id), 'No earlier call has id ${a.id}.');
      expect(memory.items.map((i) => i.text), ['交期按工作日算']);
      // After a restart too.
      final again = Memory(memory.file);
      await again.load();
      expect(again.items.map((i) => i.text), ['交期按工作日算']);
      expect((await CallStore(dir).list()).map((r) => r.id), [b.id]);

      // The home page's last call goes with it.
      expect(call.last?.id, b.id);
      expect(await call.deleteCalls([b.id]), isNull);
      expect(call.last, isNull);
      expect(dir.listSync(), isEmpty);
    },
  );

  test(
    'deleting a call offers only what was written there, not older items it changed',
    () async {
      final mine = await memory.add('报价默认用美元');
      final theirs = (await memory.remember('对方叫我王先生', from: 'x'))!.item;
      await memory.remember('报价默认用美元，含税', replaces: mine.id, from: 'x');
      expect(memory.createdIn(['x']), [theirs]);
      expect(memory.changedIn(['x']), [mine]);

      // The user rewrites the agent's item: it is theirs now, not ticked.
      await memory.edit(theirs.id, '对方叫我王经理');
      expect(memory.createdIn(['x']), isEmpty);
      expect(memory.changedIn(['x']), unorderedEquals([mine, theirs]));

      // Kept across a restart.
      final again = Memory(memory.file);
      await again.load();
      expect(again.createdIn(['x']), isEmpty);
      expect(again.changedIn(['x']).map((i) => i.text), hasLength(2));
    },
  );

  test('minutes finishing after a delete do not bring the call back', () async {
    settings.llmKey = 'x';
    settings.llmConsent = settings.llmConsentId;
    await call.start();
    await feed(10, far: true);
    stt[Side.them]!.last.say('はい。', translation: '好。', language: 'ja');
    await feed(10);
    await pump(20);
    final hold = llmHold = Completer<void>();
    final stopping = call.stop();
    // The record is saved; its minutes are being written.
    while (call.last == null || !call.writingMinutes) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(await call.deleteCalls([call.last!.id]), isNull);
    hold.complete();
    await stopping;
    expect(await CallStore(dir).list(), isEmpty);
    expect(dir.listSync(), isEmpty);
  });

  test(
    'a save and a delete at the same time: no error, nothing comes back',
    () async {
      final store = CallStore(dir);
      for (var i = 0; i < 20; i++) {
        final r = CallRecord(
          id: '$i',
          startedAt: DateTime(2026, 12, 9, 10, i),
          durationMs: 1000,
          theirLanguage: 'ja',
          myLanguage: 'zh',
          lines: [],
          cost: CostMeter(),
        );
        await Future.wait([store.save(r), store.delete(r.id)]);
      }
      expect(dir.listSync(), isEmpty);
    },
  );

  test('a delete the phone refuses says why and can be tried again', () async {
    await call.start();
    await feed(10, far: true);
    final r = (await call.stop())!;
    Process.runSync('chmod', ['500', dir.path]);
    final why = await call.deleteCalls([r.id]);
    Process.runSync('chmod', ['700', dir.path]);
    expect(why, contains('权限'));
    expect((await CallStore(dir).list()).single.id, r.id);
    expect(await call.deleteCalls([r.id]), isNull);
    expect(await CallStore(dir).list(), isEmpty);
  });

  test('memory survives a damaged file and quick changes in a row', () async {
    memory.file.writeAsStringSync('[1, 2]');
    await memory.load();
    expect(memory.error, isNotNull);
    expect(memory.items, isEmpty);

    // The agent's remember and forget in one reply, then the user turns it
    // off: all of it is on disk, in order.
    final a = memory.remember('对方叫我王先生');
    final b = memory.remember('报价用美元');
    await a;
    final c = memory.forget(1);
    final d = memory.setOn(false);
    await Future.wait([b, c, d]);
    final again = Memory(memory.file);
    await again.load();
    expect(again.error, isNull);
    expect(again.on, isFalse);
    expect(again.items.map((i) => i.text), ['报价用美元']);
    // The damaged file is kept aside, not overwritten.
    final bad = File('${memory.file.path}.bad');
    expect(bad.readAsStringSync(), '[1, 2]');
    bad.deleteSync();
  });

  test(
    'memory off for a moment in a call keeps the whole call from lookups',
    () async {
      settings.llmKey = 'x';
      settings.llmConsent = settings.llmConsentId;
      await call.start();
      await memory.setOn(false);
      await feed(10, far: true);
      stt[Side.them]!.last.say(
        '口座番号は1234です。',
        translation: '账号是1234。',
        language: 'ja',
      );
      await feed(10);
      await pump(20);
      await memory.setOn(true);
      final r = (await call.stop())!;
      expect(r.unremembered, isTrue);
      final archive = CallArchive(CallStore(dir));
      expect(await archive.search(query: '1234'), 'No earlier call matches.');
      expect(await archive.read(r.id), isNot(contains('1234')));
    },
  );
}

/// Records the languages each 手机本地 session started with.
class PairKit extends FakeVoiceKit {
  final pairs = <(String, String)>[];
  @override
  Future<String?> localStart(String session, String source, String target) {
    pairs.add((source, target));
    return super.localStart(session, source, target);
  }
}
