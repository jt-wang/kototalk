import 'package:flutter/material.dart';
import 'package:koto_ui/koto_ui.dart';

import 'harness_bridge.dart';
import 'live_summary.dart';

String _formatUpdatedTime(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${two(t.hour)}:${two(t.minute)}';
}

/// WeChat Yuanbao-style live meeting summary panel shown inside `RunningView`.
/// Works identically for offline mic, headset, VoIP, and carrier calls.
class LiveSummaryPanel extends StatelessWidget {
  const LiveSummaryPanel({
    super.key,
    required this.agentReady,
    required this.controller,
    required this.onRefresh,
    required this.onOpenSettings,
    this.findings = const [],
    this.onOpenUrl,
  });

  final bool agentReady;
  final LiveSummaryController? controller;
  final VoidCallback onRefresh;
  final VoidCallback onOpenSettings;
  final List<ResearchNote> findings;
  final void Function(String url)? onOpenUrl;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    if (!agentReady) {
      return Padding(
        key: const ValueKey('live-summary-panel'),
        padding: const EdgeInsets.all(UiSpace.xl),
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(Icons.summarize_outlined, size: 32, color: c.faint),
              const SizedBox(height: UiSpace.m),
              Text(
                '配置模型后可开启实时总结',
                style: TextStyle(
                  fontSize: UiType.item,
                  fontWeight: FontWeight.w600,
                  color: c.text,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '支持 DeepSeek、通义千问、豆包、智谱 GLM、Kimi、ChatGPT 等，线下会议和通话都能实时提炼要点。',
                textAlign: TextAlign.center,
                style: TextStyle(fontSize: UiType.body, color: c.muted, height: 1.45),
              ),
              const SizedBox(height: UiSpace.l),
              Button('去设置', primary: true, onPressed: onOpenSettings),
            ],
          ),
        ),
      );
    }

    final summary = controller?.current;
    final busy = controller?.busy ?? false;
    final error = controller?.error;

    return ListView(
      key: const ValueKey('live-summary-panel'),
      padding: const EdgeInsets.fromLTRB(UiSpace.l, UiSpace.s, UiSpace.l, UiSpace.xl),
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    summary == null || summary.topic.isEmpty
                        ? '正在听取对话'
                        : summary.topic,
                    style: TextStyle(
                      fontSize: UiType.item,
                      fontWeight: FontWeight.w600,
                      color: c.text,
                      height: 1.35,
                    ),
                  ),
                  const SizedBox(height: 2),
                  Text(
                    busy
                        ? '正在整理最新要点…'
                        : summary == null
                        ? '说满几句后自动生成实时总结'
                        : '更新于 ${_formatUpdatedTime(summary.updatedAt)}，覆盖 ${summary.turnCount} 句',
                    style: TextStyle(fontSize: UiType.small, color: c.muted),
                  ),
                ],
              ),
            ),
            const SizedBox(width: UiSpace.s),
            OutlinedButton.icon(
              key: const ValueKey('live-summary-refresh'),
              onPressed: busy ? null : onRefresh,
              style: OutlinedButton.styleFrom(
                foregroundColor: c.text,
                side: BorderSide(color: c.line, width: uiHairline),
                shape: const StadiumBorder(),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                minimumSize: const Size(0, 34),
              ),
              icon: busy
                  ? SizedBox.square(
                      dimension: 13,
                      child: CircularProgressIndicator(
                        strokeWidth: 1.8,
                        color: c.text,
                      ),
                    )
                  : const Icon(Icons.refresh_rounded, size: 15),
              label: const Text(
                '立即更新',
                style: TextStyle(fontSize: UiType.small, fontWeight: FontWeight.w500),
              ),
            ),
          ],
        ),
        if (error != null) ...[
          const SizedBox(height: UiSpace.m),
          Note(error, tone: NoteTone.error),
        ],
        if (summary == null || summary.isEmpty) ...[
          const SizedBox(height: UiSpace.xl),
          Center(
            child: Text(
              busy ? '正在生成第一版实时总结…' : '继续对话，要点、决定、待办和值得追问的问题会在这里自动更新。',
              textAlign: TextAlign.center,
              style: TextStyle(fontSize: UiType.body, color: c.muted, height: 1.5),
            ),
          ),
        ] else ...[
          if (summary.suggestedQuestions.isNotEmpty) ...[
            const SizedBox(height: UiSpace.l),
            Container(
              key: const ValueKey('live-summary-questions'),
              padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                borderRadius: const BorderRadius.only(
                  topRight: Radius.circular(UiRadius.control),
                  bottomRight: Radius.circular(UiRadius.control),
                ),
                border: Border(
                  left: BorderSide(color: c.text, width: 2),
                ),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    '此刻值得追问',
                    style: TextStyle(
                      fontSize: UiType.small,
                      fontWeight: FontWeight.w600,
                      color: c.text,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final (i, q) in summary.suggestedQuestions.indexed) ...[
                    if (i > 0) const SizedBox(height: 6),
                    Text(
                      q,
                      style: TextStyle(
                        fontSize: UiType.body,
                        color: c.text,
                        height: 1.45,
                      ),
                    ),
                  ],
                ],
              ),
            ),
          ],
          if (summary.keyPoints.isNotEmpty) ...[
            const GroupLabel('核心要点'),
            Group(
              children: [
                for (final p in summary.keyPoints)
                  Cell(title: p),
              ],
            ),
          ],
          if (summary.decisions.isNotEmpty) ...[
            const GroupLabel('关键决定'),
            Group(
              children: [
                for (final d in summary.decisions)
                  Cell(title: d),
              ],
            ),
          ],
          if (summary.actionItems.isNotEmpty) ...[
            const GroupLabel('待办事项'),
            Group(
              children: [
                for (final a in summary.actionItems)
                  Cell(
                    title: a.task,
                    detail: [
                      if (a.owner != null && a.owner!.isNotEmpty) a.owner!,
                      if (a.due != null && a.due!.isNotEmpty) a.due!,
                    ].join('，').isEmpty
                        ? null
                        : [
                            if (a.owner != null && a.owner!.isNotEmpty) a.owner!,
                            if (a.due != null && a.due!.isNotEmpty) a.due!,
                          ].join('，'),
                  ),
              ],
            ),
          ],
          if (summary.openQuestions.isNotEmpty) ...[
            const GroupLabel('待确认'),
            Group(
              children: [
                for (final q in summary.openQuestions)
                  Cell(title: q),
              ],
            ),
          ],
        ],
        if (findings.isNotEmpty) ...[
          const GroupLabel('核对与参考'),
          Group(
            key: const ValueKey('live-research-findings'),
            children: [
              for (final f in findings)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: UiSpace.l,
                    vertical: 12,
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: Text(
                              f.title,
                              style: TextStyle(
                                fontSize: UiType.body,
                                fontWeight: FontWeight.w600,
                                color: c.text,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            f.verified ? '已核对' : '待核实',
                            style: TextStyle(
                              fontSize: UiType.small,
                              fontWeight: FontWeight.w500,
                              color: f.verified ? c.text : c.muted,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 4),
                      Text(
                        f.finding,
                        style: TextStyle(
                          fontSize: UiType.body,
                          color: c.text,
                          height: 1.45,
                        ),
                      ),
                      if (f.sources.isNotEmpty) ...[
                        const SizedBox(height: 8),
                        Wrap(
                          spacing: 6,
                          runSpacing: 6,
                          children: [
                            for (final src in f.sources)
                              InkWell(
                                borderRadius: BorderRadius.circular(UiRadius.pill),
                                onTap: src.url.isEmpty || onOpenUrl == null
                                    ? null
                                    : () => onOpenUrl!(src.url),
                                child: Container(
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 9,
                                    vertical: 3,
                                  ),
                                  decoration: BoxDecoration(
                                    color: c.surfaceSubtle,
                                    borderRadius: BorderRadius.circular(UiRadius.pill),
                                    border: Border.all(
                                      color: c.line,
                                      width: uiHairline,
                                    ),
                                  ),
                                  child: Text(
                                    src.label,
                                    style: TextStyle(
                                      fontSize: UiType.small,
                                      color: c.muted,
                                    ),
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ],
                    ],
                  ),
                ),
            ],
          ),
        ],
      ],
    );
  }
}

