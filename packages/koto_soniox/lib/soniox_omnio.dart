import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:web_socket_channel/io.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'soniox_tts.dart' show fakeSonioxPort;

/// Current Soniox real-time full-duplex interaction model.
/// Docs: https://docs.soniox.com/omnio
const sonioxOmnioModel = 'omnio-v1';

/// Server-side / direct project-key WebSocket endpoint for Soniox Omnio.
/// Docs: https://docs.soniox.com/api-reference/interactions/websocket-api
Uri get omnioEndpoint => kDebugMode && fakeSonioxPort != 0
    ? Uri.parse('ws://127.0.0.1:$fakeSonioxPort/v1/interactions-websocket')
    : Uri.parse('wss://interactions-rt.soniox.com/v1/interactions-websocket');

/// Configuration sent in the initial `create` message of an Omnio interaction.
class OmnioConfig {
  const OmnioConfig({
    this.model = sonioxOmnioModel,
    required this.voice,
    required this.instructions,
    this.speed = 1.0,
    this.inputAudioFormat = 'pcm_s16le',
    this.inputSampleRate = 16000,
    this.outputAudioFormat = 'pcm_s16le',
    this.outputSampleRate = 48000,
    this.userEventsEnabled = true,
    this.systemEventsEnabled = true,
    this.voiceIsolationEnabled,
    this.openingMode = 'user',
    this.clientReferenceId,
    this.initialState = const {},
    this.tools = const [],
  });

  final String model;
  final String voice;
  final String instructions;
  final double speed;
  final String inputAudioFormat;
  final int inputSampleRate;
  final String outputAudioFormat;
  final int outputSampleRate;
  final bool userEventsEnabled;
  final bool systemEventsEnabled;
  final bool? voiceIsolationEnabled;

  /// `'user'` (wait for counterpart to speak first) or `'agent'`.
  final String openingMode;
  final String? clientReferenceId;
  final Map<String, String> initialState;
  final List<Map<String, Object?>> tools;

  Map<String, Object?> toCreateJson() => {
    'type': 'create',
    'model': model,
    'voice': voice,
    'instructions': instructions,
    'speed': speed.clamp(0.7, 1.3),
    'input_audio_format': inputAudioFormat,
    'input_sample_rate': inputSampleRate,
    'output_audio_format': outputAudioFormat,
    'output_sample_rate': outputSampleRate,
    'user_events_enabled': userEventsEnabled,
    'system_events_enabled': systemEventsEnabled,
    if (voiceIsolationEnabled != null)
      'voice_isolation_enabled': voiceIsolationEnabled,
    'opening': {'mode': openingMode},
    if (clientReferenceId != null && clientReferenceId!.isNotEmpty)
      'client_reference_id': clientReferenceId,
    if (initialState.isNotEmpty) 'initial_state': initialState,
    if (tools.isNotEmpty) 'tools': tools,
  };
}

/// Typed events received over the Soniox Omnio WebSocket connection.
sealed class OmnioEvent {
  const OmnioEvent();
}

final class OmnioReady extends OmnioEvent {
  const OmnioReady(this.interactionId);
  final String interactionId;
}

final class OmnioUserHearing extends OmnioEvent {
  const OmnioUserHearing(this.finalText, this.nonfinalText);
  final String finalText;
  final String nonfinalText;
}

final class OmnioUserInput extends OmnioEvent {
  const OmnioUserInput(this.text, {this.typed = false});
  final String text;
  final bool typed;
}

final class OmnioOutputStart extends OmnioEvent {
  const OmnioOutputStart(this.outputIndex);
  final int outputIndex;
}

final class OmnioOutputText extends OmnioEvent {
  const OmnioOutputText(this.outputIndex, this.text, {this.isEnd = false});
  final int outputIndex;
  final String text;
  final bool isEnd;
}

final class OmnioOutputAudio extends OmnioEvent {
  const OmnioOutputAudio(this.outputIndex, this.pcm);
  final int outputIndex;
  final Uint8List pcm;
}

final class OmnioOutputEnd extends OmnioEvent {
  const OmnioOutputEnd(this.outputIndex);
  final int outputIndex;
}

final class OmnioOutputCancel extends OmnioEvent {
  const OmnioOutputCancel(this.outputIndex, this.cause);
  final int outputIndex;
  final String cause;
}

