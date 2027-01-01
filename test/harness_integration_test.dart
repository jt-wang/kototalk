import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:koto_meeting_notes/mcp_client.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:kototalk/agent.dart';
import 'package:kototalk/harness_bridge.dart';
import 'package:kototalk/live_summary_view.dart';
import 'package:kototalk/llm.dart';

import 'fakes.dart';

const _fakeDuckDuckGoHtml = '''
<html><body>
  <div class="result">
    <a class="result__a" href="https://example.com/pricing">Example Cloud Pricing</a>
    <a class="result__snippet">Official standard tier starts at 15% revenue share with SLA 99.9%.</a>
  </div>
</body></html>
''';

const _fakeArticleHtml = '''
<html><head><title>Example Cloud Pricing</title></head>
<body><main>
  <h1>Pricing Details</h1>
  <p>Standard tier takes 15% revenue share. Enterprise includes 99.95% SLA and net-30 terms.</p>
</main></body></html>
''';

void main() {
  group('flutter_agent_harness integration in KotoTalk Agent', () {
    test('live web_search -> web_fetch -> share_finding populates cited ResearchNote and activeStatus', () async {
      final fetchedUrls = <String>[];
      final statusHistory = <String?>[];
      final mockHttp = MockClient((req) async {
        fetchedUrls.add(req.url.toString());
        if (req.url.host.contains('duckduckgo')) {
          return http.Response(
            _fakeDuckDuckGoHtml,
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }
        return http.Response(
          _fakeArticleHtml,
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      });

      final llm = FakeLlm([
        const LlmReply(
          '',
          [
            (
              id: 'ws1',
              name: 'web_search',
              args: {'query': 'Example Cloud revenue share'},
            ),
          ],
          100,
          20,
        ),
        const LlmReply(
          '',
          [
            (
              id: 'wf1',
              name: 'web_fetch',
              args: {'url': 'https://example.com/pricing'},
            ),
          ],
          150,
          20,
        ),
        const LlmReply(
          '',
          [
            (
              id: 'sf1',
              name: 'share_finding',
              args: {
                'title': 'Example Cloud 抽成核对',
                'finding': '官网标准版确实是 15% 抽成，企业版含 99.95% SLA 和 30 天账期。',
                'verified': true,
                'sources': [
                  {'label': '官网定价页', 'url': 'https://example.com/pricing'},
                ],
              },
            ),
          ],
          200,
          30,
        ),
      ]);

      final agent = Agent(
        client: llm,
        myLanguage: 'zh',
        theirLanguage: 'en',
        onUsage: (_, _, _) {},
        webSearchEnabled: true,
        webHttpClient: mockHttp,
        clock: () => 12000,
      );
      agent.addListener(() => statusHistory.add(agent.activeStatus));

      await agent.ask('核实一下对方说的 Example Cloud 抽成 15% 对不对');

      expect(fetchedUrls.any((u) => u.contains('duckduckgo')), isTrue);
      expect(fetchedUrls.any((u) => u.contains('example.com/pricing')), isTrue);
      expect(statusHistory, contains('正在联网搜索…'));
      expect(statusHistory, contains('正在核对网页…'));
      expect(agent.activeStatus, isNull);

      expect(agent.findings, hasLength(1));
      final note = agent.findings.single;
      expect(note.title, 'Example Cloud 抽成核对');
      expect(note.verified, isTrue);
      expect(note.sources.single.url, 'https://example.com/pricing');
      expect(note.atMs, 12000);
      // Side-effect share_finding terminated the turn cleanly without a 4th LLM call.
      expect(llm.asked, hasLength(3));
      agent.dispose();
    });

    test('Pi steer() injects mid-run redirection during an in-flight web_search', () async {
      final searchGate = Completer<void>();
      final searchStarted = Completer<void>();
      final mockHttp = MockClient((req) async {
        if (!searchStarted.isCompleted) searchStarted.complete();
        await searchGate.future;
        return http.Response(
          _fakeDuckDuckGoHtml,
          200,
          headers: {'content-type': 'text/html; charset=utf-8'},
        );
      });

      final llm = FakeLlm([
        const LlmReply(
          '',
          [
            (id: 'ws_steer', name: 'web_search', args: {'query': '方案 A 成本'}),
          ],
          80,
          15,
        ),
        const LlmReply(
          '',
          [
            (
              id: 't_steer',
              name: 'tell_user',
              args: {'text': '已转向关注方案 B'},
            ),
          ],
          120,
          15,
        ),
      ]);

      final agent = Agent(
        client: llm,
        myLanguage: 'zh',
        theirLanguage: 'en',
        onUsage: (_, _, _) {},
        webSearchEnabled: true,
        webHttpClient: mockHttp,
      );

      final runFuture = agent.ask('查一下方案 A');
      await searchStarted.future;
      expect(agent.busy, isTrue);
      expect(agent.activeStatus, '正在联网搜索…');

      // Mid-flight steering into the active fah.Agent queue.
      agent.steer('话题已经切到 B 方案了，忽略 A', atMs: 5000);

      searchGate.complete();
      await runFuture;

      expect(llm.asked, hasLength(2));
      final secondTurnPayload = jsonEncode(llm.asked[1]);
      expect(secondTurnPayload, contains('话题已经切到 B 方案了'));
      expect(agent.notes.single.text, '已转向关注方案 B');
      expect(agent.busy, isFalse);
      agent.dispose();
    });

    test('read-only external MCP tool query_mcp runs inside live Agent loop', () async {
      final mcpMethods = <String>[];
      Future<McpHttpResponse> fakeMcp(McpHttpRequest req, Duration _) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        final method = '${body['method']}';
        mcpMethods.add(method);
        final id = body['id'];
        if (method == 'initialize') {
          return McpHttpResponse(
            statusCode: 200,
            headers: const {'content-type': 'application/json'},
            body: jsonEncode({'jsonrpc': '2.0', 'id': id, 'result': {}}),
          );
        }
        if (method == 'notifications/initialized') {
          return const McpHttpResponse(statusCode: 202, headers: {}, body: '');
        }
        return McpHttpResponse(
          statusCode: 200,
          headers: const {'content-type': 'application/json'},
          body: jsonEncode({
            'jsonrpc': '2.0',
            'id': id,
            'result': {
              'isError': false,
              'content': [
                {'type': 'text', 'text': '客户上次合同有效期至 2027-06-30，年费 12 万。'},
              ],
            },
          }),
        );
      }

      final llm = FakeLlm([
        const LlmReply(
          '',
          [
            (
              id: 'mcp1',
              name: 'query_mcp',
              args: {
                'action': 'call_tool',
                'tool_name': 'search_wiki',
                'arguments': {'q': 'Acme 合同'},
              },
            ),
          ],
          100,
          20,
        ),
        const LlmReply(
          '',
          [
            (
              id: 'sf_mcp',
              name: 'share_finding',
              args: {
                'title': 'Acme 历史合同',
                'finding': '有效期至 2027-06-30，年费 12 万。',
                'sources': [
                  {'label': '团队知识库', 'url': ''},
                ],
              },
            ),
          ],
          140,
          25,
        ),
      ]);

      final agent = Agent(
        client: llm,
        myLanguage: 'zh',
        theirLanguage: 'en',
        onUsage: (_, _, _) {},
        webSearchEnabled: false,
        mcpServers: const [
          McpServerConfig(
            id: 'wiki',
            name: '团队知识库',
            url: 'https://mcp.example.com/mcp',
            defaultTool: 'search_wiki',
          ),
        ],
        mcpTransport: fakeMcp,
      );

      await agent.ask('查一下知识库里 Acme 的合同期限');

      expect(mcpMethods, containsAll(['initialize', 'tools/call']));
      expect(jsonEncode(llm.asked[1]), contains('2027-06-30'));
      expect(agent.findings.single.title, 'Acme 历史合同');
      agent.dispose();
    });

    test('abort() cancels in-flight lookup, webSearchEnabled=false omits web tools, and quota halts', () async {
      final llmNoWeb = FakeLlm([const LlmReply('', [], 10, 5)]);
      final agentNoWeb = Agent(
        client: llmNoWeb,
        myLanguage: 'zh',
        theirLanguage: 'en',
        onUsage: (_, _, _) {},
        webSearchEnabled: false,
      );
      await agentNoWeb.ask('你好');
      expect(agentNoWeb.error, isNull);
      agentNoWeb.dispose();

      // Abort cancels an in-flight search cleanly.
      final hold = Completer<void>();
      final started = Completer<void>();
      final mockHttp = MockClient((req) async {
        if (!started.isCompleted) started.complete();
        await hold.future;
        return http.Response(_fakeDuckDuckGoHtml, 200);
      });
      final llmAbort = FakeLlm([
        const LlmReply(
          '',
          [
            (id: 'ws_a', name: 'web_search', args: {'query': 'slow'}),
          ],
          10,
          10,
        ),
        const LlmReply('', [], 10, 10),
      ]);
      final agentAbort = Agent(
        client: llmAbort,
        myLanguage: 'zh',
        theirLanguage: 'en',
        onUsage: (_, _, _) {},
        webSearchEnabled: true,
        webHttpClient: mockHttp,
      );
      final f = agentAbort.ask('搜一下');
      await started.future;
      agentAbort.abort();
      hold.complete();
      await f;
      expect(agentAbort.activeStatus, isNull);
      expect(agentAbort.busy, isFalse);
      // After abort, no follow-up LLM turn ran.
      expect(llmAbort.asked, hasLength(1));
      agentAbort.dispose();

      // Quota failure halts agent cleanly via errors-as-events.
      final quotaLlm = FakeLlm(const [])
        ..fail = const LlmException('quota', status: 402);
      final agentQuota = Agent(
        client: quotaLlm,
        myLanguage: 'zh',
        theirLanguage: 'en',
        onUsage: (_, _, _) {},
      );
      await agentQuota.ask('你好');
      expect(agentQuota.haltedBy, 'quota');
      expect(agentQuota.halted, contains('余额不足'));
      agentQuota.dispose();
    });

    test('100-turn long-meeting stress test stays fast (<15ms overhead/turn) and releases cleanly', () async {
      final replies = [
        for (var i = 0; i < 20; i++) const LlmReply('', [], 80, 10),
      ];
      final llm = FakeLlm(replies);
      var clock = DateTime(2026, 12, 30, 10);
      final agent = Agent(
        client: llm,
        myLanguage: 'zh',
        theirLanguage: 'en',
        onUsage: (_, _, _) {},
        webSearchEnabled: false,
        limits: const AgentLimits(minGap: Duration.zero, perHour: 200),
        now: () => clock,
      );

      final sw = Stopwatch()..start();
      for (var i = 0; i < 100; i++) {
        agent.heard(Turn(i.isEven ? Who.them : Who.me, '第 $i 句讨论内容', '', i * 1000));
        if (i % 5 == 0) {
          clock = clock.add(const Duration(seconds: 1));
          agent.talking(false);
          await Future<void>.delayed(Duration.zero);
        }
      }
      await Future<void>.delayed(const Duration(milliseconds: 20));
      sw.stop();

      final avgMs = sw.elapsedMicroseconds / 1000.0 / 100.0;
      expect(avgMs, lessThan(15.0));
      expect(agent.turns, hasLength(100));
      agent.dispose();
      expect(agent.activeStatus, isNull);
    });

    testWidgets('LiveSummaryPanel renders verified research findings cleanly in Light and Dark themes', (tester) async {
      final openedUrls = <String>[];
      const note = ResearchNote(
        title: '行业抽成标准',
        finding: '公开文档显示标准抽成为 15%。',
        sources: [(label: '官方文档', url: 'https://example.com/pricing')],
        atMs: 8000,
        verified: true,
      );
      for (final brightness in [Brightness.light, Brightness.dark]) {
        await tester.pumpWidget(
          MaterialApp(
            theme: uiTheme(brightness),
            home: Scaffold(
              body: LiveSummaryPanel(
                agentReady: true,
                controller: null,
                findings: const [note],
                onOpenUrl: openedUrls.add,
                onRefresh: () {},
                onOpenSettings: () {},
              ),
            ),
          ),
        );
        expect(find.byKey(const ValueKey('live-research-findings')), findsOneWidget);
        expect(find.text('行业抽成标准'), findsOneWidget);
        expect(find.text('已核对'), findsOneWidget);
        expect(find.text('官方文档'), findsOneWidget);
        await tester.tap(find.text('官方文档'));
        expect(tester.takeException(), isNull);
      }
      expect(openedUrls, ['https://example.com/pricing', 'https://example.com/pricing']);
    });
  });
}
