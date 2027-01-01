// Tests adapted from Voxt (https://github.com/sgl-project/sglang-omni),
// Copyright 2026 ActNow and the SGLang-Omni Team, Apache License 2.0.
// Sources:
//   - internal/oauthpkce/oauthpkce_test.go
//   - internal/codexauth/siwc_test.go & codexauth_test.go
//   - internal/llm/plan_errors_test.go

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:koto_meeting_notes/chatgpt_oauth.dart';
import 'package:koto_meeting_notes/mcp_client.dart';
import 'package:test/test.dart';

// Made-up tokens only: no test ever sees a real credential.
const _fakeRefresh = 'rt-FAKE-refresh-0001';
const _fakeRefresh2 = 'rt-FAKE-refresh-0002';
const _fakeAccess = 'at-FAKE-access-token-0001';

String _fakeJwt(Map<String, Object?> payload) {
  String b64(Object? o) =>
      base64Url.encode(utf8.encode(jsonEncode(o))).replaceAll('=', '');
  return '${b64({'alg': 'none'})}.${b64(payload)}.sig';
}

String _accessJwt(DateTime expiresAt) =>
    _fakeJwt({'exp': expiresAt.millisecondsSinceEpoch ~/ 1000});

String _idJwt({String email = 'user@example.com', String accountId = 'acct-1'}) =>
    _fakeJwt({
      'email': email,
      'https://api.openai.com/auth': {'chatgpt_account_id': accountId},
    });

Future<({int status, String body})> _httpGet(String url) async {
  final client = HttpClient();
  try {
    final req = await client.getUrl(Uri.parse(url));
    final res = await req.close();
    final body = await utf8.decoder.bind(res).join();
    return (status: res.statusCode, body: body);
  } finally {
    client.close(force: true);
  }
}

