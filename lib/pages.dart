import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;

import 'package:flutter/material.dart';
import 'package:path_provider/path_provider.dart';
import 'package:koto_app_picker/app_picker.dart';
import 'package:koto_caption_bar/bar_settings.dart';
import 'package:koto_meeting_notes/chatgpt_oauth.dart';
import 'package:koto_meeting_notes/mcp_client.dart';
import 'package:koto_meeting_notes/meeting_markdown.dart';
import 'package:koto_ui/koto_ui.dart';
import 'package:koto_meeting_notes/citations.dart';
import 'package:koto_meeting_notes/tags.dart';
import 'package:koto_voice/koto_voice.dart'
    show
        DownloadedSection,
        LocalCheck,
        LocalStatus,
        SelfMonitor,
        SoundCheckSection,
        SoundChecker,
        SpeedCell,
        StepCell,
        localLanguageName,
        micChoices,
        selfMonitorRows;

import 'agent.dart';
import 'ask_ai_ui.dart';
import 'brand_icon.dart';
import 'call.dart';
import 'chatgpt_ui.dart';
import 'cost.dart';
import 'diagnostics_ui.dart';
import 'gateway.dart';
import 'languages.dart';
import 'licenses.dart';
import 'live_summary_view.dart';
import 'llm.dart';
import 'mcp_ui.dart';
import 'memory.dart';
import 'native.dart';
import 'onboarding.dart';
import 'record.dart';
import 'settings.dart';
import 'speech_providers.dart';

/// "12:05", or "1:02:05" past an hour.
String clockOf(int ms) {
  final s = ms ~/ 1000;
  String two(int n) => n.toString().padLeft(2, '0');
  return s >= 3600
      ? '${s ~/ 3600}:${two(s ~/ 60 % 60)}:${two(s % 60)}'
      : '${two(s ~/ 60)}:${two(s % 60)}';
}

String dateOf(DateTime t) {
  String two(int n) => n.toString().padLeft(2, '0');
  return '${t.month}月${t.day}日 ${two(t.hour)}:${two(t.minute)}';
}

/// Text in one of the four sizes, in the text, muted or red colour.
TextStyle _text(
  BuildContext context,
  double size, {
  bool muted = false,
  bool red = false,
  FontWeight? weight,
}) {
  final c = context.colors;
  return TextStyle(
    fontSize: size,
    height: 1.4,
    fontWeight: weight,
    color: red
        ? c.red
        : muted
        ? c.muted
        : c.text,
  );
}

/// Page content's padding: groups sit 16 from the edges.
const _page = EdgeInsets.fromLTRB(UiSpace.l, 0, UiSpace.l, 32);

Future<Directory> _resolveCacheDir(Future<Directory> Function()? override) async {
  if (override != null) return override();
  try {
    return await getTemporaryDirectory();
  } catch (_) {
    return Directory.systemTemp;
  }
}

Future<String?> editText(
  BuildContext context, {
  required String title,
  String initial = '',
  String? hint,
  bool multiline = false,
  bool secret = false,
}) {
  final c = TextEditingController(text: initial);
  return showDialog<String>(
    context: context,
    builder: (context) => AlertDialog(
      title: Text(title),
      content: TextField(
        controller: c,
        autofocus: true,
        obscureText: secret,
        minLines: multiline ? 4 : 1,
        maxLines: multiline ? 10 : 1,
        decoration: InputDecoration(hintText: hint, hintMaxLines: 2),
      ),
      actions: [
        Link('取消', onPressed: () => Navigator.pop(context)),
        Link('保存', onPressed: () => Navigator.pop(context, c.text)),
      ],
    ),
  );
}

