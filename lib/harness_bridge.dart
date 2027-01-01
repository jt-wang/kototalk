import 'dart:async';
import 'dart:convert';

import 'package:flutter_agent_harness/flutter_agent_harness.dart' as fah;
import 'package:http/http.dart' as http;
import 'package:koto_meeting_notes/mcp_client.dart';

import 'llm.dart';

/// A concise verified fact or reference note surfaced by the live meeting
/// agent (backed by history lookup, MCP read-only query, or live web search).
class ResearchNote {
  const ResearchNote({
    required this.title,
    required this.finding,
    required this.sources,
    required this.atMs,
    this.verified = true,
  });

  final String title;
  final String finding;
  final List<({String label, String url})> sources;
  final int atMs;
  final bool verified;
}

/// Mobile-safe [fah.WebSearchConfig]: keyless DuckDuckGo out of the box,
/// 6-second request timeout, 4 results max, and strict page byte/char caps so
/// web pages never stall a live call or bloat memory.
fah.WebSearchConfig kotoWebSearchConfig({http.Client? httpClient}) =>
    fah.WebSearchConfig(
      providers: const ['auto'],
      httpClient: httpClient,
      timeout: const Duration(seconds: 6),
      maxResults: 4,
      maxFetchBytes: 128 * 1024,
      maxFetchChars: 8000,
    );

/// Minimal model descriptor passed to `fah.Agent` (real routing lives in
/// KotoTalk's [LlmClient] via [KotoLlmStreamBridge]).
fah.Model kotoHarnessModel(String modelId, {int contextWindow = 32000}) =>
    fah.Model(
      id: modelId,
      name: modelId,
      api: 'openai-completions',
      provider: 'kototalk',
      baseUrl: '',
      contextWindow: contextWindow,
      maxTokens: 2048,
    );

/// Converts KotoTalk's [LlmClient] (domestic Chinese providers, OpenAI, custom
/// endpoints, and official Sign in with ChatGPT) into a `flutter_agent_harness`
/// [fah.StreamFunction] obeying the errors-as-events contract.
class KotoLlmStreamBridge {
  KotoLlmStreamBridge({
    required this.client,
    required this.onUsage,
    required this.onError,
    required this.allowed,
  });

  final LlmClient client;
  final void Function(String model, int input, int output) onUsage;
  final void Function(LlmException e) onError;
  final bool Function() allowed;

  fah.AssistantMessageEventStream call(
    fah.Model model,
    fah.Context context, {
    fah.CancelToken? cancelToken,
  }) {
    final stream = _KotoEventStream();
    unawaited(_drive(stream, model, context, cancelToken));
    return stream;
  }

  Future<void> _drive(
    fah.AssistantMessageEventStream stream,
    fah.Model model,
    fah.Context context,
    fah.CancelToken? cancelToken,
  ) async {
    final now = DateTime.now();
    fah.AssistantMessage emptyMsg(
      fah.StopReason reason, {
      String? errorMessage,
    }) => fah.AssistantMessage(
      content: const [],
      api: model.api,
      provider: model.provider,
      model: model.id,
      usage: fah.Usage.zero,
      stopReason: reason,
      errorMessage: errorMessage,
      timestamp: now,
    );

    if ((cancelToken?.isCancelled ?? false) || !allowed()) {
      final msg = emptyMsg(fah.StopReason.aborted);
      stream.push(fah.ErrorEvent(reason: fah.StopReason.aborted, error: msg));
      stream.end();
      return;
    }

    stream.push(fah.StartEvent(partial: emptyMsg(fah.StopReason.stop)));

    final messages = _toWireMessages(context);
    final tools = _toWireTools(context.tools);

    try {
      final reply = await client.chat(messages, tools: tools);
      if ((cancelToken?.isCancelled ?? false) || !allowed()) {
        final msg = emptyMsg(fah.StopReason.aborted);
        stream.push(fah.ErrorEvent(reason: fah.StopReason.aborted, error: msg));
        stream.end();
        return;
      }
      onUsage(client.model, reply.inputTokens, reply.outputTokens);
      final blocks = <fah.ContentBlock>[
        if (reply.text.isNotEmpty) fah.TextContent(text: reply.text),
        for (final c in reply.calls)
          fah.ToolCall(
            id: c.id.isNotEmpty ? c.id : 'call_${c.name}',
            name: c.name,
            arguments: Map<String, dynamic>.from(c.args),
          ),
      ];
      final stopReason = reply.calls.isNotEmpty
          ? fah.StopReason.toolUse
          : fah.StopReason.stop;
      final doneMsg = fah.AssistantMessage(
        content: blocks,
        api: model.api,
        provider: model.provider,
        model: client.model,
        usage: fah.Usage(
          input: reply.inputTokens,
          output: reply.outputTokens,
          cacheRead: 0,
          cacheWrite: 0,
          totalTokens: reply.inputTokens + reply.outputTokens,
          cost: const fah.UsageCost(),
        ),
        stopReason: stopReason,
        timestamp: DateTime.now(),
      );
      stream.push(fah.DoneEvent(reason: stopReason, message: doneMsg));
    } on LlmException catch (e) {
      onError(e);
      final msg = emptyMsg(fah.StopReason.error, errorMessage: e.code);
      stream.push(fah.ErrorEvent(reason: fah.StopReason.error, error: msg));
    } catch (e) {
      onError(LlmException('bad_response', detail: '$e'));
      final msg = emptyMsg(fah.StopReason.error, errorMessage: '$e');
      stream.push(fah.ErrorEvent(reason: fah.StopReason.error, error: msg));
    } finally {
      stream.end();
    }
  }

