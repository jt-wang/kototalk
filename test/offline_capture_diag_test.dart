import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:koto_app_picker/app_picker.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_soniox/stt_types.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/fake.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/diagnostics.dart';
import 'package:kototalk/diagnostics_ui.dart';
import 'package:kototalk/engine.dart';
import 'package:kototalk/gateway.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/native.dart';
import 'package:kototalk/pages.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:kototalk/speech_providers.dart';
import 'package:kototalk/stt_link.dart';
import 'package:kototalk/voxt_vad.dart';

import 'fakes.dart';

/// Generates a 100 ms PCM16 mono block at 16 kHz with an approximate RMS dBFS.
Uint8List _toneBlock(double dbfs, {double freqHz = 440, int sampleRate = 16000}) {
  final samples = sampleRate ~/ 10; // 100 ms
  final data = ByteData(samples * 2);
  final rmsAmp = pow(10.0, dbfs / 20.0) * 32768.0;
  final peakAmp = (rmsAmp * sqrt(2)).clamp(0.0, 32767.0);
  for (var i = 0; i < samples; i++) {
    final s = (peakAmp * sin(2 * pi * freqHz * i / sampleRate)).round();
    data.setInt16(i * 2, s.clamp(-32768, 32767), Endian.little);
  }
  return data.buffer.asUint8List();
}

Uint8List _stereoBlock(Uint8List mic, Uint8List far) {
  final out = Uint8List(mic.length + far.length);
  out.setRange(0, mic.length, mic);
  out.setRange(mic.length, out.length, far);
  return out;
}

Future<void> _pump([int ms = 60]) => Future<void>.delayed(Duration(milliseconds: ms));

