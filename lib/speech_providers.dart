import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http/http.dart' as http;
import 'package:koto_soniox/stt_types.dart';

import 'diagnostics.dart';
import 'voxt_vad.dart';

// Wire protocol & error classification helpers below are adapted from Voxt
// (https://github.com/sgl-project/sglang-omni), Copyright 2026 ActNow and the
// SGLang-Omni Team, Apache License 2.0 (internal/asr/{errors,openai,doubao,mimo}).

/// Supported transport types matching Voxt's `speech_presets.json`.
enum SpeechTransport {
  wsSoniox,
  httpMultipart,
  httpChatAudio,
  wsDoubao,
  wsAliyun,
  wsGemini,
}

/// One cloud speech-to-text provider preset (full Voxt 16-provider catalog).
class SpeechPreset {
  const SpeechPreset({
    required this.id,
    required this.label,
    required this.transport,
    required this.endpoint,
    required this.defaultModel,
    this.models = const [],
    this.uploadEndpoint = '',
    this.keyUrl = '',
    this.keyOptional = false,
    this.sharedLlmPresetId,
    this.supportsLiveTranslation = false,
    this.detail = '',
  });

  final String id;
  final String label;
  final SpeechTransport transport;
  final String endpoint;
  final String defaultModel;
  final List<String> models;
  final String uploadEndpoint;
  final String keyUrl;
  final bool keyOptional;

  /// Matching `llmPresets` ID when the user can reuse one API key for both
  /// speech recognition and AI assistance.
  final String? sharedLlmPresetId;

  /// True when the provider streams native real-time translation tokens.
  final bool supportsLiveTranslation;
  final String detail;

  /// Effective HTTP endpoint used for chunked uploads & connection tests.
  String get httpEndpoint {
    if (uploadEndpoint.isNotEmpty) return uploadEndpoint;
    return endpoint;
  }
}

