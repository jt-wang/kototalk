import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:koto_meeting_notes/chatgpt_oauth.dart';

/// Preset ID for official "Sign in with ChatGPT" (Responses API).
const chatgptPresetId = 'chatgpt';

/// One model provider preset aligned with Voxt's 24-provider `llm/presets.json`.
typedef LlmPreset = ({
  String id,
  String label,
  String baseUrl,
  String model,
  String detail,
  Map<String, Object?> extra,
});

/// Extended metadata for presets (keeps `LlmPreset` typedef backward-compatible).
class LlmPresetMeta {
  const LlmPresetMeta({
    this.models = const [],
    this.headers = const {},
    this.keyOptional = false,
    this.apiKind = 'chat',
    this.keyUrl = '',
    this.maxTokensField,
  });

  final List<String> models;
  final Map<String, String> headers;
  final bool keyOptional;

  /// `'chat'` (OpenAI Chat Completions), `'anthropic'` (`/v1/messages`), or
  /// `'responses'` (ChatGPT OAuth Responses API).
  final String apiKind;
  final String keyUrl;
  final String? maxTokensField;
}

const llmPresetMeta = <String, LlmPresetMeta>{
  'deepseek': LlmPresetMeta(
    models: ['deepseek-chat', 'deepseek-flash', 'deepseek-v4-flash', 'deepseek-v4-pro'],
    keyUrl: 'https://platform.deepseek.com/api_keys',
  ),
  'siliconflow': LlmPresetMeta(
    models: ['deepseek-ai/DeepSeek-V3', 'Qwen/Qwen2.5-72B-Instruct'],
    keyUrl: 'https://cloud.siliconflow.cn/account/ak',
  ),
  'qwen_cn': LlmPresetMeta(
    models: ['qwen-plus', 'qwen-plus-latest', 'qwen-max-latest', 'qwen-turbo-latest', 'qwen-flash'],
    keyUrl: 'https://bailian.console.aliyun.com/?tab=model#/api-key',
  ),
  'doubao': LlmPresetMeta(
    models: ['doubao-1-5-pro-32k-250115', 'doubao-seed-2-0-pro-260215', 'doubao-seed-2-0-lite-260215', 'doubao-seed-2-0-mini-260215'],
    keyUrl: 'https://console.volcengine.com/ark/region:ark+cn-beijing/apiKey',
  ),
  'zhipu': LlmPresetMeta(
    models: ['glm-4-plus', 'glm-4.5-air', 'glm-4.7-flash', 'glm-4.7', 'glm-5', 'glm-4-flash'],
    keyUrl: 'https://bigmodel.cn/usercenter/proj-mgmt/apikeys',
  ),
  'moonshot': LlmPresetMeta(
    models: ['moonshot-v1-32k', 'kimi-k2.5', 'kimi-k2-turbo-preview', 'kimi-latest', 'moonshot-v1-8k'],
    keyUrl: 'https://platform.moonshot.cn/console/api-keys',
  ),
  'minimax': LlmPresetMeta(
    models: ['MiniMax-Text-01', 'MiniMax-M2.5', 'MiniMax-M2.5-Lightning', 'MiniMax-M2.1'],
    keyUrl: 'https://platform.minimaxi.com/user-center/basic-information/interface-key',
  ),
  'stepfun': LlmPresetMeta(
    models: ['step-3.5-flash', 'step-3.5-flash-2603'],
    keyUrl: 'https://platform.stepfun.com/interface-key',
  ),
  'mimo': LlmPresetMeta(
    models: ['mimo-v2.5-pro', 'mimo-v2.5'],
    keyUrl: 'https://platform.xiaomimimo.com/',
  ),
  'hunyuan': LlmPresetMeta(
    models: ['hunyuan-turbos-latest', 'hunyuan-lite'],
    keyUrl: 'https://console.cloud.tencent.com/hunyuan/api-key',
  ),
  'qwen': LlmPresetMeta(
    models: ['qwen-plus', 'qwen-max-latest', 'qwen-turbo-latest'],
    keyUrl: 'https://modelstudio.console.alibabacloud.com/',
  ),
  'openai': LlmPresetMeta(
    models: ['gpt-4.1-mini', 'gpt-4.1-nano', 'gpt-4.1', 'gpt-4o-mini', 'gpt-5-mini', 'gpt-5.2'],
    maxTokensField: 'max_completion_tokens',
    keyUrl: 'https://platform.openai.com/api-keys',
  ),
  'anthropic': LlmPresetMeta(
    models: ['claude-haiku-5-5', 'claude-sonnet-5-5', 'claude-opus-5-5', 'claude-fable-5-2'],
    apiKind: 'anthropic',
    keyUrl: 'https://console.anthropic.com/settings/keys',
  ),
  'gemini': LlmPresetMeta(
    models: ['gemini-2.5-flash', 'gemini-2.5-flash-lite', 'gemini-2.5-pro'],
    keyUrl: 'https://aistudio.google.com/apikey',
  ),
  'openrouter': LlmPresetMeta(
    models: ['openai/gpt-4.1-mini', 'google/gemini-2.5-flash', 'deepseek/deepseek-chat-v3.1', 'openrouter/auto'],
    headers: {
      'HTTP-Referer': 'https://github.com/jt-wang/kototalk',
      'X-Title': 'KotoTalk',
    },
    keyUrl: 'https://openrouter.ai/keys',
  ),
  'xai': LlmPresetMeta(
    models: ['grok-4-1-fast-non-reasoning', 'grok-4-1-fast-reasoning', 'grok-4', 'grok-3-mini'],
    keyUrl: 'https://console.x.ai/',
  ),
  'groq': LlmPresetMeta(
    models: ['llama-3.3-70b-versatile', 'qwen/qwen3-32b', 'llama-3.1-8b-instant'],
    keyUrl: 'https://console.groq.com/keys',
  ),
  'mistral': LlmPresetMeta(
    models: ['mistral-small-latest', 'mistral-medium-latest', 'mistral-large-latest'],
    keyUrl: 'https://console.mistral.ai/api-keys',
  ),
  'fireworks': LlmPresetMeta(
    models: ['accounts/fireworks/models/deepseek-v3p1', 'accounts/fireworks/models/llama-v3p3-70b-instruct'],
    keyUrl: 'https://fireworks.ai/account/api-keys',
  ),
  'together': LlmPresetMeta(
    models: ['meta-llama/Llama-3.3-70B-Instruct-Turbo', 'deepseek-ai/DeepSeek-V3'],
    keyUrl: 'https://api.together.ai/settings/api-keys',
  ),
  'ollama': LlmPresetMeta(
    models: ['qwen3', 'qwen2.5', 'llama3.1', 'gemma3', 'mistral'],
    keyOptional: true,
  ),
  'omlx': LlmPresetMeta(
    models: ['Qwen3-Coder-Next-8bit', 'Qwen3.5-122B-A10B-4bit', 'gpt-oss-120b-MXFP4-Q8'],
    keyOptional: true,
  ),
  'lmstudio': LlmPresetMeta(
    keyOptional: true,
  ),
  'custom': LlmPresetMeta(
    keyOptional: true,
  ),
};