final class OmnioOutputHeard extends OmnioEvent {
  const OmnioOutputHeard(this.outputIndex, this.text);
  final int outputIndex;
  final String text;
}

final class OmnioToolCall extends OmnioEvent {
  const OmnioToolCall(this.callId, this.name, this.arguments);
  final String callId;
  final String name;
  final Map<String, Object?> arguments;
}

final class OmnioError extends OmnioEvent {
  const OmnioError(this.errorType, this.message, {this.fatal = false});
  final String errorType;
  final String message;
  final bool fatal;
}

final class OmnioEnded extends OmnioEvent {
  const OmnioEnded(this.reason);
  final String reason;
}

/// Real-time full-duplex Omnio interaction session; tests inject a fake.
abstract class OmnioSession {
  Stream<OmnioEvent> get events;
  bool get isOpen;

  Future<void> open(
    OmnioConfig config, {
    Duration timeout = const Duration(seconds: 10),
  });

  /// Sends raw input PCM bytes as a binary WebSocket frame.
  void sendAudio(Uint8List pcm);

  /// Sends a `user` or `system` event (including dynamic steering instructions).
  void sendEvent({
    required String source,
    required String content,
    bool allowInterruptingUser = false,
  });

  /// Updates a named application state key (`content == null` clears it).
  void sendState(String name, String? content);

  /// Reports actual audio playback progress so Omnio knows what the other party heard.
  void sendPosition({
    required int outputIndex,
    required double playedSeconds,
    required bool done,
  });

  /// Answers a client-side `function` tool call (`tool_call`).
  void sendToolResult({required String callId, String? result, String? error});

  /// Immediately cancels Omnio's current and queued speech outputs (`cause: "app"`).
  void stopAgentOutput();

  Future<void> stop();
  Future<void> dispose();
}

/// Native WebSocket implementation of the Soniox Omnio Interactions API.
class SonioxOmnio implements OmnioSession {
  SonioxOmnio({
    required this.apiKey,
    this.endpoint,
    WebSocketChannel Function(Uri, Map<String, String>)? connect,
  }) : _connect =
           connect ??
           ((uri, headers) => IOWebSocketChannel.connect(
             uri,
             headers: headers,
             customClient: HttpClient(),
           ));

  final String apiKey;
  final Uri? endpoint;
  final WebSocketChannel Function(Uri, Map<String, String>) _connect;

  final _events = StreamController<OmnioEvent>.broadcast();
  WebSocketChannel? _socket;
  StreamSubscription<dynamic>? _sub;
  bool _closed = false;

  @override
  Stream<OmnioEvent> get events => _events.stream;

  @override
  bool get isOpen => _socket != null && !_closed;

  @override
  Future<void> open(
    OmnioConfig config, {
    Duration timeout = const Duration(seconds: 10),
  }) async {
    _closed = false;
    final socket = _socket = _connect(endpoint ?? omnioEndpoint, {
      'Authorization': 'Bearer $apiKey',
    });
    _sub = socket.stream.listen(
      (m) {
        if (m is String) _onTextMessage(m);
      },
      onError: (Object e) => _onLost('$e'),
      onDone: () => _onLost('连接已关闭'),
    );
    await socket.ready.timeout(timeout);
    _sendJson(config.toCreateJson());
  }

  @override
  void sendAudio(Uint8List pcm) {
    if (!isOpen || pcm.isEmpty) return;
    try {
      _socket?.sink.add(pcm);
    } catch (_) {}
  }

  @override
  void sendEvent({
    required String source,
    required String content,
    bool allowInterruptingUser = false,
  }) {
    if (!isOpen || content.trim().isEmpty) return;
    _sendJson({
      'type': 'event',
      'source': source,
      'content': content,
      'allow_interrupting_user': allowInterruptingUser,
    });
  }

  @override
  void sendState(String name, String? content) {
    if (!isOpen || name.isEmpty) return;
    _sendJson({'type': 'state', 'name': name, 'content': content});
  }

  @override
  void sendPosition({
    required int outputIndex,
    required double playedSeconds,
    required bool done,
  }) {
    if (!isOpen) return;
    _sendJson({
      'type': 'position',
      'output_index': outputIndex,
      'played_s': double.parse(playedSeconds.toStringAsFixed(3)),
      'done': done,
    });
  }

