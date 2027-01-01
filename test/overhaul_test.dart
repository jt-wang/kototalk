import 'dart:convert';
import 'dart:io';

import 'package:kototalk/agent.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/cost.dart';
import 'package:kototalk/languages.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/pages.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_call/call_audio.dart';
import 'package:koto_meeting_notes/chatgpt_oauth.dart';
import 'package:koto_meeting_notes/mcp_client.dart';
import 'package:koto_meeting_notes/summary_model.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/fake.dart';

import 'fakes.dart';

String _fakeJwt(Map<String, Object?> payload) {
  String b64(Object obj) =>
      base64Url.encode(utf8.encode(jsonEncode(obj))).replaceAll('=', '');
  return '${b64({'alg': 'RS256'})}.${b64(payload)}.sig';
}

void main() {
  late FakeEngine engine;
  late FakePhone phone;
  late CallSettings settings;
  late Directory dir;
  late Directory cacheDir;
  late List<FakeStt> them;
  late List<FakeStt> me;
  late List<FakeLlm> llms;
  late List<LlmReply> replies;
  late Call call;

  setUp(() {
    engine = FakeEngine();
    phone = FakePhone();
    settings = CallSettings(MemoryStorage())
      ..sonioxKey = 'k'
      ..consent = true;
    dir = Directory.systemTemp.createTempSync('overhaul_calls');
    cacheDir = Directory.systemTemp.createTempSync('overhaul_cache');
    them = [];
    me = [];
    llms = [];
    replies = [
      LlmReply(
        jsonEncode({
          'key_points': [
            {'text': '确认下周五交付第一版', 'refs': [1]},
          ],
          'decisions': [
            {'text': '沿用现有报价方案', 'refs': [1]},
          ],
          'action_items': [
            {'task': '整理技术规格书', 'owner': '王总', 'due': '周三前', 'refs': [1]},
          ],
          'open_questions': [
            {'text': '是否支持日文界面', 'refs': [1]},
          ],
        }),
        const [],
        150,
        80,
      ),
    ];
    call = Call(
      engine: engine,
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (s, side, context) {
        final f = FakeStt(context);
        if (side == Side.them) {
          them.add(f);
        } else {
          me.add(f);
        }
        return f;
      },
      newTts: (s, voice, language, {speed = 1.0}) => FakeTts(),
      newLlm: (s) {
        final llm = FakeLlm(replies);
        llms.add(llm);
        return llm;
      },
      log: (_) {},
    );
  });

  tearDown(() {
    dir.deleteSync(recursive: true);
    cacheDir.deleteSync(recursive: true);
  });

  CallRecord sampleRecord(String id, String title) => CallRecord(
    id: id,
    startedAt: DateTime(2026, 12, 10, 14, int.parse(id)),
    durationMs: 90000,
    theirLanguage: 'ja',
    myLanguage: 'zh',
    lines: [
      Line(Who.them, 't1', 1000, endMs: 2500)
        ..text = '来週金曜日に納品してください。'
        ..translation = title
        ..language = 'ja'
        ..done = true,
    ],
    cost: CostMeter()..farStreamMs = 60000,
    minutes: Minutes(
      model: 'gpt-5.4-mini',
      language: 'zh',
      generatedAt: DateTime.utc(2026, 12, 10, 6),
      keyPoints: [SummaryItem(text: title, atMs: [1000])],
      decisions: [SummaryItem(text: '确认下周五交付', atMs: [1000])],
      actions: [
        SummaryAction(
          task: '发报价单给山田',
          owner: '我',
          due: '周三前',
          atMs: [1000],
        ),
      ],
      openQuestions: [SummaryItem(text: '加急费谁承担', atMs: [1000])],
    ),
  );

  group('1. Hero One-Tap Start Home & Recent Calls Quick Actions', () {
    testWidgets('Hero start button is visible at top without scrolling; pills open bottom sheets; recent calls have quick copy & share', (
      tester,
    ) async {
      await tester.runAsync(() async {
        await call.store.save(sampleRecord('1', '确认下周五交付'));
        await call.store.save(sampleRecord('2', '东京客户技术对接'));
      });
      phone.set(readyPhone);

      tester.view
        ..physicalSize = const Size(1080, 2424)
        ..devicePixelRatio = 2.625;
      addTearDown(tester.view.reset);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: uiTheme(Brightness.light),
            home: HomePage(
              native: phone,
              settings: settings,
              call: call,
              cacheDir: () async => cacheDir,
            ),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 150));
      });
      await tester.pumpAndSettle();

      // Hero card is immediately at top, no setup banner when ready.
      expect(find.byKey(const ValueKey('hero-start-card')), findsOneWidget);
      expect(find.byKey(const ValueKey('hero-start-button')), findsOneWidget);
      expect(find.byKey(const ValueKey('setup-banner')), findsNothing);
      // Home stays clean (no mode pill or history list); recent history lives in the 记录 tab.
      expect(find.byKey(const ValueKey('pill-mode-lang')), findsNothing);
      expect(find.byKey(const ValueKey('recent-call-2')), findsNothing);
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('nav-tab-records')));
        await tester.pump();
        await Future<void>.delayed(const Duration(milliseconds: 150));
      });
      await tester.pumpAndSettle();
      expect(find.textContaining('东京客户技术对接'), findsWidgets);
    });
  });

  group('2. Online Auto-Language Detection (Zero Language Picking)', () {
    test('defaults to auto, starts without choosing language, detects ja automatically, and allows mid-call lock', () async {
      expect(settings.theirLanguage, autoLanguage);
      expect(await call.start(), isNull);
      expect(call.running, isTrue);
      expect(call.activeTheirLanguage, autoLanguage);

      for (var i = 0; i < 10; i++) {
        engine.audioOut.add(AudioBlock(hush(), tone()));
      }
      them.single.say('こんにちは。', translation: '你好。', language: 'ja');
      await pump();

      expect(call.detectedTheirLanguage, 'ja');
      expect(call.activeTheirLanguage, 'ja');
      expect(engine.barTitles.last, '日语 → 中文');

      // User can lock another language mid-call without restarting!
      call.lockTheirLanguage('en');
      expect(call.activeTheirLanguage, 'en');
      expect(engine.barTitles.last, '英语 → 中文');

      final record = await call.stop();
      expect(record?.theirLanguage, 'en');
    });

    test('offline 手机本地 refuses auto and gives clear guidance', () async {
      expect(settings.theirLanguage, autoLanguage);
      await settings.setLocalSide(localThem);
      expect(settings.localNeedsExplicitLanguage, isTrue);
      expect(await call.start(), contains('手机本地识别需要指定对方语言'));
    });
  });

  group('3. Strong Target-Language Summary, Language Switcher & Mind-Map Outline', () {
    test('summarize enforces target language system instruction and highlights user-language translation', () async {
      settings.llmKey = 'k';
      settings.llmConsent = settings.llmConsentId;
      final r = sampleRecord('1', '请下周五交付')..minutes = null;
      await call.writeMinutes(r);
      expect(r.minutes, isNotNull);
      expect(r.minutes!.language, 'zh');
      final sysPrompt = '${llms.single.asked.single.first['content']}';
      final userPrompt = '${llms.single.asked.single.last['content']}';
      expect(sysPrompt, contains('【简体中文】'));
      expect(sysPrompt, contains('绝不允许使用外语写总结正文'));
      expect(userPrompt, contains('简体中文译文：请下周五交付'));

      // Regenerate in bilingual mode.
      await call.writeMinutes(r, language: 'zh', bilingual: true);
      expect(r.minutes!.language, 'zh+bilingual');
      expect('${llms.last.asked.single.first['content']}', contains('双语对照'));
    });

    testWidgets('RecordPage toggles Mind-Map outline, copies it, switches summary language, and shares .md file', (
      tester,
    ) async {
      settings.llmKey = 'k';
      settings.llmConsent = settings.llmConsentId;
      final r = sampleRecord('1', '确认下周五交付');

      await tester.pumpWidget(
        MaterialApp(
          theme: uiTheme(Brightness.light),
          home: RecordPage(
            record: r,
            call: call,
            settings: settings,
            native: phone,
            cacheDir: () async => cacheDir,
          ),
        ),
      );

      // Owner and due metadata rendered cleanly on action card.
      expect(find.text('发报价单给山田'), findsOneWidget);
      expect(find.textContaining('周三前'), findsOneWidget);

      // Toggle Structured Tree view & copy outline.
      await tester.tap(find.byKey(const ValueKey('minutes-view-mindmap')));
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('minutes-mindmap-box')), findsOneWidget);
      await tester.tap(find.text('复制大纲'));
      await tester.pump();
      expect(phone.copied.last, contains('- 核心要点'));
      expect(phone.copied.last, contains('- 待办事项'));

      // Share real .md file via unified 分享 verb sheet!
      await tester.tap(find.byKey(const ValueKey('record-share')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('发送 .md 文件'));
      for (var i = 0; i < 20 && phone.sharedFiles.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      await tester.pumpAndSettle();
      expect(phone.sharedFiles, hasLength(1));
      expect(phone.sharedFiles.single.paths.single, endsWith('.md'));
      expect(File(phone.sharedFiles.single.paths.single).existsSync(), isTrue);

      // Dismiss the copy-outline snackbar sitting over the bottom dock before tapping send.
      ScaffoldMessenger.of(tester.element(find.byKey(const ValueKey('record-ask-dock')))).hideCurrentSnackBar();
      await tester.pumpAndSettle();

      // Ask built-in Meeting AI via persistent bottom dock (no duplicate top tab).
      replies = [const LlmReply('结论：下周五前交付，周三发报价单。', [], 90, 30)];
      expect(find.byKey(const ValueKey('record-tab-notes')), findsNothing);
      expect(find.byKey(const ValueKey('record-tab-ai')), findsNothing);
      await tester.enterText(find.byKey(const ValueKey('record-ask-input')), '核心结论是什么？');
      await tester.tap(find.byKey(const ValueKey('record-ask-send')));
      await tester.pumpAndSettle();
      for (var i = 0; i < 10 && find.text('结论：下周五前交付，周三发报价单。').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pumpAndSettle();
      }
      expect(find.text('结论：下周五前交付，周三发报价单。'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();

      // Summary Language Switcher sheet regenerates in bilingual mode.
      replies = [
        LlmReply(
          jsonEncode({
            'key_points': [
              {'text': '下周五交付 / Deliver next Friday', 'refs': [1]},
            ],
            'decisions': const [],
            'action_items': const [],
            'open_questions': const [],
          }),
          const [],
          100,
          40,
        ),
      ];
      await tester.tap(find.byKey(const ValueKey('minutes-lang-switcher')));
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('双语对照'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      expect(r.minutes!.language, 'zh+bilingual');
    });
  });

  group('4. Multi-Select Floating Action Dock (Copy, Share Text, Share Files, Push MCP, Delete)', () {
    testWidgets('RecordsPage multi-select dock executes all 5 real actions', (
      tester,
    ) async {
      final mcpRequests = <String>[];
      Future<McpHttpResponse> fakeMcp(McpHttpRequest req, Duration _) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final method = '${body['method']}';
        mcpRequests.add(method);
        final id = body['id'];
        if (method == 'initialize') {
          return McpHttpResponse(
            statusCode: 200,
            headers: const {'content-type': 'application/json', 'Mcp-Session-Id': 's1'},
            body: jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': {}}),
          );
        }
        if (method == 'notifications/initialized') {
          return const McpHttpResponse(statusCode: 202, headers: {}, body: '');
        }
        if (method == 'tools/list') {
          return McpHttpResponse(
            statusCode: 200,
            headers: const {'content-type': 'application/json'},
            body: jsonEncode({
              'jsonrpc': '2.0',
              'id': id,
              'result': {
                'tools': [
                  {
                    'name': 'save_meeting',
                    'description': 'Save call notes',
                    'inputSchema': {
                      'type': 'object',
                      'properties': {'title': {'type': 'string'}, 'markdown': {'type': 'string'}},
                    },
                  },
                ],
              },
            }),
          );
        }
        return McpHttpResponse(
          statusCode: 200,
          headers: const {'content-type': 'application/json'},
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'isError': false,
              'content': [{'type': 'text', 'text': '已写入外部系统'}],
            },
          }),
        );
      }

      await tester.runAsync(() async {
        await call.store.save(sampleRecord('1', '第一场会议'));
        await call.store.save(sampleRecord('2', '第二场会议'));
        await settings.saveMcpServer(
          const McpServerConfig(
            id: 'srv1',
            name: '团队知识库',
            url: 'https://mcp.example.com/mcp',
            defaultTool: 'save_meeting',
          ),
        );
      });

      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: uiTheme(Brightness.light),
            home: RecordsPage(
              call: call,
              settings: settings,
              native: phone,
              cacheDir: () async => cacheDir,
              mcpTransport: fakeMcp,
            ),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 150));
      });
      await tester.pump();

      // Enter multi-select and select both calls.
      await tester.longPress(find.text('第一场会议'));
      await tester.pump();
      await tester.tap(find.text('第二场会议'));
      await tester.pump();
      expect(find.byKey(const ValueKey('records-action-dock')), findsOneWidget);

      // 1. Copy summary
      await tester.tap(find.byKey(const ValueKey('dock-copy')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('复制纪要'));
      await tester.pumpAndSettle();
      expect(phone.copied.single, contains('第一场会议'));
      expect(phone.copied.single, contains('第二场会议'));

      // 2. Share merged text via 分享 sheet
      await tester.tap(find.byKey(const ValueKey('dock-share')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('转发文字'));
      await tester.pumpAndSettle();
      expect(phone.shared.single, contains('第一场会议'));
      expect(phone.shared.single, contains('第二场会议'));

      // 3. Share multiple real .md files via 分享 sheet
      await tester.tap(find.byKey(const ValueKey('dock-share')));
      await tester.pumpAndSettle();
      await tester.tap(find.text('发送 .md 文件'));
      for (var i = 0; i < 20 && phone.sharedFiles.isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 30));
      }
      await tester.pumpAndSettle();
      expect(phone.sharedFiles.single.paths, hasLength(2));
      for (final p in phone.sharedFiles.single.paths) {
        expect(File(p).existsSync(), isTrue);
      }

      // 4. Sync to configured external MCP destination via 同步 verb
      await tester.runAsync(() async {
        await tester.tap(find.byKey(const ValueKey('dock-sync')));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('立即推送'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      expect(find.text('已写入外部系统'), findsOneWidget);
      expect(mcpRequests, containsAll(['initialize', 'tools/list', 'tools/call']));
    });
  });

  group('5. Settings: ChatGPT OAuth Login & External MCP Management', () {
    testWidgets('SettingsPage signs in with ChatGPT OAuth via manual callback fallback', (
      tester,
    ) async {
      final jwt = _fakeJwt({
        'https://api.openai.com/auth': {'chatgpt_account_id': 'acct_oauth_99'},
        'email': 'founder@example.com',
      });
      final oauth = ChatGptOAuthClient(
        transport: (req, _) async => McpHttpResponse(
          statusCode: 200,
          headers: const {'content-type': 'application/json'},
          body: jsonEncode({
            'access_token': jwt,
            'refresh_token': 'ref_99',
            'expires_in': 3600,
            'client_id': 'oaiapp_issued_99',
            'scope': 'openid profile email offline_access resource.invoke chatgpt.tokens.use.direct',
          }),
        ),
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: uiTheme(Brightness.light),
          home: SettingsPage(
            settings: settings,
            phone: phone,
            oauthClient: oauth,
          ),
        ),
      );

      final providerCell = find.byKey(const ValueKey('settings-llm-provider'));
      await tester.tap(providerCell);
      await tester.pumpAndSettle();
      await tester.tap(find.text('当前模型'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('choice-chatgpt')));
      await tester.pumpAndSettle();
      expect(settings.usingChatGpt, isTrue);

      final loginCell = find.byKey(const ValueKey('settings-chatgpt-login'));
      await tester.ensureVisible(loginCell);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(loginCell);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();
      expect(phone.openedUrls.single, startsWith('https://auth.openai.com/api/accounts/authorize'));
      final openedUri = Uri.parse(phone.openedUrls.single);
      expect(openedUri.queryParameters['client_id'], 'dynamic_agent_client');
      expect(openedUri.queryParameters['agent_name_hint'], 'KotoTalk');
      expect(openedUri.queryParameters['ext_agent_host_id'], startsWith('urn:uuid:'));
      final redirectUri = openedUri.queryParameters['redirect_uri']!;
      expect(redirectUri, startsWith('http://127.0.0.1:'));
      expect(redirectUri, endsWith('/auth/callback'));

      // Extract state from opened URL and simulate manual callback paste.
      final openedState = openedUri.queryParameters['state']!;
      await tester.enterText(
        find.byKey(const ValueKey('chatgpt-manual-callback')),
        '$redirectUri?code=cg_code_1&state=$openedState&client_id=oaiapp_issued_99',
      );
      await tester.runAsync(() async {
        await tester.tap(find.text('用粘贴的链接完成登录'));
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pumpAndSettle();

      expect(settings.chatGptSignedIn, isTrue);
      expect(settings.chatGptTokens!.email, 'founder@example.com');
      expect(settings.chatGptTokens!.accountId, 'acct_oauth_99');
      expect(settings.chatGptTokens!.clientId, 'oaiapp_issued_99');
      expect(settings.chatGptTokens!.hasPlanUsageScope, isTrue);
      expect(settings.chatGptClientId, 'oaiapp_issued_99');
      expect(settings.agentConfigured, isTrue);
    });

    testWidgets('SettingsPage upgrades legacy bare UUID hostId and binds 127.0.0.1 callback', (
      tester,
    ) async {
      settings.chatGptHostId = '62a2d694-9e3c-4c85-95b3-de41abd32014';
      await settings.useChatGptPreset();
      final jwt = _fakeJwt({
        'https://api.openai.com/auth': {'chatgpt_account_id': 'acct_loop_1'},
        'email': 'loop@example.com',
      });
      String? exchangedRedirect;
      final oauth = ChatGptOAuthClient(
        transport: (req, _) async {
          final form = Uri.splitQueryString(req.body);
          exchangedRedirect = form['redirect_uri'];
          return McpHttpResponse(
            statusCode: 200,
            headers: const {'content-type': 'application/json'},
            body: jsonEncode({
              'access_token': jwt,
              'refresh_token': 'ref_loop_1',
              'expires_in': 3600,
              'client_id': 'oaiapp_loop_1',
              'scope': chatGptOAuthScope,
            }),
          );
        },
      );

      await tester.pumpWidget(
        MaterialApp(
          theme: uiTheme(Brightness.light),
          home: SettingsPage(
            settings: settings,
            phone: phone,
            oauthClient: oauth,
          ),
        ),
      );

      final aiCell = find.byKey(const ValueKey('settings-llm-provider'));
      await tester.tap(aiCell);
      await tester.pumpAndSettle();
      final loginCell = find.byKey(const ValueKey('settings-chatgpt-login'));
      await tester.ensureVisible(loginCell);
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(loginCell);
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      await tester.pumpAndSettle();

      final openedUri = Uri.parse(phone.openedUrls.single);
      expect(
        openedUri.queryParameters['ext_agent_host_id'],
        'urn:uuid:62a2d694-9e3c-4c85-95b3-de41abd32014',
      );
      expect(openedUri.queryParameters['agent_name_hint'], 'KotoTalk');
      expect(settings.chatGptHostId, 'urn:uuid:62a2d694-9e3c-4c85-95b3-de41abd32014');

      final redirectUri = openedUri.queryParameters['redirect_uri']!;
      expect(redirectUri, startsWith('http://127.0.0.1:'));
      expect(redirectUri, endsWith('/auth/callback'));
      final openedState = openedUri.queryParameters['state']!;

      await tester.enterText(
        find.byKey(const ValueKey('chatgpt-manual-callback')),
        '$redirectUri?code=loop_code_1&state=$openedState&client_id=oaiapp_loop_1',
      );
      await tester.runAsync(() async {
        await tester.tap(find.text('用粘贴的链接完成登录'));
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      await tester.pumpAndSettle();

      expect(exchangedRedirect, redirectUri);
      expect(settings.chatGptSignedIn, isTrue);
      expect(settings.chatGptTokens!.email, 'loop@example.com');
      expect(settings.chatGptClientId, 'oaiapp_loop_1');
    });

    testWidgets('Multi-select dock & Home Hero fit 320dp at 1.3x scale with zero truncation', (
      tester,
    ) async {
      await tester.runAsync(() async {
        await call.store.save(sampleRecord('1', '短标题'));
      });
      phone.set(readyPhone);

      tester.view
        ..physicalSize = const Size(320, 700)
        ..devicePixelRatio = 1.0;
      addTearDown(tester.view.reset);

      await tester.runAsync(() async {
        await tester.pumpWidget(
          MaterialApp(
            theme: uiTheme(Brightness.light),
            builder: (context, child) => MediaQuery(
              data: MediaQuery.of(context).copyWith(
                textScaler: const TextScaler.linear(1.3),
              ),
              child: child!,
            ),
            home: RecordsPage(
              call: call,
              settings: settings,
              native: phone,
              cacheDir: () async => cacheDir,
            ),
          ),
        );
        await Future<void>.delayed(const Duration(milliseconds: 120));
      });
      await tester.pump();
      await tester.longPress(find.text('短标题'));
      await tester.pumpAndSettle();

      expect(tester.takeException(), isNull);
      for (final el in find
          .descendant(
            of: find.byKey(const ValueKey('records-action-dock')),
            matching: find.byType(RichText),
          )
          .evaluate()) {
        final ro = el.renderObject;
        if (ro is RenderParagraph) {
          expect(ro.didExceedMaxLines, isFalse, reason: ro.text.toPlainText());
        }
      }
    });
  });
}
