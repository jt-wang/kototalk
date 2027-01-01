import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:kototalk/call.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_core/koto_core.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_soniox/soniox_omnio.dart';
import 'package:koto_voice/fake.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'fakes.dart';

class _FakeWsSink implements WebSocketSink {
  _FakeWsSink(this.sent);
  final List<Object?> sent;
  bool closed = false;
  final _done = Completer<void>();

  @override
  void add(Object? data) => sent.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<void> addStream(Stream<dynamic> stream) => stream.forEach(sent.add);

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    closed = true;
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;
}

class _FakeWsChannel implements WebSocketChannel {
  final incoming = StreamController<dynamic>.broadcast();
  final sent = <Object?>[];
  late final _sink = _FakeWsSink(sent);

  @override
  Stream<dynamic> get stream => incoming.stream;

  @override
  WebSocketSink get sink => _sink;

  @override
  Future<void> get ready => Future.value();

  @override
  int? get closeCode => _sink.closed ? 1000 : null;

  @override
  String? get closeReason => null;

  @override
  String? get protocol => null;

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeOmnioSession implements OmnioSession {
  final _events = StreamController<OmnioEvent>.broadcast();
  OmnioConfig? openedConfig;
  final sentAudio = <Uint8List>[];
  final sentEvents = <({String source, String content, bool urgent})>[];
  final sentStates = <({String name, String? content})>[];
  final sentPositions = <({int outputIndex, double playedSeconds, bool done})>[];
  final sentToolResults = <({String callId, String? result, String? error})>[];
  int stopOutputCount = 0;
  bool _open = false;

  @override
  Stream<OmnioEvent> get events => _events.stream;

  @override
  bool get isOpen => _open;

  @override
  Future<void> open(
    OmnioConfig config, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    openedConfig = config;
    _open = true;
    _events.add(const OmnioReady('inter_test_1'));
  }

  void emit(OmnioEvent e) => _events.add(e);

  @override
  void sendAudio(Uint8List pcm) => sentAudio.add(pcm);

  @override
  void sendEvent({
    required String source,
    required String content,
    bool allowInterruptingUser = false,
  }) => sentEvents.add((
    source: source,
    content: content,
    urgent: allowInterruptingUser,
  ));

  @override
  void sendState(String name, String? content) =>
      sentStates.add((name: name, content: content));

  @override
  void sendPosition({
    required int outputIndex,
    required double playedSeconds,
    required bool done,
  }) => sentPositions.add((
    outputIndex: outputIndex,
    playedSeconds: playedSeconds,
    done: done,
  ));

  @override
  void sendToolResult({required String callId, String? result, String? error}) =>
      sentToolResults.add((callId: callId, result: result, error: error));

  @override
  void stopAgentOutput() => stopOutputCount++;

  @override
  Future<void> stop() async {
    _open = false;
  }

  @override
  Future<void> dispose() async {
    _open = false;
    await _events.close();
  }
}

void main() {
  String resolveKotoCoreLib() {
    final env = Platform.environment['KOTOCORE_LIB_PATH'] ?? Platform.environment['KOTOCORE_LIB'];
    if (env != null && env.isNotEmpty) return env;
    for (final candidate in const [
      'build/kotocore/libkotocore.dylib',
      '../kotocore/build/native/macos/libkotocore.dylib',
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
    return 'build/kotocore/libkotocore.dylib';
  }

  group('SonioxOmnio WebSocket wire protocol', () {
    test(
      'sends create payload, streams binary PCM, parses speech/tool/interrupt events, and reports position + tool_result',
      () async {
        final ch = _FakeWsChannel();
        Uri? connectedUri;
        Map<String, String>? connectedHeaders;
        final omnio = SonioxOmnio(
          apiKey: 'sk-soniox-test',
          connect: (uri, headers) {
            connectedUri = uri;
            connectedHeaders = headers;
            return ch;
          },
        );
        final received = <OmnioEvent>[];
        final sub = omnio.events.listen(received.add);
        addTearDown(() async {
          await sub.cancel();
          await omnio.dispose();
        });

        await omnio.open(
          const OmnioConfig(
            voice: 'Kenji',
            instructions: 'Book a table for 2 at 19:00.',
            speed: 1.05,
            tools: [
              {
                'type': 'function',
                'name': 'ask_caller_approval',
                'description': 'Ask the human caller before making a commitment.',
                'parameters': {'type': 'object', 'properties': {}},
                'timeout_seconds': 120,
              },
            ],
          ),
        );

        expect(connectedUri.toString(), contains('interactions-websocket'));
        expect(connectedHeaders?['Authorization'], 'Bearer sk-soniox-test');
        final createMsg =
            jsonDecode(ch.sent.first as String) as Map<String, dynamic>;
        expect(createMsg['type'], 'create');
        expect(createMsg['model'], sonioxOmnioModel);
        expect(createMsg['voice'], 'Kenji');
        expect(createMsg['input_audio_format'], 'pcm_s16le');
        expect(createMsg['input_sample_rate'], 16000);
        expect(createMsg['output_audio_format'], 'pcm_s16le');
        expect(createMsg['output_sample_rate'], 48000);
        expect(createMsg['system_events_enabled'], isTrue);
        expect(createMsg['user_events_enabled'], isTrue);

        // Stream binary PCM audio
        omnio.sendAudio(Uint8List.fromList([1, 2, 3, 4]));
        expect(ch.sent.last, isA<Uint8List>());

        // Simulate server messages
        final fakePcm = Uint8List.fromList([10, 20, 30, 40]);
        ch.incoming.add(
          jsonEncode({'type': 'interaction_ready', 'interaction_id': 'int_9'}),
        );
        ch.incoming.add(
          jsonEncode({
            'type': 'user_hearing',
            'final': '明日の',
            'nonfinal': '19時',
          }),
        );
        ch.incoming.add(
          jsonEncode({
            'type': 'user_input',
            'text': '明日の19時ですね？',
            'typed': false,
          }),
        );
        ch.incoming.add(
          jsonEncode({'type': 'agent_output_start', 'output_index': 2}),
        );
        ch.incoming.add(
          jsonEncode({
            'type': 'agent_output_text',
            'output_index': 2,
            'text': 'はい、',
          }),
        );
        ch.incoming.add(
          jsonEncode({
            'type': 'agent_output_audio',
            'output_index': 2,
            'audio': base64Encode(fakePcm),
            'timestamps': null,
          }),
        );
        ch.incoming.add(
          jsonEncode({
            'type': 'agent_output_cancel',
            'output_index': 2,
            'cause': 'app',
          }),
        );
        ch.incoming.add(
          jsonEncode({
            'type': 'agent_output_heard',
            'output_index': 2,
            'text': 'はい',
          }),
        );
        ch.incoming.add(
          jsonEncode({
            'type': 'tool_call',
            'call_id': 'tc_1',
            'name': 'ask_caller_approval',
            'arguments': jsonEncode({
              'say': 'クレジットカード番号は当日お支払いします。',
              'translation': '信用卡当天到店支付。',
              'reason': '涉及付款方式',
            }),
          }),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(received.whereType<OmnioReady>().single.interactionId, 'int_9');
        expect(
          received.whereType<OmnioUserInput>().single.text,
          '明日の19時ですね？',
        );
        expect(received.whereType<OmnioOutputAudio>().single.pcm, fakePcm);
        expect(received.whereType<OmnioOutputCancel>().single.cause, 'app');
        expect(received.whereType<OmnioOutputHeard>().single.text, 'はい');
        final tc = received.whereType<OmnioToolCall>().single;
        expect(tc.callId, 'tc_1');
        expect(tc.arguments['reason'], '涉及付款方式');

        // Client control messages
        omnio.sendEvent(
          source: 'system',
          content: 'Decline politely.',
          allowInterruptingUser: true,
        );
        omnio.sendPosition(outputIndex: 2, playedSeconds: 0.42, done: true);
        omnio.stopAgentOutput();
        omnio.sendToolResult(callId: 'tc_1', result: '{"approved":true}');

        final tail = ch.sent
            .skip(2)
            .map((e) => jsonDecode(e as String) as Map<String, dynamic>)
            .toList();
        expect(tail[0]['type'], 'event');
        expect(tail[0]['source'], 'system');
        expect(tail[0]['allow_interrupting_user'], isTrue);
        expect(tail[1]['type'], 'position');
        expect(tail[1]['played_s'], 0.42);
        expect(tail[1]['done'], isTrue);
        expect(tail[2]['type'], 'stop_agent_output');
        expect(tail[3]['type'], 'tool_result');
        expect(tail[3]['call_id'], 'tc_1');
      },
    );
  });

  group('Call integration with Soniox Omnio AI 代打', () {
    tearDown(() => KotoCoreRuntime.overrideNative(null));

    test(
      'works with ONLY Soniox API key, streams PCM, steers via system event, handles approval tool, and records KotoCore interrupt truncation',
      () async {
        final libPath = Platform.environment['KOTOCORE_LIB_PATH'] ?? resolveKotoCoreLib();
        NativeKotoCoreClient? koto;
        if (File(libPath).existsSync()) {
          koto = NativeKotoCoreClient.tryOpen(libraryPath: libPath);
          koto?.reset();
          koto?.setProfile(KotoProfile.l3CoAgency);
          KotoCoreRuntime.overrideNative(koto);
        }

        final dir = Directory.systemTemp.createTempSync('kototalk-omnio-');
        addTearDown(() => dir.deleteSync(recursive: true));

        // Note: NO llmKey and NO ChatGPT login — ONLY Soniox API Key + useOmnio!
        final settings = CallSettings(MemoryStorage())
          ..sonioxKey = 'sk-soniox-only'
          ..consent = true
          ..useOmnio = true
          ..theirLanguage = 'ja'
          ..myLanguage = 'zh';
        expect(settings.agentReady, isFalse);
        expect(settings.omnioReady, isTrue);
        expect(settings.aiCallReady, isTrue);

        final engine = FakeEngine();
        final fakeOmnio = _FakeOmnioSession();
        final call = Call(
          engine: engine,
          settings: settings,
          apps: fakeApps(),
          kit: FakeVoiceKit(),
          store: CallStore(dir),
          newStt: (_, _, ctx) => FakeStt(ctx),
          newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
          newLlm: (_) => FakeLlm(const []),
          newOmnio: (_) => fakeOmnio,
        );
        addTearDown(call.dispose);

        final err = await call.start(
          topic: '用日语订明晚 19:00 两人位',
          initialControlMode: CallControlMode.agentAuto,
        );
        expect(err, isNull);
        expect(call.controlMode, CallControlMode.agentAuto);
        expect(call.usingOmnio, isTrue);
        expect(fakeOmnio.openedConfig?.instructions, contains('订明晚 19:00'));

        // 1. Downlink PCM streams to Omnio and bills $0.04/min
        engine.audioOut.add(AudioBlock(hush(), tone()));
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(fakeOmnio.sentAudio, hasLength(1));
        expect(call.cost.omnioMs, 100);
        expect(call.cost.omnioUsd, greaterThan(0));

        // 2. Omnio emits counterparty transcript + agent 48kHz PCM speech
        fakeOmnio.emit(const OmnioUserInput('お名前を教えていただけますか？'));
        fakeOmnio.emit(const OmnioOutputStart(1));
        fakeOmnio.emit(
          const OmnioOutputText(1, '王と申します。明日の19時でお願いします。', isEnd: true),
        );
        // 48000 samples * 2 bytes = 96000 bytes = 1.0s of 48kHz PCM16
        final oneSecPcm = Uint8List(96000);
        fakeOmnio.emit(OmnioOutputAudio(1, oneSecPcm));
        fakeOmnio.emit(const OmnioOutputEnd(1));
        await Future<void>.delayed(const Duration(milliseconds: 20));

        expect(engine.spoken, isNotEmpty);
        expect(call.lines.any((l) => l.text.contains('お名前')), isTrue);
        expect(call.lines.any((l) => l.fromAgent && l.text.contains('王と申します')), isTrue);

        // 3. Human secret steering -> Omnio urgent system event
        await call.ask('问一下能不能坐窗边');
        expect(
          fakeOmnio.sentEvents.any(
            (e) =>
                e.source == 'system' &&
                e.urgent &&
                e.content.contains('能不能坐窗边'),
          ),
          isTrue,
        );

        // 4. Sensitive confirmation via Omnio function tool -> approval card -> approve!
        fakeOmnio.emit(
          const OmnioToolCall('tc_pay', 'ask_caller_approval', {
            'say': 'クレジットカード番号は当日店頭でお支払いできますか？',
            'translation': '请问可以到店再刷卡吗？',
            'reason': '涉及付款方式',
          }),
        );
        await Future<void>.delayed(const Duration(milliseconds: 20));
        expect(call.omnioApproval, isNotNull);
        expect(call.omnioApproval!.reason, '涉及付款方式');

        call.confirmOmnioApproval();
        expect(call.omnioApproval, isNull);
        expect(fakeOmnio.sentToolResults, hasLength(1));
        expect(fakeOmnio.sentToolResults.single.callId, 'tc_pay');
        expect(fakeOmnio.sentToolResults.single.result, contains('"approved":true'));

        // 5. Human barge-in / interrupt -> stop_agent_output + clearSpeech + KotoCore truncation
        fakeOmnio.emit(const OmnioOutputStart(2));
        fakeOmnio.emit(const OmnioOutputText(2, '承知しました、では…'));
        fakeOmnio.emit(OmnioOutputAudio(2, Uint8List(48000))); // 0.5s
        await Future<void>.delayed(const Duration(milliseconds: 20));

        call.interruptSpeech();
        expect(fakeOmnio.stopOutputCount, greaterThanOrEqualTo(1));
        expect(engine.clearedSpeech, greaterThanOrEqualTo(1));

        fakeOmnio.emit(const OmnioOutputCancel(2, 'app'));
        fakeOmnio.emit(const OmnioOutputHeard(2, '承知しました'));
        await Future<void>.delayed(const Duration(milliseconds: 20));

        final heardLine = call.lines.firstWhere((l) => l.key == 'omnio-out-2');
        expect(heardLine.text, '承知しました');

        await call.stop();
        expect(call.usingOmnio, isFalse);
      },
    );
  });
}