/// Full 24-provider model catalog aligned with Voxt `llm/presets.json`
/// (preserving all existing KotoTalk IDs).
const llmPresets = <LlmPreset>[
  (
    id: 'deepseek',
    label: 'DeepSeek',
    baseUrl: 'https://api.deepseek.com',
    model: 'deepseek-chat',
    detail: 'DeepSeek 官方 API（国内直连）',
    extra: <String, Object?>{},
  ),
  (
    id: 'qwen_cn',
    label: '通义千问（国内）',
    baseUrl: 'https://dashscope.aliyuncs.com/compatible-mode/v1',
    model: 'qwen-plus',
    detail: '阿里云百炼国内节点（北京）',
    extra: <String, Object?>{'enable_thinking': false},
  ),
  (
    id: 'doubao',
    label: '豆包（火山方舟）',
    baseUrl: 'https://ark.cn-beijing.volces.com/api/v3',
    model: 'doubao-1-5-pro-32k-250115',
    detail: '字节火山方舟，可填模型名或推理接入点 ID（ep-...）',
    extra: <String, Object?>{},
  ),
  (
    id: 'zhipu',
    label: '智谱 GLM',
    baseUrl: 'https://open.bigmodel.cn/api/paas/v4',
    model: 'glm-4-plus',
    detail: '智谱开放平台（BigModel）',
    extra: <String, Object?>{},
  ),
  (
    id: 'moonshot',
    label: 'Kimi（月之暗面）',
    baseUrl: 'https://api.moonshot.cn/v1',
    model: 'moonshot-v1-32k',
    detail: 'Moonshot AI 开放平台',
    extra: <String, Object?>{},
  ),
  (
    id: 'minimax',
    label: 'MiniMax',
    baseUrl: 'https://api.minimaxi.com/v1',
    model: 'MiniMax-Text-01',
    detail: 'MiniMax 国内开放平台',
    extra: <String, Object?>{},
  ),
  (
    id: 'siliconflow',
    label: '硅基流动',
    baseUrl: 'https://api.siliconflow.cn/v1',
    model: 'Qwen/Qwen2.5-72B-Instruct',
    detail: '聚合 DeepSeek、Qwen、GLM 等模型，可与语音共用 Key',
    extra: <String, Object?>{},
  ),
  (
    id: 'stepfun',
    label: 'StepFun 阶跃星辰',
    baseUrl: 'https://api.stepfun.com/v1',
    model: 'step-3.5-flash',
    detail: '阶跃星辰开放平台',
    extra: <String, Object?>{},
  ),
  (
    id: 'mimo',
    label: '小米 MiMo',
    baseUrl: 'https://api.xiaomimimo.com/v1',
    model: 'mimo-v2.5-pro',
    detail: '小米 MiMo 大模型开放平台',
    extra: <String, Object?>{},
  ),
  (
    id: 'hunyuan',
    label: '腾讯混元',
    baseUrl: 'https://api.hunyuan.cloud.tencent.com/v1',
    model: 'hunyuan-turbos-latest',
    detail: '腾讯云混元 OpenAI 兼容接口',
    extra: <String, Object?>{},
  ),
  (
    id: 'qwen',
    label: '通义千问（国际）',
    baseUrl: 'https://dashscope-intl.aliyuncs.com/compatible-mode/v1',
    model: 'qwen-plus',
    detail: '阿里云国际节点（新加坡）',
    extra: <String, Object?>{},
  ),
  (
    id: 'openai',
    label: 'OpenAI',
    baseUrl: 'https://api.openai.com/v1',
    model: 'gpt-4.1-mini',
    detail: 'OpenAI 官方 API',
    extra: <String, Object?>{},
  ),
  (
    id: 'anthropic',
    label: 'Anthropic Claude',
    baseUrl: 'https://api.anthropic.com/v1',
    model: 'claude-haiku-5-5',
    detail: 'Anthropic Claude 官方 API（/v1/messages）',
    extra: <String, Object?>{},
  ),
  (
    id: 'gemini',
    label: 'Google Gemini',
    baseUrl: 'https://generativelanguage.googleapis.com/v1beta/openai',
    model: 'gemini-2.5-flash',
    detail: 'Google AI Studio OpenAI 兼容接口',
    extra: <String, Object?>{'reasoning_effort': 'none'},
  ),
  (
    id: 'openrouter',
    label: 'OpenRouter',
    baseUrl: 'https://openrouter.ai/api/v1',
    model: 'openai/gpt-4.1-mini',
    detail: '聚合多家海外主流模型',
    extra: <String, Object?>{},
  ),
  (
    id: 'xai',
    label: 'xAI Grok',
    baseUrl: 'https://api.x.ai/v1',
    model: 'grok-4-1-fast-non-reasoning',
    detail: 'xAI 官方 API',
    extra: <String, Object?>{},
  ),
  (
    id: 'groq',
    label: 'Groq',
    baseUrl: 'https://api.groq.com/openai/v1',
    model: 'llama-3.3-70b-versatile',
    detail: '高速低延迟开源模型推理',
    extra: <String, Object?>{},
  ),
  (
    id: 'mistral',
    label: 'Mistral',
    baseUrl: 'https://api.mistral.ai/v1',
    model: 'mistral-small-latest',
    detail: 'Mistral AI 官方 API',
    extra: <String, Object?>{},
  ),
  (
    id: 'fireworks',
    label: 'Fireworks AI',
    baseUrl: 'https://api.fireworks.ai/inference/v1',
    model: 'accounts/fireworks/models/deepseek-v3p1',
    detail: 'Fireworks AI 高速推理接口',
    extra: <String, Object?>{},
  ),
  (
    id: 'together',
    label: 'Together AI',
    baseUrl: 'https://api.together.xyz/v1',
    model: 'meta-llama/Llama-3.3-70B-Instruct-Turbo',
    detail: 'Together AI 开源模型平台',
    extra: <String, Object?>{},
  ),
  (
    id: 'ollama',
    label: 'Ollama（本机或局域网）',
    baseUrl: 'http://localhost:11434/v1',
    model: 'qwen3',
    detail: '免 Key 连接本地或内网 Ollama',
    extra: <String, Object?>{},
  ),
  (
    id: 'omlx',
    label: 'oMLX（本机或局域网）',
    baseUrl: 'http://localhost:8000/v1',
    model: 'Qwen3-Coder-Next-8bit',
    detail: '免 Key 连接局域网 Apple Silicon oMLX 服务',
    extra: <String, Object?>{},
  ),
  (
    id: 'lmstudio',
    label: 'LM Studio（本机或局域网）',
    baseUrl: 'http://localhost:1234/v1',
    model: '',
    detail: '免 Key 连接 LM Studio 本地接口',
    extra: <String, Object?>{},
  ),
  (
    id: 'custom',
    label: '自定义兼容接口',
    baseUrl: '',
    model: '',
    detail: '任意兼容 OpenAI Chat Completions 的地址',
    extra: <String, Object?>{},
  ),
];