class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.native,
    required this.settings,
    required this.call,
    this.cacheDir,
    this.mcpTransport,
    this.gatewayServer,
  });
  final Phone native;
  final CallSettings settings;
  final Call call;
  final Future<Directory> Function()? cacheDir;
  final McpTransport? mcpTransport;
  final PixelGatewayServer? gatewayServer;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  NativeState _state = const NativeState();
  StreamSubscription<Map<Object?, Object?>>? _sub;
  String? _startError;
  bool _starting = false;
  List<CallRecord> _recent = const [];
  bool _wasRunning = false;

  /// What this call is about; only the agent reads it.
  final _topic = TextEditingController();

  /// Whether to start directly in autonomous AI Agent call mode.
  bool _startAutonomous = false;

  /// Active bottom tab: 0 = 对话, 1 = 记录, 2 = 设置.
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    _wasRunning = widget.call.running;
    widget.call.addListener(_onCallChanged);
    _sub = widget.native.events.listen((e) {
      if (e['event'] == 'state') {
        setState(() => _state = NativeState.fromMap(e));
      }
    });
    unawaited(
      widget.native.state().then((s) {
        if (mounted) setState(() => _state = s);
      }),
    );
    if (widget.settings.localPair case final p?) {
      unawaited(widget.call.local.refresh(p.source, p.target));
    }
    if (widget.call.apps.apps?.isEmpty ?? true) {
      unawaited(widget.call.apps.load());
    }
    unawaited(_refreshRecent());
  }

  void _onCallChanged() {
    final running = widget.call.running;
    if (_wasRunning && !running) {
      unawaited(_refreshRecent());
    }
    _wasRunning = running;
  }

  Future<void> _refreshRecent() async {
    try {
      final list = await widget.call.store.list();
      if (mounted) setState(() => _recent = list.take(3).toList());
    } catch (_) {}
  }

  @override
  void dispose() {
    widget.call.removeListener(_onCallChanged);
    unawaited(_sub?.cancel());
    _topic.dispose();
    super.dispose();
  }

  Future<void> _start() async {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _starting = true;
      _startError = null;
    });
    final why = await widget.call.start(
      topic: widget.settings.aiCallReady ? _topic.text : '',
      initialControlMode: _startAutonomous && widget.settings.aiCallReady
          ? CallControlMode.agentAuto
          : CallControlMode.humanTranslated,
    );
    if (!mounted) return;
    setState(() {
      _starting = false;
      _startError = why;
      if (why == null) _topic.clear();
    });
  }

  Future<void> _open(Widget page) async {
    await Navigator.push(context, MaterialPageRoute<void>(builder: (_) => page));
    if (mounted) unawaited(_refreshRecent());
  }

  void _replayOnboarding() {
    Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => OnboardingFlowPage(
          native: widget.native,
          settings: widget.settings,
          call: widget.call,
          mcpTransport: widget.mcpTransport,
          isReplay: true,
          onFinished: () {},
        ),
      ),
    );
  }

  // The bar's settings button works during a call too: then 自己听 shows,
  // and 试音 and the bar preview, which need the phone to themselves, do not.
  SettingsPage _settingsPage() => widget.call.running
      ? SettingsPage(
          settings: widget.settings,
          phone: widget.native,
          memory: widget.call.memory,
          inCall: true,
          monitor: widget.call.monitor,
          local: widget.call.local,
          mcpTransport: widget.mcpTransport,
          gatewayServer: widget.gatewayServer,
          onReplayOnboarding: _replayOnboarding,
        )
      : SettingsPage(
          settings: widget.settings,
          phone: widget.native,
          memory: widget.call.memory,
          newChecker: widget.call.newSoundChecker,
          local: widget.call.local,
          mcpTransport: widget.mcpTransport,
          gatewayServer: widget.gatewayServer,
          onReplayOnboarding: _replayOnboarding,
        );

  Future<void> _showModeAndLanguageSheet(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => ListenableBuilder(
        listenable: widget.settings,
        builder: (ctx, _) {
          final s = widget.settings;
          final onlineOnlyTranscribe = !s.translate && s.localSide.isEmpty;
          return Padding(
            padding: const EdgeInsets.fromLTRB(UiSpace.l, 0, UiSpace.l, 28),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '模式与语言',
                    style: _text(ctx, UiType.item, weight: FontWeight.w600),
                  ),
                  const SizedBox(height: UiSpace.m),
                  Group(
                    children: [
                      ModeCell(settings: s),
                      if (onlineOnlyTranscribe)
                        const Cell(
                          title: '自动识别所有语言',
                          detail: '在线转写自动识别中/英/日/韩等所有语言，无需手动选择',
                        )
                      else
                        _LanguageBar(s),
                    ],
                  ),
                  GroupFooter(
                    s.localSide.isEmpty
                        ? (s.translate
                              ? '在线 Soniox 默认自动识别对方语言，无需提前选语言；也可以手动锁定对方语言'
                              : '在线只转写自动识别所有语言，不翻译、不产生翻译费用')
                        : '手机本地离线识别需要明确选择对方语言，或在设置中切回在线 Soniox',
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _showPartsSheet(BuildContext context) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (_) => ListenableBuilder(
        listenable: widget.settings,
        builder: (ctx, _) {
          final s = widget.settings;
          return Padding(
            padding: const EdgeInsets.fromLTRB(UiSpace.l, 0, UiSpace.l, 28),
            child: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '这通电话开哪些',
                    style: _text(ctx, UiType.item, weight: FontWeight.w600),
                  ),
                  const SizedBox(height: UiSpace.m),
                  Parts(settings: s),
                  GroupFooter(
                    [
                      ?hearingNote(s),
                      '关掉的部分不识别、不上传、不计费；通话中也能随时切换',
                    ].join('\n'),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Future<void> _showDialPhoneSheet(BuildContext context) async {
    final s = widget.settings;
    final numCtrl = TextEditingController();
    final canStart =
        !_starting &&
        _state.missingFor(s.captureMode) == null &&
        s.speechReady &&
        !s.localNeedsExplicitLanguage &&
        (!_startAutonomous || s.aiCallReady);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) {
        final c = UiColors.of(ctx);
        return Padding(
          padding: EdgeInsets.fromLTRB(
            UiSpace.l,
            0,
            UiSpace.l,
            MediaQuery.viewInsetsOf(ctx).bottom + 28,
          ),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '拨打电话',
                  style: _text(ctx, UiType.item, weight: FontWeight.w600),
                ),
                const SizedBox(height: 6),
                Text(
                  _startAutonomous
                      ? '输入号码后将拉起拨号，接通即可由 AI 替你对话。'
                      : '输入号码后将拉起拨号，接通即可开始。',
                  style: _text(ctx, UiType.small, muted: true),
                ),
                const SizedBox(height: UiSpace.m),
                Group(
                  children: [
                    FieldCell(
                      label: '电话号码',
                      controller: numCtrl,
                      hint: '例如 03-1234-5678 或 +81...',
                    ),
                    if (_startAutonomous)
                      Cell(
                        title: '要办的事',
                        value: _topic.text.trim().isEmpty
                            ? '未填写'
                            : _topic.text.trim(),
                        detail: _topic.text.trim().isEmpty
                            ? '建议先写明时间、人数或姓名'
                            : null,
                      ),
                  ],
                ),
                const SizedBox(height: UiSpace.m),
                if (!canStart)
                  Padding(
                    padding: const EdgeInsets.only(bottom: UiSpace.s),
                    child: Text(
                      _startAutonomous && !s.aiCallReady
                          ? '请先在设置中登录 AI 助手，或开启 Soniox Omnio。'
                          : '请先完成首页下方的设置项。',
                      style: TextStyle(fontSize: UiType.small, color: c.red),
                    ),
                  ),
                Button(
                  canStart ? '去拨号' : '打开拨号盘',
                  primary: true,
                  expand: true,
                  onPressed: () async {
                    final number = numCtrl.text.trim();
                    if (number.isEmpty) return;
                    Navigator.pop(ctx);
                    if (canStart) {
                      await _start();
                    }
                    await widget.native.dialPhone(number);
                  },
                ),
              ],
            ),
          ),
        );
      },
    );
    numCtrl.dispose();
  }

  String _modeLangSummary(CallSettings s) {
    if (!s.translate) {
      return '仅记录（不翻译）';
    }
    if (s.theirAuto) {
      return '自动识别 → ${languageName(s.myLanguage)}';
    }
    return '${languageName(s.myLanguage)} ⇄ ${languageName(s.theirLanguage)}';
  }

  List<CallRecord> _mergedRecent(Call call) {
    final map = <String, CallRecord>{};
    if (call.last case final last?) map[last.id] = last;
    for (final r in _recent) {
      map.putIfAbsent(r.id, () => r);
    }
    final list = map.values.toList()
      ..sort((a, b) => b.startedAt.compareTo(a.startedAt));
    return list.take(3).toList();
  }

  Future<void> _openGlobalAi(List<CallRecord> seed) async {
    final call = widget.call;
    final pool = seed.isNotEmpty ? seed : await call.store.list();
    if (!mounted) return;
    await showAskMeetingSheet(
      context,
      call: call,
      settings: widget.settings,
      native: widget.native,
      records: pool,
      allRecords: pool,
      loadAllRecords: () => call.store.list(),
      onJumpToCitation: (citation) {
        unawaited(
          call.store.list().then((all) {
            final target = all
                .where((r) => r.id == citation.recordingId)
                .firstOrNull;
            if (target == null || !mounted) return;
            Navigator.push(
              context,
              MaterialPageRoute<void>(
                builder: (_) => RecordPage(
                  record: target,
                  call: call,
                  settings: widget.settings,
                  native: widget.native,
                  cacheDir: widget.cacheDir,
                  mcpTransport: widget.mcpTransport,
                  initialHighlightMs: citation.startMs,
                  initialHighlightQuote: citation.quote,
                ),
              ),
            );
          }),
        );
      },
      onOpenSettings: () => unawaited(_open(_settingsPage())),
    );
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.settings,
      widget.call,
      widget.call.memory,
      widget.call.local,
      widget.call.apps,
    ]),
    builder: (context, _) {
      final call = widget.call;
      final c = context.colors;
      if (call.running) {
        return Scaffold(
          appBar: AppBar(
            title: const Text('KotoTalk'),
            titleSpacing: UiSpace.l,
            actions: [
              IconButton(
                tooltip: '设置',
                icon: const Icon(Icons.settings_outlined, size: 20),
                onPressed: () => unawaited(_open(_settingsPage())),
              ),
              const SizedBox(width: 6),
            ],
          ),
          body: RunningView(
            call: call,
            settings: widget.settings,
            phone: widget.native,
          ),
        );
      }
      final body = switch (_tab) {
        1 => RecordsPage(
          call: call,
          settings: widget.settings,
          native: widget.native,
          cacheDir: widget.cacheDir,
          mcpTransport: widget.mcpTransport,
          embedded: true,
        ),
        2 => SettingsPage(
          settings: widget.settings,
          phone: widget.native,
          memory: call.memory,
          newChecker: call.newSoundChecker,
          local: call.local,
          mcpTransport: widget.mcpTransport,
          gatewayServer: widget.gatewayServer,
          embedded: true,
          onReplayOnboarding: _replayOnboarding,
        ),
        _ => _idle(context),
      };
      return Scaffold(
        appBar: AppBar(
          title: Text(switch (_tab) {
            1 => '记录',
            2 => '设置',
            _ => 'KotoTalk',
          }),
          titleSpacing: UiSpace.l,
          actions: [
            if (_tab != 2)
              IconButton(
                key: const ValueKey('home-appbar-ask-ai'),
                tooltip: '问 AI',
                icon: const Icon(Icons.auto_awesome_outlined, size: 20),
                onPressed: () => unawaited(_openGlobalAi(_mergedRecent(call))),
              ),
            const SizedBox(width: 6),
          ],
        ),
        body: body,
        bottomNavigationBar: Container(
          decoration: BoxDecoration(
            color: c.background,
            border: Border(top: BorderSide(color: c.line, width: uiHairline)),
          ),
          child: SafeArea(
            top: false,
            child: SizedBox(
              height: 58,
              child: Row(
                children: [
                  _NavTab(
                    key: const ValueKey('nav-tab-talk'),
                    icon: Icons.mic_none_rounded,
                    activeIcon: Icons.mic_rounded,
                    label: '对话',
                    active: _tab == 0,
                    onTap: () => setState(() => _tab = 0),
                  ),
                  _NavTab(
                    key: const ValueKey('nav-tab-records'),
                    icon: Icons.article_outlined,
                    activeIcon: Icons.article_rounded,
                    label: '记录',
                    active: _tab == 1,
                    onTap: () => setState(() => _tab = 1),
                  ),
                  _NavTab(
                    key: const ValueKey('nav-tab-settings'),
                    icon: Icons.tune_rounded,
                    activeIcon: Icons.tune_rounded,
                    label: '设置',
                    active: _tab == 2,
                    onTap: () => setState(() => _tab = 2),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    },
  );

  Widget _idle(BuildContext context) {
    final s = widget.settings, call = widget.call, st = _state;
    final c = context.colors;
    final missing = st.missingFor(s.captureMode);
    final pair = s.localPair, local = call.local;
    final localMissing = pair != null && local.checkedSource == pair.source
        ? local.missing(mic: st.mic)
        : const <String>[];
    final localNeedsLang = s.localNeedsExplicitLanguage;
    final speechOk = s.speechReady;
    final ready =
        missing == null &&
        speechOk &&
        !localNeedsLang &&
        localMissing.isEmpty &&
        !_starting;

    // Single primary blocker for the condensed inline setup banner.
    final ({String title, String detail, String action, VoidCallback onTap})?
    blocker = missing != null
        ? switch (s.captureMode) {
            CaptureMode.mic => (
              title: missing,
              detail: '打开麦克风即可记录线下开会、面对面与电脑外放声音',
              action: '去开启',
              onTap: widget.native.requestMic,
            ),
            CaptureMode.playback => (
              title: missing,
              detail: '同时录麦克风与手机内录（网课、播客及允许内录的 App）',
              action: '去开启',
              onTap: widget.native.requestMic,
            ),
            CaptureMode.accessibilityMic =>
              !st.mic
                  ? (
                      title: missing,
                      detail: '需要麦克风权限用于外放通话并发记录',
                      action: '去开启',
                      onTap: widget.native.requestMic,
                    )
                  : (
                      title: missing,
                      detail: '开启后可在微信语音、腾讯会议外放时不被系统静音',
                      action: '去开启',
                      onTap: widget.native.openAccessibilitySettings,
                    ),
            CaptureMode.shizuku => (
              title: missing,
              detail: '通过 Shizuku 听到会议声音并把译文说进会议 App',
              action: st.shizukuInstalled && st.shizukuRunning ? '去授权' : '打开',
              onTap: st.shizukuInstalled && st.shizukuRunning
                  ? widget.native.requestShizukuPermission
                  : widget.native.openShizuku,
            ),
          }
        : !speechOk
        ? (
            title: s.speechPreset == 'soniox'
                ? (s.sonioxKey.isEmpty
                      ? (s.translate ? '填 Soniox API Key' : '配置语音识别服务')
                      : '同意发送声音给 Soniox')
                : '配置语音识别服务',
            detail: s.speechPreset == 'soniox'
                ? (s.sonioxKey.isEmpty && !s.translate
                      ? '支持硅基流动、豆包、通义千问、OpenAI、Soniox 等 16 家服务'
                      : '在线识别、自动语言检测与实时翻译由 Soniox 完成')
                : '当前选择：${speechPresetById(s.speechPreset).label}',
            action: '去设置',
            onTap: () => unawaited(_open(_settingsPage())),
          )
        : localNeedsLang
        ? (
            title: '手机本地需要指定对方语言',
            detail: '离线模型不支持自动识别，请点这里选择语言或切回在线 Soniox',
            action: '去选择',
            onTap: () => unawaited(_showModeAndLanguageSheet(context)),
          )
        : localMissing.isNotEmpty
        ? (
            title: '手机本地还差${localMissing.join('、')}',
            detail: '在设置的识别和翻译里补上，或换回在线 Soniox',
            action: '去补上',
            onTap: () => unawaited(_open(_settingsPage())),
          )
        : null;

    final optionalPerms = <({String label, VoidCallback onTap})>[
      if (!st.notifications)
        (label: '允许通知', onTap: widget.native.requestNotifications),
      if (!st.overlay)
        (label: '悬浮字幕权限', onTap: widget.native.openOverlaySettings),
    ];

    final recentCalls = _mergedRecent(call);
    final orbLabel = _starting
        ? '正在开始…'
        : _startAutonomous
        ? '开始 AI 代打'
        : st.inPhoneCall
        ? (s.translate ? '接入通话翻译' : '接入通话记录')
        : !s.translate
        ? '开始记录'
        : s.speakForMe
        ? '开始通话翻译'
        : '开始实时字幕';
    final orbSub = _startAutonomous
        ? 'AI 替你对话，随时可插话或接管'
        : !s.translate
        ? '原声记录并实时总结，不翻译'
        : s.speakForMe
        ? '你说${languageName(s.myLanguage)}，对方听外语'
        : '实时看双语字幕，不改你的麦克风';
    final hasTopic = _topic.text.trim().isNotEmpty;

    return Column(
      children: [
        Expanded(
          child: SingleChildScrollView(
            padding: const EdgeInsets.fromLTRB(UiSpace.l, UiSpace.s, UiSpace.l, UiSpace.l),
            child: Column(
              key: const ValueKey('hero-start-card'),
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                // 1. Quiet top language/mode pill (supports record-only without translation).
                Center(
                  child: _QuickMetaPill(
                    key: const ValueKey('pill-mode-lang'),
                    icon: s.translate ? Icons.language_rounded : Icons.mic_none_rounded,
                    label: _modeLangSummary(s),
                    onTap: () => unawaited(_showModeAndLanguageSheet(context)),
                  ),
                ),

                // 2. Passive call-detected context strip (user picks record-only vs translate naturally).
                if (st.inPhoneCall) ...[
                  const SizedBox(height: UiSpace.m),
                  Container(
                    key: const ValueKey('call-detected-strip'),
                    padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                    decoration: BoxDecoration(
                      color: c.surfaceSubtle,
                      borderRadius: BorderRadius.circular(UiRadius.group),
                      border: Border.all(color: c.line, width: uiHairline),
                    ),
                    child: Wrap(
                      spacing: UiSpace.s,
                      runSpacing: UiSpace.xs,
                      alignment: WrapAlignment.spaceBetween,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(Icons.phone_in_talk_outlined, size: 16, color: c.text),
                            const SizedBox(width: 8),
                            Text(
                              '检测到通话中',
                              style: _text(context, UiType.small, weight: FontWeight.w600),
                            ),
                          ],
                        ),
                        Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            _ChoiceChipFlat(
                              key: const ValueKey('call-mode-record'),
                              label: '仅记录',
                              selected: !s.translate,
                              onTap: () => unawaited(() async {
                                setState(() => _startAutonomous = false);
                                await s.setTranslate(false);
                                await s.setSpeakForMe(false);
                              }()),
                            ),
                            const SizedBox(width: 6),
                            _ChoiceChipFlat(
                              key: const ValueKey('call-mode-translate'),
                              label: '双向翻译',
                              selected: s.translate,
                              onTap: () => unawaited(() async {
                                await s.setTranslate(true);
                                await s.setSpeakForMe(true);
                              }()),
                            ),
                          ],
                        ),
                      ],
                    ),
                  ),
                ],

                // 3. Persistent Story-First Hero Orb (never a dead disabled button).
                const SizedBox(height: 36),
                Center(
                  child: Semantics(
                    button: true,
                    label: orbLabel,
                    child: InkWell(
                      key: const ValueKey('hero-start-button'),
                      borderRadius: BorderRadius.circular(UiRadius.sheet),
                      onTap: _starting
                          ? null
                          : () {
                              if (ready && (!_startAutonomous || s.aiCallReady)) {
                                unawaited(_start());
                              } else if (blocker != null) {
                                blocker.onTap();
                              } else if (_startAutonomous && !s.aiCallReady) {
                                unawaited(_open(_settingsPage()));
                              }
                            },
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: UiSpace.l,
                          vertical: UiSpace.s,
                        ),
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Container(
                              width: 112,
                              height: 112,
                              decoration: BoxDecoration(
                                color: c.text,
                                shape: BoxShape.circle,
                                border: ready
                                    ? null
                                    : Border.all(
                                        color: c.line.withValues(alpha: 0.6),
                                        width: 1,
                                      ),
                              ),
                              child: Center(
                                child: _starting
                                    ? SizedBox.square(
                                        dimension: 28,
                                        child: CircularProgressIndicator(
                                          strokeWidth: 2.5,
                                          color: c.onText,
                                        ),
                                      )
                                    : Icon(
                                        _startAutonomous
                                            ? Icons.smart_toy_outlined
                                            : s.translate
                                            ? Icons.translate_rounded
                                            : Icons.mic_rounded,
                                        size: 38,
                                        color: c.onText,
                                      ),
                              ),
                            ),
                            const SizedBox(height: UiSpace.l),
                            Text(
                              orbLabel,
                              textAlign: TextAlign.center,
                              style: _text(
                                context,
                                UiType.title,
                                weight: FontWeight.w600,
                              ).copyWith(letterSpacing: -0.3),
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 2),
                Text(
                  orbSub,
                  textAlign: TextAlign.center,
                  style: _text(context, UiType.body, muted: true),
                ),

                // 4. Flat quiet utility links (no heavy 2x2 grid or nested cards).
                const SizedBox(height: UiSpace.l),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: UiSpace.s,
                  runSpacing: UiSpace.xs,
                  children: [
                    _QuickMetaPill(
                      key: const ValueKey('pill-parts'),
                      icon: Icons.tune_rounded,
                      label: '通话设置',
                      onTap: () => unawaited(_showPartsSheet(context)),
                    ),
                    if (!Platform.isIOS)
                      _QuickMetaPill(
                        key: const ValueKey('hero-dial-phone-button'),
                        icon: Icons.call_outlined,
                        label: '拨号',
                        onTap: () => unawaited(_showDialPhoneSheet(context)),
                      ),
                  ],
                ),

                if ((_startError ?? call.problem) case final why?) ...[
                  const SizedBox(height: UiSpace.m),
                  Note(
                    _startError ?? '上一通停了：$why',
                    tone: NoteTone.error,
                  ),
                ],

                // 5. Single calm setup banner when something is missing.
                if (blocker != null || optionalPerms.isNotEmpty) ...[
                  const SizedBox(height: UiSpace.xl),
                  Container(
                    key: const ValueKey('setup-banner'),
                    padding: const EdgeInsets.all(UiSpace.m),
                    decoration: BoxDecoration(
                      color: c.group,
                      borderRadius: BorderRadius.circular(UiRadius.group),
                      border: Border.all(
                        color: blocker != null ? c.red.withValues(alpha: 0.4) : c.line,
                        width: uiHairline,
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (blocker != null)
                          InkWell(
                            onTap: blocker.onTap,
                            borderRadius: BorderRadius.circular(UiRadius.control),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(vertical: 4),
                              child: Row(
                                children: [
                                  Icon(
                                    Icons.info_outline_rounded,
                                    size: 20,
                                    color: c.red,
                                  ),
                                  const SizedBox(width: UiSpace.m),
                                  Expanded(
                                    child: Column(
                                      crossAxisAlignment: CrossAxisAlignment.start,
                                      children: [
                                        Text(
                                          blocker.title,
                                          style: _text(
                                            context,
                                            UiType.body,
                                            weight: FontWeight.w600,
                                          ),
                                        ),
                                        const SizedBox(height: 2),
                                        Text(
                                          blocker.detail,
                                          style: _text(
                                            context,
                                            UiType.small,
                                            muted: true,
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                  const SizedBox(width: UiSpace.s),
                                  Text(
                                    blocker.action,
                                    style: _text(
                                      context,
                                      UiType.body,
                                      weight: FontWeight.w600,
                                    ),
                                  ),
                                  Icon(
                                    Icons.chevron_right_rounded,
                                    size: 18,
                                    color: c.faint,
                                  ),
                                ],
                              ),
                            ),
                          ),
                        if (blocker != null && optionalPerms.isNotEmpty)
                          Padding(
                            padding: const EdgeInsets.symmetric(vertical: UiSpace.s),
                            child: Divider(
                              height: uiHairline,
                              thickness: uiHairline,
                              color: c.line,
                            ),
                          ),
                        if (optionalPerms.isNotEmpty)
                          Wrap(
                            spacing: UiSpace.s,
                            runSpacing: UiSpace.s,
                            crossAxisAlignment: WrapCrossAlignment.center,
                            children: [
                              Text(
                                '可选增强：',
                                style: _text(context, UiType.small, muted: true),
                              ),
                              for (final p in optionalPerms)
                                PillChip(label: p.label, onTap: p.onTap),
                            ],
                          ),
                      ],
                    ),
                  ),
                ],

                if (st.workProfile)
                  const GroupFooter('这是工作资料里的通话翻译，设置、记录和助手记得的事都与个人资料分开。'),

                // 6. Compact recent conversations for 1-tap copy & share.
                if (recentCalls.isNotEmpty) ...[
                  const SizedBox(height: UiSpace.xl),
                  Padding(
                    padding: const EdgeInsets.only(bottom: UiSpace.s),
                    child: Row(
                      children: [
                        Expanded(
                          child: Text(
                            '最近对话',
                            style: _text(
                              context,
                              UiType.small,
                              muted: true,
                              weight: FontWeight.w500,
                            ),
                          ),
                        ),
                        Link(
                          '全部记录',
                          inline: true,
                          onPressed: () => setState(() => _tab = 1),
                        ),
                      ],
                    ),
                  ),
                  Group(
                    children: [
                      for (final r in recentCalls)
                        _RecentCallRow(
                          record: r,
                          writing: call.writingMinutes && call.last?.id == r.id,
                          onOpen: () => unawaited(
                            _open(
                              RecordPage(
                                record: r,
                                call: call,
                                settings: s,
                                native: widget.native,
                                cacheDir: widget.cacheDir,
                                mcpTransport: widget.mcpTransport,
                              ),
                            ),
                          ),
                          onCopy: () async {
                            await widget.native.copy(renderCallSummaryText(r));
                            if (context.mounted) {
                              ScaffoldMessenger.of(context).showSnackBar(
                                const SnackBar(content: Text('已复制纪要内容')),
                              );
                            }
                          },
                          onShare: () => unawaited(
                            widget.native.share(r.title, renderCallSummaryText(r)),
                          ),
                        ),
                    ],
                  ),
                ],
              ],
            ),
          ),
        ),
        // 7. Calm bottom AI handoff / meeting context bar.
        Container(
          padding: const EdgeInsets.fromLTRB(UiSpace.l, 8, UiSpace.l, 10),
          decoration: BoxDecoration(
            color: c.background,
            border: Border(top: BorderSide(color: c.line, width: uiHairline)),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (hasTopic || _startAutonomous) ...[
                Padding(
                  padding: const EdgeInsets.only(bottom: 8),
                  child: Row(
                    children: [
                      _ChoiceChipFlat(
                        key: const ValueKey('hero-autonomous-toggle'),
                        label: _startAutonomous ? '由 AI 代打（已开）' : '仅作为背景提示',
                        selected: _startAutonomous,
                        onTap: () => setState(() => _startAutonomous = !_startAutonomous),
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          _startAutonomous
                              ? (s.aiCallReady ? '接通后 AI 会自动对话' : '请先在设置中配置模型')
                              : '开始后私下给助手参考',
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: _text(context, UiType.small, muted: true),
                        ),
                      ),
                    ],
                  ),
                ),
              ],
              TextField(
                key: const ValueKey('hero-ai-topic'),
                controller: _topic,
                maxLines: 2,
                minLines: 1,
                style: _text(context, UiType.body),
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  isDense: true,
                  filled: true,
                  fillColor: c.surfaceSubtle,
                  hintText: '写下会议背景，或让 AI 帮你打电话…',
                  hintStyle: _text(context, UiType.small, muted: true),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide(color: c.line, width: uiHairline),
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide(color: c.line, width: uiHairline),
                  ),
                  focusedBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(24),
                    borderSide: BorderSide(color: c.text, width: uiHairline),
                  ),
                  suffixIcon: hasTopic
                      ? IconButton(
                          tooltip: '清空',
                          icon: Icon(Icons.close_rounded, size: 16, color: c.muted),
                          onPressed: () {
                            _topic.clear();
                            setState(() => _startAutonomous = false);
                          },
                        )
                      : null,
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }
}

class _NavTab extends StatelessWidget {
  const _NavTab({
    super.key,
    required this.icon,
    required this.activeIcon,
    required this.label,
    required this.active,
    required this.onTap,
  });

  final IconData icon;
  final IconData activeIcon;
  final String label;
  final bool active;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = active ? c.text : c.faint;
    return Expanded(
      child: InkWell(
        onTap: onTap,
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            Icon(active ? activeIcon : icon, size: 22, color: fg),
            const SizedBox(height: 2),
            Text(
              label,
              style: TextStyle(
                fontSize: UiType.small,
                fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                color: fg,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _ChoiceChipFlat extends StatelessWidget {
  const _ChoiceChipFlat({
    super.key,
    required this.label,
    required this.selected,
    required this.onTap,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return InkWell(
      borderRadius: BorderRadius.circular(UiRadius.pill),
      onTap: onTap,
      child: Container(
        padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        decoration: BoxDecoration(
          color: selected ? c.text : c.group,
          borderRadius: BorderRadius.circular(UiRadius.pill),
          border: Border.all(color: selected ? c.text : c.line, width: uiHairline),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: UiType.small,
            fontWeight: FontWeight.w500,
            color: selected ? c.onText : c.text,
          ),
        ),
      ),
    );
  }
}

class _QuickMetaPill extends StatelessWidget {
  const _QuickMetaPill({
    super.key,
    required this.icon,
    required this.label,
    required this.onTap,
  });

  final IconData icon;
  final String label;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Material(
      color: Colors.transparent,
      child: InkWell(
        borderRadius: BorderRadius.circular(UiRadius.pill),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: c.surfaceSubtle,
            borderRadius: BorderRadius.circular(UiRadius.pill),
            border: Border.all(
              color: c.line,
              width: uiHairline,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                icon,
                size: 13,
                color: c.muted,
              ),
              const SizedBox(width: 5),
              Flexible(
                child: Text(
                  label,
                  style: TextStyle(
                    fontSize: UiType.small,
                    fontWeight: FontWeight.w500,
                    color: c.text,
                    height: 1.15,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RecentCallRow extends StatelessWidget {
  const _RecentCallRow({
    required this.record,
    required this.writing,
    required this.onOpen,
    required this.onCopy,
    required this.onShare,
  });

  final CallRecord record;
  final bool writing;
  final VoidCallback onOpen;
  final VoidCallback onCopy;
  final VoidCallback onShare;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final r = record;
    final preview = r.minutes?.keyPoints.firstOrNull?.text;
    return InkWell(
      key: ValueKey('recent-call-${r.id}'),
      onTap: onOpen,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(UiSpace.l, 12, UiSpace.s, 12),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    r.title,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _text(
                      context,
                      UiType.body,
                      weight: FontWeight.w500,
                    ).copyWith(height: 1.35),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    [
                      dateOf(r.startedAt),
                      r.languages,
                      clockOf(r.durationMs),
                      if (writing) '整理中…',
                    ].join('，'),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: _text(context, UiType.small, muted: true).copyWith(
                      fontFeatures: const [FontFeature.tabularFigures()],
                    ),
                  ),
                  if (preview != null && preview != r.title) ...[
                    const SizedBox(height: 3),
                    Text(
                      preview,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _text(context, UiType.small, muted: true),
                    ),
                  ],
                ],
              ),
            ),
            IconButton(
              key: ValueKey('recent-copy-${r.id}'),
              tooltip: '复制',
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.copy_outlined, size: 16, color: c.muted),
              onPressed: onCopy,
            ),
            IconButton(
              key: ValueKey('recent-share-${r.id}'),
              tooltip: '分享',
              visualDensity: VisualDensity.compact,
              icon: Icon(Icons.share_outlined, size: 16, color: c.muted),
              onPressed: onShare,
            ),
          ],
        ),
      ),
    );
  }
}

/// 我说 X ⇄ 对方说 Y, as in translation apps' language bar: each side opens
/// its own list, the middle swaps them (when not auto).
class _LanguageBar extends StatelessWidget {
  const _LanguageBar(this.s);
  final CallSettings s;

  Future<void> _pick(BuildContext context, {required bool mine}) async {
    final current = mine ? s.myLanguage : s.theirLanguage;
    final other = mine ? s.theirLanguage : s.myLanguage;
    final map = mine
        ? callLanguages
        : (s.localSide.isEmpty ? theirCallLanguages : callLanguages);
    final v = await pickOption<String>(
      context,
      title: mine ? '我说' : '对方说',
      selected: current,
      choices: [
        for (final MapEntry(:key, :value) in map.entries)
          Choice(
            key,
            value,
            enabled: !s.translate || key == autoLanguage || key != other,
            detail: key == autoLanguage
                ? '在线 Soniox 自动检测对方语种，免去会前手动选择'
                : (s.translate && key == other
                      ? (mine ? '是对方说的语言' : '是你说的语言')
                      : null),
          ),
      ],
    );
    if (v == null || v == current) return;
    await (mine
        ? s.setLanguages(s.theirLanguage, v)
        : s.setLanguages(v, s.myLanguage));
  }

  Widget _side(
    BuildContext context,
    String label,
    String language, {
    required bool mine,
  }) => InkWell(
    onTap: () => _pick(context, mine: mine),
    child: Padding(
      padding: const EdgeInsets.symmetric(horizontal: UiSpace.l, vertical: 10),
      child: Column(
        crossAxisAlignment: mine
            ? CrossAxisAlignment.start
            : CrossAxisAlignment.end,
        children: [
          Text(label, style: _text(context, UiType.small, muted: true)),
          Text(language, style: _text(context, UiType.item)),
        ],
      ),
    ),
  );

  @override
  Widget build(BuildContext context) {
    final canSwap = !s.theirAuto;
    return Row(
      children: [
        Expanded(
          child: _side(context, '我说', languageName(s.myLanguage), mine: true),
        ),
        IconButton(
          tooltip: '对调',
          icon: Icon(
            Icons.swap_horiz_rounded,
            color: canSwap ? context.colors.text : context.colors.faint,
          ),
          onPressed: canSwap
              ? () => s.setLanguages(s.myLanguage, s.theirLanguage)
              : null,
        ),
        Expanded(
          child: _side(
            context,
            '对方说',
            languageName(s.theirLanguage),
            mine: false,
          ),
        ),
      ],
    );
  }
}

/// The call in progress: both sides' sentences, the agent's suggestions,
/// what it costs so far.
class RunningView extends StatefulWidget {
  const RunningView({
    super.key,
    required this.call,
    required this.settings,
    required this.phone,
  });
  final Call call;
  final Phone phone;
  final CallSettings settings;

  @override
  State<RunningView> createState() => _RunningViewState();
}

class _RunningViewState extends State<RunningView> {
  final _ask = TextEditingController();
  bool _showingSummary = false;

  @override
  void dispose() {
    _ask.dispose();
    super.dispose();
  }

  Future<void> _send() async {
    final text = _ask.text.trim();
    if (text.isEmpty) return;
    _ask.clear();
    await widget.call.ask(text);
  }

  Future<void> _edit(Agent a, Draft d) async {
    final v = await editText(
      context,
      title: '改一下再说',
      initial: d.say,
      multiline: true,
    );
    if (v != null) a.edit(d.id, v);
  }

  Future<void> _showLivePartsSheet(
    BuildContext context,
    CallSettings s,
    bool headset,
  ) async {
    await showModalBottomSheet<void>(
      context: context,
      showDragHandle: true,
      backgroundColor: context.colors.background,
      builder: (ctx) => SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(
            UiSpace.page,
            0,
            UiSpace.page,
            UiSpace.l,
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Text(
                '通话功能开关',
                style: _text(ctx, UiType.item, weight: FontWeight.w600),
              ),
              const SizedBox(height: UiSpace.m),
              ListenableBuilder(
                listenable: s,
                builder: (_, _) => Parts(settings: s, headset: headset),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Future<void> _lockLanguage(BuildContext context) async {
    final call = widget.call, s = widget.settings;
    final current = call.activeTheirLanguage;
    final chosen = await pickOption<String>(
      context,
      title: '对方说的语言（通话中即时生效）',
      selected: current,
      choices: [
        for (final MapEntry(:key, :value) in theirCallLanguages.entries)
          if (key != s.myLanguage)
            Choice(
              key,
              value,
              detail: key == autoLanguage ? '自动跟随对方开口语种' : '锁定为$value',
            ),
      ],
    );
    if (chosen != null) call.lockTheirLanguage(chosen);
  }

  @override
  Widget build(BuildContext context) {
    final call = widget.call, s = widget.settings, st = call.status;
    final c = context.colors;
    final agent = call.agent;
    final lines = call.lines.reversed.toList();
    void settingsPage() => Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => SettingsPage(
          settings: s,
          phone: widget.phone,
          memory: call.memory,
          inCall: true,
          monitor: call.monitor,
          local: call.local,
        ),
      ),
    );
    final (String, bool, VoidCallback?)? helper = switch (agent) {
      null =>
        call.agentOff == null ? null : (call.agentOff!, false, settingsPage),
      Agent(halted: final h?, haltedBy: 'quota') => (
        '助手停了：$h充值后点这里重试',
        true,
        call.retryAgent,
      ),
      Agent(halted: final h?) => ('助手停了：$h点这里去设置改好，马上恢复', true, settingsPage),
      Agent(error: final e?) => ('助手：$e', true, null),
      Agent() when call.askNote != null => (call.askNote!, false, null),
      Agent(held: final h?) => (h, false, null),
      _ => null,
    };
    final saved = agent?.saved.lastOrNull;
    final route = call.activeAudioRoute;
    final device = st.pstn
        ? '电话通话'
        : st.outputName.isNotEmpty
        ? (st.headset
              ? '${st.outputName}，可念给你听'
              : call.hearingMe
              ? '${st.outputName}，对方说话时暂停听你'
              : st.outputName)
        : route.label;
    final activeTheir = call.activeTheirLanguage;
    final langChipLabel = !s.translate
        ? (activeTheir == autoLanguage ? '自动识别' : languageName(activeTheir))
        : (s.theirAuto && call.detectedTheirLanguage != null
              ? '已识别 ${languageName(activeTheir)} → ${languageName(s.myLanguage)}'
              : '${languageName(activeTheir)} → ${languageName(s.myLanguage)}');
    final showControlBar =
        (agent != null || call.usingOmnio) &&
        (s.translate || call.agentAutonomous);

    return SafeArea(
      child: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Wrap(
                        spacing: 8,
                        runSpacing: 4,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          Text(
                            clockOf(call.callMs),
                            style: _text(
                              context,
                              UiType.title,
                              weight: FontWeight.w600,
                            ).copyWith(
                              fontFeatures: const [FontFeature.tabularFigures()],
                              letterSpacing: -0.3,
                            ),
                          ),
                          if (call.adaptiveDenoiseActive)
                            Container(
                              key: const ValueKey('live-denoise-pill'),
                              padding: const EdgeInsets.symmetric(
                                horizontal: 8,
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
                              child: Row(
                                mainAxisSize: MainAxisSize.min,
                                children: [
                                  Icon(
                                    Icons.graphic_eq_rounded,
                                    size: 13,
                                    color: c.text,
                                  ),
                                  const SizedBox(width: 4),
                                  Text(
                                    '已开启自适应降噪',
                                    style: TextStyle(
                                      fontSize: UiType.small,
                                      fontWeight: FontWeight.w500,
                                      color: c.text,
                                    ),
                                  ),
                                ],
                              ),
                            ),
                        ],
                      ),
                      Text(
                        device,
                        style: _text(context, UiType.small, muted: true),
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: UiSpace.s),
                Button(
                  '结束',
                  primary: true,
                  destructive: true,
                  onPressed: () => unawaited(call.stop()),
                ),
              ],
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
            child: Row(
              children: [
                Expanded(
                  child: SegmentedToggle<bool>(
                    value: _showingSummary,
                    onChanged: (v) => setState(() => _showingSummary = v),
                    options: const [
                      SegmentedOption<bool>(
                        key: ValueKey('live-tab-transcript'),
                        value: false,
                        icon: Icons.subtitles_outlined,
                        label: '实况',
                      ),
                      SegmentedOption<bool>(
                        key: ValueKey('live-tab-summary'),
                        value: true,
                        icon: Icons.summarize_outlined,
                        label: '实时总结',
                      ),
                    ],
                  ),
                ),
                const SizedBox(width: UiSpace.s),
                IconButton(
                  key: const ValueKey('live-parts-sheet-btn'),
                  tooltip: '通话功能开关',
                  style: IconButton.styleFrom(
                    side: BorderSide(color: c.line, width: uiHairline),
                    minimumSize: const Size(38, 38),
                  ),
                  icon: Icon(Icons.tune_rounded, size: 18, color: c.text),
                  onPressed: () =>
                      unawaited(_showLivePartsSheet(context, s, st.headset)),
                ),
              ],
            ),
          ),
          if (!_showingSummary && s.translate)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Wrap(
                  spacing: UiSpace.s,
                  runSpacing: UiSpace.xs,
                  children: [
                    PillChip(
                      key: const ValueKey('live-lang-pill'),
                      icon: Icons.language_rounded,
                      label: langChipLabel,
                      onTap: () => unawaited(_lockLanguage(context)),
                    ),
                    if (!Platform.isIOS)
                      PillChip(
                        icon: Icons.apps_rounded,
                        label: appsText(s, call.apps),
                        onTap: () => _openApps(context, s, call.apps),
                      ),
                  ],
                ),
              ),
            ),
          if (!_showingSummary && showControlBar)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: _CallControlBar(
                mode: call.controlMode,
                usingOmnio: call.usingOmnio,
                onSelect: call.setControlMode,
                onInterrupt: call.interruptSpeech,
              ),
            ),
          if (call.appsNote case final note?)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  note,
                  style: _text(context, UiType.small, red: true),
                ),
              ),
            ),
          if (call.localNote case final note?)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  note,
                  style: _text(context, UiType.small, red: true),
                ),
              ),
            ),
          if (call.problem != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
              child: Text(
                call.problem!,
                style: _text(context, UiType.small, red: true),
              ),
            ),
          if (agent != null)
            for (final act in agent.pendingActions.where(
              (a) =>
                  a.state == ActionState.pending ||
                  a.state == ActionState.running ||
                  a.state == ActionState.failed,
            ))
              Padding(
                padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                child: Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(
                    color: c.group,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: c.line, width: uiHairline),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '待确认操作：${act.serverName}',
                        style: _text(context, UiType.small, muted: true),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        act.title,
                        style: _text(context, UiType.body, weight: FontWeight.w600),
                      ),
                      if (act.summary.isNotEmpty) ...[
                        const SizedBox(height: 2),
                        Text(act.summary, style: _text(context, UiType.small, muted: true)),
                      ],
                      if (act.result != null && act.state == ActionState.failed) ...[
                        const SizedBox(height: 4),
                        Text(act.result!, style: _text(context, UiType.small, red: true)),
                      ],
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          FilledButton(
                            onPressed: act.state == ActionState.running
                                ? null
                                : () => unawaited(agent.approveAction(act.id)),
                            child: Text(act.state == ActionState.running ? '执行中…' : '确认执行'),
                          ),
                          const SizedBox(width: 8),
                          OutlinedButton(
                            onPressed: act.state == ActionState.running
                                ? null
                                : () => agent.dismissAction(act.id),
                            child: const Text('忽略'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
              ),
          Expanded(
            child: _showingSummary
                ? LiveSummaryPanel(
                    agentReady: s.agentReady,
                    controller: call.liveSummary,
                    findings: agent?.findings ?? const [],
                    onOpenUrl: (url) => unawaited(widget.phone.openUrl(url)),
                    onRefresh: () => unawaited(call.refreshLiveSummary()),
                    onOpenSettings: settingsPage,
                  )
                : LayoutBuilder(
                    builder: (context, box) => Column(
                children: [
                  Expanded(
                    child: lines.isEmpty
                        ? Padding(
                            padding: const EdgeInsets.all(UiSpace.page),
                            child: Center(
                              child: Text(
                                agent == null
                                    ? '等对方或你开口。没人说话时不计费。'
                                    : '等对方或你开口。没人说话时不计费。\n'
                                          '可以先按住麦克风，告诉助手这通电话是关于什么',
                                textAlign: TextAlign.center,
                                style: _text(context, UiType.body, muted: true),
                              ),
                            ),
                          )
                        : ListView.builder(
                            reverse: true,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 4,
                            ),
                            itemCount: lines.length,
                            itemBuilder: (context, i) => _LineView(
                              lines[i],
                              showWho:
                                  i == lines.length - 1 ||
                                  lines[i + 1].who != lines[i].who,
                            ),
                          ),
                  ),
                  if (helper case (final text, final red, final onTap))
                    InkWell(
                      onTap: onTap,
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
                        child: Align(
                          alignment: Alignment.centerLeft,
                          child: Text(
                            text,
                            style: _text(
                              context,
                              UiType.small,
                              muted: !red,
                              red: red,
                            ),
                          ),
                        ),
                      ),
                    ),
                  if (call.omnioApproval case final approval?)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 8),
                      child: Container(
                        key: const ValueKey('omnio-approval-card'),
                        padding: const EdgeInsets.all(14),
                        decoration: BoxDecoration(
                          color: c.group,
                          borderRadius: BorderRadius.circular(UiRadius.group),
                          border: Border.all(color: c.text, width: 1.2),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Row(
                              children: [
                                Icon(Icons.verified_user_outlined, size: 15, color: c.text),
                                const SizedBox(width: 6),
                                Text(
                                  'AI 等待你确认后再说',
                                  style: _text(
                                    context,
                                    UiType.small,
                                    weight: FontWeight.w600,
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 8),
                            Text(approval.say, style: _text(context, UiType.item)),
                            if (approval.translation.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                approval.translation,
                                style: _text(context, UiType.body, muted: true),
                              ),
                            ],
                            if (approval.reason.isNotEmpty) ...[
                              const SizedBox(height: 4),
                              Text(
                                approval.reason,
                                style: _text(context, UiType.small, muted: true),
                              ),
                            ],
                            const SizedBox(height: 12),
                            Row(
                              children: [
                                Button(
                                  '说出去',
                                  accent: true,
                                  onPressed: call.confirmOmnioApproval,
                                ),
                                const SizedBox(width: 16),
                                Link(
                                  '改一下',
                                  onPressed: () async {
                                    final edited = await editText(
                                      context,
                                      title: '改一下再说',
                                      initial: approval.say,
                                      multiline: true,
                                    );
                                    if (edited != null) {
                                      call.confirmOmnioApproval(
                                        editedSay: edited,
                                      );
                                    }
                                  },
                                ),
                                const Spacer(),
                                Link(
                                  '不用',
                                  onPressed: call.rejectOmnioApproval,
                                ),
                              ],
                            ),
                          ],
                        ),
                      ),
                    ),
                  if (agent != null)
                    ConstrainedBox(
                      constraints: BoxConstraints(
                        maxHeight: box.maxHeight * 0.7,
                      ),
                      child: SingleChildScrollView(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            for (final d in agent.pending.reversed.take(2))
                              _DraftView(
                                d,
                                language: languageName(s.myLanguage),
                                onSay: () => call.confirm(d.id),
                                onEdit: () => _edit(agent, d),
                                onDismiss: () => agent.dismiss(d.id),
                              ),
                            if (call.agentLog.isNotEmpty)
                              InkWell(
                                onTap: () => Navigator.push(
                                  context,
                                  MaterialPageRoute<void>(
                                    builder: (_) => AgentLogPage(
                                      listenable: call,
                                      events: () => call.agentLog,
                                    ),
                                  ),
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.fromLTRB(
                                    16,
                                    6,
                                    16,
                                    2,
                                  ),
                                  child: Row(
                                    children: [
                                      Expanded(
                                        child: Text(
                                          _latestAside(call.agentLog),
                                          maxLines: 2,
                                          overflow: TextOverflow.ellipsis,
                                          style: _text(
                                            context,
                                            UiType.small,
                                            muted: true,
                                          ),
                                        ),
                                      ),
                                      Icon(
                                        Icons.chevron_right_rounded,
                                        size: 16,
                                        color: UiColors.of(context).muted,
                                      ),
                                    ],
                                  ),
                                ),
                              ),
                            if (saved != null)
                              Padding(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 16,
                                ),
                                child: Note(
                                  '助手记下了：${saved.item.text}',
                                  action: '不要记',
                                  onAction: () => agent.unsave(saved),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                ],
              ),
            ),
          ),
          if (agent?.activeStatus case final statusText?)
            Container(
              key: const ValueKey('live-agent-status'),
              padding: const EdgeInsets.fromLTRB(16, 6, 16, 6),
              decoration: BoxDecoration(
                color: c.surfaceSubtle,
                border: Border(
                  top: BorderSide(color: c.line, width: uiHairline),
                ),
              ),
              child: Row(
                children: [
                  Icon(Icons.travel_explore_rounded, size: 15, color: c.text),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      statusText,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: _text(context, UiType.small, weight: FontWeight.w500),
                    ),
                  ),
                  Link('取消', inline: true, onPressed: call.abortAgent),
                ],
              ),
            ),
          if (agent != null || call.usingOmnio) ...[
            Container(
              padding: const EdgeInsets.fromLTRB(14, 8, 14, 10),
              decoration: BoxDecoration(
                color: c.background,
                border: Border(
                  top: BorderSide(color: c.line, width: uiHairline),
                ),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (call.agentAutonomous &&
                      (call.usingOmnio || agent?.halted == null)) ...[
                    SingleChildScrollView(
                      key: const ValueKey('live-quick-steer-row'),
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          for (final chip in const [
                            ('答应下来', '礼貌答应对方刚才的提议'),
                            ('先婉拒', '礼貌婉拒，说暂时不需要'),
                            ('问时间/价格', '问清楚具体时间和费用'),
                            ('稍等一下', '让对方稍等几秒钟'),
                          ]) ...[
                            InkWell(
                              borderRadius: BorderRadius.circular(UiRadius.pill),
                              onTap: () => unawaited(call.ask(chip.$2)),
                              child: Container(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 10,
                                  vertical: 5,
                                ),
                                decoration: BoxDecoration(
                                  color: c.surfaceSubtle,
                                  borderRadius: BorderRadius.circular(
                                    UiRadius.pill,
                                  ),
                                  border: Border.all(
                                    color: c.line,
                                    width: uiHairline,
                                  ),
                                ),
                                child: Text(
                                  chip.$1,
                                  style: TextStyle(
                                    fontSize: UiType.small,
                                    fontWeight: FontWeight.w500,
                                    color: c.text,
                                  ),
                                ),
                              ),
                            ),
                            const SizedBox(width: UiSpace.xs),
                          ],
                        ],
                      ),
                    ),
                    const SizedBox(height: 8),
                  ],
                  ValueListenableBuilder(
                    valueListenable: _ask,
                    builder: (context, typed, _) => Container(
                      padding: const EdgeInsets.fromLTRB(14, 2, 4, 2),
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(24),
                        border: Border.all(color: c.line, width: uiHairline),
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: TextField(
                              controller: _ask,
                              enabled:
                                  (call.usingOmnio || agent?.halted == null) &&
                                  !call.holding,
                              style: _text(context, UiType.body),
                              textInputAction: TextInputAction.send,
                              onSubmitted: (_) => _send(),
                              decoration: InputDecoration(
                                hintText: call.holding
                                    ? '松开就交给助手，对方听不到'
                                    : call.agentAutonomous
                                    ? '悄悄告诉 AI 怎么说…'
                                    : '让 AI 帮你拟一句…',
                                hintMaxLines: 2,
                                filled: false,
                                border: InputBorder.none,
                                enabledBorder: InputBorder.none,
                                focusedBorder: InputBorder.none,
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  vertical: 10,
                                ),
                              ),
                            ),
                          ),
                          if (!call.holding &&
                              ((agent?.busy ?? false) || call.hearingAsk))
                            SizedBox(
                              width: 40,
                              height: 40,
                              child: Center(
                                child: SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: c.text,
                                  ),
                                ),
                              ),
                            )
                          else if (typed.text.trim().isEmpty)
                            _HoldToTalk(
                              holding: call.holding,
                              enabled: call.usingOmnio || agent?.halted == null,
                              onDown: call.holdToAsk,
                              onUp: call.releaseToAsk,
                            )
                          else
                            IconButton.filled(
                              tooltip: '发给助手',
                              onPressed:
                                  (!call.usingOmnio && agent?.halted != null)
                                  ? null
                                  : _send,
                              style: IconButton.styleFrom(
                                backgroundColor: c.text,
                                foregroundColor: c.onText,
                                minimumSize: const Size(34, 34),
                                padding: EdgeInsets.zero,
                              ),
                              icon: const Icon(
                                Icons.arrow_upward_rounded,
                                size: 18,
                              ),
                            ),
                        ],
                      ),
                    ),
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