/// Full 16-provider cloud ASR catalog aligned with Voxt `speech_presets.json`
/// (neutral domestic China + global coverage, zero vendor lock-in).
const speechPresets = <SpeechPreset>[
  SpeechPreset(
    id: 'siliconflow',
    label: '硅基流动',
    transport: SpeechTransport.httpMultipart,
    endpoint: 'https://api.siliconflow.cn/v1/audio/transcriptions',
    defaultModel: 'Qwen/Qwen3-ASR-1.7B',
    models: ['Qwen/Qwen3-ASR-1.7B', 'FunAudioLLM/SenseVoiceSmall'],
    keyUrl: 'https://cloud.siliconflow.cn/account/ak',
    sharedLlmPresetId: 'siliconflow',
    detail: '国内直连，可与大模型共用同一份 Key',
  ),
  SpeechPreset(
    id: 'doubao',
    label: '豆包（火山引擎）',
    transport: SpeechTransport.wsDoubao,
    endpoint: 'wss://openspeech.bytedance.com/api/v3/sauc/bigmodel_async',
    uploadEndpoint:
        'https://openspeech.bytedance.com/api/v3/auc/bigmodel/recognize/flash',
    defaultModel: 'volc.seedasr.sauc.duration',
    models: [
      'volc.seedasr.sauc.duration',
      'volc.bigasr.sauc.duration',
      'volc.bigasr.auc_turbo',
    ],
    keyUrl: 'https://console.volcengine.com/speech/app',
    detail: '火山引擎语音识别（填 API Key 或 AppID:AccessToken）',
  ),
  SpeechPreset(
    id: 'aliyun',
    label: '阿里云百炼',
    transport: SpeechTransport.wsAliyun,
    endpoint: 'wss://dashscope.aliyuncs.com/api-ws/v1/inference',
    uploadEndpoint:
        'https://dashscope.aliyuncs.com/compatible-mode/v1/chat/completions',
    defaultModel: 'fun-asr-realtime',
    models: [
      'fun-asr-realtime',
      'qwen3-asr-flash',
      'qwen3-asr-flash-realtime',
      'paraformer-realtime-v2',
    ],
    keyUrl: 'https://bailian.console.aliyun.com/?tab=model#/api-key',
    sharedLlmPresetId: 'qwen_cn',
    detail: '阿里云百炼 ASR，可与通义千问共用 Key',
  ),
  SpeechPreset(
    id: 'zhipu',
    label: '智谱 GLM-ASR',
    transport: SpeechTransport.httpMultipart,
    endpoint: 'https://open.bigmodel.cn/api/paas/v4/audio/transcriptions',
    defaultModel: 'glm-asr-2512',
    models: ['glm-asr-2512', 'glm-asr-1'],
    keyUrl: 'https://bigmodel.cn/usercenter/proj-mgmt/apikeys',
    sharedLlmPresetId: 'zhipu',
    detail: '智谱开放平台，可与 GLM 对话共用 Key',
  ),
  SpeechPreset(
    id: 'minimax',
    label: 'MiniMax ASR',
    transport: SpeechTransport.httpMultipart,
    endpoint: 'https://api.minimaxi.com/v1/speech_to_text',
    defaultModel: 'asr-1.0',
    models: ['asr-1.0'],
    keyUrl:
        'https://platform.minimaxi.com/user-center/basic-information/interface-key',
    sharedLlmPresetId: 'minimax',
    detail: 'MiniMax 开放平台语音识别',
  ),
  SpeechPreset(
    id: 'moss',
    label: 'MOSS ASR',
    transport: SpeechTransport.httpMultipart,
    endpoint: 'https://api.mosi.cn/v1/audio/transcriptions',
    defaultModel: 'moss-transcribe-diarize-pro',
    models: [
      'moss-transcribe-diarize-pro',
      'moss-transcribe-diarize-flash-2026-09-02',
      'moss-transcribe-diarize',
      'OpenMOSS-Team/MOSS-Transcribe-Diarize',
    ],
    keyUrl: 'https://studio.mosi.cn/',
    detail: '支持多人说话人区分的中文转写服务',
  ),
  SpeechPreset(
    id: 'stepfun',
    label: 'StepFun 阶跃星辰',
    transport: SpeechTransport.httpMultipart,
    endpoint: 'https://api.stepfun.com/v1/audio/transcriptions',
    defaultModel: 'step-asr',
    models: ['step-asr', 'step-asr-1.1'],
    keyUrl: 'https://platform.stepfun.com/interface-key',
    sharedLlmPresetId: 'stepfun',
    detail: '阶跃星辰语音识别，可与对话模型共用 Key',
  ),
  SpeechPreset(
    id: 'mimo',
    label: '小米 MiMo',
    transport: SpeechTransport.httpChatAudio,
    endpoint: 'https://api.xiaomimimo.com/v1/chat/completions',
    defaultModel: 'mimo-v2.5-asr',
    models: ['mimo-v2.5-asr'],
    keyUrl: 'https://platform.xiaomimimo.com/',
    sharedLlmPresetId: 'mimo',
    detail: '小米 MiMo 语音识别接口',
  ),
  SpeechPreset(
    id: 'openai',
    label: 'OpenAI',
    transport: SpeechTransport.httpMultipart,
    endpoint: 'https://api.openai.com/v1/audio/transcriptions',
    defaultModel: 'gpt-4o-mini-transcribe',
    models: ['gpt-4o-mini-transcribe', 'gpt-4o-transcribe', 'whisper-1'],
    keyUrl: 'https://platform.openai.com/api-keys',
    sharedLlmPresetId: 'openai',
    detail: 'OpenAI Transcribe，可与 GPT 模型共用 Key',
  ),
  SpeechPreset(
    id: 'soniox',
    label: 'Soniox',
    transport: SpeechTransport.wsSoniox,
    endpoint: 'wss://stt-rt.soniox.com/transcribe-websocket',
    uploadEndpoint: 'https://api.soniox.com/v1/models',
    defaultModel: 'stt-rt-v6',
    models: ['stt-rt-v6', 'stt-rt-v4', 'stt-rt-preview'],
    keyUrl: 'https://console.soniox.com/',
    supportsLiveTranslation: true,
    detail: '实时多语种流式转写与双向同传',
  ),
  SpeechPreset(
    id: 'openrouter',
    label: 'OpenRouter',
    transport: SpeechTransport.httpChatAudio,
    endpoint: 'https://openrouter.ai/api/v1/chat/completions',
    defaultModel: 'qwen/qwen3-asr-1.7b',
    models: [
      'qwen/qwen3-asr-1.7b',
      'qwen/qwen-audio-3.1-asr-flash',
      'openai/gpt-4o-mini-transcribe',
      'openai/gpt-4o-transcribe',
      'deepgram/nova-3',
      'openai/whisper-large-v3-turbo',
    ],
    keyUrl: 'https://openrouter.ai/settings/keys',
    sharedLlmPresetId: 'openrouter',
    detail: '一个 Key 聚合多款国际语音识别模型',
  ),
  SpeechPreset(
    id: 'gemini',
    label: 'Google Gemini',
    transport: SpeechTransport.httpChatAudio,
    endpoint:
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent',
    uploadEndpoint:
        'https://generativelanguage.googleapis.com/v1beta/models/gemini-2.5-flash:generateContent',
    defaultModel: 'gemini-2.5-flash',
    models: ['gemini-2.5-flash', 'gemini-2.5-pro'],
    keyUrl: 'https://aistudio.google.com/apikey',
    sharedLlmPresetId: 'gemini',
    detail: 'Google Gemini 语音转写，可与对话共用 Key',
  ),
  SpeechPreset(
    id: 'groq',
    label: 'Groq',
    transport: SpeechTransport.httpMultipart,
    endpoint: 'https://api.groq.com/openai/v1/audio/transcriptions',
    defaultModel: 'whisper-large-v3-turbo',
    models: ['whisper-large-v3-turbo', 'whisper-large-v3'],
    keyUrl: 'https://console.groq.com/keys',
    sharedLlmPresetId: 'groq',
    detail: '低延迟 Whisper 推理服务',
  ),
  SpeechPreset(
    id: 'mistral',
    label: 'Mistral',
    transport: SpeechTransport.httpMultipart,
    endpoint: 'https://api.mistral.ai/v1/audio/transcriptions',
    defaultModel: 'voxtral-mini-latest',
    models: ['voxtral-mini-latest'],
    keyUrl: 'https://console.mistral.ai/api-keys',
    sharedLlmPresetId: 'mistral',
    detail: 'Mistral Voxtral 语音识别',
  ),
  SpeechPreset(
    id: 'fireworks',
    label: 'Fireworks AI',
    transport: SpeechTransport.httpMultipart,
    endpoint:
        'https://audio-turbo.us-virginia-1.direct.fireworks.ai/v1/audio/transcriptions',
    defaultModel: 'whisper-v3-turbo',
    models: ['whisper-v3-turbo'],
    keyUrl: 'https://fireworks.ai/account/api-keys',
    sharedLlmPresetId: 'fireworks',
    detail: '高速 Whisper v3 Turbo 转写接口',
  ),
  SpeechPreset(
    id: 'custom',
    label: '自定义兼容接口',
    transport: SpeechTransport.httpMultipart,
    endpoint: '',
    defaultModel: '',
    keyOptional: true,
    detail: '任意兼容 OpenAI /v1/audio/transcriptions 的地址',
  ),
];

