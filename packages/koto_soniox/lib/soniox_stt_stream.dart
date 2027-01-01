import 'dart:io';
import 'dart:async';
import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'ogg_opus.dart';
import 'soniox_stt.dart';
import 'speech_engine.dart';
import 'speech_provider.dart';
import 'stt_types.dart';

/// The real-time model every stream uses; exports name it too.
const sonioxRealtimeModel = 'stt-rt-v6';

class SonioxSttStreamSession implements OpusFrameSession {
  SonioxSttStreamSession({
    required this.apiKey,
    required this.hasConsent,
    this.region = SonioxRegion.standard,
    this.contextText = '',
    this.translationTerms = const {},
    this.language,
    this.languageHints = const [],
    this.translation = const SonioxTranslationConfig.none(),
    this.pcmSampleRate,
    this.maxEndpointDelayMs = 500,
    this.now = DateTime.now,
    void Function(String)? log,
    WebSocketChannel Function(Uri, Map<String, String>)? connect,
  }) : log = log ?? debugPrint,
       _connect =
           connect ??
           // An explicit HttpClient honours HttpOverrides, so test builds can
           // confine every connection; WebSocket.connect's default does not.
           ((uri, headers) => IOWebSocketChannel.connect(
             uri,
             headers: headers,
             customClient: HttpClient(),
           ));

  final String apiKey, contextText;
  final Map<String, String> translationTerms;
  final String? language;
  final List<String> languageHints;
  final SonioxRegion region;
  final SonioxTranslationConfig translation;

  /// Set for raw PCM16 LE mono input through [sendPcm] (meeting captions); null
  /// for Ogg Opus through [sendOpus] (the recorder's stream).
  final int? pcmSampleRate;

  /// Endpoint detection max delay in milliseconds (default 500 ms for low-latency
  /// conversational turn-taking; previously hardcoded 1000 ms).
  final int maxEndpointDelayMs;
  final bool Function() hasConsent;
  final DateTime Function() now;
  final void Function(String) log;
  final WebSocketChannel Function(Uri, Map<String, String>) _connect;
  final _events = StreamController<SttStreamEvent>.broadcast();
  final _done = Completer<SttStreamEvent>();
  final _writer = OggOpusStreamWriter();
  final _frames = <Uint8List>[];
  final _pcm = BytesBuilder(copy: true);
  final _pending = <int, Object>{};
  final _finals = <Map<String, dynamic>>[];
  WebSocketChannel? _socket;
  bool _socketReady = false;
  StreamSubscription<dynamic>? _sub;
  String? _token;
  Uri? _url;
  int _seq = 0, _number = 0, _pingId = 0, _attempt = 0;
  (int, int, DateTime)? _ping;
  DateTime? _lostAt;
  late DateTime _confirmed, _handshakeSent;
  Timer? _timer, _deadline;
  bool _ready = false, _ending = false, _noReconnect = false, _firstPage = true;

  @override
  Stream<SttStreamEvent> get events => _events.stream;
  @override
  bool get isOpen => !_done.isCompleted && _ready;
  @override
  bool get isServerReady => isOpen;

  Map<String, dynamic> get _config => {
    'model': sonioxRealtimeModel,
    if (pcmSampleRate == null)
      'audio_format': 'auto'
    else ...{
      'audio_format': 'pcm_s16le',
      'sample_rate': pcmSampleRate,
      'num_channels': 1,
    },
    'enable_reconnect': true,
    'idle_timeout_ms': 20000,
    'language_hints':
        (translation.kind == SonioxTranslationKind.twoWay
                ? [translation.languageA!, translation.languageB!]
                : [...languageHints, ?language])
            .map((s) => s.trim().toLowerCase())
            .where((s) => s.isNotEmpty)
            .toSet()
            .toList(),
    'enable_language_identification': true,
    'enable_speaker_diarization': true,
    'enable_endpoint_detection': true,
    'max_endpoint_delay_ms': maxEndpointDelayMs,
    'translation': ?translation.toApiJson(),
    if (contextText.trim().isNotEmpty || translationTerms.isNotEmpty)
      'context': {
        if (contextText.trim().isNotEmpty) 'text': contextText.trim(),
        if (translationTerms.isNotEmpty)
          'translation_terms': [
            for (final e in translationTerms.entries)
              if (e.key.trim().isNotEmpty && e.value.trim().isNotEmpty)
                {'source': e.key.trim(), 'target': e.value.trim()},
          ],
      },
  };

  @visibleForTesting
  Map<String, dynamic> get configForTesting => _config;
  @visibleForTesting
  void handleMessageForTesting(String frame) => _message(frame);

  void _checkConsent() {
    if (!hasConsent()) {
      throw const SttServiceException('consent', provider: SttProvider.soniox);
    }
  }

  @override
  Future<void> start({Duration timeout = const Duration(seconds: 15)}) async {
    await _open(region.streamOrigin.resolve('/transcribe-websocket'), timeout);
  }

