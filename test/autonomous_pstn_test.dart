import 'dart:convert';
import 'dart:io';

import 'package:kototalk/agent.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/native.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_voice/fake.dart';

import 'fakes.dart';

void main() {
  test('parseStatus marks PSTN redirect active even without VoIP recordings', () {
    final st = parseStatus(
      jsonEncode({
        'running': true,
        'pstn': true,
        'pstnPath': 'call_redirect',
        'recordings': const [],
        'mic': {'comm': 'bluetooth_sco', 'commProduct': 'AirPods Pro'},
        'far': {'ok': true},
      }),
    );
    expect(st.running, isTrue);
    expect(st.pstn, isTrue);
    expect(st.pstnPath, 'call_redirect');
    expect(st.injecting, isTrue);
    expect(st.headset, isTrue);
  });

  test('Agent autonomous mode auto-speaks normal replies and holds needs_approval drafts', () async {
    final llm = FakeLlm([
      const LlmReply(
        '',
        [
          (
            id: 'c1',
            name: 'suggest_reply',
            args: {
              'say': '明日の19時に2名で予約したいです。',
              'gloss': '我想预约明天19点两位。',
            },
          ),
        ],
        100,
        20,
      ),
      const LlmReply(
        '',
        [
          (
            id: 'c2',
            name: 'suggest_reply',
            args: {
              'say': 'クレジットカード番号をお伝えします。',
              'gloss': '我把信用卡号告诉您。',
              'needs_approval': true,
            },
          ),
        ],
        100,
        20,
      ),
    ]);
    final autoSpoken = <Draft>[];
    final agent = Agent(
      client: llm,
      myLanguage: 'zh',
      theirLanguage: 'ja',
      autonomous: true,
      onAutoDraft: autoSpoken.add,
      onUsage: (_, _, _) {},
    );

    await agent.ask('帮我订明天19点两位');
    expect(autoSpoken, hasLength(1));
    expect(autoSpoken.first.say, '明日の19時に2名で予約したいです。');
    expect(autoSpoken.first.needsApproval, isFalse);

    await agent.ask('对方要信用卡担保怎么办');
    expect(autoSpoken, hasLength(1)); // NOT auto-spoken!
    expect(agent.pending.where((d) => d.needsApproval), hasLength(1));
    agent.dispose();
  });

  test('Call autonomous steering barges in, takeover stops AI, handback restores AI', () async {
    final dir = await Directory.systemTemp.createTemp('kototalk-auto-test-');
    addTearDown(() => dir.delete(recursive: true));

    final engine = FakeEngine();
    final settings = CallSettings(MemoryStorage())
      ..sonioxKey = 'sk-test'
      ..consent = true
      ..llmKey = 'llm-test'
      ..allApps = true;
    settings.llmConsent = settings.llmConsentId;

    final llm = FakeLlm([
      const LlmReply(
        '',
        [
          (
            id: 's1',
            name: 'suggest_reply',
            args: {'say': 'Sure, 7:30 PM works.', 'gloss': '好的，7点半可以。'},
          ),
        ],
        100,
        20,
      ),
    ]);

    final call = Call(
      engine: engine,
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(Directory('${dir.path}/calls')),
      newStt: (_, _, ctx) => FakeStt(ctx),
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => llm,
      log: (_) {},
    );

    final err = await call.start(
      topic: 'Book a table for 2 at 7pm',
      initialControlMode: CallControlMode.agentAuto,
    );
    expect(err, isNull);
    expect(call.controlMode, CallControlMode.agentAuto);
    expect(call.agent?.autonomous, isTrue);

    // Steering via text while autonomous immediately triggers barge-in clearSpeech().
    final clearsBefore = engine.clearedSpeech;
    await call.ask('改成7点半吧');
    expect(engine.clearedSpeech, greaterThan(clearsBefore));

    // Human direct takeover: flushes speech, disables autonomous, turns off inject.
    final clearsBeforeTakeover = engine.clearedSpeech;
    call.setControlMode(CallControlMode.humanDirect);
    expect(call.controlMode, CallControlMode.humanDirect);
    expect(call.agent?.autonomous, isFalse);
    expect(engine.clearedSpeech, greaterThan(clearsBeforeTakeover));
    expect(engine.injects.last, isFalse);

    // Handback to AI: re-enables autonomous and inject=true.
    call.setControlMode(CallControlMode.agentAuto);
    expect(call.controlMode, CallControlMode.agentAuto);
    expect(call.agent?.autonomous, isTrue);
    expect(engine.injects.last, isTrue);

    await call.stop();
  });
}