SpeechPreset speechPresetById(String id) {
  final target = id.trim().toLowerCase();
  for (final preset in speechPresets) {
    if (preset.id == target) return preset;
  }
  return speechPresets.firstWhere((p) => p.id == 'soniox');
}

/// Wraps raw mono PCM16 LE samples into a standard 44-byte RIFF/WAVE payload.
Uint8List encodePcm16Wav(
  Uint8List pcm16le, {
  int sampleRate = 16000,
  int channels = 1,
}) {
  const headerBytes = 44;
  final dataLength = pcm16le.length;
  final byteRate = sampleRate * channels * 2;
  final blockAlign = channels * 2;
  final out = Uint8List(headerBytes + dataLength);
  final bd = ByteData.sublistView(out);

  void writeAscii(int offset, String s) {
    for (var i = 0; i < s.length; i++) {
      out[offset + i] = s.codeUnitAt(i);
    }
  }

  writeAscii(0, 'RIFF');
  bd.setUint32(4, 36 + dataLength, Endian.little);
  writeAscii(8, 'WAVE');
  writeAscii(12, 'fmt ');
  bd.setUint32(16, 16, Endian.little); // PCM chunk size
  bd.setUint16(20, 1, Endian.little); // PCM format
  bd.setUint16(22, channels, Endian.little);
  bd.setUint32(24, sampleRate, Endian.little);
  bd.setUint32(28, byteRate, Endian.little);
  bd.setUint16(32, blockAlign, Endian.little);
  bd.setUint16(34, 16, Endian.little); // bits per sample
  writeAscii(36, 'data');
  bd.setUint32(40, dataLength, Endian.little);
  out.setRange(headerBytes, out.length, pcm16le);
  return out;
}

/// Chunked HTTP speech recognition adapter supporting OpenAI-compatible
/// multipart uploads and Chat Completions `input_audio` payloads across all
/// non-Soniox Voxt presets.
class ChunkedHttpSttSession implements SttStreamSession {
  ChunkedHttpSttSession({
    required this.preset,
    required this.apiKey,
    this.model = '',
    this.endpointOverride = '',
    this.languageHint = '',
    this.promptContext = '',
    required this.hasConsent,
    this.chunkDurationMs = 4000,
    this.maxFlushMs = 12000,
    this.sampleRate = 16000,
    http.Client? client,
  }) : _client = client ?? http.Client();

  final SpeechPreset preset;
  final String apiKey;
  final String model;
  final String endpointOverride;
  final String languageHint;
  final String promptContext;
  final bool Function() hasConsent;
  final int chunkDurationMs;
  final int maxFlushMs;
  final int sampleRate;
  final http.Client _client;

  final _events = StreamController<SttStreamEvent>.broadcast();
  final _buffer = BytesBuilder(copy: false);
  final _sentences = <SttSentence>[];
  late final VoxtEnergyVad _chunkVad = VoxtEnergyVad(sampleRate: sampleRate);
  bool _voicedInBuffer = false;
  int _trailingSilenceMs = 0;
  bool _open = false;
  bool _flushing = false;
  bool _pendingFinalize = false;
  bool _disposed = false;
  Future<void>? _activeFlush;
  int _sentMs = 0;

  @override
  Stream<SttStreamEvent> get events => _events.stream;

  @override
  bool get isOpen => _open;

  @override
  bool get isServerReady => _open;

  String get _resolvedEndpoint {
    final override = endpointOverride.trim();
    if (override.isNotEmpty) return override;
    return preset.httpEndpoint;
  }

  String get _resolvedModel =>
      model.trim().isNotEmpty ? model.trim() : preset.defaultModel;

  int get _bytesPerMs => (sampleRate * 2) ~/ 1000;