/// Hold to tell the agent something by voice, as in chat apps: what is
/// said while held never goes into the call.
class _HoldToTalk extends StatelessWidget {
  const _HoldToTalk({
    required this.holding,
    required this.enabled,
    required this.onDown,
    required this.onUp,
  });
  final bool holding, enabled;
  final VoidCallback onDown, onUp;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Semantics(
      button: true,
      enabled: enabled,
      label: '按住对助手说',
      child: Listener(
        onPointerDown: enabled ? (_) => onDown() : null,
        onPointerUp: (_) => onUp(),
        onPointerCancel: (_) => onUp(),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          curve: Curves.easeOut,
          width: 48,
          height: 48,
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: holding ? c.text : Colors.transparent,
          ),
          child: Icon(
            holding ? Icons.mic_rounded : Icons.mic_none_rounded,
            color: !enabled
                ? c.faint
                : holding
                ? c.onText
                : c.text,
          ),
        ),
      ),
    );
  }
}

class _LineView extends StatelessWidget {
  const _LineView(this.line, {required this.showWho, this.live = true});
  final Line line;

  /// The speaker changed from the line before.
  final bool showWho;

  /// In the running call, where an unspoken line is still on its way.
  final bool live;

  @override
  Widget build(BuildContext context) {
    final l = line;
    final me = l.who == Who.me;
    final c = context.colors;
    final status = !me
        ? l.note
        : l.toAgent
        ? '对助手说的，没有说进通话'
        : l.note ??
              (l.glossing
                  ? '改过，正在翻成${languageName(l.language)}'
                  : l.fromAgent && l.text.isEmpty
                  ? '${languageName(l.language)}没翻出来'
                  : l.spoken || !l.done || l.translation.isEmpty
                  ? null
                  : live
                  ? '正在说…'
                  : '没有说进通话') ??
              (!live && l.fromAgent
                  ? '助手拟的，${languageName(l.language)}由模型翻译'
                  : null);
    return Padding(
      padding: EdgeInsets.only(top: showWho ? 10 : 4, bottom: 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showWho)
            Padding(
              padding: const EdgeInsets.only(left: 4, bottom: 4),
              child: Row(
                children: [
                  Text(
                    me ? '我' : '对方',
                    style: _text(
                      context,
                      UiType.small,
                      muted: true,
                      weight: FontWeight.w600,
                    ),
                  ),
                  if (!me && l.language.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Text(
                      languageName(l.language),
                      style: _text(context, UiType.small, muted: true),
                    ),
                  ],
                ],
              ),
            ),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
            decoration: BoxDecoration(
              color: me ? c.group : c.raised,
              borderRadius: BorderRadius.circular(UiRadius.group),
              border: Border.all(color: c.line, width: uiHairline),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (l.text.isNotEmpty)
                  Text(
                    l.text,
                    style: !me && l.done && l.translation.isEmpty && l.note == null
                        ? _text(context, UiType.item)
                        : _text(context, UiType.body, muted: !me && !l.done),
                  ),
                if (l.translation.isNotEmpty &&
                    l.translation != l.text &&
                    !l.toAgent) ...[
                  if (l.text.isNotEmpty) const SizedBox(height: 3),
                  Text(
                    l.translation,
                    style: me
                        ? _text(context, UiType.body, muted: true)
                        : _text(context, UiType.item, weight: FontWeight.w500),
                  ),
                ],
                if (status != null) ...[
                  const SizedBox(height: 4),
                  Text(
                    status,
                    style: _text(
                      context,
                      UiType.small,
                      muted: !(me && l.note != null),
                      red: me && l.note != null,
                    ),
                  ),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// The call page's line about the agent: the newest entry the suggestion
/// cards and the conversation do not already show.
String _latestAside(List<AgentEvent> log) {
  final e = log.lastWhere(
    (e) => switch (e.did) {
      AgentDid.asked ||
      AgentDid.suggested ||
      AgentDid.said ||
      AgentDid.remembered => false,
      _ => true,
    },
    orElse: () => AgentEvent(AgentDid.asked, '', 0),
  );
  final meaning = e.detail.isEmpty ? e.text : e.detail;
  return switch (e.did) {
    AgentDid.told => '助手：${e.text}',
    AgentDid.looked => '助手${e.text}',
    AgentDid.declined => '你没用的建议：$meaning',
    AgentDid.withdrew => '助手收回了建议：$meaning',
    AgentDid.unsaved => '你让助手不要记：${e.text}',
    AgentDid.forgot => '助手不再记得：${e.text}',
    _ => '助手做过的事',
  };
}

/// Everything the agent did in a call and what the user did with it,
/// newest first: live during the call, or kept in its record.
class AgentLogPage extends StatelessWidget {
  const AgentLogPage({super.key, required this.events, this.listenable});
  final List<AgentEvent> Function() events;
  final Listenable? listenable;

  static (String, String?) _what(AgentEvent e) => switch (e.did) {
    AgentDid.asked => (e.text, '你对助手说'),
    AgentDid.suggested => (e.text, '助手建议你说'),
    AgentDid.said => (e.text, '你说出去了'),
    AgentDid.declined => (e.text, '你没用'),
    AgentDid.withdrew => (e.text, '助手收回了'),
    AgentDid.told => (e.text, '助手提醒你'),
    AgentDid.looked => ('助手${e.text}', null),
    AgentDid.remembered => (e.text, '助手记下了'),
    AgentDid.unsaved => (e.text, '你让助手不要记'),
    AgentDid.forgot => (e.text, '助手不再记得'),
  };

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('助手做过的事')),
    body: ListenableBuilder(
      listenable: listenable ?? const AlwaysStoppedAnimation(0),
      builder: (context, _) {
        final log = events().reversed.toList();
        return ListView(
          padding: _page,
          children: [
            const SizedBox(height: UiSpace.s),
            if (log.isEmpty)
              const EmptyState(
                title: '助手还没做什么',
                body: '它提的建议、给你的提醒、查过的通话和记下的事都会列在这里',
              )
            else
              Group(
                children: [
                  for (final e in log)
                    Cell(
                      title: _what(e).$1,
                      detail: [
                        if (e.detail.isNotEmpty && e.detail != e.text) e.detail,
                        [clockOf(e.atMs), ?_what(e).$2].join('，'),
                      ].join('\n'),
                    ),
                ],
              ),
            GroupFooter(
              listenable == null
                  ? '只有你看得到，不会导出。通话中你没用的建议助手看得到，事后不会再发给它'
                  : '只有你看得到。你没用的建议，助手之后也看得到，由它自己判断还提不提',
            ),
          ],
        );
      },
    ),
  );
}

class _DraftView extends StatelessWidget {
  const _DraftView(
    this.draft, {
    required this.language,
    required this.onSay,
    required this.onEdit,
    required this.onDismiss,
  });
  final Draft draft;
  final String language;
  final VoidCallback onSay, onEdit, onDismiss;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final needsConfirm = draft.needsApproval;
    return Container(
      key: ValueKey('draft-card-${draft.id}'),
      margin: const EdgeInsets.fromLTRB(16, 8, 16, 0),
      padding: const EdgeInsets.all(UiSpace.m),
      decoration: BoxDecoration(
        color: c.group,
        borderRadius: BorderRadius.circular(UiRadius.card),
        border: Border.all(
          color: needsConfirm ? c.accent : c.line,
          width: needsConfirm ? 1.2 : uiHairline,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                needsConfirm
                    ? Icons.verified_user_outlined
                    : Icons.auto_awesome_outlined,
                size: 14,
                color: needsConfirm ? c.accent : c.muted,
              ),
              const SizedBox(width: 6),
              Text(
                needsConfirm ? 'AI 等待你确认后再说' : 'AI 建议这样回',
                style: TextStyle(
                  fontSize: UiType.small,
                  fontWeight: FontWeight.w600,
                  color: needsConfirm ? c.accent : c.muted,
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(draft.say, style: _text(context, UiType.item)),
          if (draft.glossing)
            Text(
              '改过，正在翻成$language',
              style: _text(context, UiType.small, muted: true),
            )
          else if (draft.gloss.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(draft.gloss, style: _text(context, UiType.body, muted: true)),
          ],
          if (draft.why.isNotEmpty) ...[
            const SizedBox(height: 3),
            Text(draft.why, style: _text(context, UiType.small, muted: true)),
          ],
          const SizedBox(height: 10),
          SizedBox(
            width: double.infinity,
            child: Wrap(
              spacing: UiSpace.m,
              runSpacing: UiSpace.xs,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Wrap(
                  spacing: UiSpace.m,
                  runSpacing: UiSpace.xs,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Button('说出去', accent: needsConfirm, onPressed: onSay),
                    Link('改一下', onPressed: onEdit, inline: true),
                  ],
                ),
                Link('不用', onPressed: onDismiss, inline: true),
              ],
            ),
          ),
        ],
      ),
    );
  }
}

/// What a call cost, by part; [translated] false for 只转写.
List<Widget> costCells(CostMeter c, {bool translated = true}) => [
  Cell(
    title: '对方说的话',
    detail: '${translated ? '识别和翻译' : '识别'}，开着 ${durationText(c.farStreamMs)}',
    value: formatUsd(c.farUsd),
  ),
  Cell(
    title: '我说的话',
    detail: [
      '${translated ? '识别和翻译' : '识别'} ${durationText(c.meStreamMs)}',
      if (c.ttsMs > 0 || c.ttsChars > 0) '说进通话合成 ${durationText(c.ttsMs)}',
    ].join('，'),
    value: formatUsd(c.meUsd),
  ),
  if (c.readMs > 0 || c.readChars > 0)
    Cell(
      title: '念给我听',
      detail: '合成 ${durationText(c.readMs)}',
      value: formatUsd(c.readUsd),
    ),
  Cell(
    title: '助手模型',
    detail: c.llmUnpriced
        ? '${c.llmIn + c.llmOut} tokens，有的模型没有价格，未计入'
        : '${c.llmIn + c.llmOut} tokens',
    value: formatUsd(c.llmUsd),
  ),
];

/// Settings by what they change: what the other side hears, what the user
/// hears, the agent, MCP integrations, then the services both directions share.
class SettingsPage extends StatelessWidget {
  const SettingsPage({
    super.key,
    required this.settings,
    required this.phone,
    this.memory,
    this.inCall = false,
    this.monitor,
    this.newChecker,
    this.local,
    this.mcpTransport,
    this.oauthClient,
    this.gatewayServer,
    this.embedded = false,
    this.onReplayOnboarding,
  });
  final CallSettings settings;
  final Phone phone;
  final LocalCheck? local;
  final SelfMonitor? monitor;
  final SoundChecker Function()? newChecker;
  final bool inCall;
  final Memory? memory;
  final McpTransport? mcpTransport;
  final ChatGptOAuthClient? oauthClient;
  final PixelGatewayServer? gatewayServer;
  final bool embedded;
  final VoidCallback? onReplayOnboarding;