  static List<Map<String, Object?>> _toWireMessages(fah.Context context) {
    final out = <Map<String, Object?>>[];
    final sys = context.systemPrompt;
    if (sys != null && sys.trim().isNotEmpty) {
      out.add({'role': 'system', 'content': sys});
    }
    for (final m in context.messages) {
      if (m is fah.UserMessage) {
        final content = m.content;
        final text = content is String
            ? content
            : content is List
            ? content.whereType<fah.TextContent>().map((b) => b.text).join('\n')
            : '$content';
        out.add({'role': 'user', 'content': text});
      } else if (m is fah.AssistantMessage) {
        final text = m.content
            .whereType<fah.TextContent>()
            .map((b) => b.text)
            .join('\n');
        final calls = m.content.whereType<fah.ToolCall>().toList();
        out.add({
          'role': 'assistant',
          'content': text,
          if (calls.isNotEmpty)
            'tool_calls': [
              for (final c in calls)
                {
                  'id': c.id,
                  'type': 'function',
                  'function': {
                    'name': c.name,
                    'arguments': jsonEncode(c.arguments),
                  },
                },
            ],
        });
      } else if (m is fah.ToolResultMessage) {
        final text = m.content
            .whereType<fah.TextContent>()
            .map((b) => b.text)
            .join('\n');
        out.add({
          'role': 'tool',
          'tool_call_id': m.toolCallId,
          'content': text,
        });
      }
    }
    return out;
  }

  static List<Map<String, Object?>> _toWireTools(List<fah.Tool>? tools) {
    if (tools == null || tools.isEmpty) return const [];
    return [
      for (final t in tools)
        {
          'type': 'function',
          'function': {
            'name': t.name,
            'description': t.description,
            'parameters': t.parameters,
          },
        },
    ];
  }
}