/// Resolves an LLM preset by ID (accepts Voxt aliases `dashscope` / `volcengine`).
LlmPreset? llmPresetById(String id) {
  final normalized = switch (id.trim().toLowerCase()) {
    'dashscope' => 'qwen_cn',
    'volcengine' => 'doubao',
    final other => other,
  };
  for (final p in llmPresets) {
    if (p.id == normalized) return p;
  }
  return null;
}

LlmPresetMeta llmMetaFor(String id) {
  final normalized = switch (id.trim().toLowerCase()) {
    'dashscope' => 'qwen_cn',
    'volcengine' => 'doubao',
    final other => other,
  };
  return llmPresetMeta[normalized] ?? const LlmPresetMeta();
}

class LlmException implements Exception {
  const LlmException(this.code, {this.status, this.detail});

  /// missing, insecure, unauthorized, quota, rate_limited, network, timeout,
  /// bad_response, http.
  final String code;
  final int? status;
  final String? detail;
  @override
  String toString() => 'LlmException($code, $status)';
}

typedef ToolCall = ({String id, String name, Map<String, Object?> args});

class LlmReply {
  const LlmReply(this.text, this.calls, this.inputTokens, this.outputTokens);
  final String text;
  final List<ToolCall> calls;
  final int inputTokens, outputTokens;
}

