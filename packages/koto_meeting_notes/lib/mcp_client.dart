import 'dart:async';
import 'dart:convert';
import 'dart:io';

/// HTTP request passed to [McpTransport] (pure Dart, zero external deps).
class McpHttpRequest {
  const McpHttpRequest({
    required this.method,
    required this.uri,
    required this.headers,
    this.body = '',
  });
  final String method;
  final Uri uri;
  final Map<String, String> headers;
  final String body;
}

/// HTTP response returned by [McpTransport].
class McpHttpResponse {
  const McpHttpResponse({
    required this.statusCode,
    required this.headers,
    required this.body,
  });
  final int statusCode;
  final Map<String, String> headers;
  final String body;
}

typedef McpTransport =
    Future<McpHttpResponse> Function(McpHttpRequest request, Duration timeout);

/// One configured external MCP server (Streamable HTTP transport).
/// Optional Bearer token is stored separately in Keystore/Keychain under
/// [McpServerConfig.tokenKey].
class McpServerConfig {
  const McpServerConfig({
    required this.id,
    required this.name,
    required this.url,
    this.defaultTool = '',
    this.enabled = true,
    this.hasToken = false,
  });

  final String id;
  final String name;
  final String url;
  final String defaultTool;
  final bool enabled;
  final bool hasToken;

  String get tokenKey => 'mcp_token_$id';

  String get displayName =>
      name.trim().isNotEmpty ? name.trim() : (Uri.tryParse(url)?.host ?? url);

  McpServerConfig copyWith({
    String? id,
    String? name,
    String? url,
    String? defaultTool,
    bool? enabled,
    bool? hasToken,
  }) => McpServerConfig(
    id: id ?? this.id,
    name: name ?? this.name,
    url: url ?? this.url,
    defaultTool: defaultTool ?? this.defaultTool,
    enabled: enabled ?? this.enabled,
    hasToken: hasToken ?? this.hasToken,
  );

  Map<String, Object?> toJson() => {
    'id': id,
    'name': name,
    'url': url,
    'defaultTool': defaultTool,
    'enabled': enabled,
    'hasToken': hasToken,
  };

  static McpServerConfig? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final id = '${raw['id'] ?? ''}'.trim();
    final url = '${raw['url'] ?? ''}'.trim();
    if (id.isEmpty || url.isEmpty) return null;
    return McpServerConfig(
      id: id,
      name: '${raw['name'] ?? ''}'.trim(),
      url: url,
      defaultTool: '${raw['defaultTool'] ?? ''}'.trim(),
      enabled: raw['enabled'] != false,
      hasToken: raw['hasToken'] == true,
    );
  }
}

/// One tool exposed by an MCP server via `tools/list`.
class McpTool {
  const McpTool({
    required this.name,
    this.description = '',
    this.inputSchema = const {},
  });

  final String name;
  final String description;
  final Map<String, Object?> inputSchema;

  static McpTool? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final name = '${raw['name'] ?? ''}'.trim();
    if (name.isEmpty) return null;
    final schema = raw['inputSchema'];
    return McpTool(
      name: name,
      description: '${raw['description'] ?? ''}'.trim(),
      inputSchema: schema is Map
          ? Map<String, Object?>.from(schema)
          : const {},
    );
  }
}

/// Result of calling an MCP tool via `tools/call`.
class McpCallResult {
  const McpCallResult({
    required this.isError,
    required this.text,
    this.raw = const {},
  });

  final bool isError;
  final String text;
  final Map<String, Object?> raw;
}

class McpException implements Exception {
  const McpException(this.code, this.message, {this.statusCode});

  /// invalid_url, insecure_url, unauthorized, network, timeout, http, rpc,
  /// bad_response.
  final String code;
  final String message;
  final int? statusCode;

  @override
  String toString() =>
      statusCode == null ? message : '$message（HTTP $statusCode）';
}

/// Validates and normalizes an MCP Streamable HTTP endpoint URL.
/// Allows https everywhere and http only on localhost / 127.0.0.1.
Uri validateMcpUrl(String rawUrl) {
  final uri = Uri.tryParse(rawUrl.trim());
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) {
    throw const McpException('invalid_url', 'MCP 服务地址格式不对');
  }
  final local =
      uri.scheme == 'http' &&
      (uri.host == 'localhost' || uri.host == '127.0.0.1');
  if (uri.scheme != 'https' && !local) {
    throw const McpException(
      'insecure_url',
      'MCP 服务地址必须使用 https://（本机调试可用 http://127.0.0.1）',
    );
  }
  return uri;
}

/// Real MCP Streamable HTTP client (JSON-RPC 2.0 over HTTP + SSE responses).
class McpHttpClient {
  McpHttpClient({
    required String url,
    this.bearerToken,
    this.clientName = 'koto-app',
    this.clientVersion = '1.0.0',
    this.timeout = const Duration(seconds: 25),
    McpTransport? transport,
  }) : uri = validateMcpUrl(url),
       _transport = transport ?? _defaultTransport;

  final Uri uri;
  final String? bearerToken;
  final String clientName;
  final String clientVersion;
  final Duration timeout;
  final McpTransport _transport;

