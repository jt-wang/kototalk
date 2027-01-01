// Adapted from Voxt (https://github.com/sgl-project/sglang-omni),
// Copyright 2026 ActNow and the SGLang-Omni Team, Apache License 2.0.
// Sources:
//   - internal/oauthpkce/{pkce,loopback}.go
//   - internal/codexauth/{siwc,login,session}.go
//   - internal/llm/{plan_errors,openai_http,responses}.go

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'mcp_client.dart' show McpHttpRequest, McpHttpResponse, McpTransport;

/// OpenAI official "Sign in with ChatGPT" (OAuth 2.0 + PKCE + OIDC) constants
/// for open-source / local applications using dynamic client registration.
const chatGptDynamicClientId = 'dynamic_agent_client';
const chatGptAuthorizeUrl = 'https://auth.openai.com/api/accounts/authorize';
const chatGptTokenUrl = 'https://auth.openai.com/api/accounts/oauth/token';
const chatGptCallbackPorts = <int>[1455, 1457];
const chatGptCallbackPath = '/auth/callback';
const chatGptRedirectUri = 'http://127.0.0.1:1455/auth/callback';
const chatGptDefaultAppName = 'KotoTalk';
const chatGptApiResource = 'https://api.openai.com/v1';
const chatGptPlanUsageScope = 'chatgpt.tokens.use.direct';
const chatGptOAuthScope =
    'openid profile email offline_access resource.invoke $chatGptPlanUsageScope';
const chatGptResponsesEndpoint = 'https://api.openai.com/v1/responses';
const _bareInstructions = 'Process the input and return only the final answer.';
const _jwtAuthClaim = 'https://api.openai.com/auth';
const _maxErrorDetailBytes = 300;
final _uuidBareRe = RegExp(
  r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
);
final _oauthCodeRe = RegExp(r'^[a-zA-Z0-9_.-]{1,64}$');

/// ChatGPT (OpenAI) Responses API models matching Voxt `internal/llm/presets.json`.
const chatGptModels = <({String id, String label, String detail})>[
  (id: 'gpt-6.1-sol', label: 'GPT-6.1 Sol', detail: '默认推荐，响应快，适合实时记录与总结'),
  (id: 'gpt-6-astra', label: 'GPT-6 Astra', detail: '均衡理解能力，适合长会议纪要与问答'),
  (id: 'gpt-6.1-terra', label: 'GPT-6.1 Terra', detail: '强推理能力，适合复杂分析'),
  (id: 'gpt-6-luna', label: 'GPT-6 Luna', detail: '轻量快速模型'),
];

const defaultChatGptModel = 'gpt-6.1-sol';

const _legacyChatGptModels = <String>{
  'gpt-4',
  'gpt-4.1',
  'gpt-4.1-mini',
  'gpt-4.1-nano',
  'gpt-4o',
  'gpt-4o-mini',
  'gpt-5-mini',
  'o4-mini',
};

/// Normalizes empty or legacy unsupported ChatGPT OAuth model IDs to [defaultChatGptModel].
String normalizeChatGptModel(String? model) {
  final trimmed = model?.trim() ?? '';
  if (trimmed.isEmpty || _legacyChatGptModels.contains(trimmed.toLowerCase())) {
    return defaultChatGptModel;
  }
  return trimmed;
}

/// Normalizes `ext_agent_host_id` to `urn:uuid:<lowercase-uuid>`.
/// Upgrades legacy bare UUIDs stored by earlier versions automatically.
String normalizeChatGptHostId(String? raw) {
  final trimmed = raw?.trim() ?? '';
  if (trimmed.isEmpty) return '';
  final lower = trimmed.toLowerCase();
  if (lower.startsWith('urn:uuid:')) {
    return lower;
  }
  if (_uuidBareRe.hasMatch(trimmed)) {
    return 'urn:uuid:$lower';
  }
  return trimmed;
}

String _safeOAuthCode(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  return _oauthCodeRe.hasMatch(trimmed) ? trimmed : 'other';
}

bool _constantTimeEquals(String a, String b) {
  final ab = utf8.encode(a);
  final bb = utf8.encode(b);
  var diff = ab.length ^ bb.length;
  final maxLen = ab.length > bb.length ? ab.length : bb.length;
  for (var i = 0; i < maxLen; i++) {
    final x = i < ab.length ? ab[i] : 0;
    final y = i < bb.length ? bb[i] : 0;
    diff |= x ^ y;
  }
  return diff == 0;
}

String _scrubAndClip(String text, Iterable<String> secrets, {int limit = _maxErrorDetailBytes}) {
  var out = text;
  for (final sec in secrets) {
    if (sec.length >= 4) {
      out = out.replaceAll(sec, '[key]');
    }
  }
  if (out.length > limit) {
    return '${out.substring(0, limit)}…';
  }
  return out;
}

String _escapeHtml(String s) => const HtmlEscape().convert(s);

String _callbackPageHtml(String message) => '''<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8" />
  <meta name="viewport" content="width=device-width, initial-scale=1" />
  <title>KotoTalk</title>
  <style>
    body { font-family: -apple-system, BlinkMacSystemFont, sans-serif; display: flex; align-items: center; justify-content: center; min-height: 100vh; margin: 0; background: #f5f5f7; color: #111; }
    p { font-size: 16px; font-weight: 500; padding: 0 24px; text-align: center; }
    @media (prefers-color-scheme: dark) { body { background: #141416; color: #f2f2f4; } }
  </style>
</head>
<body>
  <p>${_escapeHtml(message)}</p>
</body>
</html>''';

/// Stored ChatGPT OAuth session (kept inside system Keystore/Keychain).
class ChatGptOAuthTokens {
  const ChatGptOAuthTokens({
    required this.accessToken,
    required this.refreshToken,
    required this.expiresAtMs,
    required this.accountId,
    this.email = '',
    this.clientId = '',
    this.hostId = '',
    this.scope = '',
  });

  final String accessToken;
  final String refreshToken;
  final int expiresAtMs;
  final String accountId;
  final String email;

  /// Issued OAuth client ID (e.g. `oaiapp_...`) returned during dynamic
  /// registration and reused on subsequent refreshes and sign-ins.
  final String clientId;

  /// Stable opaque local host identifier (`urn:uuid:...` for `ext_agent_host_id`).
  final String hostId;

  /// Space-delimited granted OAuth scopes from the token response.
  final String scope;

  /// True when a real dynamically issued client ID (`oaiapp_...`) is stored.
  bool get hasIssuedClientId {
    final cid = clientId.trim();
    return cid.isNotEmpty && cid != chatGptDynamicClientId;
  }

  /// True when the user granted `chatgpt.tokens.use.direct` for API calls
  /// billed against their ChatGPT plan.
  bool get hasPlanUsageScope {
    if (scope.trim().isEmpty) return false;
    return scope.split(RegExp(r'\s+')).contains(chatGptPlanUsageScope);
  }