  @override
  Widget build(BuildContext context) {
    final content = ListenableBuilder(
      listenable: Listenable.merge([settings, memory, monitor, gatewayServer]),
      builder: (context, _) => _body(context),
    );
    if (embedded) return content;
    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: content,
    );
  }

  Widget _body(BuildContext context) {
    final s = settings, m = memory;
    final preset = llmPresets.where((p) => p.id == s.llmPreset).firstOrNull;
    List<Choice<String>> voices() => [
      for (final MapEntry(:key, :value) in sonioxVoices.entries)
        Choice(key, key, detail: value),
    ];
    return ListView(
      padding: _page,
      children: [
        if (!inCall) ...[
          const GroupLabel('用法与语言'),
          Group(
            children: [
              ModeCell(settings: s),
              _LanguageBar(s),
            ],
          ),
          const GroupLabel('通话网关（Mac mini / Pixel 接力）'),
          Group(
            children: [
              if (gatewayServer != null) ...[
                Cell(
                  title: '作为 iPhone 网关运行',
                  detail: gatewayServer!.running
                      ? (gatewayServer!.clientConnected
                          ? 'iPhone 已连接，正在桥接通话'
                          : '监听端口 ${gatewayServer!.boundPort}，等待 iPhone 连接')
                      : '把本机微信/通话双向音轨经局域网或 Tailscale 转给 iPhone',
                  switchValue: gatewayServer!.running,
                  onSwitch: (on) async {
                    if (on) {
                      await gatewayServer!.start();
                    } else {
                      await gatewayServer!.stop();
                    }
                  },
                ),
                if (gatewayServer!.running) ...[
                  Cell(
                    title: '网关地址（点此复制）',
                    value: gatewayServer!.addresses.isEmpty
                        ? ':${gatewayServer!.boundPort}'
                        : '${gatewayServer!.addresses.first}:${gatewayServer!.boundPort}',
                    detail: gatewayServer!.addresses.length > 1
                        ? '其他地址：${gatewayServer!.addresses.skip(1).join(' / ')}'
                        : null,
                    onTap: () {
                      final host = gatewayServer!.addresses.isEmpty
                          ? ''
                          : '${gatewayServer!.addresses.first}:${gatewayServer!.boundPort}';
                      if (host.isNotEmpty) unawaited(phone.copy(host));
                    },
                  ),
                  Cell(
                    title: '配对口令（点此复制）',
                    value: s.gatewayServerToken,
                    onTap: () => unawaited(phone.copy(s.gatewayServerToken)),
                  ),
                ],
                Cell(
                  title: '检测运营商电话音频能力',
                  detail: '免 Root 只读探针（通过 Shizuku），不改模式、不拨号',
                  chevron: true,
                  onTap: () => unawaited(_showPstnProbeDialog(context, phone)),
                ),
              ] else ...[
                Cell(
                  title: '连接远端网关（CallKit）',
                  detail: s.gatewayEnabled
                      ? '通过 ${s.gatewayHost}:${s.gatewayPort} 双向收发通话与注入译文'
                      : '关闭时使用本机麦克风；开启后连 Mac mini 或身边的 Pixel 网关',
                  switchValue: s.gatewayEnabled,
                  onSwitch: (v) => unawaited(s.setGatewayEnabled(v)),
                ),
                Cell(
                  title: '网关地址',
                  value: s.gatewayHost.isEmpty
                      ? '未填'
                      : '${s.gatewayHost}:${s.gatewayPort}',
                  chevron: true,
                  onTap: () async {
                    final v = await editText(
                      context,
                      title: '网关地址（IP 或 Tailscale 域名）',
                      initial: '${s.gatewayHost}:${s.gatewayPort}',
                      hint: '例如 my-mac.local:8470 或局域网 IP:8470',
                    );
                    if (v == null || v.trim().isEmpty) return;
                    final parts = v.trim().split(':');
                    final parsedPort = parts.length > 1
                        ? int.tryParse(parts.last)
                        : null;
                    final host = parsedPort != null
                        ? parts.sublist(0, parts.length - 1).join(':')
                        : v.trim();
                    await s.setGatewayEndpoint(
                      host: host,
                      port: parsedPort ?? kDefaultGatewayPort,
                    );
                  },
                ),
                Cell(
                  title: '配对口令',
                  value: s.gatewayToken.isEmpty ? '无' : '已填写',
                  chevron: true,
                  onTap: () async {
                    final v = await editText(
                      context,
                      title: '网关配对口令',
                      initial: s.gatewayToken,
                      hint: '填入 Mac mini 或 Pixel 网关显示的 6 位口令',
                    );
                    if (v != null) {
                      await s.setGatewayEndpoint(
                        host: s.gatewayHost,
                        token: v,
                      );
                    }
                  },
                ),
                Cell(
                  title: '耳机里保留对方原声',
                  detail: '开启后在 AirPods 里直接听对方声音，同时看灵动岛实时字幕',
                  switchValue: s.gatewayPlayFar,
                  onSwitch: (v) => unawaited(s.setGatewayPlayFar(v)),
                ),
              ],
            ],
          ),
        ],
        const GroupLabel('对方听到的'),
        Group(
          children: [
            Cell(
              title: '说进通话的声音',
              value: s.cloneName.isNotEmpty
                  ? s.cloneName
                  : sonioxVoices.containsKey(s.voice)
                  ? s.voice
                  : '克隆声音',
              chevron: true,
              onTap: () async {
                final v = await pickOption<String>(
                  context,
                  title: '说进通话的声音',
                  choices: [
                    ...voices(),
                    const Choice('', '克隆的声音', detail: '填KotoTalk里克隆的声音的 ID'),
                  ],
                  selected: s.cloneName.isNotEmpty ? '' : s.voice,
                );
                if (v == null || !context.mounted) return;
                if (v.isNotEmpty) return s.setVoice(v);
                final id = await editText(
                  context,
                  title: '克隆声音的 ID',
                  initial: s.cloneName.isNotEmpty ? s.voice : '',
                  hint: '在 Soniox 控制台可以看到',
                );
                if (id != null && id.trim().isNotEmpty) {
                  await s.setVoice(id.trim(), cloneName: '克隆声音');
                }
              },
            ),
            SpeedCell(speed: s.speed, onChanged: s.setSpeed),
            Cell(
              title: '听你说话的麦克风',
              value: micChoices.firstWhere((c) => c.value == s.micMode).label,
              chevron: true,
              onTap: () async {
                final v = await pickOption<int>(
                  context,
                  title: '听你说话的麦克风',
                  choices: micChoices,
                  selected: s.micMode,
                );
                if (v != null) await s.setMicMode(v);
              },
            ),
            if (monitor case final m?) ...selfMonitorRows(context, m),
          ],
        ),
        GroupFooter(
          '${s.translate ? '你说的话译成${s.theirAuto ? '对方语言' : languageName(s.theirLanguage)}后，用这个声音说进通话' : '助手拟好、你确认过的话用这个声音说进通话'}'
          '${inCall ? '。换麦克风从下一通电话起生效' : ''}',
        ),
        if (!inCall)
          if (newChecker case final make?)
            _SoundCheck(settings: s, phone: phone, newChecker: make),
        if (s.translate) ...[
          const GroupLabel('我听到的'),
          Group(
            children: [
              Cell(
                title: '把对方的话念给我听',
                detail: '只在耳机上播放，对方听不到；按合成时长另外计费',
                switchValue: s.readToMe,
                onSwitch: s.setReadToMe,
              ),
              if (s.readToMe)
                Cell(
                  title: '念给我听的声音',
                  value: s.readVoice,
                  chevron: true,
                  onTap: () async {
                    final v = await pickOption<String>(
                      context,
                      title: '念给我听的声音',
                      choices: voices(),
                      selected: s.readVoice,
                    );
                    if (v != null) await s.setReadVoice(v);
                  },
                ),
            ],
          ),
        ],
        const GroupLabel('助手'),
        Group(
          children: [
            Cell(
              title: 'Soniox Omnio 全双工代打',
              detail: 'Beta，\$0.04/分钟，单 Key 边听边说并支持插嘴打断与克隆音色',
              switchValue: s.useOmnio,
              onSwitch: s.setUseOmnio,
            ),
            Cell(
              title: '主动建议回复',
              detail: '关掉后，只在你发要点时才建议',
              switchValue: s.agentProactive,
              onSwitch: s.setAgentProactive,
            ),
            Cell(
              key: const ValueKey('settings-web-search'),
              title: '开会时允许联网核对',
              detail: '默认免 Key 通过 DuckDuckGo 检索公开信息并附来源，可随时关闭',
              switchValue: s.webSearchEnabled,
              onSwitch: s.setWebSearchEnabled,
            ),
            if (m != null)
              Cell(
                title: 'AI 对你的了解',
                value: !m.on
                    ? '已关闭'
                    : m.items.isEmpty
                    ? '还没有'
                    : '${m.items.length} 条',
                detail: '身份、强项、易忽略点与偏好，聊得越多越懂你',
                chevron: true,
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => MemoryPage(memory: m, settings: s),
                  ),
                ),
              ),
          ],
        ),
        if (local case final l?)
          _LocalSection(settings: s, phone: phone, local: l, inCall: inCall),
        const GroupLabel('声音来源与识别'),
        Group(
          children: [
            Cell(
              key: const ValueKey('settings-capture-mode'),
              title: '声音来源',
              value: switch (s.captureMode) {
                CaptureMode.mic => '麦克风直录',
                CaptureMode.playback => '麦克风与手机内录',
                CaptureMode.accessibilityMic => '外放通话并发',
                CaptureMode.shizuku => 'Shizuku 通话接管',
              },
              chevron: true,
              onTap: () async {
                final v = await pickOption<CaptureMode>(
                  context,
                  title: '选择声音来源',
                  choices: const [
                    Choice(
                      CaptureMode.mic,
                      '麦克风直录',
                      detail: '线下开会、面对面、电脑外放，免 Shizuku 打开就用',
                    ),
                    Choice(
                      CaptureMode.playback,
                      '同时录手机里的声音（内录）',
                      detail: '网课、播客及允许内录的 App，开始时点一次允许',
                    ),
                    Choice(
                      CaptureMode.accessibilityMic,
                      '无障碍外放并发',
                      detail: '同机外放微信语音或腾讯会议时解除系统静音（重启不失效）',
                    ),
                    Choice(
                      CaptureMode.shizuku,
                      'Shizuku 通话接管（高级）',
                      detail: '戴耳机收听双向通话或把译文说进会议 App',
                    ),
                  ],
                  selected: s.captureMode,
                );
                if (v != null) await s.setCaptureMode(v);
              },
            ),
            Cell(
              key: const ValueKey('settings-speech-provider'),
              leading: BrandIcon(
                id: s.speechPreset,
                fallbackGlyph: speechPresetById(s.speechPreset).label,
                size: 24,
                radius: 6,
              ),
              title: '语音识别服务',
              value: speechPresetById(s.speechPreset).label,
              chevron: true,
              onTap: () async {
                final v = await pickOption<String>(
                  context,
                  title: '选择语音识别服务（16 家）',
                  choices: [
                    for (final p in speechPresets)
                      Choice(p.id, p.label, detail: p.detail),
                  ],
                  selected: s.speechPreset,
                );
                if (v != null) {
                  final p = speechPresetById(v);
                  await s.setSpeechProvider(
                    preset: p.id,
                    baseUrl: p.httpEndpoint,
                    model: p.defaultModel,
                  );
                }
              },
            ),
            if (s.speechPreset != 'soniox') ...[
              Cell(
                title: '${speechPresetById(s.speechPreset).label} API Key',
                value: s.effectiveSpeechKey.isEmpty ? '未填' : '已填',
                chevron: true,
                onTap: () async {
                  final p = speechPresetById(s.speechPreset);
                  final v = await editText(
                    context,
                    title: '${p.label} API Key',
                    hint: p.keyUrl.isNotEmpty ? p.keyUrl : '填写 API Key',
                    secret: true,
                  );
                  if (v != null) {
                    await s.setSpeechProvider(
                      preset: p.id,
                      key: v,
                    );
                  }
                },
              ),
              Cell(
                key: const ValueKey('settings-speech-endpoint'),
                title: '服务地址',
                value: s.speechBaseUrl.trim().isEmpty
                    ? (speechPresetById(s.speechPreset).httpEndpoint.isEmpty
                          ? '未填'
                          : '默认')
                    : s.speechBaseUrl.trim(),
                chevron: true,
                onTap: () async {
                  final p = speechPresetById(s.speechPreset);
                  final v = await editText(
                    context,
                    title: '${p.label} 服务地址',
                    initial: s.speechBaseUrl.trim().isEmpty
                        ? p.httpEndpoint
                        : s.speechBaseUrl.trim(),
                    hint: 'https://.../v1/audio/transcriptions',
                  );
                  if (v != null) {
                    await s.setSpeechProvider(preset: p.id, baseUrl: v);
                  }
                },
              ),
              Cell(
                key: const ValueKey('settings-speech-model'),
                title: '识别模型',
                value: s.speechModel.trim().isEmpty ? '默认' : s.speechModel.trim(),
                chevron: true,
                onTap: () async {
                  final p = speechPresetById(s.speechPreset);
                  final v = await editText(
                    context,
                    title: '${p.label} 识别模型',
                    initial: s.speechModel.trim().isEmpty
                        ? p.defaultModel
                        : s.speechModel.trim(),
                    hint: p.defaultModel.isEmpty
                        ? '填写模型名（可选）'
                        : p.defaultModel,
                  );
                  if (v != null) {
                    await s.setSpeechProvider(preset: p.id, model: v);
                  }
                },
              ),
            ],
            Cell(
              key: const ValueKey('settings-speech-consent'),
              title: '同意发送语音进行识别',
              detail: '仅在检测到说话时发送到所选的「${speechPresetById(s.speechPreset).label}」',
              switchValue: s.consent,
              onSwitch: s.setConsent,
            ),
          ],
        ),
        const GroupLabel('Soniox：识别、翻译和合成'),
        Group(
          children: [
            Cell(
              title: 'API Key',
              value: s.sonioxKey.isEmpty ? '未填' : '已填',
              chevron: true,
              onTap: () async {
                final v = await editText(
                  context,
                  title: 'Soniox API Key',
                  hint: '在 console.soniox.com 创建',
                  secret: true,
                );
                if (v != null) await s.setSonioxKey(v);
              },
            ),
          ],
        ),
        const GroupLabel('助手用的模型'),
        Group(
          children: [
            Cell(
              key: const ValueKey('settings-llm-provider'),
              leading: BrandIcon(
                id: s.usingChatGpt ? 'openai' : s.llmPreset,
                fallbackGlyph: s.usingChatGpt
                    ? 'AI'
                    : (preset?.label ?? 'API'),
                size: 24,
                radius: 6,
              ),
              title: '接入方式',
              value: s.usingChatGpt
                  ? 'ChatGPT 账号登录'
                  : (preset?.label ?? '自定义 API'),
              chevron: true,
              onTap: () async {
                final v = await pickOption<String>(
                  context,
                  title: '模型接入方式',
                  choices: [
                    const Choice(
                      chatgptPresetId,
                      'Sign in with ChatGPT',
                      detail: '官方 OAuth 2.0 + PKCE，使用 ChatGPT 订阅额度',
                    ),
                    for (final p in llmPresets)
                      if (p.id != 'custom')
                        Choice(
                          p.id,
                          llmMetaFor(p.id).keyOptional
                              ? p.label
                              : '${p.label}（API Key）',
                          detail: p.detail,
                        ),
                    const Choice(
                      'custom',
                      '自定义 OpenAI 兼容服务',
                      detail: '任意兼容 OpenAI Chat Completions 的地址',
                    ),
                  ],
                  selected: s.llmPreset,
                );
                if (v == null || v == s.llmPreset) return;
                if (v == chatgptPresetId) {
                  await s.useChatGptPreset();
                  return;
                }
                final p = v == 'custom'
                    ? null
                    : llmPresets.where((p) => p.id == v).firstOrNull;
                if (p != null) {
                  await s.setLlm(
                    preset: p.id,
                    baseUrl: p.baseUrl,
                    model: p.model,
                    key: '',
                  );
                } else {
                  await s.setLlm(
                    preset: 'custom',
                    baseUrl: s.llmBaseUrl,
                    model: s.llmModel,
                    key: s.llmKey,
                  );
                }
              },
            ),
            if (s.usingChatGpt) ...[
              Cell(
                key: const ValueKey('settings-chatgpt-login'),
                title: s.chatGptSignedIn ? 'ChatGPT 账号' : 'Sign in with ChatGPT',
                value: s.chatGptSignedIn ? '已登录' : '未登录',
                detail: s.chatGptSignedIn
                    ? (s.chatGptTokens!.email.isNotEmpty
                          ? s.chatGptTokens!.email
                          : '账号 ${s.chatGptTokens!.accountId}')
                    : '通过官方 OAuth PKCE 登录，凭证保存在系统密钥库',
                chevron: true,
                onTap: () async {
                  if (s.chatGptSignedIn) {
                    final logout = await confirmAction(
                      context,
                      title: '退出 ChatGPT 账号？',
                      body: '会删除本机密钥库里的登录凭证，随时可以重新登录。',
                      action: '退出登录',
                      destructive: true,
                    );
                    if (logout) await s.setChatGptTokens(null);
                  } else {
                    final ok = await showChatGptLoginSheet(
                      context,
                      settings: s,
                      phone: phone,
                      oauthClient: oauthClient,
                    );
                    if (ok && context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('已登录 ChatGPT 账号')),
                      );
                    }
                  }
                },
              ),
              Cell(
                key: const ValueKey('settings-chatgpt-model'),
                title: '模型',
                value: s.chatGptModel,
                chevron: true,
                onTap: () async {
                  final chosen = await pickOption<String>(
                    context,
                    title: 'ChatGPT 模型',
                    selected: s.chatGptModel,
                    choices: [
                      for (final m in chatGptModels)
                        Choice(m.id, m.label, detail: m.detail),
                    ],
                  );
                  if (chosen != null) await s.setChatGptModel(chosen);
                },
              ),
            ] else ...[
              if (s.llmPreset == 'custom')
                Cell(
                  title: 'Base URL',
                  value: s.llmBaseUrl.isEmpty ? '未填' : s.llmBaseUrl,
                  chevron: true,
                  onTap: () async {
                    final v = await editText(
                      context,
                      title: 'Base URL',
                      initial: s.llmBaseUrl,
                      hint: 'https://api.example.com/v1',
                    );
                    if (v != null) {
                      await s.setLlm(
                        preset: s.llmPreset,
                        baseUrl: v,
                        model: s.llmModel,
                        key: s.llmKey,
                      );
                    }
                  },
                ),
              Cell(
                title: 'API Key',
                value: s.llmKey.isEmpty ? '未填' : '已填',
                chevron: true,
                onTap: () async {
                  final v = await editText(
                    context,
                    title: '${preset?.label ?? '模型'} API Key',
                    secret: true,
                  );
                  if (v != null) {
                    await s.setLlm(
                      preset: s.llmPreset,
                      baseUrl: s.llmBaseUrl,
                      model: s.llmModel,
                      key: v,
                    );
                  }
                },
              ),
              Cell(
                key: const ValueKey('settings-llm-model'),
                title: '模型',
                value: s.llmModel,
                detail: s.llmModel.isNotEmpty && llmPriceOf(s.llmModel) == null
                    ? '没有这个模型的公开价格，费用估算不含该模型'
                    : (s.llmPreset == 'doubao'
                          ? '可点击改成你的火山方舟推理接入点 ID（ep-...）'
                          : null),
                chevron: true,
                onTap: () async {
                  final v = await editText(
                    context,
                    title: '模型名',
                    initial: s.llmModel,
                    hint: s.llmPreset == 'doubao'
                        ? '例如 ep-2026xxxx 或模型名'
                        : '输入服务商支持的模型名',
                  );
                  if (v != null && v.trim().isNotEmpty) {
                    await s.setLlm(
                      preset: s.llmPreset,
                      baseUrl: s.llmBaseUrl,
                      model: v,
                      key: s.llmKey,
                    );
                  }
                },
              ),
            ],
            Cell(
              title: '同意发送通话文字',
              detail:
                  '会发给 ${s.llmService}：双方的话、你对助手说的、它记得的事，'
                  '以及它需要时从以前的通话里查到的内容；'
                  '中途同意时，之前说过的也会发；换服务要重新同意',
              switchValue: s.llmConsented,
              onSwitch: s.setLlmConsent,
            ),
          ],
        ),
        const GroupLabel('同步与外部 AI'),
        Group(
          children: [
            Cell(
              key: const ValueKey('settings-mcp'),
              title: '外部同步目标（MCP）',
              value: s.mcpServers.isEmpty
                  ? '未配置'
                  : '${s.mcpServers.length} 个已连接',
              detail: '一次配置好 Notion / 飞书 / 自建 Agent 的 MCP 接口，即可把会议记录同步给外部 AI 做后处理',
              chevron: true,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => McpServersPage(
                    settings: s,
                    transport: mcpTransport,
                  ),
                ),
              ),
            ),
          ],
        ),
        const GroupLabel('字幕条'),
        _BarGroup(settings: s, phone: phone, inCall: inCall),
        const GroupLabel('锁屏与引导'),
        Group(
          children: [
            Cell(
              key: const ValueKey('settings-lock-screen-content'),
              title: '锁屏显示实时内容',
              detail: '关闭后锁屏仅显示“正在记录”，解锁后再看转写与总结',
              switchValue: s.lockScreenShowContent,
              onSwitch: s.setLockScreenShowContent,
            ),
            Cell(
              key: const ValueKey('settings-lock-screen-companion'),
              title: '锁屏免解锁只读面板',
              detail: '会议期间允许在锁屏上直接查看实时文字与总结',
              switchValue: s.lockScreenCompanion,
              onSwitch: (v) async {
                await s.setLockScreenCompanion(v);
                await phone.setLockScreenView(v);
              },
            ),
            if (onReplayOnboarding != null)
              Cell(
                key: const ValueKey('settings-replay-onboarding'),
                title: '重新查看新手引导',
                chevron: true,
                onTap: onReplayOnboarding,
              ),
          ],
        ),
        const GroupLabel('显示'),
        Group(
          children: [
            Cell(
              title: '外观',
              value: _appearances[s.appearance],
              chevron: true,
              onTap: () async {
                final v = await pickOption<ThemeMode>(
                  context,
                  title: '外观',
                  choices: [
                    for (final MapEntry(:key, :value) in _appearances.entries)
                      Choice(key, value),
                  ],
                  selected: s.appearance,
                );
                if (v != null) await s.setAppearance(v);
              },
            ),
          ],
        ),
        GroupLabel('累计费用（${s.calls} 通，按公开价格估算）'),
        Group(
          children: [
            Cell(title: '合计', value: formatUsd(s.total.usd)),
            ...costCells(s.total),
          ],
        ),
        const GroupLabel('关于'),
        Group(
          children: [
            Cell(title: '版本', value: appVersion),
            const Cell(
              key: ValueKey('settings-author'),
              title: '作者',
              value: 'Jingtao Wang',
              detail: 'https://jingtao.io',
            ),
            Cell(
              key: const ValueKey('settings-diagnostics'),
              title: '诊断与日志',
              detail: '查看收音状态、导出脱敏排障日志（默认不含密钥与对话文本）',
              chevron: true,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => DiagnosticsPage(settings: s, phone: phone),
                ),
              ),
            ),
            Cell(
              key: const ValueKey('settings-open-source-licenses'),
              title: '开源许可与商标声明',
              detail:
                  'Apache-2.0、第三方开源组件与 ${thirdPartyTrademarkNotices.length} 家服务商标归属',
              chevron: true,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => const OpenSourceLicensesPage(),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }
}