  @override
  Future<void> start({Duration timeout = const Duration(seconds: 15)}) async {
    if (!hasConsent()) {
      _events.add(
        const SttStreamEvent(
          type: 'error',
          error: '未同意上传语音数据',
          failureCode: 'consent',
        ),
      );
      return;
    }
    if (!preset.keyOptional && apiKey.trim().isEmpty) {
      _events.add(
        const SttStreamEvent(
          type: 'error',
          error: '请先填写语音识别 API Key',
          failureCode: 'credentials',
        ),
      );
      return;
    }
    final uri = Uri.tryParse(_resolvedEndpoint);
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'https' &&
            !(uri.scheme == 'http' &&
                (uri.host == 'localhost' || uri.host == '127.0.0.1')))) {
      _events.add(
        const SttStreamEvent(
          type: 'error',
          error: '语音识别地址必须是 https://',
          failureCode: 'model',
        ),
      );
      return;
    }
    _open = true;
    if (!_events.isClosed) {
      _events.add(const SttStreamEvent(type: 'created'));
    }
  }

  @override
  void sendPcm(Uint8List pcm16le) {
    if (!_open || pcm16le.isEmpty) return;
    _buffer.add(pcm16le);
    final blockMs = pcm16le.length ~/ _bytesPerMs;
    final voiced = _chunkVad.push(pcm16le);
    if (voiced) {
      _voicedInBuffer = true;
      _trailingSilenceMs = 0;
    } else if (_voicedInBuffer) {
      _trailingSilenceMs += blockMs;
    }
    final bufferedMs = _buffer.length ~/ _bytesPerMs;
    if (_flushing) return;
    // Flush promptly on natural 500 ms trailing pause after voiced speech,
    // or cut continuous speech at the quietest trailing window when reaching chunkDurationMs.
    if (chunkDurationMs >= 2000 &&
        _voicedInBuffer &&
        _trailingSilenceMs >= 500 &&
        bufferedMs >= 300) {
      unawaited(_flushChunk());
    } else if (bufferedMs >= chunkDurationMs) {
      unawaited(_flushChunk(preferQuietCut: chunkDurationMs >= 2000));
    }
  }

  @override
  void finalizeUtterance() {
    if (!_open) return;
    if (_flushing) {
      _pendingFinalize = true;
      return;
    }
    if (_buffer.isEmpty) return;
    unawaited(_flushChunk());
  }

  Future<void> _flushChunk({bool preferQuietCut = false}) {
    if (_flushing || _buffer.isEmpty) return Future.value();
    final f = _runFlush(preferQuietCut: preferQuietCut);
    _activeFlush = f;
    return f;
  }

  Uint8List _takeFlushSlice({required bool preferQuietCut}) {
    final all = _buffer.takeBytes();
    final maxBytes = (maxFlushMs * _bytesPerMs) & ~1;
    var cut = all.length;
    if (preferQuietCut && all.length > 2000 * _bytesPerMs) {
      final tailMs = (all.length ~/ _bytesPerMs ~/ 3).clamp(300, 1000);
      cut = quietestCutOffset(
        all,
        sampleRate: sampleRate,
        searchTailMs: tailMs,
        windowMs: 100,
      );
    }
    if (cut > maxBytes) cut = maxBytes;
    cut &= ~1;
    if (cut <= 0) cut = all.length;
    if (cut < all.length) {
      _buffer.add(all.sublist(cut));
      return all.sublist(0, cut);
    }
    _voicedInBuffer = false;
    _trailingSilenceMs = 0;
    return all;
  }

  Future<void> _runFlush({bool preferQuietCut = false}) async {
    _flushing = true;
    final pcm = _takeFlushSlice(preferQuietCut: preferQuietCut);
    final startMs = _sentMs;
    final durationMs = pcm.length ~/ _bytesPerMs;
    _sentMs += durationMs;
    final sw = Stopwatch()..start();

    try {
      final gate = VoxtSpeechGate.hasUploadableSpeech(
        pcm,
        sampleRate: sampleRate,
      );
      if (!gate.hasSpeech) {
        sw.stop();
        DiagnosticsLog.shared.record(
          DiagCategory.stt,
          'chunk_skipped_silence',
          durationMs: sw.elapsedMilliseconds,
          fields: {
            'preset': preset.id,
            'audioMs': durationMs,
            'peakDb': gate.peakDb.toStringAsFixed(1),
            'speechMs': gate.speechMs,
            'floorDb': gate.floorDb.toStringAsFixed(1),
          },
        );
        return;
      }
      final wav = encodePcm16Wav(pcm, sampleRate: sampleRate);
      String text;
      try {
        text = await _uploadWav(wav);
      } catch (e) {
        final transient =
            (e is _SttHttpFailure && e.retryable) ||
            e is TimeoutException ||
            e is IOException;
        if (!transient || _disposed) rethrow;
        DiagnosticsLog.shared.record(
          DiagCategory.stt,
          'chunk_retry',
          fields: {'preset': preset.id, 'reason': _hideKey('$e', apiKey)},
        );
        await Future<void>.delayed(const Duration(milliseconds: 700));
        text = await _uploadWav(wav);
      }
      sw.stop();
      final cleaned = text.trim();
      DiagnosticsLog.shared.record(
        DiagCategory.stt,
        'chunk_flush_done',
        durationMs: sw.elapsedMilliseconds,
        fields: {
          'preset': preset.id,
          'model': _resolvedModel,
          'audioMs': durationMs,
          'bytes': wav.length,
          'text': cleaned,
        },
      );
      if (cleaned.isNotEmpty && !_events.isClosed) {
        _sentences.add(
          SttSentence(
            text: cleaned,
            startMs: startMs,
            endMs: startMs + durationMs,
            language: languageHint.isEmpty ? null : languageHint,
            closed: true,
            sourceFinal: true,
            translationFinal: true,
          ),
        );
        _events.add(
          SttStreamEvent(
            type: 'partial',
            text: cleaned,
            isFinal: true,
            speechFinal: true,
            endpoint: true,
            durationSec: durationMs / 1000.0,
            sentences: List<SttSentence>.unmodifiable(_sentences),
          ),
        );
      }
    } on _SttHttpFailure catch (e) {
      sw.stop();
      final safeMessage = _hideKey(e.message, apiKey);
      final isFatal = const {
        'credentials',
        'balance',
        'permission',
        'model',
        'consent',
      }.contains(e.code);
      DiagnosticsLog.shared.record(
        DiagCategory.stt,
        'chunk_error',
        durationMs: sw.elapsedMilliseconds,
        fields: {
          'preset': preset.id,
          'code': e.code,
          'status': e.statusCode,
          'fatal': isFatal,
        },
      );
      if (!_events.isClosed) {
        _events.add(
          SttStreamEvent(
            type: isFatal ? 'error' : 'note',
            error: safeMessage,
            failureCode: e.code,
          ),
        );
      }
    } catch (e) {
      sw.stop();
      final safeErr = _hideKey('$e', apiKey);
      DiagnosticsLog.shared.record(
        DiagCategory.stt,
        'chunk_error',
        durationMs: sw.elapsedMilliseconds,
        fields: {'preset': preset.id, 'code': 'network', 'fatal': false},
      );
      if (!_events.isClosed) {
        // Non-fatal single-chunk network glitch: keep session open so next
        // spoken utterance uploads cleanly without 1-30s backoff blackout.
        _events.add(
          SttStreamEvent(type: 'note', error: safeErr, failureCode: 'network'),
        );
      }
    } finally {
      _flushing = false;
      _activeFlush = null;
      final shouldDrain =
          _open &&
          !_disposed &&
          _buffer.isNotEmpty &&
          ((_buffer.length ~/ _bytesPerMs) >= chunkDurationMs ||
              _pendingFinalize);
      if (shouldDrain) {
        _pendingFinalize = false;
        unawaited(_flushChunk(preferQuietCut: chunkDurationMs >= 2000));
      }
    }
  }

  Future<String> _uploadWav(Uint8List wav) async {
    final trimmedKey = apiKey.trim();
    final safePrompt = _clipUtf8Bytes(promptContext.trim(), 800);

    // 1. Google Gemini native generateContent inline audio.
    if (preset.id == 'gemini') {
      final override = endpointOverride.trim();
      final ep = override.isNotEmpty
          ? override
          : 'https://generativelanguage.googleapis.com/v1beta/models/$_resolvedModel:generateContent';
      final uri = Uri.parse(ep);
      final body = jsonEncode({
        'contents': [
          {
            'parts': [
              {
                'inlineData': {
                  'mimeType': 'audio/wav',
                  'data': base64Encode(wav),
                },
              },
              {
                'text': languageHint.isEmpty
                    ? 'Transcribe verbatim without commentary.'
                    : 'Transcribe verbatim in $languageHint without commentary.',
              },
            ],
          },
        ],
      });
      final res = await _client
          .post(
            uri,
            headers: {
              'Content-Type': 'application/json',
              'Accept': 'application/json',
              if (trimmedKey.isNotEmpty) 'x-goog-api-key': trimmedKey,
            },
            body: body,
          )
          .timeout(const Duration(seconds: 15));
      final rawBody = utf8.decode(res.bodyBytes);
      if (res.statusCode < 200 || res.statusCode >= 300) {
        if (res.statusCode ~/ 100 == 4 && _isNoSpeechError(rawBody)) return '';
        throw _classifyHttpFailure(res.statusCode, rawBody, apiKey);
      }
      final j = jsonDecode(rawBody) as Map<String, dynamic>;
      final candidates = j['candidates'];
      if (candidates is List && candidates.isNotEmpty) {
        final content = (candidates.first as Map)['content'];
        final parts = content is Map ? content['parts'] : null;
        if (parts is List) {
          return joinTranscriptSegments(
            parts.whereType<Map>().map((p) => '${p['text'] ?? ''}'),
          );
        }
      }
      return '';
    }

    // 2. Doubao (Volcengine) Flash JSON recognition protocol (Voxt doubao/flash.go).
    if (preset.id == 'doubao') {
      final uri = Uri.parse(_resolvedEndpoint);
      final headers = <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        'X-Api-Resource-Id': 'volc.bigasr.auc_turbo',
        'X-Api-Request-Id':
            'kt-${DateTime.now().microsecondsSinceEpoch}-$_sentMs',
        'X-Api-Sequence': '-1',
      };
      if (trimmedKey.contains(':')) {
        final idx = trimmedKey.indexOf(':');
        headers['X-Api-App-Key'] = trimmedKey.substring(0, idx).trim();
        headers['X-Api-Access-Key'] = trimmedKey.substring(idx + 1).trim();
      } else if (trimmedKey.isNotEmpty) {
        headers['X-Api-Key'] = trimmedKey;
      }
      final dbLang = _doubaoLanguage(languageHint);
      final audioMap = <String, Object?>{
        'format': 'wav',
        'codec': 'raw',
        'rate': sampleRate,
        'bits': 16,
        'channel': 1,
        if (dbLang.isNotEmpty) 'language': dbLang,
        'data': base64Encode(wav),
      };
      final requestMap = <String, Object?>{
        'model_name': 'bigmodel',
        'enable_itn': true,
        'enable_punc': true,
        'enable_ddc': true,
        'show_utterances': true,
      };
      if (safePrompt.isNotEmpty) {
        requestMap['corpus'] = {
          'context': jsonEncode({
            'context_type': 'dialog_ctx',
            'context_data': [
              {'text': safePrompt},
            ],
          }),
        };
      }
      final body = jsonEncode({
        'user': {'uid': 'kototalk'},
        'audio': audioMap,
        'request': requestMap,
      });
      final res = await _client
          .post(uri, headers: headers, body: body)
          .timeout(const Duration(seconds: 15));
      final rawBody = utf8.decode(res.bodyBytes);
      final logId = res.headers['x-tt-logid'] ?? '';
      final apiStatusRaw = res.headers['x-api-status-code'];
      final apiStatus = apiStatusRaw == null ? null : int.tryParse(apiStatusRaw);
      // 20000003 = silence, 45000002 = empty audio (both non-fatal empty result).
      if (apiStatus == 20000003 || apiStatus == 45000002) {
        return '';
      }
      if (apiStatus != null && apiStatus != 20000000) {
        final msg = _hideKey(res.headers['x-api-message'] ?? rawBody, apiKey);
        final suffix = logId.isEmpty ? '' : ' [$logId]';
        if (apiStatus == 45000081) {
          throw _SttHttpFailure(
            'network',
            '豆包识别等待超时$suffix',
            statusCode: res.statusCode,
            retryable: true,
          );
        }
        throw _SttHttpFailure(
          'http',
          '语音识别服务返回状态 $apiStatus$suffix${msg.isEmpty ? '' : '：$msg'}',
          statusCode: res.statusCode,
          retryable: apiStatus >= 50000000,
        );
      }
      if (res.statusCode < 200 || res.statusCode >= 300) {
        if (res.statusCode ~/ 100 == 4 && _isNoSpeechError(rawBody)) return '';
        if (res.statusCode == 403 &&
            rawBody.toLowerCase().contains('not granted')) {
          throw _SttHttpFailure(
            'balance',
            '豆包语音资源未开通或未授权（HTTP 403）',
            statusCode: 403,
            retryable: false,
          );
        }
        throw _classifyHttpFailure(res.statusCode, rawBody, apiKey);
      }
      final j = jsonDecode(rawBody) as Map<String, dynamic>;
      final result = j['result'];
      if (result is Map && result['text'] is String) {
        return result['text'] as String;
      }
      if (result is List && result.isNotEmpty) {
        return joinTranscriptSegments(
          result.whereType<Map>().map((r) => '${r['text'] ?? ''}'),
        );
      }
      final utterances = j['utterances'];
      if (utterances is List && utterances.isNotEmpty) {
        return joinTranscriptSegments(
          utterances.whereType<Map>().map((u) => '${u['text'] ?? ''}'),
        );
      }
      if (j['text'] is String) return j['text'] as String;
      return '';
    }

    // 3. Xiaomi MiMo, Aliyun Bailian & OpenRouter Chat-Audio protocols.
    final useChatAudio =
        preset.transport == SpeechTransport.httpChatAudio ||
        (preset.id == 'aliyun' &&
            _resolvedEndpoint.contains('/chat/completions'));
    if (useChatAudio) {
      var ep = _resolvedEndpoint.trim();
      if (preset.id == 'mimo' && !ep.endsWith('/chat/completions')) {
        ep = '${ep.replaceFirst(RegExp(r'/+$'), '')}/chat/completions';
      }
      final uri = Uri.parse(ep);
      final headers = <String, String>{
        'Content-Type': 'application/json',
        'Accept': 'application/json',
        if (trimmedKey.isNotEmpty) 'Authorization': 'Bearer $trimmedKey',
        if (preset.id == 'openrouter') 'HTTP-Referer': 'https://jingtao.io',
        if (preset.id == 'openrouter') 'X-Title': 'KotoTalk',
      };
      var effectiveModel = _resolvedModel;
      final asrOptions = <String, Object?>{};
      final List<Map<String, Object?>> contentParts;
      if (preset.id == 'mimo') {
        asrOptions['language'] = _mimoLanguage(languageHint);
        contentParts = [
          {
            'type': 'input_audio',
            'input_audio': {
              'data': 'data:audio/wav;base64,${base64Encode(wav)}',
            },
          },
        ];
      } else if (preset.id == 'aliyun') {
        if (effectiveModel.startsWith('fun-asr-realtime') ||
            effectiveModel.startsWith('paraformer-realtime') ||
            effectiveModel.startsWith('qwen3-asr-flash-realtime')) {
          effectiveModel = 'qwen3-asr-flash';
        }
        asrOptions['enable_lid'] = true;
        asrOptions['enable_itn'] = false;
        contentParts = [
          {
            'type': 'input_audio',
            'input_audio': {
              'data': 'data:audio/wav;base64,${base64Encode(wav)}',
            },
          },
        ];
      } else {
        contentParts = [
          {
            'type': 'input_audio',
            'input_audio': {'data': base64Encode(wav), 'format': 'wav'},
          },
          {
            'type': 'text',
            'text': languageHint.isEmpty
                ? 'Transcribe verbatim without commentary.'
                : 'Transcribe verbatim in $languageHint without commentary.',
          },
        ];
      }
      final body = jsonEncode({
        'model': effectiveModel,
        'messages': [
          {'role': 'user', 'content': contentParts},
        ],
        if (asrOptions.isNotEmpty) 'asr_options': asrOptions,
      });
      final res = await _client
          .post(uri, headers: headers, body: body)
          .timeout(const Duration(seconds: 15));
      final rawBody = utf8.decode(res.bodyBytes);
      if (res.statusCode < 200 || res.statusCode >= 300) {
        if (res.statusCode ~/ 100 == 4 && _isNoSpeechError(rawBody)) return '';
        throw _classifyHttpFailure(res.statusCode, rawBody, apiKey);
      }
      final j = jsonDecode(rawBody) as Map<String, dynamic>;
      final choices = j['choices'];
      if (choices is List && choices.isNotEmpty) {
        final msg = (choices.first as Map)['message'];
        if (msg is Map && msg['content'] != null) {
          return '${msg['content']}';
        }
      }
      return '';
    }

    // 4. OpenAI-compatible multipart upload (Voxt openai/openai.go).
    var ep = _resolvedEndpoint.trim();
    if ((preset.id == 'openai' || preset.id == 'custom') &&
        !ep.contains('/audio/')) {
      final parts = ep.split('?');
      final base = parts.first.replaceFirst(RegExp(r'/+$'), '');
      ep = parts.length > 1
          ? '$base/audio/transcriptions?${parts.sublist(1).join('?')}'
          : '$base/audio/transcriptions';
    }
    final uri = Uri.parse(ep);
    final req = http.MultipartRequest('POST', uri);
    if (trimmedKey.isNotEmpty) {
      req.headers['Authorization'] = 'Bearer $trimmedKey';
    }
    req.headers['Accept'] = 'application/json, text/plain';
    if (_resolvedModel.isNotEmpty) {
      req.fields['model'] = _resolvedModel;
    }
    final isZhipuBasic = preset.id == 'zhipu';
    if (!isZhipuBasic) {
      req.fields['response_format'] = 'json';
      final isoLang = _isoLanguage(languageHint);
      if (isoLang.isNotEmpty) {
        req.fields['language'] = isoLang;
      }
    }
    if (safePrompt.isNotEmpty && !_resolvedModel.contains('diarize')) {
      req.fields['prompt'] = safePrompt;
    }
    req.files.add(
      http.MultipartFile.fromBytes('file', wav, filename: 'chunk.wav'),
    );
    final streamed = await _client
        .send(req)
        .timeout(const Duration(seconds: 15));
    final res = await http.Response.fromStream(streamed);
    final rawBody = utf8.decode(res.bodyBytes);
    if (res.statusCode < 200 || res.statusCode >= 300) {
      if (res.statusCode ~/ 100 == 4 && _isNoSpeechError(rawBody)) return '';
      throw _classifyHttpFailure(res.statusCode, rawBody, apiKey);
    }
    final trimmedBody = rawBody.trim();
    if (trimmedBody.isEmpty) return '';
    if (trimmedBody.startsWith('<')) {
      throw const _SttHttpFailure(
        'network',
        '收到非预期的网页响应（可能是代理或门户拦截）',
        statusCode: 200,
        retryable: true,
      );
    }
    if (!trimmedBody.startsWith('{')) return trimmedBody;
    final decoded = jsonDecode(trimmedBody);
    if (decoded is Map<String, dynamic>) {
      // MiniMax reports API errors inside HTTP 200 JSON under base_resp.
      final baseResp = decoded['base_resp'];
      if (baseResp is Map) {
        final code = (baseResp['status_code'] as num?)?.toInt() ?? 0;
        if (code != 0) {
          final msg = _hideKey('${baseResp['status_msg'] ?? ''}', apiKey);
          final mapped = (code == 1004 || code == 2049)
              ? 'credentials'
              : (code == 1008 ? 'balance' : 'http');
          throw _SttHttpFailure(
            mapped,
            '语音识别服务返回错误 $code${msg.isEmpty ? '' : '：$msg'}',
            statusCode: 200,
            retryable: false,
          );
        }
      }
      if (decoded['error'] != null) {
        throw _classifyHttpFailure(500, rawBody, apiKey);
      }
      final text = decoded['text'];
      if (text is String && text.trim().isNotEmpty) return text;
      final segments = decoded['segments'];
      if (segments is List) {
        return joinTranscriptSegments(
          segments.whereType<Map>().map((s) => '${s['text'] ?? ''}'),
        );
      }
      if (text is String) return text;
    }
    return '';
  }

  @override
  Future<SttStreamEvent?> finish({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (!_disposed) {
      final inflight = _activeFlush;
      if (inflight != null) {
        final rem = deadline.difference(DateTime.now());
        if (rem <= Duration.zero) break;
        try {
          await inflight.timeout(rem);
        } catch (_) {}
        continue;
      }
      if (_open && _buffer.isNotEmpty) {
        final rem = deadline.difference(DateTime.now());
        if (rem <= Duration.zero) break;
        try {
          await _flushChunk().timeout(rem);
        } catch (_) {}
        continue;
      }
      break;
    }
    _open = false;
    final ev = SttStreamEvent(
      type: 'done',
      isFinal: true,
      sentences: List<SttSentence>.unmodifiable(_sentences),
    );
    if (!_events.isClosed) _events.add(ev);
    // Flush async broadcast stream microtasks so listeners (and SttLink._runEnd
    // before b.sub?.cancel()) always receive the final chunk event before finish() resolves.
    await Future<void>.delayed(Duration.zero);
    return ev;
  }

  @override
  Future<void> close() async {
    _open = false;
    if (!_events.isClosed) {
      _events.add(const SttStreamEvent(type: 'closed'));
    }
  }

  @override
  Future<void> dispose() async {
    if (_disposed) return;
    _disposed = true;
    _open = false;
    await _events.close();
    _client.close();
  }
}

