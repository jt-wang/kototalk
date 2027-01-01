import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:koto_meeting_notes/summary_mindmap.dart';

import 'agent.dart';
import 'llm.dart';
import 'memory.dart';

/// One action item captured in a rolling live meeting summary.
class LiveActionItem {
  const LiveActionItem({required this.task, this.owner, this.due});
  final String task;
  final String? owner;
  final String? due;
}

/// WeChat Yuanbao-style rolling meeting summary updated during an active
/// conversation (works uniformly for offline mic, headset, VoIP, and calls).
class LiveMeetingSummary {
  const LiveMeetingSummary({
    required this.topic,
    required this.keyPoints,
    required this.decisions,
    required this.actionItems,
    required this.openQuestions,
    required this.suggestedQuestions,
    required this.turnCount,
    required this.updatedAt,
    required this.model,
  });

  final String topic;
  final List<String> keyPoints;
  final List<String> decisions;
  final List<LiveActionItem> actionItems;
  final List<String> openQuestions;

  /// Smart follow-up questions or watchouts tailored to the user's memory
  /// profile and what is happening in the conversation right now.
  final List<String> suggestedQuestions;

  final int turnCount;
  final DateTime updatedAt;
  final String model;

  bool get isEmpty =>
      topic.isEmpty &&
      keyPoints.isEmpty &&
      decisions.isEmpty &&
      actionItems.isEmpty &&
      openQuestions.isEmpty &&
      suggestedQuestions.isEmpty;

  Map<String, Object?> toJson() => {
    'topic': topic,
    'key_points': keyPoints,
    'decisions': decisions,
    'action_items': [
      for (final a in actionItems)
        {
          'task': a.task,
          if (a.owner != null && a.owner!.isNotEmpty) 'owner': a.owner,
          if (a.due != null && a.due!.isNotEmpty) 'due': a.due,
        },
    ],
    'open_questions': openQuestions,
    'suggested_questions': suggestedQuestions,
  };
}

String _extractJsonObject(String raw) {
  final trimmed = raw.trim();
  final start = trimmed.indexOf('{');
  final end = trimmed.lastIndexOf('}');
  if (start >= 0 && end >= start) {
    return trimmed.substring(start, end + 1);
  }
  return trimmed;
}

String _formatTurnsForSummary(List<Turn> turns, {int maxChars = 7000}) {
  final lines = <String>[];
  var chars = 0;
  for (final t in turns.reversed) {
    if (t.toAgent) continue;
    final who = t.who == Who.them ? '对方' : '我';
    final content = t.translation.isNotEmpty && t.translation != t.text
        ? (t.who == Who.them
              ? '${t.translation}（原文：${t.text}）'
              : '${t.text}（译文：${t.translation}）')
        : t.text;
    final line = '$who：$content';
    chars += line.length;
    if (chars > maxChars) break;
    lines.add(line);
  }
  return lines.reversed.join('\n');
}

/// Manages rolling, throttled live meeting summaries during an active session.
class LiveSummaryController extends ChangeNotifier {
  LiveSummaryController({
    required this.newClient,
    required this.language,
    required this.allowed,
    required this.onUsage,
    this.memory,
    this.minInterval = const Duration(seconds: 25),
    this.minTurnsFirst = 3,
    this.minTurnsDelta = 3,
    DateTime Function()? now,
  }) : now = now ?? DateTime.now;

  final LlmClient Function() newClient;
  final String language;
  final bool Function() allowed;
  final void Function(String model, int input, int output) onUsage;
  final Memory? memory;
  final Duration minInterval;
  final int minTurnsFirst;
  final int minTurnsDelta;
  final DateTime Function() now;

  LiveMeetingSummary? current;
  bool busy = false;
  String? error;

  int _coveredTurns = 0;
  DateTime? _lastUpdated;
  bool _disposed = false;