const _appearances = {
  ThemeMode.system: '跟随系统',
  ThemeMode.light: '浅色',
  ThemeMode.dark: '深色',
};

/// What the agent gradually learns about the user across calls & meetings:
/// grouped by category, fully transparent, editable, and deletable.
class MemoryPage extends StatelessWidget {
  const MemoryPage({super.key, required this.memory, required this.settings});
  final Memory memory;
  final CallSettings settings;

  Future<void> _edit(BuildContext context, MemoryItem item) async {
    final c = TextEditingController(text: item.text);
    var cat = item.category;
    final result = await showDialog<(String, MemoryCategory)>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('改这件事'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final option in MemoryCategory.values)
                      _ChoiceChipFlat(
                        label: option.label,
                        selected: cat == option,
                        onTap: () => setState(() => cat = option),
                      ),
                  ],
                ),
                const SizedBox(height: UiSpace.m),
                TextField(
                  controller: c,
                  autofocus: true,
                  minLines: 2,
                  maxLines: 6,
                ),
              ],
            ),
          ),
          actions: [
            Link(
              '删除',
              destructive: true,
              onPressed: () => Navigator.pop(context, ('', cat)),
            ),
            Link('取消', onPressed: () => Navigator.pop(context)),
            Link('保存', onPressed: () => Navigator.pop(context, (c.text, cat))),
          ],
        ),
      ),
    );
    if (result != null) {
      await memory.edit(item.id, result.$1, category: result.$2);
    }
  }

  Future<void> _add(BuildContext context) async {
    final c = TextEditingController();
    var cat = MemoryCategory.profile;
    final result = await showDialog<(String, MemoryCategory)>(
      context: context,
      builder: (context) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('添加一条了解'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Wrap(
                  spacing: 6,
                  runSpacing: 6,
                  children: [
                    for (final option in MemoryCategory.values)
                      _ChoiceChipFlat(
                        label: option.label,
                        selected: cat == option,
                        onTap: () => setState(() => cat = option),
                      ),
                  ],
                ),
                const SizedBox(height: UiSpace.m),
                TextField(
                  controller: c,
                  autofocus: true,
                  minLines: 2,
                  maxLines: 5,
                  decoration: InputDecoration(hintText: cat.description),
                ),
              ],
            ),
          ),
          actions: [
            Link('取消', onPressed: () => Navigator.pop(context)),
            Link('保存', onPressed: () => Navigator.pop(context, (c.text, cat))),
          ],
        ),
      ),
    );
    if (result != null && result.$1.trim().isNotEmpty) {
      await memory.add(result.$1, category: result.$2);
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: const Text('AI 对你的了解'),
      actions: [
        IconButton(
          key: const ValueKey('memory-add-btn'),
          tooltip: '添加',
          icon: const Icon(Icons.add_rounded),
          onPressed: () => unawaited(_add(context)),
        ),
      ],
    ),
    body: ListenableBuilder(
      listenable: Listenable.merge([memory, settings]),
      builder: (context, _) {
        final m = memory;
        final grouped = m.grouped;
        return ListView(
          padding: _page,
          children: [
            const SizedBox(height: UiSpace.s),
            Group(
              children: [
                Cell(
                  title: '让助手记住',
                  detail: '聊得越多，AI 会逐步了解你的工作、强项、弱点与易忽略点，并在对话中给出更贴合的提醒',
                  switchValue: m.on,
                  onSwitch: m.setOn,
                ),
              ],
            ),
            GroupFooter(
              m.on
                  ? '这些内容会随对话文字发给 ${settings.llmService}。你可以随时修改或删除任何一条。'
                  : '已关闭：助手不读也不记，也不查以前的对话。已记的留在这里，可以删除',
            ),
            if (m.error != null) Note(m.error!, tone: NoteTone.error),
            if (m.items.isEmpty)
              const EmptyState(
                title: '还没有记下的事',
                body: '对话越多，助手会慢慢了解你的工作、优势和容易漏问的地方；也可以点右上角手动添加',
              )
            else ...[
              GroupLabel('记得 ${m.items.length} 件事'),
              for (final entry in grouped.entries) ...[
                Padding(
                  padding: const EdgeInsets.fromLTRB(UiSpace.xs, UiSpace.m, UiSpace.xs, UiSpace.xs),
                  child: Text(
                    entry.key.label,
                    style: _text(context, UiType.small, muted: true, weight: FontWeight.w600),
                  ),
                ),
                Group(
                  children: [
                    for (final i in entry.value)
                      Cell(
                        title: i.text,
                        detail: '${i.at.month}月${i.at.day}日',
                        chevron: true,
                        onTap: () => _edit(context, i),
                      ),
                  ],
                ),
              ],
              const SizedBox(height: UiSpace.xl),
              Button(
                '全部删除',
                primary: false,
                destructive: true,
                expand: true,
                onPressed: () async {
                  if (await confirmAction(
                    context,
                    title: '删除助手记得的所有事？',
                    body: '删了找不回来；通话记录不受影响。',
                    action: '全部删除',
                    destructive: true,
                  )) {
                    await m.clear();
                  }
                },
              ),
            ],
          ],
        );
      },
    ),
  );
}

/// Asks before deleting [records] and says what goes with them. Null when
/// the user cancels; otherwise the ids of the memory items saved in these
/// calls that the user left ticked, to delete too.
Future<Set<int>?> confirmDeleteCalls(
  BuildContext context,
  Call call,
  List<CallRecord> records, {
  bool all = false,
}) async {
  final n = records.length;
  final ids = [for (final r in records) r.id];
  final created = call.memory?.createdIn(ids) ?? const <MemoryItem>[];
  final changed = call.memory?.changedIn(ids) ?? const <MemoryItem>[];
  final drop = {for (final i in created) i.id};
  final these = n == 1 ? '这通电话' : '这些通话';
  final go = await showDialog<bool>(
    context: context,
    builder: (context) => StatefulBuilder(
      builder: (context, setState) => AlertDialog(
        title: Text(
          all
              ? '清空全部 $n 通记录？'
              : n == 1
              ? '删除这通记录？'
              : '删除这 $n 通记录？',
        ),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '$these的对话、纪要和费用明细会从手机上删掉，助手以后也查不到。'
                '通话声音没有存成文件，没有录音要删。累计费用里已算上的不变。删了找不回来。',
                style: _text(context, UiType.body),
              ),
              for (final (items, label) in [
                (created, '助手在$these里记下的事，勾选的一起删：'),
                (changed, '在$these里改过的事，删掉会连之前的内容一起删：'),
              ])
                if (items.isNotEmpty) ...[
                  const SizedBox(height: UiSpace.l),
                  Text(label, style: _text(context, UiType.small, muted: true)),
                  for (final i in items)
                    CheckboxListTile(
                      key: ValueKey('forget-${i.id}'),
                      contentPadding: EdgeInsets.zero,
                      controlAffinity: ListTileControlAffinity.leading,
                      value: drop.contains(i.id),
                      onChanged: (v) => setState(
                        () => v == true ? drop.add(i.id) : drop.remove(i.id),
                      ),
                      title: Text(i.text, style: _text(context, UiType.body)),
                    ),
                ],
            ],
          ),
        ),
        actions: [
          Link('取消', onPressed: () => Navigator.pop(context, false)),
          Link(
            all ? '全部删除' : '删除',
            destructive: true,
            onPressed: () => Navigator.pop(context, true),
          ),
        ],
      ),
    ),
  );
  return go == true ? drop : null;
}

class RecordsPage extends StatefulWidget {
  const RecordsPage({
    super.key,
    required this.call,
    required this.settings,
    required this.native,
    this.cacheDir,
    this.mcpTransport,
    this.embedded = false,
  });
  final Call call;
  final CallSettings settings;
  final Phone native;
  final Future<Directory> Function()? cacheDir;
  final McpTransport? mcpTransport;
  final bool embedded;

  @override
  State<RecordsPage> createState() => _RecordsPageState();
}