class _SttHttpFailure implements Exception {
  const _SttHttpFailure(
    this.code,
    this.message, {
    this.statusCode = 0,
    this.retryable = false,
  });
  final String code;
  final String message;
  final int statusCode;
  final bool retryable;
}

const _quotaWords = [
  'quota',
  'arrearage',
  'balance',
  'insufficient',
  'not activated',
  'not open',
  'access denied for model',
  'free tier',
];

const _noSpeechPhrases = [
  'no speech',
  'no valid audio',
  'no valid fragment',
  'speech not detected',
  'no speech detected',
  'no voice detected',
  'speech not found',
];

bool _isNoSpeechError(String body) {
  final low = body.toLowerCase().replaceAll('_', ' ').replaceAll('-', ' ');
  return _noSpeechPhrases.any(low.contains);
}

String _hideKey(String text, String rawKey) {
  final key = rawKey.trim();
  if (key.length < 4) return text;
  var out = text.replaceAll(key, '[key]');
  // Voxt hideClipped: scrub key prefix if a clipped snippet ends mid-key.
  if (out.endsWith('…')) {
    final body = out.substring(0, out.length - 1);
    for (var n = key.length - 1; n >= 4; n--) {
      if (body.endsWith(key.substring(0, n))) {
        out = '${body.substring(0, body.length - n)}[key]…';
        break;
      }
    }
  }
  return out;
}

