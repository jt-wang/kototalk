import 'dart:async';

import 'package:flutter/material.dart';
import 'package:koto_core/koto_core.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_meeting_notes/citations.dart';
import 'package:koto_meeting_notes/tags.dart';

import 'agent.dart';
import 'ask_ai_suggestions.dart';
import 'call.dart';
import 'llm.dart';
import 'memory.dart';
import 'native.dart';
import 'record.dart';
import 'settings.dart';

/// Opens the full-screen grounded AI conversation page ([AskAiPage]) backed by
/// KotoCore's durable [AskAiThread]. Never uses a dismissible bottom-sheet
/// modal: global cross-call threads and per-call threads live as real pages or
/// embedded tabs, and leaving mid-generation preserves turns, drafts, and replies.
Future<void> showAskMeetingSheet(
  BuildContext context, {
  required Call call,
  required CallSettings settings,
  required Phone native,
  required List<CallRecord> records,
  List<CallRecord>? allRecords,
  Future<List<CallRecord>> Function()? loadAllRecords,
  bool lockScope = false,
  bool popOnCitationTap = false,
  String? initialPrompt,
  Future<void> Function(MemoryItem item)? onEditMemory,
  ValueChanged<AgentCitation>? onJumpToCitation,
  VoidCallback? onOpenSettings,
}) async {
  final thread = (lockScope && records.length == 1)
      ? AskAiThreadRegistry.instance.threadForRecord(
          records.single.id,
          title: records.single.title,
        )
      : AskAiThreadRegistry.instance.threadForGlobal(
          initialRecordIds: [for (final r in records) r.id],
        );
  await Navigator.of(context).push(
    MaterialPageRoute<void>(
      builder: (_) => AskAiPage(
        thread: thread,
        call: call,
        settings: settings,
        native: native,
        initialRecords: records,
        allRecords: allRecords ?? records,
        loadAllRecords: loadAllRecords,
        lockScope: lockScope,
        popOnCitationTap: popOnCitationTap,
        initialPrompt: initialPrompt,
        onEditMemory: onEditMemory,
        onJumpToCitation: onJumpToCitation,
        onOpenSettings: onOpenSettings,
      ),
    ),
  );
}

class AskChatTurn {
  const AskChatTurn({
    required this.role,
    required this.text,
    this.reasoning,
    this.citations = const [],
    this.isError = false,
  });
  final String role; // 'user' | 'assistant'
  final String text;
  final String? reasoning;
  final List<AgentCitation> citations;
  final bool isError;
}

/// Durable Human <-> AI thread that outlives ephemeral modal sheets and mirrors
/// mutations to KotoCore's `thread.*` protocol whenever native KotoCore is active.
class AskAiThread extends ChangeNotifier {
  AskAiThread({
    required this.id,
    required this.isGlobal,
    this.sessionId,
    this.title = '',
  }) {
    _syncOpen();
  }

  final String id;
  final bool isGlobal;
  final String? sessionId;
  final String title;

  final List<AskChatTurn> _turns = [];
  final Set<String> pinnedIds = {};
  final Set<String> selectedTags = {};
  bool _sending = false;
  String _draftInput = '';

  List<AskChatTurn> get turns => List.unmodifiable(_turns);
  bool get sending => _sending;
  String get draftInput => _draftInput;
  bool get hasActivity => _turns.isNotEmpty || _sending;

  void _syncOpen() {
    try {
      KotoCoreRuntime.nativeOrNull?.openThread(
        id: id,
        kind: isGlobal ? 'global' : 'session',
        title: title,
        sessionId: sessionId,
        scope: pinnedIds.isEmpty && selectedTags.isEmpty
            ? null
            : {
                if (pinnedIds.isNotEmpty) 'session_ids': pinnedIds.toList(),
                if (selectedTags.isNotEmpty) 'tags': selectedTags.toList(),
              },
      );
    } catch (_) {}
  }

  void ensureSeededScope(Iterable<String> recordIds) {
    if (pinnedIds.isEmpty && selectedTags.isEmpty) {
      pinnedIds.addAll(recordIds);
      _syncOpen();
    }
  }