/// One model the agent talks to.
abstract interface class LlmClient {
  String get model;
  Future<LlmReply> chat(
    List<Map<String, Object?>> messages, {
    List<Map<String, Object?>> tools,
    Map<String, Object?>? responseFormat,
  });
  void close();
}

class OpenAiCompatibleClient implements LlmClient {
  OpenAiCompatibleClient({
    required this.baseUrl,
    required this.apiKey,
    required this.model,
    this.extra = const {},
    this.customHeaders = const {},
    this.keyOptional = false,
    this.apiKind = 'chat',
    http.Client? client,
    this.timeout = const Duration(seconds: 30),
  }) : _client = client ?? http.Client();

  final String baseUrl, apiKey;
  @override
  final String model;

  /// Provider-specific request fields, such as DeepSeek's thinking switch.
  final Map<String, Object?> extra;

  /// Optional provider HTTP headers (e.g. OpenRouter attribution).
  final Map<String, String> customHeaders;

  /// True for local runtimes (Ollama / oMLX / LM Studio / custom).
  final bool keyOptional;

  /// `'chat'` (OpenAI Chat Completions) or `'anthropic'` (`/v1/messages`).
  final String apiKind;

  final Duration timeout;
  final http.Client _client;

  /// https only (plain http just for loopback / private LAN local runtimes).
  static Uri endpoint(String baseUrl, {String suffix = '/chat/completions'}) {
    final base = Uri.tryParse(
      baseUrl
          .trim()
          .replaceFirst(RegExp(r'/+$'), '')
          .replaceFirst(RegExp(r'/(chat/completions|messages)$'), ''),
    );
    if (base == null || base.host.isEmpty || base.userInfo.isNotEmpty) {
      throw const LlmException('missing');
    }
    final isLocal =
        base.host == 'localhost' ||
        base.host == '127.0.0.1' ||
        base.host.startsWith('192.168.') ||
        base.host.startsWith('10.') ||
        base.host.endsWith('.local');
    if (base.scheme != 'https' && !(base.scheme == 'http' && isLocal)) {
      throw const LlmException('insecure');
    }
    return Uri.parse('$base$suffix');
  }