String _clipUtf8Bytes(String s, int maxBytes) {
  if (s.isEmpty) return '';
  final bytes = utf8.encode(s);
  if (bytes.length <= maxBytes) return s;
  var cut = maxBytes;
  while (cut > 0 && (bytes[cut] & 0xC0) == 0x80) {
    cut--;
  }
  return utf8.decode(bytes.sublist(0, cut));
}

String _doubaoLanguage(String raw) {
  final iso = _isoLanguage(raw);
  return switch (iso) {
    'en' => 'en-US',
    'ja' => 'ja-JP',
    'ko' => 'ko-KR',
    'fr' => 'fr-FR',
    'de' => 'de-DE',
    'es' => 'es-MX',
    'pt' => 'pt-BR',
    'id' => 'id-ID',
    _ => '', // Omit zh/auto so Volcengine runs default mixed Chinese+English model.
  };
}

String _isoLanguage(String raw) {
  var lang = raw.trim().toLowerCase();
  if (lang.isEmpty || lang == 'auto') return '';
  final sep = lang.indexOf(RegExp(r'[-_]'));
  if (sep > 0) lang = lang.substring(0, sep);
  return lang.length == 2 ? lang : '';
}

String _mimoLanguage(String raw) {
  final iso = _isoLanguage(raw);
  return (iso == 'zh' || iso == 'en') ? iso : 'auto';
}