  void setDraft(String text) {
    if (_draftInput == text) return;
    _draftInput = text;
    try {
      KotoCoreRuntime.nativeOrNull?.setThreadDraft(
        id,
        text,
        scope: {
          if (pinnedIds.isNotEmpty) 'session_ids': pinnedIds.toList(),
          if (selectedTags.isNotEmpty) 'tags': selectedTags.toList(),
        },
      );
    } catch (_) {}
  }

  void notifyScopeChanged() {
    try {
      KotoCoreRuntime.nativeOrNull?.setThreadDraft(
        id,
        _draftInput,
        scope: {
          if (pinnedIds.isNotEmpty) 'session_ids': pinnedIds.toList(),
          if (selectedTags.isNotEmpty) 'tags': selectedTags.toList(),
        },
      );
    } catch (_) {}
    notifyListeners();
  }

  void clear() {
    _turns.clear();
    _draftInput = '';
    _sending = false;
    try {
      KotoCoreRuntime.nativeOrNull?.clearThread(id);
    } catch (_) {}
    notifyListeners();
  }

  /// Executes a grounded AI turn decoupled from any mounted widget lifecycle.
  /// If the user dismisses the sheet mid-request, the reply still lands here.
  Future<void> send({
    required Call call,
    required List<CallRecord> scope,
    required String raw,
  }) async {
    final q = raw.trim();
    if (q.isEmpty || _sending) return;
    _draftInput = '';
    _turns.add(AskChatTurn(role: 'user', text: q));
    _sending = true;
    notifyListeners();

    final koto = KotoCoreRuntime.nativeOrNull;
    if (koto != null) {
      try {
        _syncOpen();
        koto.setThreadStatus(id, 'thinking');
        koto.appendThreadTurn(threadId: id, role: 'user', text: q);
      } catch (_) {}
    }

    try {
      final history = [
        for (final t in _turns)
          if (!t.isError) (role: t.role, text: t.text),
      ];
      final answer = await call.askRecords(scope, history);
      final titles = {for (final r in scope) r.id: r.title};
      final parsed = parseAgentReply(
        answer,
        defaultRecordingId: scope.length == 1 ? scope.single.id : null,
        titleLookup: (rid) => titles[rid],
        snippetLookup: (rid, ms) => _snippetForRecords(scope, rid, ms),
      );
      final replyTurn = AskChatTurn(
        role: 'assistant',
        text: parsed.body,
        reasoning: parsed.reasoning,
        citations: parsed.citations,
      );
      _turns.add(replyTurn);
      _sending = false;
      if (koto != null) {
        try {
          koto.appendThreadTurn(
            threadId: id,
            role: 'assistant',
            text: replyTurn.text,
            reasoning: replyTurn.reasoning,
            refs: [
              for (final cit in replyTurn.citations)
                {
                  'session_id': cit.recordingId,
                  'start_ms': cit.startMs,
                  'label': cit.timeLabel,
                },
            ],
          );
        } catch (_) {}
      }
      notifyListeners();
    } on LlmException catch (e) {
      final msg = e.detail ?? '模型请求失败（${e.code}），请检查设置里的模型或网络。';
      _turns.add(AskChatTurn(role: 'assistant', text: msg, isError: true));
      _sending = false;
      if (koto != null) {
        try {
          koto.appendThreadTurn(
            threadId: id,
            role: 'assistant',
            text: msg,
            isError: true,
          );
        } catch (_) {}
      }
      notifyListeners();
    } catch (e) {
      final msg = '提问失败：$e';
      _turns.add(AskChatTurn(role: 'assistant', text: msg, isError: true));
      _sending = false;
      if (koto != null) {
        try {
          koto.appendThreadTurn(
            threadId: id,
            role: 'assistant',
            text: msg,
            isError: true,
          );
        } catch (_) {}
      }
      notifyListeners();
    }
  }
}

/// Process-wide registry isolating the global cross-call AI thread from each
/// per-recording AI thread.
class AskAiThreadRegistry {
  AskAiThreadRegistry._();
  static final AskAiThreadRegistry instance = AskAiThreadRegistry._();

  AskAiThread? _global;
  final Map<String, AskAiThread> _byRecord = {};

  AskAiThread threadForGlobal({Iterable<String> initialRecordIds = const []}) {
    final th = _global ??= AskAiThread(
      id: 'global',
      isGlobal: true,
      title: '全局 AI 对话',
    );
    th.ensureSeededScope(initialRecordIds);
    return th;
  }

