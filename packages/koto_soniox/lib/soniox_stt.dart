import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;

import 'ogg_opus.dart';
import 'progress_multipart.dart';
import 'stt_types.dart';

enum SonioxRegion {
  standard,
  jp;

  String get _suffix => this == jp ? 'jp.soniox.com' : 'soniox.com';
  String get streamHost => 'stt-rt.$_suffix';
  String get uploadHost => 'api.$_suffix';
  List<String> get streamHosts => [streamHost];
  List<String> get uploadHosts => [uploadHost];

  static int? _loopbackPort;
  @visibleForTesting
  static set loopbackPort(int? port) {
    if (kDebugMode) _loopbackPort = port;
  }

  Uri get uploadOrigin => kDebugMode && _loopbackPort != null
      ? Uri(scheme: 'http', host: '127.0.0.1', port: _loopbackPort)
      : Uri.https(uploadHost);
  Uri get streamOrigin => kDebugMode && _loopbackPort != null
      ? Uri(scheme: 'ws', host: '127.0.0.1', port: _loopbackPort)
      : Uri(scheme: 'wss', host: streamHost);

  bool allowsReconnect(Uri uri) =>
      uri.userInfo.isEmpty &&
      ((uri.scheme == 'wss' &&
              (uri.host == streamHost || uri.host.endsWith('.soniox.com'))) ||
          (kDebugMode &&
              _loopbackPort != null &&
              uri.scheme == 'ws' &&
              uri.host == '127.0.0.1' &&
              uri.port == _loopbackPort));
}

class SonioxConsentRevoked implements Exception {
  const SonioxConsentRevoked();
  static const message = '已撤销上传授权，Soniox 转写已取消';
}

class SonioxResponseException implements Exception {
  const SonioxResponseException(this.statusCode, {this.code});

  final int statusCode;
  final int? code;

  @override
  String toString() =>
      'SonioxResponseException(HTTP $statusCode'
      '${code == null ? '' : ', code=$code'})';
}

/// Soniox async (file) STT — upload → create job → poll → transcript.
///
/// Docs: `https://api.soniox.com/v1/files` + `/v1/transcriptions`
class SonioxSttService {
  SonioxSttService({http.Client Function()? clientFactory})
    : _clientFactory = clientFactory ?? http.Client.new;

  final http.Client Function() _clientFactory;
  final _active = <http.Client>{}, _backfills = <http.Client>{};

  void cancel({bool backfill = false}) {
    final clients = backfill ? _backfills : _active;
    for (final client in clients) {
      client.close();
    }
    clients.clear();
  }

  String? apiKeyOverride;

  SonioxRegion region = SonioxRegion.standard;
  static const _model = 'stt-async-v6';

  String? get apiKey {
    final o = apiKeyOverride?.trim();
    return o == null || o.isEmpty ? null : o;
  }

  bool get isConfigured => apiKey != null;