  /// Evaluates whether enough new speech has arrived to refresh the rolling
  /// live summary automatically.
  void onTurnsUpdated(List<Turn> turns) {
    if (_disposed || busy || !allowed()) return;
    final count = turns.where((t) => !t.toAgent && t.text.trim().isNotEmpty).length;
    if (count == 0) return;
    if (current == null) {
      if (count >= minTurnsFirst) {
        unawaited(refresh(turns));
      }
      return;
    }
    final last = _lastUpdated;
    final elapsed = last == null ? minInterval : now().difference(last);
    if (count - _coveredTurns >= minTurnsDelta && elapsed >= minInterval) {
      unawaited(refresh(turns));
    }
  }

  /// Refreshes the rolling summary from [turns]. Set [force] to true when the
  /// user manually taps "立即更新".
  Future<void> refresh(List<Turn> turns, {bool force = false}) async {
    if (_disposed || busy) return;
    if (!allowed()) return;
    final usable = [
      for (final t in turns)
        if (!t.toAgent && (t.text.trim().isNotEmpty || t.translation.trim().isNotEmpty))
          t,
    ];
    if (usable.isEmpty) return;
    if (!force && current != null && usable.length <= _coveredTurns) return;

    busy = true;
    error = null;
    notifyListeners();

    final targetName = nativeLanguageLabel(language);
    final memBlock = (memory != null && memory!.on && memory!.items.isNotEmpty)
        ? memory!.promptBlock(maxChars: 1500)
        : '';
    final previous = current == null
        ? '(暂无)'
        : jsonEncode(current!.toJson());
    final transcript = _formatTurnsForSummary(usable);

    final systemPrompt = '''
你是用户的实时会议助手，在对话进行过程中持续提炼结构化纪要。
请严格使用【$targetName】输出一个合法的 JSON 对象，不要包含 Markdown 代码块或任何多余说明文字。
要求：
1. 只依据提供的对话内容提炼，不编造未提到的事实。
2. 在上一版总结的基础上增量合并、去重并修正，不要丢失前面仍然重要的结论和待办。
3. 结合"用户画像与记忆"（如果提供），在 suggested_questions 中给出 1 到 3 个此刻最值得追问或核对的问题（例如用户的盲点、易忘事项或长期关注点）。如果没有特别值得追问的，返回空数组 []。
4. 必须返回如下结构的 JSON：
{
  "topic": "一句话概括当前讨论主题",
  "key_points": ["核心要点"],
  "decisions": ["已达成的决定"],
  "action_items": [{"task": "待办内容", "owner": "负责人或空字符串", "due": "截止时间或空字符串"}],
  "open_questions": ["尚待确认的问题"],
  "suggested_questions": ["此刻值得追问或注意的问题"]
}''';

    final userPrompt = [
      if (memBlock.isNotEmpty) '用户画像与记忆：\n$memBlock\n',
      '上一版实时总结（JSON）：\n$previous\n',
      '当前对话内容：\n$transcript',
    ].join('\n');

    final client = newClient();
    try {
      final reply = await client.chat(
        [
          {'role': 'system', 'content': systemPrompt},
          {'role': 'user', 'content': userPrompt},
        ],
        responseFormat: const {'type': 'json_object'},
      );
      if (_disposed) return;
      onUsage(client.model, reply.inputTokens, reply.outputTokens);
      final parsed = jsonDecode(_extractJsonObject(reply.text));
      if (parsed is! Map<String, dynamic>) {
        throw const FormatException('Summary reply is not a JSON object');
      }
      List<String> stringList(String key) => [
        for (final item in (parsed[key] as List? ?? const []))
          if ('$item'.trim().isNotEmpty) '$item'.trim(),
      ];
      final actions = <LiveActionItem>[
        for (final row in (parsed['action_items'] as List? ?? const []).whereType<Map>())
          if ('${row['task'] ?? ''}'.trim().isNotEmpty)
            LiveActionItem(
              task: '${row['task']}'.trim(),
              owner: (row['owner'] is String && (row['owner'] as String).trim().isNotEmpty)
                  ? (row['owner'] as String).trim()
                  : null,
              due: (row['due'] is String && (row['due'] as String).trim().isNotEmpty)
                  ? (row['due'] as String).trim()
                  : null,
            ),
      ];
      final updatedAt = now();
      current = LiveMeetingSummary(
        topic: '${parsed['topic'] ?? ''}'.trim(),
        keyPoints: stringList('key_points'),
        decisions: stringList('decisions'),
        actionItems: actions,
        openQuestions: stringList('open_questions'),
        suggestedQuestions: stringList('suggested_questions'),
        turnCount: usable.length,
        updatedAt: updatedAt,
        model: client.model,
      );
      _coveredTurns = usable.length;
      _lastUpdated = updatedAt;
      error = null;
    } on LlmException catch (e) {
      error = explainLlmError(e.code);
    } on FormatException {
      error = '实时总结返回格式有误，稍后会自动重试。';
    } catch (_) {
      error = '实时总结暂时更新失败，稍后会自动重试。';
    } finally {
      client.close();
      busy = false;
      if (!_disposed) notifyListeners();
    }
  }