  /// Matches Voxt `codexauth.refreshBefore` (60s margin) and treats
  /// `expiresAtMs <= 0` as unknown expiry (kept until the service refuses it).
  bool isExpired({
    DateTime Function()? now,
    Duration leeway = const Duration(seconds: 60),
  }) {
    if (expiresAtMs <= 0) return false;
    final currentMs = (now ?? DateTime.now)().millisecondsSinceEpoch;
    return currentMs + leeway.inMilliseconds >= expiresAtMs;
  }

  Map<String, Object?> toJson() => {
    'accessToken': accessToken,
    'refreshToken': refreshToken,
    'expiresAtMs': expiresAtMs,
    'accountId': accountId,
    'email': email,
    if (clientId.isNotEmpty) 'clientId': clientId,
    if (hostId.isNotEmpty) 'hostId': normalizeChatGptHostId(hostId),
    if (scope.isNotEmpty) 'scope': scope,
  };

  static ChatGptOAuthTokens? fromJson(Object? raw) {
    if (raw is! Map) return null;
    final access = '${raw['accessToken'] ?? ''}'.trim();
    final refresh = '${raw['refreshToken'] ?? ''}'.trim();
    final accountId = '${raw['accountId'] ?? ''}'.trim();
    final expires = (raw['expiresAtMs'] as num?)?.toInt();
    if (access.isEmpty ||
        refresh.isEmpty ||
        accountId.isEmpty ||
        expires == null) {
      return null;
    }
    return ChatGptOAuthTokens(
      accessToken: access,
      refreshToken: refresh,
      expiresAtMs: expires,
      accountId: accountId,
      email: '${raw['email'] ?? ''}'.trim(),
      clientId: '${raw['clientId'] ?? ''}'.trim(),
      hostId: normalizeChatGptHostId('${raw['hostId'] ?? ''}'),
      scope: '${raw['scope'] ?? ''}'.trim(),
    );
  }
}

/// Callback parameters extracted from the OAuth redirect URL or pasted string.
class ChatGptAuthorizationInput {
  const ChatGptAuthorizationInput({
    this.code,
    this.state,
    this.clientId,
    this.scope,
    this.error,
    this.errorDescription,
  });

  final String? code;
  final String? state;
  final String? clientId;
  final String? scope;
  final String? error;
  final String? errorDescription;
}

class ChatGptOAuthException implements Exception {
  const ChatGptOAuthException(this.code, this.message, {this.statusCode});

  /// signed_out, denied, state_mismatch, missing_code, missing_client_id,
  /// missing_plan_scope, token_exchange, refresh_failed, missing_account,
  /// unauthorized, rate_limited, quota, not_eligible, model, network, timeout,
  /// bad_response, http.
  final String code;
  final String message;
  final int? statusCode;

  @override
  String toString() =>
      statusCode == null ? message : '$message（HTTP $statusCode）';
}

/// Pure-Dart SHA-256 (FIPS 180-4) so PKCE S256 needs zero external packages.
Uint8List sha256Bytes(List<int> input) {
  const k = <int>[
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1,
    0x923f82a4, 0xab1c5ed5, 0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3,
    0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174, 0xe49b69c1, 0xefbe4786,
    0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147,
    0x06ca6351, 0x14292967, 0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13,
    0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85, 0xa2bfe8a1, 0xa81a664b,
    0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a,
    0x5b9cca4f, 0x682e6ff3, 0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208,
    0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ];
  var h0 = 0x6a09e667;
  var h1 = 0xbb67ae85;
  var h2 = 0x3c6ef372;
  var h3 = 0xa54ff53a;
  var h4 = 0x510e527f;
  var h5 = 0x9b05688c;
  var h6 = 0x1f83d9ab;
  var h7 = 0x5be0cd19;

  int rotr(int x, int n) =>
      ((x & 0xffffffff) >>> n) | ((x << (32 - n)) & 0xffffffff);
  int add32(int a, int b) => (a + b) & 0xffffffff;

  final bitLen = input.length * 8;
  final padLen = ((input.length + 9 + 63) ~/ 64) * 64;
  final data = Uint8List(padLen);
  data.setRange(0, input.length, input);
  data[input.length] = 0x80;
  final bd = ByteData.sublistView(data);
  bd.setUint32(padLen - 8, (bitLen ~/ 0x100000000) & 0xffffffff, Endian.big);
  bd.setUint32(padLen - 4, bitLen & 0xffffffff, Endian.big);

  final w = Uint32List(64);
  for (var offset = 0; offset < padLen; offset += 64) {
    for (var i = 0; i < 16; i++) {
      w[i] = bd.getUint32(offset + i * 4, Endian.big);
    }
    for (var i = 16; i < 64; i++) {
      final s0 = rotr(w[i - 15], 7) ^ rotr(w[i - 15], 18) ^ (w[i - 15] >>> 3);
      final s1 = rotr(w[i - 2], 17) ^ rotr(w[i - 2], 19) ^ (w[i - 2] >>> 10);
      w[i] = add32(add32(add32(w[i - 16], s0), w[i - 7]), s1);
    }
    var a = h0, b = h1, c = h2, d = h3, e = h4, f = h5, g = h6, h = h7;
    for (var i = 0; i < 64; i++) {
      final s1 = rotr(e, 6) ^ rotr(e, 11) ^ rotr(e, 25);
      final ch = (e & f) ^ ((~e & 0xffffffff) & g);
      final temp1 = add32(add32(add32(add32(h, s1), ch), k[i]), w[i]);
      final s0 = rotr(a, 2) ^ rotr(a, 13) ^ rotr(a, 22);
      final maj = (a & b) ^ (a & c) ^ (b & c);
      final temp2 = add32(s0, maj);
      h = g;
      g = f;
      f = e;
      e = add32(d, temp1);
      d = c;
      c = b;
      b = a;
      a = add32(temp1, temp2);
    }
    h0 = add32(h0, a);
    h1 = add32(h1, b);
    h2 = add32(h2, c);
    h3 = add32(h3, d);
    h4 = add32(h4, e);
    h5 = add32(h5, f);
    h6 = add32(h6, g);
    h7 = add32(h7, h);
  }

  final out = Uint8List(32);
  final outBd = ByteData.sublistView(out);
  outBd.setUint32(0, h0, Endian.big);
  outBd.setUint32(4, h1, Endian.big);
  outBd.setUint32(8, h2, Endian.big);
  outBd.setUint32(12, h3, Endian.big);
  outBd.setUint32(16, h4, Endian.big);
  outBd.setUint32(20, h5, Endian.big);
  outBd.setUint32(24, h6, Endian.big);
  outBd.setUint32(28, h7, Endian.big);
  return out;
}

String _base64UrlNoPad(List<int> bytes) =>
    base64Url.encode(bytes).replaceAll('=', '');

/// Generates an RFC 7636 PKCE verifier and S256 challenge.
({String verifier, String challenge}) generatePkcePair({Random? random}) {
  final rng = random ?? Random.secure();
  final bytes = Uint8List(48);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = rng.nextInt(256);
  }
  final verifier = _base64UrlNoPad(bytes);
  final challenge = _base64UrlNoPad(sha256Bytes(ascii.encode(verifier)));
  return (verifier: verifier, challenge: challenge);
}