class _RecordsPageState extends State<RecordsPage> {
  List<CallRecord>? _records;
  bool _selecting = false;
  final _selected = <String>{};
  String? _error;
  Future<bool> Function()? _retry;

  @override
  void initState() {
    super.initState();
    unawaited(_load());
  }

  Future<void> _load() async {
    final r = await widget.call.store.list();
    if (mounted) setState(() => _records = r);
  }

  List<CallRecord> get _selectedRecords => [
    for (final r in _records ?? const <CallRecord>[])
      if (_selected.contains(r.id)) r,
  ];

  Future<bool> _delete(List<CallRecord> rs, {bool all = false}) async {
    final memories = await confirmDeleteCalls(
      context,
      widget.call,
      rs,
      all: all,
    );
    if (memories == null || !mounted) return false;
    return _run([for (final r in rs) r.id], memories);
  }

  Future<bool> _run(
    List<String> ids,
    Set<int> memories, {
    bool swiped = false,
  }) async {
    final why = await widget.call.deleteCalls(ids, memories: memories);
    if (!mounted) return why == null;
    if (why != null) {
      await _load();
      setState(() {
        _error = '没删成：$why';
        _retry = () => _run(ids, memories);
      });
      return false;
    }
    setState(() {
      _error = null;
      _retry = null;
      _selected.removeAll(ids);
      if (!swiped) _records?.removeWhere((r) => ids.contains(r.id));
      if (_selected.isEmpty) _selecting = false;
    });
    return true;
  }

  Future<void> _copySelected() async {
    final rs = _selectedRecords;
    if (rs.isEmpty) return;
    final choice = await pickOption<String>(
      context,
      title: '复制所选 ${rs.length} 通记录',
      choices: const [
        Choice('summary', '复制纪要', detail: '只复制要点、决定、待办等精简内容'),
        Choice('markdown', '复制完整 Markdown', detail: '包含元数据、纪要和全部双语对话'),
      ],
    );
    if (choice == null || !mounted) return;
    final text = renderMergedCallsMarkdown(
      rs,
      exportedAt: DateTime.now().toUtc(),
      summaryOnly: choice == 'summary',
    );
    await widget.native.copy(text);
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          choice == 'summary'
              ? '已复制 ${rs.length} 通纪要'
              : '已复制 ${rs.length} 通完整 Markdown',
        ),
      ),
    );
  }

  Future<void> _shareSelectedText() async {
    final rs = _selectedRecords;
    if (rs.isEmpty) return;
    final subject = rs.length == 1
        ? rs.single.title
        : '${rs.length} 通会议记录';
    final text = renderMergedCallsMarkdown(
      rs,
      exportedAt: DateTime.now().toUtc(),
    );
    await widget.native.share(subject, text);
  }

  Future<void> _shareSelectedFiles() async {
    final rs = _selectedRecords;
    if (rs.isEmpty) return;
    final cache = await _resolveCacheDir(widget.cacheDir);
    final paths = await writeCallExportFiles(rs, cache);
    if (paths.isEmpty) return;
    final subject = rs.length == 1
        ? rs.single.title
        : '${rs.length} 份会议 Markdown 文件';
    await widget.native.shareFiles(
      paths,
      mimeType: 'text/markdown',
      subject: subject,
    );
  }

  Future<void> _shareSelected() async {
    final rs = _selectedRecords;
    if (rs.isEmpty) return;
    final choice = await pickOption<String>(
      context,
      title: '分享所选 ${rs.length} 通记录',
      choices: const [
        Choice('text', '转发文字', detail: '以 Markdown 文本发送到微信、邮件或笔记'),
        Choice('file', '发送 .md 文件', detail: '导出为 Markdown 文件附件，便于交给外部 AI'),
      ],
    );
    if (choice == null || !mounted) return;
    if (choice == 'text') {
      await _shareSelectedText();
    } else {
      await _shareSelectedFiles();
    }
  }

  Future<void> _askSelectedAi() async {
    final rs = _selectedRecords;
    if (rs.isEmpty) return;
    await showAskMeetingSheet(
      context,
      call: widget.call,
      settings: widget.settings,
      native: widget.native,
      records: rs,
      allRecords: _records,
      onJumpToCitation: (citation) {
        final target = (_records ?? const <CallRecord>[])
            .where((r) => r.id == citation.recordingId)
            .firstOrNull;
        if (target == null || !mounted) return;
        Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => RecordPage(
              record: target,
              call: widget.call,
              settings: widget.settings,
              native: widget.native,
              cacheDir: widget.cacheDir,
              mcpTransport: widget.mcpTransport,
              initialHighlightMs: citation.startMs,
              initialHighlightQuote: citation.quote,
            ),
          ),
        );
      },
      onOpenSettings: () => Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => SettingsPage(
            settings: widget.settings,
            phone: widget.native,
            memory: widget.call.memory,
            mcpTransport: widget.mcpTransport,
          ),
        ),
      ),
    );
  }

  Future<void> _syncSelected() async {
    final rs = _selectedRecords;
    if (rs.isEmpty) return;
    await showMcpPushSheet(
      context,
      settings: widget.settings,
      records: rs,
      transport: widget.mcpTransport,
    );
  }

  void _toggle(String id) => setState(
    () => _selected.contains(id) ? _selected.remove(id) : _selected.add(id),
  );

  void _stopSelecting() => setState(() {
    _selecting = false;
    _selected.clear();
  });

  @override
  Widget build(BuildContext context) {
    final records = _records;
    final c = context.colors;
    final all =
        records != null &&
        records.isNotEmpty &&
        _selected.length == records.length;
    final hasSelection = _selected.isNotEmpty;
    final bodyWidget = records == null
        ? const SizedBox()
        : records.isEmpty && _error == null
        ? const EmptyState(title: '还没有通话', body: '对话结束后，文字记录、纪要和要点会留在这里')
        : ListView(
            padding: _page.copyWith(top: UiSpace.s),
            children: [
              if (widget.embedded && !_selecting && records.isNotEmpty)
                Padding(
                  padding: const EdgeInsets.only(bottom: UiSpace.s),
                  child: Row(
                    children: [
                      Text(
                        '共 ${records.length} 条记录',
                        style: _text(context, UiType.small, muted: true),
                      ),
                      const Spacer(),
                      Link(
                        '选择',
                        inline: true,
                        onPressed: () => setState(() => _selecting = true),
                      ),
                    ],
                  ),
                ),
              if (_error != null)
                Note(
                  _error!,
                  tone: NoteTone.error,
                  action: '重试',
                  onAction: () => unawaited(_retry?.call()),
                ),
              Group(
                children: [
                  for (final r in records)
                    Dismissible(
                      key: ValueKey(r.id),
                      direction: _selecting
                          ? DismissDirection.none
                          : DismissDirection.endToStart,
                      background: ColoredBox(
                        color: c.red,
                        child: const Align(
                          alignment: Alignment.centerRight,
                          child: Padding(
                            padding: EdgeInsets.only(right: UiSpace.l),
                            child: Text(
                              '删除',
                              style: TextStyle(
                                fontSize: UiType.body,
                                color: Colors.white,
                              ),
                            ),
                          ),
                        ),
                      ),
                      confirmDismiss: (_) async {
                        final memories = await confirmDeleteCalls(
                          context,
                          widget.call,
                          [r],
                        );
                        if (memories == null || !mounted) return false;
                        return _run([r.id], memories, swiped: true);
                      },
                      onDismissed: (_) => setState(() => _records?.remove(r)),
                      child: Cell(
                        title: r.title,
                        detail:
                            '${dateOf(r.startedAt)}，${r.languages}，时长 ${clockOf(r.durationMs)}，约 ${formatUsd(r.cost.usd)}',
                        leading: _selecting
                            ? Checkbox(
                                value: _selected.contains(r.id),
                                onChanged: (_) => _toggle(r.id),
                              )
                            : null,
                        chevron: !_selecting,
                        onTap: _selecting
                            ? () => _toggle(r.id)
                            : () async {
                                await Navigator.push(
                                  context,
                                  MaterialPageRoute<void>(
                                    builder: (_) => RecordPage(
                                      record: r,
                                      call: widget.call,
                                      settings: widget.settings,
                                      native: widget.native,
                                      cacheDir: widget.cacheDir,
                                      mcpTransport: widget.mcpTransport,
                                    ),
                                  ),
                                );
                                await _load();
                              },
                        onLongPress: _selecting
                            ? null
                            : () => setState(() {
                                _selecting = true;
                                _selected.add(r.id);
                              }),
                      ),
                    ),
                ],
              ),
              if (!_selecting && records.isNotEmpty) ...[
                const GroupFooter('左滑删除一通，长按多选即可复制、分享、问 AI 或同步到外部工具'),
                const SizedBox(height: UiSpace.xl),
                Button(
                  '清空全部记录',
                  primary: false,
                  destructive: true,
                  expand: true,
                  onPressed: () => _delete(records, all: true),
                ),
              ],
            ],
          );
    final dock = _selecting
        ? FloatingActionDock(
            key: const ValueKey('records-action-dock'),
            actions: [
              DockAction(
                key: const ValueKey('dock-copy'),
                icon: Icons.copy_outlined,
                label: '复制',
                tooltip: '复制所选内容',
                onPressed: hasSelection ? _copySelected : null,
              ),
              DockAction(
                key: const ValueKey('dock-share'),
                icon: Icons.share_outlined,
                label: '分享',
                tooltip: '转发文字或发送 .md 文件',
                onPressed: hasSelection ? _shareSelected : null,
              ),
              DockAction(
                key: const ValueKey('dock-ask-ai'),
                icon: Icons.auto_awesome_outlined,
                label: '问AI',
                tooltip: '针对所选会议提问或汇总',
                highlighted: true,
                onPressed: hasSelection ? _askSelectedAi : null,
              ),
              DockAction(
                key: const ValueKey('dock-sync'),
                icon: Icons.sync_rounded,
                label: '同步',
                tooltip: '同步到已配置的外部目标',
                onPressed: hasSelection ? _syncSelected : null,
              ),
              DockAction(
                key: const ValueKey('dock-delete'),
                icon: Icons.delete_outline,
                label: '删除',
                tooltip: '删除所选',
                destructive: true,
                onPressed: hasSelection
                    ? () => _delete(_selectedRecords)
                    : null,
              ),
            ],
          )
        : null;
    if (widget.embedded && !_selecting) {
      return bodyWidget;
    }
    return PopScope(
      canPop: !_selecting,
      onPopInvokedWithResult: (popped, _) {
        if (!popped) _stopSelecting();
      },
      child: Scaffold(
        appBar: _selecting
            ? AppBar(
                leading: IconButton(
                  tooltip: '取消选择',
                  icon: const Icon(Icons.close),
                  onPressed: _stopSelecting,
                ),
                title: Text('已选 ${_selected.length} 通'),
                actions: [
                  Link(
                    all ? '全不选' : '全选',
                    onPressed: () => setState(
                      () => all
                          ? _selected.clear()
                          : _selected.addAll([
                              for (final r in records ?? const <CallRecord>[])
                                r.id,
                            ]),
                    ),
                  ),
                ],
              )
            : AppBar(
                title: const Text('通话记录'),
                actions: [
                  if (records?.isNotEmpty ?? false)
                    IconButton(
                      tooltip: '选择',
                      icon: const Icon(Icons.checklist_rounded),
                      onPressed: () => setState(() => _selecting = true),
                    ),
                ],
              ),
        bottomNavigationBar: dock,
        body: bodyWidget,
      ),
    );
  }
}

class RecordPage extends StatefulWidget {
  const RecordPage({
    super.key,
    required this.record,
    required this.call,
    required this.settings,
    required this.native,
    this.cacheDir,
    this.mcpTransport,
    this.initialHighlightMs,
    this.initialHighlightQuote,
  });
  final CallRecord record;
  final Call call;
  final CallSettings settings;
  final Phone native;
  final Future<Directory> Function()? cacheDir;
  final McpTransport? mcpTransport;
  final int? initialHighlightMs;
  final String? initialHighlightQuote;

  @override
  State<RecordPage> createState() => _RecordPageState();
}

class _RecordPageState extends State<RecordPage> {
  bool _mindMap = false;
  bool _showingAi = false;
  int? _highlightAtMs;
  String? _highlightQuote;
  final Map<String, GlobalKey> _lineKeys = {};
  late final AskAiThread _recordThread;

