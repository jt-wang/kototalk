import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:koto_ui/koto_ui.dart';

import 'diagnostics.dart';
import 'native.dart';
import 'record.dart';
import 'settings.dart';

/// Voxt-monochrome diagnostics & privacy-tiered log export page.
class DiagnosticsPage extends StatefulWidget {
  const DiagnosticsPage({
    super.key,
    required this.settings,
    required this.phone,
    this.log,
  });

  final CallSettings settings;
  final Phone phone;
  final DiagnosticsLog? log;

  @override
  State<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends State<DiagnosticsPage> {
  DiagTimeRange _range = DiagTimeRange.last30Minutes;
  bool _exporting = false;

  DiagnosticsLog get _log => widget.log ?? DiagnosticsLog.shared;

  Future<void> _exportAndShare() async {
    if (_exporting) return;
    setState(() => _exporting = true);
    try {
      final file = await _log.exportToFile(
        appVersion: appVersion,
        settings: widget.settings,
        range: _range,
      );
      await widget.phone.shareFiles(
        [file.path],
        mimeType: 'text/plain',
        subject: 'KotoTalk 诊断日志',
      );
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('导出失败：$e')),
        );
      }
    } finally {
      if (mounted) setState(() => _exporting = false);
    }
  }

  Future<void> _copyReport() async {
    final text = _log.exportReport(
      appVersion: appVersion,
      settings: widget.settings,
      range: _range,
    );
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已复制脱敏诊断日志')),
      );
    }
  }

  void _clear() {
    _log.clear();
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text('已清空诊断日志')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(title: const Text('诊断与日志')),
      body: ListenableBuilder(
        listenable: _log,
        builder: (context, _) {
          final cfg = _log.config;
          final health = _log.latestAudioHealth();
          final recent = _log.filtered(_range).reversed.take(50).toList();
          return ListView(
            padding: const EdgeInsets.fromLTRB(UiSpace.l, UiSpace.s, UiSpace.l, 32),
            children: [
              const GroupLabel('收音健康状态'),
              Group(
                children: [
                  Cell(
                    key: const ValueKey('diag-health-cell'),
                    title: health.label,
                    value: '${_log.count} 条事件',
                    detail: health.detail,
                  ),
                ],
              ),
              const GroupLabel('记录与隐私'),
              Group(
                children: [
                  Cell(
                    key: const ValueKey('diag-toggle-enabled'),
                    title: '记录诊断日志',
                    detail: '默认仅记录事件时间、电平、信噪比和错误码，不存密钥与音频',
                    switchValue: cfg.enabled,
                    onSwitch: (v) => _log.setConfig(cfg.copyWith(enabled: v)),
                  ),
                  Cell(
                    key: const ValueKey('diag-toggle-text'),
                    title: '包含转写文本（排障用）',
                    detail: '默认关闭；仅在反馈识别异常且愿意附带文字时临时开启',
                    switchValue: cfg.includeTextContent,
                    onSwitch: (v) =>
                        _log.setConfig(cfg.copyWith(includeTextContent: v)),
                  ),
                  Cell(
                    key: const ValueKey('diag-range'),
                    title: '导出时间范围',
                    value: _range.label,
                    chevron: true,
                    onTap: () async {
                      final picked = await showModalBottomSheet<DiagTimeRange>(
                        context: context,
                        builder: (ctx) => SafeArea(
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              for (final r in DiagTimeRange.values)
                                ListTile(
                                  title: Text(r.label),
                                  trailing: r == _range
                                      ? Icon(Icons.check_rounded, color: c.text)
                                      : null,
                                  onTap: () => Navigator.pop(ctx, r),
                                ),
                            ],
                          ),
                        ),
                      );
                      if (picked != null && mounted) {
                        setState(() => _range = picked);
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: UiSpace.m),
              Button(
                _exporting ? '正在导出…' : '导出并分享诊断日志',
                expand: true,
                onPressed: _exporting ? null : () => unawaited(_exportAndShare()),
              ),
              const SizedBox(height: UiSpace.s),
              Row(
                children: [
                  Expanded(
                    child: Button(
                      '复制日志摘要',
                      primary: false,
                      onPressed: () => unawaited(_copyReport()),
                    ),
                  ),
                  const SizedBox(width: UiSpace.s),
                  Expanded(
                    child: Button(
                      '清空日志',
                      primary: false,
                      onPressed: _clear,
                    ),
                  ),
                ],
              ),
              GroupLabel('最近事件（${recent.length}）'),
              if (recent.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 28),
                  child: Center(
                    child: Text(
                      '当前时间范围内暂无事件',
                      style: TextStyle(fontSize: UiType.body, color: c.muted),
                    ),
                  ),
                )
              else
                Group(
                  children: [
                    for (final ev in recent)
                      Cell(
                        title: '[${ev.category.name}] ${ev.name}',
                        value: ev.durationMs != null ? '${ev.durationMs} ms' : null,
                        detail: [
                          ev.timestamp.toLocal().toIso8601String().substring(11, 19),
                          if (ev.fields.isNotEmpty)
                            ev.fields.entries
                                .map((e) => '${e.key}=${e.value}')
                                .join(' '),
                        ].join('  '),
                      ),
                  ],
                ),
            ],
          );
        },
      ),
    );
  }
}