  String? _sessionId;
  bool _initialized = false;
  int _nextId = 1;

  String? get sessionId => _sessionId;
  bool get initialized => _initialized;

  /// Performs MCP `initialize` + `notifications/initialized` handshake.
  Future<Map<String, Object?>> initialize() async {
    final result = await _rpc('initialize', {
      'protocolVersion': '2025-03-26',
      'capabilities': const <String, Object?>{},
      'clientInfo': {'name': clientName, 'version': clientVersion},
    });
    _initialized = true;
    try {
      await _notify('notifications/initialized', const {});
    } catch (_) {
      // Some servers return 202/204 or ignore initialized notifications.
    }
    return result;
  }

  /// Lists tools available on the MCP server. Auto-initializes if needed.
  Future<List<McpTool>> listTools() async {
    if (!_initialized) await initialize();
    final result = await _rpc('tools/list', const {});
    final raw = result['tools'];
    if (raw is! List) return const [];
    return [for (final item in raw) ?McpTool.fromJson(item)];
  }

  /// Calls one tool on the MCP server. Auto-initializes if needed.
  Future<McpCallResult> callTool(
    String name,
    Map<String, Object?> arguments,
  ) async {
    if (!_initialized) await initialize();
    final result = await _rpc('tools/call', {
      'name': name,
      'arguments': arguments,
    });
    final isError = result['isError'] == true;
    final parts = <String>[];
    final content = result['content'];
    if (content is List) {
      for (final item in content) {
        if (item is Map && item['text'] is String) {
          final text = (item['text'] as String).trim();
          if (text.isNotEmpty) parts.add(text);
        }
      }
    }
    if (parts.isEmpty && result['structuredContent'] != null) {
      parts.add(jsonEncode(result['structuredContent']));
    }
    return McpCallResult(
      isError: isError,
      text: parts.isEmpty ? (isError ? '工具执行失败' : '已推送到 MCP') : parts.join('\n'),
      raw: result,
    );
  }

  Map<String, String> _headers() {
    final headers = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'application/json, text/event-stream',
      'MCP-Protocol-Version': '2025-03-26',
    };
    final token = bearerToken?.trim() ?? '';
    if (token.isNotEmpty) {
      headers['Authorization'] = 'Bearer $token';
    }
    if (_sessionId case final sid? when sid.isNotEmpty) {
      headers['Mcp-Session-Id'] = sid;
    }
    return headers;
  }

  Future<void> _notify(String method, Map<String, Object?> params) async {
    final req = McpHttpRequest(
      method: 'POST',
      uri: uri,
      headers: _headers(),
      body: jsonEncode({'jsonrpc': '2.0', 'method': method, 'params': params}),
    );
    final res = await _send(req);
    _captureSession(res.headers);
  }

  Future<Map<String, Object?>> _rpc(
    String method,
    Map<String, Object?> params,
  ) async {
    final id = _nextId++;
    final req = McpHttpRequest(
      method: 'POST',
      uri: uri,
      headers: _headers(),
      body: jsonEncode({
        'jsonrpc': '2.0',
        'id': id,
        'method': method,
        'params': params,
      }),
    );
    final res = await _send(req);
    _captureSession(res.headers);
    if (res.statusCode == 401 || res.statusCode == 403) {
      throw McpException(
        'unauthorized',
        'MCP 服务拒绝了认证，请检查 Bearer Token',
        statusCode: res.statusCode,
      );
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      throw McpException(
        'http',
        'MCP 服务返回错误',
        statusCode: res.statusCode,
      );
    }
    final payload = _extractJsonRpcMessage(res.body, res.headers, id);
    if (payload['error'] case final Map err) {
      final msg = '${err['message'] ?? 'MCP 调用失败'}'.trim();
      throw McpException('rpc', msg.isEmpty ? 'MCP 调用失败' : msg);
    }
    final result = payload['result'];
    if (result is Map) return Map<String, Object?>.from(result);
    return const {};
  }

  void _captureSession(Map<String, String> headers) {
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'mcp-session-id' &&
          entry.value.trim().isNotEmpty) {
        _sessionId = entry.value.trim();
        break;
      }
    }
  }

  Future<McpHttpResponse> _send(McpHttpRequest req) async {
    try {
      return await _transport(req, timeout);
    } on TimeoutException {
      throw const McpException('timeout', '连接 MCP 服务超时');
    } on McpException {
      rethrow;
    } on IOException catch (e) {
      throw McpException('network', '连不上 MCP 服务：$e');
    } catch (e) {
      throw McpException('network', '连不上 MCP 服务：$e');
    }
  }

  static Map<String, Object?> _extractJsonRpcMessage(
    String body,
    Map<String, String> headers,
    int expectedId,
  ) {
    final trimmed = body.trim();
    if (trimmed.isEmpty) {
      throw const McpException('bad_response', 'MCP 服务返回了空响应');
    }
    var contentType = '';
    for (final entry in headers.entries) {
      if (entry.key.toLowerCase() == 'content-type') {
        contentType = entry.value.toLowerCase();
        break;
      }
    }
    if (contentType.contains('text/event-stream') ||
        trimmed.startsWith('event:') ||
        trimmed.startsWith('data:')) {
      final parsed = _parseSseJsonRpc(trimmed, expectedId);
      if (parsed != null) return parsed;
      throw const McpException('bad_response', '无法解析 MCP SSE 响应');
    }
    try {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map) return Map<String, Object?>.from(decoded);
      if (decoded is List) {
        for (final item in decoded) {
          if (item is Map && item['id'] == expectedId) {
            return Map<String, Object?>.from(item);
          }
        }
        for (final item in decoded) {
          if (item is Map) return Map<String, Object?>.from(item);
        }
      }
    } on FormatException {
      // Fall through.
    }
    throw const McpException('bad_response', '无法解析 MCP 响应格式');
  }

  static Map<String, Object?>? _parseSseJsonRpc(String raw, int expectedId) {
    Map<String, Object?>? fallback;
    final dataLines = <String>[];

    Map<String, Object?>? flush() {
      if (dataLines.isEmpty) return null;
      final data = dataLines.join('\n').trim();
      dataLines.clear();
      if (data.isEmpty || data == '[DONE]') return null;
      try {
        final decoded = jsonDecode(data);
        if (decoded is Map) {
          final map = Map<String, Object?>.from(decoded);
          if (map['id'] == expectedId) return map;
          if (map.containsKey('result') || map.containsKey('error')) {
            fallback = map;
          }
        }
      } catch (_) {}
      return null;
    }

    for (final line in const LineSplitter().convert(raw)) {
      if (line.trim().isEmpty) {
        final hit = flush();
        if (hit != null) return hit;
      } else if (line.startsWith('data:')) {
        dataLines.add(line.substring(5).trimLeft());
      }
    }
    return flush() ?? fallback;
  }

  static Future<McpHttpResponse> _defaultTransport(
    McpHttpRequest req,
    Duration timeout,
  ) async {
    final client = HttpClient()..connectionTimeout = timeout;
    try {
      final httpReq = await client.openUrl(req.method, req.uri).timeout(timeout);
      httpReq.followRedirects = false;
      req.headers.forEach(httpReq.headers.set);
      if (req.body.isNotEmpty) {
        final bytes = utf8.encode(req.body);
        httpReq.headers.contentLength = bytes.length;
        httpReq.add(bytes);
      }
      final res = await httpReq.close().timeout(timeout);
      final responseBody = await utf8.decoder.bind(res).join().timeout(timeout);
      final headers = <String, String>{};
      res.headers.forEach((name, values) {
        if (values.isNotEmpty) headers[name] = values.join(', ');
      });
      return McpHttpResponse(
        statusCode: res.statusCode,
        headers: headers,
        body: responseBody,
      );
    } finally {
      client.close(force: true);
    }
  }
}