  Future<void> _open(Uri uri, Duration timeout) async {
    _checkConsent();
    final socket = _socket = _connect(uri, {'Authorization': 'Bearer $apiKey'});
    _socketReady = false;
    _sub = socket.stream.listen(
      (m) {
        if (_socket == socket && m is String) _message(m);
      },
      onError: (Object _) {
        if (_socket == socket) _loss('socket_error');
      },
      onDone: () {
        if (_socket == socket) _loss('socket_closed');
      },
    );
    await socket.ready
        .then((_) {
          if (_socket == socket) _socketReady = true;
        })
        .timeout(timeout);
    if (_socket != socket) return;
    _checkConsent();
    _handshakeSent = now();
    if (_lostAt == null) _confirmed = _handshakeSent;
    socket.sink.add(
      jsonEncode(
        _lostAt == null
            ? _config
            : {
                'type': 'reconnect',
                'reconnect_token': _token,
                'last_seq': _seq,
              },
      ),
    );
    if (_lostAt == null) {
      _ready = true;
      _emit(const SttStreamEvent(type: 'created'));
    }
  }

  void _startPings() {
    _timer?.cancel();
    _timer = Timer.periodic(const Duration(seconds: 5), (_) {
      if (_ping != null) {
        _loss('pong_timeout');
        return;
      }
      _ping = (++_pingId, _number, now());
      _write(jsonEncode({'type': 'ping', 'id': _pingId}));
    });
  }

  void _write(Object frame) {
    if (!hasConsent()) {
      _fail('consent');
      return;
    }
    try {
      _socket!.sink.add(frame);
    } catch (_) {
      _loss('socket_error');
    }
  }

  void _send(Object frame) {
    if (!isOpen) return;
    _number++;
    if (!_noReconnect) _pending[_number] = frame;
    if (_lostAt == null) _write(frame);
  }

  Future<void> _drop(int code) async {
    final socket = _socket, sub = _sub;
    final ready = _socketReady;
    _socket = null;
    _sub = null;
    _timer?.cancel();
    _ping = null;
    await sub?.cancel();
    if (socket == null) return;

    Future<void> closeSocket() async {
      try {
        await socket.sink.close(code);
      } catch (_) {}
    }

    if (ready) {
      await closeSocket();
    } else {
      // Closing the sink early can race the adapter's handshake error handling.
      unawaited(
        socket.ready.then<void>((_) => closeSocket(), onError: (Object _) {}),
      );
    }
  }

  void _loss(String reason) {
    if (_done.isCompleted) return;
    unawaited(_drop(4000));
    if (_token == null || _url == null) {
      _fail('reconnect_failed', reason: reason);
      return;
    }
    if (_lostAt == null) {
      _lostAt = now();
      _attempt = 0;
      log('[Soniox] reconnect start reason=$reason');
      _emit(const SttStreamEvent(type: 'reconnecting'));
      final remaining =
          const Duration(seconds: 20) - now().difference(_confirmed);
      if (remaining <= Duration.zero) {
        _fail('reconnect_failed', reason: 'window');
        return;
      }
      _deadline = Timer(
        remaining,
        () => _fail('reconnect_failed', reason: 'window'),
      );
      _retry();
    } else {
      _timer = Timer(
        Duration(milliseconds: [500, 1000, 2000][min(_attempt++, 2)]),
        _retry,
      );
    }
  }

  void _retry() {
    const budget = Duration(seconds: 5);
    if (!hasConsent()) {
      _fail('consent');
      return;
    }
    _timer = Timer(budget, () => _loss('attempt_timeout'));
    final attempt = _timer;
    unawaited(
      _open(_url!, budget).catchError((Object _) {
        if (identical(attempt, _timer) && attempt!.isActive) {
          _loss('socket_error');
        }
      }),
    );
  }

  void _fail(String code, {String? reason}) {
    if (_done.isCompleted) return;
    if (code == 'reconnect_failed') {
      log('[Soniox] reconnect failed reason=$reason');
    }
    _terminal(SttStreamEvent(type: 'error', failureCode: code, error: code));
  }

  void _emit(SttStreamEvent event) {
    if (!_events.isClosed) _events.add(event);
  }

  void _terminal(SttStreamEvent event) {
    _deadline?.cancel();
    _timer?.cancel();
    _done.complete(event);
    _emit(event);
    _pending.clear();
  }