_SttHttpFailure _classifyHttpFailure(int status, String body, String apiKey) {
  final low = body.toLowerCase();
  final safeDetail = _hideKey(body.trim(), apiKey);
  final clipped = safeDetail.length > 200
      ? '${safeDetail.substring(0, 200)}…'
      : safeDetail;
  if (status == 401 || status == 403) {
    final isQuota = _quotaWords.any(low.contains);
    return _SttHttpFailure(
      isQuota ? 'balance' : 'credentials',
      isQuota ? '语音识别服务额度或账户状态异常（HTTP $status）' : '语音识别鉴权失败（HTTP $status）',
      statusCode: status,
      retryable: false,
    );
  }
  if (status == 429) {
    final hardQuota =
        low.contains('insufficient_quota') ||
        low.contains('balance') ||
        low.contains('arrearage');
    return _SttHttpFailure(
      hardQuota ? 'balance' : 'rate_limited',
      hardQuota
          ? '语音识别服务额度不足（HTTP 429）'
          : '语音识别请求过于频繁（HTTP 429）',
      statusCode: status,
      retryable: !hardQuota,
    );
  }
  if (status == 402) {
    return _SttHttpFailure(
      'balance',
      '语音识别服务余额不足（HTTP 402）',
      statusCode: status,
      retryable: false,
    );
  }
  if (status == 408) {
    return _SttHttpFailure(
      'network',
      '语音识别请求超时（HTTP 408）',
      statusCode: status,
      retryable: true,
    );
  }
  if (status == 404) {
    return _SttHttpFailure(
      'model',
      '语音识别地址或模型不存在（HTTP 404）',
      statusCode: status,
      retryable: false,
    );
  }
  if (status >= 500) {
    return _SttHttpFailure(
      'http',
      '语音识别服务暂时异常（HTTP $status）',
      statusCode: status,
      retryable: true,
    );
  }
  return _SttHttpFailure(
    'http',
    '语音识别服务返回 HTTP $status${clipped.isEmpty ? '' : '：$clipped'}',
    statusCode: status,
    retryable: false,
  );
}

