import 'dart:io';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_meeting_notes/meeting_markdown.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/fake.dart';
import 'package:kototalk/agent.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/cost.dart';
import 'package:kototalk/pages.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';

import 'fakes.dart';

void main() {
  test('Line JSON roundtrip preserves diarized speaker and exposes stable key/label', () {
    final l1 = Line(Who.me, 'k1', 0)..text = '先确认发布日期';
    expect(l1.speaker, isEmpty);
    expect(l1.speakerKey, 'me');
    expect(l1.speakerLabel, '我');

    final l2 = Line(Who.me, 'k2', 4000)
      ..text = '周三上午上线'
      ..speaker = '2';
    final restored = Line.fromJson(l2.toJson());
    expect(restored.speaker, '2');
    expect(restored.speakerKey, 'spk:2');
    expect(restored.speakerLabel, '说话人 2');

    final them = Line(Who.them, 'k3', 8000)..text = 'Hello';
    expect(them.speakerKey, 'them');
    expect(them.speakerLabel, '对方');
  });

  test('meetingDocument exports diarized speakers when present and 我/对方 otherwise', () {
    final rec = CallRecord(
      id: 'rec-spk',
      startedAt: DateTime.utc(2027, 1, 1, 10, 0),
      durationMs: 12000,
      theirLanguage: 'zh',
      myLanguage: 'zh',
      cost: CostMeter(),
      lines: [
        Line(Who.me, 'l1', 0, endMs: 3000)
          ..text = '我们先把发布节点定下来'
          ..speaker = '1',
        Line(Who.me, 'l2', 5000, endMs: 9000)
          ..text = '测试环境明天上午就绪'
          ..speaker = '2',
      ],
    );
    final doc = meetingDocument(rec, exportedAt: DateTime.utc(2027, 1, 1, 10, 1));
    final md = renderMeetingMarkdown(doc);
    expect(md, contains('**00:00:00 说话人 1**'));
    expect(md, contains('**00:00:05 说话人 2**'));
  });

  test('single-mic Call preserves Soniox speaker labels while dual-channel keeps 我/对方', () async {
    final dir = Directory.systemTemp.createTempSync('koto_spk_test_');
    addTearDown(() => dir.deleteSync(recursive: true));

    final micSettings = CallSettings(MemoryStorage());
    await micSettings.load();
    await micSettings.setCaptureMode(CaptureMode.mic);
    await micSettings.setSpeechProvider(preset: 'soniox', key: 'sk-s');
    await micSettings.setConsent(true);
    await micSettings.setTranslate(false);

    FakeStt? micStt;
    final engine = FakeEngine();
    final micCall = Call(
      engine: engine,
      settings: micSettings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (_, _, ctx) => micStt = FakeStt(ctx),
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => FakeLlm(const []),
      log: (_) {},
    );
    addTearDown(micCall.dispose);

    await micCall.start();
    engine.audioOut.add(AudioBlock(tone(), hush()));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    micStt!.say('我们先看排期', speaker: '1', language: 'zh', startMs: 0, endMs: 2000);
    micStt!.say('后端周四能提测', speaker: '2', language: 'zh', startMs: 3000, endMs: 5000);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(micCall.lines.length, greaterThanOrEqualTo(2));
    expect(micCall.lines[0].speaker, '1');
    expect(micCall.lines[1].speaker, '2');
    expect(micCall.lines[0].speakerLabel, '说话人 1');
    expect(micCall.lines[1].speakerLabel, '说话人 2');
    await micCall.stop();

    final dualSettings = CallSettings(MemoryStorage());
    await dualSettings.load();
    await dualSettings.setCaptureMode(CaptureMode.shizuku);
    await dualSettings.setSpeechProvider(preset: 'soniox', key: 'sk-s');
    await dualSettings.setConsent(true);
    await dualSettings.setTranslate(false);
    FakeStt? themStt;
    final dualEngine = FakeEngine();
    final dualCall = Call(
      engine: dualEngine,
      settings: dualSettings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (_, side, ctx) {
        final s = FakeStt(ctx);
        if (side == Side.them) themStt = s;
        return s;
      },
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => FakeLlm(const []),
      log: (_) {},
    );
    addTearDown(dualCall.dispose);
    await dualCall.start();
    dualEngine.audioOut.add(AudioBlock(hush(), tone()));
    await Future<void>.delayed(const Duration(milliseconds: 20));
    themStt!.say('对方发言', speaker: '1', language: 'zh', startMs: 0, endMs: 1200);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(dualCall.lines.first.speaker, isEmpty);
    expect(dualCall.lines.first.speakerLabel, '对方');
    await dualCall.stop();
  });

  testWidgets('RunningView groups consecutive diarized speakers in continuous flow without per-sentence cards', (tester) async {
    final dir = Directory.systemTemp.createTempSync('koto_flow_ui_');
    addTearDown(() => dir.deleteSync(recursive: true));

    final settings = CallSettings(MemoryStorage());
    await settings.load();
    await settings.setCaptureMode(CaptureMode.mic);
    await settings.setSpeechProvider(preset: 'soniox', key: 'sk-s');
    await settings.setConsent(true);
    await settings.setTranslate(false);
    final phone = FakePhone()..set({...readyPhone, 'mic': true});
    final call = Call(
      engine: FakeEngine(),
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (_, _, ctx) => FakeStt(ctx),
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => FakeLlm(const []),
      log: (_) {},
    );
    addTearDown(call.dispose);

    call.lines.addAll([
      Line(Who.me, 'l1', 0, endMs: 2000)
        ..text = '我们先确认这周发布节点'
        ..speaker = '1'
        ..done = true,
      Line(Who.me, 'l2', 3000, endMs: 5000)
        ..text = '移动端周五前完成打包'
        ..speaker = '1'
        ..done = true,
      Line(Who.me, 'l3', 8000, endMs: 11000)
        ..text = '测试环境明天上午就绪'
        ..speaker = '2'
        ..done = true,
    ]);

    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: Scaffold(
          body: RunningView(call: call, settings: settings, phone: phone),
        ),
      ),
    );
    await tester.pumpAndSettle();

    // Speaker 1 header appears ONCE for two consecutive lines; speaker 2 appears ONCE.
    expect(find.text('说话人 1'), findsOneWidget);
    expect(find.text('说话人 2'), findsOneWidget);
    expect(find.text('我们先确认这周发布节点'), findsOneWidget);
    expect(find.text('移动端周五前完成打包'), findsOneWidget);
    expect(find.text('测试环境明天上午就绪'), findsOneWidget);

    // Ordinary spoken lines must NOT sit inside a bordered card Container.
    for (final text in [
      '我们先确认这周发布节点',
      '移动端周五前完成打包',
      '测试环境明天上午就绪',
    ]) {
      final borderedAncestors = find.ancestor(
        of: find.text(text),
        matching: find.byWidgetPredicate(
          (w) =>
              w is Container &&
              w.decoration is BoxDecoration &&
              (w.decoration as BoxDecoration).border != null,
        ),
      );
      expect(borderedAncestors, findsNothing);
    }
  });
}