  AskAiThread threadForRecord(String recordId, {String title = ''}) {
    return _byRecord.putIfAbsent(
      recordId,
      () => AskAiThread(
        id: 'session:$recordId',
        isGlobal: false,
        sessionId: recordId,
        title: title,
      )..pinnedIds.add(recordId),
    );
  }

  AskAiThread? peekRecordThread(String recordId) => _byRecord[recordId];

  void resetForTest() {
    _global = null;
    _byRecord.clear();
  }
}

String _snippetForRecords(List<CallRecord> scope, String recordId, int startMs) {
  final rec = scope.where((r) => r.id == recordId).firstOrNull;
  if (rec == null || rec.lines.isEmpty) return '';
  Line best = rec.lines.first;
  var bestDist = (best.atMs - startMs).abs();
  for (final l in rec.lines) {
    final d = (l.atMs - startMs).abs();
    if (d < bestDist) {
      best = l;
      bestDist = d;
    }
  }
  final text = best.translation.trim().isNotEmpty && best.who == Who.them
      ? best.translation.trim()
      : best.text.trim();
  return text.length > 42 ? '${text.substring(0, 42)}…' : text;
}

/// Full-screen grounded AI conversation page (non-modal).
class AskAiPage extends StatelessWidget {
  const AskAiPage({
    super.key,
    required this.thread,
    required this.call,
    required this.settings,
    required this.native,
    required this.initialRecords,
    required this.allRecords,
    this.loadAllRecords,
    this.lockScope = false,
    this.popOnCitationTap = false,
    this.initialPrompt,
    this.onEditMemory,
    this.onJumpToCitation,
    this.onOpenSettings,
  });

  final AskAiThread thread;
  final Call call;
  final CallSettings settings;
  final Phone native;
  final List<CallRecord> initialRecords;
  final List<CallRecord> allRecords;
  final Future<List<CallRecord>> Function()? loadAllRecords;
  final bool lockScope;
  final bool popOnCitationTap;
  final String? initialPrompt;
  final Future<void> Function(MemoryItem item)? onEditMemory;
  final ValueChanged<AgentCitation>? onJumpToCitation;
  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context) {
    return AskAiChatView(
      key: const ValueKey('ask-ai-page'),
      thread: thread,
      call: call,
      settings: settings,
      native: native,
      initialRecords: initialRecords,
      allRecords: allRecords,
      loadAllRecords: loadAllRecords,
      lockScope: lockScope,
      embedded: false,
      popOnCitationTap: popOnCitationTap,
      initialPrompt: initialPrompt,
      onEditMemory: onEditMemory,
      onJumpToCitation: onJumpToCitation,
      onOpenSettings: onOpenSettings,
    );
  }
}

/// Reusable non-modal AI chat surface.
///
/// - When [embedded] is `false` (default, used by [AskAiPage]), renders a full
///   [Scaffold] with a standard [AppBar] (no dismissible modal sheet).
/// - When [embedded] is `true`, renders the conversation & composer inline.
class AskAiChatView extends StatefulWidget {
  const AskAiChatView({
    super.key,
    required this.thread,
    required this.call,
    required this.settings,
    required this.native,
    required this.initialRecords,
    required this.allRecords,
    this.loadAllRecords,
    this.lockScope = false,
    this.embedded = false,
    this.popOnCitationTap = false,
    this.initialPrompt,
    this.onEditMemory,
    this.onJumpToCitation,
    this.onOpenSettings,
  });

  final AskAiThread thread;
  final Call call;
  final CallSettings settings;
  final Phone native;
  final List<CallRecord> initialRecords;
  final List<CallRecord> allRecords;
  final Future<List<CallRecord>> Function()? loadAllRecords;
  final bool lockScope;
  final bool embedded;
  final bool popOnCitationTap;
  final String? initialPrompt;
  final Future<void> Function(MemoryItem item)? onEditMemory;
  final ValueChanged<AgentCitation>? onJumpToCitation;
  final VoidCallback? onOpenSettings;

  @override
  State<AskAiChatView> createState() => _AskAiChatViewState();
}

