import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

/// Debug builds only: a local fake Soniox (STT and TTS on one port), set with
/// --dart-define=FAKE_SONIOX_PORT=… and reached through `adb reverse`.
const fakeSonioxPort = int.fromEnvironment('FAKE_SONIOX_PORT');

Uri get ttsEndpoint => kDebugMode && fakeSonioxPort != 0
    ? Uri.parse('ws://127.0.0.1:$fakeSonioxPort/tts-websocket')
    : Uri.parse('wss://tts-rt.soniox.com/tts-websocket');

/// One event of [SonioxTts]: audio of a stream, its end, or an error. A
/// connection-level error ([streamId] null) ends every stream.
class TtsEvent {
  const TtsEvent.audio(this.streamId, Uint8List this.pcm)
    : ended = false,
      errorCode = null,
      errorType = null,
      message = null;
  const TtsEvent.ended(this.streamId)
    : ended = true,
      pcm = null,
      errorCode = null,
      errorType = null,
      message = null;
  const TtsEvent.error(
    this.streamId,
    this.errorCode,
    this.errorType,
    this.message,
  ) : ended = false,
      pcm = null;

  final String? streamId;
  final Uint8List? pcm;
  final bool ended;
  final int? errorCode;
  final String? errorType, message;
}

/// Streaming text-to-speech: a connection that carries one stream per
/// utterance. [SonioxTts] is the real one; tests provide a fake.
abstract class TtsSession {
  Stream<TtsEvent> get events;
  bool get isOpen;
  Future<void> open({Duration timeout});

  /// Starts a stream for one utterance and returns its id.
  String begin();
  void text(String streamId, String text, {bool end});
  void cancel(String streamId);
  Future<void> close();
  Future<void> dispose();
}

/// Soniox real-time Text-to-Speech over one WebSocket
/// (https://docs.soniox.com/api-reference/tts/websocket-api): the key goes in
/// the Authorization header, each utterance is a stream (config, text chunks,
/// text_end; audio chunks, audio_end, terminated), and keep_alive holds the
/// connection between utterances (idle limit about 40 s).
class SonioxTts implements TtsSession {
  SonioxTts({
    required this.apiKey,
    required this.voice,
    this.language = 'ja',
    this.sampleRate = 48000,
    this.speed = 1.0,
    this.endpoint,
    WebSocketChannel Function(Uri, Map<String, String>)? connect,
  }) : _connect =
           connect ??
           ((uri, headers) => IOWebSocketChannel.connect(
             uri,
             headers: headers,
             customClient: HttpClient(),
           ));

  final String apiKey, voice, language;
  final int sampleRate;

  /// Speaking rate, 0.7 to 1.3, 1.0 normal (Soniox TTS `speed`).
  final double speed;

  /// Another server speaking the same protocol, such as the home Mac's
  /// gateway; [apiKey] is then its token. Default: Soniox.
  final Uri? endpoint;
  final WebSocketChannel Function(Uri, Map<String, String>) _connect;
  final _events = StreamController<TtsEvent>.broadcast();
  WebSocketChannel? _socket;
  Timer? _keepAlive;
  int _next = 0;
  bool _closed = false;

  @override
  Stream<TtsEvent> get events => _events.stream;
  @override
  bool get isOpen => _socket != null && !_closed;

  @override
  Future<void> open({Duration timeout = const Duration(seconds: 10)}) async {
    final socket = _socket = _connect(endpoint ?? ttsEndpoint, {
      'Authorization': 'Bearer $apiKey',
    });
    socket.stream.listen(
      (m) {
        if (m is String) _message(m);
      },
      onError: (Object e) => _lost('$e'),
      onDone: () => _lost('连接已关闭'),
    );
    await socket.ready.timeout(timeout);
    _keepAlive = Timer.periodic(
      const Duration(seconds: 20),
      (_) => _send({'keep_alive': true}),
    );
  }

  /// Starts a stream for one utterance and returns its id.
  @override
  String begin() {
    final id = 'u${++_next}';
    _send({
      'stream_id': id,
      'model': 'tts-rt-v2',
      'language': language,
      'voice': voice,
      'audio_format': 'pcm_s16le',
      'sample_rate': sampleRate,
      'speed': speed,
    });
    return id;
  }

  @override
  void text(String streamId, String text, {bool end = false}) =>
      _send({'stream_id': streamId, 'text': text, 'text_end': end});

  @override
  void cancel(String streamId) =>
      _send({'stream_id': streamId, 'cancel': true});

  void _send(Map<String, Object?> m) {
    if (!isOpen) return;
    try {
      _socket!.sink.add(jsonEncode(m));
    } catch (e) {
      _lost('$e');
    }
  }

  void _message(String frame) {
    final Map<String, dynamic> m;
    try {
      m = jsonDecode(frame) as Map<String, dynamic>;
    } catch (_) {
      return;
    }
    final id = m['stream_id'] as String?;
    if (m['error_code'] != null) {
      _emit(
        TtsEvent.error(
          id,
          (m['error_code'] as num).toInt(),
          m['error_type'] as String?,
          m['error_message'] as String?,
        ),
      );
      return;
    }
    final audio = m['audio'] as String?;
    if (id != null && audio != null && audio.isNotEmpty) {
      _emit(TtsEvent.audio(id, base64Decode(audio)));
    }
    if (id != null && m['terminated'] == true) _emit(TtsEvent.ended(id));
  }

  void _lost(String reason) {
    if (_closed) return;
    _emit(TtsEvent.error(null, null, 'connection', reason));
    unawaited(close());
  }

  void _emit(TtsEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  @override
  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _keepAlive?.cancel();
    final s = _socket;
    _socket = null;
    try {
      await s?.sink.close(1000);
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    await close();
    await _events.close();
  }
}
