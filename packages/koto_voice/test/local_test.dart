import 'package:flutter_test/flutter_test.dart';
import 'package:koto_soniox/stt_types.dart';
import 'package:koto_voice/fake.dart';
import 'package:koto_voice/koto_voice.dart';

void main() {
  late FakeVoiceKit k;
  setUp(() => k = FakeVoiceKit());

  test('sentences carry where they were said, translated in order', () async {
    final s = LocalSession(k, source: 'zh', target: 'ja');
    final seen = <SttStreamEvent>[];
    s.events.listen(seen.add);
    await s.start();
    final id = k.localSessions.single;
    k.local(id, {
      'type': 'final',
      'seq': 0,
      'text': '下周交样机',
      'recognizeMs': 300,
      'startMs': 1200,
      'endMs': 2900,
    });
    // No voiced frame: no times, not 0.
    k.local(id, {'type': 'final', 'seq': 1, 'text': '嗯', 'recognizeMs': null});
    k.local(id, {'type': 'partial', 'text': '价格'});
    // The second one is translated first: the first still holds it back.
    k.local(id, {'type': 'translation', 'seq': 1, 'text': 'うん'});
    await pumpEventQueue();
    var last = seen.last.sentences;
    expect(
      [for (final x in last) (x.text, x.translation, x.isFinal)],
      [('下周交样机', null, false), ('嗯', null, false), ('价格', null, false)],
    );
    k.local(id, {'type': 'translation', 'seq': 0, 'text': '来週サンプルを納品します'});
    await pumpEventQueue();
    last = seen.last.sentences;
    expect(
      [
        for (final x in last)
          (x.text, x.translation, x.startMs, x.endMs, x.isFinal, x.language),
      ],
      [
        ('下周交样机', '来週サンプルを納品します', 1200, 2900, true, 'zh'),
        ('嗯', 'うん', null, null, true, 'zh'),
        ('价格', null, null, null, false, 'zh'),
      ],
    );
  });

  test('the same language on both ends is only recognized', () async {
    final s = LocalSession(k, source: 'zh', target: 'zh');
    final seen = <SttStreamEvent>[];
    s.events.listen(seen.add);
    await s.start();
    k.local(k.localSessions.single, {
      'type': 'final',
      'seq': 0,
      'text': '下周交样机',
      'recognizeMs': 300,
      'startMs': 1200,
      'endMs': 2900,
    });
    await pumpEventQueue();
    expect(
      [for (final x in seen.last.sentences) (x.text, x.translation, x.isFinal)],
      [('下周交样机', null, true)],
    );
  });

  test('a busy recognizer stops the session and says why', () async {
    final s = LocalSession(k, source: 'en', target: 'ja');
    final seen = <SttStreamEvent>[];
    s.events.listen(seen.add);
    await s.start();
    k.local(k.localSessions.single, {
      'type': 'error',
      'code': 'busy',
      'fatal': true,
    });
    await pumpEventQueue();
    expect(
      localFailure(seen.single),
      '手机的离线识别一次只能听一路，已经有一路在用。关掉另一路后再试，或者改用 Soniox',
    );
  });

  test("a check ignores the other language's pack download", () async {
    final zh = LocalCheck(k), ja = LocalCheck(k);
    await zh.refresh('zh', 'ja');
    await ja.refresh('ja', 'zh');
    await zh.download('system');
    expect(k.localDownloads.single, (what: 'system', source: 'zh'));
    k.emit({
      'event': 'localDownload',
      'what': 'system',
      'source': 'zh',
      'state': 'progress',
      'percent': 40,
    });
    await pumpEventQueue();
    expect(zh.downloads['system'], '正在下载 40%');
    expect(ja.downloads['system'], isNull);
    // The translation models are one pair: both checks follow them.
    k.emit({
      'event': 'localDownload',
      'what': 'translate',
      'source': 'ja',
      'state': 'progress',
      'percent': 10,
    });
    await pumpEventQueue();
    expect(zh.downloads['translate'], '正在下载 10%');
    expect(ja.downloads['translate'], '正在下载 10%');
  });
}