  /// Transcribe a local raw Opus / Ogg path.
  Future<SttResult> transcribePath(
    String path, {
    required bool Function() hasConsent,
    String? language,
    SonioxTranslationConfig translation = const SonioxTranslationConfig.none(),
    String contextText = '',
    void Function(SonioxRegion, String, String)? onCloudResource,
    SttFileProgressCallback? onProgress,
  }) async {
    final key = apiKey;
    if (key == null) {
      throw StateError('未配置 Soniox API Key，请在“设置 → 语音与翻译”中填写');
    }

    final client = _clientFactory();
    final clients = onCloudResource == null ? _active : _backfills;
    clients.add(client);
    final jobRegion = region;
    final base = '${jobRegion.uploadOrigin}/v1';
    final headers = {'Authorization': 'Bearer $key'};
    void checkConsent() {
      if (!clients.contains(client) || !hasConsent()) {
        throw const SonioxConsentRevoked();
      }
    }

    String? fileId;
    String? transcriptionId;
    var fileQueued = false, transcriptionQueued = false;
    try {
      onProgress?.call(const SttFileProgress(SttFileStage.preparing));
      final playable = await OggOpus.ensurePlayable(path);
      final file = File(playable);
      if (!await file.exists() || await file.length() < 64) {
        throw StateError('音频太短或无效，无法转写');
      }

      final bytes = await file.readAsBytes();
      final name = playable.split('/').last;
      final filename = (name.endsWith('.ogg') || name.endsWith('.wav'))
          ? name
          : '$name.ogg';

      fileId = await _uploadFile(
        base,
        client,
        headers,
        checkConsent,
        bytes,
        filename,
        onProgress: onProgress,
      );
      onCloudResource?.call(jobRegion, 'files', fileId);
      fileQueued = onCloudResource != null;
      onProgress?.call(const SttFileProgress(SttFileStage.queued));
      transcriptionId = await _createTranscription(
        base: base,
        client: client,
        headers: headers,
        checkConsent: checkConsent,
        fileId: fileId,
        language: language,
        translation: translation,
        contextText: contextText,
      );
      onCloudResource?.call(jobRegion, 'transcriptions', transcriptionId);
      transcriptionQueued = onCloudResource != null;
      final duration = await _waitCompleted(
        base,
        client,
        headers,
        checkConsent,
        transcriptionId,
        onProgress: onProgress,
      );
      onProgress?.call(const SttFileProgress(SttFileStage.fetching));
      checkConsent();
      final (text, segments) = await _fetchTranscript(
        base,
        client,
        headers,
        transcriptionId,
        duration,
      );
      checkConsent();
      return SttResult(
        text: normalizeSttText(text),
        segments: segments,
        sourcePath: path,
        language: language,
      );
    } catch (_) {
      checkConsent(); // Convert a socket closed by revoke into cancellation.
      rethrow;
    } finally {
      if (clients.remove(client)) client.close();
      // Best-effort cleanup (Soniox quotas file storage).
      if (!transcriptionQueued && transcriptionId != null) {
        unawaited(_delete('$base/transcriptions/$transcriptionId', headers));
      }
      if (!fileQueued && fileId != null) {
        unawaited(_delete('$base/files/$fileId', headers));
      }
    }
  }

  Future<String> _uploadFile(
    String base,
    http.Client client,
    Map<String, String> headers,
    void Function() checkConsent,
    Uint8List bytes,
    String filename, {
    SttFileProgressCallback? onProgress,
  }) async {
    final req = http.MultipartRequest('POST', Uri.parse('$base/files'));
    req.headers.addAll(headers);
    req.files.add(
      multipartFileWithProgress(
        field: 'file',
        bytes: bytes,
        filename: filename,
        checkConsent: checkConsent,
        onProgress: (sent, total) => onProgress?.call(
          SttFileProgress(
            SttFileStage.uploading,
            uploadedBytes: sent,
            totalBytes: total,
          ),
        ),
      ),
    );
    debugPrint('[Soniox] upload ${bytes.length}B');
    checkConsent();
    final streamed = await client
        .send(req)
        .timeout(const Duration(seconds: 120));
    final response = await http.Response.fromStream(streamed);
    final json = _decode(response);
    final id = '${json['id'] ?? ''}';
    if (id.isEmpty) throw SonioxResponseException(response.statusCode);
    return id;
  }

