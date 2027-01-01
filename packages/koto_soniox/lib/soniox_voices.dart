import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

// Soniox voices: create, check and delete a cloned voice (KotoTalk).

/// The TTS model the interpreter speaks with; a cloned voice must be ready for it.
const ttsModel = 'tts-rt-v2';

final _uuid = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);
bool isVoiceId(String s) => _uuid.hasMatch(s);

/// A Soniox API error (https://soniox.com/docs/api-reference/errors).
class VoiceApiException implements Exception {
  VoiceApiException(this.status, this.type, this.message);
  final int status;
  final String type, message;
  @override
  String toString() => '$status $type $message';
}

/// A voice's state for [ttsModel] (GET /v1/voices/{id}, models[]).
class VoiceState {
  const VoiceState(
    this.id,
    this.name,
    this.status,
    this.errorType,
    this.errorMessage,
  );
  final String id, name;

  /// processing, ready, failed or not_computed; null when the model is missing.
  final String? status;
  final String errorType, errorMessage;

  factory VoiceState.parse(Map<String, dynamic> m) {
    final models = (m['models'] as List? ?? const [])
        .whereType<Map<String, dynamic>>();
    final mine = models.where((e) => e['model'] == ttsModel).firstOrNull;
    return VoiceState(
      '${m['id'] ?? ''}',
      '${m['name'] ?? ''}',
      mine?['status'] as String?,
      '${mine?['error_type'] ?? ''}',
      '${mine?['error_message'] ?? ''}',
    );
  }
}

/// The voices REST API (https://soniox.com/docs/api-reference/tts/voices/create_voice).
class SonioxVoiceApi {
  SonioxVoiceApi(
    this.apiKey, {
    Uri? base,
    HttpClient Function()? client,
    this.poll = const Duration(milliseconds: 1500),
  }) : base = base ?? Uri.parse('https://api.soniox.com'),
       _client = client ?? HttpClient.new;
  final String apiKey;
  final Uri base;

  /// How often [waitDone] asks.
  final Duration poll;
  final HttpClient Function() _client;

  /// Uploads the reference clip; returns the new voice. 201 means accepted,
  /// processing goes on in the background.
  Future<VoiceState> create(String name, Uint8List wav) async {
    final boundary = 'meetingvoice${Random().nextInt(1 << 32)}';
    final body = BytesBuilder()
      ..add(
        utf8.encode(
          '--$boundary\r\n'
          'Content-Disposition: form-data; name="name"\r\n\r\n'
          '$name\r\n'
          '--$boundary\r\n'
          'Content-Disposition: form-data; name="file"; filename="reference.wav"\r\n'
          'Content-Type: audio/wav\r\n\r\n',
        ),
      )
      ..add(wav)
      ..add(utf8.encode('\r\n--$boundary--\r\n'));
    final m = await _send(
      'POST',
      '/v1/voices',
      body.takeBytes(),
      'multipart/form-data; boundary=$boundary',
    );
    return VoiceState.parse(m!);
  }

  Future<VoiceState> get(String id) async =>
      VoiceState.parse((await _send('GET', '/v1/voices/$id'))!);

  /// Prepares the voice for models it is not ready for yet.
  Future<void> recompute(String id) =>
      _send('POST', '/v1/voices/$id/recompute');

  Future<void> delete(String id) => _send('DELETE', '/v1/voices/$id');

  /// Polls until [ttsModel] is ready or failed; processing usually takes seconds.
  Future<VoiceState> waitDone(
    String id, {
    Duration timeout = const Duration(seconds: 90),
  }) async {
    final end = DateTime.now().add(timeout);
    while (true) {
      final s = await get(id);
      if (s.status == 'ready' || s.status == 'failed') return s;
      if (DateTime.now().isAfter(end)) {
        throw VoiceApiException(
          0,
          'timeout',
          'Soniox 处理超过 ${timeout.inSeconds} 秒',
        );
      }
      await Future<void>.delayed(poll);
    }
  }

  Future<Map<String, dynamic>?> _send(
    String method,
    String path, [
    Uint8List? body,
    String? type,
  ]) async {
    final client = _client();
    try {
      final req = await client
          .openUrl(method, base.resolve(path))
          .timeout(const Duration(seconds: 20));
      req.headers.set('Authorization', 'Bearer $apiKey');
      if (body != null) {
        req.headers.set('Content-Type', type ?? 'application/octet-stream');
        req.contentLength = body.length;
        req.add(body);
      }
      final res = await req.close().timeout(const Duration(seconds: 60));
      final text = await res.transform(utf8.decoder).join();
      final json = text.isEmpty ? null : jsonDecode(text);
      if (res.statusCode >= 300) {
        final m = json is Map<String, dynamic>
            ? json
            : const <String, dynamic>{};
        throw VoiceApiException(
          res.statusCode,
          '${m['error_type'] ?? ''}',
          '${m['message'] ?? text}',
        );
      }
      return json is Map<String, dynamic> ? json : null;
    } on VoiceApiException {
      rethrow;
    } on Exception catch (e) {
      throw VoiceApiException(0, 'network', '$e');
    } finally {
      client.close(force: true);
    }
  }
}
