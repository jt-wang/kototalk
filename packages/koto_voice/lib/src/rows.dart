import 'package:flutter/material.dart';
import 'package:koto_ui/koto_ui.dart';

import 'choices.dart';
import 'local.dart';
import 'monitor.dart';
import 'sound_check.dart';

/// A labelled group of rows and what goes under it, as one widget.
class _Section extends StatelessWidget {
  const _Section(this.label, this.rows, {this.footer = const []});
  final String label;
  final List<Widget> rows;
  final List<Widget> footer;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      GroupLabel(label),
      if (rows.isNotEmpty) Group(children: rows),
      ...footer,
    ],
  );
}

/// A setup step: done or not, what it found, and the one thing to do.
class StepCell extends StatelessWidget {
  const StepCell({
    super.key,
    required this.done,
    required this.title,
    required this.detail,
    this.action,
  });
  final bool done;
  final String title, detail;
  final (String, VoidCallback)? action;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Cell(
      leading: Icon(
        done ? Icons.check_circle_rounded : Icons.radio_button_unchecked,
        size: 20,
        color: done ? c.text : c.faint,
      ),
      title: title,
      detail: detail,
      trailing: action == null ? null : Link(action!.$1, onPressed: action!.$2),
    );
  }
}

/// 识别和翻译: Soniox or 手机本地, and with 手机本地 what this phone still
/// needs. [local] must have been refreshed for [language].
class EngineSection extends StatelessWidget {
  const EngineSection({
    super.key,
    required this.engine,
    required this.language,
    required this.target,
    required this.local,
    required this.micPermission,
    required this.onEngine,
    required this.onLanguage,
    required this.onRequestMic,
    required this.onCopyReport,
    this.targetName = '日语',
  });

  /// [engineSoniox] or [engineLocal].
  final String engine;

  /// What the user speaks with 手机本地: zh or en.
  final String language;

  /// The language spoken back, its code and its name in the rows.
  final String target, targetName;
  final LocalCheck local;

  /// The app's own RECORD_AUDIO, which the system recognizer asks for.
  final bool micPermission;
  final ValueChanged<String> onEngine, onLanguage;
  final VoidCallback onRequestMic, onCopyReport;

  Future<void> _pickEngine(BuildContext context) async {
    final v = await pickOption<String>(
      context,
      title: '识别和翻译',
      selected: engine,
      choices: [
        Choice(engineSoniox, 'Soniox', detail: engineDetails[engineSoniox]),
        Choice(engineLocal, '手机本地', detail: engineDetails[engineLocal]),
      ],
    );
    if (v != null && v != engine) onEngine(v);
  }

  Future<void> _pickLanguage(BuildContext context) async {
    final v = await pickOption<String>(
      context,
      title: '你说的语言',
      selected: language,
      choices: const [Choice('zh', '中文'), Choice('en', '英文')],
    );
    if (v != null && v != language) onLanguage(v);
  }

  @override
  Widget build(BuildContext context) {
    final st = local.status;
    final code = language;
    // Recognition is of a spoken language (普通话), translation of a written one (中文).
    final written = code == 'en' ? '英语' : '中文';
    final models = st?.hasModels(code, target) ?? false;
    final onLocal = engine == engineLocal;
    Future<void> retry() => local.refresh(code, target);
    final (packDetail, packAction) = switch (st?.system) {
      _ when local.downloads['system'] != null => (
        local.downloads['system']!,
        local.downloads['system']!.startsWith('下载失败')
            ? ('重试', () => local.download('system'))
            : null,
      ),
      null => ('正在检查', null),
      'supported' => (
        st!.packDetail(code),
        ('下载', () => local.download('system')),
      ),
      'unsupported' => (
        st!.packDetail(code),
        ('去系统设置', local.openSpeechSettings),
      ),
      'support_error' ||
      'timeout' ||
      'error' => (st!.packDetail(code), ('重试', retry)),
      _ => (st!.packDetail(code), null),
    };
    final (modelDetail, modelAction) = switch (st) {
      _ when local.downloads['translate'] != null => (
        local.downloads['translate']!,
        local.downloads['translate']!.startsWith('下载失败')
            ? ('重试', () => local.download('translate'))
            : null,
      ),
      null => ('正在检查', null),
      _ when models => ('$written和$targetName，已下载，存在本 App 里', null),
      LocalStatus(modelsError: final String e) => ('检查失败：$e', ('重试', retry)),
      _ => (
        '需要下载$written和$targetName，每种约 50 MB',
        ('下载', () => local.download('translate')),
      ),
    };
    return _Section(
      '识别和翻译',
      [
        Cell(
          title: '方式',
          value: onLocal ? '手机本地' : 'Soniox',
          detail: engineDetails[engine],
          chevron: true,
          onTap: () => _pickEngine(context),
        ),
        if (onLocal) ...[
          Cell(
            title: '你说的语言',
            value: code == 'en' ? '英文' : '中文',
            chevron: true,
            onTap: () => _pickLanguage(context),
          ),
          StepCell(
            done: st?.system == 'installed',
            title: '离线语音识别（把你的话转成文字）',
            detail: packDetail,
            action: packAction,
          ),
          StepCell(
            done: models,
            title: '离线翻译（把文字翻成$targetName）',
            detail: modelDetail,
            action: modelAction,
          ),
          StepCell(
            done: micPermission,
            title: '麦克风权限',
            detail: micPermission
                ? '已允许'
                : '系统的识别功能要求本 App 有麦克风权限，你的声音仍由 Shizuku 录音',
            action: micPermission ? null : ('允许', onRequestMic),
          ),
          Cell(
            title: '复制检查结果',
            detail: '系统返回的原始数据，用不了时发给开发者',
            trailing: Link('复制', onPressed: onCopyReport),
          ),
        ],
      ],
      footer: [
        if (onLocal && local.openedSettings == '打不开系统设置')
          const GroupFooter('打不开系统设置，请自己打开系统设置搜「设备端」', error: true),
        if (onLocal)
          GroupFooter(
            '在手机上把你的话转成文字，在手机上翻成$targetName，$targetName声音仍由 Soniox 合成，它只收到$targetName文字。'
            '下载离线语音识别和离线翻译、翻译组件登记这台手机时会连接 Google。',
          ),
      ],
    );
  }
}

