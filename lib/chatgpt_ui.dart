import 'dart:async';

import 'package:flutter/material.dart';
import 'package:koto_meeting_notes/chatgpt_oauth.dart';
import 'package:koto_ui/koto_ui.dart';

import 'native.dart';
import 'settings.dart';

/// Opens the official "Sign in with ChatGPT" (OAuth 2.0 + PKCE + dynamic client
/// registration) bottom sheet with automatic loopback callback and manual paste
/// fallback.
Future<bool> showChatGptLoginSheet(
  BuildContext context, {
  required CallSettings settings,
  required Phone phone,
  ChatGptOAuthClient? oauthClient,
}) async {
  final hostId = await settings.ensureChatGptHostId();
  if (!context.mounted) return false;
  final result = await showModalBottomSheet<bool>(
    context: context,
    isScrollControlled: true,
    builder: (_) => _ChatGptLoginSheet(
      settings: settings,
      phone: phone,
      hostId: hostId,
      oauthClient: oauthClient,
    ),
  );
  return result == true;
}

class _ChatGptLoginSheet extends StatefulWidget {
  const _ChatGptLoginSheet({
    required this.settings,
    required this.phone,
    required this.hostId,
    this.oauthClient,
  });

  final CallSettings settings;
  final Phone phone;
  final String hostId;
  final ChatGptOAuthClient? oauthClient;

  @override
  State<_ChatGptLoginSheet> createState() => _ChatGptLoginSheetState();
}

class _ChatGptLoginSheetState extends State<_ChatGptLoginSheet> {
  late final _pkce = generatePkcePair();
  late final _state = generateOAuthState();
  late final _nonce = generateOAuthState();
  late final ChatGptOAuthClient _oauth =
      widget.oauthClient ?? ChatGptOAuthClient();
  final _paste = TextEditingController();
  ({
    String verifier,
    String state,
    String nonce,
    String clientId,
    String hostId,
    String redirectUri,
    Uri url,
  })? _flow;
  ChatGptOAuthCallbackServer? _server;
  bool _exchanging = false;
  bool _browserOpened = false;
  String? _status;
  bool _isError = false;

  @override
  void initState() {
    super.initState();
    unawaited(_begin());
  }

  Future<void> _begin() async {
    final server = await ChatGptOAuthCallbackServer.start(
      expectedState: _state,
    );
    if (!mounted) {
      await server.close();
      return;
    }
    _server = server;
    final flow = createChatGptAuthorizationFlow(
      clientId: widget.settings.chatGptClientId.isNotEmpty
          ? widget.settings.chatGptClientId
          : null,
      hostId: widget.hostId,
      redirectUri: server.redirectUri,
      appName: chatGptDefaultAppName,
      verifier: _pkce.verifier,
      challenge: _pkce.challenge,
      state: _state,
      nonce: _nonce,
    );
    _flow = flow;
    unawaited(
      server.callbackFuture.then((callback) {
        if (callback == null || !mounted || _exchanging) return;
        if (callback.error != null) {
          setState(() {
            _status = 'ChatGPT 授权被取消或拒绝（${callback.error}）';
            _isError = true;
          });
          return;
        }
        if (callback.code != null) {
          unawaited(
            _finishWithCallback(
              callback.code!,
              callbackClientId: callback.clientId,
            ),
          );
        }
      }),
    );
    final opened = await widget.phone.openUrl(flow.url.toString());
    if (!mounted) return;
    setState(() {
      _browserOpened = opened;
      _status = opened
          ? (server.bound
                ? '已在浏览器打开 Sign in with ChatGPT，完成后会自动返回'
                : '已在浏览器打开 Sign in with ChatGPT，登录后请将回调链接粘贴到下方')
          : '未能自动拉起浏览器，请复制下方登录链接手动打开';
      _isError = !opened;
    });
  }