String generateOAuthState({Random? random}) {
  final rng = random ?? Random.secure();
  final bytes = Uint8List(24);
  for (var i = 0; i < bytes.length; i++) {
    bytes[i] = rng.nextInt(256);
  }
  return _base64UrlNoPad(bytes);
}

/// Generates a stable RFC 4122 UUID v4 formatted as `urn:uuid:...` for
/// `ext_agent_host_id` (matching Voxt `oauthpkce.NewHostID()`).
String generateChatGptHostId({Random? random}) {
  final rng = random ?? Random.secure();
  final b = Uint8List(16);
  for (var i = 0; i < b.length; i++) {
    b[i] = rng.nextInt(256);
  }
  b[6] = (b[6] & 0x0f) | 0x40;
  b[8] = (b[8] & 0x3f) | 0x80;
  String h(int start, int end) =>
      b.sublist(start, end).map((x) => x.toRadixString(16).padLeft(2, '0')).join();
  return 'urn:uuid:${h(0, 4)}-${h(4, 6)}-${h(6, 8)}-${h(8, 10)}-${h(10, 16)}';
}

/// Builds the official OpenAI "Sign in with ChatGPT" PKCE + OIDC URL
/// matching Voxt `codexauth.Session.AuthorizeSIWCURL`.
///
/// Requirements verified live against `https://auth.openai.com/api/accounts/authorize`:
/// 1. `redirect_uri` uses RFC 8252 loopback IP literal `http://127.0.0.1:<port>/auth/callback`.
/// 2. `ext_agent_host_id` carries the `urn:uuid:` prefix.
/// 3. Initial dynamic registration (`dynamic_agent_client`) includes `agent_name_hint`;
///    re-auth with an issued `oaiapp_...` client ID omits `agent_name_hint`.
({
  String verifier,
  String state,
  String nonce,
  String clientId,
  String hostId,
  String redirectUri,
  Uri url,
})
createChatGptAuthorizationFlow({
  String? clientId,
  required String hostId,
  String redirectUri = chatGptRedirectUri,
  String appName = chatGptDefaultAppName,
  bool promptLogin = false,
  String? verifier,
  String? challenge,
  String? state,
  String? nonce,
  Random? random,
}) {
  final generatedPkce = (verifier == null || challenge == null)
      ? generatePkcePair(random: random)
      : null;
  final effectiveVerifier = verifier ?? generatedPkce!.verifier;
  final effectiveChallenge = challenge ?? generatedPkce!.challenge;
  final effectiveState = state ?? generateOAuthState(random: random);
  final effectiveNonce = nonce ?? generateOAuthState(random: random);
  final trimmedClientId = clientId?.trim() ?? '';
  final isInitial =
      trimmedClientId.isEmpty || trimmedClientId == chatGptDynamicClientId;
  final effectiveClientId = isInitial
      ? chatGptDynamicClientId
      : trimmedClientId;
  final effectiveHostId = normalizeChatGptHostId(hostId);
  final effectiveAppName = appName.trim().isEmpty
      ? chatGptDefaultAppName
      : appName.trim();
  final effectiveRedirect = redirectUri.trim().isEmpty
      ? chatGptRedirectUri
      : redirectUri.trim();

  final url = Uri.parse(chatGptAuthorizeUrl).replace(
    queryParameters: {
      'response_type': 'code',
      'client_id': effectiveClientId,
      'redirect_uri': effectiveRedirect,
      'scope': chatGptOAuthScope,
      'resource': chatGptApiResource,
      'code_challenge': effectiveChallenge,
      'code_challenge_method': 'S256',
      'state': effectiveState,
      if (effectiveNonce.isNotEmpty) 'nonce': effectiveNonce,
      if (effectiveHostId.isNotEmpty) 'ext_agent_host_id': effectiveHostId,
      if (isInitial) 'agent_name_hint': effectiveAppName,
      if (promptLogin) 'prompt': 'login',
    },
  );
  return (
    verifier: effectiveVerifier,
    state: effectiveState,
    nonce: effectiveNonce,
    clientId: effectiveClientId,
    hostId: effectiveHostId,
    redirectUri: effectiveRedirect,
    url: url,
  );
}

/// Parses a pasted redirect URL (including path-embedded state like
/// `/auth/callback/<state>?code=...`), raw query string, `code#state`, or bare
/// authorization code (ported from Voxt `oauthpkce.ParseCallbackInput`).
///
/// When [expectedState] is supplied, validates state, OAuth errors, and empty
/// code and throws [ChatGptOAuthException].
ChatGptAuthorizationInput parseChatGptAuthorizationInput(
  String input, {
  String? expectedState,
}) {
  final value = input.trim();
  if (value.isEmpty) {
    if (expectedState != null) {
      throw const ChatGptOAuthException(
        'missing_code',
        '没有识别到授权码，请粘贴浏览器地址栏里的完整回调链接',
      );
    }
    return const ChatGptAuthorizationInput();
  }

  String? code;
  String? state;
  String? clientId;
  String? scope;
  String? error;
  String? errorDescription;

  if (value.contains('://')) {
    final parsed = Uri.tryParse(value);
    if (parsed != null) {
      final q = parsed.queryParameters;
      code = q['code']?.trim();
      state = q['state']?.trim();
      clientId = q['client_id']?.trim();
      scope = q['scope']?.trim();
      error = q['error']?.trim();
      errorDescription = q['error_description']?.trim();
      if ((state == null || state.isEmpty) &&
          parsed.path.contains('/auth/callback/')) {
        final idx = parsed.path.indexOf('/auth/callback/');
        var tail = parsed.path.substring(idx + '/auth/callback/'.length);
        tail = tail.replaceAll(RegExp(r'^/+|/+$'), '');
        if (tail.isNotEmpty && !tail.contains('/')) {
          state = tail;
        }
      }
    }
  } else if (value.contains('code=') || value.contains('error=')) {
    final q = Uri.splitQueryString(
      value.startsWith('?') ? value.substring(1) : value,
    );
    code = q['code']?.trim();
    state = q['state']?.trim();
    clientId = q['client_id']?.trim();
    scope = q['scope']?.trim();
    error = q['error']?.trim();
    errorDescription = q['error_description']?.trim();
  } else if (value.contains('#')) {
    final idx = value.indexOf('#');
    code = value.substring(0, idx).trim();
    state = value.substring(idx + 1).trim();
  } else {
    code = value;
  }

  final res = ChatGptAuthorizationInput(
    code: (code != null && code.isEmpty) ? null : code,
    state: (state != null && state.isEmpty) ? null : state,
    clientId: (clientId != null && clientId.isEmpty) ? null : clientId,
    scope: (scope != null && scope.isEmpty) ? null : scope,
    error: (error != null && error.isEmpty) ? null : error,
    errorDescription: (errorDescription != null && errorDescription.isEmpty)
        ? null
        : errorDescription,
  );

  if (expectedState != null) {
    if (res.error != null || res.errorDescription != null) {
      final safeCode = _safeOAuthCode(res.error ?? '');
      throw ChatGptOAuthException(
        'denied',
        safeCode.isEmpty ? 'ChatGPT 登录已取消' : 'ChatGPT 授权被拒绝（$safeCode）',
      );
    }
    if (res.code == null || res.code!.isEmpty) {
      throw const ChatGptOAuthException(
        'missing_code',
        '没有识别到授权码，请粘贴浏览器地址栏里的完整回调链接',
      );
    }
    if (expectedState.isNotEmpty &&
        res.state != null &&
        res.state!.isNotEmpty &&
        !_constantTimeEquals(res.state!, expectedState)) {
      throw const ChatGptOAuthException(
        'state_mismatch',
        '回调链接的 state 不匹配，请重新登录再粘贴最新的回调链接',
      );
    }
  }
  return res;
}