  Future<String> _createTranscription({
    required String base,
    required http.Client client,
    required Map<String, String> headers,
    required void Function() checkConsent,
    required String fileId,
    String? language,
    required SonioxTranslationConfig translation,
    required String contextText,
  }) async {
    final config = <String, dynamic>{
      'model': _model,
      'file_id': fileId,
      'enable_language_identification': true,
      'enable_speaker_diarization': true,
      'translation': ?translation.toApiJson(),
      if (contextText.trim().isNotEmpty)
        'context': {'text': contextText.trim()},
    };
    if (translation.kind == SonioxTranslationKind.twoWay) {
      config['language_hints'] = [translation.languageA, translation.languageB];
    } else if (language != null && language.isNotEmpty && language != 'auto') {
      config['language_hints'] = [language];
    }

    debugPrint('[Soniox] create transcription');
    checkConsent();
    final res = await client
        .post(
          Uri.parse('$base/transcriptions'),
          headers: {...headers, 'Content-Type': 'application/json'},
          body: jsonEncode(config),
        )
        .timeout(const Duration(seconds: 60));
    final json = _decode(res);
    final id = '${json['id'] ?? ''}';
    if (id.isEmpty) throw SonioxResponseException(res.statusCode);
    return id;
  }

  Future<int?> _waitCompleted(
    String base,
    http.Client client,
    Map<String, String> headers,
    void Function() checkConsent,
    String transcriptionId, {
    Duration timeout = const Duration(minutes: 3),
    SttFileProgressCallback? onProgress,
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (DateTime.now().isBefore(deadline)) {
      checkConsent();
      final res = await client
          .get(
            Uri.parse('$base/transcriptions/$transcriptionId'),
            headers: headers,
          )
          .timeout(const Duration(seconds: 30));
      final json = _decode(res);
      final status = '${json['status'] ?? ''}';
      if (status == 'completed') return json['audio_duration_ms'] as int?;
      if (status == 'error') {
        final code = json['error_code'];
        throw SonioxResponseException(
          res.statusCode,
          code: code is int && code >= 0 && code <= 9999 ? code : null,
        );
      }
      onProgress?.call(
        SttFileProgress(
          status == 'queued' ? SttFileStage.queued : SttFileStage.processing,
        ),
      );
      await Future<void>.delayed(const Duration(milliseconds: 800));
    }
    throw TimeoutException('Soniox transcription timeout');
  }

  Future<(String, List<TranscriptSegment>)> _fetchTranscript(
    String base,
    http.Client client,
    Map<String, String> headers,
    String transcriptionId,
    int? durationMs,
  ) async {
    final res = await client
        .get(
          Uri.parse('$base/transcriptions/$transcriptionId/transcript'),
          headers: headers,
        )
        .timeout(const Duration(seconds: 60));
    final json = _decode(res);
    final tokens = json['tokens'];
    if (tokens is List) {
      final rendered = renderSonioxTokens(tokens);
      final rows = sonioxTokenSegments(tokens, durationMs: durationMs);
      if (rows.isNotEmpty) return (rendered, rows);
    }
    return ('${json['text'] ?? ''}'.trim(), const <TranscriptSegment>[]);
  }

  Map<String, dynamic> _decode(http.Response response) {
    final status = response.statusCode;
    if (status >= 200 && status < 300) {
      try {
        final json = jsonDecode(utf8.decode(response.bodyBytes));
        if (json is Map<String, dynamic>) return json;
      } on FormatException {
        // FormatException can include the original response body.
      }
    }
    throw SonioxResponseException(status);
  }

  Future<void> _delete(String url, Map<String, String> headers) async {
    final client = _clientFactory();
    try {
      await client
          .delete(Uri.parse(url), headers: headers)
          .timeout(const Duration(seconds: 15));
    } catch (e) {
      debugPrint('[Soniox] cleanup failed: ${e.runtimeType}');
    } finally {
      client.close();
    }
  }

  Future<int> deleteResource(
    SonioxRegion jobRegion,
    String kind,
    String id,
  ) async {
    if (jobRegion != region || apiKey == null) return 401;
    final client = _clientFactory();
    try {
      final uri = jobRegion.uploadOrigin.replace(
        pathSegments: ['v1', kind, id],
      );
      return (await client
              .delete(uri, headers: {'Authorization': 'Bearer $apiKey'})
              .timeout(const Duration(seconds: 15)))
          .statusCode;
    } finally {
      client.close();
    }
  }

  void dispose() {
    cancel();
    cancel(backfill: true);
  }
}