class _AskAiChatViewState extends State<AskAiChatView> {
  late final TextEditingController _input;
  final _scroll = ScrollController();
  late List<CallRecord> _loadedPool;

  AskAiThread get _thread => widget.thread;
  List<AskChatTurn> get _turns => _thread.turns;
  Set<String> get _pinnedIds => _thread.pinnedIds;
  Set<String> get _selectedTags => _thread.selectedTags;
  bool get _sending => _thread.sending;

  @override
  void initState() {
    super.initState();
    _input = TextEditingController(text: _thread.draftInput);
    _loadedPool = List<CallRecord>.from(widget.allRecords);
    _thread.addListener(_onThreadChanged);
    final seed = widget.initialPrompt?.trim() ?? '';
    if (seed.isNotEmpty) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) unawaited(_send(seed));
      });
    }
  }

  void _onThreadChanged() {
    if (!mounted) return;
    setState(() {});
    _scrollToBottom();
  }

  @override
  void dispose() {
    _thread.removeListener(_onThreadChanged);
    _thread.setDraft(_input.text);
    _input.dispose();
    _scroll.dispose();
    super.dispose();
  }

  List<CallRecord> get _allPool {
    final byId = <String, CallRecord>{};
    for (final r in _loadedPool) {
      byId[r.id] = r;
    }
    for (final r in widget.initialRecords) {
      byId.putIfAbsent(r.id, () => r);
    }
    return byId.values.toList();
  }

  List<String> get _allAvailableTags {
    final set = <String>{};
    for (final r in _allPool) {
      set.addAll(VoiceTagPolicy.normalizeTags(r.tags));
    }
    return set.toList()..sort();
  }

  List<CallRecord> get _effectiveRecords {
    if (widget.lockScope) return widget.initialRecords;
    final pool = _allPool;
    final byId = {for (final r in pool) r.id: r};
    final resolvedIds = resolveScopedSessionIds(
      scope: AgentScopeSelection(
        sessionIds: _pinnedIds.toList(),
        tags: _selectedTags.toList(),
      ),
      orderedSessionIds: [for (final r in pool) r.id],
      tagsOf: (id) => byId[id]?.tags ?? const [],
    );
    final resolved = [for (final id in resolvedIds) ?byId[id]];
    return resolved.isEmpty ? widget.initialRecords : resolved;
  }

  Future<void> _openScopePicker() async {
    if (widget.loadAllRecords != null) {
      try {
        final loaded = await widget.loadAllRecords!();
        if (mounted && loaded.isNotEmpty) {
          setState(() => _loadedPool = loaded);
        }
      } catch (_) {}
    }
    if (!mounted) return;
    final pool = _allPool;
    await showModalBottomSheet<void>(
      context: context,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final c = ctx.colors;
          final tags = _allAvailableTags;
          return SafeArea(
            child: ListView(
              shrinkWrap: true,
              padding: const EdgeInsets.all(UiSpace.page),
              children: [
                Text(
                  '选择通话范围',
                  style: TextStyle(
                    fontSize: UiType.item,
                    fontWeight: FontWeight.w600,
                    color: c.text,
                  ),
                ),
                if (tags.isNotEmpty) ...[
                  const SizedBox(height: UiSpace.m),
                  Wrap(
                    spacing: UiSpace.s,
                    runSpacing: UiSpace.s,
                    children: [
                      for (final tag in tags)
                        FilterChip(
                          key: ValueKey('ask-scope-tag-$tag'),
                          label: Text('#$tag'),
                          selected: _selectedTags.contains(tag),
                          onSelected: (on) {
                            setModalState(() {
                              if (on) {
                                _selectedTags.add(tag);
                              } else {
                                _selectedTags.remove(tag);
                              }
                            });
                            _thread.notifyScopeChanged();
                          },
                        ),
                    ],
                  ),
                ],
                const SizedBox(height: UiSpace.m),
                for (final r in pool)
                  CheckboxListTile(
                    key: ValueKey('ask-scope-record-${r.id}'),
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    value: _pinnedIds.contains(r.id),
                    title: Text(
                      r.title,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: r.tags.isEmpty
                        ? null
                        : Text(r.tags.map((t) => '#$t').join(' ')),
                    onChanged: (on) {
                      setModalState(() {
                        if (on == true) {
                          _pinnedIds.add(r.id);
                        } else if (_pinnedIds.length > 1 ||
                            _selectedTags.isNotEmpty) {
                          _pinnedIds.remove(r.id);
                        }
                      });
                      _thread.notifyScopeChanged();
                    },
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Future<void> _send(String raw) async {
    final q = raw.trim();
    if (q.isEmpty || _sending) return;
    _input.clear();
    final scope = _effectiveRecords;
    await _thread.send(call: widget.call, scope: scope, raw: q);
  }

  void _scrollToBottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_scroll.hasClients) {
        _scroll.animateTo(
          _scroll.position.maxScrollExtent,
          duration: const Duration(milliseconds: 180),
          curve: Curves.easeOut,
        );
      }
    });
  }

  Widget _buildScopeButton(BuildContext context) {
    final c = context.colors;
    return InkWell(
      key: const ValueKey('ask-scope-picker-btn'),
      borderRadius: BorderRadius.circular(UiRadius.pill),
      onTap: () => unawaited(_openScopePicker()),
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 5),
        decoration: BoxDecoration(
          color: c.surfaceSubtle,
          borderRadius: BorderRadius.circular(UiRadius.pill),
          border: Border.all(color: c.line, width: uiHairline),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Text(
              '已选 ${_effectiveRecords.length} 条',
              style: TextStyle(
                fontSize: UiType.small,
                fontWeight: FontWeight.w500,
                color: c.text,
              ),
            ),
            const SizedBox(width: 2),
            Icon(Icons.keyboard_arrow_down_rounded, size: 15, color: c.muted),
          ],
        ),
      ),
    );
  }

  Widget _buildBody(BuildContext context, List<CallRecord> scope) {
    final c = context.colors;
    final s = widget.settings;

    if (!s.agentReady) {
      return Padding(
        padding: const EdgeInsets.all(UiSpace.page),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '登录 ChatGPT 或配置 API Key 后，即可直接针对会议内容追问、生成邮件或跨会议汇总。',
              style: TextStyle(
                fontSize: UiType.body,
                color: c.muted,
                height: 1.5,
              ),
            ),
            const SizedBox(height: UiSpace.l),
            if (widget.onOpenSettings != null)
              Button(
                '去设置模型',
                accent: true,
                expand: true,
                onPressed: widget.onOpenSettings!,
              ),
          ],
        ),
      );
    }

    if (scope.isEmpty) {
      return Padding(
        padding: const EdgeInsets.all(UiSpace.page),
        child: Center(
          child: Text(
            '还没有通话或会议记录。\n完成一次通话转写后，就可以在这里跨记录提问和汇总。',
            textAlign: TextAlign.center,
            style: TextStyle(
              fontSize: UiType.body,
              color: c.muted,
              height: 1.6,
            ),
          ),
        ),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Expanded(
          child: ListView(
            controller: _scroll,
            padding: const EdgeInsets.all(UiSpace.page),
            children: [
              if (_turns.isEmpty) ...[
                Builder(
                  builder: (context) {
                    final suggestions = buildContextualSuggestions(scope);
                    if (suggestions.isEmpty) return const SizedBox.shrink();
                    return Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Text(
                          '试试这样问',
                          style: TextStyle(
                            fontSize: UiType.small,
                            fontWeight: FontWeight.w500,
                            color: c.muted,
                          ),
                        ),
                        const SizedBox(height: UiSpace.s),
                        for (final prompt in suggestions) ...[
                          InkWell(
                            borderRadius: BorderRadius.circular(UiRadius.control),
                            onTap: () => unawaited(_send(prompt)),
                            child: Container(
                              width: double.infinity,
                              padding: const EdgeInsets.symmetric(
                                horizontal: UiSpace.m,
                                vertical: 11,
                              ),
                              decoration: BoxDecoration(
                                color: c.surfaceSubtle,
                                borderRadius: BorderRadius.circular(UiRadius.control),
                                border: Border.all(color: c.line, width: uiHairline),
                              ),
                              child: Row(
                                children: [
                                  Expanded(
                                    child: Text(
                                      prompt,
                                      style: TextStyle(
                                        fontSize: UiType.body,
                                        color: c.text,
                                      ),
                                    ),
                                  ),
                                  Icon(
                                    Icons.arrow_upward_rounded,
                                    size: 16,
                                    color: c.muted,
                                  ),
                                ],
                              ),
                            ),
                          ),
                          const SizedBox(height: UiSpace.s),
                        ],
                      ],
                    );
                  },
                ),
              ] else
                for (final turn in _turns) ...[
                  _TurnBubble(
                    turn: turn,
                    onCitationTap: widget.onJumpToCitation == null
                        ? null
                        : (citation) {
                            if (widget.popOnCitationTap && !widget.embedded) {
                              Navigator.pop(context);
                            }
                            widget.onJumpToCitation!(citation);
                          },
                    onCopy: turn.role == 'assistant' && !turn.isError
                        ? () async {
                            await widget.native.copy(turn.text);
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('已复制回答')),
                              );
                            }
                          }
                        : null,
                  ),
                  const SizedBox(height: UiSpace.m),
                ],
              if (_sending)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: UiSpace.s),
                  child: Row(
                    children: [
                      SizedBox.square(
                        dimension: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: c.accent,
                        ),
                      ),
                      const SizedBox(width: UiSpace.s),
                      Text(
                        '正在核对原文…',
                        style: TextStyle(fontSize: UiType.body, color: c.muted),
                      ),
                    ],
                  ),
                ),
            ],
          ),
        ),
        MemoryAutoSaveNudgeBar(
          memory: widget.call.memory,
          onEdit: widget.onEditMemory,
        ),
        Divider(height: uiHairline, thickness: uiHairline, color: c.line),
        SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.fromLTRB(
              UiSpace.m,
              UiSpace.s,
              UiSpace.m,
              UiSpace.m,
            ),
            child: Container(
              padding: const EdgeInsets.fromLTRB(14, 4, 6, 4),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: BorderRadius.circular(24),
                border: Border.all(color: c.line, width: uiHairline),
              ),
              child: Row(
                children: [
                  Expanded(
                    child: TextField(
                      key: const ValueKey('ask-ai-input'),
                      controller: _input,
                      onChanged: _thread.setDraft,
                      textInputAction: TextInputAction.send,
                      onSubmitted: (v) => unawaited(_send(v)),
                      decoration: const InputDecoration(
                        hintText: '问点什么…',
                        filled: false,
                        border: InputBorder.none,
                        enabledBorder: InputBorder.none,
                        focusedBorder: InputBorder.none,
                        isDense: true,
                        contentPadding: EdgeInsets.symmetric(vertical: 8),
                      ),
                    ),
                  ),
                  const SizedBox(width: UiSpace.xs),
                  IconButton.filled(
                    key: const ValueKey('ask-ai-send'),
                    onPressed: _sending
                        ? null
                        : () => unawaited(_send(_input.text)),
                    style: IconButton.styleFrom(
                      backgroundColor: c.text,
                      foregroundColor: c.onText,
                      disabledBackgroundColor: c.line,
                      minimumSize: const Size(34, 34),
                      padding: EdgeInsets.zero,
                    ),
                    icon: const Icon(Icons.arrow_upward_rounded, size: 18),
                  ),
                ],
              ),
            ),
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final scope = _effectiveRecords;
    final n = scope.length;
    final scopeTitle = n == 0
        ? '暂无通话记录'
        : n == 1
        ? scope.single.title
        : '已引用 $n 通会议记录';
    final subtitle = [
      scopeTitle,
      if (_selectedTags.isNotEmpty) _selectedTags.map((t) => '#$t').join(' '),
    ].join('，');

    if (widget.embedded) {
      return _buildBody(context, scope);
    }

    return Scaffold(
      backgroundColor: c.background,
      appBar: AppBar(
        titleSpacing: 0,
        title: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              _thread.isGlobal ? '问 AI' : '问 AI（本通）',
              style: TextStyle(
                fontSize: UiType.item,
                fontWeight: FontWeight.w600,
                color: c.text,
              ),
            ),
            Text(
              subtitle,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: TextStyle(fontSize: UiType.small, color: c.muted),
            ),
          ],
        ),
        actions: [
          if (_turns.isNotEmpty)
            IconButton(
              key: const ValueKey('ask-new-thread-btn'),
              tooltip: '新对话',
              onPressed: _sending
                  ? null
                  : () {
                      _input.clear();
                      _thread.clear();
                    },
              icon: Icon(Icons.edit_square, size: 18, color: c.muted),
            ),
          if (!widget.lockScope &&
              (_allPool.length > 1 || widget.loadAllRecords != null))
            Padding(
              padding: const EdgeInsets.only(right: UiSpace.m),
              child: Center(child: _buildScopeButton(context)),
            )
          else
            const SizedBox(width: UiSpace.xs),
        ],
      ),
      body: _buildBody(context, scope),
    );
  }
}