/// Decodes a JWT payload (second dot-separated segment) without verification.
Map<String, Object?>? decodeJwtPayload(String token) {
  try {
    final parts = token.split('.');
    if (parts.length != 3) return null;
    final normalized = base64Url.normalize(parts[1]);
    final decoded = utf8.decode(base64Url.decode(normalized));
    final json = jsonDecode(decoded);
    return json is Map ? Map<String, Object?>.from(json) : null;
  } catch (_) {
    return null;
  }
}

/// Extracts `chatgpt_account_id` or OIDC `sub` from OpenAI JWT claims.
String? extractChatGptAccountId(String accessToken, {String? idToken}) {
  for (final token in [?idToken, accessToken]) {
    final payload = decodeJwtPayload(token);
    final auth = payload?[_jwtAuthClaim];
    if (auth is Map) {
      final id = '${auth['chatgpt_account_id'] ?? ''}'.trim();
      if (id.isNotEmpty) return id;
    }
    final sub = '${payload?['sub'] ?? ''}'.trim();
    if (sub.isNotEmpty) return sub;
  }
  return null;
}

/// Extracts optional user email from `id_token` or `access_token` JWT claims.
String extractChatGptEmail(String? idToken, String accessToken) {
  for (final token in [?idToken, accessToken]) {
    final payload = decodeJwtPayload(token);
    if (payload == null) continue;
    final direct = '${payload['email'] ?? ''}'.trim();
    if (direct.isNotEmpty) return direct;
    final profile = payload['https://api.openai.com/profile'];
    if (profile is Map) {
      final email = '${profile['email'] ?? ''}'.trim();
      if (email.isNotEmpty) return email;
    }
  }
  return '';
}

int _extractExpiresAtMs(
  String accessToken,
  int? expiresInSeconds,
  DateTime now,
) {
  final payload = decodeJwtPayload(accessToken);
  final exp = (payload?['exp'] as num?)?.toInt();
  if (exp != null && exp > 0) {
    return exp * 1000;
  }
  if (expiresInSeconds != null && expiresInSeconds > 0) {
    return now.millisecondsSinceEpoch + expiresInSeconds * 1000;
  }
  return 0;
}

/// RFC 8252 loopback OAuth callback listener on `127.0.0.1`
/// (ported from Voxt `oauthpkce.StartLoopback`).
class ChatGptOAuthCallbackServer {
  ChatGptOAuthCallbackServer._(
    this._server,
    this._completer, {
    required this.bound,
    required this.redirectUri,
    required this.port,
  });

  final HttpServer? _server;
  final Completer<ChatGptAuthorizationInput?> _completer;
  final bool bound;
  final String redirectUri;
  final int? port;

  Future<ChatGptAuthorizationInput?> get callbackFuture => _completer.future;

  Future<void> close() async {
    if (!_completer.isCompleted) _completer.complete(null);
    try {
      await _server?.close(force: true);
    } catch (_) {}
  }

  static Future<ChatGptOAuthCallbackServer> start({
    required String expectedState,
    List<int> ports = chatGptCallbackPorts,
    String path = chatGptCallbackPath,
    bool stateInPath = false,
    bool allowEphemeralFallback = true,
    String successMessage = 'Signed in to KotoTalk. You can close this tab and return to the app.',
    String failureMessage = 'Invalid sign-in state. Please try again.',
  }) async {
    var basePath = path.trim();
    if (basePath.isEmpty) basePath = chatGptCallbackPath;
    if (!basePath.startsWith('/')) basePath = '/$basePath';
    basePath = basePath.replaceAll(RegExp(r'/+$'), '');
    if (basePath.isEmpty) basePath = chatGptCallbackPath;

    final callbackPath = (stateInPath && expectedState.isNotEmpty)
        ? '$basePath/$expectedState'
        : basePath;

    HttpServer? server;
    for (final candidate in ports) {
      try {
        server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          candidate,
          shared: false,
        );
        break;
      } on SocketException {
        continue;
      }
    }
    if (server == null && allowEphemeralFallback) {
      try {
        server = await HttpServer.bind(
          InternetAddress.loopbackIPv4,
          0,
          shared: false,
        );
      } on SocketException {
        server = null;
      }
    }

    final completer = Completer<ChatGptAuthorizationInput?>();
    if (server == null) {
      return ChatGptOAuthCallbackServer._(
        null,
        completer,
        bound: false,
        redirectUri: 'http://127.0.0.1:${ports.isNotEmpty ? ports.first : 1455}$callbackPath',
        port: null,
      );
    }

    final boundPort = server.port;
    final redirectUri = 'http://127.0.0.1:$boundPort$callbackPath';
    var claimed = false;

    unawaited(
      server.forEach((HttpRequest req) async {
        try {
          if (stateInPath) {
            if (!_constantTimeEquals(req.uri.path, callbackPath)) {
              req.response
                ..statusCode = HttpStatus.notFound
                ..write('Not found');
              await req.response.close();
              return;
            }
          } else if (req.uri.path != callbackPath) {
            req.response
              ..statusCode = HttpStatus.notFound
              ..write('Not found');
            await req.response.close();
            return;
          }

          final q = req.uri.queryParameters;
          var gotState = (q['state'] ?? '').trim();
          if (!stateInPath && expectedState.isNotEmpty) {
            if (!_constantTimeEquals(gotState, expectedState)) {
              req.response
                ..statusCode = HttpStatus.badRequest
                ..headers.contentType = ContentType('text', 'html', charset: 'utf-8')
                ..write(_callbackPageHtml(failureMessage));
              await req.response.close();
              return;
            }
          } else if (stateInPath && expectedState.isNotEmpty) {
            gotState = expectedState;
          }

          if (claimed) {
            req.response
              ..statusCode = HttpStatus.badRequest
              ..headers.contentType = ContentType('text', 'html', charset: 'utf-8')
              ..write(_callbackPageHtml(failureMessage));
            await req.response.close();
            return;
          }
          claimed = true;

          final code = (q['code'] ?? '').trim();
          final clientId = (q['client_id'] ?? '').trim();
          final scope = (q['scope'] ?? '').trim();
          final error = (q['error'] ?? '').trim();
          final errorDescription = (q['error_description'] ?? '').trim();

          final result = ChatGptAuthorizationInput(
            code: code.isEmpty ? null : code,
            state: gotState.isEmpty ? null : gotState,
            clientId: clientId.isEmpty ? null : clientId,
            scope: scope.isEmpty ? null : scope,
            error: error.isEmpty ? null : error,
            errorDescription: errorDescription.isEmpty ? null : errorDescription,
          );

          if (error.isNotEmpty) {
            req.response
              ..statusCode = HttpStatus.badRequest
              ..headers.contentType = ContentType('text', 'html', charset: 'utf-8')
              ..write(_callbackPageHtml('Sign-in was cancelled. You can close this page.'));
            await req.response.close();
            if (!completer.isCompleted) completer.complete(result);
            return;
          }
          if (code.isEmpty) {
            req.response
              ..statusCode = HttpStatus.badRequest
              ..headers.contentType = ContentType('text', 'html', charset: 'utf-8')
              ..write(_callbackPageHtml('Missing authorization code.'));
            await req.response.close();
            if (!completer.isCompleted) completer.complete(result);
            return;
          }
          req.response
            ..statusCode = HttpStatus.ok
            ..headers.contentType = ContentType('text', 'html', charset: 'utf-8')
            ..write(_callbackPageHtml(successMessage));
          await req.response.close();
          if (!completer.isCompleted) completer.complete(result);
        } catch (_) {
          try {
            req.response.statusCode = HttpStatus.internalServerError;
            await req.response.close();
          } catch (_) {}
        }
      }),
    );

