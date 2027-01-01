import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:koto_meeting_notes/mcp_client.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_voice/fake.dart';
import 'package:kototalk/agent.dart';
import 'package:kototalk/brand_icon.dart';
import 'package:kototalk/call.dart';
import 'package:kototalk/connectors_catalog.dart';
import 'package:kototalk/licenses.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/mcp_ui.dart';
import 'package:kototalk/native.dart';
import 'package:kototalk/onboarding.dart';
import 'package:kototalk/pages.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:kototalk/speech_providers.dart';

import 'fakes.dart';

void main() {
  test('catalog parity: 16 speech presets, 24 LLM presets, 12 MCP connectors', () {
    expect(speechPresets.length, 16);
    expect(llmPresets.length, 24);
    expect(connectorPresets.length, 12);
    expect(speechPresetById('siliconflow').sharedLlmPresetId, 'siliconflow');
    expect(llmPresetById('dashscope')?.id, 'qwen_cn');
    expect(llmPresetById('volcengine')?.id, 'doubao');
    expect(llmMetaFor('anthropic').apiKind, 'anthropic');
    expect(llmMetaFor('ollama').keyOptional, isTrue);
    expect(
      filterConnectorPresets('飞书').map((c) => c.id),
      containsAll(['feishu', 'lark']),
    );
    expect(connectorPresetById('feishu')?.name, '飞书');
  });

  test('encodePcm16Wav produces valid 44-byte RIFF/WAVE header', () {
    final pcm = Uint8List(3200);
    final wav = encodePcm16Wav(pcm);
    expect(wav.length, 3244);
    expect(String.fromCharCodes(wav.sublist(0, 4)), 'RIFF');
    expect(String.fromCharCodes(wav.sublist(8, 12)), 'WAVE');
    expect(String.fromCharCodes(wav.sublist(36, 40)), 'data');
    final bd = ByteData.sublistView(wav);
    expect(bd.getUint32(24, Endian.little), 16000);
    expect(bd.getUint16(22, Endian.little), 1);
    expect(bd.getUint32(40, Endian.little), 3200);
  });

  test('ChunkedHttpSttSession uploads multipart WAV and parses transcript', () async {
    var requests = 0;
    final mock = MockClient((req) async {
      requests++;
      expect(req.headers['authorization'], 'Bearer sk-test');
      return http.Response(
        jsonEncode({'text': '下周二先发内测。'}),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final session = ChunkedHttpSttSession(
      preset: speechPresetById('siliconflow'),
      apiKey: 'sk-test',
      hasConsent: () => true,
      client: mock,
      chunkDurationMs: 300,
    );
    final texts = <String>[];
    final sub = session.events.listen((e) {
      if (e.text.isNotEmpty) texts.add(e.text);
    });
    await session.start();
    // 300 ms non-silent speech signal so VoxtSpeechGate allows upload.
    final speech = ByteData(9600);
    for (var i = 0; i < 4800; i++) {
      speech.setInt16(i * 2, (i.isEven ? 6000 : -6000), Endian.little);
    }
    session.sendPcm(speech.buffer.asUint8List());
    await Future<void>.delayed(const Duration(milliseconds: 50));
    await session.finish();
    await sub.cancel();
    await session.dispose();
    expect(requests, 1);
    expect(texts, ['下周二先发内测。']);
  });

  test('Anthropic adapter translates /v1/messages tool calls cleanly', () async {
    final mock = MockClient((req) async {
      expect(req.url.path, endsWith('/v1/messages'));
      expect(req.headers['x-api-key'], 'sk-ant');
      expect(req.headers['anthropic-version'], '2023-06-01');
      return http.Response(
        jsonEncode({
          'content': [
            {'type': 'text', 'text': '收到'},
            {
              'type': 'tool_use',
              'id': 'tu_1',
              'name': 'tell_user',
              'input': {'text': '排期冲突'},
            },
          ],
          'usage': {'input_tokens': 12, 'output_tokens': 8},
        }),
        200,
        headers: {'content-type': 'application/json'},
      );
    });
    final client = OpenAiCompatibleClient(
      baseUrl: 'https://api.anthropic.com/v1',
      apiKey: 'sk-ant',
      model: 'claude-haiku-5-5',
      apiKind: 'anthropic',
      client: mock,
    );
    final reply = await client.chat(const [
      {'role': 'system', 'content': 'helper'},
      {'role': 'user', 'content': 'hi'},
    ]);
    expect(reply.text, '收到');
    expect(reply.calls.single.name, 'tell_user');
    expect(reply.calls.single.args['text'], '排期冲突');
    expect(reply.inputTokens, 12);
    expect(reply.outputTokens, 8);
    client.close();
  });

  test('Agent propose_action waits for explicit user approval before calling MCP', () async {
    var toolCalls = 0;
    Future<McpHttpResponse> transport(McpHttpRequest req, Duration _) async {
      final body = jsonDecode(req.body) as Map<String, dynamic>;
      final method = body['method'];
      if (method == 'initialize') {
        return McpHttpResponse(
          statusCode: 200,
          headers: const {'mcp-session-id': 's1'},
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': body['id'],
            'result': {'protocolVersion': '2025-03-26', 'capabilities': {}},
          }),
        );
      }
      if (method == 'tools/call') {
        toolCalls++;
        return McpHttpResponse(
          statusCode: 200,
          headers: const {},
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': body['id'],
            'result': {
              'content': [
                {'type': 'text', 'text': '已创建 LIN-42'},
              ],
            },
          }),
        );
      }
      return const McpHttpResponse(statusCode: 200, headers: {}, body: '{}');
    }

    final llm = _QueuedLlm([
      const LlmReply(
        '',
        [
          (
            id: 'c1',
            name: 'propose_action',
            args: {
              'server_id': 'linear',
              'tool_name': 'create_issue',
              'title': '更新内测排期',
              'summary': '把导出功能调整到下周四',
              'arguments': {'title': '调整导出排期'},
            },
          ),
        ],
        10,
        10,
      ),
      const LlmReply('好的', [], 5, 5),
    ]);

    final agent = Agent(
      client: llm,
      myLanguage: 'zh',
      theirLanguage: 'zh',
      onUsage: (_, _, _) {},
      mcpServers: const [
        McpServerConfig(
          id: 'linear',
          name: 'Linear',
          url: 'https://mcp.linear.app/mcp',
          defaultTool: 'create_issue',
        ),
      ],
      mcpTransport: transport,
    );

    agent.ask('帮我建个排期待办');
    for (var i = 0; i < 40 && agent.busy; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(agent.pendingActions.length, 1);
    expect(agent.pendingActions.single.state, ActionState.pending);
    expect(toolCalls, 0);

    await agent.approveAction(agent.pendingActions.single.id);
    expect(toolCalls, 1);
    expect(agent.pendingActions.single.state, ActionState.done);
    expect(agent.pendingActions.single.result, contains('LIN-42'));
    agent.dispose();
  });

  testWidgets('OnboardingFlowPage walks 6 steps and saves mic mode', (tester) async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    expect(settings.shouldShowOnboarding, isTrue);

    final dir = Directory.systemTemp.createTempSync('koto_ob_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final phone = FakePhone(const NativeState(mic: true, notifications: true));
    final call = Call(
      engine: FakeEngine(),
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (_, _, ctx) => FakeStt(ctx),
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => _QueuedLlm(const []),
    );
    addTearDown(call.dispose);
    var finished = false;
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: OnboardingFlowPage(
          native: phone,
          settings: settings,
          call: call,
          onFinished: () => finished = true,
        ),
      ),
    );
    expect(find.text('KotoTalk'), findsOneWidget);
    expect(find.text('开始设置'), findsOneWidget);

    // Step 1 -> Step 2
    await tester.tap(find.byKey(const ValueKey('onboarding-primary-btn')));
    await tester.pumpAndSettle();
    expect(find.text('选择声音来源'), findsOneWidget);

    // Step 2 -> Step 3 (persists CaptureMode.mic)
    await tester.tap(find.byKey(const ValueKey('onboarding-primary-btn')));
    await tester.pumpAndSettle();
    expect(settings.captureMode, CaptureMode.mic);
    expect(find.text('连接语音与 AI'), findsOneWidget);

    // Step 3 -> Step 4 -> Step 5 -> Step 6 -> Finish
    await tester.tap(find.byKey(const ValueKey('onboarding-primary-btn')));
    await tester.pumpAndSettle();
    expect(find.text('记忆与连接器'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('onboarding-primary-btn')));
    await tester.pumpAndSettle();
    expect(find.text('现场试一句'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('onboarding-primary-btn')));
    await tester.pumpAndSettle();
    expect(find.text('按需开启'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('onboarding-primary-btn')));
    await tester.pumpAndSettle();
    expect(finished, isTrue);
    expect(settings.onboardingCompleted, isTrue);
    expect(settings.shouldShowOnboarding, isFalse);
  });

  testWidgets('HomePage mic mode works without Shizuku', (tester) async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    await settings.setCaptureMode(CaptureMode.mic);
    await settings.setSpeechProvider(
      preset: 'siliconflow',
      key: 'sk-test',
    );
    await settings.setConsent(true);
    await settings.setTranslate(false);
    final dir = Directory.systemTemp.createTempSync('koto_home_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final phone = FakePhone(const NativeState(mic: true, notifications: true));
    final call = Call(
      engine: FakeEngine(),
      settings: settings,
      apps: fakeApps(),
      kit: FakeVoiceKit(),
      store: CallStore(dir),
      newStt: (_, _, ctx) => FakeStt(ctx),
      newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
      newLlm: (_) => _QueuedLlm(const []),
    );
    addTearDown(call.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: HomePage(native: phone, settings: settings, call: call),
      ),
    );
    await tester.pump();
    expect(find.text('需要安装 Shizuku'), findsNothing);
    expect(find.text('开始记录'), findsOneWidget);
  });

  testWidgets('McpServersPage lists 12 curated Voxt connectors', (tester) async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: McpServersPage(settings: settings),
      ),
    );
    expect(find.text('常用连接器（12 家）'), findsOneWidget);
    expect(find.byKey(const ValueKey('mcp-preset-notion')), findsOneWidget);
    expect(find.byKey(const ValueKey('mcp-preset-feishu')), findsOneWidget);
    expect(find.byKey(const ValueKey('mcp-preset-linear')), findsOneWidget);
  });

  test('brandAssetIdFor maps all aliases and returns null for custom', () {
    expect(brandAssetIdFor('qwen_cn'), 'aliyun');
    expect(brandAssetIdFor('dashscope'), 'aliyun');
    expect(brandAssetIdFor('doubao'), 'volcengine');
    expect(brandAssetIdFor('chatgpt'), 'openai');
    expect(brandAssetIdFor('feishu'), 'feishu');
    expect(brandAssetIdFor('custom'), isNull);
    expect(brandAssetIdFor(''), isNull);
    expect(thirdPartyTrademarkNotices.length, 35);
    expect(bundledOpenSourceLicenses.map((l) => l.id), containsAll([
      'kototalk',
      'kotocore',
      'voxt',
      'shizuku_api',
      'gtcrn',
      'flutter_agent_harness',
    ]));
  });

  testWidgets('OpenSourceLicensesPage filters, opens detail and 35 trademarks', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: const OpenSourceLicensesPage(),
      ),
    );
    expect(find.text('开源组件（6）'), findsOneWidget);

    await tester.tap(find.byKey(const ValueKey('license-row-voxt')));
    await tester.pumpAndSettle();
    expect(find.text('复制许可全文'), findsOneWidget);
    expect(find.textContaining('SGLang-Omni Team'), findsWidgets);

    await tester.pageBack();
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), 'gtcrn');
    await tester.pump();
    expect(find.byKey(const ValueKey('license-row-gtcrn')), findsOneWidget);
    expect(find.byKey(const ValueKey('license-row-voxt')), findsNothing);

    await tester.enterText(find.byType(TextField), '');
    await tester.pump();
    final tmRow = find.byKey(const ValueKey('license-trademarks'));
    await tester.scrollUntilVisible(
      tmRow,
      300,
      scrollable: find.descendant(
        of: find.byType(ListView),
        matching: find.byType(Scrollable),
      ).first,
    );
    await tester.ensureVisible(tmRow);
    await tester.pumpAndSettle();
    expect(find.text('35 家'), findsOneWidget);
    await tester.tap(tmRow);
    await tester.pumpAndSettle();
    expect(find.text('品牌与权利人（35）'), findsOneWidget);
  });

  testWidgets('SettingsPage opens OpenSourceLicensesPage', (tester) async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: SettingsPage(settings: settings, phone: FakePhone()),
      ),
    );
    final row = find.byKey(const ValueKey('settings-open-source-licenses'));
    await tester.scrollUntilVisible(row, 400);
    await tester.ensureVisible(row);
    await tester.pumpAndSettle();
    expect(find.text('Jingtao Wang'), findsOneWidget);
    expect(find.text('https://jingtao.io'), findsOneWidget);
    await tester.tap(row);
    await tester.pumpAndSettle();
    expect(find.text('开源许可与商标声明'), findsOneWidget);
  });
}

class _QueuedLlm implements LlmClient {
  _QueuedLlm(this.replies);
  final List<LlmReply> replies;
  var _i = 0;

  @override
  String get model => 'fake-llm';

  @override
  Future<LlmReply> chat(
    List<Map<String, Object?>> messages, {
    List<Map<String, Object?>> tools = const [],
    Map<String, Object?>? responseFormat,
  }) async {
    if (_i >= replies.length) return const LlmReply('', [], 0, 0);
    return replies[_i++];
  }

  @override
  void close() {}
}