/// Maps a meeting payload onto an MCP tool's JSON Schema properties cleanly.
Map<String, Object?> buildMcpMeetingArguments(
  McpTool? tool, {
  required String title,
  required String summary,
  required String markdown,
  required String date,
  List<String> actionItems = const [],
}) {
  final defaults = <String, Object?>{
    'title': title,
    'date': date,
    'summary': summary,
    'action_items': actionItems,
    'markdown': markdown,
  };
  final propsRaw = tool?.inputSchema['properties'];
  if (propsRaw is! Map || propsRaw.isEmpty) return defaults;

  final props = Map<String, Object?>.from(propsRaw);
  final requiredSet = <String>{
    for (final item in (tool?.inputSchema['required'] as List? ?? const []))
      if (item is String) item,
  };
  final args = <String, Object?>{};

  for (final entry in props.entries) {
    final key = entry.key;
    final lower = key.toLowerCase();
    final spec = entry.value is Map ? entry.value as Map : const {};
    final type = '${spec['type'] ?? ''}';

    if (const {'title', 'name', 'subject', 'heading', 'topic'}.contains(lower)) {
      args[key] = title;
    } else if (const {
      'markdown',
      'content',
      'body',
      'text',
      'document',
      'note',
      'notes',
      'transcript',
      'message',
      'input',
    }.contains(lower)) {
      args[key] = markdown;
    } else if (const {'summary', 'minutes', 'digest', 'overview'}.contains(lower)) {
      args[key] = summary.isNotEmpty ? summary : markdown;
    } else if (const {'date', 'created_at', 'started_at', 'timestamp'}.contains(lower)) {
      args[key] = date;
    } else if (const {'action_items', 'actions', 'todos', 'tasks'}.contains(lower)) {
      args[key] = type == 'string' ? actionItems.join('\n') : actionItems;
    } else if (requiredSet.contains(key)) {
      if (type == 'array') {
        args[key] = actionItems;
      } else if (type == 'object') {
        args[key] = defaults;
      } else if (type == 'boolean') {
        args[key] = true;
      } else if (type == 'number' || type == 'integer') {
        args[key] = 0;
      } else {
        args[key] = markdown;
      }
    }
  }
  return args.isEmpty ? defaults : args;
}