/// 已下载的内容: the system's speech pack once installed, which Android
/// manages, and the translation languages the app stores and can delete.
class DownloadedSection extends StatefulWidget {
  const DownloadedSection({
    super.key,
    required this.local,
    required this.language,
    this.packTitle = '离线语音识别（把你的话转成文字）',
  });
  final LocalCheck local;
  final String language;

  /// The recognizer pack's row, named for whose speech it turns into text.
  final String packTitle;

  @override
  State<DownloadedSection> createState() => _DownloadedSectionState();
}

class _DownloadedSectionState extends State<DownloadedSection> {
  String? _deleteMessage;

  Future<void> _delete(String code, String name) async {
    final ok = await confirmAction(
      context,
      title: '删除$name离线翻译？',
      body: '删除后要重新下载才能用手机本地翻译',
      action: '删除',
      destructive: true,
    );
    if (!ok) return;
    final error = await widget.local.deleteModel(code);
    if (mounted) {
      setState(() => _deleteMessage = error == null ? null : '删除失败：$error');
    }
  }

  @override
  Widget build(BuildContext context) {
    final local = widget.local;
    final st = local.status;
    final names = {...localLanguageNames, 'zh': '中文'};
    final rows = [
      if (st?.system == 'installed')
        Cell(
          title: widget.packTitle,
          detail:
              '${localLanguageName(widget.language)}，由 Android 管理，本 App 删不了。在系统设置里搜「设备端」能找到',
          trailing: Link('去系统设置', onPressed: local.openSpeechSettings),
        ),
      for (final m in st?.models ?? const <String>[])
        Cell(
          title: '离线翻译（${names[m] ?? m}）',
          detail: m == 'en'
              ? '内置在翻译组件里，删不了'
              : '${sizeText(st!.sizes[m])}，存在本 App 里',
          trailing: m == 'en'
              ? null
              : Link(
                  '删除',
                  destructive: true,
                  onPressed: () => _delete(m, names[m] ?? m),
                ),
        ),
    ];
    return _Section(
      '已下载的内容',
      rows,
      footer: [
        if (rows.isEmpty) const GroupFooter('还没有下载离线语音识别或离线翻译'),
        if (_deleteMessage != null) GroupFooter(_deleteMessage!, error: true),
      ],
    );
  }
}

/// 语速, for a group of the synthesized voice's rows.
class SpeedCell extends StatelessWidget {
  const SpeedCell({super.key, required this.speed, required this.onChanged});
  final double speed;
  final ValueChanged<double> onChanged;

  Future<void> _pick(BuildContext context) async {
    final v = await pickOption<double>(
      context,
      title: '语速',
      selected: speed,
      choices: [for (final e in speeds.entries) Choice(e.key, e.value)],
    );
    if (v != null) onChanged(v);
  }

  @override
  Widget build(BuildContext context) => Cell(
    title: '语速',
    value: speeds[speed],
    chevron: true,
    onTap: () => _pick(context),
  );
}