class _TurnBubble extends StatefulWidget {
  const _TurnBubble({required this.turn, this.onCopy, this.onCitationTap});
  final AskChatTurn turn;
  final VoidCallback? onCopy;
  final ValueChanged<AgentCitation>? onCitationTap;

  @override
  State<_TurnBubble> createState() => _TurnBubbleState();
}

class _TurnBubbleState extends State<_TurnBubble> {
  bool _showReason = false;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final turn = widget.turn;
    final isUser = turn.role == 'user';
    return Align(
      alignment: isUser ? Alignment.centerRight : Alignment.centerLeft,
      child: Container(
        constraints: BoxConstraints(
          maxWidth: MediaQuery.sizeOf(context).width * (isUser ? 0.82 : 0.96),
        ),
        padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
        decoration: BoxDecoration(
          color: isUser ? c.text : c.group,
          borderRadius: BorderRadius.circular(UiRadius.group),
          border: isUser
              ? null
              : Border.all(
                  color: turn.isError
                      ? c.red.withValues(alpha: 0.45)
                      : c.line,
                  width: uiHairline,
                ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (!isUser &&
                turn.reasoning != null &&
                turn.reasoning!.isNotEmpty) ...[
              InkWell(
                key: const ValueKey('ask-reason-toggle'),
                borderRadius: BorderRadius.circular(UiRadius.control),
                onTap: () => setState(() => _showReason = !_showReason),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 2),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        _showReason
                            ? Icons.expand_less_rounded
                            : Icons.psychology_outlined,
                        size: 14,
                        color: c.muted,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        _showReason ? '收起思考依据' : '查看思考依据',
                        style: TextStyle(
                          fontSize: UiType.small,
                          color: c.muted,
                          fontWeight: FontWeight.w500,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
              if (_showReason)
                Container(
                  width: double.infinity,
                  margin: const EdgeInsets.only(top: 4, bottom: 8),
                  padding: const EdgeInsets.all(8),
                  decoration: BoxDecoration(
                    color: c.surfaceSubtle,
                    borderRadius: BorderRadius.circular(UiRadius.control),
                    border: Border.all(color: c.line, width: uiHairline),
                  ),
                  child: Text(
                    turn.reasoning!,
                    style: TextStyle(
                      fontSize: UiType.small,
                      color: c.muted,
                      height: 1.4,
                    ),
                  ),
                ),
            ],
            if (!isUser && !turn.isError)
              RichAiMarkdown(
                text: turn.text,
                baseFontSize: UiType.body,
                onTimestampTap: widget.onCitationTap == null
                    ? null
                    : (ts) {
                        final ms = parseCitationTimeMs(ts);
                        for (final cite in turn.citations) {
                          if (cite.timeLabel == ts ||
                              (ms != null && cite.startMs == ms)) {
                            widget.onCitationTap!(cite);
                            return;
                          }
                        }
                        if (ms != null && turn.citations.isNotEmpty) {
                          final first = turn.citations.first;
                          widget.onCitationTap!(
                            AgentCitation(
                              recordingId: first.recordingId,
                              recordingTitle: first.recordingTitle,
                              startMs: ms,
                              quote: '',
                            ),
                          );
                        }
                      },
              )
            else
              SelectableText(
                turn.text,
                style: TextStyle(
                  fontSize: UiType.body,
                  color: isUser
                      ? c.onText
                      : turn.isError
                      ? c.red
                      : c.text,
                  height: 1.5,
                ),
              ),
            if (!isUser && turn.citations.isNotEmpty) ...[
              const SizedBox(height: 8),
              Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final cite in turn.citations)
                    InkWell(
                      key: ValueKey(
                        'ask-cite-${cite.recordingId}-${cite.startMs}',
                      ),
                      borderRadius: BorderRadius.circular(UiRadius.control),
                      onTap: widget.onCitationTap == null
                          ? null
                          : () => widget.onCitationTap!(cite),
                      child: Container(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 5,
                        ),
                        decoration: BoxDecoration(
                          color: c.surfaceSubtle,
                          borderRadius: BorderRadius.circular(UiRadius.control),
                          border: Border.all(color: c.line, width: uiHairline),
                        ),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.format_quote_rounded,
                              size: 13,
                              color: c.accent,
                            ),
                            const SizedBox(width: 4),
                            Flexible(
                              child: Text(
                                '[${cite.timeLabel}] ${cite.quote.isNotEmpty ? cite.quote : cite.recordingTitle}',
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: UiType.small,
                                  color: c.text,
                                  fontWeight: FontWeight.w500,
                                ),
                              ),
                            ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ],
            if (widget.onCopy != null) ...[
              const SizedBox(height: 6),
              Align(
                alignment: Alignment.centerRight,
                child: InkWell(
                  borderRadius: BorderRadius.circular(UiRadius.control),
                  onTap: widget.onCopy,
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 6,
                      vertical: 2,
                    ),
                    child: Text(
                      '复制回答',
                      style: TextStyle(
                        fontSize: UiType.small,
                        color: c.muted,
                        fontWeight: FontWeight.w500,
                      ),
                    ),
                  ),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

/// Subtle non-blocking bar shown when memory is automatically saved during a
/// call, post-call reflection, or Ask AI turn. Gives the user quick `修改`,
/// `撤销` (deletes and tombstones), and dismiss controls.
class MemoryAutoSaveNudgeBar extends StatelessWidget {
  const MemoryAutoSaveNudgeBar({
    super.key,
    required this.memory,
    this.onEdit,
  });

  final Memory? memory;
  final Future<void> Function(MemoryItem item)? onEdit;

  @override
  Widget build(BuildContext context) {
    final mem = memory;
    if (mem == null) return const SizedBox.shrink();
    return ListenableBuilder(
      listenable: mem,
      builder: (context, _) {
        final nudge = mem.pendingNudge;
        if (nudge == null) return const SizedBox.shrink();
        final c = context.colors;
        return Padding(
          padding: const EdgeInsets.fromLTRB(
            UiSpace.m,
            0,
            UiSpace.m,
            UiSpace.s,
          ),
          child: Container(
            key: const ValueKey('memory-nudge-bar'),
            padding: const EdgeInsets.fromLTRB(12, 9, 8, 9),
            decoration: BoxDecoration(
              color: c.surfaceSubtle,
              borderRadius: BorderRadius.circular(UiRadius.group),
            ),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '已自动记住（${nudge.source.label}）',
                        style: TextStyle(
                          fontSize: UiType.small,
                          fontWeight: FontWeight.w600,
                          color: c.muted,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        nudge.item.text,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          fontSize: UiType.small + 1,
                          fontWeight: FontWeight.w500,
                          color: c.text,
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: 8),
                if (onEdit != null)
                  TextButton(
                    key: const ValueKey('memory-nudge-edit'),
                    style: TextButton.styleFrom(
                      foregroundColor: c.text,
                      minimumSize: Size.zero,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 6,
                      ),
                      tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    ),
                    onPressed: () => unawaited(onEdit!(nudge.item)),
                    child: const Text(
                      '修改',
                      style: TextStyle(
                        fontSize: UiType.small + 1,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                TextButton(
                  key: const ValueKey('memory-nudge-undo'),
                  style: TextButton.styleFrom(
                    foregroundColor: c.muted,
                    minimumSize: Size.zero,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 8,
                      vertical: 6,
                    ),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  onPressed: () => unawaited(mem.undoAutoSave(nudge)),
                  child: const Text(
                    '撤销',
                    style: TextStyle(
                      fontSize: UiType.small + 1,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),
                IconButton(
                  key: const ValueKey('memory-nudge-dismiss'),
                  tooltip: '关闭提醒',
                  constraints: const BoxConstraints(minWidth: 28, minHeight: 28),
                  padding: EdgeInsets.zero,
                  iconSize: 16,
                  color: c.muted,
                  icon: const Icon(Icons.close_rounded),
                  onPressed: mem.dismissNudge,
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}