    return ChatGptOAuthCallbackServer._(
      server,
      completer,
      bound: true,
      redirectUri: redirectUri,
      port: boundPort,
    );
  }
}

/// Handles OAuth code exchange and refresh against `auth.openai.com`
/// (ported from Voxt `internal/codexauth/{siwc,login}.go`).
/// Never includes raw response bodies, tokens, codes, or verifiers in errors.
class ChatGptOAuthClient {
  ChatGptOAuthClient({
    McpTransport? transport,
    DateTime Function()? now,
    this.timeout = const Duration(seconds: 20),
  }) : _transport = transport ?? _defaultTransport,
       _now = now ?? DateTime.now;

  final McpTransport _transport;
  final DateTime Function() _now;
  final Duration timeout;

  Future<ChatGptOAuthTokens> exchangeAuthorizationCode({
    required String code,
    required String verifier,
    required String hostId,
    String? clientId,
    String redirectUri = chatGptRedirectUri,
  }) async {
    final trimmed = code.trim();
    if (trimmed.isEmpty) {
      throw const ChatGptOAuthException('missing_code', '缺少授权码');
    }
    final cid = clientId?.trim() ?? '';
    if (cid.isEmpty || cid == chatGptDynamicClientId) {
      throw const ChatGptOAuthException(
        'missing_client_id',
        '缺少 OpenAI 动态签发的 client_id，请重新登录',
      );
    }
    return _tokenRequest(
      {
        'grant_type': 'authorization_code',
        'code': trimmed,
        'redirect_uri': redirectUri.trim().isEmpty
            ? chatGptRedirectUri
            : redirectUri.trim(),
        'client_id': cid,
        'code_verifier': verifier,
        'resource': chatGptApiResource,
      },
      isRefresh: false,
      requestedClientId: cid,
      hostId: normalizeChatGptHostId(hostId),
    );
  }

  Future<ChatGptOAuthTokens> refreshAccessToken({
    required String refreshToken,
    required String clientId,
    required String hostId,
    ChatGptOAuthTokens? previous,
  }) async {
    final trimmed = refreshToken.trim();
    final cid = clientId.trim();
    if (trimmed.isEmpty || cid.isEmpty || cid == chatGptDynamicClientId) {
      throw const ChatGptOAuthException(
        'signed_out',
        '登录凭证已失效，请重新登录 ChatGPT',
      );
    }
    return _tokenRequest(
      {
        'grant_type': 'refresh_token',
        'client_id': cid,
        'refresh_token': trimmed,
        'resource': chatGptApiResource,
      },
      isRefresh: true,
      requestedClientId: cid,
      hostId: normalizeChatGptHostId(hostId),
      previous: previous,
    );
  }

  String _extractErrorCode(String body) {
    try {
      final decoded = jsonDecode(body);
      if (decoded is Map) {
        final err = decoded['error'];
        if (err is String) return _safeOAuthCode(err);
        if (err is Map && err['code'] is String) {
          return _safeOAuthCode(err['code'] as String);
        }
      }
    } catch (_) {}
    return '';
  }

  Future<ChatGptOAuthTokens> _tokenRequest(
    Map<String, String> form, {
    required bool isRefresh,
    required String requestedClientId,
    required String hostId,
    ChatGptOAuthTokens? previous,
  }) async {
    final encodedBody = form.entries
        .map(
          (e) =>
              '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
        )
        .join('&');
    final McpHttpResponse res;
    try {
      res = await _transport(
        McpHttpRequest(
          method: 'POST',
          uri: Uri.parse(chatGptTokenUrl),
          headers: const {
            'Content-Type': 'application/x-www-form-urlencoded',
            'Accept': 'application/json',
          },
          body: encodedBody,
        ),
        timeout,
      );
    } on TimeoutException {
      throw const ChatGptOAuthException('timeout', '连接 OpenAI 登录服务超时');
    } on IOException {
      throw const ChatGptOAuthException('network', '连不上 OpenAI 登录服务');
    } catch (_) {
      throw const ChatGptOAuthException('network', '连不上 OpenAI 登录服务');
    }
    if (res.statusCode < 200 || res.statusCode >= 300) {
      final oauthCode = _extractErrorCode(res.body);
      final suffix = oauthCode.isEmpty ? '' : '（$oauthCode）';
      if (isRefresh) {
        if (res.statusCode == 400 || res.statusCode == 401) {
          throw ChatGptOAuthException(
            'signed_out',
            'ChatGPT 登录已过期$suffix，请重新登录',
            statusCode: res.statusCode,
          );
        }
        throw ChatGptOAuthException(
          'network',
          'ChatGPT 凭证刷新失败$suffix，稍后重试',
          statusCode: res.statusCode,
        );
      }
      throw ChatGptOAuthException(
        'token_exchange',
        'ChatGPT 授权换取凭证失败$suffix',
        statusCode: res.statusCode,
      );
    }
    try {
      final json = jsonDecode(res.body) as Map<String, dynamic>;
      final access = '${json['access_token'] ?? ''}'.trim();
      final refresh =
          '${json['refresh_token'] ?? form['refresh_token'] ?? previous?.refreshToken ?? ''}'
              .trim();
      if (access.isEmpty || refresh.isEmpty) {
        throw ChatGptOAuthException(
          isRefresh ? 'network' : 'token_exchange',
          'OpenAI 返回的登录凭证不完整',
          statusCode: res.statusCode,
        );
      }
      final expiresIn = (json['expires_in'] as num?)?.toInt();
      final idToken = json['id_token'] as String?;
      final extractedAccountId = extractChatGptAccountId(
        access,
        idToken: idToken,
      );
      final accountId = (extractedAccountId != null && extractedAccountId.isNotEmpty)
          ? extractedAccountId
          : (previous?.accountId ?? '');
      if (accountId.isEmpty) {
        throw const ChatGptOAuthException(
          'missing_account',
          '无法从 ChatGPT 凭证中解析账号 ID，请确认账号已开通 ChatGPT',
        );
      }
      final extractedEmail = extractChatGptEmail(idToken, access);
      final email = extractedEmail.isNotEmpty
          ? extractedEmail
          : (previous?.email ?? '');
      final issuedClientId = '${json['client_id'] ?? ''}'.trim();
      final effectiveClientId =
          (issuedClientId.isNotEmpty && issuedClientId != chatGptDynamicClientId)
          ? issuedClientId
          : requestedClientId;
      final scopeRaw = '${json['scope'] ?? ''}'.trim();
      final scope = scopeRaw.isNotEmpty ? scopeRaw : (previous?.scope ?? '');
      return ChatGptOAuthTokens(
        accessToken: access,
        refreshToken: refresh,
        expiresAtMs: _extractExpiresAtMs(access, expiresIn, _now()),
        accountId: accountId,
        email: email,
        clientId: effectiveClientId,
        hostId: hostId.isNotEmpty ? hostId : (previous?.hostId ?? ''),
        scope: scope,
      );
    } on ChatGptOAuthException {
      rethrow;
    } catch (_) {
      throw ChatGptOAuthException(
        isRefresh ? 'network' : 'token_exchange',
        '无法解析 OpenAI 返回的登录数据',
      );
    }
  }
}