/// Tests connectivity and latency for any configured speech provider.
Future<({bool ok, int latencyMs, String message})> testSpeechProvider({
  required SpeechPreset preset,
  required String apiKey,
  String endpointOverride = '',
  String model = '',
  http.Client? client,
}) async {
  final sw = Stopwatch()..start();
  final httpClient = client ?? http.Client();
  final shouldClose = client == null;
  try {
    final trimmedKey = apiKey.trim();
    if (!preset.keyOptional && trimmedKey.isEmpty) {
      return (ok: false, latencyMs: 0, message: '请先填写 API Key');
    }
    final endpoint = endpointOverride.trim().isNotEmpty
        ? endpointOverride.trim()
        : preset.httpEndpoint;
    final uri = Uri.tryParse(endpoint);
    if (uri == null ||
        uri.host.isEmpty ||
        (uri.scheme != 'https' &&
            !(uri.scheme == 'http' &&
                (uri.host == 'localhost' || uri.host == '127.0.0.1')))) {
      return (ok: false, latencyMs: 0, message: '服务地址必须是 https://');
    }

    if (preset.transport == SpeechTransport.wsSoniox) {
      final res = await httpClient
          .get(
            uri,
            headers: {
              if (trimmedKey.isNotEmpty) 'Authorization': 'Bearer $trimmedKey',
            },
          )
          .timeout(const Duration(seconds: 12));
      sw.stop();
      if (res.statusCode == 200) {
        return (
          ok: true,
          latencyMs: sw.elapsedMilliseconds,
          message: '已连接（${sw.elapsedMilliseconds} ms）',
        );
      }
      return (
        ok: false,
        latencyMs: sw.elapsedMilliseconds,
        message: '鉴权失败（HTTP ${res.statusCode}）',
      );
    }

    final silenceWav = encodePcm16Wav(Uint8List(32000)); // 1.0s silence probe
    final session = ChunkedHttpSttSession(
      preset: preset,
      apiKey: trimmedKey,
      model: model,
      endpointOverride: endpoint,
      hasConsent: () => true,
      client: httpClient,
    );
    await session._uploadWav(silenceWav);
    sw.stop();
    return (
      ok: true,
      latencyMs: sw.elapsedMilliseconds,
      message: '已连接（${sw.elapsedMilliseconds} ms）',
    );
  } on _SttHttpFailure catch (e) {
    sw.stop();
    return (ok: false, latencyMs: sw.elapsedMilliseconds, message: e.message);
  } on TimeoutException {
    sw.stop();
    return (ok: false, latencyMs: sw.elapsedMilliseconds, message: '连接超时');
  } on IOException {
    sw.stop();
    return (ok: false, latencyMs: sw.elapsedMilliseconds, message: '连不上语音服务');
  } catch (e) {
    sw.stop();
    return (ok: false, latencyMs: sw.elapsedMilliseconds, message: '测试失败：$e');
  } finally {
    if (shouldClose) httpClient.close();
  }
}