  @override
  void initState() {
    super.initState();
    _recordThread = AskAiThreadRegistry.instance.threadForRecord(
      widget.record.id,
      title: widget.record.title,
    );
    _highlightAtMs = widget.initialHighlightMs;
    _highlightQuote = widget.initialHighlightQuote;
    if (_highlightAtMs != null) {
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToHighlightedLine();
      });
    }
  }

  Line? _findClosestLine(List<Line> sorted, int targetMs) {
    if (sorted.isEmpty) return null;
    Line best = sorted.first;
    var bestDist = (best.atMs - targetMs).abs();
    for (final l in sorted) {
      final d = (l.atMs - targetMs).abs();
      if (d < bestDist) {
        best = l;
        bestDist = d;
      }
    }
    return best;
  }

  void _scrollToHighlightedLine() {
    final targetMs = _highlightAtMs;
    if (targetMs == null || !mounted) return;
    final sorted = [...widget.record.lines]
      ..sort((a, b) => a.atMs.compareTo(b.atMs));
    final best = _findClosestLine(sorted, targetMs);
    if (best == null) return;
    final ctx = _lineKeys[best.key]?.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOut,
        alignment: 0.3,
      );
    }
  }

  Future<void> _editTags() async {
    final controller = TextEditingController();
    final current = List<String>.from(widget.record.tags);
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => StatefulBuilder(
        builder: (ctx, setModalState) {
          final c = ctx.colors;
          final presets = {...VoiceTagPolicy.presetTags, ...current}.toList();
          return Padding(
            padding: EdgeInsets.fromLTRB(
              UiSpace.page,
              UiSpace.m,
              UiSpace.page,
              MediaQuery.viewInsetsOf(ctx).bottom + UiSpace.l,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  '会议标签（可在问 AI 中按 #标签 批量引用）',
                  style: TextStyle(
                    fontSize: UiType.item,
                    fontWeight: FontWeight.w600,
                    color: c.text,
                  ),
                ),
                const SizedBox(height: UiSpace.m),
                Wrap(
                  spacing: UiSpace.s,
                  runSpacing: UiSpace.s,
                  children: [
                    for (final tag in presets)
                      FilterChip(
                        key: ValueKey('record-tag-option-$tag'),
                        label: Text('#$tag'),
                        selected: current.contains(tag),
                        onSelected: (on) {
                          setModalState(() {
                            if (on) {
                              if (!current.contains(tag)) current.add(tag);
                            } else {
                              current.remove(tag);
                            }
                          });
                        },
                      ),
                  ],
                ),
                const SizedBox(height: UiSpace.m),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        key: const ValueKey('record-tag-input'),
                        controller: controller,
                        decoration: const InputDecoration(
                          hintText: '新增自定义标签…',
                          isDense: true,
                        ),
                      ),
                    ),
                    const SizedBox(width: UiSpace.s),
                    Button(
                      '添加',
                      onPressed: () {
                        final norm = VoiceTagPolicy.normalizeTag(
                          controller.text,
                        );
                        if (norm.isEmpty) return;
                        controller.clear();
                        setModalState(() {
                          if (!current.contains(norm)) current.add(norm);
                        });
                      },
                    ),
                  ],
                ),
                const SizedBox(height: UiSpace.m),
                Button(
                  '保存标签',
                  accent: true,
                  expand: true,
                  onPressed: () async {
                    await widget.call.setRecordTags(widget.record, current);
                    if (ctx.mounted) Navigator.pop(ctx);
                  },
                ),
              ],
            ),
          );
        },
      ),
    );
    controller.dispose();
  }

  String _markdown() => renderMeetingMarkdown(
    meetingDocument(widget.record, exportedAt: DateTime.now().toUtc()),
  );

  Future<void> _shareRecord() async {
    final choice = await pickOption<String>(
      context,
      title: '分享这通记录',
      choices: const [
        Choice('text', '转发文字', detail: '以 Markdown 文本发送到微信、邮件或笔记'),
        Choice('file', '发送 .md 文件', detail: '导出为 Markdown 文件附件，便于交给外部 AI'),
      ],
    );
    if (choice == null || !mounted) return;
    if (choice == 'text') {
      await widget.native.share(widget.record.title, _markdown());
    } else {
      await _shareFile();
    }
  }

  void _askAi() {
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    if (!_showingAi) {
      setState(() => _showingAi = true);
    }
  }

  void _handleCitationJump(AgentCitation citation) {
    if (citation.recordingId == widget.record.id) {
      setState(() {
        _showingAi = false;
        _highlightAtMs = citation.startMs;
        _highlightQuote = citation.quote;
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        _scrollToHighlightedLine();
      });
    } else {
      unawaited(
        widget.call.store.list().then((all) {
          final target = all
              .where((r) => r.id == citation.recordingId)
              .firstOrNull;
          if (target == null || !mounted) return;
          Navigator.push(
            context,
            MaterialPageRoute<void>(
              builder: (_) => RecordPage(
                record: target,
                call: widget.call,
                settings: widget.settings,
                native: widget.native,
                cacheDir: widget.cacheDir,
                mcpTransport: widget.mcpTransport,
                initialHighlightMs: citation.startMs,
                initialHighlightQuote: citation.quote,
              ),
            ),
          );
        }),
      );
    }
  }

  Future<void> _shareFile() async {
    final cache = await _resolveCacheDir(widget.cacheDir);
    final paths = await writeCallExportFiles([widget.record], cache);
    if (paths.isEmpty) return;
    await widget.native.shareFiles(
      paths,
      mimeType: 'text/markdown',
      subject: widget.record.title,
    );
  }

  Future<void> _pickSummaryLanguage() async {
    final r = widget.record;
    final hasOther =
        r.theirLanguage != autoLanguage && r.theirLanguage != r.myLanguage;
    final mode = await pickOption<String>(
      context,
      title: '切换纪要语言并重新生成',
      choices: [
        Choice(
          'mine',
          '我的语言（${languageName(r.myLanguage)}，默认）',
          detail: '即使对方全说外语，也严格用你自己的语言撰写纪要',
        ),
        Choice(
          'bilingual',
          '双语对照',
          detail: '${languageName(r.myLanguage)}与外语对照，方便核对或发给对方',
        ),
        if (hasOther)
          Choice(
            'theirs',
            '对方语言（${languageName(r.theirLanguage)}）',
            detail: '适合直接把会议纪要发给外方参会人',
          ),
      ],
    );
    if (mode == null || !mounted) return;
    switch (mode) {
      case 'mine':
        await widget.call.writeMinutes(r, language: r.myLanguage);
      case 'bilingual':
        await widget.call.writeMinutes(
          r,
          language: r.myLanguage,
          bilingual: true,
        );
      case 'theirs':
        await widget.call.writeMinutes(r, language: r.theirLanguage);
    }
  }

  String _minutesLanguageBadge(CallRecord r, Minutes m) {
    if (m.language.endsWith('+bilingual')) return '双语对照';
    if (m.language == r.myLanguage || m.language.isEmpty) {
      return '我的语言（${languageName(r.myLanguage)}）';
    }
    return languageName(m.language);
  }

  Future<void> _deleteRecord() async {
    final r = widget.record;
    final memories = await confirmDeleteCalls(context, widget.call, [r]);
    if (memories == null || !mounted) return;
    Future<void> go() async {
      final why = await widget.call.deleteCalls([r.id], memories: memories);
      if (!mounted) return;
      if (why == null) {
        Navigator.pop(context);
        return;
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text('没删成：$why'),
          duration: const Duration(seconds: 10),
          action: SnackBarAction(
            label: '重试',
            onPressed: () => unawaited(go()),
          ),
        ),
      );
    }

    await go();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.call, _recordThread]),
    builder: (context, _) {
      final r = widget.record, m = r.minutes;
      final c = context.colors;
      final sorted = [...r.lines]..sort((a, b) => a.atMs.compareTo(b.atMs));
      final writing = widget.call.writingMinutes;
      final isWritingThis = writing;
      final aiLabel = _recordThread.sending
          ? '问 AI（回复中）'
          : _recordThread.turns.isNotEmpty
          ? '问 AI (${_recordThread.turns.length})'
          : '问 AI';
      return Scaffold(
        appBar: AppBar(
          title: Text(r.title),
          actions: [
            if (_showingAi && _recordThread.turns.isNotEmpty)
              IconButton(
                key: const ValueKey('ask-new-thread-btn'),
                tooltip: '新对话',
                onPressed: _recordThread.sending ? null : _recordThread.clear,
                icon: Icon(Icons.edit_square, size: 18, color: c.muted),
              ),
          ],
        ),
        body: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(
                UiSpace.l,
                UiSpace.xs,
                UiSpace.l,
                UiSpace.s,
              ),
              child: SegmentedToggle<bool>(
                value: _showingAi,
                onChanged: (v) {
                  if (v) {
                    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
                  }
                  setState(() => _showingAi = v);
                },
                options: [
                  const SegmentedOption<bool>(
                    key: ValueKey('record-tab-notes'),
                    value: false,
                    icon: Icons.article_outlined,
                    label: '纪要与原文',
                  ),
                  SegmentedOption<bool>(
                    key: const ValueKey('record-tab-ai'),
                    value: true,
                    icon: Icons.auto_awesome_outlined,
                    label: aiLabel,
                  ),
                ],
              ),
            ),
            Divider(height: uiHairline, thickness: uiHairline, color: c.line),
            Expanded(
              child: _showingAi
                  ? AskAiChatView(
                      key: const ValueKey('record-embedded-ai'),
                      thread: _recordThread,
                      call: widget.call,
                      settings: widget.settings,
                      native: widget.native,
                      initialRecords: [r],
                      allRecords: [r],
                      lockScope: true,
                      embedded: true,
                      onJumpToCitation: _handleCitationJump,
                      onOpenSettings: () => Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                          builder: (_) => SettingsPage(
                            settings: widget.settings,
                            phone: widget.native,
                            memory: widget.call.memory,
                            mcpTransport: widget.mcpTransport,
                          ),
                        ),
                      ),
                    )
                  : ListView(
                      padding: _page,
                      children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(UiSpace.xs, 4, UiSpace.xs, UiSpace.s),
              child: Text(
                [
                  '${dateOf(r.startedAt)}，${r.languages}，时长 ${clockOf(r.durationMs)}',
                  if (r.stopReason != null) '停止原因：${r.stopReason}',
                ].join('\n'),
                style: _text(context, UiType.small, muted: true),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(UiSpace.xs, 0, UiSpace.xs, UiSpace.m),
              child: Wrap(
                spacing: 6,
                runSpacing: 6,
                children: [
                  for (final tag in r.tags)
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: c.surfaceSubtle,
                        borderRadius: BorderRadius.circular(UiRadius.control),
                        border: Border.all(color: c.line, width: uiHairline),
                      ),
                      child: Text(
                        '#$tag',
                        style: _text(context, UiType.small, weight: FontWeight.w500),
                      ),
                    ),
                  InkWell(
                    key: const ValueKey('record-add-tag'),
                    borderRadius: BorderRadius.circular(UiRadius.control),
                    onTap: () => unawaited(_editTags()),
                    child: Container(
                      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 4),
                      decoration: BoxDecoration(
                        color: c.group,
                        borderRadius: BorderRadius.circular(UiRadius.control),
                        border: Border.all(color: c.line, width: uiHairline),
                      ),
                      child: Text(
                        r.tags.isEmpty ? '+ 标签' : '编辑标签',
                        style: _text(context, UiType.small, muted: true),
                      ),
                    ),
                  ),
                ],
              ),
            ),

            // 5-verb strip: Copy / Share / Ask AI / Sync / Delete
            Container(
              key: const ValueKey('record-action-strip'),
              padding: const EdgeInsets.symmetric(vertical: 6, horizontal: UiSpace.xs),
              decoration: BoxDecoration(
                color: c.group,
                borderRadius: BorderRadius.circular(UiRadius.group),
                border: Border.all(color: c.line, width: uiHairline),
              ),
              child: Row(
                children: [
                  _RecordActionTile(
                    key: const ValueKey('record-copy'),
                    icon: Icons.copy_outlined,
                    label: '复制',
                    tooltip: '复制 Markdown',
                    onTap: () async {
                      await widget.native.copy(_markdown());
                      if (context.mounted) {
                        ScaffoldMessenger.of(
                          context,
                        ).showSnackBar(const SnackBar(content: Text('已复制')));
                      }
                    },
                  ),
                  _RecordActionTile(
                    key: const ValueKey('record-share'),
                    icon: Icons.share_outlined,
                    label: '分享',
                    tooltip: '转发文字或发送 .md 文件',
                    onTap: () => unawaited(_shareRecord()),
                  ),
                  _RecordActionTile(
                    key: const ValueKey('record-ask-ai'),
                    icon: Icons.auto_awesome_outlined,
                    label: '问AI',
                    tooltip: '针对这通会议提问或写跟进',
                    highlighted: true,
                    onTap: _askAi,
                  ),
                  _RecordActionTile(
                    key: const ValueKey('record-sync'),
                    icon: Icons.sync_rounded,
                    label: '同步',
                    tooltip: '同步到已配置的外部目标',
                    onTap: () => unawaited(
                      showMcpPushSheet(
                        context,
                        settings: widget.settings,
                        records: [r],
                        transport: widget.mcpTransport,
                      ),
                    ),
                  ),
                  _RecordActionTile(
                    key: const ValueKey('record-delete'),
                    icon: Icons.delete_outline,
                    label: '删除',
                    tooltip: '删除这通记录',
                    destructive: true,
                    onTap: () => unawaited(_deleteRecord()),
                  ),
                ],
              ),
            ),

            if (m != null && !m.isEmpty) ...[
              const SizedBox(height: UiSpace.l),
              Wrap(
                spacing: UiSpace.s,
                runSpacing: UiSpace.s,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  PillChip(
                    key: const ValueKey('minutes-lang-switcher'),
                    icon: Icons.translate_rounded,
                    label: isWritingThis
                        ? '正在重新生成…'
                        : _minutesLanguageBadge(r, m),
                    dropdown: !isWritingThis && widget.settings.agentReady,
                    onTap: !isWritingThis && widget.settings.agentReady
                        ? () => unawaited(_pickSummaryLanguage())
                        : null,
                  ),
                  SegmentedToggle<bool>(
                    value: _mindMap,
                    onChanged: (v) => setState(() => _mindMap = v),
                    options: const [
                      SegmentedOption<bool>(
                        key: ValueKey('minutes-view-cards'),
                        value: false,
                        icon: Icons.view_agenda_outlined,
                        label: '卡片',
                      ),
                      SegmentedOption<bool>(
                        key: ValueKey('minutes-view-mindmap'),
                        value: true,
                        icon: Icons.account_tree_outlined,
                        label: '结构图',
                      ),
                    ],
                  ),
                ],
              ),
              if (_mindMap) ...[
                const SizedBox(height: UiSpace.m),
                VisualMindMap(
                  key: const ValueKey('minutes-mindmap-box'),
                  title: r.title,
                  subtitle: '${dateOf(r.startedAt)}，${r.languages}，${clockOf(r.durationMs)}',
                  branches: [
                    MindMapBranch(
                      title: '核心要点',
                      tone: MindMapTone.accent,
                      items: [for (final i in m.keyPoints) MindMapLeaf(text: i.text)],
                    ),
                    MindMapBranch(
                      title: '关键决定',
                      tone: MindMapTone.blue,
                      items: [for (final i in m.decisions) MindMapLeaf(text: i.text)],
                    ),
                    MindMapBranch(
                      title: '待办事项',
                      tone: MindMapTone.green,
                      items: [
                        for (final a in m.actions)
                          MindMapLeaf(
                            text: a.task,
                            meta: [
                              if (a.owner != null && a.owner!.isNotEmpty) '@${a.owner}',
                              if (a.due != null && a.due!.isNotEmpty) a.due!,
                            ].join('，'),
                          ),
                      ],
                    ),
                    MindMapBranch(
                      title: '待确认',
                      tone: MindMapTone.amber,
                      items: [for (final i in m.openQuestions) MindMapLeaf(text: i.text)],
                    ),
                  ],
                  markdownOutline: renderCallMindMap(r),
                  onCopyOutline: () async {
                    await widget.native.copy(renderCallMindMap(r));
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(
                          content: Text('已复制大纲，可直接粘贴到 XMind / Obsidian / Notion'),
                        ),
                      );
                    }
                  },
                ),
              ] else ...[
                ..._section('要点', [
                  for (final i in m.keyPoints) Cell(title: i.text),
                ]),
                ..._section('决定', [
                  for (final i in m.decisions) Cell(title: i.text),
                ]),
                if (m.actions.isNotEmpty) ...[
                  const GroupLabel('待办'),
                  Group(
                    children: [
                      for (final a in m.actions)
                        Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: UiSpace.l,
                            vertical: 12,
                          ),
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                a.task,
                                style: _text(context, UiType.item, weight: FontWeight.w500),
                              ),
                              if ((a.owner != null && a.owner!.isNotEmpty) ||
                                  (a.due != null && a.due!.isNotEmpty)) ...[
                                const SizedBox(height: 6),
                                Text(
                                  [
                                    if (a.owner != null && a.owner!.isNotEmpty) a.owner!,
                                    if (a.due != null && a.due!.isNotEmpty) a.due!,
                                  ].join('，'),
                                  style: _text(context, UiType.small, muted: true),
                                ),
                              ],
                            ],
                          ),
                        ),
                    ],
                  ),
                ],
                ..._section('待确认', [
                  for (final i in m.openQuestions) Cell(title: i.text),
                ]),
              ],
              GroupFooter(
                [
                  '由 ${m.model} 根据通话文字整理',
                  if (r.stopReason != null) '通话中途停止，纪要可能不全',
                ].join('；'),
              ),
            ] else ...[
              const GroupLabel('纪要'),
              Group(
                children: [
                  Cell(
                    title: writing && isWritingThis
                        ? '正在写纪要…'
                        : m != null
                        ? '这通电话没有可记的内容'
                        : r.minutesError != null
                        ? '纪要没写成'
                        : widget.settings.agentReady
                        ? '还没有纪要'
                        : widget.settings.agentConfigured
                        ? '同意发送给 ${widget.settings.llmService} 后可以生成纪要'
                        : '设置模型后可以生成纪要',
                    warning: isWritingThis ? null : r.minutesError,
                    trailing:
                        !isWritingThis &&
                            widget.settings.agentReady &&
                            r.lines.isNotEmpty
                        ? Link(
                            m == null ? '生成' : '重新生成',
                            onPressed: () => widget.call.writeMinutes(r),
                          )
                        : null,
                  ),
                ],
              ),
            ],
            const GroupLabel('对话'),
            if (_highlightAtMs != null)
              Container(
                key: const ValueKey('record-citation-banner'),
                margin: const EdgeInsets.only(bottom: UiSpace.s),
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
                decoration: BoxDecoration(
                  color: c.accent.withValues(alpha: 0.12),
                  borderRadius: BorderRadius.circular(UiRadius.control),
                  border: Border.all(
                    color: c.accent.withValues(alpha: 0.45),
                    width: uiHairline,
                  ),
                ),
                child: Row(
                  children: [
                    Icon(Icons.format_quote_rounded, size: 15, color: c.accent),
                    const SizedBox(width: 6),
                    Expanded(
                      child: Text(
                        '已定位引用 [${formatCitationTime(_highlightAtMs!)}]'
                        '${(_highlightQuote ?? '').isNotEmpty ? '：$_highlightQuote' : ''}',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: _text(context, UiType.small, weight: FontWeight.w500),
                      ),
                    ),
                    const SizedBox(width: 6),
                    InkWell(
                      key: const ValueKey('record-resume-ai-btn'),
                      borderRadius: BorderRadius.circular(UiRadius.pill),
                      onTap: _askAi,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 8,
                          vertical: 3,
                        ),
                        child: Text(
                          '回到 AI',
                          style: TextStyle(
                            fontSize: UiType.small,
                            fontWeight: FontWeight.w600,
                            color: c.accent,
                          ),
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    InkWell(
                      onTap: () => setState(() {
                        _highlightAtMs = null;
                        _highlightQuote = null;
                      }),
                      child: Icon(Icons.close_rounded, size: 16, color: c.muted),
                    ),
                  ],
                ),
              ),
            if (r.lines.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: UiSpace.l),
                child: Text(
                  '没有人说话',
                  style: _text(context, UiType.body, muted: true),
                ),
              )
            else ...[
              for (final (i, l) in sorted.indexed)
                Builder(
                  builder: (context) {
                    final closest = _highlightAtMs == null
                        ? null
                        : _findClosestLine(sorted, _highlightAtMs!);
                    final isHighlighted = closest?.key == l.key;
                    final lineKey = _lineKeys.putIfAbsent(
                      l.key,
                      () => GlobalKey(),
                    );
                    return Container(
                      key: lineKey,
                      decoration: isHighlighted
                          ? BoxDecoration(
                              color: c.accent.withValues(alpha: 0.12),
                              borderRadius: BorderRadius.circular(
                                UiRadius.control,
                              ),
                              border: Border.all(
                                color: c.accent.withValues(alpha: 0.6),
                                width: 1.2,
                              ),
                            )
                          : null,
                      child: _LineView(
                        l,
                        showWho: i == 0 || sorted[i - 1].who != l.who,
                        live: false,
                      ),
                    );
                  },
                ),
            ],
            GroupLabel('费用，约 ${formatUsd(r.cost.usd)}'),
            Group(children: costCells(r.cost, translated: r.translated)),
            if (r.parts.isNotEmpty) ...[
              const GroupLabel('开了哪些'),
              Group(
                children: [
                  for (final (i, p) in r.parts.indexed)
                    Cell(
                      title: p.on.isEmpty
                          ? '都关着'
                          : [for (final n in p.on) partNames[n] ?? n].join('、'),
                      detail:
                          '${clockOf(p.atMs)} 到 ${clockOf(i + 1 < r.parts.length ? r.parts[i + 1].atMs : r.durationMs)}',
                    ),
                ],
              ),
            ],
            if (r.agentLog.isNotEmpty) ...[
              const GroupLabel('助手'),
              Group(
                children: [
                  Cell(
                    title: '做过的事',
                    value: '${r.agentLog.length} 条',
                    chevron: true,
                    onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                        builder: (_) => AgentLogPage(events: () => r.agentLog),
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
      );
    },
  );

  static List<Widget> _section(
    String label,
    List<Widget> cells, {
    Color? dotColor,
  }) => [
    if (cells.isNotEmpty) ...[
      GroupLabel(label, dotColor: dotColor),
      Group(children: cells),
    ],
  ];
}

class _RecordActionTile extends StatelessWidget {
  const _RecordActionTile({
    super.key,
    required this.icon,
    required this.label,
    required this.tooltip,
    required this.onTap,
    this.destructive = false,
    this.highlighted = false,
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final bool destructive;
  final bool highlighted;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = destructive
        ? c.red
        : highlighted
        ? c.onText
        : c.text;
    final labelColor = destructive
        ? c.red
        : highlighted
        ? c.onText
        : c.muted;
    return Expanded(
      child: Tooltip(
        message: tooltip,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Material(
            color: highlighted ? c.text : Colors.transparent,
            borderRadius: BorderRadius.circular(UiRadius.control),
            clipBehavior: Clip.antiAlias,
            child: InkWell(
              onTap: onTap,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 7, horizontal: 2),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(icon, size: 17, color: fg),
                    const SizedBox(height: 3),
                    Text(
                      label,
                      textAlign: TextAlign.center,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(
                        fontSize: UiType.small,
                        fontWeight: FontWeight.w500,
                        color: labelColor,
                        height: 1.2,
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

/// 翻译 or 只转写, from the next call: on the home sheet and in settings.
class ModeCell extends StatelessWidget {
  const ModeCell({super.key, required this.settings});
  final CallSettings settings;

  @override
  Widget build(BuildContext context) {
    final s = settings;
    final same = !s.theirAuto && s.theirLanguage == s.myLanguage;
    return Cell(
      title: '用法',
      value: s.translate ? '翻译' : '只转写',
      chevron: true,
      onTap: () async {
        final v = await pickOption<bool>(
          context,
          title: '用法',
          selected: s.translate,
          choices: [
            Choice(
              true,
              '翻译',
              enabled: !same,
              detail: same
                  ? '两边都说${languageName(s.myLanguage)}，先把一边换成别的语言'
                  : s.theirAuto
                  ? '自动识别对方语言并译成${languageName(s.myLanguage)}'
                  : '对方的话译成${languageName(s.myLanguage)}，'
                        '你的话可以译成${languageName(s.theirLanguage)}说进通话',
            ),
            const Choice(
              false,
              '只转写',
              detail: '自动识别所有语言并记下原文，不翻译，也不花翻译的钱',
            ),
          ],
        );
        if (v != null) await s.setTranslate(v);
      },
    );
  }
}

/// Which engine hears each side when both are written down, and what that
/// costs; null when only one side is.
String? hearingNote(CallSettings s) {
  if (!s.showCaptions || !(s.transcribeMe || s.speaking)) return null;
  return switch (s.localSide) {
    localMe => '你说的用手机本地识别，不花钱；对方说的用 Soniox，按时长计费',
    localThem => '对方说的用手机本地识别，不花钱；你说的用 Soniox，按时长计费',
    _ => '两边都用 Soniox 识别，按两路的时长计费；手机本地一次只能听一边',
  };
}

/// The call's parts in the user's words, by their names in a record.
const partNames = {
  partCaptions: '对方字幕',
  partMine: '我的字幕',
  partSpeak: '说进通话',
  partSuggest: '助手建议',
  partRead: '念给我听',
};

/// The parts of a call, each on or off by itself: chosen before the call in
/// the quick sheet, switched during it on the call page.
class Parts extends StatelessWidget {
  const Parts({super.key, required this.settings, this.headset});
  final CallSettings settings;
  final bool? headset;

  @override
  Widget build(BuildContext context) {
    final s = settings;
    final tiles = [
      (
        partCaptions,
        Icons.subtitles_outlined,
        s.showCaptions,
        s.setShowCaptions,
        null,
      ),
      (
        partMine,
        Icons.notes_outlined,
        s.transcribeMe,
        s.setTranscribeMe,
        !s.transcribeMe && s.speaking ? '仍会识别' : null,
      ),
      if (s.translate)
        (
          partSpeak,
          Icons.record_voice_over_outlined,
          s.speakForMe,
          s.setSpeakForMe,
          null,
        ),
      (
        partSuggest,
        Icons.lightbulb_outline,
        s.agentProactive,
        s.setAgentProactive,
        s.agentReady ? null : '要先设置模型',
      ),
      if (s.translate)
        (
          partRead,
          Icons.headphones_outlined,
          s.readToMe,
          s.setReadToMe,
          headset == false && s.readToMe ? '戴上耳机才念' : null,
        ),
    ];
    return LayoutBuilder(
      builder: (context, constraints) {
        final scaledSmall = MediaQuery.textScalerOf(context).scale(UiType.small);
        final minTileWidth = math.max(84.0, scaledSmall * 6.0 + UiSpace.l);
        var columns =
            ((constraints.maxWidth + UiSpace.s) / (minTileWidth + UiSpace.s))
                .floor()
                .clamp(1, tiles.length);
        if (columns < tiles.length &&
            tiles.length % columns == 1 &&
            columns > 2) {
          columns -= 1;
        }
        final rows = [
          for (var i = 0; i < tiles.length; i += columns)
            tiles.sublist(i, math.min(i + columns, tiles.length)),
        ];
        final narrowestTile =
            (constraints.maxWidth - UiSpace.s * (columns - 1)) / columns;
        final horizontal =
            rows.length > 1 && narrowestTile >= scaledSmall * 6.0 + 36.0;
        return Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (final (r, row) in rows.indexed) ...[
              if (r > 0) const SizedBox(height: UiSpace.s),
              IntrinsicHeight(
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    for (final (i, (name, icon, on, set, note))
                        in row.indexed) ...[
                      if (i > 0) const SizedBox(width: UiSpace.s),
                      Expanded(
                        child: _PartTile(
                          key: ValueKey('part-$name'),
                          label: partNames[name]!,
                          icon: icon,
                          on: on,
                          note: note,
                          horizontal: horizontal,
                          onTap: () => unawaited(set(!on)),
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ],
          ],
        );
      },
    );
  }
}

class _PartTile extends StatelessWidget {
  const _PartTile({
    super.key,
    required this.label,
    required this.icon,
    required this.on,
    required this.onTap,
    this.note,
    this.horizontal = false,
  });
  final String label;
  final IconData icon;
  final bool on;
  final VoidCallback onTap;
  final String? note;
  final bool horizontal;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = on ? c.onText : c.muted;
    final style = TextStyle(fontSize: UiType.small, color: fg, height: 1.3);
    final content = horizontal
        ? Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: UiSpace.s,
              vertical: 6,
            ),
            child: Row(
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 18, color: fg),
                const SizedBox(width: 6),
                Flexible(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(label, style: style),
                      Text(note ?? (on ? '开' : '关'), style: style),
                    ],
                  ),
                ),
              ],
            ),
          )
        : Padding(
            padding: const EdgeInsets.symmetric(
              horizontal: UiSpace.xs,
              vertical: UiSpace.s,
            ),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Icon(icon, size: 20, color: fg),
                const SizedBox(height: UiSpace.xs),
                Text(label, textAlign: TextAlign.center, style: style),
                Text(
                  note ?? (on ? '开' : '关'),
                  textAlign: TextAlign.center,
                  style: style,
                ),
              ],
            ),
          );
    return Semantics(
      toggled: on,
      button: true,
      label: note == null ? label : '$label，$note',
      excludeSemantics: true,
      child: Material(
        color: on ? c.text : c.group,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(UiRadius.control),
          side: BorderSide(
            color: on ? c.text : c.line,
            width: uiHairline,
          ),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: AnimatedSwitcher(
            duration: const Duration(milliseconds: 150),
            child: Center(key: ValueKey(on), child: content),
          ),
        ),
      ),
    );
  }
}

