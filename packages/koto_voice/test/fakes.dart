import 'dart:async';
import 'dart:typed_data';

import 'package:koto_soniox/soniox_tts.dart';
import 'package:koto_soniox/stt_types.dart';

/// Fake recognition: the test drives recognition and translation snapshots.
class FakeStt implements SttStreamSession {
  final _events = StreamController<SttStreamEvent>.broadcast();
  final pcm = BytesBuilder();
  bool _open = false;
  int finishCalls = 0;

  @override
  Stream<SttStreamEvent> get events => _events.stream;
  @override
  bool get isOpen => _open;
  @override
  bool get isServerReady => _open;

  @override
  Future<void> start({Duration timeout = const Duration(seconds: 15)}) async {
    _open = true;
  }

  @override
  void sendPcm(Uint8List pcm16le) => pcm.add(pcm16le);
  @override
  void finalizeUtterance() {}

  @override
  Future<SttStreamEvent?> finish({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    finishCalls++;
    return null;
  }

  @override
  Future<void> close() async => _open = false;

  @override
  Future<void> dispose() async {
    _open = false;
    await _events.close();
  }

  /// A snapshot with one translated turn (zh/en → ja).
  void translated(
    String source,
    String ja, {
    bool isFinal = true,
    bool endpoint = false,
    String language = 'zh',
  }) => _events.add(
    SttStreamEvent(
      type: 'partial',
      endpoint: endpoint,
      translationTurns: [
        SttTranslationTurn(
          targetLanguage: 'ja',
          sourceLanguage: language,
          text: ja,
          isFinal: isFinal,
          sourceText: source,
        ),
      ],
    ),
  );

  void fail(String code) => _events.add(
    SttStreamEvent(type: 'error', failureCode: code, error: code),
  );
}

/// Fake synthesis. With [auto] every utterance yields one 20 ms chunk of PCM,
/// then ends; otherwise the test sends [audio] and [end].
class FakeTts implements TtsSession {
  FakeTts({this.auto = true, this.failOnOpen = false});
  final bool auto, failOnOpen;
  final _events = StreamController<TtsEvent>.broadcast();
  final begun = <String>[], cancelled = <String>[];
  final texts = <String, String>{};
  int _n = 0;
  bool _open = false;

  @override
  Stream<TtsEvent> get events => _events.stream;
  @override
  bool get isOpen => _open;

  @override
  Future<void> open({Duration timeout = const Duration(seconds: 10)}) async {
    if (failOnOpen) throw StateError('tts down');
    _open = true;
  }

  @override
  String begin() {
    final id = 's${++_n}';
    begun.add(id);
    return id;
  }

  @override
  void text(String streamId, String text, {bool end = false}) {
    texts[streamId] = (texts[streamId] ?? '') + text;
    if (!end || !auto) return;
    _events.add(TtsEvent.audio(streamId, Uint8List(48000 ~/ 50 * 2)));
    _events.add(TtsEvent.ended(streamId));
  }

  @override
  void cancel(String streamId) => cancelled.add(streamId);

  void audio(String streamId, Uint8List pcm) =>
      _events.add(TtsEvent.audio(streamId, pcm));
  void end(String streamId) => _events.add(TtsEvent.ended(streamId));
  void fail(String streamId, int code, String type) =>
      _events.add(TtsEvent.error(streamId, code, type, 'x'));
  void dropConnection() =>
      _events.add(const TtsEvent.error(null, null, 'connection', 'lost'));

  @override
  Future<void> close() async => _open = false;
  @override
  Future<void> dispose() async {
    _open = false;
    await _events.close();
  }
}
