// Plain tests only: testWidgets would replace HttpClient with one that
// answers 400, and these talk to a fake Mac on the loopback.
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter_test/flutter_test.dart';
import 'package:koto_soniox/soniox_tts.dart';
import 'package:koto_voice/koto_voice.dart';

import 'fakes.dart';

class _Settings implements HomeMacSettings {
  @override
  String macToken = '', macVoiceId = '';
  @override
  bool useMac = false;
  @override
  Future<void> setMacToken(String v) async => macToken = v;
  @override
  Future<void> setMacVoice(String v) async => macVoiceId = v;
  @override
  Future<void> setUseMac(bool v) async => useMac = v;
}

/// A fake Mac gateway: answers by path, records what it was asked.
class _FakeMac {
  late HttpServer server;
  final asked = <String>[];
  final auth = <String?>[];
  final bodies = <List<int>>[];

  /// Path (with method) -> (status, json body).
  final answers = <String, (int, Object)>{};

  Uri get base => Uri.parse('http://127.0.0.1:${server.port}');

  Future<void> start() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    server.listen((r) async {
      final key = '${r.method} ${r.uri.path}';
      asked.add(key);
      auth.add(r.headers.value(HttpHeaders.authorizationHeader));
      bodies.add(await r.fold<List<int>>([], (a, b) => a..addAll(b)));
      final (status, body) = answers[key] ?? (404, {'error_type': 'not_found'});
      r.response.statusCode = status;
      r.response.headers.contentType = ContentType.json;
      r.response.write(jsonEncode(body));
      await r.response.close();
    });
  }
}

void main() {
  late _FakeMac mac;
  setUp(() async {
    mac = _FakeMac();
    await mac.start();
  });
  tearDown(() => mac.server.close(force: true));

  HomeMacApi api([String token = 'tok']) =>
      HomeMacApi(base: mac.base, token: token, client: HttpClient.new);

  test('status, pairing and upload speak the gateway API', () async {
    mac.answers['GET /v1/status'] = (
      200,
      {'model': 'ready', 'voice_exists': true},
    );
    mac.answers['POST /v1/pair'] = (
      200,
      {'request_id': 'r1', 'code': '482913'},
    );
    mac.answers['GET /v1/pair/r1'] = (
      200,
      {'status': 'approved', 'token': 't9'},
    );
    mac.answers['POST /v1/voices'] = (200, {'id': 'v2'});

    final st = await api().status('v1');
    expect((st.model, st.voiceExists), ('ready', true));
    expect(mac.auth.last, 'Bearer tok');

    final p = await api('').pair('KotoTalk');
    expect((p.requestId, p.code), ('r1', '482913'));
    expect(mac.auth.last, isNull, reason: 'pairing carries no token');
    expect(jsonDecode(utf8.decode(mac.bodies.last)), {'device': 'KotoTalk'});
    final s = await api('').pairStatus('r1');
    expect((s.status, s.token), ('approved', 't9'));

    expect(await api().uploadVoice(Uint8List.fromList([1, 2, 3])), 'v2');
    expect(mac.bodies.last, [1, 2, 3]);
  });

  test('a revoked token and an unreachable Mac say so', () async {
    mac.answers['GET /v1/status'] = (401, const {});
    await expectLater(
      api().status('v1'),
      throwsA(
        isA<HomeMacException>().having((e) => e.type, 'type', 'unauthorized'),
      ),
    );
    final gone = api();
    await mac.server.close(force: true);
    final e = await gone
        .status('v1')
        .then<Object?>((_) => null, onError: (Object e) => e);
    expect((e as HomeMacException).type, 'network');
    expect('$e', '连不上 Mac，确认手机连着 Tailscale、Mac 开着');
  });

  test('the clone clip goes to the Mac and replaces its old voice', () async {
    final s = _Settings();
    expect(await sendVoiceToMac(s, Uint8List(4)), isNull, reason: 'not paired');

    s.macToken = 'tok';
    s.macVoiceId = 'old';
    mac.answers['POST /v1/voices'] = (200, {'id': 'new'});
    mac.answers['DELETE /v1/voices/old'] = (200, const {});
    final r = await sendVoiceToMac(s, Uint8List(4), api: (_) => api());
    expect(r, '家里的 Mac 也收到了这段录音');
    expect(s.macVoiceId, 'new');
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(mac.asked, contains('DELETE /v1/voices/old'));

    mac.answers['POST /v1/voices'] = (
      400,
      {'error_type': 'voice_audio_too_short'},
    );
    final failed = await sendVoiceToMac(s, Uint8List(4), api: (_) => api());
    expect(failed, '没传到家里的 Mac：录音里说话不到 3 秒');
    expect(s.macVoiceId, 'new', reason: 'a failure keeps the voice it had');
  });

  test('the Mac speaks only when turned on, paired and with a voice', () {
    final s = _Settings();
    final soniox = FakeTts();
    TtsSession make() => homeMacTts(settings: s, soniox: soniox, note: (_) {});
    expect(make(), same(soniox), reason: 'off by default');
    s.useMac = true;
    s.macToken = 'tok';
    expect(make(), same(soniox), reason: 'no voice on the Mac yet');
    s.macVoiceId = 'v1';
    expect(make(), isA<FallbackTts>());
    s.useMac = false;
    expect(make(), same(soniox));
  });
}