  @override
  void sendToolResult({required String callId, String? result, String? error}) {
    if (!isOpen) return;
    if (error != null) {
      _sendJson({'type': 'tool_result', 'call_id': callId, 'error': error});
    } else {
      _sendJson({
        'type': 'tool_result',
        'call_id': callId,
        'result': result ?? '{}',
      });
    }
  }

  @override
  void stopAgentOutput() {
    if (!isOpen) return;
    _sendJson({'type': 'stop_agent_output'});
  }

  void _sendJson(Map<String, Object?> payload) {
    if (!isOpen) return;
    try {
      _socket?.sink.add(jsonEncode(payload));
    } catch (_) {}
  }

  void _onTextMessage(String raw) {
    if (_closed) return;
    Map<String, dynamic> m;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map<String, dynamic>) return;
      m = decoded;
    } catch (_) {
      return;
    }
    final type = m['type'] as String? ?? '';
    switch (type) {
      case 'interaction_ready':
        _emit(OmnioReady('${m['interaction_id'] ?? ''}'));
      case 'user_hearing':
        _emit(
          OmnioUserHearing('${m['final'] ?? ''}', '${m['nonfinal'] ?? ''}'),
        );
      case 'user_input':
        _emit(OmnioUserInput('${m['text'] ?? ''}', typed: m['typed'] == true));
      case 'agent_output_start':
        _emit(OmnioOutputStart((m['output_index'] as num?)?.toInt() ?? 0));
      case 'agent_output_text':
        _emit(
          OmnioOutputText(
            (m['output_index'] as num?)?.toInt() ?? 0,
            '${m['text'] ?? ''}',
            isEnd: false,
          ),
        );
      case 'agent_output_text_end':
        _emit(
          OmnioOutputText(
            (m['output_index'] as num?)?.toInt() ?? 0,
            '${m['text'] ?? ''}',
            isEnd: true,
          ),
        );
      case 'agent_output_audio':
        final b64 = m['audio'] as String? ?? '';
        if (b64.isEmpty) return;
        try {
          _emit(
            OmnioOutputAudio(
              (m['output_index'] as num?)?.toInt() ?? 0,
              base64Decode(b64),
            ),
          );
        } catch (_) {}
      case 'agent_output_end':
        _emit(OmnioOutputEnd((m['output_index'] as num?)?.toInt() ?? 0));
      case 'agent_output_cancel':
        _emit(
          OmnioOutputCancel(
            (m['output_index'] as num?)?.toInt() ?? 0,
            '${m['cause'] ?? 'unknown'}',
          ),
        );
      case 'agent_output_heard':
        _emit(
          OmnioOutputHeard(
            (m['output_index'] as num?)?.toInt() ?? 0,
            '${m['text'] ?? ''}',
          ),
        );
      case 'tool_call':
        final callId = '${m['call_id'] ?? ''}';
        final name = '${m['name'] ?? ''}';
        Map<String, Object?> args = const {};
        final rawArgs = m['arguments'];
        if (rawArgs is String && rawArgs.isNotEmpty) {
          try {
            final parsed = jsonDecode(rawArgs);
            if (parsed is Map) args = parsed.cast<String, Object?>();
          } catch (_) {}
        } else if (rawArgs is Map) {
          args = rawArgs.cast<String, Object?>();
        }
        _emit(OmnioToolCall(callId, name, args));
      case 'interaction_ended':
        _emit(OmnioEnded('${m['reason'] ?? 'ended'}'));
      case 'error':
        final errType = '${m['error_type'] ?? 'error'}';
        final msg = '${m['message'] ?? raw}';
        final fatal =
            errType == 'unauthenticated' ||
            errType == 'permission_denied' ||
            errType == 'quota_exceeded' ||
            errType == 'invalid_request';
        _emit(OmnioError(errType, msg, fatal: fatal));
    }
  }

  void _onLost(String reason) {
    if (_closed) return;
    _closed = true;
    _socket = null;
    _emit(OmnioEnded(reason));
  }

  void _emit(OmnioEvent e) {
    if (!_events.isClosed) _events.add(e);
  }

  @override
  Future<void> stop() async {
    if (isOpen) {
      _sendJson({'type': 'stop'});
    }
    _closed = true;
    await _sub?.cancel();
    _sub = null;
    try {
      await _socket?.sink.close();
    } catch (_) {}
    _socket = null;
  }

  @override
  Future<void> dispose() async {
    await stop();
    if (!_events.isClosed) await _events.close();
  }
}