  @override
  Future<LlmReply> chat(
    List<Map<String, Object?>> messages, {
    List<Map<String, Object?>> tools = const [],
    Map<String, Object?>? responseFormat,
  }) async {
    if (!keyOptional && apiKey.trim().isEmpty) {
      throw const LlmException('missing');
    }
    if (apiKind == 'anthropic') {
      return _chatAnthropic(messages, tools: tools);
    }
    final target = endpoint(baseUrl);
    final res = await _postChat(
      target,
      messages: messages,
      tools: tools,
      responseFormat: responseFormat,
    );
    // Many domestic OpenAI-compatible gateways reject response_format on
    // certain models while still emitting valid JSON when instructed.
    final finalRes =
        (responseFormat != null && (res.statusCode == 400 || res.statusCode == 422))
        ? await _postChat(
            target,
            messages: messages,
            tools: tools,
            responseFormat: null,
          )
        : res;
    if (finalRes.statusCode != 200) {
      throw LlmException(switch (finalRes.statusCode) {
        401 || 403 => 'unauthorized',
        402 => 'quota',
        404 => 'model',
        429 => 'rate_limited',
        _ => 'http',
      }, status: finalRes.statusCode);
    }
    try {
      final j = jsonDecode(utf8.decode(finalRes.bodyBytes)) as Map<String, dynamic>;
      final msg =
          ((j['choices'] as List).first as Map<String, dynamic>)['message']
              as Map<String, dynamic>;
      final calls = <ToolCall>[
        for (final c in (msg['tool_calls'] as List? ?? const []))
          if (c is Map<String, dynamic> && c['function'] is Map)
            (
              id: '${c['id'] ?? ''}',
              name: '${(c['function'] as Map)['name']}',
              args: _args((c['function'] as Map)['arguments']),
            ),
      ];
      final usage = j['usage'] as Map<String, dynamic>? ?? const {};
      return LlmReply(
        '${msg['content'] ?? ''}',
        calls,
        (usage['prompt_tokens'] as num?)?.toInt() ?? 0,
        (usage['completion_tokens'] as num?)?.toInt() ?? 0,
      );
    } on LlmException {
      rethrow;
    } catch (_) {
      throw const LlmException('bad_response');
    }
  }