/// The chosen apps in a few words: 所有 App, one app's name, or how many.
String appsText(CallSettings s, AppCatalog apps) {
  if (s.allApps) return '所有 App';
  final installed = apps.apps;
  if (installed == null) return '全部会议 App';
  final chosen = s.chosenApps(installed);
  return chosen.isEmpty ? '还没选 App' : chosenSummary(chosen);
}

void _openApps(BuildContext context, CallSettings s, AppCatalog apps) =>
    unawaited(
      Navigator.of(context).push(
        MaterialPageRoute<void>(
          builder: (_) => AppPickerPage(
            title: '翻译哪个 App 里的通话',
            catalog: apps,
            listenable: s,
            chosen: (installed) =>
                s.apps ?? suggestedApps(installed, callPackages),
            allApps: () => s.allApps,
            allAppsText: '手机上所有 App 播放的声音都当作对方的话发给 Soniox，包括工作资料',
            onChoose: (keys, {required all}) => s.setApps(keys, all: all),
            recent: () => s.recent,
            suggested: callPackages,
          ),
        ),
      ),
    );

/// The chosen apps with their icons; opens the picker.
class AppsCell extends StatefulWidget {
  const AppsCell({super.key, required this.settings, required this.apps});
  final CallSettings settings;
  final AppCatalog apps;

  @override
  State<AppsCell> createState() => _AppsCellState();
}

class _AppsCellState extends State<AppsCell> {
  @override
  void initState() {
    super.initState();
    if (widget.apps.apps?.isEmpty ?? true) unawaited(widget.apps.load());
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.settings, widget.apps]),
    builder: (context, _) {
      final s = widget.settings, installed = widget.apps.apps;
      final chosen = s.allApps || installed == null
          ? const <InstalledApp>[]
          : s.chosenApps(installed);
      final icons = [for (final a in chosen.take(3)) ?a.icon];
      return Cell(
        leading: icons.isEmpty
            ? null
            : Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  for (final (i, icon) in icons.indexed)
                    Padding(
                      padding: EdgeInsets.only(left: i == 0 ? 0 : 4),
                      child: Image.memory(icon, width: 24, height: 24),
                    ),
                ],
              ),
        title: appsText(s, widget.apps),
        detail: s.allApps
            ? '所有 App 播放的声音都当作对方的话'
            : installed != null && chosen.isEmpty
            ? '选好以后才能开始'
            : null,
        chevron: true,
        onTap: () => _openApps(context, s, widget.apps),
      );
    },
  );
}

class _BarGroup extends StatefulWidget {
  const _BarGroup({
    required this.settings,
    required this.phone,
    required this.inCall,
  });
  final CallSettings settings;
  final Phone phone;
  final bool inCall;

  @override
  State<_BarGroup> createState() => _BarGroupState();
}

class _BarGroupState extends State<_BarGroup>
    with AutomaticKeepAliveClientMixin {
  bool _previewing = false;
  bool _overlay = false;
  StreamSubscription<Map<Object?, Object?>>? _sub;

  @override
  bool get wantKeepAlive => _previewing;

  @override
  void initState() {
    super.initState();
    _sub = widget.phone.events.listen((e) {
      if (e['event'] == 'overlay' && e['action'] == 'previewEnded') {
        setState(() => _previewing = false);
        updateKeepAlive();
      } else if (e['event'] == 'state') {
        setState(() => _overlay = e['overlay'] == true);
      }
    });
    unawaited(
      widget.phone.state().then((st) {
        if (mounted) setState(() => _overlay = st.overlay);
      }),
    );
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    if (_previewing) unawaited(widget.phone.preview(false));
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    super.build(context);
    return Group(
      children: captionBarCells(
        style: widget.settings.barStyle,
        onStyle: (v) async {
          await widget.settings.setBarStyle(v);
          await widget.phone.barStyle(widget.settings.barStyle);
        },
        previewing: _previewing,
        onPreview: _overlay && !widget.inCall
            ? () {
                setState(() => _previewing = !_previewing);
                updateKeepAlive();
                unawaited(widget.phone.preview(_previewing));
              }
            : null,
      ),
    );
  }
}

class _SoundCheck extends StatefulWidget {
  const _SoundCheck({
    required this.settings,
    required this.phone,
    required this.newChecker,
  });
  final CallSettings settings;
  final Phone phone;
  final SoundChecker Function() newChecker;

  @override
  State<_SoundCheck> createState() => _SoundCheckState();
}

class _SoundCheckState extends State<_SoundCheck> {
  late final SoundChecker _checker = widget.newChecker();
  bool _mic = false;
  StreamSubscription<Map<Object?, Object?>>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = widget.phone.events.listen((e) {
      if (e['event'] == 'state') setState(() => _mic = e['mic'] == true);
    });
    unawaited(
      widget.phone.state().then((st) {
        if (mounted) setState(() => _mic = st.mic);
      }),
    );
  }

  @override
  void dispose() {
    unawaited(_sub?.cancel());
    _checker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    final mine = languageName(s.myLanguage);
    final target = s.theirAuto
        ? (s.myLanguage == 'en' ? 'ja' : 'en')
        : s.theirLanguage;
    final theirs = languageName(target);
    return SoundCheckSection(
      checker: _checker,
      blocked: !s.speechReady
          ? (!s.consent
                ? '先同意发送语音进行识别'
                : s.speechPreset == 'soniox'
                ? '先填 Soniox API Key'
                : '先在设置里配置语音识别服务')
          : null,
      micPermission: _mic,
      prompt: '说一句$mine，听$theirs效果',
      detail: '用现在的声音和语速，只在这台手机上播放，不进通话。通话中试不了，请在打电话前试',
      onStart: () => unawaited(_checker.start()),
      onRequestMic: widget.phone.requestMic,
      onOpenAppSettings: widget.phone.openAppSettings,
      targetName: theirs,
    );
  }
}

class _LocalSection extends StatefulWidget {
  const _LocalSection({
    required this.settings,
    required this.phone,
    required this.local,
    required this.inCall,
  });
  final CallSettings settings;
  final Phone phone;
  final LocalCheck local;
  final bool inCall;

  @override
  State<_LocalSection> createState() => _LocalSectionState();
}

class _LocalSectionState extends State<_LocalSection>
    with WidgetsBindingObserver {
  bool _mic = false;
  StreamSubscription<Map<Object?, Object?>>? _sub;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sub = widget.phone.events.listen((e) {
      if (e['event'] == 'state') setState(() => _mic = e['mic'] == true);
    });
    unawaited(
      widget.phone.state().then((st) {
        if (mounted) setState(() => _mic = st.mic);
      }),
    );
    _refresh();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) _refresh();
  }

  void _refresh() {
    if (widget.settings.localPair case final p?) {
      unawaited(widget.local.refresh(p.source, p.target));
    }
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_sub?.cancel());
    super.dispose();
  }

  Future<void> _pick() async {
    final s = widget.settings;
    final mine = languageName(s.myLanguage);
    final theirs = s.theirAuto ? '对方语言' : languageName(s.theirLanguage);
    final v = await pickOption<String>(
      context,
      title: '识别和翻译',
      selected: s.localSide,
      choices: [
        const Choice('', '都用 Soniox', detail: '支持自动识别语言，中英混着说也能识别，按用量付费'),
        Choice(
          localMe,
          '你说的用手机本地',
          detail: '你说的$mine在手机上识别、翻成$theirs，免费；对方说的仍用 Soniox',
        ),
        Choice(
          localThem,
          '对方说的用手机本地',
          detail: '对方说的$theirs在手机上识别、翻成$mine，免费；你说的仍用 Soniox',
        ),
      ],
    );
    if (v == null || v == s.localSide) return;
    await s.setLocalSide(v);
    _refresh();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.settings, widget.local]),
    builder: (context, _) {
      final s = widget.settings, local = widget.local;
      final pair = s.localPair;
      final st = pair != null && local.checkedSource == pair.source
          ? local.status
          : null;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const GroupLabel('识别和翻译'),
          Group(
            children: [
              Cell(
                title: '方式',
                value: switch (s.localSide) {
                  localMe => '你说的用手机本地',
                  localThem => '对方说的用手机本地',
                  _ => '都用 Soniox',
                },
                chevron: true,
                onTap: _pick,
              ),
              if (s.localNeedsExplicitLanguage)
                const Cell(
                  title: '请先在上方「用法与语言」指定对方语言',
                  warning: '离线模型不支持自动语言识别',
                ),
              if (pair != null) ...[
                ..._steps(pair, st),
                Cell(
                  title: '复制检查结果',
                  detail: '系统返回的原始数据，用不了时发给开发者',
                  trailing: Link(
                    '复制',
                    onPressed: () => widget.phone.copy(local.report()),
                  ),
                ),
              ],
            ],
          ),
          if (pair != null)
            GroupFooter(
              '手机一次只能离线识别一路，另一边仍用 Soniox。手机本地的翻译和断句可能不如 Soniox。'
              '下载离线语音识别和离线翻译时会连接 Google'
              '${widget.inCall ? '。换方式从下一通电话起生效' : ''}',
            ),
          if (pair != null &&
              (st?.system == 'installed' ||
                  (st?.models ?? const []).length > 1))
            DownloadedSection(
              local: local,
              language: pair.source,
              packTitle: s.localSide == localMe
                  ? '离线语音识别（把你的话转成文字）'
                  : '离线语音识别（把对方的话转成文字）',
            ),
        ],
      );
    },
  );

  List<Widget> _steps(({String source, String target}) pair, LocalStatus? st) {
    final local = widget.local;
    final code = pair.source;
    final who = widget.settings.localSide == localMe ? '你' : '对方';
    final models = st?.hasModels(pair.source, pair.target) ?? false;
    Future<void> retry() => local.refresh(pair.source, pair.target);
    (String, VoidCallback)? again(String what) =>
        local.downloads[what]!.startsWith('下载失败')
        ? ('重试', () => unawaited(local.download(what)))
        : null;
    final (packDetail, packAction) = switch (st?.system) {
      _ when local.downloads['system'] != null => (
        local.downloads['system']!,
        again('system'),
      ),
      null => ('正在检查', null),
      'supported' => (
        st!.packDetail(code),
        ('下载', () => unawaited(local.download('system'))),
      ),
      'unsupported' => (
        st!.packDetail(code),
        ('去系统设置', () => unawaited(local.openSpeechSettings())),
      ),
      'support_error' ||
      'timeout' ||
      'error' => (st!.packDetail(code), ('重试', () => unawaited(retry()))),
      _ => (st!.packDetail(code), null),
    };
    final from = languageName(pair.source), to = languageName(pair.target);
    final (modelDetail, modelAction) = switch (st) {
      _ when local.downloads['translate'] != null => (
        local.downloads['translate']!,
        again('translate'),
      ),
      null => ('正在检查', null),
      _ when models => ('$from和$to，已下载，存在本 App 里', null),
      LocalStatus(modelsError: final String e) => (
        '检查失败：$e',
        ('重试', () => unawaited(retry())),
      ),
      _ => (
        '需要下载$from和$to，每种约 50 MB',
        ('下载', () => unawaited(local.download('translate'))),
      ),
    };
    return [
      StepCell(
        done: st?.system == 'installed',
        title: '离线语音识别（把$who的${localLanguageName(code)}转成文字）',
        detail: packDetail,
        action: packAction,
      ),
      StepCell(
        done: models,
        title: '离线翻译（翻成$to）',
        detail: modelDetail,
        action: modelAction,
      ),
      StepCell(
        done: _mic,
        title: '麦克风权限',
        detail: _mic ? '已允许' : '系统的识别功能要求本 App 有麦克风权限，通话声音仍由 Shizuku 录音',
        action: _mic ? null : ('允许', widget.phone.requestMic),
      ),
    ];
  }
}

Future<void> _showPstnProbeDialog(BuildContext context, Phone phone) async {
  final messenger = ScaffoldMessenger.maybeOf(context);
  var closed = false;
  unawaited(
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
            SizedBox(width: 14),
            Expanded(child: Text('正在通过 Shizuku 只读检测运营商电话音频能力…')),
          ],
        ),
      ),
    ).whenComplete(() => closed = true),
  );

  String raw;
  try {
    raw = await phone.probePstn().timeout(
      const Duration(seconds: 12),
      onTimeout: () => '{"ok":false,"error":"探针超时（12 秒）"}',
    );
  } catch (e) {
    raw = jsonEncode({'ok': false, 'error': '$e'});
  }
  if (!context.mounted) return;
  if (!closed) {
    Navigator.of(context, rootNavigator: true).pop();
  }

  String summary = '';
  String pretty = raw;
  try {
    final decoded = jsonDecode(raw);
    if (decoded is Map<String, dynamic>) {
      if (decoded['ok'] == true) {
        summary = '${decoded['summary'] ?? ''}';
      } else {
        summary = '检测失败：${decoded['error'] ?? '未知错误'}';
      }
      pretty = const JsonEncoder.withIndent('  ').convert(decoded);
    }
  } catch (_) {
    summary = raw;
  }

  final report = summary.isEmpty ? pretty : '$summary\n\n--- 详细数据 ---\n$pretty';
  await showDialog<void>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: const Text('运营商电话音频能力检测'),
      content: SizedBox(
        width: double.maxFinite,
        child: SingleChildScrollView(
          child: SelectableText(
            report,
            style: const TextStyle(fontSize: 12, height: 1.45, fontFamily: 'monospace'),
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () {
            unawaited(phone.copy(report));
            messenger?.showSnackBar(
              const SnackBar(content: Text('已复制检测报告')),
            );
          },
          child: const Text('复制报告'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(ctx).pop(),
          child: const Text('关闭'),
        ),
      ],
    ),
  );
}

/// Natural "Who has the mic" live control bar: makes AI vs. Human authority
/// immediately obvious with 1-tap takeover/handback and instant speech stop.
class _CallControlBar extends StatelessWidget {
  const _CallControlBar({
    required this.mode,
    required this.onSelect,
    required this.onInterrupt,
    this.usingOmnio = false,
  });

  final CallControlMode mode;
  final ValueChanged<CallControlMode> onSelect;
  final VoidCallback onInterrupt;
  final bool usingOmnio;

  @override
  Widget build(BuildContext context) {
    final c = UiColors.of(context);
    final aiActive = mode == CallControlMode.agentAuto;

    Widget pill({
      required String label,
      required IconData icon,
      required VoidCallback onTap,
      bool primary = false,
      bool danger = false,
    }) {
      final bg = primary ? c.text : c.surfaceSubtle;
      final fg = primary
          ? c.onText
          : danger
          ? c.red
          : c.text;
      return InkWell(
        borderRadius: BorderRadius.circular(UiRadius.pill),
        onTap: onTap,
        child: Container(
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 6),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(UiRadius.pill),
            border: Border.all(
              color: primary ? c.text : c.line,
              width: uiHairline,
            ),
          ),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 14, color: fg),
              const SizedBox(width: 4),
              Text(
                label,
                style: TextStyle(
                  fontSize: UiType.small,
                  fontWeight: primary ? FontWeight.w600 : FontWeight.w500,
                  color: fg,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return Container(
      key: const ValueKey('call-authority-bar'),
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 9),
      decoration: BoxDecoration(
        color: c.group,
        borderRadius: BorderRadius.circular(UiRadius.group),
        border: Border.all(
          color: aiActive ? c.green.withValues(alpha: 0.45) : c.line,
          width: uiHairline,
        ),
      ),
      child: Wrap(
        spacing: UiSpace.xs,
        runSpacing: UiSpace.xs,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(
                aiActive ? Icons.auto_awesome_rounded : Icons.mic_none_rounded,
                size: 14,
                color: c.text,
              ),
              const SizedBox(width: 6),
              Text(
                aiActive
                    ? (usingOmnio ? 'AI 正在替你说（Omnio）' : 'AI 正在替你说')
                    : mode == CallControlMode.humanDirect
                    ? '你正在说原声'
                    : '你在说，自动译成外语',
                style: TextStyle(
                  fontSize: UiType.small,
                  fontWeight: FontWeight.w600,
                  color: c.text,
                ),
              ),
            ],
          ),
          Wrap(
            spacing: UiSpace.xs,
            runSpacing: UiSpace.xs,
            children: [
              if (aiActive) ...[
                pill(
                  label: '我来接管',
                  icon: Icons.record_voice_over_rounded,
                  primary: true,
                  onTap: () => onSelect(CallControlMode.humanTranslated),
                ),
                pill(
                  label: '说原声',
                  icon: Icons.mic_none_rounded,
                  onTap: () => onSelect(CallControlMode.humanDirect),
                ),
              ] else ...[
                pill(
                  label: mode == CallControlMode.humanDirect ? '改用翻译' : '改说原声',
                  icon: mode == CallControlMode.humanDirect
                      ? Icons.translate_rounded
                      : Icons.mic_none_rounded,
                  onTap: () => onSelect(
                    mode == CallControlMode.humanDirect
                        ? CallControlMode.humanTranslated
                        : CallControlMode.humanDirect,
                  ),
                ),
                pill(
                  label: '交给 AI',
                  icon: Icons.auto_awesome_rounded,
                  primary: true,
                  onTap: () => onSelect(CallControlMode.agentAuto),
                ),
              ],
              pill(
                label: '停说',
                icon: Icons.stop_circle_outlined,
                danger: true,
                onTap: onInterrupt,
              ),
            ],
          ),
        ],
      ),
    );
  }
}
