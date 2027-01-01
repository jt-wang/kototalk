import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:koto_soniox/soniox_tts.dart';
import 'package:koto_voice/koto_voice.dart';

import 'fakes.dart';

Future<void> _pump() async {
  for (var k = 0; k < 6; k++) {
    await Future<void>.delayed(Duration.zero);
  }
}

void main() {
  group('家里的 Mac', () {
    late FakeTts mac, soniox;
    late FallbackTts f;
    late List<String> notes;
    late List<TtsEvent> out;

    Future<void> openWith({bool macDown = false}) async {
      mac = FakeTts(auto: false, failOnOpen: macDown);
      soniox = FakeTts(auto: false);
      notes = [];
      out = [];
      f = FallbackTts(
        mac: mac,
        soniox: soniox,
        note: notes.add,
        firstAudio: const Duration(milliseconds: 40),
        whole: const Duration(milliseconds: 200),
      );
      f.events.listen(out.add);
      await f.open();
    }

    Future<void> wait(int ms) =>
        Future<void>.delayed(Duration(milliseconds: ms));

    test('a sentence the Mac does not start in time goes to Soniox', () async {
      await openWith();
      final id = f.begin();
      f.text(id, 'こんにちは', end: true);
      expect(mac.texts.values, ['こんにちは']);
      await wait(80);
      expect(mac.cancelled, ['s1']);
      expect(soniox.texts.values, ['こんにちは'], reason: 'the whole text');
      // The Mac's late audio is not played; Soniox's is, under our id.
      mac.audio('s1', Uint8List(4));
      soniox.audio('s1', Uint8List(6));
      soniox.end('s1');
      await _pump();
      expect(
        [for (final e in out) (e.streamId, e.pcm?.length, e.ended)],
        [(id, 6, false), (id, null, true)],
      );
      expect(notes.single, contains('改用 Soniox'));
      expect((f.byMac, f.bySoniox), (0, 1));
    });

    test('a sentence the Mac started is not said again by Soniox', () async {
      await openWith();
      final id = f.begin();
      f.text(id, 'はい', end: true);
      mac.audio('s1', Uint8List(4));
      await wait(80);
      expect(soniox.begun, isEmpty, reason: 'first audio came in time');
      mac.fail('s1', 500, 'internal');
      await _pump();
      expect(soniox.begun, isEmpty);
      expect(out.last.errorType, 'internal');
      expect(out.last.streamId, id);
    });

    test('a Mac that stops halfway is cut off, not repeated', () async {
      await openWith();
      final id = f.begin();
      f.text(id, 'はい', end: true);
      mac.audio('s1', Uint8List(4));
      await wait(260);
      expect(soniox.begun, isEmpty);
      expect(mac.cancelled, ['s1']);
      expect(out.last.streamId, id);
      expect(out.last.message, contains('没说完'));
    });

    test('without the voice on the Mac, the rest goes to Soniox', () async {
      await openWith();
      final a = f.begin();
      f.text(a, '一', end: true);
      mac.fail('s1', 404, 'voice_not_found');
      await _pump();
      expect(soniox.texts.values, ['一']);
      final b = f.begin();
      f.text(b, '二', end: true);
      expect(mac.begun, ['s1'], reason: 'the Mac is not asked again');
      expect(soniox.texts.values, ['一', '二']);
      expect(notes.first, contains('重新录'));
    });

    test('a Mac that cannot be reached leaves Soniox speaking', () async {
      await openWith(macDown: true);
      expect(f.isOpen, isTrue);
      final id = f.begin();
      f.text(id, '一', end: true);
      expect(mac.begun, isEmpty);
      expect(soniox.texts.values, ['一']);
      expect(notes.single, contains('全部用 Soniox'));
    });

    test('a revoked token asks to pair again and leaves the Mac', () async {
      await openWith();
      var revoked = 0;
      f = FallbackTts(
        mac: mac,
        soniox: soniox,
        note: notes.add,
        unauthorized: () => revoked++,
      );
      await f.open();
      final id = f.begin();
      f.text(id, '一', end: true);
      mac.fail('s1', 401, 'unauthorized');
      await _pump();
      expect(revoked, 1);
      expect(soniox.texts.values, ['一']);
      f.text(f.begin(), '二', end: true);
      expect(mac.begun, ['s1']);
      expect(notes.first, contains('重新配对'));
    });

    test('the Mac dropping moves its sentence to Soniox', () async {
      await openWith();
      final id = f.begin();
      f.text(id, '一', end: true);
      mac.dropConnection();
      await _pump();
      expect(soniox.texts.values, ['一']);
      expect(out, isEmpty, reason: 'no connection error while Soniox is up');
      f.text(f.begin(), '二', end: true);
      expect(mac.begun, ['s1']);
    });
  });
}