  Future<LlmReply> _chatAnthropic(
    List<Map<String, Object?>> messages, {
    required List<Map<String, Object?>> tools,
  }) async {
    final target = endpoint(baseUrl, suffix: '/messages');
    final systemParts = <String>[];
    final converted = <Map<String, Object?>>[];
    for (final m in messages) {
      final role = '${m['role'] ?? 'user'}';
      if (role == 'system') {
        final content = '${m['content'] ?? ''}'.trim();
        if (content.isNotEmpty) systemParts.add(content);
      } else if (role == 'tool') {
        converted.add({
          'role': 'user',
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': '${m['tool_call_id'] ?? ''}',
              'content': '${m['content'] ?? ''}',
            },
          ],
        });
      } else if (role == 'assistant' && m['tool_calls'] is List) {
        final blocks = <Map<String, Object?>>[];
        final text = '${m['content'] ?? ''}';
        if (text.isNotEmpty) blocks.add({'type': 'text', 'text': text});
        for (final tc in (m['tool_calls'] as List).whereType<Map>()) {
          final fn = tc['function'] as Map?;
          if (fn == null) continue;
          blocks.add({
            'type': 'tool_use',
            'id': '${tc['id'] ?? ''}',
            'name': '${fn['name'] ?? ''}',
            'input': _args(fn['arguments']),
          });
        }
        converted.add({'role': 'assistant', 'content': blocks});
      } else {
        converted.add({
          'role': role == 'assistant' ? 'assistant' : 'user',
          'content': '${m['content'] ?? ''}',
        });
      }
    }
    final anthropicTools = <Map<String, Object?>>[
      for (final t in tools)
        if (t['function'] is Map)
          {
            'name': '${(t['function'] as Map)['name']}',
            'description': '${(t['function'] as Map)['description'] ?? ''}',
            'input_schema':
                (t['function'] as Map)['parameters'] ??
                const {'type': 'object', 'properties': {}},
          },
    ];
    final body = <String, Object?>{
      ...extra,
      'model': model,
      'max_tokens': 1024,
      if (systemParts.isNotEmpty) 'system': systemParts.join('\n\n'),
      'messages': converted,
      if (anthropicTools.isNotEmpty) 'tools': anthropicTools,
    };
    final http.Response res;
    try {
      res = await _client
          .post(
            target,
            headers: {
              'x-api-key': apiKey.trim(),
              'anthropic-version': '2023-06-01',
              'Content-Type': 'application/json',
              ...customHeaders,
            },
            body: jsonEncode(body),
          )
          .timeout(timeout);
    } on TimeoutException {
      throw const LlmException('timeout');
    } on IOException catch (e) {
      throw LlmException('network', detail: '$e');
    } on http.ClientException catch (e) {
      throw LlmException('network', detail: e.message);
    }
    if (res.statusCode != 200) {
      throw LlmException(switch (res.statusCode) {
        401 || 403 => 'unauthorized',
        402 => 'quota',
        404 => 'model',
        429 => 'rate_limited',
        _ => 'http',
      }, status: res.statusCode);
    }
    try {
      final j = jsonDecode(utf8.decode(res.bodyBytes)) as Map<String, dynamic>;
      final content = (j['content'] as List? ?? const []).whereType<Map>();
      final textBuf = StringBuffer();
      final calls = <ToolCall>[];
      for (final block in content) {
        if (block['type'] == 'text') {
          textBuf.write('${block['text'] ?? ''}');
        } else if (block['type'] == 'tool_use') {
          final input = block['input'];
          calls.add((
            id: '${block['id'] ?? ''}',
            name: '${block['name'] ?? ''}',
            args: input is Map
                ? Map<String, Object?>.from(input)
                : const <String, Object?>{},
          ));
        }
      }
      final usage = j['usage'] as Map<String, dynamic>? ?? const {};
      return LlmReply(
        textBuf.toString(),
        calls,
        (usage['input_tokens'] as num?)?.toInt() ?? 0,
        (usage['output_tokens'] as num?)?.toInt() ?? 0,
      );
    } catch (_) {
      throw const LlmException('bad_response');
    }
  }

  Future<http.Response> _postChat(
    Uri target, {
    required List<Map<String, Object?>> messages,
    required List<Map<String, Object?>> tools,
    required Map<String, Object?>? responseFormat,
  }) async {
    final body = {
      ...extra,
      'model': model,
      'messages': messages,
      if (tools.isNotEmpty) 'tools': tools,
      'response_format': ?responseFormat,
    };
    try {
      return await _client
          .post(
            target,
            headers: {
              if (apiKey.trim().isNotEmpty)
                'Authorization': 'Bearer ${apiKey.trim()}',
              'Content-Type': 'application/json',
              ...customHeaders,
            },
            body: jsonEncode(body),
          )
          .timeout(timeout);
    } on TimeoutException {
      throw const LlmException('timeout');
    } on LlmException {
      rethrow;
    } on IOException catch (e) {
      throw LlmException('network', detail: '$e');
    } on http.ClientException catch (e) {
      throw LlmException('network', detail: e.message);
    }
  }

  static Map<String, Object?> _args(Object? raw) {
    if (raw is Map<String, Object?>) return raw;
    try {
      final v = jsonDecode('$raw');
      if (v is Map<String, Object?>) return v;
    } catch (_) {}
    return const {};
  }

  @override
  void close() => _client.close();
}

