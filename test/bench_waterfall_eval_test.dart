import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kototalk/call.dart';
import 'package:kototalk/native.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:kototalk/speaker.dart';
import 'package:kototalk/telemetry.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_soniox/soniox_stt_stream.dart';
import 'package:koto_soniox/soniox_tts.dart';
import 'package:koto_voice/fake.dart';

import 'fakes.dart';

class _TrackingTts implements TtsSession {
  final _events = StreamController<TtsEvent>.broadcast();
  bool openCalled = false;
  bool closed = false;
  int _seq = 0;
  final begun = <String>[];
  final texts = <({String id, String text, bool end})>[];
  final cancelled = <String>[];

  @override
  Stream<TtsEvent> get events => _events.stream;

  @override
  bool get isOpen => openCalled && !closed;

  @override
  Future<void> open({Duration timeout = const Duration(seconds: 10)}) async {
    openCalled = true;
  }

  @override
  String begin() {
    final id = 's${++_seq}';
    begun.add(id);
    return id;
  }

  @override
  void text(String streamId, String text, {bool end = false}) {
    texts.add((id: streamId, text: text, end: end));
  }

  @override
  void cancel(String streamId) {
    cancelled.add(streamId);
  }

  void emitAudio(String id, Uint8List pcm) => _events.add(TtsEvent.audio(id, pcm));
  void emitEnd(String id) => _events.add(TtsEvent.ended(id));

  @override
  Future<void> close() async => closed = true;

  @override
  Future<void> dispose() async {
    closed = true;
    await _events.close();
  }
}