/// Parsed response from the official OpenAI Responses API.
typedef ChatGptToolCall = ({
  String id,
  String name,
  Map<String, Object?> args,
});

class ChatGptResponsesReply {
  const ChatGptResponsesReply({
    required this.text,
    this.toolCalls = const [],
    this.inputTokens = 0,
    this.outputTokens = 0,
  });

  final String text;
  final List<ChatGptToolCall> toolCalls;
  final int inputTokens;
  final int outputTokens;
}

/// Calls the public `https://api.openai.com/v1/responses` endpoint using
/// "Sign in with ChatGPT" OAuth tokens, with coalesced single-flight token
/// refresh, Voxt plan-error classification, and secret scrubbing.
class ChatGptResponsesClient {
  ChatGptResponsesClient({
    required ChatGptOAuthTokens tokens,
    String model = defaultChatGptModel,
    this.endpoint = chatGptResponsesEndpoint,
    this.timeout = const Duration(seconds: 60),
    this.onTokensRefreshed,
    this.onSignedOut,
    McpTransport? transport,
    ChatGptOAuthClient? oauth,
    DateTime Function()? now,
  }) : model = normalizeChatGptModel(model),
       _currentTokens = tokens,
       _transport = transport ?? _defaultTransport,
       _oauth = oauth ?? ChatGptOAuthClient(transport: transport, now: now),
       _now = now ?? DateTime.now {
    _rememberSecret(tokens.accessToken);
  }

  ChatGptOAuthTokens _currentTokens;
  final String model;
  final String endpoint;
  final Duration timeout;
  final Future<void> Function(ChatGptOAuthTokens tokens)? onTokensRefreshed;
  final Future<void> Function()? onSignedOut;
  final McpTransport _transport;
  final ChatGptOAuthClient _oauth;
  final DateTime Function() _now;

  Future<ChatGptOAuthTokens>? _refreshInFlight;
  bool _signedOut = false;
  final List<String> _seenSecrets = <String>[];

  ChatGptOAuthTokens get tokens => _currentTokens;

  void _rememberSecret(String token) {
    if (token.length >= 4 && !_seenSecrets.contains(token)) {
      _seenSecrets.add(token);
    }
  }

  Future<ChatGptOAuthTokens> ensureFreshTokens({
    bool force = false,
    String? staleAccessToken,
  }) async {
    if (_signedOut || !_currentTokens.hasIssuedClientId) {
      _signedOut = true;
      throw const ChatGptOAuthException(
        'signed_out',
        'ChatGPT 登录已失效，请重新登录',
      );
    }
    final staleMatchesCurrent =
        staleAccessToken != null &&
        staleAccessToken.isNotEmpty &&
        staleAccessToken == _currentTokens.accessToken;
    if (!force &&
        !staleMatchesCurrent &&
        !_currentTokens.isExpired(now: _now)) {
      return _currentTokens;
    }
    final existing = _refreshInFlight;
    if (existing != null) return existing;

    final future = _performRefresh();
    _refreshInFlight = future;
    try {
      return await future;
    } finally {
      if (identical(_refreshInFlight, future)) {
        _refreshInFlight = null;
      }
    }
  }

  Future<ChatGptOAuthTokens> _performRefresh() async {
    try {
      final refreshed = await _oauth.refreshAccessToken(
        refreshToken: _currentTokens.refreshToken,
        clientId: _currentTokens.clientId,
        hostId: _currentTokens.hostId,
        previous: _currentTokens,
      );
      _currentTokens = refreshed;
      _rememberSecret(refreshed.accessToken);
      await onTokensRefreshed?.call(refreshed);
      return refreshed;
    } on ChatGptOAuthException catch (e) {
      if (e.code == 'signed_out') {
        _signedOut = true;
        await onSignedOut?.call();
      }
      rethrow;
    }
  }

  /// Sends Chat Completions-shaped messages + optional tools to the OpenAI
  /// Responses API and collects text + tool calls.
  Future<ChatGptResponsesReply> completeChat({
    required List<Map<String, Object?>> messages,
    List<Map<String, Object?>> tools = const [],
    bool jsonMode = false,
  }) async {
    if (!_currentTokens.hasIssuedClientId) {
      _signedOut = true;
      throw const ChatGptOAuthException(
        'signed_out',
        'ChatGPT 登录已失效，请重新登录',
      );
    }
    if (_currentTokens.scope.isNotEmpty && !_currentTokens.hasPlanUsageScope) {
      throw const ChatGptOAuthException(
        'missing_plan_scope',
        '当前登录未授权使用 ChatGPT 订阅额度（缺少 $chatGptPlanUsageScope），请重新登录并勾选授权，或改用 API Key。',
      );
    }
    var active = await ensureFreshTokens();
    final body = buildResponsesRequestBody(
      model: model,
      messages: messages,
      tools: tools,
      jsonMode: jsonMode,
    );
    var res = await _postResponses(active, body);
    if (res.statusCode == 401) {
      active = await ensureFreshTokens(
        force: true,
        staleAccessToken: active.accessToken,
      );
      res = await _postResponses(active, body);
    }
    if (res.statusCode == 200) {
      return parseResponsesPayload(res.body, secrets: _seenSecrets);
    }

    final detail = _extractErrorDetail(res.body);
    final code = _classifyPlanError(res.statusCode, detail);
    final scrubbed = _scrubAndClip(detail, _seenSecrets);
    throw ChatGptOAuthException(
      code,
      scrubbed.isNotEmpty ? scrubbed : _defaultErrorMessage(code),
      statusCode: res.statusCode,
    );
  }