/// Calls the public OpenAI Responses API using "Sign in with ChatGPT" OAuth
/// tokens, automatically refreshing expired tokens via [onTokensRefreshed].
class ChatGptResponsesLlmClient implements LlmClient {
  ChatGptResponsesLlmClient({
    required ChatGptOAuthTokens tokens,
    required String model,
    Future<void> Function(ChatGptOAuthTokens tokens)? onTokensRefreshed,
    Future<void> Function()? onSignedOut,
    ChatGptResponsesClient? apiClient,
  }) : model = normalizeChatGptModel(model),
       _api =
           apiClient ??
           ChatGptResponsesClient(
             tokens: tokens,
             model: normalizeChatGptModel(model),
             onTokensRefreshed: onTokensRefreshed,
             onSignedOut: onSignedOut,
           );

  final ChatGptResponsesClient _api;

  @override
  final String model;

  @override
  Future<LlmReply> chat(
    List<Map<String, Object?>> messages, {
    List<Map<String, Object?>> tools = const [],
    Map<String, Object?>? responseFormat,
  }) async {
    try {
      final reply = await _api.completeChat(
        messages: messages,
        tools: tools,
        jsonMode: responseFormat != null,
      );
      return LlmReply(
        reply.text,
        [
          for (final c in reply.toolCalls)
            (id: c.id, name: c.name, args: c.args),
        ],
        reply.inputTokens,
        reply.outputTokens,
      );
    } on ChatGptOAuthException catch (e) {
      final code = switch (e.code) {
        'unauthorized' || 'signed_out' || 'refresh_failed' || 'missing_account' =>
          'unauthorized',
        'quota' => 'quota',
        'not_eligible' => 'not_eligible',
        'model' => 'model',
        'rate_limited' => 'rate_limited',
        'timeout' => 'timeout',
        'network' => 'network',
        'bad_response' => 'bad_response',
        _ => 'http',
      };
      throw LlmException(code, status: e.statusCode, detail: e.message);
    }
  }

  @override
  void close() {}
}

/// Minimal connection & latency test for any LLM client (Onboarding & Settings).
Future<({bool ok, int latencyMs, String message})> testLlmProvider(
  LlmClient client,
) async {
  final sw = Stopwatch()..start();
  try {
    await client.chat(const [
      {'role': 'user', 'content': 'ping'},
    ]);
    sw.stop();
    return (
      ok: true,
      latencyMs: sw.elapsedMilliseconds,
      message: '已连接（${sw.elapsedMilliseconds} ms）',
    );
  } on LlmException catch (e) {
    sw.stop();
    return (
      ok: false,
      latencyMs: sw.elapsedMilliseconds,
      message: explainLlmError(e.code),
    );
  } catch (e) {
    sw.stop();
    return (ok: false, latencyMs: sw.elapsedMilliseconds, message: '测试失败：$e');
  } finally {
    client.close();
  }
}

/// Failures a retry will not fix: the agent stops until the settings change.
const fatalLlmCodes = {
  'missing',
  'insecure',
  'unauthorized',
  'quota',
  'not_eligible',
  'model',
};

/// What went wrong with the agent's model, for the user.
String explainLlmError(String code) => switch (code) {
  'missing' => '还没填模型的 API Key，或还没有登录 ChatGPT。',
  'insecure' => '模型地址必须是 https。',
  'unauthorized' => '模型鉴权失效，请检查 API Key 或重新登录 ChatGPT。',
  'quota' => '模型账户余额不足。',
  'not_eligible' => '当前 ChatGPT 订阅计划不包含此额度或所在地区暂不支持，请升级订阅或改用 API Key。',
  'model' => '模型服务找不到这个模型名，或地址不对。',
  'rate_limited' => '模型服务限流了，稍后再试。',
  'timeout' => '模型 30 秒没有回应。',
  'network' => '连不上模型服务。',
  _ => '模型服务出错了。',
};