  @override
  void dispose() {
    _disposed = true;
    super.dispose();
  }
}

/// Post-call reflection: extracts 0 to 3 durable, categorized insights about
/// the user (profile, strengths, blind spots/watchouts, preferences, open loops)
/// so the assistant gradually understands the user better across conversations.
/// Returns the number of memory updates saved.
Future<int> reflectOnUserMemory({
  required LlmClient client,
  required Memory memory,
  required List<Turn> turns,
  required String language,
  required String? callId,
  required void Function(String model, int input, int output) onUsage,
}) async {
  if (!memory.on) return 0;
  final usable = [
    for (final t in turns)
      if (!t.toAgent && (t.text.trim().isNotEmpty || t.translation.trim().isNotEmpty))
        t,
  ];
  if (usable.length < 4) return 0;

  final targetName = nativeLanguageLabel(language);
  final existing = memory.promptBlock(maxChars: 2000);
  final transcript = _formatTurnsForSummary(usable, maxChars: 8000);

  final systemPrompt = '''
你负责在一次对话结束后，判断是否学到了关于"用户本人（我）"的长期有价值信息。
请严格使用【$targetName】输出一个合法的 JSON 对象，不要输出任何额外解释。
分类 category 必须是以下之一：
- profile：用户是做什么的、岗位、团队、行业背景
- strength：用户展现出的优势、专长或筹码
- watchout：用户的盲点、弱点、或下次容易漏问/需要 AI 提醒的风险点
- preference：用户的称呼偏好、沟通风格、决策习惯
- openLoop：用户持续跟进的重要项目或未决目标
- fact：其他跨对话长期有用的背景事实

规则：
1. 只保存未来对话依然有用的洞察；不要保存一次性的细节、寒暄或对手方偶然提到的无关信息。
2. 最多返回 3 条；如果这次对话没有值得新学或更新的内容，返回 {"updates": []}。
3. 不要在用户未主动要求时记录敏感隐私（健康、财务账户、家庭隐私）。
4. 若某条是对已有记忆的更新或合并，请在 replaces 中填入对应的数字 ID，否则为 null。
返回 JSON 格式：
{"updates": [{"text": "一句简明具体的描述", "category": "profile|strength|watchout|preference|openLoop|fact", "replaces": null}]}''';

  final userPrompt = '已有记忆：\n$existing\n\n本次对话记录：\n$transcript';

  try {
    final reply = await client.chat(
      [
        {'role': 'system', 'content': systemPrompt},
        {'role': 'user', 'content': userPrompt},
      ],
      responseFormat: const {'type': 'json_object'},
    );
    onUsage(client.model, reply.inputTokens, reply.outputTokens);
    final parsed = jsonDecode(_extractJsonObject(reply.text));
    if (parsed is! Map<String, dynamic>) return 0;
    final rawUpdates = parsed['updates'];
    if (rawUpdates is! List) return 0;
    var saved = 0;
    for (final row in rawUpdates.whereType<Map>().take(3)) {
      final text = '${row['text'] ?? ''}'.trim();
      if (text.isEmpty) continue;
      final cat = MemoryCategory.parse(row['category']);
      final r = row['replaces'];
      final replaces = r is num ? r.toInt() : null;
      final got = await memory.remember(
        text,
        category: cat,
        replaces: replaces,
        from: callId,
        source: MemorySaveSource.postCall,
      );
      if (got != null) saved++;
    }
    return saved;
  } finally {
    client.close();
  }
}