/// Wraps KotoTalk's existing Streamable HTTP [McpClient] as a read-only
/// `flutter_agent_harness` [fah.AgentTool] with strict timeout & result caps.
fah.AgentTool kotoMcpQueryTool({
  required List<McpServerConfig> servers,
  required Future<String?> Function(McpServerConfig server)? readToken,
  McpTransport? transport,
  int maxChars = 4000,
  Duration timeout = const Duration(seconds: 6),
}) {
  final enabled = [
    for (final s in servers)
      if (s.enabled) s,
  ];
  final serverSummary = enabled
      .map((s) => '${s.id} (${s.displayName})')
      .join(', ');
  return fah.AgentTool(
    name: 'query_mcp',
    label: '查询外部 MCP 资料',
    tier: fah.ApprovalTier.read,
    description:
        'Read context from a user-configured external MCP server '
        '(available: $serverSummary). Supports listing tools or calling a '
        'read-only tool. Use only when external workspace docs/CRM/calendar '
        'may clarify what is being discussed.',
    parameters: const {
      'type': 'object',
      'properties': {
        'server_id': {
          'type': 'string',
          'description': 'Target MCP server id. Defaults to the first enabled server.',
        },
        'action': {
          'type': 'string',
          'enum': ['list_tools', 'call_tool'],
          'description': 'Either list_tools or call_tool.',
        },
        'tool_name': {
          'type': 'string',
          'description': 'MCP tool name when action is call_tool.',
        },
        'arguments': {
          'type': 'object',
          'description': 'Arguments passed to the MCP tool.',
        },
      },
      'required': ['action'],
    },
    execute: (args, cancelToken, _) async {
      if (cancelToken?.isCancelled ?? false) {
        return fah.ToolExecutionResult.text('Cancelled.');
      }
      if (enabled.isEmpty) {
        return fah.ToolExecutionResult.text('No MCP servers are enabled.');
      }
      final requestedId = '${args['server_id'] ?? ''}'.trim();
      final server = requestedId.isEmpty
          ? enabled.first
          : enabled.where((s) => s.id == requestedId).firstOrNull;
      if (server == null) {
        return fah.ToolExecutionResult.text(
          'Unknown MCP server id "$requestedId". Available: $serverSummary',
        );
      }
      final action = '${args['action'] ?? 'list_tools'}'.trim();
      final token = readToken == null ? null : await readToken(server);
      final client = McpHttpClient(
        url: server.url,
        bearerToken: token,
        transport: transport,
        timeout: timeout,
      );
      try {
        if (action == 'list_tools') {
          final tools = await client.listTools();
          final text = jsonEncode([
            for (final t in tools)
              {'name': t.name, 'description': t.description},
          ]);
          return fah.ToolExecutionResult.text(_capText(text, maxChars));
        }
        final toolName = '${args['tool_name'] ?? server.defaultTool}'.trim();
        if (toolName.isEmpty) {
          return fah.ToolExecutionResult.text(
            'Missing tool_name for call_tool.',
          );
        }
        final rawArgs = args['arguments'];
        final callArgs = rawArgs is Map
            ? Map<String, Object?>.from(rawArgs)
            : const <String, Object?>{};
        final result = await client.callTool(toolName, callArgs);
        return fah.ToolExecutionResult.text(_capText(result.text, maxChars));
      } on McpException catch (e) {
        return fah.ToolExecutionResult.text('MCP error: ${e.message}');
      } catch (e) {
        return fah.ToolExecutionResult.text('MCP error: $e');
      }
    },
  );
}

String _capText(String text, int maxChars) => text.length <= maxChars
    ? text
    : '${text.substring(0, maxChars)}\n(truncated)';

/// Wraps [fah.AssistantMessageEventStream] so `await for` early-return on
/// `DoneEvent`/`ErrorEvent` does not stall inside `FakeAsync` / `testWidgets`
/// (Dart 3.13's `StreamController.cancel()` future can wait past
/// `flushMicrotasks()` on early exit). The underlying subscription is still
/// cancelled immediately; the controller has no `onCancel` hook.
class _KotoEventStream extends fah.AssistantMessageEventStream {
  @override
  StreamSubscription<fah.AssistantMessageEvent> listen(
    void Function(fah.AssistantMessageEvent event)? onData, {
    Function? onError,
    void Function()? onDone,
    bool? cancelOnError,
  }) {
    return _ImmediateCancelSubscription(
      super.listen(
        onData,
        onError: onError,
        onDone: onDone,
        cancelOnError: cancelOnError,
      ),
    );
  }
}

class _ImmediateCancelSubscription<T> implements StreamSubscription<T> {
  _ImmediateCancelSubscription(this._inner);
  final StreamSubscription<T> _inner;

  @override
  Future<void> cancel() {
    unawaited(_inner.cancel());
    return Future<void>.value();
  }

  @override
  Future<E> asFuture<E>([E? futureValue]) => _inner.asFuture(futureValue);

  @override
  bool get isPaused => _inner.isPaused;

  @override
  void onData(void Function(T data)? handleData) => _inner.onData(handleData);

  @override
  void onDone(void Function()? handleDone) => _inner.onDone(handleDone);

  @override
  void onError(Function? handleError) => _inner.onError(handleError);

  @override
  void pause([Future<void>? resumeSignal]) => _inner.pause(resumeSignal);

  @override
  void resume() => _inner.resume();
}