  void _message(String frame) {
    if (_done.isCompleted) return;
    final Map<String, dynamic> json;
    try {
      json = jsonDecode(frame) as Map<String, dynamic>;
    } catch (_) {
      _loss('bad_frame');
      return;
    }
    switch (json['error_type']) {
      case 'connection_replaced':
        _fail('replaced');
        unawaited(_drop(4000));
        return;
      case 'reconnect_failed':
        _fail('reconnect_failed', reason: 'refused');
        return;
    }
    if (json['error_code'] != null) {
      _fail(switch (json['error_code']) {
        401 => 'credentials',
        402 => 'balance',
        403 => 'permission',
        _ => json['error_type'] == 'model_not_available' ? 'model' : 'server',
      });
      return;
    }
    switch (json['type']) {
      case 'reconnect':
        if (_noReconnect) return;
        final uri = Uri.tryParse(json['reconnect_url'] as String);
        if (uri == null || !region.allowsReconnect(uri)) {
          _fail('reconnect_failed', reason: 'destination');
          return;
        }
        _token = json['reconnect_token'] as String;
        _url = uri;
        _startPings();
        return;
      case 'pong':
        final ping = _ping;
        if (ping != null && json['id'] == ping.$1) {
          _pending.removeWhere((n, _) => n <= ping.$2);
          _confirmed = ping.$3;
          _ping = null;
        }
        return;
      case 'reconnected':
        final lost = _lostAt;
        if (lost == null) return;
        _token = json['reconnect_token'] as String;
        _pending.removeWhere((n, _) => n <= (json['last_request'] as int));
        _lostAt = null;
        _deadline?.cancel();
        _confirmed = _handshakeSent;
        _startPings();
        _emit(const SttStreamEvent(type: 'reconnected'));
        log(
          '[Soniox] reconnected resend=${_pending.length} after=${now().difference(lost).inMilliseconds}ms',
        );
        for (final data in _pending.values.toList()) {
          if (_lostAt != null || !isOpen) break;
          _write(data);
        }
        return;
    }
    if (_token == null) {
      _noReconnect = true;
      _pending.clear();
    }
    final seq = json['seq'] as int?;
    if (seq != null) {
      if (seq <= _seq) return;
      _seq = seq;
    }
    final draft = <Map<String, dynamic>>[];
    bool endpoint = false;
    for (final t
        in (json['tokens'] as List? ?? []).whereType<Map<String, dynamic>>()) {
      if (t['text'] == '<end>') endpoint = true;
      (t['is_final'] == true ? _finals : draft).add(t);
    }
    final finished = json['finished'] == true;
    final tokens = [..._finals, if (!finished) ...draft];
    final total = (json['total_audio_proc_ms'] as num?)?.toInt();
    final segments = sonioxSegments(tokens, durationMs: total);
    final event = SttStreamEvent(
      type: finished ? 'done' : 'partial',
      text: renderSonioxTokens(tokens),
      finals: segments.finals,
      partial: segments.partial,
      isFinal: finished || draft.isEmpty,
      speechFinal: finished,
      finalAudioProcMs: (json['final_audio_proc_ms'] as num?)?.toInt(),
      totalAudioProcMs: total,
      durationSec: total == null ? null : total / 1000,
      endpoint: endpoint,
      translationTurns: renderSonioxTranslationTurns(tokens),
      pendingTranslationSource: findSonioxPendingTranslationSource(tokens),
      sentences: sonioxSentences(tokens),
    );
    if (finished) {
      _terminal(event);
    } else {
      _emit(event);
    }
  }

  @override
  void sendOpus(Uint8List frame) {
    if (pcmSampleRate != null) {
      throw UnsupportedError('This session takes PCM');
    }
    if (!isOpen || _ending) return;
    _frames.add(frame);
    if (_frames.length == 5) _flush();
  }

  void _flush({bool eos = false}) {
    if (pcmSampleRate != null) {
      if (_pcm.isNotEmpty) _send(_pcm.takeBytes());
      return;
    }
    if (_frames.isEmpty) return;
    final message = BytesBuilder(copy: false);
    if (_firstPage) {
      message.add(_writer.headers());
      _firstPage = false;
    }
    message.add(_writer.audioPage(_frames, eos: eos));
    _frames.clear();
    _send(message.takeBytes());
  }

  @override
  void sendPcm(Uint8List pcm16le) {
    final rate = pcmSampleRate;
    if (rate == null) throw UnsupportedError('This session takes Opus frames');
    if (!isOpen || _ending) return;
    _pcm.add(pcm16le);
    // About 100 ms per WebSocket frame, the same cadence as five Opus frames.
    if (_pcm.length >= rate ~/ 5) _flush();
  }

  @override
  void finalizeUtterance() {
    if (!_ending) {
      _flush();
      _send('{"type":"finalize"}');
    }
  }

  @override
  Future<SttStreamEvent?> finish({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (!_ending && isOpen) {
      _ending = true;
      _flush(eos: true);
      _send('');
    }
    try {
      return await _done.future.timeout(timeout);
    } finally {
      // The final transcript is complete; a slow socket close handshake
      // must not turn it into an unfinished tail at the link's deadline.
      unawaited(close());
    }
  }

  @override
  Future<void> close() async {
    if (!_done.isCompleted) {
      _done.complete(const SttStreamEvent(type: 'closed'));
    }
    _deadline?.cancel();
    _pending.clear();
    _frames.clear();
    _pcm.clear();
    await _drop(1000);
  }

  @override
  Future<void> dispose() async {
    await close();
    await _events.close();
  }
}