  Future<McpHttpResponse> _postResponses(
    ChatGptOAuthTokens active,
    Map<String, Object?> body,
  ) async {
    _rememberSecret(active.accessToken);
    try {
      return await _transport(
        McpHttpRequest(
          method: 'POST',
          uri: Uri.parse(endpoint),
          headers: {
            'Authorization': 'Bearer ${active.accessToken}',
            'Accept': 'text/event-stream, application/json',
            'Content-Type': 'application/json',
          },
          body: jsonEncode(body),
        ),
        timeout,
      );
    } on TimeoutException {
      throw const ChatGptOAuthException('timeout', 'ChatGPT 模型响应超时');
    } on IOException catch (e) {
      throw ChatGptOAuthException(
        'network',
        '连不上 OpenAI 服务：${_scrubAndClip('$e', _seenSecrets)}',
      );
    } catch (e) {
      throw ChatGptOAuthException(
        'network',
        '连不上 OpenAI 服务：${_scrubAndClip('$e', _seenSecrets)}',
      );
    }
  }
}

String _classifyPlanError(int status, String detail) {
  final lower = detail.toLowerCase();
  if (status == 401) return 'unauthorized';
  if (lower.contains('usage_limit_reached') ||
      lower.contains('insufficient_quota') ||
      lower.contains('subscription_sharing_usage_limit_exceeded') ||
      status == 402) {
    return 'quota';
  }
  if (lower.contains('usage_not_included') ||
      lower.contains('subscription_sharing_user_not_eligible') ||
      lower.contains('unsupported_country_region_territory') ||
      status == 403) {
    return 'not_eligible';
  }
  if ((status == 400 || status == 404) &&
      (lower.contains('model_not_found') ||
          lower.contains('unsupported model') ||
          lower.contains('model'))) {
    return 'model';
  }
  if (status == 404) return 'model';
  if (status == 429) return 'rate_limited';
  return 'http';
}

String _defaultErrorMessage(String code) => switch (code) {
  'unauthorized' || 'signed_out' => 'ChatGPT 登录已失效，请重新登录',
  'quota' => 'ChatGPT 订阅额度已用尽',
  'not_eligible' => '当前 ChatGPT 订阅计划不包含此额度或所在地区暂不支持，请升级订阅或改用 API Key。',
  'model' => '当前账号不可用此模型',
  'rate_limited' => 'OpenAI 请求限流，稍后再试',
  _ => 'OpenAI 服务出错',
};

String _extractErrorDetail(String body) {
  try {
    final json = jsonDecode(body);
    if (json is Map) {
      final err = json['error'];
      if (err is Map) {
        final parts = <String>[
          for (final k in const ['type', 'code', 'message'])
            if (err[k] is String && (err[k] as String).trim().isNotEmpty)
              (err[k] as String).trim(),
        ];
        if (parts.isNotEmpty) return parts.join(': ');
      } else if (err is String && err.trim().isNotEmpty) {
        return err.trim();
      }
      final detail = json['detail'];
      if (detail is String && detail.trim().isNotEmpty) return detail.trim();
    }
  } catch (_) {}
  return body.trim();
}

/// Converts OpenAI Chat Completions messages & tools into a Responses API body.
Map<String, Object?> buildResponsesRequestBody({
  required String model,
  required List<Map<String, Object?>> messages,
  List<Map<String, Object?>> tools = const [],
  bool jsonMode = false,
}) {
  final instructionsParts = <String>[];
  final input = <Map<String, Object?>>[];

  for (final msg in messages) {
    final role = '${msg['role'] ?? ''}';
    final content = '${msg['content'] ?? ''}';
    if (role == 'system' || role == 'developer') {
      if (content.trim().isNotEmpty) instructionsParts.add(content.trim());
    } else if (role == 'user') {
      input.add({
        'type': 'message',
        'role': 'user',
        'content': [
          {'type': 'input_text', 'text': content},
        ],
      });
    } else if (role == 'assistant') {
      if (content.isNotEmpty) {
        input.add({
          'type': 'message',
          'role': 'assistant',
          'content': [
            {'type': 'output_text', 'text': content},
          ],
        });
      }
      final rawCalls = msg['tool_calls'];
      if (rawCalls is List) {
        for (final raw in rawCalls.whereType<Map>()) {
          final fn = raw['function'] is Map ? raw['function'] as Map : const {};
          final name = '${fn['name'] ?? ''}'.trim();
          if (name.isEmpty) continue;
          final callId = '${raw['id'] ?? ''}'.trim();
          final argsRaw = fn['arguments'];
          final argsStr = argsRaw is String ? argsRaw : jsonEncode(argsRaw ?? {});
          input.add({
            'type': 'function_call',
            'call_id': callId.isEmpty ? 'call_${input.length}' : callId,
            'name': name,
            'arguments': argsStr,
          });
        }
      }
    } else if (role == 'tool') {
      input.add({
        'type': 'function_call_output',
        'call_id': '${msg['tool_call_id'] ?? ''}',
        'output': content,
      });
    }
  }

  if (jsonMode) {
    instructionsParts.add(
      'Reply with a single JSON value only: no prose, no Markdown fences.',
    );
  }

  final serializedTools = <Map<String, Object?>>[];
  for (final tool in tools) {
    if (tool['type'] == 'function' && tool['function'] is Map) {
      final fn = tool['function'] as Map;
      serializedTools.add({
        'type': 'function',
        'name': '${fn['name'] ?? ''}',
        if (fn['description'] != null) 'description': '${fn['description']}',
        'parameters':
            fn['parameters'] ?? const {'type': 'object', 'properties': {}},
      });
    } else if (tool['name'] != null) {
      serializedTools.add(tool);
    }
  }

  return {
    'model': normalizeChatGptModel(model),
    'store': false,
    'stream': true,
    'instructions': instructionsParts.isEmpty
        ? _bareInstructions
        : instructionsParts.join('\n\n'),
    'input': input,
    if (serializedTools.isNotEmpty) ...{
      'tool_choice': 'auto',
      'parallel_tool_calls': true,
      'tools': serializedTools,
    },
  };
}