void main() {
  group('PKCE & Host ID (oauthpkce)', () {
    test('generatePkcePair derives RFC 7636 S256 unpadded base64url challenge', () {
      final pair = generatePkcePair(random: Random(42));
      expect(pair.verifier, isNotEmpty);
      expect(pair.challenge, isNotEmpty);
      final expected = base64Url
          .encode(sha256Bytes(ascii.encode(pair.verifier)))
          .replaceAll('=', '');
      expect(pair.challenge, expected);
      expect(pair.verifier + pair.challenge, isNot(matches(r'[+/=]')));
    });

    test('generateChatGptHostId produces unique urn:uuid v4 strings and normalizes legacy bare UUIDs', () {
      final id1 = generateChatGptHostId(random: Random(1));
      final id2 = generateChatGptHostId(random: Random(2));
      expect(id1, startsWith('urn:uuid:'));
      expect(id1.length, 'urn:uuid:11111111-2222-4333-8444-555555555555'.length);
      expect(id1, isNot(id2));
      expect(id1['urn:uuid:'.length + 14], '4');

      expect(
        normalizeChatGptHostId('62a2d694-9e3c-4c85-95b3-de41abd32014'),
        'urn:uuid:62a2d694-9e3c-4c85-95b3-de41abd32014',
      );
      expect(
        normalizeChatGptHostId('URN:UUID:62A2D694-9E3C-4C85-95B3-DE41ABD32014'),
        'urn:uuid:62a2d694-9e3c-4c85-95b3-de41abd32014',
      );
      expect(normalizeChatGptHostId('   '), '');
    });
  });

  group('SIWC Authorize URL (codexauth/siwc)', () {
    test('initial authorize URL uses 127.0.0.1, urn:uuid, agent_name_hint, PKCE S256, resource, and no Codex CLI params', () {
      final hostId = generateChatGptHostId(random: Random(42));
      final flow = createChatGptAuthorizationFlow(
        hostId: '62a2d694-9e3c-4c85-95b3-de41abd32014',
        appName: 'KotoTalk',
        promptLogin: true,
        random: Random(7),
      );
      expect(flow.clientId, chatGptDynamicClientId);
      expect(flow.hostId, 'urn:uuid:62a2d694-9e3c-4c85-95b3-de41abd32014');
      expect(flow.redirectUri, 'http://127.0.0.1:1455/auth/callback');
      expect(flow.url.toString(), startsWith(chatGptAuthorizeUrl));

      final q = flow.url.queryParameters;
      expect(q['response_type'], 'code');
      expect(q['client_id'], 'dynamic_agent_client');
      expect(q['redirect_uri'], 'http://127.0.0.1:1455/auth/callback');
      expect(q['resource'], 'https://api.openai.com/v1');
      expect(q['code_challenge_method'], 'S256');
      expect(q['code_challenge'], isNotEmpty);
      expect(q['state'], flow.state);
      expect(q['nonce'], flow.nonce);
      expect(q['ext_agent_host_id'], 'urn:uuid:62a2d694-9e3c-4c85-95b3-de41abd32014');
      expect(q['agent_name_hint'], 'KotoTalk');
      expect(q['prompt'], 'login');

      final scopes = (q['scope'] ?? '').split(' ');
      expect(
        scopes,
        containsAll([
          'openid',
          'profile',
          'email',
          'offline_access',
          'resource.invoke',
          'chatgpt.tokens.use.direct',
        ]),
      );
      expect(q.containsKey('codex_cli_simplified_flow'), isFalse);
      expect(q.containsKey('originator'), isFalse);

      // Generated hostId works directly too.
      final flow2 = createChatGptAuthorizationFlow(hostId: hostId, random: Random(9));
      expect(flow2.url.queryParameters['ext_agent_host_id'], hostId);
      expect(flow2.url.queryParameters['prompt'], isNull);
    });

    test('re-authorization reuses issued client_id, preserves ext_agent_host_id, and omits agent_name_hint', () {
      final flow = createChatGptAuthorizationFlow(
        clientId: 'oaiapp_abc123',
        hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
        redirectUri: 'http://127.0.0.1:49152/auth/callback',
        random: Random(1),
      );
      final q = flow.url.queryParameters;
      expect(flow.clientId, 'oaiapp_abc123');
      expect(q['client_id'], 'oaiapp_abc123');
      expect(q.containsKey('agent_name_hint'), isFalse);
      expect(q['ext_agent_host_id'], 'urn:uuid:11111111-2222-4333-8444-555555555555');
      expect(q['redirect_uri'], 'http://127.0.0.1:49152/auth/callback');
      expect(q.containsKey('prompt'), isFalse);
    });
  });

  group('parseChatGptAuthorizationInput (oauthpkce)', () {
    test('handles all 9 Voxt callback input cases', () {
      // 1. Full callback URL with client_id and scope.
      final r1 = parseChatGptAuthorizationInput(
        'http://127.0.0.1:1455/auth/callback?code=c1&state=s1&client_id=oaiapp_1&scope=openid+profile',
        expectedState: 's1',
      );
      expect(r1.code, 'c1');
      expect(r1.state, 's1');
      expect(r1.clientId, 'oaiapp_1');
      expect(r1.scope, 'openid profile');

      // 2. Path-embedded state.
      final r2 = parseChatGptAuthorizationInput(
        'http://127.0.0.1:50000/auth/callback/st-path-1?code=or-code-2',
        expectedState: 'st-path-1',
      );
      expect(r2.code, 'or-code-2');
      expect(r2.state, 'st-path-1');

      // 3. Path-embedded state mismatch.
      expect(
        () => parseChatGptAuthorizationInput(
          'http://127.0.0.1:50000/auth/callback/st-other?code=or-code-2',
          expectedState: 'st-path-1',
        ),
        throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'state_mismatch')),
      );

      // 4. Raw query string.
      final r4 = parseChatGptAuthorizationInput(
        'code=c3&state=s3&client_id=oaiapp_3',
        expectedState: 's3',
      );
      expect(r4.code, 'c3');
      expect(r4.state, 's3');
      expect(r4.clientId, 'oaiapp_3');

      // 5. code#state.
      final r5 = parseChatGptAuthorizationInput('c4#s4', expectedState: 's4');
      expect(r5.code, 'c4');
      expect(r5.state, 's4');

      // 6. Bare code.
      final r6 = parseChatGptAuthorizationInput('bare-code-5', expectedState: 's5');
      expect(r6.code, 'bare-code-5');

      // 7. State mismatch.
      expect(
        () => parseChatGptAuthorizationInput(
          'http://127.0.0.1:1455/auth/callback?code=c1&state=wrong',
          expectedState: 'expected',
        ),
        throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'state_mismatch')),
      );

      // 8. OAuth error response.
      expect(
        () => parseChatGptAuthorizationInput(
          'http://127.0.0.1:1455/auth/callback?error=access_denied&error_description=cancelled',
          expectedState: 's1',
        ),
        throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'denied')),
      );
      // Without expectedState, returns parsed error fields for UI callers.
      final r8 = parseChatGptAuthorizationInput(
        'http://127.0.0.1:1455/auth/callback?error=access_denied&error_description=cancelled',
      );
      expect(r8.error, 'access_denied');
      expect(r8.errorDescription, 'cancelled');

      // 9. Empty input.
      expect(
        () => parseChatGptAuthorizationInput('   ', expectedState: 's1'),
        throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'missing_code')),
      );
    });
  });

  group('ChatGptOAuthCallbackServer loopback (oauthpkce)', () {
    test('falls back when preferred ports are busy', () async {
      final b1 = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final b2 = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() async {
        await b1.close();
        await b2.close();
      });
      final srv = await ChatGptOAuthCallbackServer.start(
        expectedState: 'st-port-fallback',
        ports: [b1.port, b2.port],
      );
      addTearDown(srv.close);
      expect(srv.bound, isTrue);
      expect(srv.port, isNotNull);
      expect(srv.port, isNot(b1.port));
      expect(srv.port, isNot(b2.port));
      expect(srv.redirectUri, 'http://127.0.0.1:${srv.port}/auth/callback');
    });

    test('rejects wrong/missing state without claiming, accepts valid callback once, rejects replay', () async {
      final srv = await ChatGptOAuthCallbackServer.start(
        expectedState: 'st-valid-1',
        ports: const [],
      );
      addTearDown(srv.close);
      expect(srv.bound, isTrue);

      for (final bad in [
        'code=x',
        'code=x&state=forged',
        'error=access_denied&state=forged',
      ]) {
        final r = await _httpGet('${srv.redirectUri}?$bad');
        expect(r.status, 400);
      }

      // Concurrent valid callbacks: exactly one succeeds with 200, second gets 400.
      final results = await Future.wait([
        _httpGet('${srv.redirectUri}?code=good-code&state=st-valid-1&client_id=oaiapp_abc123&scope=openid+offline_access'),
        _httpGet('${srv.redirectUri}?code=replay&state=st-valid-1'),
      ]);
      final statuses = results.map((r) => r.status).toList()..sort();
      expect(statuses, [200, 400]);

      final cb = await srv.callbackFuture.timeout(const Duration(seconds: 2));
      expect(cb, isNotNull);
      expect(cb!.state, 'st-valid-1');
      expect(cb.code, anyOf('good-code', 'replay'));

      // Subsequent replay is always rejected.
      final rReplay = await _httpGet('${srv.redirectUri}?code=late&state=st-valid-1');
      expect(rReplay.status, 400);
    });

    test('error=access_denied delivers error and closes cleanly', () async {
      final srv = await ChatGptOAuthCallbackServer.start(
        expectedState: 'st-deny',
        ports: const [],
      );
      final r = await _httpGet('${srv.redirectUri}?error=access_denied&state=st-deny');
      expect(r.status, 400);
      final cb = await srv.callbackFuture.timeout(const Duration(seconds: 2));
      expect(cb?.error, 'access_denied');
      await srv.close();
      final port = srv.port!;
      await expectLater(
        Socket.connect(InternetAddress.loopbackIPv4, port, timeout: const Duration(milliseconds: 200)),
        throwsA(isA<SocketException>()),
      );
    });

    test('stateInPath rejects wrong suffix and accepts matching suffix', () async {
      final srv = await ChatGptOAuthCallbackServer.start(
        expectedState: 'or-state-99',
        ports: const [],
        stateInPath: true,
      );
      addTearDown(srv.close);
      expect(srv.redirectUri, endsWith('/auth/callback/or-state-99'));

      final base = srv.redirectUri.replaceFirst('/or-state-99', '');
      final rWrong = await _httpGet('$base/wrong-state?code=bad');
      expect(rWrong.status, anyOf(400, 404));

      final rOk = await _httpGet('${srv.redirectUri}?code=or-code-77');
      expect(rOk.status, 200);

      final cb = await srv.callbackFuture.timeout(const Duration(seconds: 2));
      expect(cb?.code, 'or-code-77');
      expect(cb?.state, 'or-state-99');
    });

    test('close() unblocks callbackFuture immediately', () async {
      final srv = await ChatGptOAuthCallbackServer.start(
        expectedState: 'st-cancel-1',
        ports: const [],
      );
      final sw = Stopwatch()..start();
      final fut = srv.callbackFuture;
      await srv.close();
      final got = await fut.timeout(const Duration(milliseconds: 300));
      sw.stop();
      expect(got, isNull);
      expect(sw.elapsedMilliseconds, lessThan(200));
    });
  });

  group('Token exchange, refresh, rotation & redaction (codexauth)', () {
    test('exchange rejects empty or placeholder dynamic_agent_client without hitting network', () async {
      var calls = 0;
      final oauth = ChatGptOAuthClient(
        transport: (req, _) async {
          calls++;
          return const McpHttpResponse(statusCode: 200, headers: {}, body: '{}');
        },
      );
      await expectLater(
        () => oauth.exchangeAuthorizationCode(
          code: 'c1',
          verifier: 'v1',
          hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
          clientId: chatGptDynamicClientId,
        ),
        throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'missing_client_id')),
      );
      await expectLater(
        () => oauth.exchangeAuthorizationCode(
          code: 'c1',
          verifier: 'v1',
          hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
          clientId: '',
        ),
        throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'missing_client_id')),
      );
      expect(calls, 0);
    });

    test('exchange & refresh send form-urlencoded with issued client_id, resource, Accept JSON, and no ext_agent_host_id', () async {
      final seenRequests = <McpHttpRequest>[];
      var callIdx = 0;
      final oauth = ChatGptOAuthClient(
        now: () => DateTime.fromMillisecondsSinceEpoch(1_800_000_000_000),
        transport: (req, _) async {
          seenRequests.add(req);
          callIdx++;
          return McpHttpResponse(
            statusCode: 200,
            headers: const {},
            body: jsonEncode({
              'id_token': _idJwt(email: 'siwc@example.com', accountId: 'acct_456'),
              'access_token': _accessJwt(DateTime.fromMillisecondsSinceEpoch(1_800_003_600_000)),
              'refresh_token': callIdx == 1 ? _fakeRefresh : _fakeRefresh2,
              'scope': chatGptOAuthScope,
            }),
          );
        },
      );

      final tokens = await oauth.exchangeAuthorizationCode(
        code: 'auth_code_1',
        verifier: 'verifier_1',
        hostId: 'urn:uuid:aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee',
        clientId: 'oaiapp_issued_1',
        redirectUri: 'http://127.0.0.1:49152/auth/callback',
      );
      expect(tokens.clientId, 'oaiapp_issued_1');
      expect(tokens.hasIssuedClientId, isTrue);
      expect(tokens.hostId, 'urn:uuid:aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee');
      expect(tokens.accountId, 'acct_456');
      expect(tokens.email, 'siwc@example.com');
      expect(tokens.hasPlanUsageScope, isTrue);

      final req0 = seenRequests[0];
      expect(req0.uri.toString(), chatGptTokenUrl);
      expect(req0.headers['Content-Type'], startsWith('application/x-www-form-urlencoded'));
      expect(req0.headers['Accept'], 'application/json');
      final f0 = Uri.splitQueryString(req0.body);
      expect(f0['grant_type'], 'authorization_code');
      expect(f0['client_id'], 'oaiapp_issued_1');
      expect(f0['resource'], chatGptApiResource);
      expect(f0['redirect_uri'], 'http://127.0.0.1:49152/auth/callback');
      expect(f0.containsKey('ext_agent_host_id'), isFalse);

      final refreshed = await oauth.refreshAccessToken(
        refreshToken: tokens.refreshToken,
        clientId: tokens.clientId,
        hostId: tokens.hostId,
      );
      expect(refreshed.refreshToken, _fakeRefresh2);
      expect(refreshed.clientId, 'oaiapp_issued_1');
      final req1 = seenRequests[1];
      expect(req1.headers['Content-Type'], startsWith('application/x-www-form-urlencoded'));
      expect(req1.headers['Accept'], 'application/json');
      final f1 = Uri.splitQueryString(req1.body);
      expect(f1['grant_type'], 'refresh_token');
      expect(f1['client_id'], 'oaiapp_issued_1');
      expect(f1['resource'], chatGptApiResource);
      expect(f1['refresh_token'], _fakeRefresh);
      expect(f1.containsKey('ext_agent_host_id'), isFalse);
    });

    test('legacy tokens without issued clientId are rejected as signed_out without network calls', () async {
      var calls = 0;
      final legacy = ChatGptOAuthTokens(
        accessToken: _fakeAccess,
        refreshToken: _fakeRefresh,
        expiresAtMs: DateTime.now().subtract(const Duration(minutes: 10)).millisecondsSinceEpoch,
        accountId: 'acct-legacy',
        clientId: chatGptDynamicClientId,
        hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
      );
      final client = ChatGptResponsesClient(
        tokens: legacy,
        transport: (_, _) async {
          calls++;
          return const McpHttpResponse(statusCode: 200, headers: {}, body: '{}');
        },
      );
      await expectLater(
        () => client.completeChat(messages: const [{'role': 'user', 'content': 'hi'}]),
        throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'signed_out')),
      );
      expect(calls, 0);
    });

    test('NoSecretInErrors: echoed secrets never appear in exchange or refresh errors', () async {
      const secrets = ['the-code', 'the-verifier-echo', _fakeRefresh, 'AT-secret', 'ID-secret'];
      final echo = secrets.join(' ');
      final cases = <({String name, int status, String body})>[
        (name: 'oauth error', status: 400, body: '{"error":"invalid_grant","error_description":"bad $echo"}'),
        (name: 'free text error', status: 400, body: '{"error":"bad $echo"}'),
        (name: 'html 500', status: 500, body: '<html>$echo</html>'),
        (name: 'no tokens', status: 200, body: '{"note":"$echo"}'),
      ];
      for (final tc in cases) {
        final oauth = ChatGptOAuthClient(
          transport: (_, _) async => McpHttpResponse(
            statusCode: tc.status,
            headers: const {},
            body: tc.body,
          ),
        );
        Object? loginErr;
        try {
          await oauth.exchangeAuthorizationCode(
            code: 'the-code',
            verifier: 'the-verifier-echo',
            hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
            clientId: 'oaiapp_test_1',
          );
        } catch (e) {
          loginErr = e;
        }
        expect(loginErr, isNotNull, reason: '${tc.name} exchange should fail');

        Object? refreshErr;
        try {
          await oauth.refreshAccessToken(
            refreshToken: _fakeRefresh,
            clientId: 'oaiapp_test_1',
            hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
          );
        } catch (e) {
          refreshErr = e;
        }
        expect(refreshErr, isNotNull, reason: '${tc.name} refresh should fail');

        for (final err in [loginErr, refreshErr]) {
          final text = err.toString();
          for (final sec in secrets) {
            expect(text, isNot(contains(sec)), reason: '${tc.name} leaked $sec in $text');
          }
        }
      }
    });

    test('ConcurrentRefreshIsOne: 20 concurrent calls share one refresh and persist rotated token', () async {
      var refreshes = 0;
      final savedTokens = <ChatGptOAuthTokens>[];
      final now = DateTime.fromMillisecondsSinceEpoch(1_800_000_000_000);
      final freshJwt = _accessJwt(now.add(const Duration(hours: 1)));
      final oauth = ChatGptOAuthClient(
        now: () => now,
        transport: (req, _) async {
          refreshes++;
          await Future<void>.delayed(const Duration(milliseconds: 30));
          return McpHttpResponse(
            statusCode: 200,
            headers: const {},
            body: jsonEncode({
              'id_token': _idJwt(),
              'access_token': freshJwt,
              'refresh_token': _fakeRefresh2,
            }),
          );
        },
      );
      final expired = ChatGptOAuthTokens(
        accessToken: 'stale-at',
        refreshToken: _fakeRefresh,
        expiresAtMs: now.subtract(const Duration(seconds: 1)).millisecondsSinceEpoch,
        accountId: 'acct-1',
        clientId: 'oaiapp_test_1',
        hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
        scope: chatGptOAuthScope,
      );
      final client = ChatGptResponsesClient(
        tokens: expired,
        oauth: oauth,
        now: () => now,
        onTokensRefreshed: (t) async => savedTokens.add(t),
      );
      final results = await Future.wait(
        List.generate(20, (_) => client.ensureFreshTokens()),
      );
      expect(refreshes, 1);
      expect(savedTokens.length, 1);
      expect(savedTokens.single.refreshToken, _fakeRefresh2);
      for (final r in results) {
        expect(r.accessToken, freshJwt);
        expect(r.refreshToken, _fakeRefresh2);
      }
    });

    test('RevokedRefreshSignsOut: 400 invalid_grant and 401 refresh_token_reused sign out once', () async {
      for (final tc in [
        (status: 400, body: '{"error":"invalid_grant"}'),
        (status: 401, body: '{"error":{"code":"refresh_token_reused"}}'),
      ]) {
        var refreshes = 0;
        var signedOutCalls = 0;
        final now = DateTime.fromMillisecondsSinceEpoch(1_800_000_000_000);
        final oauth = ChatGptOAuthClient(
          now: () => now,
          transport: (_, _) async {
            refreshes++;
            return McpHttpResponse(statusCode: tc.status, headers: const {}, body: tc.body);
          },
        );
        final expired = ChatGptOAuthTokens(
          accessToken: 'stale',
          refreshToken: _fakeRefresh,
          expiresAtMs: now.subtract(const Duration(seconds: 1)).millisecondsSinceEpoch,
          accountId: 'acct-1',
          clientId: 'oaiapp_test_1',
          hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
        );
        final client = ChatGptResponsesClient(
          tokens: expired,
          oauth: oauth,
          now: () => now,
          onSignedOut: () async => signedOutCalls++,
        );
        await expectLater(
          () => client.ensureFreshTokens(),
          throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'signed_out')),
        );
        expect(signedOutCalls, 1);
        await expectLater(
          () => client.ensureFreshTokens(),
          throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'signed_out')),
        );
        expect(refreshes, 1);
      }
    });

    test('TransientRefreshKeepsSignIn: 500, 503, 403 return network and allow retry', () async {
      for (final status in [500, 503, 403]) {
        var refreshes = 0;
        var signedOutCalls = 0;
        final now = DateTime.fromMillisecondsSinceEpoch(1_800_000_000_000);
        final oauth = ChatGptOAuthClient(
          now: () => now,
          transport: (_, _) async {
            refreshes++;
            return McpHttpResponse(statusCode: status, headers: const {}, body: '');
          },
        );
        final expired = ChatGptOAuthTokens(
          accessToken: 'stale',
          refreshToken: _fakeRefresh,
          expiresAtMs: now.subtract(const Duration(seconds: 1)).millisecondsSinceEpoch,
          accountId: 'acct-1',
          clientId: 'oaiapp_test_1',
          hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
        );
        final client = ChatGptResponsesClient(
          tokens: expired,
          oauth: oauth,
          now: () => now,
          onSignedOut: () async => signedOutCalls++,
        );
        await expectLater(
          () => client.ensureFreshTokens(),
          throwsA(
            isA<ChatGptOAuthException>()
                .having((e) => e.code, 'code', 'network')
                .having((e) => e.statusCode, 'statusCode', status),
          ),
        );
        expect(signedOutCalls, 0);
        await expectLater(
          () => client.ensureFreshTokens(),
          throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'network')),
        );
        expect(refreshes, 2);
      }
    });

    test('ExpiryAndStale: JWT exp precedence, 60s margin, and stale matching', () {
      final now = DateTime.fromMillisecondsSinceEpoch(1_800_000_000_000);
      final short = ChatGptOAuthTokens(
        accessToken: _accessJwt(now.add(const Duration(seconds: 30))),
        refreshToken: _fakeRefresh,
        expiresAtMs: now.add(const Duration(seconds: 30)).millisecondsSinceEpoch,
        accountId: 'acct-1',
        clientId: 'oaiapp_1',
      );
      final long = ChatGptOAuthTokens(
        accessToken: _accessJwt(now.add(const Duration(hours: 1))),
        refreshToken: _fakeRefresh,
        expiresAtMs: now.add(const Duration(hours: 1)).millisecondsSinceEpoch,
        accountId: 'acct-1',
        clientId: 'oaiapp_1',
      );
      final unknown = const ChatGptOAuthTokens(
        accessToken: 'not-a-jwt',
        refreshToken: _fakeRefresh,
        expiresAtMs: 0,
        accountId: 'acct-1',
        clientId: 'oaiapp_1',
      );
      expect(short.isExpired(now: () => now), isTrue);
      expect(long.isExpired(now: () => now), isFalse);
      expect(unknown.isExpired(now: () => now), isFalse);
    });
  });

  group('Responses API, SSE & Plan Errors (llm/plan_errors)', () {
    ChatGptOAuthTokens activeTokens() => ChatGptOAuthTokens(
      accessToken: _fakeAccess,
      refreshToken: _fakeRefresh,
      expiresAtMs: DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
      accountId: 'acct-1',
      clientId: 'oaiapp_1',
      hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
      scope: chatGptOAuthScope,
    );

    test('blocks requests when chatgpt.tokens.use.direct scope was not granted', () async {
      final tokens = ChatGptOAuthTokens(
        accessToken: _fakeAccess,
        refreshToken: _fakeRefresh,
        expiresAtMs: DateTime.now().add(const Duration(hours: 1)).millisecondsSinceEpoch,
        accountId: 'acct',
        clientId: 'oaiapp_1',
        hostId: 'urn:uuid:11111111-2222-4333-8444-555555555555',
        scope: 'openid profile email',
      );
      final client = ChatGptResponsesClient(
        tokens: tokens,
        transport: (_, _) async => fail('Should not send request without plan scope'),
      );
      await expectLater(
        () => client.completeChat(messages: const [{'role': 'user', 'content': 'hello'}]),
        throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'missing_plan_scope')),
      );
    });

    test('chatGptModels matches Voxt preset and migrates legacy unsupported defaults', () {
      expect(defaultChatGptModel, 'gpt-6.1-sol');
      expect(
        [for (final m in chatGptModels) m.id],
        const ['gpt-6.1-sol', 'gpt-6-astra', 'gpt-6.1-terra', 'gpt-6-luna'],
      );
      expect(normalizeChatGptModel(null), 'gpt-6.1-sol');
      expect(normalizeChatGptModel(''), 'gpt-6.1-sol');
      expect(normalizeChatGptModel('gpt-4'), 'gpt-6.1-sol');
      expect(normalizeChatGptModel('gpt-4.1'), 'gpt-6.1-sol');
      expect(normalizeChatGptModel('gpt-4.1-mini'), 'gpt-6.1-sol');
      expect(normalizeChatGptModel('GPT-4O-MINI'), 'gpt-6.1-sol');
      expect(normalizeChatGptModel('gpt-5-mini'), 'gpt-6.1-sol');
      expect(normalizeChatGptModel('o4-mini'), 'gpt-6.1-sol');
      expect(normalizeChatGptModel('gpt-6-luna'), 'gpt-6-luna');
      expect(normalizeChatGptModel('gpt-6.2-custom'), 'gpt-6.2-custom');
    });

    test('SignedInRequest & SIWCRoutesAndHeaders: sends clean /v1/responses request and default instructions', () async {
      final requests = <McpHttpRequest>[];
      final client = ChatGptResponsesClient(
        tokens: activeTokens(),
        model: 'gpt-6.1-sol',
        transport: (req, _) async {
          requests.add(req);
          return McpHttpResponse(
            statusCode: 200,
            headers: const {'content-type': 'application/json'},
            body: jsonEncode({
              'output': [
                {
                  'type': 'message',
                  'content': [{'type': 'output_text', 'text': '你好'}],
                },
                {
                  'type': 'function_call',
                  'call_id': 'c1',
                  'name': 'suggest',
                  'arguments': '{"text":"ok"}',
                },
              ],
              'usage': {'input_tokens': 10, 'output_tokens': 5},
            }),
          );
        },
      );
      final reply = await client.completeChat(
        messages: const [{'role': 'user', 'content': 'Hi'}],
      );
      final req = requests.single;
      expect(req.uri.toString(), 'https://api.openai.com/v1/responses');
      expect(req.headers['Authorization'], 'Bearer $_fakeAccess');
      expect(req.headers['Accept'], 'text/event-stream, application/json');
      expect(req.headers.containsKey('chatgpt-account-id'), isFalse);
      expect(req.headers.containsKey('ChatGPT-Account-ID'), isFalse);
      expect(req.headers.containsKey('OpenAI-Beta'), isFalse);
      expect(req.headers.containsKey('originator'), isFalse);
      final body = jsonDecode(req.body) as Map<String, Object?>;
      expect(body['store'], isFalse);
      expect(body['stream'], isTrue);
      expect(body['instructions'], 'Process the input and return only the final answer.');
      expect(reply.text, '你好');
      expect(reply.toolCalls.single.name, 'suggest');
      expect(reply.toolCalls.single.args['text'], 'ok');
      expect(reply.inputTokens, 10);
      expect(reply.outputTokens, 5);
    });

    test('SignedInDoneEventCarriesText & DoneEventAfterDeltasIsNotRepeated', () {
      const doneOnly =
          'data: {"type":"response.output_text.done","text":"whole"}\n\n'
          'data: {"type":"response.completed","response":{"output":[]}}\n\n';
      expect(parseResponsesPayload(doneOnly).text, 'whole');

      const deltaThenDone =
          'data: {"type":"response.output_text.delta","delta":"ab"}\n\n'
          'data: {"type":"response.output_text.done","text":"ab"}\n\n'
          'data: {"type":"response.completed","response":{"output":[]}}\n\n';
      expect(parseResponsesPayload(deltaThenDone).text, 'ab');
    });

    test('SignedIn401Refreshes: retries once on first 401 and stops after second 401', () async {
      var sends = 0;
      var refreshes = 0;
      final now = DateTime.now();
      final oauth = ChatGptOAuthClient(
        now: () => now,
        transport: (_, _) async {
          refreshes++;
          return McpHttpResponse(
            statusCode: 200,
            headers: const {},
            body: jsonEncode({
              'access_token': 'fresh-token-2',
              'refresh_token': _fakeRefresh2,
              'expires_in': 3600,
            }),
          );
        },
      );
      final client = ChatGptResponsesClient(
        tokens: activeTokens(),
        oauth: oauth,
        transport: (req, _) async {
          sends++;
          if (sends == 1 || req.headers['Authorization'] != 'Bearer fresh-token-2') {
            return const McpHttpResponse(statusCode: 401, headers: {}, body: '{"error":{"message":"expired"}}');
          }
          return const McpHttpResponse(
            statusCode: 200,
            headers: {},
            body: 'data: {"type":"response.output_text.delta","delta":"ok"}\n\n'
                'data: {"type":"response.completed","response":{"output":[]}}\n\n',
          );
        },
      );
      final reply = await client.completeChat(messages: const [{'role': 'user', 'content': 'hi'}]);
      expect(reply.text, 'ok');
      expect(sends, 2);
      expect(refreshes, 1);

      var sends2 = 0;
      final client2 = ChatGptResponsesClient(
        tokens: activeTokens(),
        oauth: oauth,
        transport: (_, _) async {
          sends2++;
          return const McpHttpResponse(statusCode: 401, headers: {}, body: '');
        },
      );
      await expectLater(
        () => client2.completeChat(messages: const [{'role': 'user', 'content': 'hi'}]),
        throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', 'unauthorized')),
      );
      expect(sends2, 2);
    });

    test('SignedInPlanErrors & PlanErrorSIWCCodes classify HTTP plan failures accurately', () async {
      final cases = [
        (status: 429, body: '{"error":{"type":"usage_limit_reached","message":"limit"}}', code: 'quota'),
        (status: 429, body: '{"error":{"code":"subscription_sharing_usage_limit_exceeded"}}', code: 'quota'),
        (status: 402, body: '{"error":{"code":"insufficient_quota"}}', code: 'quota'),
        (status: 403, body: '{"error":{"type":"usage_not_included","message":"Upgrade"}}', code: 'not_eligible'),
        (status: 403, body: '{"error":{"code":"subscription_sharing_user_not_eligible"}}', code: 'not_eligible'),
        (status: 403, body: '{"error":{"code":"unsupported_country_region_territory"}}', code: 'not_eligible'),
        (status: 429, body: '{"error":{"type":"rate_limit_exceeded","message":"slow down"}}', code: 'rate_limited'),
        (status: 503, body: '{"error":{"message":"busy"}}', code: 'http'),
      ];
      for (final tc in cases) {
        final client = ChatGptResponsesClient(
          tokens: activeTokens(),
          transport: (_, _) async => McpHttpResponse(
            statusCode: tc.status,
            headers: const {},
            body: tc.body,
          ),
        );
        await expectLater(
          () => client.completeChat(messages: const [{'role': 'user', 'content': 'hi'}]),
          throwsA(isA<ChatGptOAuthException>().having((e) => e.code, 'code', tc.code)),
          reason: '${tc.status} ${tc.body}',
        );
      }
    });

    test('SignedInStreamFailures classify SSE failures and scrub access token to [key]', () async {
      final cases = [
        (
          event: '{"type":"response.failed","response":{"error":{"code":"usage_limit_reached","message":"limit for $_fakeAccess"}}}',
          code: 'quota',
        ),
        (
          event: '{"type":"error","code":"usage_not_included","message":"upgrade $_fakeAccess"}',
          code: 'not_eligible',
        ),
        (
          event: '{"type":"response.failed","response":{"error":{"code":"server_error","message":"x"}}}',
          code: 'http',
        ),
      ];
      for (final tc in cases) {
        final client = ChatGptResponsesClient(
          tokens: activeTokens(),
          transport: (_, _) async => McpHttpResponse(
            statusCode: 200,
            headers: const {'content-type': 'text/event-stream'},
            body: 'data: ${tc.event}\n\n',
          ),
        );
        Object? caught;
        try {
          await client.completeChat(messages: const [{'role': 'user', 'content': 'hi'}]);
        } catch (e) {
          caught = e;
        }
        expect(caught, isA<ChatGptOAuthException>());
        final oe = caught as ChatGptOAuthException;
        expect(oe.code, tc.code);
        expect(oe.message, isNot(contains(_fakeAccess)));
      }
    });

    test('SignedInTokenNeverInErrors & SignedInModelNotFoundDetail scrub BEFORE 300-char clipping', () async {
      final longMsg = '${'x' * 290} $_fakeAccess ${'y' * 400}';
      final client = ChatGptResponsesClient(
        tokens: activeTokens(),
        transport: (_, _) async => McpHttpResponse(
          statusCode: 404,
          headers: const {},
          body: jsonEncode({'error': {'message': longMsg}}),
        ),
      );
      Object? caught;
      try {
        await client.completeChat(messages: const [{'role': 'user', 'content': 'hi'}]);
      } catch (e) {
        caught = e;
      }
      expect(caught, isA<ChatGptOAuthException>());
      final oe = caught as ChatGptOAuthException;
      expect(oe.code, 'model');
      expect(oe.message, contains('[key]'));
      expect(oe.message, isNot(contains(_fakeAccess)));
      expect(oe.message.length, lessThanOrEqualTo(301));
    });
  });
}