  Future<void> _finishWithCallback(
    String code, {
    String? callbackClientId,
  }) async {
    final flow = _flow;
    if (flow == null) return;
    setState(() {
      _exchanging = true;
      _status = '正在完成 ChatGPT 授权…';
      _isError = false;
    });
    try {
      final tokens = await _oauth.exchangeAuthorizationCode(
        code: code,
        verifier: flow.verifier,
        hostId: flow.hostId,
        redirectUri: flow.redirectUri,
        clientId: (callbackClientId != null && callbackClientId.trim().isNotEmpty)
            ? callbackClientId
            : flow.clientId,
      );
      await widget.settings.setChatGptTokens(tokens);
      await widget.settings.useChatGptPreset();
      if (!mounted) return;
      if (tokens.scope.isNotEmpty && !tokens.hasPlanUsageScope) {
        setState(() {
          _exchanging = false;
          _status = '已登录，但未授予 ChatGPT 订阅额度调用权限（$chatGptPlanUsageScope）。请重新登录并允许授权，或改用 API Key。';
          _isError = true;
        });
        return;
      }
      Navigator.pop(context, true);
    } on ChatGptOAuthException catch (e) {
      if (!mounted) return;
      setState(() {
        _exchanging = false;
        _status = e.toString();
        _isError = true;
      });
    }
  }

  Future<void> _submitManual() async {
    final flow = _flow;
    if (flow == null) return;
    try {
      final parsed = parseChatGptAuthorizationInput(
        _paste.text,
        expectedState: flow.state,
      );
      await _finishWithCallback(
        parsed.code!,
        callbackClientId: parsed.clientId,
      );
    } on ChatGptOAuthException catch (e) {
      setState(() {
        _status = e.message;
        _isError = true;
      });
    }
  }

  @override
  void dispose() {
    unawaited(_server?.close());
    _paste.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        UiSpace.l,
        0,
        UiSpace.l,
        MediaQuery.viewInsetsOf(context).bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              'Sign in with ChatGPT',
              style: TextStyle(
                fontSize: UiType.item,
                fontWeight: FontWeight.w600,
                color: c.text,
              ),
            ),
            const SizedBox(height: UiSpace.xs),
            Text(
              '使用 OpenAI 官方 OAuth 2.0 + PKCE 动态客户端注册，可选用 ChatGPT Plus/Pro 订阅额度调用 Responses API。凭证仅保存在本机系统密钥库。',
              style: TextStyle(fontSize: UiType.body, color: c.muted, height: 1.45),
            ),
            const SizedBox(height: UiSpace.m),
            if (_status != null)
              Note(
                _status!,
                busy: _exchanging,
                tone: _isError ? NoteTone.error : NoteTone.neutral,
              ),
            const SizedBox(height: UiSpace.s),
            Row(
              children: [
                Expanded(
                  child: Button(
                    _browserOpened ? '重新打开登录页' : 'Continue with ChatGPT',
                    primary: false,
                    expand: true,
                    onPressed: _exchanging || _flow == null
                        ? null
                        : () => unawaited(widget.phone.openUrl(_flow!.url.toString())),
                  ),
                ),
                const SizedBox(width: UiSpace.s),
                Button(
                  '复制链接',
                  primary: false,
                  onPressed: _flow == null
                      ? null
                      : () async {
                          await widget.phone.copy(_flow!.url.toString());
                          if (context.mounted) {
                            ScaffoldMessenger.of(context).showSnackBar(
                              const SnackBar(content: Text('已复制登录链接')),
                            );
                          }
                        },
                ),
              ],
            ),
            const SizedBox(height: UiSpace.l),
            Text(
              '手动完成（若系统拦截了 127.0.0.1 回调）',
              style: TextStyle(
                fontSize: UiType.small,
                fontWeight: FontWeight.w600,
                color: c.muted,
              ),
            ),
            const SizedBox(height: UiSpace.s),
            TextField(
              key: const ValueKey('chatgpt-manual-callback'),
              controller: _paste,
              enabled: !_exchanging,
              minLines: 1,
              maxLines: 3,
              decoration: const InputDecoration(
                hintText: '粘贴浏览器跳转后的 http://127.0.0.1:1455/auth/callback?code=…',
              ),
            ),
            const SizedBox(height: UiSpace.m),
            Button(
              _exchanging ? '正在验证登录…' : '用粘贴的链接完成登录',
              expand: true,
              onPressed: _exchanging ? null : _submitManual,
            ),
          ],
        ),
      ),
    );
  }
}