/// 试音: one sentence, heard back with the voice and speed chosen now.
class SoundCheckSection extends StatefulWidget {
  const SoundCheckSection({
    super.key,
    required this.checker,
    required this.prompt,
    required this.detail,
    required this.micPermission,
    required this.onStart,
    required this.onRequestMic,
    required this.onOpenAppSettings,
    this.blocked,
    this.local = false,
    this.targetName = '日语',
  });

  final SoundChecker checker;

  /// What to say and what the user hears, such as 说一句中文或英文，听日语效果.
  final String prompt;

  /// Where it plays and when to try, under [prompt].
  final String detail;

  /// The app's own RECORD_AUDIO.
  final bool micPermission;

  /// Asks what the app must ask first (such as consent), then calls
  /// [SoundChecker.start].
  final VoidCallback onStart;
  final VoidCallback onRequestMic, onOpenAppSettings;

  /// Shown instead of the button when it cannot start at all (no key).
  final String? blocked;

  /// 手机本地 recognizes, not Soniox.
  final bool local;

  /// The language it speaks back, as the rows name it.
  final String targetName;

  @override
  State<SoundCheckSection> createState() => _SoundCheckSectionState();
}

class _SoundCheckSectionState extends State<SoundCheckSection> {
  bool _askedMic = false;

  void _requestMic() {
    setState(() => _askedMic = true);
    widget.onRequestMic();
  }

  @override
  Widget build(BuildContext context) {
    final w = widget;
    final c = w.checker;
    final (title, detail, action) = switch (c.phase) {
      CheckPhase.idle when w.blocked != null => (w.blocked!, null, null),
      CheckPhase.idle when !w.micPermission => (
        '需要麦克风权限',
        '只在试音时录你说的这一句',
        ('允许', _requestMic),
      ),
      CheckPhase.idle => (
        w.prompt,
        w.detail,
        (c.translation.isEmpty ? '试音' : '再试一次', w.onStart),
      ),
      CheckPhase.connecting => (
        w.local ? '正在启动手机识别…' : '正在连接 Soniox…',
        null,
        ('取消', c.cancel),
      ),
      CheckPhase.listening => (
        '请说一句话',
        '说完停一下，或点说完了',
        ('说完了', c.finishSpeaking),
      ),
      CheckPhase.translating => ('正在识别和翻译…', null, ('取消', c.cancel)),
      CheckPhase.synthesizing => (
        '正在合成${w.targetName}…',
        null,
        ('取消', c.cancel),
      ),
      CheckPhase.playing => ('正在播放', null, ('停止', c.cancel)),
    };
    return _Section(
      '试音',
      [
        Cell(
          title: title,
          detail: detail,
          trailing: action == null
              ? null
              : Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    if (c.phase == CheckPhase.listening)
                      Link('取消', onPressed: c.cancel),
                    Link(action.$1, onPressed: action.$2),
                  ],
                ),
        ),
        if (c.original.isNotEmpty || c.translation.isNotEmpty)
          Cell(
            title: c.translation.isEmpty ? '…' : c.translation,
            detail: c.original,
          ),
      ],
      footer: [
        if (!w.micPermission && _askedMic)
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: UiSpace.l),
            child: Note(
              '没有弹出授权？',
              action: '去系统设置里允许',
              onAction: w.onOpenAppSettings,
            ),
          ),
        if (!c.busy && c.message != null)
          GroupFooter(c.message!, error: true)
        else if (!c.busy && c.playedOn.isNotEmpty)
          GroupFooter('已在${c.playedOn}播放'),
      ],
    );
  }
}

/// 自己听's rows for a session's group: the switch with [SelfMonitor.note],
/// and while it is on, its volume.
List<Widget> selfMonitorRows(BuildContext context, SelfMonitor m) {
  final c = context.colors;
  final s = m.settings;
  return [
    Cell(
      leading: Icon(Icons.hearing_outlined, size: 20, color: c.muted),
      title: '自己听',
      detail: m.note,
      switchValue: s.monitor && m.available,
      onSwitch: m.available ? m.setOn : null,
      enabled: m.available,
    ),
    if (s.monitor && m.available)
      Padding(
        padding: const EdgeInsets.fromLTRB(UiSpace.s, 4, UiSpace.l, 10),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Expanded(
                  child: Slider(
                    value: s.monitorVolume,
                    min: 0.1,
                    divisions: 9,
                    label: SelfMonitor.percent(s.monitorVolume),
                    onChanged: m.setVolume,
                  ),
                ),
                Text(
                  SelfMonitor.percent(s.monitorVolume),
                  style: TextStyle(fontSize: UiType.body, color: c.muted),
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(left: UiSpace.s),
              child: Text(
                '最大不超过通话音量，听不清时调大通话音量',
                style: TextStyle(fontSize: UiType.small, color: c.muted),
              ),
            ),
          ],
        ),
      ),
  ];
}