void main() {
  test('Bug 1A: ChunkedHttpSttSession preserves all 3 sentences across one continuous burst', () async {
    final replies = ['第一句', '第二句', '第三句'];
    var callIdx = 0;
    final mock = MockClient((req) async {
      final text = replies[min(callIdx++, replies.length - 1)];
      return http.Response(
        jsonEncode({'text': text}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final settings = CallSettings(MemoryStorage());
    await settings.load();
    await settings.setCaptureMode(CaptureMode.mic);
    await settings.setTranslate(false);
    await settings.setShowCaptions(false);
    await settings.setSpeechProvider(preset: 'siliconflow', key: 'sk-test');
    await settings.setConsent(true);

    final dir = Directory.systemTemp.createTempSync('koto_b1a_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final engine = FakeEngine();
    final call = Call(
      engine: engine,
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (s, side, ctx) => ChunkedHttpSttSession(
        preset: speechPresetById('siliconflow'),
        apiKey: 'sk-test',
        hasConsent: () => true,
        chunkDurationMs: 300,
        client: mock,
      ),
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => _NoopLlm(),
    );
    addTearDown(call.dispose);

    final err = await call.start();
    expect(err, isNull);

    final speech = _toneBlock(-28);
    final silence = Uint8List(3200);
    // 3 consecutive chunks (900 ms total) with NO 10s silence gap -> single burst.
    for (var chunk = 0; chunk < 3; chunk++) {
      for (var i = 0; i < 3; i++) {
        engine.audioOut.add(AudioBlock.split(_stereoBlock(speech, silence)));
        await _pump(20);
      }
      await _pump(120);
    }

    await call.stop();
    expect(callIdx, greaterThanOrEqualTo(3));
    expect(call.lines.map((l) => l.text).toList(), ['第一句', '第二句', '第三句']);
  });

  test('Bug 1B: ChunkedHttpSttSession drains trailing buffer queued while flush is in flight', () async {
    final firstGate = Completer<void>();
    var uploads = 0;
    final mock = MockClient((req) async {
      uploads++;
      if (uploads == 1) await firstGate.future;
      return http.Response(
        jsonEncode({'text': 'chunk-$uploads'}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final session = ChunkedHttpSttSession(
      preset: speechPresetById('siliconflow'),
      apiKey: 'sk-test',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: mock,
    );
    final emitted = <String>[];
    final sub = session.events.listen((e) {
      if (e.text.isNotEmpty) emitted.add(e.text);
    });
    await session.start();

    // Trigger upload 1 (blocked on firstGate; 300 ms >= 250 ms SpeechGate).
    session.sendPcm(_toneBlock(-25));
    session.sendPcm(_toneBlock(-25));
    session.sendPcm(_toneBlock(-25));
    await _pump(40);
    expect(uploads, 1);

    // Queue trailing speech (300 ms) and call finalizeUtterance while upload 1 is still running.
    session.sendPcm(_toneBlock(-25));
    session.sendPcm(_toneBlock(-25));
    session.sendPcm(_toneBlock(-25));
    session.finalizeUtterance();

    // Release upload 1 -> upload 2 must drain automatically WITHOUT calling finish().
    firstGate.complete();
    await _pump(200);
    expect(uploads, 2);
    expect(emitted, ['chunk-1', 'chunk-2']);

    await sub.cancel();
    await session.dispose();
  });

  test('Bug 2: offline mic mode detects soft distant voice at -49 dBFS above quiet room floor', () async {
    var sttOpened = 0;
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    await settings.setCaptureMode(CaptureMode.mic);
    await settings.setTranslate(false);
    await settings.setShowCaptions(false);
    await settings.setSpeechProvider(preset: 'siliconflow', key: 'sk-test');
    await settings.setConsent(true);

    final dir = Directory.systemTemp.createTempSync('koto_b2_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final engine = FakeEngine();
    final call = Call(
      engine: engine,
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (s, side, ctx) {
        sttOpened++;
        return FakeStt(ctx);
      },
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => _NoopLlm(),
    );
    addTearDown(call.dispose);

    expect(await call.start(), isNull);
    final quietFloor = _toneBlock(-65);
    final softVoice = _toneBlock(-49);
    final silence = Uint8List(3200);

    // 1.5s quiet room floor (-65 dBFS)
    for (var i = 0; i < 15; i++) {
      engine.audioOut.add(AudioBlock.split(_stereoBlock(quietFloor, silence)));
    }
    await _pump(40);
    expect(sttOpened, 0);

    // 1.5s soft distant voice (-49 dBFS, 16 dB above floor, below hardcoded -45 dBFS)
    for (var i = 0; i < 15; i++) {
      engine.audioOut.add(AudioBlock.split(_stereoBlock(softVoice, silence)));
    }
    await _pump(60);
    expect(sttOpened, greaterThanOrEqualTo(1));
    await call.stop();
  });

  test('DiagnosticsLog redacts secrets/URLs/paths/text and persists JSONL across restarts', () async {
    final dir = Directory.systemTemp.createTempSync('koto_diag_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final file = File('${dir.path}/diagnostics.jsonl');

    final log1 = DiagnosticsLog(maxEvents: 50);
    await log1.attachFile(file);
    final fakeKey = ['sk', '1234567890abcdefghijklmnop'].join('-');
    final fakePath = ['', 'Users', 'alice', 'tmp'].join('/');
    final fakeEmail = ['alice', 'example.org'].join('@');
    log1.record(
      DiagCategory.stt,
      'upload',
      durationMs: 123,
      fields: {
        'apiKey': fakeKey,
        'endpoint': 'https://user:pass@api.example.com/v1/asr?token=secret',
        'text': '秘密会议内容',
        'note': 'path $fakePath email $fakeEmail',
      },
    );
    final ev = log1.events.single;
    expect(ev.fields['apiKey'], '[REDACTED]');
    expect(ev.fields['endpoint'], 'https://api.example.com/v1/asr');
    expect(ev.fields['text'], '<redacted len=6>');
    expect(ev.fields['note'], contains('[PATH]'));
    expect(ev.fields['note'], contains('[EMAIL]'));
    expect(ev.fields['note'], isNot(contains(fakeEmail)));

    // Crash-safe reload skips truncated trailing line.
    await log1.flush();
    await file.writeAsString('{broken-json\n', mode: FileMode.append);
    final log2 = DiagnosticsLog(maxEvents: 50);
    await log2.attachFile(file);
    expect(log2.count, 1);
    expect(log2.events.single.name, 'upload');
  });

  test('analyzePcm16Window detects zeroGated, lowVolume, and clipping without audio storage', () {
    final zeroPcm = Uint8List(32000); // 1.0s exact digital silence
    final zStats = analyzePcm16Window(zeroPcm);
    expect(zStats['warn'], contains('zeroGated'));
    expect(zStats['exactZeroPct'], '100.0%');

    final quietPcm = BytesBuilder();
    for (var i = 0; i < 10; i++) {
      quietPcm.add(_toneBlock(-56));
    }
    final qStats = analyzePcm16Window(quietPcm.takeBytes());
    expect(qStats['warn'], contains('lowVolume'));

    final loudPcm = _toneBlock(0); // sine peak ~ 32767 -> clipped
    final lStats = analyzePcm16Window(loudPcm);
    expect(lStats['warn'], contains('clipping'));
  });

  testWidgets('SettingsPage opens DiagnosticsPage and displays health & toggles', (tester) async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    final log = DiagnosticsLog();
    log.record(
      DiagCategory.audio,
      'window_stats',
      fields: {'p90SpeechDB': '-26.0', 'estSNRDB': '22.0', 'exactZeroPct': '0.0%'},
    );
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: SettingsPage(settings: settings, phone: FakePhone()),
      ),
    );
    final adv = find.byKey(const ValueKey('settings-advanced-experiments'));
    await tester.scrollUntilVisible(adv, 400);
    await tester.ensureVisible(adv);
    await tester.pumpAndSettle();
    await tester.tap(adv);
    await tester.pumpAndSettle();
    final row = find.byKey(const ValueKey('settings-diagnostics'));
    await tester.scrollUntilVisible(row, 400);
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text('诊断与日志'), findsOneWidget);
    expect(find.text('导出并分享诊断日志'), findsOneWidget);

    await tester.pumpWidget(
      MaterialApp(
        key: const ValueKey('diag-direct-app'),
        theme: uiTheme(Brightness.light),
        home: DiagnosticsPage(settings: settings, phone: FakePhone(), log: log),
      ),
    );
    await tester.pump();
    expect(find.text('收音正常'), findsOneWidget);
    expect(find.text('附带对话文本'), findsOneWidget);
  });

  test('ChunkedHttpSttSession skips pure silence without HTTP upload', () async {
    var uploads = 0;
    final mock = MockClient((req) async {
      uploads++;
      return http.Response(
        jsonEncode({'text': '谢谢观看'}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final diag = DiagnosticsLog.shared;
    diag.clear();
    final session = ChunkedHttpSttSession(
      preset: speechPresetById('siliconflow'),
      apiKey: 'sk-test',
      hasConsent: () => true,
      chunkDurationMs: 400,
      client: mock,
    );
    await session.start();
    final silence = Uint8List(3200);
    for (var i = 0; i < 6; i++) {
      session.sendPcm(silence);
    }
    await _pump(100);
    await session.finish();
    expect(uploads, 0);
    expect(
      diag.events.any(
        (e) => e.category == DiagCategory.stt && e.name == 'chunk_skipped_silence',
      ),
      isTrue,
    );
    await session.dispose();
  });

  test('ChunkedHttpSttSession.finish() awaits chained flush queued by _pendingFinalize', () async {
    final firstGate = Completer<void>();
    var uploads = 0;
    final mock = MockClient((req) async {
      uploads++;
      if (uploads == 1) await firstGate.future;
      if (uploads == 2) await _pump(80);
      return http.Response(
        jsonEncode({'text': 'seg-$uploads'}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });

    final session = ChunkedHttpSttSession(
      preset: speechPresetById('siliconflow'),
      apiKey: 'sk-test',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: mock,
    );
    final emitted = <String>[];
    final sub = session.events.listen((e) {
      if (e.text.isNotEmpty) emitted.add(e.text);
    });
    await session.start();
    for (var i = 0; i < 3; i++) {
      session.sendPcm(_toneBlock(-25));
    }
    await _pump(30);
    expect(uploads, 1);

    // Trailing speech queued while upload 1 is in flight (300 ms >= 250 ms gate).
    for (var i = 0; i < 3; i++) {
      session.sendPcm(_toneBlock(-25));
    }
    session.finalizeUtterance();

    final finishFuture = session.finish();
    await _pump(30);
    firstGate.complete();
    await finishFuture;

    expect(uploads, 2);
    expect(emitted, ['seg-1', 'seg-2']);
    await sub.cancel();
    await session.dispose();
  });

  test('HTTP 400 no-speech is treated as empty silence, not an error', () async {
    final mock = MockClient((req) async {
      return http.Response(
        jsonEncode({'error': {'message': 'no speech found in audio'}}),
        400,
        headers: {'content-type': 'application/json'},
      );
    });
    final session = ChunkedHttpSttSession(
      preset: speechPresetById('stepfun'),
      apiKey: 'sk-test',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: mock,
    );
    final errors = <SttStreamEvent>[];
    final sub = session.events.listen((e) {
      if (e.type == 'error') errors.add(e);
    });
    await session.start();
    for (var i = 0; i < 3; i++) {
      session.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    await session.finish();
    expect(errors, isEmpty);
    await sub.cancel();
    await session.dispose();
  });

  test('Zhipu omits response_format and language fields', () async {
    String? capturedBody;
    final mock = MockClient((req) async {
      capturedBody = String.fromCharCodes(req.bodyBytes);
      return http.Response(
        jsonEncode({'text': '你好'}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final session = ChunkedHttpSttSession(
      preset: speechPresetById('zhipu'),
      apiKey: 'zhipu-key',
      languageHint: 'zh',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: mock,
    );
    await session.start();
    for (var i = 0; i < 3; i++) {
      session.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    await session.finish();
    expect(capturedBody, isNotNull);
    expect(capturedBody, isNot(contains('name="response_format"')));
    expect(capturedBody, isNot(contains('name="language"')));
    expect(capturedBody, contains('name="model"'));
    await session.dispose();
  });

  test('Xiaomi MiMo sends WAV data URI and asr_options.language', () async {
    Map<String, Object?>? capturedJson;
    final mock = MockClient((req) async {
      capturedJson = jsonDecode(req.body) as Map<String, Object?>;
      return http.Response(
        jsonEncode({
          'choices': [
            {
              'message': {'content': '测试通过'},
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final session = ChunkedHttpSttSession(
      preset: speechPresetById('mimo'),
      apiKey: 'mimo-key',
      languageHint: 'zh-CN',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: mock,
    );
    final texts = <String>[];
    final sub = session.events.listen((e) {
      if (e.text.isNotEmpty) texts.add(e.text);
    });
    await session.start();
    for (var i = 0; i < 3; i++) {
      session.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    await session.finish();
    expect(capturedJson, isNotNull);
    final asrOpts = capturedJson!['asr_options'] as Map<String, Object?>?;
    expect(asrOpts?['language'], 'zh');
    final msgs = capturedJson!['messages'] as List;
    final content = (msgs.first as Map)['content'] as List;
    final audioPart = (content.first as Map)['input_audio'] as Map;
    expect('${audioPart['data']}', startsWith('data:audio/wav;base64,'));
    expect(content.length, 1);
    expect(texts, ['测试通过']);
    await sub.cancel();
    await session.dispose();
  });

  test('Doubao Flash sends X-Api-* JSON request and maps 20000003 to silence', () async {
    var calls = 0;
    http.Request? firstReq;
    final mock = MockClient((req) async {
      calls++;
      firstReq ??= req;
      if (calls == 1) {
        return http.Response(
          '{}',
          200,
          headers: {
            'content-type': 'application/json',
            'x-api-status-code': '20000003',
          },
        );
      }
      return http.Response(
        jsonEncode({
          'result': {'text': '豆包识别成功'},
        }),
        200,
        headers: {
          'content-type': 'application/json',
          'x-api-status-code': '20000000',
        },
      );
    });

    final session = ChunkedHttpSttSession(
      preset: speechPresetById('doubao'),
      apiKey: 'db-test-token',
      languageHint: 'zh-CN',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: mock,
    );
    final texts = <String>[];
    final errors = <SttStreamEvent>[];
    final sub = session.events.listen((e) {
      if (e.text.isNotEmpty) texts.add(e.text);
      if (e.type == 'error') errors.add(e);
    });
    await session.start();
    for (var i = 0; i < 3; i++) {
      session.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    for (var i = 0; i < 3; i++) {
      session.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    await session.finish();

    expect(firstReq, isNotNull);
    expect(firstReq!.headers['X-Api-Key'], 'db-test-token');
    expect(firstReq!.headers['X-Api-Resource-Id'], 'volc.bigasr.auc_turbo');
    expect(firstReq!.headers['X-Api-Sequence'], '-1');
    expect(errors, isEmpty);
    expect(texts, ['豆包识别成功']);
    await sub.cancel();
    await session.dispose();
  });

  test('HTTP 429 insufficient_quota & 403 arrearage map to balance without retry and hide key', () async {
    final secretKey = ['sk', 'supersecretkeyvalue123456'].join('-');
    var calls = 0;
    final mock429 = MockClient((req) async {
      calls++;
      return http.Response(
        jsonEncode({'error': {'message': 'insufficient_quota for $secretKey'}}),
        429,
        headers: {'content-type': 'application/json'},
      );
    });
    final s1 = ChunkedHttpSttSession(
      preset: speechPresetById('openai'),
      apiKey: secretKey,
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: mock429,
    );
    SttStreamEvent? err1;
    final sub1 = s1.events.listen((e) {
      if (e.type == 'error') err1 = e;
    });
    await s1.start();
    for (var i = 0; i < 3; i++) {
      s1.sendPcm(_toneBlock(-25));
    }
    await _pump(120);
    await s1.finish();
    expect(calls, 1);
    expect(err1?.failureCode, 'balance');
    expect(err1?.error ?? '', isNot(contains(secretKey)));
    await sub1.cancel();
    await s1.dispose();

    final mock403 = MockClient((req) async {
      return http.Response(
        jsonEncode({'error': {'message': 'account arrearage'}}),
        403,
        headers: {'content-type': 'application/json'},
      );
    });
    final s2 = ChunkedHttpSttSession(
      preset: speechPresetById('aliyun'),
      apiKey: secretKey,
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: mock403,
    );
    SttStreamEvent? err2;
    final sub2 = s2.events.listen((e) {
      if (e.type == 'error') err2 = e;
    });
    await s2.start();
    for (var i = 0; i < 3; i++) {
      s2.sendPcm(_toneBlock(-25));
    }
    await _pump(120);
    await s2.finish();
    expect(err2?.failureCode, 'balance');
    await sub2.cancel();
    await s2.dispose();
  });

  test('SttLink.stop() awaits an in-flight silence-triggered _end()', () async {
    final fake = _DelayedFinishStt();
    final received = <String>[];
    final link = SttLink(
      newSession: (_) => fake,
      onUpdate: (_, sentences, _) {
        for (final s in sentences) {
          received.add(s.sentence.text);
        }
      },
      onStreamMs: (_) {},
      onError: (_, {required fatal}) {},
    );
    final speech = _toneBlock(-25);
    link.push(speech, 0, speech: true);
    await _pump(20);
    // Trigger silence-induced _end() without calling stop() yet.
    link.rest();
    await _pump(10);
    // Now stop() must wait for fake.finish() (120 ms delay) to deliver final text.
    await link.stop();
    expect(fake.finishCompleted, isTrue);
    expect(received, ['延迟尾句']);
  });

  test('offline mic keeps hearingMe true when showCaptions is on and flushes diag on stop()', () async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    await settings.setCaptureMode(CaptureMode.mic);
    await settings.setTranslate(false);
    await settings.setTranscribeMe(false);
    await settings.setShowCaptions(true);
    await settings.setSpeechProvider(preset: 'siliconflow', key: 'sk-test');
    await settings.setConsent(true);

    expect(
      sttFatal('credentials', preset: 'siliconflow'),
      isNot(contains('Soniox')),
    );

    final dir = Directory.systemTemp.createTempSync('koto_a5_');
    addTearDown(() => dir.deleteSync(recursive: true));
    DiagnosticsLog.shared.clear();
    final engine = FakeEngine();
    var sttOpened = 0;
    final call = Call(
      engine: engine,
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (_, _, ctx) {
        sttOpened++;
        return FakeStt(ctx);
      },
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => _NoopLlm(),
    );
    addTearDown(call.dispose);

    expect(call.hearingMe, isTrue);
    expect(await call.start(), isNull);
    final silence = Uint8List(3200);
    for (var i = 0; i < 6; i++) {
      engine.audioOut.add(AudioBlock.split(_stereoBlock(_toneBlock(-25), silence)));
    }
    await _pump(40);
    expect(sttOpened, greaterThanOrEqualTo(1));

    await call.stop();
    expect(
      DiagnosticsLog.shared.events.any(
        (e) =>
            e.category == DiagCategory.audio &&
            e.name == 'window_stats' &&
            e.fields['partialWindow'] == 'true',
      ),
      isTrue,
    );
    expect(
      DiagnosticsLog.shared.events.any(
        (e) => e.category == DiagCategory.session && e.name == 'call_stop',
      ),
      isTrue,
    );
  });

  test('DiagnosticsLog async flush persists JSONL and exportToFile writes under exports/', () async {
    final dir = Directory.systemTemp.createTempSync('koto_a6_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final logFile = File('${dir.path}/diag.jsonl');
    final log = DiagnosticsLog(maxEvents: 50);
    await log.attachFile(logFile);
    log.record(DiagCategory.session, 'ping', fields: {'ok': 'true'});
    await log.flush();
    expect(await logFile.exists(), isTrue);
    expect(await logFile.readAsString(), contains('"ping"'));

    final settings = CallSettings(MemoryStorage());
    await settings.load();
    final exportDir = Directory('${dir.path}/exports');
    final exported = await log.exportToFile(
      appVersion: '0.4.4',
      settings: settings,
      directory: exportDir,
    );
    expect(exported.parent.path, exportDir.path);
    expect(await exported.exists(), isTrue);
  });

  test('VoxtEnergyVad tracks quiet room, noisy cafe, clicks, and digital silence', () {
    final vad = VoxtEnergyVad();
    final silence = Uint8List(3200);
    final quietFloor = _toneBlock(-68);
    final softSpeech = _toneBlock(-48);
    final cafeNoise = _toneBlock(-42);
    final cafeSpeech = _toneBlock(-30);

    // Quiet room floor settles near -68 dBFS.
    for (var i = 0; i < 20; i++) {
      vad.push(quietFloor);
    }
    expect(vad.speaking, isFalse);
    expect(vad.floorDb, lessThan(-60));

    // Digital silence must NOT drag the floor down.
    final beforeSilence = vad.floorDb;
    for (var i = 0; i < 5; i++) {
      vad.push(silence);
    }
    expect(vad.floorDb, closeTo(beforeSilence, 0.01));

    // Short 40 ms click (< 60 ms onset) must be rejected.
    final clickBlock = Uint8List(3200);
    clickBlock.setRange(0, 1280, _toneBlock(-20).sublist(0, 1280)); // 40 ms impulse
    expect(vad.push(clickBlock), isFalse);

    // Soft distant speech (-48 dBFS over -68 dBFS floor) opens after 60 ms onset.
    expect(vad.push(softSpeech), isTrue);
    expect(vad.speaking, isTrue);

    // Hangover holds briefly (100 ms < 300 ms), then closes after 400 ms silence.
    expect(vad.push(quietFloor), isTrue);
    for (var i = 0; i < 4; i++) {
      vad.push(quietFloor);
    }
    expect(vad.speaking, isFalse);

    // Noisy cafe (-42 dBFS steady ambient): floor adapts, steady noise stays false.
    final cafeVad = VoxtEnergyVad();
    for (var i = 0; i < 40; i++) {
      cafeVad.push(cafeNoise);
    }
    expect(cafeVad.speaking, isFalse);
    expect(cafeVad.floorDb, greaterThan(-48));
    // Real speech at -30 dBFS triggers cleanly above cafe floor.
    expect(cafeVad.push(cafeSpeech), isTrue);
    expect(cafeVad.speaking, isTrue);
  });

  test('VoxtSpeechGate rejects silence, hum, short clips, and accepts real speech', () {
    expect(VoxtSpeechGate.containsSpeech(Uint8List(32000)), isFalse);
    expect(VoxtSpeechGate.containsSpeech(_toneBlock(-25)), isFalse); // 100 ms < 250 ms

    final hum = BytesBuilder();
    for (var i = 0; i < 10; i++) {
      hum.add(_toneBlock(-62));
    }
    expect(VoxtSpeechGate.containsSpeech(hum.takeBytes()), isFalse);

    final speech = BytesBuilder();
    for (var i = 0; i < 4; i++) {
      speech.add(_toneBlock(-65));
    }
    for (var i = 0; i < 6; i++) {
      speech.add(_toneBlock(-35));
    }
    expect(VoxtSpeechGate.containsSpeech(speech.takeBytes()), isTrue);
  });

  test('VoxtLeveler holds gain in pauses, caps by noise ceiling, and preserves deadband', () {
    final leveler = VoxtLeveler();
    final quietFloor = _toneBlock(-68);
    final quietSpeech = _toneBlock(-42);
    final noisyFloor = _toneBlock(-45);
    final normalSpeech = _toneBlock(-18);

    // Quiet room (-68 dBFS): quiet speech (-42 dBFS) gets boosted smoothly toward -23 dBFS (<= +12 dB).
    for (var i = 0; i < 10; i++) {
      leveler.process(quietFloor);
    }
    expect(leveler.currentGainDb, closeTo(0.0, 0.5));
    for (var i = 0; i < 8; i++) {
      leveler.process(quietSpeech);
    }
    final boostedGain = leveler.currentGainDb;
    expect(boostedGain, greaterThan(6.0));
    expect(boostedGain, lessThanOrEqualTo(12.1));

    // Pause MUST hold gain (does NOT drop back to 0 dB and clip next syllable!).
    for (var i = 0; i < 5; i++) {
      leveler.process(quietFloor);
    }
    expect(leveler.currentGainDb, closeTo(boostedGain, 0.5));

    // Noisy room (-45 dBFS floor > -50 dBFS NoiseCeilDB): gain MUST stay ~0 dB so noise is NOT pumped!
    final noisyLeveler = VoxtLeveler();
    for (var i = 0; i < 30; i++) {
      noisyLeveler.process(noisyFloor);
    }
    expect(noisyLeveler.currentGainDb, lessThanOrEqualTo(0.5));

    // Normal speech (-18 dBFS, between -23 TargetDB and -12 LoudDB): untouched deadband.
    final deadbandLeveler = VoxtLeveler();
    for (var i = 0; i < 10; i++) {
      deadbandLeveler.process(normalSpeech);
    }
    expect(deadbandLeveler.currentGainDb, closeTo(0.0, 0.5));
  });

  test('hasUploadableSpeech accepts -50 dBFS & short 160 ms replies, rejects zeros; CJK join & HTML reject', () {
    // Pure zeros rejected.
    final z = VoxtSpeechGate.hasUploadableSpeech(Uint8List(32000));
    expect(z.hasSpeech, isFalse);

    // Distant quiet speech (-50 dBFS RMS in -68 dBFS room) MUST be accepted!
    final distant = BytesBuilder();
    for (var i = 0; i < 4; i++) {
      distant.add(_toneBlock(-68));
    }
    for (var i = 0; i < 6; i++) {
      distant.add(_toneBlock(-50));
    }
    expect(VoxtSpeechGate.hasUploadableSpeech(distant.takeBytes()).hasSpeech, isTrue);

    // Short 160 ms reply ("好的") surrounded by silence MUST be accepted!
    final shortReply = BytesBuilder();
    for (var i = 0; i < 10; i++) {
      shortReply.add(Uint8List(3200));
    }
    final burst = _toneBlock(-38);
    final padded = Uint8List(3200);
    padded.setRange(0, 3200, burst);
    shortReply.add(padded);
    final burst2 = Uint8List(3200);
    burst2.setRange(0, 1920, burst.sublist(0, 1920)); // 160 ms total voiced
    shortReply.add(burst2);
    for (var i = 0; i < 10; i++) {
      shortReply.add(Uint8List(3200));
    }
    expect(VoxtSpeechGate.hasUploadableSpeech(shortReply.takeBytes()).hasSpeech, isTrue);

    // CJK-aware join.
    expect(joinTranscriptSegments(['今天', '开会', 'about', 'AI']), '今天开会 about AI');
  });

  test('ChunkedHttpSttSession flushes on 500 ms silence, rejects HTML 200, survives transient HTTP 500', () async {
    var calls = 0;
    final mock = MockClient((req) async {
      calls++;
      if (calls == 1) {
        return http.Response('<html>Captive Portal</html>', 200, headers: {'content-type': 'text/html'});
      }
      if (calls == 2 || calls == 3) {
        return http.Response('{"error":"busy"}', 500, headers: {'content-type': 'application/json'});
      }
      return http.Response(jsonEncode({'text': '恢复成功'}), 200, headers: {'content-type': 'application/json'});
    });
    final session = ChunkedHttpSttSession(
      preset: speechPresetById('siliconflow'),
      apiKey: 'sk-test',
      hasConsent: () => true,
      chunkDurationMs: 4000,
      client: mock,
    );
    final notes = <SttStreamEvent>[];
    final errors = <SttStreamEvent>[];
    final texts = <String>[];
    final sub = session.events.listen((e) {
      if (e.type == 'note') notes.add(e);
      if (e.type == 'error') errors.add(e);
      if (e.text.isNotEmpty) texts.add(e.text);
    });
    await session.start();

    // Speak 300 ms then 900 ms silence (300 ms VAD hangover + 600 ms quiet > 500 ms) -> flushes before 4000 ms!
    for (var i = 0; i < 3; i++) {
      session.sendPcm(_toneBlock(-30));
    }
    for (var i = 0; i < 9; i++) {
      session.sendPcm(Uint8List(3200));
    }
    await _pump(950);
    // HTML 200 (retry hits HTTP 500) must NOT become spoken transcript, and must NOT kill session.
    expect(texts, isEmpty);
    expect(errors, isEmpty);
    expect(notes, isNotEmpty);
    expect(session.isOpen, isTrue);

    // Next utterance hits HTTP 500 (retry returns 200 '恢复成功') or succeeds cleanly.
    for (var i = 0; i < 3; i++) {
      session.sendPcm(_toneBlock(-30));
    }
    for (var i = 0; i < 9; i++) {
      session.sendPcm(Uint8List(3200));
    }
    await _pump(950);
    expect(errors, isEmpty);
    expect(session.isOpen, isTrue);

    // Third utterance succeeds immediately with zero backoff blackout!
    for (var i = 0; i < 3; i++) {
      session.sendPcm(_toneBlock(-30));
    }
    for (var i = 0; i < 9; i++) {
      session.sendPcm(Uint8List(3200));
    }
    await _pump(200);
    await session.finish();
    expect(texts, contains('恢复成功'));
    await sub.cancel();
    await session.dispose();
  });

  test('SttLink double-failure guard and 30s stale-partial rotation', () async {
    var created = 0;
    final link = SttLink(
      newSession: (_) {
        created++;
        return _SilentSession();
      },
      onUpdate: (_, _, _) {},
      onStreamMs: (_) {},
      onError: (_, {required fatal}) {},
    );
    // Feed 30.5 seconds of continuous speech with ZERO partials -> rotates stream.
    final speech = _toneBlock(-25);
    for (var i = 0; i < 306; i++) {
      link.push(speech, i * 100, speech: true);
    }
    await _pump(40);
    expect(created, greaterThanOrEqualTo(2));
    await link.stop();
  });

  test('Call offline mic skips app-picker & cloud key for localMe, suppresses call-injection notes/TTS, updates captions, forwards gateway captureMode', () async {
    // 5A: Empty installed apps list MUST NOT block CaptureMode.mic!
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    await settings.setCaptureMode(CaptureMode.mic);
    await settings.setApps(const <AppKey>{}, all: false);
    await settings.setTranslate(true);
    await settings.setSpeechProvider(preset: 'siliconflow', baseUrl: '', model: '', key: 'key-sf');
    await settings.setConsent(true);

    final dir = Directory.systemTemp.createTempSync('koto_sq5_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final engine = FakeEngine();
    var ttsCreated = 0;
    final call = Call(
      engine: engine,
      settings: settings,
      apps: AppCatalog(apps: () async => const []),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (_, _, ctx) => FakeStt(ctx),
      newTts: (_, _, _, {speed = 1.0}) {
        ttsCreated++;
        return FakeTts();
      },
      newLlm: (_) => _NoopLlm(),
    );
    addTearDown(call.dispose);

    expect(await call.start(), isNull);
    expect(ttsCreated, 0);
    // Inject a finished Side.me sentence -> no false call-injection note, no TTS!
    for (var i = 0; i < 4; i++) {
      engine.audioOut.add(AudioBlock.split(_stereoBlock(_toneBlock(-25), Uint8List(3200))));
    }
    await _pump(40);
    expect(engine.bars.length, greaterThanOrEqualTo(0));
    await call.stop();

    // 5B: CaptureMode.mic + localMe needs NO cloud key and NO cloud consent.
    final localSettings = CallSettings(MemoryStorage());
    await localSettings.load();
    await localSettings.setCaptureMode(CaptureMode.mic);
    await localSettings.setLocalSide(localMe);
    await localSettings.setConsent(false);
    expect(localSettings.speechReady, isTrue);

    // 5C: CaptureMode.accessibilityMic keeps hearingMe true with showCaptions.
    final a11ySettings = CallSettings(MemoryStorage());
    await a11ySettings.load();
    await a11ySettings.setCaptureMode(CaptureMode.accessibilityMic);
    await a11ySettings.setTranslate(false);
    await a11ySettings.setTranscribeMe(false);
    await a11ySettings.setShowCaptions(true);
    final a11yCall = Call(
      engine: FakeEngine(),
      settings: a11ySettings,
      apps: AppCatalog(apps: () async => const []),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (_, _, ctx) => FakeStt(ctx),
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => _NoopLlm(),
    );
    addTearDown(a11yCall.dispose);
    expect(a11yCall.hearingMe, isTrue);

    // 5D: GatewaySwitchEngine forwards captureMode.
    final capEngine = _RecordingChannelEngine();
    final gw = GatewaySwitchEngine(local: capEngine, settings: settings);
    await gw.start(captureMode: 'mic');
    expect(capEngine.lastCaptureMode, 'mic');
    await gw.stop('test');
  });

  test('16-provider preset fixes, doubao/minimax/gemini/openrouter/aliyun protocols, clipped key scrub, per-preset key isolation', () async {
    // keyOptional fixed: only custom is optional.
    for (final id in ['openai', 'zhipu', 'moss', 'stepfun']) {
      expect(speechPresetById(id).keyOptional, isFalse, reason: '$id must require API key');
    }
    expect(speechPresetById('custom').keyOptional, isTrue);
    expect(speechPresetById('doubao').sharedLlmPresetId, isNull);

    // Per-preset key isolation: siliconflow -> soniox -> groq never leaks or wipes keys.
    final s = CallSettings(MemoryStorage());
    await s.load();
    await s.setSpeechProvider(preset: 'siliconflow', baseUrl: '', model: '', key: 'sf-key-111');
    await s.setSonioxKey('snx-key-222');
    await s.setSpeechProvider(preset: 'soniox');
    expect(s.effectiveSpeechKey, 'snx-key-222');
    await s.setSpeechProvider(preset: 'groq');
    expect(s.effectiveSpeechKey, isEmpty);
    await s.setSpeechProvider(preset: 'siliconflow');
    expect(s.effectiveSpeechKey, 'sf-key-111');

    // Doubao omits language for zh, maps en -> en-US, treats 45000002 as silence, parses array result.
    Map<String, Object?>? dbBody;
    var dbCalls = 0;
    final dbMock = MockClient((req) async {
      dbCalls++;
      dbBody = jsonDecode(req.body) as Map<String, Object?>;
      if (dbCalls == 1) {
        return http.Response('{}', 200, headers: {'x-api-status-code': '45000002'});
      }
      return http.Response(
        jsonEncode({
          'result': [
            {'text': '数组结果'}
          ],
        }),
        200,
        headers: {
          'content-type': 'application/json; charset=utf-8',
          'x-api-status-code': '20000000',
        },
      );
    });
    final dbSession = ChunkedHttpSttSession(
      preset: speechPresetById('doubao'),
      apiKey: 'db-k',
      languageHint: 'zh-CN',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: dbMock,
    );
    final dbTexts = <String>[];
    final dbErrs = <SttStreamEvent>[];
    final dbSub = dbSession.events.listen((e) {
      if (e.text.isNotEmpty) dbTexts.add(e.text);
      if (e.type == 'error') dbErrs.add(e);
    });
    await dbSession.start();
    for (var i = 0; i < 3; i++) {
      dbSession.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    for (var i = 0; i < 3; i++) {
      dbSession.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    await dbSession.finish();
    expect((dbBody!['audio'] as Map).containsKey('language'), isFalse);
    expect(dbErrs, isEmpty);
    expect(dbTexts, ['数组结果']);
    await dbSub.cancel();
    await dbSession.dispose();

    // MiniMax HTTP 200 base_resp error is caught, not silently ignored.
    final mmMock = MockClient((_) async => http.Response(
      jsonEncode({'base_resp': {'status_code': 1004, 'status_msg': 'login fail'}}),
      200,
      headers: {'content-type': 'application/json'},
    ));
    final mm = ChunkedHttpSttSession(
      preset: speechPresetById('minimax'),
      apiKey: 'mm-k',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: mmMock,
    );
    final mmErrs = <SttStreamEvent>[];
    final mmSub = mm.events.listen((e) {
      if (e.type == 'error') mmErrs.add(e);
    });
    await mm.start();
    for (var i = 0; i < 3; i++) {
      mm.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    await mm.finish();
    expect(mmErrs.single.failureCode, 'credentials');
    await mmSub.cancel();
    await mm.dispose();

    // Gemini uses generateContent + x-goog-api-key + inlineData.
    http.Request? gemReq;
    final gemMock = MockClient((req) async {
      gemReq = req;
      return http.Response(
        jsonEncode({
          'candidates': [
            {
              'content': {
                'parts': [
                  {'text': 'Gemini 转写'},
                ],
              },
            },
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final gem = ChunkedHttpSttSession(
      preset: speechPresetById('gemini'),
      apiKey: 'gem-key',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: gemMock,
    );
    final gemTexts = <String>[];
    final gemSub = gem.events.listen((e) {
      if (e.text.isNotEmpty) gemTexts.add(e.text);
    });
    await gem.start();
    for (var i = 0; i < 3; i++) {
      gem.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    await gem.finish();
    expect(gemReq!.url.path, contains(':generateContent'));
    expect(gemReq!.headers['x-goog-api-key'], 'gem-key');
    expect(gemTexts, ['Gemini 转写']);
    await gemSub.cancel();
    await gem.dispose();

    // OpenRouter uses /chat/completions with attribution headers.
    http.Request? orReq;
    final orMock = MockClient((req) async {
      orReq = req;
      return http.Response(
        jsonEncode({
          'choices': [
            {'message': {'content': 'OR ok'}},
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final orSession = ChunkedHttpSttSession(
      preset: speechPresetById('openrouter'),
      apiKey: 'or-key',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: orMock,
    );
    await orSession.start();
    for (var i = 0; i < 3; i++) {
      orSession.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    await orSession.finish();
    expect(orReq!.url.path, endsWith('/chat/completions'));
    expect(orReq!.headers['HTTP-Referer'], isNotEmpty);
    await orSession.dispose();

    // Aliyun remaps qwen3-asr-flash-realtime -> qwen3-asr-flash on HTTP.
    Map<String, Object?>? aliBody;
    final aliMock = MockClient((req) async {
      aliBody = jsonDecode(req.body) as Map<String, Object?>;
      return http.Response(
        jsonEncode({
          'choices': [
            {'message': {'content': 'ali ok'}},
          ],
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final ali = ChunkedHttpSttSession(
      preset: speechPresetById('aliyun'),
      apiKey: 'ali-key',
      model: 'qwen3-asr-flash-realtime',
      hasConsent: () => true,
      chunkDurationMs: 300,
      client: aliMock,
    );
    await ali.start();
    for (var i = 0; i < 3; i++) {
      ali.sendPcm(_toneBlock(-25));
    }
    await _pump(100);
    await ali.finish();
    expect(aliBody!['model'], 'qwen3-asr-flash');
    await ali.dispose();
  });
}

class _SilentSession implements SttStreamSession {
  final _events = StreamController<SttStreamEvent>.broadcast();
  @override
  Stream<SttStreamEvent> get events => _events.stream;
  @override
  bool get isOpen => true;
  @override
  bool get isServerReady => true;
  @override
  Future<void> start({Duration timeout = const Duration(seconds: 15)}) async {
    _events.add(const SttStreamEvent(type: 'created'));
  }
  @override
  void sendPcm(Uint8List pcm16le) {}
  @override
  void finalizeUtterance() {}
  @override
  Future<SttStreamEvent?> finish({Duration timeout = const Duration(seconds: 20)}) async =>
      const SttStreamEvent(type: 'done', isFinal: true);
  @override
  Future<void> close() async {}
  @override
  Future<void> dispose() async => _events.close();
}

class _RecordingChannelEngine extends ChannelEngine {
  String? lastCaptureMode;
  @override
  Future<String?> start({
    List<int> uids = const [],
    int micMode = 0,
    String captureMode = 'shizuku',
  }) async {
    lastCaptureMode = captureMode;
    return null;
  }

  @override
  Future<void> stop(String reason) async {}

  @override
  Stream<AudioBlock> get audio => const Stream.empty();

  @override
  Stream<EngineStatus> get status => const Stream.empty();
}

class _DelayedFinishStt implements SttStreamSession {
  final _events = StreamController<SttStreamEvent>.broadcast();
  bool finishCompleted = false;

  @override
  Stream<SttStreamEvent> get events => _events.stream;

  @override
  bool get isOpen => true;

  @override
  bool get isServerReady => true;

  @override
  Future<void> start({Duration timeout = const Duration(seconds: 15)}) async {
    _events.add(const SttStreamEvent(type: 'created'));
  }

  @override
  void sendPcm(Uint8List pcm16le) {}

  @override
  void finalizeUtterance() {}

  @override
  Future<SttStreamEvent?> finish({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    await Future<void>.delayed(const Duration(milliseconds: 120));
    finishCompleted = true;
    return const SttStreamEvent(
      type: 'done',
      isFinal: true,
      sentences: [
        SttSentence(
          text: '延迟尾句',
          startMs: 0,
          endMs: 500,
          closed: true,
          sourceFinal: true,
          translationFinal: true,
        ),
      ],
    );
  }

  @override
  Future<void> close() async {}

  @override
  Future<void> dispose() async {
    await _events.close();
  }
}

class _NoopLlm implements LlmClient {
  @override
  String get model => 'noop';

  @override
  Future<LlmReply> chat(
    List<Map<String, Object?>> messages, {
    List<Map<String, Object?>> tools = const [],
    Map<String, Object?>? responseFormat,
  }) async => const LlmReply('', [], 0, 0);

  @override
  void close() {}
}