/// Compact inline live-summary card rendered directly inside the unified live
/// timeline (zero tab switching mid-meeting).
class LiveSummaryInlineCard extends StatelessWidget {
  const LiveSummaryInlineCard({
    super.key,
    required this.summary,
    required this.busy,
    required this.onRefresh,
    this.findings = const [],
    this.onOpenUrl,
  });

  final LiveMeetingSummary summary;
  final bool busy;
  final VoidCallback onRefresh;
  final List<ResearchNote> findings;
  final void Function(String url)? onOpenUrl;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      key: const ValueKey('live-summary-inline-card'),
      margin: const EdgeInsets.only(top: 10, bottom: 6),
      padding: const EdgeInsets.fromLTRB(15, 13, 15, 13),
      decoration: BoxDecoration(
        color: c.group,
        borderRadius: BorderRadius.circular(UiRadius.group),
        border: Border.all(color: c.line, width: uiHairline),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '实时要点',
                      style: TextStyle(
                        fontSize: UiType.small,
                        fontWeight: FontWeight.w600,
                        color: c.muted,
                      ),
                    ),
                    if (summary.topic.isNotEmpty) ...[
                      const SizedBox(height: 2),
                      Text(
                        summary.topic,
                        style: TextStyle(
                          fontSize: UiType.body,
                          fontWeight: FontWeight.w600,
                          color: c.text,
                          height: 1.35,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: UiSpace.s),
              Text(
                busy
                    ? '整理中…'
                    : '${_formatUpdatedTime(summary.updatedAt)}，${summary.turnCount} 句',
                style: TextStyle(fontSize: UiType.small, color: c.faint),
              ),
              const SizedBox(width: 4),
              IconButton(
                key: const ValueKey('live-summary-refresh'),
                tooltip: '更新实时要点',
                visualDensity: VisualDensity.compact,
                icon: busy
                    ? SizedBox.square(
                        dimension: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: c.muted,
                        ),
                      )
                    : Icon(Icons.refresh_rounded, size: 16, color: c.muted),
                onPressed: busy ? null : onRefresh,
              ),
            ],
          ),
          if (summary.keyPoints.isNotEmpty) ...[
            const SizedBox(height: 8),
            for (var i = 0; i < summary.keyPoints.length; i++)
              Padding(
                padding: EdgeInsets.only(top: i == 0 ? 0 : 4),
                child: Text(
                  '${i + 1}. ${summary.keyPoints[i]}',
                  style: TextStyle(
                    fontSize: UiType.body,
                    color: c.text,
                    height: 1.48,
                  ),
                ),
              ),
          ],
          if (summary.decisions.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '已确认',
              style: TextStyle(
                fontSize: UiType.small,
                fontWeight: FontWeight.w600,
                color: c.muted,
              ),
            ),
            const SizedBox(height: 3),
            for (final d in summary.decisions)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  d,
                  style: TextStyle(
                    fontSize: UiType.body,
                    color: c.text,
                    height: 1.45,
                  ),
                ),
              ),
          ],
          if (summary.actionItems.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '待跟进',
              style: TextStyle(
                fontSize: UiType.small,
                fontWeight: FontWeight.w600,
                color: c.muted,
              ),
            ),
            const SizedBox(height: 3),
            for (final a in summary.actionItems)
              Padding(
                padding: const EdgeInsets.only(top: 2),
                child: Text(
                  [
                    a.task,
                    if (a.owner != null && a.owner!.isNotEmpty) a.owner!,
                    if (a.due != null && a.due!.isNotEmpty) a.due!,
                  ].join('，'),
                  style: TextStyle(
                    fontSize: UiType.body,
                    color: c.text,
                    height: 1.45,
                  ),
                ),
              ),
          ],
          if (findings.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              '联网核对',
              style: TextStyle(
                fontSize: UiType.small,
                fontWeight: FontWeight.w600,
                color: c.muted,
              ),
            ),
            for (final f in findings)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${f.title}（${f.verified ? '已核对' : '待核实'}）',
                      style: TextStyle(
                        fontSize: UiType.small,
                        fontWeight: FontWeight.w600,
                        color: c.text,
                      ),
                    ),
                    Text(
                      f.finding,
                      style: TextStyle(
                        fontSize: UiType.small,
                        color: c.muted,
                        height: 1.45,
                      ),
                    ),
                    if (f.sources.isNotEmpty)
                      Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final src in f.sources)
                            InkWell(
                              onTap: src.url.isEmpty || onOpenUrl == null
                                  ? null
                                  : () => onOpenUrl!(src.url),
                              child: Text(
                                src.label,
                                style: TextStyle(
                                  fontSize: UiType.small,
                                  color: c.blue,
                                  decoration: TextDecoration.underline,
                                ),
                              ),
                            ),
                        ],
                      ),
                  ],
                ),
              ),
          ],
        ],
      ),
    );
  }
}

/// Compact inline coaching / follow-up question card shown inside the unified
/// live timeline without extra border noise.
class LiveCoachingInlineCard extends StatelessWidget {
  const LiveCoachingInlineCard({
    super.key,
    required this.questions,
  });

  final List<String> questions;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      key: const ValueKey('live-coaching-inline-card'),
      margin: const EdgeInsets.only(top: 4, bottom: 8),
      padding: const EdgeInsets.fromLTRB(15, 12, 15, 12),
      decoration: BoxDecoration(
        color: c.surfaceSubtle,
        borderRadius: BorderRadius.circular(UiRadius.group),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '可追问点',
            style: TextStyle(
              fontSize: UiType.small,
              fontWeight: FontWeight.w600,
              color: c.muted,
            ),
          ),
          const SizedBox(height: 5),
          for (var i = 0; i < questions.length; i++)
            Padding(
              padding: EdgeInsets.only(top: i == 0 ? 0 : 4),
              child: Text(
                questions[i],
                style: TextStyle(
                  fontSize: UiType.body,
                  color: c.text,
                  height: 1.48,
                ),
              ),
            ),
        ],
      ),
    );
  }
}