void main() {
  group('1. kotobench/1 Telemetry Waterfall & Anti-Cheat Gate', () {
    test('serializes missing metrics strictly as null and enforces anti-cheat gate', () {
      var nowUs = 1_000_000;
      final trace = UtteranceTrace(
        id: 'u1',
        t0Anchor: 'text_received',
        clockUs: () => nowUs,
      );
      nowUs += 53_000; // +53ms
      trace.mark('tts_req_sent');
      nowUs += 161_000; // +214ms from t0
      trace.mark('tts_first_pcm');
      nowUs += 110_000; // +324ms from t0
      trace.mark('tts_done');
      nowUs += 84_000; // +408ms from t0 (Wait: simulate 308ms audio_hal_out before done)

      final trace2 = UtteranceTrace(
        id: 'u2',
        t0Anchor: 'text_received',
        clockUs: () => nowUs,
      );
      nowUs += 50_000;
      trace2.mark('tts_req_sent');
      nowUs += 160_000;
      trace2.mark('tts_first_pcm');
      nowUs += 98_000;
      trace2.mark('audio_hal_out');
      nowUs += 16_000;
      trace2.mark('tts_done');
      trace2
        ..audioDurationMs = 2440
        ..playedDurationMs = 2440
        ..injectUnderruns = 0
        ..jankFrames = 0;

      final j = trace2.toJson();
      expect(j['id'], 'u2');
      expect(j['ttfa_ms'], closeTo(308.0, 0.2));
      // Synth compute = tts_done (324ms) - tts_req_sent (50ms) = 274ms for 2440ms audio -> RTF ~0.112
      expect(j['synth_rtf'], closeTo(274.0 / 2440.0, 0.005));
      // Missing metrics MUST be null, never 0!
      expect((j['stages_ms'] as Map)['recognize_ms'], isNull);
      expect(j['pipe_dropped_ms'], isNull);

      final goodReport = BenchReport(
        app: 'kototalk-android',
        commit: 'testsha',
        device: 'Pixel 10a',
        mode: 'cascade',
        coldStartMs: 412.5,
        utterances: [trace2],
      );
      expect(goodReport.toJson()['schema'], 'kotobench/1');
      expect(goodReport.passesGate().ok, isTrue);

      // Anti-cheat: underrun > 0 MUST fail gate
      trace2.injectUnderruns = 1;
      expect(goodReport.passesGate().ok, isFalse);
      trace2.injectUnderruns = 0;

      // Anti-cheat: truncated playback (<99%) MUST fail gate
      trace2.playedDurationMs = 2000;
      expect(goodReport.passesGate().ok, isFalse);
    });
  });

  group('2. Speaker Pre-Warm, cancel() Reuse, and N+1 Pipelining', () {
    test('warm() pre-opens WebSocket before first say() and interrupt() reuses WS via cancel()', () async {
      var opens = 0;
      late _TrackingTts tts;
      final written = <Uint8List>[];
      final speaker = Speaker(
        newTts: () {
          opens++;
          return tts = _TrackingTts();
        },
        write: (pcm) async => written.add(pcm),
        onUsage: (_, _) {},
        onFatal: (_) {},
      );
      addTearDown(speaker.stop);

      // 1. Pre-warm opens socket BEFORE any utterance arrives
      await speaker.warm();
      expect(opens, 1);
      expect(tts.isOpen, isTrue);
      expect(tts.begun, isEmpty);

      // 2. First utterance uses already-open socket immediately (zero cold open)
      var done1 = false;
      speaker.say(Utterance('第一句', onDone: (_, _) => done1 = true));
      expect(opens, 1);
      expect(tts.begun, ['s1']);

      // 3. Barge-in interrupt() calls cancel('s1') and KEEPS the WebSocket open!
      speaker.interrupt();
      expect(done1, isTrue);
      expect(tts.cancelled, ['s1']);
      expect(tts.closed, isFalse);
      expect(opens, 1);

      // 4. Subsequent utterance reuses the EXACT same WebSocket (opens still 1!)
      speaker.say(Utterance('打断后的新一句'));
      expect(opens, 1);
      expect(tts.begun, ['s1', 's2']);
    });

    test('pipelines utterance N+1 synthesis while N is streaming and preserves strict audio order', () async {
      late _TrackingTts tts;
      final written = <Uint8List>[];
      final speaker = Speaker(
        newTts: () => tts = _TrackingTts(),
        write: (pcm) async => written.add(pcm),
        onUsage: (_, _) {},
        onFatal: (_) {},
      );
      addTearDown(speaker.stop);
      await speaker.warm();

      final order = <String>[];
      speaker.say(
        Utterance(
          '第一句',
          onStart: () => order.add('start1'),
          onDone: (ok, _) => order.add('done1:$ok'),
        ),
      );
      speaker.say(
        Utterance(
          '第二句',
          onStart: () => order.add('start2'),
          onDone: (ok, _) => order.add('done2:$ok'),
        ),
      );

      // Both s1 AND s2 should already be sent to TTS in parallel (pipelined prefetch)!
      expect(tts.begun, ['s1', 's2']);

      // Even if s2's PCM arrives BEFORE s1 finishes, it MUST buffer and wait for s1!
      final pcm1 = Uint8List.fromList([1, 1, 1, 1]);
      final pcm2 = Uint8List.fromList([2, 2, 2, 2]);
      tts.emitAudio('s2', pcm2);
      tts.emitEnd('s2');
      await Future<void>.delayed(Duration.zero);
      expect(order, isEmpty);
      expect(written, isEmpty);

      // Now s1 streams & finishes -> s1 plays, short gap, then buffered s2 flushes immediately!
      tts.emitAudio('s1', pcm1);
      tts.emitEnd('s1');
      await Future<void>.delayed(Duration.zero);

      expect(order, ['start1', 'done1:true', 'start2', 'done2:true']);
      final nonSilent = written.where((b) => b.any((v) => v != 0)).toList();
      expect(nonSilent, [pcm1, pcm2]);
    });
  });

  group('3. VoiceEngine Hardware Status Parsing & Soniox Endpoint Tuning', () {
    test('parseStatus preserves hardware underruns, buffered/dropped ms, and playedMs (null when absent)', () {
      final full = parseStatus(
        jsonEncode({
          'running': true,
          'inject': {
            'speechMs': 3200,
            'bufferedMs': 120,
            'droppedMs': 0,
            'underruns': 0,
            'playedMs': 3180,
          },
          'monitor': {'droppedMs': 0, 'underruns': 2},
          'mic': {'comm': 'bluetooth_sco'},
          'far': {'ok': true},
        }),
      );
      expect(full.bufferedMs, 120);
      expect(full.droppedMs, 0);
      expect(full.injectUnderruns, 0);
      expect(full.monitorUnderruns, 2);
      expect(full.playedMs, 3180);

      final legacy = parseStatus(jsonEncode({'running': true}));
      expect(legacy.injectUnderruns, isNull);
      expect(legacy.playedMs, isNull);
    });

    test('SonioxSttStreamSession defaults max_endpoint_delay_ms to 500ms and supports override', () {
      final sDefault = SonioxSttStreamSession(
        apiKey: 'sk',
        hasConsent: () => true,
      );
      expect(sDefault.configForTesting['max_endpoint_delay_ms'], 500);

      final sCustom = SonioxSttStreamSession(
        apiKey: 'sk',
        hasConsent: () => true,
        maxEndpointDelayMs: 750,
      );
      expect(sCustom.configForTesting['max_endpoint_delay_ms'], 750);
    });
  });

  group('4. Call Pre-Warm & Interrupt Reuse Integration', () {
    test('Call opens 0 idle TTS at start, warms on warmSpeaker(), and interruptSpeech() reuses open WS', () async {
      final dir = Directory.systemTemp.createTempSync('kototalk-bench-call-');
      addTearDown(() => dir.deleteSync(recursive: true));

      final settings = CallSettings(MemoryStorage())
        ..sonioxKey = 'sk'
        ..consent = true
        ..theirLanguage = 'ja'
        ..myLanguage = 'zh';
      var ttsCreates = 0;
      _TrackingTts? lastTts;

      final call = Call(
        engine: FakeEngine(),
        settings: settings,
        apps: fakeApps(),
        kit: FakeVoiceKit(),
        store: CallStore(dir),
        newStt: (_, _, ctx) => FakeStt(ctx),
        newTts: (_, _, _, {speed = 1.0}) {
          ttsCreates++;
          return lastTts = _TrackingTts();
        },
        newLlm: (_) => FakeLlm(const []),
      );
      addTearDown(call.dispose);

      expect(await call.start(), isNull);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      // Zero idle TTS sockets before speech begins
      expect(ttsCreates, 0);

      // Warming (triggered mid-sentence or explicitly) opens once
      await call.warmSpeaker();
      expect(ttsCreates, 1);
      expect(lastTts?.isOpen, isTrue);

      // Interrupting speech must NOT destroy and recreate the TTS session
      call.interruptSpeech();
      expect(ttsCreates, 1);
      expect(lastTts?.closed, isFalse);
      expect(call.telemetry, isNotNull);

      await call.stop();
    });
  });
}
