import 'dart:async';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:koto_voice/fake.dart';
import 'package:koto_voice/koto_voice.dart';

import 'fakes.dart';

Future<void> _pump() async {
  for (var k = 0; k < 8; k++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  late FakeVoiceKit n;
  late String? refusal;
  late double speed;
  late List<FakeStt> stts;
  late List<FakeTts> ttss;
  late List<(String, double)> ttsAsked;
  late SoundChecker c;

  setUp(() {
    n = FakeVoiceKit();
    refusal = null;
    speed = 1.0;
    stts = [];
    ttss = [];
    ttsAsked = [];
    c = SoundChecker(
      kit: n,
      target: 'ja',
      refusal: () => refusal,
      newStt: () => FakeStt()..also(stts.add),
      newTts: () {
        ttsAsked.add(('Kenji', speed));
        return FakeTts()..also(ttss.add);
      },
    );
  });

  test('one sentence: heard, translated, spoken with the voice chosen now, '
      'played to the user only', () async {
    expect(await c.start(), isNull);
    expect(c.phase, CheckPhase.listening);
    expect(n.calls, ['checkRecord']);
    final mic = Uint8List.fromList(List.filled(3200, 7));
    n.checkAudio(mic);
    await _pump();
    expect(
      stts.single.pcm.toBytes(),
      mic,
      reason: 'the microphone goes to recognition',
    );
    stts.single.translated('你好', 'こんにちは', isFinal: false);
    await _pump();
    expect(c.original, '你好');
    expect(n.calls, ['checkRecord'], reason: 'no sentence end yet');
    // Soniox hears the sentence end: recording stops without a tap.
    stts.single.translated('你好。', 'こんにちは。', endpoint: true);
    await _pump();
    expect(n.calls, ['checkRecord', 'checkStop', 'checkPlay']);
    expect(stts.single.finishCalls, 1);
    expect(ttss.single.texts.values, ['こんにちは。']);
    expect(n.checkPlayed, hasLength(1));
    expect(c.phase, CheckPhase.idle);
    expect(c.message, isNull);
    expect(c.playedOn, '有线耳机');
    expect(c.translation, 'こんにちは。');
    expect(stts.single.isOpen, isFalse, reason: 'recognition closed');

    // Changed voice and speed count for the next try at once.
    speed = 1.1;
    await c.start();
    stts.last.translated('再来一次', 'もう一度', endpoint: true);
    await _pump();
    expect(ttsAsked.map((a) => a.$2), [1.0, 1.1]);
  });

  test('another app records and it would play on the speaker: text only, '
      'with the reason', () async {
    n.checkResult = const CheckPlayed(
      played: false,
      device: 'builtin_speaker',
      reason: '另一个 App 正在录音',
    );
    await c.start();
    stts.single.translated('测试', 'テスト');
    await _pump();
    await c.finishSpeaking();
    await _pump();
    expect(n.checkPlayed, isEmpty);
    expect(c.translation, 'テスト');
    expect(c.message, '另一个 App 正在录音');
    expect(c.playedOn, '');
    expect(c.phase, CheckPhase.idle);
  });

  test('Japanese needs no translation and is not spoken', () async {
    await c.start();
    stts.single.translated('テスト', 'テスト', language: 'ja', endpoint: true);
    await _pump();
    expect(ttss, isEmpty);
    expect(c.message, '听到的是日语，不用翻译。用中文或英文说一句');
  });

  test('nothing said', () async {
    await c.start();
    await c.finishSpeaking();
    await _pump();
    expect(ttss, isEmpty);
    expect(c.message, '没有听到说话，再试一次');
  });

  test('refused by the app, refused recording, silenced in a call', () async {
    refusal = '先填写 Soniox API Key';
    expect(await c.start(), '先填写 Soniox API Key');
    expect(c.message, '先填写 Soniox API Key');
    expect(stts, isEmpty, reason: 'nothing opened');
    expect(n.calls, isEmpty, reason: 'the microphone stays off');
    refusal = null;
    n.checkRefusal = '需要麦克风权限';
    expect(await c.start(), '需要麦克风权限');
    expect(c.phase, CheckPhase.idle);
    expect(stts.single.isOpen, isFalse);
    n.checkRefusal = null;
    await c.start();
    n.checkError('正在通话或开会，系统不让其他 App 同时录音。离开会议后再试音');
    await _pump();
    expect(c.phase, CheckPhase.idle);
    expect(c.message, startsWith('正在通话或开会'));
    expect(stts.last.isOpen, isFalse);
  });

  test('cancelled while the recording starts: it is stopped again', () async {
    n.checkRecordGate = Completer<void>();
    final started = c.start();
    await _pump();
    await c.cancel();
    n.checkRecordGate!.complete();
    await started;
    await _pump();
    expect(n.checkRecording, isFalse, reason: 'the microphone light goes off');
    expect(c.phase, CheckPhase.idle);
  });

  test('a Soniox error while listening turns the microphone off too', () async {
    await c.start();
    expect(n.checkRecording, isTrue);
    stts.single.fail('network');
    await _pump();
    expect(c.phase, CheckPhase.idle);
    expect(c.message, startsWith('识别出错'));
    expect(n.checkRecording, isFalse, reason: 'the microphone light goes off');
  });

  test(
    'cancelled while listening: the microphone stops, nothing is spoken',
    () async {
      await c.start();
      stts.single.translated('等一下', 'ちょっと待って', isFinal: false);
      await _pump();
      await c.cancel();
      await _pump();
      expect(n.checkRecording, isFalse);
      expect(c.phase, CheckPhase.idle);
      expect(n.calls, isNot(contains('checkPlay')));
    },
  );

  test(
    'stopped while playing: stops the sound, later results are ignored',
    () async {
      n.checkPlaying = Completer<void>();
      await c.start();
      stts.single.translated('测试', 'テスト', endpoint: true);
      await _pump();
      expect(c.phase, CheckPhase.playing);
      await c.cancel();
      await _pump();
      expect(n.calls.last, 'checkPlayStop');
      expect(c.phase, CheckPhase.idle);
      expect(
        c.playedOn,
        '',
        reason: 'the stopped one does not report where it played',
      );
    },
  );
}

extension<T> on T {
  void also(void Function(T) f) => f(this);
}
