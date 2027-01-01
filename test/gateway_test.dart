import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kototalk/engine.dart';
import 'package:kototalk/gateway.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_caption_bar/caption_bar.dart';
import 'package:koto_core/koto_core.dart';

class _FakeLocalEngine implements CallEngine {
  final audioCtrl = StreamController<AudioBlock>.broadcast();
  final statusCtrl = StreamController<EngineStatus>.broadcast();
  bool started = false;
  bool? lastInject;
  final spoken = <Uint8List>[];

  @override
  Stream<AudioBlock> get audio => audioCtrl.stream;
  @override
  Stream<EngineStatus> get status => statusCtrl.stream;

  @override
  Future<String?> start({
    List<int> uids = const [],
    int micMode = 0,
    String captureMode = 'shizuku',
  }) async {
    started = true;
    return null;
  }

  @override
  Future<void> updateGlance(LiveGlanceSnapshot glance) async {}

  @override
  Future<void> stop(String reason) async {
    started = false;
  }

  @override
  Future<void> speak(Uint8List pcm) async {
    spoken.add(Uint8List.fromList(pcm));
  }

  @override
  Future<void> clearSpeech() async {}

  @override
  Future<void> setInject(bool on) async {
    lastInject = on;
  }

  @override
  Future<void> setMonitor(double volume) async {}
  @override
  Future<String?> setApps(List<int> uids) async => null;
  @override
  Future<void> monitor(Uint8List pcm) async {}
  @override
  Future<void> captions(String title, int from, List<CaptionLine> lines) async {}
  @override
  Future<void> hideCaptions() async {}
}

void main() {
  test('PixelGatewayServer authenticates, bridges far 16kHz PCM and speak 48kHz TTS', () async {
    final fakeEngine = _FakeLocalEngine();
    final server = PixelGatewayServer(
      localEngine: fakeEngine,
      token: 'KOTO99',
      port: 0,
      deviceName: 'Pixel 10a Test',
    );
    expect(await server.start(), isNull);
    addTearDown(server.stop);

    final port = server.boundPort;

    // 1. Health endpoint
    final http = HttpClient();
    addTearDown(http.close);
    final healthReq = await http.getUrl(Uri.parse('http://127.0.0.1:$port/health'));
    final healthRes = await healthReq.close();
    expect(healthRes.statusCode, 200);
    final healthBody = jsonDecode(await utf8.decodeStream(healthRes)) as Map<String, dynamic>;
    expect(healthBody['ok'], isTrue);
    expect(healthBody['name'], 'Pixel 10a Test');

    // 2. Unauthorized WebSocket is rejected with 401
    final badReq = await http.getUrl(Uri.parse('http://127.0.0.1:$port/ws?token=WRONG'));
    final badRes = await badReq.close();
    expect(badRes.statusCode, HttpStatus.unauthorized);
    await badRes.drain<void>();

    // 3. Authorized WebSocket receives hello, starts bridge, exchanges far & speak PCM
    final ws = await WebSocket.connect('ws://127.0.0.1:$port/ws?token=KOTO99');
    addTearDown(ws.close);

    final texts = <Map<String, dynamic>>[];
    final farReceived = Completer<Uint8List>();
    final startedCompleter = Completer<void>();

    ws.listen((msg) {
      if (msg is String) {
        final m = jsonDecode(msg) as Map<String, dynamic>;
        texts.add(m);
        if (m['type'] == 'started' && !startedCompleter.isCompleted) {
          startedCompleter.complete();
        }
      } else {
        final frame = decodeGatewayFrame(msg);
        if (frame != null &&
            frame.tag == kGatewayFrameFar16k &&
            !farReceived.isCompleted) {
          farReceived.complete(frame.payload);
        }
      }
    });

    ws.add(jsonEncode({'type': 'start', 'inject': true}));
    await startedCompleter.future.timeout(const Duration(seconds: 5));
    expect(fakeEngine.started, isTrue);
    expect(fakeEngine.lastInject, isTrue);

    // Gateway -> iPhone: emit 100ms far PCM on Pixel
    final farSample = Uint8List.fromList(List.generate(3200, (i) => i & 0xFF));
    fakeEngine.audioCtrl.add(AudioBlock(Uint8List(3200), farSample));
    final gotFar = await farReceived.future.timeout(const Duration(seconds: 5));
    expect(gotFar, equals(farSample));

    // iPhone -> Gateway: send 48kHz translated TTS frame to inject into Pixel call mic
    final ttsSample = Uint8List.fromList([1, 2, 3, 4, 5, 6, 7, 8]);
    ws.add(encodeGatewayFrame(kGatewayFrameSpeak48k, ttsSample));
    await Future<void>.delayed(const Duration(milliseconds: 80));
    expect(fakeEngine.spoken, hasLength(1));
    expect(fakeEngine.spoken.first, equals(ttsSample));

    // Toggle inject off and stop cleanly
    ws.add(jsonEncode({'type': 'inject', 'on': false}));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(fakeEngine.lastInject, isFalse);

    ws.add(jsonEncode({'type': 'stop', 'reason': 'done'}));
    await Future<void>.delayed(const Duration(milliseconds: 50));
    expect(fakeEngine.started, isFalse);
  });
}