/// Parses an OpenAI Responses API SSE payload (or non-streaming JSON fallback).
ChatGptResponsesReply parseResponsesPayload(
  String raw, {
  Iterable<String> secrets = const [],
}) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) {
    throw const ChatGptOAuthException('bad_response', 'OpenAI 返回了空内容');
  }
  if (trimmed.startsWith('{')) {
    return _parseSingleResponseJson(trimmed);
  }

  final textBuf = StringBuffer();
  String? finalOutputText;
  final callsById =
      <String, ({String callId, String name, StringBuffer args})>{};
  final callOrder = <String>[];
  var inputTokens = 0;
  var outputTokens = 0;

  void recordUsage(Object? u) {
    if (u is! Map) return;
    inputTokens = (u['input_tokens'] as num?)?.toInt() ?? inputTokens;
    outputTokens = (u['output_tokens'] as num?)?.toInt() ?? outputTokens;
  }

  void handleEvent(String? eventName, String data) {
    if (data.isEmpty || data == '[DONE]') return;
    final Object? decoded;
    try {
      decoded = jsonDecode(data);
    } catch (_) {
      return;
    }
    if (decoded is! Map) return;
    final kind = eventName != null && eventName.isNotEmpty
        ? eventName
        : '${decoded['type'] ?? ''}';
    switch (kind) {
      case 'response.output_text.delta':
        final delta = decoded['delta'];
        if (delta is String) textBuf.write(delta);
      case 'response.output_text.done':
        final t = decoded['text'];
        if (t is String && t.isNotEmpty && textBuf.isEmpty) {
          finalOutputText = t;
        }
      case 'response.output_item.added':
      case 'response.output_item.done':
        final item = decoded['item'];
        if (item is Map && item['type'] == 'function_call') {
          final itemId = '${item['id'] ?? item['call_id'] ?? ''}'.trim();
          final callId = '${item['call_id'] ?? item['id'] ?? ''}'.trim();
          final name = '${item['name'] ?? ''}'.trim();
          final key = itemId.isNotEmpty ? itemId : callId;
          if (key.isNotEmpty && name.isNotEmpty) {
            final entry = callsById.putIfAbsent(key, () {
              callOrder.add(key);
              return (
                callId: callId.isNotEmpty ? callId : key,
                name: name,
                args: StringBuffer(),
              );
            });
            final doneArgs = item['arguments'];
            if (kind == 'response.output_item.done' &&
                doneArgs is String &&
                doneArgs.isNotEmpty &&
                entry.args.isEmpty) {
              entry.args.write(doneArgs);
            }
          }
        }
      case 'response.function_call_arguments.delta':
        final key = '${decoded['item_id'] ?? decoded['call_id'] ?? ''}'.trim();
        final delta = decoded['delta'];
        if (key.isNotEmpty && delta is String) {
          callsById[key]?.args.write(delta);
        }
      case 'response.function_call_arguments.done':
        final key = '${decoded['item_id'] ?? decoded['call_id'] ?? ''}'.trim();
        final args = decoded['arguments'];
        if (key.isNotEmpty && args is String) {
          final entry = callsById[key];
          if (entry != null) {
            entry.args
              ..clear()
              ..write(args);
          }
        }
      case 'response.completed':
        final resp = decoded['response'];
        if (resp is Map) {
          recordUsage(resp['usage']);
          final output = resp['output'];
          if (output is List) {
            for (final item in output.whereType<Map>()) {
              if (item['type'] == 'message' &&
                  textBuf.isEmpty &&
                  finalOutputText == null) {
                final content = item['content'];
                if (content is List) {
                  for (final part in content.whereType<Map>()) {
                    final t = part['text'];
                    if (t is String && t.isNotEmpty) textBuf.write(t);
                  }
                }
              } else if (item['type'] == 'function_call') {
                final itemId = '${item['id'] ?? item['call_id'] ?? ''}'.trim();
                final callId = '${item['call_id'] ?? item['id'] ?? ''}'.trim();
                final name = '${item['name'] ?? ''}'.trim();
                final key = itemId.isNotEmpty ? itemId : callId;
                if (key.isNotEmpty &&
                    name.isNotEmpty &&
                    !callsById.containsKey(key)) {
                  callOrder.add(key);
                  callsById[key] = (
                    callId: callId.isNotEmpty ? callId : key,
                    name: name,
                    args: StringBuffer('${item['arguments'] ?? ''}'),
                  );
                }
              }
            }
          }
        }
      case 'response.failed' || 'response.error' || 'error':
        final err =
            decoded['error'] ??
            (decoded['response'] is Map
                ? (decoded['response'] as Map)['error']
                : null) ??
            decoded;
        final parts = <String>[];
        if (err is Map) {
          for (final k in const ['type', 'code', 'message']) {
            final v = err[k];
            if (v is String && v.trim().isNotEmpty) parts.add(v.trim());
          }
        } else if (err is String && err.trim().isNotEmpty) {
          parts.add(err.trim());
        }
        final detail = parts.join(': ');
        final code = _classifyPlanError(500, detail);
        final scrubbed = _scrubAndClip(detail, secrets);
        throw ChatGptOAuthException(
          code,
          scrubbed.isNotEmpty ? scrubbed : _defaultErrorMessage(code),
        );
    }
  }

  String? currentEvent;
  final dataLines = <String>[];
  void flush() {
    if (dataLines.isEmpty) return;
    handleEvent(currentEvent, dataLines.join('\n').trim());
    currentEvent = null;
    dataLines.clear();
  }

  for (final line in const LineSplitter().convert(raw)) {
    if (line.trim().isEmpty) {
      flush();
    } else if (line.startsWith('event:')) {
      currentEvent = line.substring(6).trim();
    } else if (line.startsWith('data:')) {
      dataLines.add(line.substring(5).trimLeft());
    }
  }
  flush();

  final calls = <ChatGptToolCall>[
    for (final key in callOrder)
      if (callsById[key] case final c?)
        (id: c.callId, name: c.name, args: _parseArgs(c.args.toString())),
  ];
  final text = textBuf.isNotEmpty
      ? textBuf.toString()
      : (finalOutputText ?? '');
  return ChatGptResponsesReply(
    text: text,
    toolCalls: calls,
    inputTokens: inputTokens,
    outputTokens: outputTokens,
  );
}

ChatGptResponsesReply _parseSingleResponseJson(String raw) {
  try {
    final map = jsonDecode(raw) as Map<String, dynamic>;
    final usage = map['usage'] as Map<String, dynamic>? ?? const {};
    final textBuf = StringBuffer();
    final calls = <ChatGptToolCall>[];
    if (map['output_text'] is String) {
      textBuf.write(map['output_text'] as String);
    }
    final output = map['output'];
    if (output is List) {
      for (final item in output.whereType<Map>()) {
        if (item['type'] == 'message' && textBuf.isEmpty) {
          for (final part
              in (item['content'] as List? ?? const []).whereType<Map>()) {
            if (part['text'] is String) textBuf.write(part['text'] as String);
          }
        } else if (item['type'] == 'function_call') {
          final name = '${item['name'] ?? ''}'.trim();
          if (name.isNotEmpty) {
            calls.add((
              id: '${item['call_id'] ?? item['id'] ?? ''}',
              name: name,
              args: _parseArgs('${item['arguments'] ?? ''}'),
            ));
          }
        }
      }
    }
    return ChatGptResponsesReply(
      text: textBuf.toString(),
      toolCalls: calls,
      inputTokens: (usage['input_tokens'] as num?)?.toInt() ?? 0,
      outputTokens: (usage['output_tokens'] as num?)?.toInt() ?? 0,
    );
  } catch (_) {
    throw const ChatGptOAuthException('bad_response', '无法解析 OpenAI 响应');
  }
}

Map<String, Object?> _parseArgs(String raw) {
  if (raw.trim().isEmpty) return const {};
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map) return Map<String, Object?>.from(decoded);
  } catch (_) {}
  return const {};
}

Future<McpHttpResponse> _defaultTransport(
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
