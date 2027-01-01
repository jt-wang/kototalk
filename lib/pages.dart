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
import 'ask_ai_suggestions.dart';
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
import 'provider_store.dart';
import 'record.dart';
import 'settings.dart';
import 'speech_providers.dart';
import 'updater.dart';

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
    this.updater,
  });
  final Phone native;
  final CallSettings settings;
  final Call call;
  final Future<Directory> Function()? cacheDir;
  final McpTransport? mcpTransport;
  final PixelGatewayServer? gatewayServer;
  final AppUpdater? updater;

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
  bool _callPromptDismissed = false;

  /// Active bottom tab: 0 = 开始, 1 = 记录, 2 = 设置.
  int _tab = 0;

  @override
  void initState() {
    super.initState();
    _wasRunning = widget.call.running;
    widget.call.addListener(_onCallChanged);
    _sub = widget.native.events.listen((e) {
      if (e['event'] == 'state') {
        final next = NativeState.fromMap(e);
        setState(() {
          if (!next.hasActiveCall) _callPromptDismissed = false;
          _state = next;
        });
      }
    });
    unawaited(
      widget.native.state().then((s) {
        if (mounted) {
          setState(() {
            if (!s.hasActiveCall) _callPromptDismissed = false;
            _state = s;
          });
        }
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
    super.dispose();
  }

  Future<void> _start() async {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _starting = true;
      _startError = null;
    });
    final why = await widget.call.start();
    if (!mounted) return;
    setState(() {
      _starting = false;
      _startError = why;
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
          updater: widget.updater,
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
          updater: widget.updater,
          onReplayOnboarding: _replayOnboarding,
        );

  void _openAboutUpdates() {
    unawaited(
      _open(
        AboutUpdatesPage(
          settings: widget.settings,
          phone: widget.native,
          updater: widget.updater,
          onReplayOnboarding: _replayOnboarding,
        ),
      ),
    );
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
      widget.updater,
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
          updater: widget.updater,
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
            if (_tab == 1)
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
              height: 64,
              child: Row(
                children: [
                  _NavTab(
                    key: const ValueKey('nav-tab-talk'),
                    icon: Icons.mic_none_rounded,
                    activeIcon: Icons.mic_rounded,
                    label: '开始',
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
                    icon: Icons.settings_outlined,
                    activeIcon: Icons.settings_rounded,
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
                      ? '填写 API Key 后即可开始'
                      : '需配置 Soniox API Key')
                : '当前选择：${speechPresetById(s.speechPreset).label}',
            action: '去设置',
            onTap: () => unawaited(_open(_settingsPage())),
          )
        : localNeedsLang
        ? (
            title: '手机本地需要指定对方语言',
            detail: '离线模型需选定对方语言',
            action: '去选择',
            onTap: () => unawaited(
              _open(TranslationSettingsPage(settings: s, phone: widget.native)),
            ),
          )
        : localMissing.isNotEmpty
        ? (
            title: '手机本地还差${localMissing.join('、')}',
            detail: '在高级的本地模型里补齐',
            action: '去补上',
            onTap: () => unawaited(
              _open(
                AdvancedExperimentsPage(
                  settings: s,
                  phone: widget.native,
                  newChecker: call.newSoundChecker,
                  local: call.local,
                  gatewayServer: widget.gatewayServer,
                ),
              ),
            ),
          )
        : null;

    final optionalPerms = <({String label, VoidCallback onTap})>[
      if (!st.notifications)
        (label: '允许通知', onTap: widget.native.requestNotifications),
      if (!st.overlay)
        (label: '悬浮字幕权限', onTap: widget.native.openOverlaySettings),
    ];

    final updateRelease = widget.updater?.bannerRelease;
    final updateSummary =
        updateRelease?.summaryLineForLocale(Localizations.localeOf(context)) ??
        '';
    final showCallPrompt = st.hasActiveCall && !_callPromptDismissed;
    final orbLabel = _starting ? '正在开始…' : '开始记录';

    void primaryTap() {
      if (_starting) return;
      if (ready) {
        unawaited(_start());
      } else if (blocker != null) {
        blocker.onTap();
      }
    }

    return LayoutBuilder(
      builder: (context, box) => GestureDetector(
        key: const ValueKey('hero-start-canvas'),
        behavior: HitTestBehavior.opaque,
        onTap: primaryTap,
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(
            UiSpace.l,
            UiSpace.m,
            UiSpace.l,
            UiSpace.xl,
          ),
          child: ConstrainedBox(
            constraints: BoxConstraints(
              minHeight: math.max(0, box.maxHeight - UiSpace.m - UiSpace.xl),
            ),
            child: Column(
              key: const ValueKey('hero-start-card'),
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (updateRelease != null)
                      Container(
                        key: const ValueKey('home-update-banner'),
                        margin: const EdgeInsets.only(bottom: UiSpace.m),
                        padding: const EdgeInsets.fromLTRB(14, 11, 8, 11),
                        decoration: BoxDecoration(
                          color: c.group,
                          borderRadius: BorderRadius.circular(UiRadius.group),
                          border: Border.all(color: c.line, width: uiHairline),
                        ),
                        child: Row(
                          children: [
                            Expanded(
                              child: Column(
                                crossAxisAlignment: CrossAxisAlignment.start,
                                children: [
                                  Text(
                                    '发现新版本 v${updateRelease.version}',
                                    style: _text(
                                      context,
                                      UiType.body,
                                      weight: FontWeight.w600,
                                    ),
                                  ),
                                  if (updateSummary.isNotEmpty)
                                    Text(
                                      updateSummary,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: _text(
                                        context,
                                        UiType.small,
                                        muted: true,
                                      ),
                                    ),
                                ],
                              ),
                            ),
                            const SizedBox(width: 8),
                            FilledButton(
                              style: FilledButton.styleFrom(
                                backgroundColor: c.text,
                                foregroundColor: c.onText,
                                minimumSize: const Size(0, 32),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                shape: const StadiumBorder(),
                                elevation: 0,
                              ),
                              onPressed: _openAboutUpdates,
                              child: const Text(
                                '更新',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            IconButton(
                              key: const ValueKey('home-update-banner-dismiss'),
                              tooltip: '关闭',
                              visualDensity: VisualDensity.compact,
                              icon: Icon(
                                Icons.close_rounded,
                                size: 18,
                                color: c.faint,
                              ),
                              onPressed: () =>
                                  unawaited(widget.updater!.dismissBanner()),
                            ),
                          ],
                        ),
                      ),
                    if (showCallPrompt)
                      Container(
                        key: const ValueKey('call-detected-strip'),
                        margin: const EdgeInsets.only(bottom: UiSpace.m),
                        padding: const EdgeInsets.fromLTRB(14, 11, 8, 11),
                        decoration: BoxDecoration(
                          color: c.group,
                          borderRadius: BorderRadius.circular(UiRadius.group),
                          border: Border.all(color: c.line, width: uiHairline),
                        ),
                        child: Row(
                          children: [
                            Icon(
                              Icons.phone_in_talk_outlined,
                              size: 18,
                              color: c.text,
                            ),
                            const SizedBox(width: 10),
                            Expanded(
                              child: Text(
                                st.activeCallApp != null
                                    ? '检测到${st.activeCallApp}通话'
                                    : '检测到通话中',
                                style: _text(
                                  context,
                                  UiType.body,
                                  weight: FontWeight.w600,
                                ),
                              ),
                            ),
                            FilledButton(
                              key: const ValueKey('call-detected-start'),
                              style: FilledButton.styleFrom(
                                backgroundColor: c.text,
                                foregroundColor: c.onText,
                                minimumSize: const Size(0, 32),
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                ),
                                shape: const StadiumBorder(),
                                elevation: 0,
                              ),
                              onPressed: primaryTap,
                              child: const Text(
                                '立刻开始',
                                style: TextStyle(
                                  fontSize: 12.5,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                            IconButton(
                              key: const ValueKey('call-detected-dismiss'),
                              tooltip: '关闭',
                              visualDensity: VisualDensity.compact,
                              icon: Icon(
                                Icons.close_rounded,
                                size: 18,
                                color: c.faint,
                              ),
                              onPressed: () =>
                                  setState(() => _callPromptDismissed = true),
                            ),
                          ],
                        ),
                      ),
                  ],
                ),

                // Centered single primary action orb (entire screen is tappable).
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: UiSpace.xl),
                  child: Center(
                    child: Semantics(
                      button: true,
                      label: orbLabel,
                      child: InkWell(
                        key: const ValueKey('hero-start-button'),
                        borderRadius: BorderRadius.circular(UiRadius.sheet),
                        onTap: _starting ? null : primaryTap,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: UiSpace.l,
                            vertical: UiSpace.s,
                          ),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              Container(
                                width: 136,
                                height: 136,
                                decoration: BoxDecoration(
                                  color: c.text,
                                  shape: BoxShape.circle,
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
                                          Icons.mic_rounded,
                                          size: 44,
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
                ),

                Column(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if ((_startError ?? call.problem) case final why?) ...[
                      Note(
                        _startError ?? '上一通停了：$why',
                        tone: NoteTone.error,
                      ),
                      const SizedBox(height: UiSpace.m),
                    ],
                    if (blocker != null || optionalPerms.isNotEmpty)
                      Container(
                        key: const ValueKey('setup-banner'),
                        padding: const EdgeInsets.all(UiSpace.m),
                        decoration: BoxDecoration(
                          color: c.group,
                          borderRadius: BorderRadius.circular(UiRadius.group),
                          border: Border.all(
                            color: blocker != null
                                ? c.red.withValues(alpha: 0.4)
                                : c.line,
                            width: uiHairline,
                          ),
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            if (blocker != null)
                              InkWell(
                                onTap: blocker.onTap,
                                borderRadius: BorderRadius.circular(
                                  UiRadius.control,
                                ),
                                child: Padding(
                                  padding: const EdgeInsets.symmetric(
                                    vertical: 4,
                                  ),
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
                                          crossAxisAlignment:
                                              CrossAxisAlignment.start,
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
                                padding: const EdgeInsets.symmetric(
                                  vertical: UiSpace.s,
                                ),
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
                                    style: _text(
                                      context,
                                      UiType.small,
                                      muted: true,
                                    ),
                                  ),
                                  for (final p in optionalPerms)
                                    PillChip(label: p.label, onTap: p.onTap),
                                ],
                              ),
                          ],
                        ),
                      ),
                    if (st.workProfile)
                      const GroupFooter('这是工作资料里的 KotoTalk，设置和记录分开保存。'),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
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
            Container(
              width: 52,
              height: 28,
              decoration: BoxDecoration(
                color: active ? c.surfaceSubtle : Colors.transparent,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Icon(active ? activeIcon : icon, size: 20, color: fg),
            ),
            const SizedBox(height: 3),
            Text(
              label,
              style: TextStyle(
                fontSize: UiType.small,
                fontWeight: active ? FontWeight.w600 : FontWeight.w500,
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
                ? '自动检测'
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
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.call, widget.settings]),
    builder: (context, _) => _buildRunning(context),
  );

  Widget _buildRunning(BuildContext context) {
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
        ? st.outputName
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
                          Container(
                            width: 8,
                            height: 8,
                            decoration: BoxDecoration(
                              color: c.red,
                              shape: BoxShape.circle,
                            ),
                          ),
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
                InkWell(
                  key: const ValueKey('live-translate-toggle'),
                  borderRadius: BorderRadius.circular(UiRadius.pill),
                  onTap: () => unawaited(call.setLiveTranslate(!s.translate)),
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 11,
                      vertical: 7,
                    ),
                    decoration: BoxDecoration(
                      color: s.translate ? c.text : c.group,
                      borderRadius: BorderRadius.circular(UiRadius.pill),
                      border: s.translate
                          ? null
                          : Border.all(color: c.line, width: uiHairline),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          Icons.translate_rounded,
                          size: 14,
                          color: s.translate ? c.onText : c.text,
                        ),
                        const SizedBox(width: 5),
                        Text(
                          '翻译',
                          style: TextStyle(
                            fontSize: UiType.small,
                            fontWeight: FontWeight.w600,
                            color: s.translate ? c.onText : c.text,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                if (s.translate || st.pstn) ...[
                  const SizedBox(width: UiSpace.s),
                  IconButton(
                    key: const ValueKey('live-parts-sheet-btn'),
                    tooltip: '通话功能开关',
                    style: IconButton.styleFrom(
                      side: BorderSide(color: c.line, width: uiHairline),
                      minimumSize: const Size(36, 36),
                    ),
                    icon: Icon(Icons.tune_rounded, size: 17, color: c.text),
                    onPressed: () =>
                        unawaited(_showLivePartsSheet(context, s, st.headset)),
                  ),
                ],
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
          if (s.translate)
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
          if (showControlBar)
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
            child: LayoutBuilder(
              builder: (context, box) {
                final liveSummary = call.liveSummary?.current;
                final liveBusy = call.liveSummary?.busy ?? false;
                final findings = agent?.findings ?? const [];
                final coachingQuestions = liveSummary == null
                    ? const <String>[]
                    : <String>[
                        ...liveSummary.suggestedQuestions,
                        ...liveSummary.openQuestions,
                      ];
                final timelineCards = <Widget>[
                  if (coachingQuestions.isNotEmpty)
                    LiveCoachingInlineCard(questions: coachingQuestions),
                  if (liveSummary != null)
                    LiveSummaryInlineCard(
                      summary: liveSummary,
                      busy: liveBusy,
                      findings: findings,
                      onOpenUrl: (url) => unawaited(widget.phone.openUrl(url)),
                      onRefresh: () => unawaited(call.refreshLiveSummary()),
                    )
                  else if (s.agentReady && liveBusy)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: Text(
                        '正在整理实时要点…',
                        style: _text(context, UiType.small, muted: true),
                      ),
                    )
                  else if (!s.agentReady && lines.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 6),
                      child: InkWell(
                        onTap: settingsPage,
                        child: Text(
                          '配置模型后自动整理要点',
                          style: _text(context, UiType.small, muted: true),
                        ),
                      ),
                    ),
                ];
                return Column(
                children: [
                  Expanded(
                    child: lines.isEmpty && timelineCards.isEmpty
                        ? Padding(
                            key: const ValueKey('unified-live-timeline'),
                            padding: const EdgeInsets.all(UiSpace.page),
                            child: Center(
                              child: Text(
                                '正在聆听',
                                textAlign: TextAlign.center,
                                style: _text(context, UiType.body, muted: true),
                              ),
                            ),
                          )
                        : ListView.builder(
                            key: const ValueKey('unified-live-timeline'),
                            reverse: true,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 16,
                              vertical: 4,
                            ),
                            itemCount: timelineCards.length + lines.length,
                            itemBuilder: (context, idx) {
                              if (idx < timelineCards.length) {
                                return timelineCards[idx];
                              }
                              final i = idx - timelineCards.length;
                              return _LineView(
                                lines[i],
                                showWho:
                                    i == lines.length - 1 ||
                                    lines[i + 1].speakerKey !=
                                        lines[i].speakerKey,
                              );
                            },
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
              );
              },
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
                                    : '问 AI 或记一句…',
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

  static String _fmtTime(int ms) {
    final totalSec = (ms ~/ 1000).clamp(0, 863999);
    final m = (totalSec ~/ 60).toString().padLeft(2, '0');
    final s = (totalSec % 60).toString().padLeft(2, '0');
    return '$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    final l = line;
    final me = l.who == Who.me;
    final c = context.colors;
    final isPrimarySpeaker =
        l.speaker.isEmpty ? me : (l.speaker == '1' || l.speaker == '0');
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

    final body = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (l.text.isNotEmpty)
          Text(
            l.text,
            style: (!me && l.done && l.translation.isEmpty && l.note == null) ||
                    l.translation.isEmpty
                ? _text(context, UiType.item, muted: !l.done && !me)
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
    );

    return Padding(
      padding: EdgeInsets.fromLTRB(2, showWho ? 18 : 4, 2, 2),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (showWho)
            Padding(
              padding: const EdgeInsets.only(bottom: 4),
              child: Row(
                children: [
                  Text(
                    l.speakerLabel,
                    style: _text(
                      context,
                      UiType.small,
                      muted: !isPrimarySpeaker,
                      weight: FontWeight.w600,
                    ),
                  ),
                  if (l.speaker.isEmpty && !me && l.language.isNotEmpty) ...[
                    const SizedBox(width: 6),
                    Text(
                      languageName(l.language),
                      style: _text(context, UiType.small, muted: true),
                    ),
                  ],
                  const Spacer(),
                  if (l.atMs >= 0)
                    Text(
                      _fmtTime(l.atMs),
                      style: _text(context, UiType.small, muted: true).copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                      ),
                    ),
                ],
              ),
            ),
          if (l.toAgent)
            Container(
              key: ValueKey('agent-note-card-${l.key}'),
              padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
              decoration: BoxDecoration(
                color: c.group,
                borderRadius: BorderRadius.circular(UiRadius.group),
                border: Border.all(color: c.line, width: uiHairline),
              ),
              child: body,
            )
          else
            body,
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
class _VoxtSectionCard extends StatelessWidget {
  const _VoxtSectionCard({this.title, required this.children});

  final String? title;
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      decoration: BoxDecoration(
        color: c.group,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.line, width: uiHairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          if (title != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 12, 16, 2),
              child: Text(
                title!,
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: c.muted,
                ),
              ),
            ),
          for (var i = 0; i < children.length; i++) ...[
            if (i > 0)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 16),
                child: Divider(
                  height: uiHairline,
                  thickness: uiHairline,
                  color: c.line,
                ),
              ),
            children[i],
          ],
        ],
      ),
    );
  }
}

/// Settings organized into 3 calm Voxt iOS cards (10 rows total) with
/// progressive disclosure into dedicated drill-down pages.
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
    this.updater,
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
  final AppUpdater? updater;
  final bool embedded;
  final VoidCallback? onReplayOnboarding;

  @override
  Widget build(BuildContext context) {
    final content = ListenableBuilder(
      listenable: Listenable.merge([
        settings,
        settings.providerStore,
        memory,
        monitor,
        gatewayServer,
        updater,
      ]),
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
    final snap = s.providerStore.snapshot;
    final providerCount = snap.providerCount;
    final speechValue = snap.activeSpeechLabel;
    final aiValue = snap.activeLanguageLabel;
    final captureValue = switch (s.captureMode) {
      CaptureMode.mic => '开会和面对面',
      CaptureMode.playback => '手机播放的声音',
      CaptureMode.accessibilityMic => '外放通话',
      CaptureMode.shizuku => '耳机通话',
    };
    final lockOn = s.lockScreenShowContent || s.lockScreenCompanion;
    final updateValue = updater?.available != null ? '有新版本' : '已是最新';

    return ListView(
      padding: _page,
      children: [
        const SizedBox(height: UiSpace.xs),
        _VoxtSectionCard(
          title: '通用',
          children: [
            Cell(
              key: const ValueKey('settings-capture-mode'),
              title: '收音场景',
              value: captureValue,
              chevron: true,
              onTap: () async {
                final v = await pickOption<CaptureMode>(
                  context,
                  title: '收音场景',
                  choices: const [
                    Choice(
                      CaptureMode.mic,
                      '开会和面对面',
                      detail: '使用手机麦克风直录',
                    ),
                    Choice(
                      CaptureMode.playback,
                      '手机播放的声音',
                      detail: '同时录制麦克风和系统音频',
                    ),
                    Choice(
                      CaptureMode.accessibilityMic,
                      '外放通话',
                      detail: '需开启无障碍并发服务',
                    ),
                    Choice(
                      CaptureMode.shizuku,
                      '耳机通话',
                      detail: '通过 Shizuku 双向收听',
                    ),
                  ],
                  selected: s.captureMode,
                );
                if (v != null) await s.setCaptureMode(v);
              },
            ),
            Cell(
              key: const ValueKey('settings-translation'),
              title: '语言和翻译',
              value: languageName(s.myLanguage),
              chevron: true,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => TranslationSettingsPage(
                    settings: s,
                    phone: phone,
                    inCall: inCall,
                    monitor: monitor,
                  ),
                ),
              ),
            ),
            Cell(
              key: const ValueKey('settings-caption-bar'),
              title: '悬浮字幕',
              value: s.showCaptions ? '已开启' : '已关闭',
              chevron: true,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => CaptionBarSettingsPage(
                    settings: s,
                    phone: phone,
                    inCall: inCall,
                  ),
                ),
              ),
            ),
            Cell(
              key: const ValueKey('settings-lock-screen-view'),
              title: '锁屏实时查看',
              switchValue: lockOn,
              onSwitch: (v) async {
                await s.setLockScreenViewEnabled(v);
                await phone.setLockScreenView(v);
              },
            ),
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
        const SizedBox(height: 12),
        _VoxtSectionCard(
          title: '模型',
          children: [
            Cell(
              key: const ValueKey('settings-providers'),
              title: '提供方',
              value: providerCount == 0 ? '未配置' : '$providerCount 个已配置',
              chevron: true,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => ProvidersHubPage(
                    settings: s,
                    phone: phone,
                    oauthClient: oauthClient,
                  ),
                ),
              ),
            ),
            Cell(
              key: const ValueKey('settings-speech-provider'),
              title: '识别模型',
              value: speechValue,
              chevron: true,
              onTap: () => unawaited(
                snap.configuredSpeechIds.isEmpty
                    ? Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                          builder: (_) => SpeechSettingsPage(settings: s),
                        ),
                      )
                    : showActiveSpeechPickerSheet(
                        context,
                        settings: s,
                        onManageProviders: () => Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => ProvidersHubPage(
                              settings: s,
                              phone: phone,
                              oauthClient: oauthClient,
                            ),
                          ),
                        ),
                      ),
              ),
            ),
            Cell(
              key: const ValueKey('settings-llm-provider'),
              title: '语言模型',
              value: aiValue,
              chevron: true,
              onTap: () => unawaited(
                snap.configuredLlmIds.isEmpty
                    ? Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                          builder: (_) => AiSettingsPage(
                            settings: s,
                            phone: phone,
                            oauthClient: oauthClient,
                          ),
                        ),
                      )
                    : showActiveLanguagePickerSheet(
                        context,
                        settings: s,
                        onManageProviders: () => Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => ProvidersHubPage(
                              settings: s,
                              phone: phone,
                              oauthClient: oauthClient,
                            ),
                          ),
                        ),
                      ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 12),
        _VoxtSectionCard(
          title: '数据',
          children: [
            if (m != null)
              Cell(
                key: const ValueKey('settings-memory'),
                title: '个人记忆',
                value: !m.on
                    ? '已关闭'
                    : m.items.isEmpty
                    ? '空'
                    : '${m.items.length} 条',
                chevron: true,
                onTap: () => Navigator.push(
                  context,
                  MaterialPageRoute<void>(
                    builder: (_) => MemoryPage(memory: m, settings: s),
                  ),
                ),
              )
            else
              const Cell(
                key: ValueKey('settings-memory'),
                title: '个人记忆',
                value: '空',
                chevron: true,
              ),
            Cell(
              key: const ValueKey('settings-mcp'),
              title: '外部连接',
              value: s.mcpServers.isEmpty ? '未配置' : '${s.mcpServers.length} 个',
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
        const SizedBox(height: 12),
        _VoxtSectionCard(
          title: '关于',
          children: [
            Cell(
              key: const ValueKey('settings-about-updates'),
              title: '检查更新',
              value: updateValue,
              chevron: true,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => AboutUpdatesPage(
                    settings: s,
                    phone: phone,
                    updater: updater,
                    onReplayOnboarding: onReplayOnboarding,
                  ),
                ),
              ),
            ),
            Cell(
              key: const ValueKey('settings-diagnostics'),
              title: '诊断日志',
              chevron: true,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => DiagnosticsPage(settings: s, phone: phone),
                ),
              ),
            ),
            Cell(
              key: const ValueKey('settings-licenses'),
              title: '开源许可',
              chevron: true,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => const OpenSourceLicensesPage(),
                ),
              ),
            ),
            Cell(
              key: const ValueKey('settings-developer-options'),
              title: '开发者选项',
              chevron: true,
              onTap: () => Navigator.push(
                context,
                MaterialPageRoute<void>(
                  builder: (_) => AdvancedExperimentsPage(
                    settings: s,
                    phone: phone,
                    inCall: inCall,
                    newChecker: newChecker,
                    gatewayServer: gatewayServer,
                    local: local,
                  ),
                ),
              ),
            ),
            Cell(
              key: const ValueKey('settings-version'),
              title: '版本',
              value: 'v$appSemver',
              onTap: () async {
                await phone.copy('KotoTalk v$appSemver ($appGitCommit)');
                if (context.mounted) {
                  ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('已复制版本号')),
                  );
                }
              },
            ),
          ],
        ),
      ],
    );
  }
}

/// Dedicated floating caption bar settings subpage (`Settings -> 悬浮字幕`).
class CaptionBarSettingsPage extends StatelessWidget {
  const CaptionBarSettingsPage({
    super.key,
    required this.settings,
    required this.phone,
    this.inCall = false,
  });

  final CallSettings settings;
  final Phone phone;
  final bool inCall;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('悬浮字幕')),
      body: ListenableBuilder(
        listenable: settings,
        builder: (context, _) => ListView(
          padding: _page,
          children: [
            const SizedBox(height: UiSpace.xs),
            Group(
              children: [
                Cell(
                  title: '显示悬浮字幕',
                  switchValue: settings.showCaptions,
                  onSwitch: settings.setShowCaptions,
                ),
              ],
            ),
            const SizedBox(height: 12),
            _BarGroup(settings: settings, phone: phone, inCall: inCall),
          ],
        ),
      ),
    );
  }
}

/// Voxt iOS-aligned neutral peer hub listing ONLY configured provider accounts.
class ProvidersHubPage extends StatefulWidget {
  const ProvidersHubPage({
    super.key,
    required this.settings,
    required this.phone,
    this.oauthClient,
  });

  final CallSettings settings;
  final Phone phone;
  final ChatGptOAuthClient? oauthClient;

  @override
  State<ProvidersHubPage> createState() => _ProvidersHubPageState();
}

class _ProvidersHubPageState extends State<ProvidersHubPage> {
  final _searchCtrl = TextEditingController();

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  Future<void> _addProvider() async {
    final choice = await pickOption<String>(
      context,
      title: '添加提供方账号',
      choices: const [
        Choice('chatgpt', '登录 ChatGPT 账号', detail: '用于总结、实时提问和跟进'),
        Choice('speech', '添加语音识别提供方', detail: '选择云端或自定义识别地址'),
        Choice('llm', '添加语言模型提供方', detail: '配置 API Key 或自定义接口'),
      ],
    );
    if (choice == null || !mounted) return;
    if (choice == 'chatgpt') {
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => AiSettingsPage(
            settings: widget.settings,
            phone: widget.phone,
            oauthClient: widget.oauthClient,
          ),
        ),
      );
    } else if (choice == 'speech') {
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => SpeechSettingsPage(settings: widget.settings),
        ),
      );
    } else {
      await Navigator.push(
        context,
        MaterialPageRoute<void>(
          builder: (_) => AiSettingsPage(
            settings: widget.settings,
            phone: widget.phone,
            oauthClient: widget.oauthClient,
          ),
        ),
      );
    }
  }

  Future<void> _removeProvider(ProviderAccountEntry entry) async {
    final ok = await confirmAction(
      context,
      title: '移除 ${entry.title}？',
      body: entry.isShared
          ? '会清除该提供方的语音识别和语言模型凭证。'
          : '会清除该提供方在本机保存的凭证。',
      action: '移除',
      destructive: true,
    );
    if (!ok) return;
    await widget.settings.providerStore.dispatch(
      RemoveProviderAccountAction(
        accountId: entry.id,
        speechPresetId: entry.speechPresetId,
        llmPresetId: entry.llmPresetId,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(title: const Text('提供方')),
      body: ListenableBuilder(
        listenable: widget.settings.providerStore,
        builder: (context, _) {
          final s = widget.settings;
          final snap = s.providerStore.snapshot;
          final query = _searchCtrl.text.trim().toLowerCase();
          final entries = snap.accounts;

          final filtered = query.isEmpty
              ? entries
              : [
                  for (final e in entries)
                    if (e.title.toLowerCase().contains(query) ||
                        e.subtitle.toLowerCase().contains(query) ||
                        e.id.toLowerCase().contains(query))
                      e,
                ];

          return ListView(
            padding: _page,
            children: [
              const SizedBox(height: UiSpace.xs),
              TextField(
                key: const ValueKey('providers-search'),
                controller: _searchCtrl,
                onChanged: (_) => setState(() {}),
                decoration: InputDecoration(
                  hintText: '搜索已添加的账号…',
                  prefixIcon: Icon(Icons.search_rounded, size: 18, color: c.muted),
                  filled: true,
                  fillColor: c.surfaceSubtle,
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  enabledBorder: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                ),
              ),
              const SizedBox(height: 12),
              if (filtered.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 28, horizontal: 8),
                  child: Text(
                    query.isEmpty ? '还没有配置提供方' : '没有匹配的账号',
                    textAlign: TextAlign.center,
                    style: _text(context, UiType.body, muted: true),
                  ),
                )
              else
                _VoxtSectionCard(
                  title: '已配置（${filtered.length}）',
                  children: [
                    for (final e in filtered)
                      Cell(
                        key: ValueKey('provider-row-${e.id}'),
                        leading: BrandIcon(
                          id: e.iconId,
                          fallbackGlyph: e.title,
                          size: 28,
                          radius: 7,
                        ),
                        title: e.title,
                        detail: e.subtitle,
                        trailing: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Text(
                              e.countLabel,
                              style: TextStyle(
                                fontSize: UiType.small,
                                color: c.muted,
                              ),
                            ),
                            const SizedBox(width: 2),
                            IconButton(
                              key: ValueKey('provider-remove-${e.id}'),
                              tooltip: '移除',
                              icon: Icon(
                                Icons.delete_outline_rounded,
                                size: 18,
                                color: c.muted,
                              ),
                              visualDensity: VisualDensity.compact,
                              padding: const EdgeInsets.all(6),
                              constraints: const BoxConstraints(
                                minWidth: 32,
                                minHeight: 32,
                              ),
                              onPressed: () => unawaited(_removeProvider(e)),
                            ),
                            Icon(
                              Icons.chevron_right_rounded,
                              size: 17,
                              color: c.faint,
                            ),
                          ],
                        ),
                        onTap: () => Navigator.push(
                          context,
                          MaterialPageRoute<void>(
                            builder: (_) => e.speechPresetId != null
                                ? SpeechSettingsPage(settings: s)
                                : AiSettingsPage(
                                    settings: s,
                                    phone: widget.phone,
                                    oauthClient: widget.oauthClient,
                                  ),
                          ),
                        ),
                      ),
                  ],
                ),
              const SizedBox(height: 16),
              Button(
                '+ 添加提供方账号',
                key: const ValueKey('providers-add-btn'),
                accent: true,
                expand: true,
                onPressed: () => unawaited(_addProvider()),
              ),
              const GroupFooter('未添加的渠道不会出现在模型选择器里；保存一次 API Key 可同时用于语音识别和语言模型。'),
            ],
          );
        },
      ),
    );
  }
}

/// Bottom sheet listing ONLY configured speech providers and models.
Future<void> showActiveSpeechPickerSheet(
  BuildContext context, {
  required CallSettings settings,
  required VoidCallback onManageProviders,
}) async {
  final searchCtrl = TextEditingController();
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => ListenableBuilder(
      listenable: settings.providerStore,
      builder: (ctx, _) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final c = ctx.colors;
          final snap = settings.providerStore.snapshot;
          final query = searchCtrl.text.trim().toLowerCase();
          final providers = [
            for (final id in snap.configuredSpeechIds) speechPresetById(id),
          ];
        return SafeArea(
          child: Padding(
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
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '选择识别模型',
                        style: TextStyle(
                          fontSize: UiType.item,
                          fontWeight: FontWeight.w700,
                          color: c.text,
                        ),
                      ),
                    ),
                    Link(
                      '管理提供方',
                      onPressed: () {
                        Navigator.pop(ctx);
                        onManageProviders();
                      },
                    ),
                  ],
                ),
                const SizedBox(height: UiSpace.s),
                TextField(
                  controller: searchCtrl,
                  onChanged: (_) => setSheetState(() {}),
                  decoration: InputDecoration(
                    hintText: '搜索模型…',
                    prefixIcon: Icon(Icons.search_rounded, size: 18, color: c.muted),
                    filled: true,
                    fillColor: c.surfaceSubtle,
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: UiSpace.m),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 380),
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final p in providers) ...[
                        Builder(
                          builder: (_) {
                            final models = (p.models.isEmpty && p.defaultModel.isNotEmpty)
                                ? [p.defaultModel]
                                : p.models;
                            final filtered = query.isEmpty
                                ? models
                                : [
                                    for (final m in models)
                                      if (m.toLowerCase().contains(query) ||
                                          p.label.toLowerCase().contains(query))
                                        m,
                                  ];
                            if (filtered.isEmpty) return const SizedBox.shrink();
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                GroupLabel('${p.label}（${filtered.length}）'),
                                Group(
                                  children: [
                                    for (final modelId in filtered)
                                      Cell(
                                        leading: BrandIcon(
                                          id: p.id,
                                          fallbackGlyph: p.label,
                                          size: 22,
                                          radius: 5,
                                        ),
                                        title: modelId,
                                        trailing: snap.activeSpeechPresetId == p.id &&
                                                snap.activeSpeechModel == modelId
                                            ? Icon(Icons.check_rounded, size: 18, color: c.text)
                                            : null,
                                        onTap: () async {
                                          await settings.providerStore.dispatch(
                                            SelectSpeechModelAction(
                                              presetId: p.id,
                                              baseUrl: p.httpEndpoint,
                                              modelId: modelId,
                                            ),
                                          );
                                          if (ctx.mounted) Navigator.pop(ctx);
                                        },
                                      ),
                                  ],
                                ),
                              ],
                            );
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
        },
      ),
    ),
  );
  searchCtrl.dispose();
}

/// Bottom sheet listing ONLY configured language model providers and models.
Future<void> showActiveLanguagePickerSheet(
  BuildContext context, {
  required CallSettings settings,
  required VoidCallback onManageProviders,
}) async {
  final searchCtrl = TextEditingController();
  await showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    builder: (ctx) => ListenableBuilder(
      listenable: settings.providerStore,
      builder: (ctx, _) => StatefulBuilder(
        builder: (ctx, setSheetState) {
          final c = ctx.colors;
          final snap = settings.providerStore.snapshot;
          final query = searchCtrl.text.trim().toLowerCase();
          final providers = <LlmPreset>[
            for (final id in snap.configuredLlmIds)
              if (id == chatgptPresetId)
                (
                  id: chatgptPresetId,
                  label: 'ChatGPT 账号',
                  baseUrl: '',
                  model: snap.activeLlmModel,
                  detail: '使用 ChatGPT 订阅额度',
                  extra: const <String, Object?>{},
                )
              else
                ?llmPresetById(id),
          ];
        return SafeArea(
          child: Padding(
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
                Row(
                  children: [
                    Expanded(
                      child: Text(
                        '选择语言模型',
                        style: TextStyle(
                          fontSize: UiType.item,
                          fontWeight: FontWeight.w700,
                          color: c.text,
                        ),
                      ),
                    ),
                    Link(
                      '管理提供方',
                      onPressed: () {
                        Navigator.pop(ctx);
                        onManageProviders();
                      },
                    ),
                  ],
                ),
                const SizedBox(height: UiSpace.s),
                TextField(
                  controller: searchCtrl,
                  onChanged: (_) => setSheetState(() {}),
                  decoration: InputDecoration(
                    hintText: '搜索模型…',
                    prefixIcon: Icon(Icons.search_rounded, size: 18, color: c.muted),
                    filled: true,
                    fillColor: c.surfaceSubtle,
                    isDense: true,
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(12),
                      borderSide: BorderSide.none,
                    ),
                  ),
                ),
                const SizedBox(height: UiSpace.m),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxHeight: 380),
                  child: ListView(
                    shrinkWrap: true,
                    children: [
                      for (final p in providers) ...[
                        Builder(
                          builder: (_) {
                            final models = p.id == chatgptPresetId
                                ? [for (final cm in chatGptModels) cm.id]
                                : (llmMetaFor(p.id).models.isEmpty
                                      ? [settings.llmModel.isEmpty ? p.model : settings.llmModel]
                                      : llmMetaFor(p.id).models);
                            final filtered = query.isEmpty
                                ? models
                                : [
                                    for (final m in models)
                                      if (m.toLowerCase().contains(query) ||
                                          p.label.toLowerCase().contains(query))
                                        m,
                                  ];
                            if (filtered.isEmpty) return const SizedBox.shrink();
                            return Column(
                              crossAxisAlignment: CrossAxisAlignment.stretch,
                              children: [
                                GroupLabel('${p.label}（${filtered.length}）'),
                                Group(
                                  children: [
                                    for (final modelId in filtered)
                                      Cell(
                                        leading: BrandIcon(
                                          id: p.id,
                                          fallbackGlyph: p.label,
                                          size: 22,
                                          radius: 5,
                                        ),
                                        title: modelId,
                                        trailing: (p.id == chatgptPresetId
                                                ? snap.usingChatGpt &&
                                                      snap.activeLlmModel == modelId
                                                : !snap.usingChatGpt &&
                                                      snap.activeLlmPresetId == p.id &&
                                                      snap.activeLlmModel == modelId)
                                            ? Icon(Icons.check_rounded, size: 18, color: c.text)
                                            : null,
                                        onTap: () async {
                                          await settings.providerStore.dispatch(
                                            SelectLanguageModelAction(
                                              presetId: p.id,
                                              baseUrl: p.baseUrl.isEmpty
                                                  ? null
                                                  : p.baseUrl,
                                              modelId: modelId,
                                            ),
                                          );
                                          if (ctx.mounted) Navigator.pop(ctx);
                                        },
                                      ),
                                  ],
                                ),
                              ],
                            );
                          },
                        ),
                      ],
                    ],
                  ),
                ),
              ],
            ),
          ),
        );
        },
      ),
    ),
  );
  searchCtrl.dispose();
}

/// Dedicated voice recognition provider subpage: saving a non-empty key
/// automatically enables cloud consent; URL/model stay tucked under 高级配置.
class SpeechSettingsPage extends StatefulWidget {
  const SpeechSettingsPage({super.key, required this.settings});

  final CallSettings settings;

  @override
  State<SpeechSettingsPage> createState() => _SpeechSettingsPageState();
}

class _SpeechSettingsPageState extends State<SpeechSettingsPage> {
  late final TextEditingController _keyCtrl = TextEditingController(
    text: widget.settings.effectiveSpeechKey,
  );
  bool _obscure = true;
  bool _testing = false;
  String? _testResult;
  bool _advancedOpen = false;

  @override
  void dispose() {
    _keyCtrl.dispose();
    super.dispose();
  }

  Future<void> _saveKey() async {
    final s = widget.settings;
    final p = speechPresetById(s.speechPreset);
    final v = _keyCtrl.text.trim();
    await s.providerStore.dispatch(
      SaveSpeechProviderAction(presetId: p.id, key: v),
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已保存')),
      );
    }
  }

  Future<void> _runTest() async {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _testing = true;
      _testResult = null;
    });
    final p = speechPresetById(widget.settings.speechPreset);
    final res = await testSpeechProvider(
      preset: p,
      apiKey: _keyCtrl.text.trim(),
    );
    if (!mounted) return;
    setState(() {
      _testing = false;
      _testResult = res.message;
    });
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(title: const Text('语音识别')),
      body: ListenableBuilder(
        listenable: widget.settings,
        builder: (context, _) {
          final s = widget.settings;
          final p = speechPresetById(s.speechPreset);
          return ListView(
            padding: _page,
            children: [
              const SizedBox(height: UiSpace.xs),
              _VoxtSectionCard(
                title: '识别渠道',
                children: [
                  Cell(
                    leading: BrandIcon(
                      id: s.speechPreset,
                      fallbackGlyph: p.label,
                      size: 24,
                      radius: 6,
                    ),
                    title: '当前渠道',
                    value: p.label,
                    chevron: true,
                    onTap: () async {
                      final v = await pickOption<String>(
                        context,
                        title: '语音识别',
                        choices: [
                          for (final item in speechPresets)
                            Choice(item.id, item.label, detail: item.detail),
                        ],
                        selected: s.speechPreset,
                      );
                      if (v == null) return;
                      final next = speechPresetById(v);
                      await s.providerStore.dispatch(
                        SaveSpeechProviderAction(
                          presetId: next.id,
                          baseUrl: next.httpEndpoint,
                          model: next.defaultModel,
                          grantConsentIfReady: false,
                        ),
                      );
                      if (mounted) {
                        _keyCtrl.text = s.effectiveSpeechKey;
                        setState(() => _testResult = null);
                      }
                    },
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(16, 12, 16, 14),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        TextField(
                          key: const ValueKey('speech-api-key-field'),
                          controller: _keyCtrl,
                          obscureText: _obscure,
                          style: TextStyle(fontSize: 14, color: c.text),
                          decoration: InputDecoration(
                            hintText: p.keyOptional
                                ? '可选：粘贴 API Key'
                                : '粘贴 API Key',
                            filled: true,
                            fillColor: c.surfaceSubtle,
                            contentPadding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 10,
                            ),
                            suffixIcon: IconButton(
                              icon: Icon(
                                _obscure
                                    ? Icons.visibility_outlined
                                    : Icons.visibility_off_outlined,
                                size: 18,
                                color: c.muted,
                              ),
                              onPressed: () =>
                                  setState(() => _obscure = !_obscure),
                            ),
                            border: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: BorderSide.none,
                            ),
                            enabledBorder: OutlineInputBorder(
                              borderRadius: BorderRadius.circular(12),
                              borderSide: BorderSide.none,
                            ),
                          ),
                        ),
                        const SizedBox(height: 10),
                        Row(
                          children: [
                            FilledButton(
                              key: const ValueKey('speech-api-key-save'),
                              style: FilledButton.styleFrom(
                                backgroundColor: c.text,
                                foregroundColor: c.onText,
                                minimumSize: const Size(0, 34),
                                shape: const StadiumBorder(),
                                elevation: 0,
                              ),
                              onPressed: () => unawaited(_saveKey()),
                              child: const Text('保存'),
                            ),
                            const SizedBox(width: 8),
                            OutlinedButton(
                              style: OutlinedButton.styleFrom(
                                foregroundColor: c.text,
                                side: BorderSide(color: c.line, width: 1),
                                minimumSize: const Size(0, 34),
                                shape: const StadiumBorder(),
                              ),
                              onPressed: _testing
                                  ? null
                                  : () => unawaited(_runTest()),
                              child: Text(_testing ? '测试中…' : '测试连接'),
                            ),
                            if (_testResult != null) ...[
                              const SizedBox(width: 10),
                              Expanded(
                                child: Text(
                                  _testResult!,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: _text(context, UiType.small, muted: true),
                                ),
                              ),
                            ],
                          ],
                        ),
                      ],
                    ),
                  ),
                ],
              ),
              const GroupFooter('填好 Key 自动启用，录音仅发往所选渠道。'),
              const SizedBox(height: 12),
              _VoxtSectionCard(
                children: [
                  Cell(
                    key: const ValueKey('speech-advanced-toggle'),
                    title: '高级配置',
                    value: _advancedOpen ? '收起' : '地址、模型',
                    chevron: true,
                    onTap: () => setState(() => _advancedOpen = !_advancedOpen),
                  ),
                  if (_advancedOpen) ...[
                    Cell(
                      key: const ValueKey('settings-speech-endpoint'),
                      title: '服务地址',
                      value: s.speechBaseUrl.trim().isEmpty
                          ? (p.httpEndpoint.isEmpty ? '未填' : '默认')
                          : s.speechBaseUrl.trim(),
                      chevron: true,
                      onTap: () async {
                        final v = await editText(
                          context,
                          title: '${p.label} 服务地址',
                          initial: s.speechBaseUrl.trim().isEmpty
                              ? p.httpEndpoint
                              : s.speechBaseUrl.trim(),
                          hint: 'https://.../v1/audio/transcriptions',
                        );
                        if (v != null) {
                          await s.providerStore.dispatch(
                            SaveSpeechProviderAction(
                              presetId: p.id,
                              baseUrl: v,
                              grantConsentIfReady: false,
                            ),
                          );
                        }
                      },
                    ),
                    Cell(
                      key: const ValueKey('settings-speech-model'),
                      title: '识别模型',
                      value: s.speechModel.trim().isEmpty
                          ? '默认'
                          : s.speechModel.trim(),
                      chevron: true,
                      onTap: () async {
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
                          await s.providerStore.dispatch(
                            SaveSpeechProviderAction(
                              presetId: p.id,
                              model: v,
                              grantConsentIfReady: false,
                            ),
                          );
                        }
                      },
                    ),
                  ],
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Dedicated AI assistant provider subpage.
class AiSettingsPage extends StatefulWidget {
  const AiSettingsPage({
    super.key,
    required this.settings,
    required this.phone,
    this.oauthClient,
  });

  final CallSettings settings;
  final Phone phone;
  final ChatGptOAuthClient? oauthClient;

  @override
  State<AiSettingsPage> createState() => _AiSettingsPageState();
}

class _AiSettingsPageState extends State<AiSettingsPage> {
  late final TextEditingController _keyCtrl = TextEditingController(
    text: widget.settings.llmKeyFor(widget.settings.llmPreset),
  );
  bool _obscure = true;

  @override
  void dispose() {
    _keyCtrl.dispose();
    super.dispose();
  }

  Future<void> _saveKey() async {
    final s = widget.settings;
    final v = _keyCtrl.text.trim();
    await s.providerStore.dispatch(
      SaveLanguageProviderAction(
        presetId: s.llmPreset,
        baseUrl: s.llmBaseUrl,
        model: s.llmModel,
        key: v,
      ),
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('已保存')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(title: const Text('AI 助手')),
      body: ListenableBuilder(
        listenable: widget.settings,
        builder: (context, _) {
          final s = widget.settings;
          final preset = llmPresets.where((p) => p.id == s.llmPreset).firstOrNull;
          return ListView(
            padding: _page,
            children: [
              const SizedBox(height: UiSpace.xs),
              _VoxtSectionCard(
                title: '对话模型',
                children: [
                  Cell(
                    leading: BrandIcon(
                      id: s.usingChatGpt ? 'openai' : s.llmPreset,
                      fallbackGlyph: s.usingChatGpt
                          ? 'AI'
                          : (preset?.label ?? 'API'),
                      size: 24,
                      radius: 6,
                    ),
                    title: '当前模型',
                    value: s.usingChatGpt
                        ? 'ChatGPT'
                        : (preset?.label ?? '自定义 API'),
                    chevron: true,
                    onTap: () async {
                      final v = await pickOption<String>(
                        context,
                        title: 'AI 助手',
                        choices: [
                          const Choice(
                            chatgptPresetId,
                            'Sign in with ChatGPT',
                            detail: '使用 ChatGPT 订阅额度',
                          ),
                          for (final p in llmPresets)
                            if (p.id != 'custom')
                              Choice(p.id, p.label, detail: p.detail),
                          const Choice(
                            'custom',
                            '自定义 OpenAI 兼容接口',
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
                      final next = v == 'custom'
                          ? null
                          : llmPresets.where((p) => p.id == v).firstOrNull;
                      if (next != null) {
                        await s.providerStore.dispatch(
                          SaveLanguageProviderAction(
                            presetId: next.id,
                            baseUrl: next.baseUrl,
                            model: next.model,
                            key: s.llmKeyFor(next.id),
                            grantConsentIfReady: false,
                          ),
                        );
                      } else {
                        await s.providerStore.dispatch(
                          SaveLanguageProviderAction(
                            presetId: 'custom',
                            baseUrl: s.llmBaseUrl,
                            model: s.llmModel,
                            key: s.llmKeyFor('custom'),
                            grantConsentIfReady: false,
                          ),
                        );
                      }
                      if (mounted) _keyCtrl.text = s.llmKeyFor(s.llmPreset);
                    },
                  ),
                  if (s.usingChatGpt) ...[
                    Cell(
                      key: const ValueKey('settings-chatgpt-login'),
                      title: 'ChatGPT 账号',
                      value: s.chatGptSignedIn ? '已登录' : '未登录',
                      chevron: true,
                      onTap: () async {
                        if (s.chatGptSignedIn) {
                          final logout = await confirmAction(
                            context,
                            title: '退出 ChatGPT 账号？',
                            body: '会删除本机保存的登录凭证。',
                            action: '退出登录',
                            destructive: true,
                          );
                          if (logout) {
                            await s.providerStore.dispatch(
                              const SetChatGptTokensAction(null),
                            );
                          }
                        } else {
                          final ok = await showChatGptLoginSheet(
                            context,
                            settings: s,
                            phone: widget.phone,
                            oauthClient: widget.oauthClient,
                          );
                          if (ok) await s.setLlmConsent(true);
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
                            for (final cm in chatGptModels)
                              Choice(cm.id, cm.label, detail: cm.detail),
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
                            await s.providerStore.dispatch(
                              SaveLanguageProviderAction(
                                presetId: s.llmPreset,
                                baseUrl: v,
                                model: s.llmModel,
                                key: s.llmKeyFor(s.llmPreset),
                                grantConsentIfReady: false,
                              ),
                            );
                          }
                        },
                      ),
                    Cell(
                      key: const ValueKey('settings-llm-model'),
                      title: '模型',
                      value: s.llmModel,
                      chevron: true,
                      onTap: () async {
                        final v = await editText(
                          context,
                          title: '模型名',
                          initial: s.llmModel,
                          hint: '填写支持的模型名',
                        );
                        if (v != null && v.trim().isNotEmpty) {
                          await s.providerStore.dispatch(
                            SaveLanguageProviderAction(
                              presetId: s.llmPreset,
                              baseUrl: s.llmBaseUrl,
                              model: v,
                              key: s.llmKeyFor(s.llmPreset),
                              grantConsentIfReady: false,
                            ),
                          );
                        }
                      },
                    ),
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 10, 16, 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.stretch,
                        children: [
                          TextField(
                            key: const ValueKey('ai-api-key-field'),
                            controller: _keyCtrl,
                            obscureText: _obscure,
                            style: TextStyle(fontSize: 14, color: c.text),
                            decoration: InputDecoration(
                              hintText: '粘贴 API Key',
                              filled: true,
                              fillColor: c.surfaceSubtle,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 10,
                              ),
                              suffixIcon: IconButton(
                                icon: Icon(
                                  _obscure
                                      ? Icons.visibility_outlined
                                      : Icons.visibility_off_outlined,
                                  size: 18,
                                  color: c.muted,
                                ),
                                onPressed: () =>
                                    setState(() => _obscure = !_obscure),
                              ),
                              border: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: BorderSide.none,
                              ),
                              enabledBorder: OutlineInputBorder(
                                borderRadius: BorderRadius.circular(12),
                                borderSide: BorderSide.none,
                              ),
                            ),
                          ),
                          const SizedBox(height: 10),
                          Align(
                            alignment: Alignment.centerLeft,
                            child: FilledButton(
                              key: const ValueKey('ai-api-key-save'),
                              style: FilledButton.styleFrom(
                                backgroundColor: c.text,
                                foregroundColor: c.onText,
                                minimumSize: const Size(0, 34),
                                shape: const StadiumBorder(),
                                elevation: 0,
                              ),
                              onPressed: () => unawaited(_saveKey()),
                              child: const Text('保存'),
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ],
              ),
              const GroupFooter('填好 Key 自动启用，对话文本仅发往所选模型。'),
              const SizedBox(height: 12),
              _VoxtSectionCard(
                title: '行为',
                children: [
                  Cell(
                    title: '主动建议',
                    switchValue: s.agentProactive,
                    onSwitch: s.setAgentProactive,
                  ),
                  Cell(
                    key: const ValueKey('settings-web-search'),
                    title: '联网核对',
                    switchValue: s.webSearchEnabled,
                    onSwitch: s.setWebSearchEnabled,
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

/// Dedicated bilingual translation settings subpage.
class TranslationSettingsPage extends StatelessWidget {
  const TranslationSettingsPage({
    super.key,
    required this.settings,
    required this.phone,
    this.inCall = false,
    this.monitor,
  });

  final CallSettings settings;
  final Phone phone;
  final bool inCall;
  final SelfMonitor? monitor;

  @override
  Widget build(BuildContext context) {
    List<Choice<String>> voices() => [
      for (final MapEntry(:key, :value) in sonioxVoices.entries)
        Choice(key, key, detail: value),
    ];
    return Scaffold(
      appBar: AppBar(title: const Text('双语翻译')),
      body: ListenableBuilder(
        listenable: Listenable.merge([settings, monitor]),
        builder: (context, _) {
          final s = settings;
          return ListView(
            padding: _page,
            children: [
              const SizedBox(height: UiSpace.xs),
              _VoxtSectionCard(
                title: '语言',
                children: [
                  _LanguageBar(s),
                  if (!inCall)
                    Cell(
                      key: const ValueKey('settings-translate-toggle'),
                      title: '开始时默认开启翻译',
                      switchValue: s.translate,
                      onSwitch: (v) async {
                        await s.setTranslate(v);
                        if (!v) await s.setSpeakForMe(false);
                      },
                    ),
                ],
              ),
              const SizedBox(height: 12),
              _VoxtSectionCard(
                title: '通话语音',
                children: [
                  if (s.speechPreset == 'soniox' && s.translate) ...[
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
                            const Choice('', '克隆的声音', detail: '填克隆声音的 ID'),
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
                  ],
                  Cell(
                    title: '听你说话的麦克风',
                    value: micChoices
                        .firstWhere((c) => c.value == s.micMode)
                        .label,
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
                  if (s.speechPreset == 'soniox' && s.translate) ...[
                    Cell(
                      title: '把对方的话念给我听',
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
                  if (monitor case final mon?) ...selfMonitorRows(context, mon),
                ],
              ),
            ],
          );
        },
      ),
    );
  }
}

/// Voxt iOS-inspired About & Updates subpage with GitHub Releases auto-update,
/// build commit link, website (`kototalk.jingtao.io`), Twitter (`@thejingtao`),
/// and contact email (`hi@jingtao.io`).
class AboutUpdatesPage extends StatelessWidget {
  const AboutUpdatesPage({
    super.key,
    required this.settings,
    required this.phone,
    this.updater,
    this.onReplayOnboarding,
  });

  final CallSettings settings;
  final Phone phone;
  final AppUpdater? updater;
  final VoidCallback? onReplayOnboarding;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(title: const Text('关于和更新')),
      body: ListenableBuilder(
        listenable: Listenable.merge([settings, updater]),
        builder: (context, _) {
          final rel = updater?.available;
          final relNotes =
              rel?.notesForLocale(Localizations.localeOf(context)) ?? '';
          final checking = updater?.checking ?? false;
          final downloading = updater?.downloading ?? false;
          final progress = updater?.downloadProgress;
          final sourceUrl = appGitCommit == 'dev'
              ? kotoTalkRepoUrl
              : '$kotoTalkRepoUrl/commit/$appGitCommit';
          return ListView(
            padding: _page,
            children: [
              const SizedBox(height: UiSpace.xs),
              if (rel != null) ...[
                _VoxtSectionCard(
                  title: '新版本',
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 4, 16, 14),
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            'KotoTalk v${rel.version}',
                            style: _text(
                              context,
                              UiType.item,
                              weight: FontWeight.w600,
                            ),
                          ),
                          if (relNotes.isNotEmpty) ...[
                            const SizedBox(height: 4),
                            Text(
                              relNotes,
                              maxLines: 3,
                              overflow: TextOverflow.ellipsis,
                              style: _text(context, UiType.small, muted: true),
                            ),
                          ],
                          if (downloading) ...[
                            const SizedBox(height: 10),
                            LinearProgressIndicator(
                              value: progress,
                              color: c.text,
                              backgroundColor: c.surfaceSubtle,
                            ),
                          ] else ...[
                            const SizedBox(height: 12),
                            Row(
                              children: [
                                FilledButton(
                                  key: const ValueKey('update-install-btn'),
                                  style: FilledButton.styleFrom(
                                    backgroundColor: c.text,
                                    foregroundColor: c.onText,
                                    minimumSize: const Size(0, 34),
                                    shape: const StadiumBorder(),
                                    elevation: 0,
                                  ),
                                  onPressed: () => unawaited(
                                    updater!.downloadAndInstall(phone),
                                  ),
                                  child: const Text('下载并安装'),
                                ),
                                const SizedBox(width: 8),
                                OutlinedButton(
                                  style: OutlinedButton.styleFrom(
                                    foregroundColor: c.text,
                                    side: BorderSide(color: c.line, width: 1),
                                    minimumSize: const Size(0, 34),
                                    shape: const StadiumBorder(),
                                  ),
                                  onPressed: () =>
                                      unawaited(updater!.dismissBanner()),
                                  child: const Text('稍后'),
                                ),
                              ],
                            ),
                          ],
                          if (updater?.error case final err?) ...[
                            const SizedBox(height: 8),
                            Text(err, style: _text(context, UiType.small, red: true)),
                          ],
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
              ],
              _VoxtSectionCard(
                children: [
                  const Cell(title: '版本', value: appVersion),
                  Cell(
                    key: const ValueKey('about-check-updates'),
                    title: '检查更新',
                    value: checking
                        ? '检查中…'
                        : (updater?.checkedOnce == true && rel == null
                              ? '已是最新'
                              : null),
                    chevron: true,
                    onTap: updater == null || checking
                        ? null
                        : () => unawaited(updater!.checkNow()),
                  ),
                  Cell(
                    key: const ValueKey('about-auto-check-updates'),
                    title: '自动检查更新',
                    switchValue: settings.autoCheckUpdates,
                    onSwitch: settings.setAutoCheckUpdates,
                  ),
                  Cell(
                    key: const ValueKey('about-source-code'),
                    title: '源代码',
                    value: appGitCommit,
                    chevron: true,
                    onTap: () => unawaited(phone.openUrl(sourceUrl)),
                  ),
                ],
              ),
              if (updater?.error != null && rel == null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(6, 6, 6, 0),
                  child: Text(
                    updater!.error!,
                    style: _text(context, UiType.small, red: true),
                  ),
                ),
              const SizedBox(height: 12),
              _VoxtSectionCard(
                children: [
                  Cell(
                    key: const ValueKey('about-website'),
                    title: '官网',
                    value: kotoTalkSiteHost,
                    chevron: true,
                    onTap: () => unawaited(phone.openUrl(kotoTalkSiteUrl)),
                  ),
                  Cell(
                    key: const ValueKey('about-twitter'),
                    title: '推特联系',
                    value: kotoTalkTwitterHandle,
                    chevron: true,
                    onTap: () => unawaited(phone.openUrl(kotoTalkTwitterUrl)),
                  ),
                  Cell(
                    key: const ValueKey('about-email'),
                    title: '联系邮箱',
                    value: kotoTalkEmail,
                    chevron: true,
                    onTap: () async {
                      await phone.copy(kotoTalkEmail);
                      if (context.mounted) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('已复制邮箱 hi@jingtao.io')),
                        );
                      }
                    },
                  ),
                ],
              ),
              const SizedBox(height: 12),
              _VoxtSectionCard(
                children: [
                  if (onReplayOnboarding != null)
                    Cell(
                      key: const ValueKey('settings-replay-onboarding'),
                      title: '重新引导',
                      chevron: true,
                      onTap: onReplayOnboarding,
                    ),
                  Cell(
                    key: const ValueKey('settings-open-source-licenses'),
                    title: '开源许可',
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
        },
      ),
    );
  }
}

class AdvancedExperimentsPage extends StatelessWidget {
  const AdvancedExperimentsPage({
    super.key,
    required this.settings,
    required this.phone,
    this.inCall = false,
    this.newChecker,
    this.gatewayServer,
    this.local,
  });

  final CallSettings settings;
  final Phone phone;
  final bool inCall;
  final SoundChecker Function()? newChecker;
  final PixelGatewayServer? gatewayServer;
  final LocalCheck? local;

  @override
  Widget build(BuildContext context) {
    final s = settings;
    return Scaffold(
      appBar: AppBar(title: const Text('开发者选项')),
      body: ListenableBuilder(
        listenable: Listenable.merge([settings, gatewayServer]),
        builder: (context, _) => ListView(
          padding: _page,
          children: [
            if (!inCall) ...[
              const GroupLabel('跨设备接力'),
              Group(
                children: [
                  if (gatewayServer != null) ...[
                    Cell(
                      title: '作为 iPhone 网关运行',
                      detail: gatewayServer!.running
                          ? (gatewayServer!.clientConnected
                                ? 'iPhone 已连接'
                                : '监听端口 ${gatewayServer!.boundPort}')
                          : '经局域网或 Tailscale 桥接通话',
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
                      detail: '通过 Shizuku 只读检测',
                      chevron: true,
                      onTap: () => unawaited(_showPstnProbeDialog(context, phone)),
                    ),
                  ] else ...[
                    Cell(
                      title: '连接远端网关（CallKit）',
                      detail: s.gatewayEnabled
                          ? '通过 ${s.gatewayHost}:${s.gatewayPort} 双向收发通话'
                          : '关闭时使用本机麦克风；开启后连接远端网关',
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
                          title: '网关地址（IP 或局域网域名）',
                          initial: '${s.gatewayHost}:${s.gatewayPort}',
                          hint: '例如 host.local:8470',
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
                          hint: '填入对端显示的 6 位口令',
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
                      detail: '开启后在耳机里直接听对方声音，同时看实时字幕',
                      switchValue: s.gatewayPlayFar,
                      onSwitch: (v) => unawaited(s.setGatewayPlayFar(v)),
                    ),
                  ],
                ],
              ),
            ],
            const GroupLabel('全双工实验'),
            Group(
              children: [
                Cell(
                  title: 'Soniox Omnio',
                  detail: '全双工语音对话（Beta）',
                  switchValue: s.useOmnio,
                  onSwitch: s.setUseOmnio,
                ),
              ],
            ),
            if (!inCall)
              if (newChecker case final make?)
                _SoundCheck(settings: s, phone: phone, newChecker: make),
            const GroupLabel('字幕条'),
            _BarGroup(settings: s, phone: phone, inCall: inCall),
            const GroupLabel('诊断'),
            Group(
              children: [
                Cell(
                  key: const ValueKey('settings-diagnostics'),
                  title: '诊断日志',
                  chevron: true,
                  onTap: () => Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => DiagnosticsPage(settings: s, phone: phone),
                    ),
                  ),
                ),
              ],
            ),
            if (local case final l?)
              _LocalSection(settings: s, phone: phone, local: l, inCall: inCall),
            GroupLabel('累计费用（${s.calls} 通，按公开价格估算）'),
            Group(
              children: [
                Cell(title: '合计', value: formatUsd(s.total.usd)),
                ...costCells(s.total),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

const _appearances = {
  ThemeMode.system: '跟随系统',
  ThemeMode.light: '浅色',
  ThemeMode.dark: '深色',
};

/// Reusable edit dialog shared by [MemoryPage] and [MemoryAutoSaveNudgeBar].
Future<void> showMemoryEditDialog(
  BuildContext context,
  Memory memory,
  MemoryItem item,
) async {
  final result = await showDialog<(String, MemoryCategory)>(
    context: context,
    builder: (context) => _MemoryEditDialog(item: item),
  );
  if (result != null) {
    await memory.edit(item.id, result.$1, category: result.$2);
  }
}

class _MemoryEditDialog extends StatefulWidget {
  const _MemoryEditDialog({required this.item});
  final MemoryItem item;

  @override
  State<_MemoryEditDialog> createState() => _MemoryEditDialogState();
}

class _MemoryEditDialogState extends State<_MemoryEditDialog> {
  late final TextEditingController _c = TextEditingController(
    text: widget.item.text,
  );
  late MemoryCategory _cat = widget.item.category;

  @override
  void dispose() {
    _c.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AlertDialog(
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
                  selected: _cat == option,
                  onTap: () => setState(() => _cat = option),
                ),
            ],
          ),
          const SizedBox(height: UiSpace.m),
          TextField(
            controller: _c,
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
        onPressed: () => Navigator.pop(context, ('', _cat)),
      ),
      Link('取消', onPressed: () => Navigator.pop(context)),
      Link('保存', onPressed: () => Navigator.pop(context, (_c.text, _cat))),
    ],
  );
}

/// What the agent gradually learns about the user across calls & meetings:
/// grouped by category, fully transparent, editable, and deletable.
class MemoryPage extends StatelessWidget {
  const MemoryPage({super.key, required this.memory, required this.settings});
  final Memory memory;
  final CallSettings settings;

  Future<void> _edit(BuildContext context, MemoryItem item) =>
      showMemoryEditDialog(context, memory, item);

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
  int? _highlightAtMs;
  String? _highlightQuote;
  final Map<String, GlobalKey> _lineKeys = {};
  late final AskAiThread _recordThread;
  final _askCtrl = TextEditingController();

  @override
  void dispose() {
    _askCtrl.dispose();
    super.dispose();
  }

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

  void _askAi({String? initialPrompt}) {
    ScaffoldMessenger.maybeOf(context)?.hideCurrentSnackBar();
    final r = widget.record;
    final mem = widget.call.memory;
    unawaited(
      showAskMeetingSheet(
        context,
        call: widget.call,
        settings: widget.settings,
        native: widget.native,
        records: [r],
        allRecords: [r],
        lockScope: true,
        popOnCitationTap: true,
        initialPrompt: initialPrompt,
        onEditMemory: mem == null
            ? null
            : (item) => showMemoryEditDialog(context, mem, item),
        onJumpToCitation: _handleCitationJump,
        onOpenSettings: () => Navigator.push(
          context,
          MaterialPageRoute<void>(
            builder: (_) => SettingsPage(
              settings: widget.settings,
              phone: widget.native,
              memory: mem,
              mcpTransport: widget.mcpTransport,
            ),
          ),
        ),
      ),
    );
  }

  void _handleCitationJump(AgentCitation citation) {
    if (citation.recordingId == widget.record.id) {
      setState(() {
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
      final suggestions = buildContextualSuggestions([r]);
      final mem = widget.call.memory;
      return Scaffold(
        appBar: AppBar(
          title: Text(r.title),
          actions: [
            if (_recordThread.turns.isNotEmpty)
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
            Expanded(
              child: ListView(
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

            // 4-verb strip: Copy / Share / Sync / Delete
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
                        showWho: i == 0 ||
                            sorted[i - 1].speakerKey != l.speakerKey,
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
            MemoryAutoSaveNudgeBar(
              memory: mem,
              onEdit: mem == null
                  ? null
                  : (item) => showMemoryEditDialog(context, mem, item),
            ),
            Container(
              key: const ValueKey('record-ask-dock'),
              decoration: BoxDecoration(
                color: c.group,
                border: Border(top: BorderSide(color: c.line, width: uiHairline)),
              ),
              child: SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(12, 10, 12, 12),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      if (_recordThread.hasActivity || suggestions.isNotEmpty) ...[
                        SingleChildScrollView(
                          scrollDirection: Axis.horizontal,
                          child: Row(
                            children: [
                              if (_recordThread.hasActivity) ...[
                                InkWell(
                                  key: const ValueKey('record-ask-continue'),
                                  borderRadius: BorderRadius.circular(UiRadius.pill),
                                  onTap: () => _askAi(),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 7,
                                    ),
                                    decoration: BoxDecoration(
                                      color: c.text,
                                      borderRadius: BorderRadius.circular(UiRadius.pill),
                                    ),
                                    child: Text(
                                      _recordThread.sending
                                          ? '回复中…'
                                          : '继续对话（${_recordThread.turns.length} 条）',
                                      style: TextStyle(
                                        fontSize: UiType.small,
                                        fontWeight: FontWeight.w600,
                                        color: c.onText,
                                      ),
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 8),
                              ],
                              for (final (idx, q) in suggestions.indexed) ...[
                                InkWell(
                                  key: ValueKey('record-ask-chip-$idx'),
                                  borderRadius: BorderRadius.circular(UiRadius.pill),
                                  onTap: () => _askAi(initialPrompt: q),
                                  child: Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 7,
                                    ),
                                    decoration: BoxDecoration(
                                      color: c.surfaceSubtle,
                                      borderRadius: BorderRadius.circular(UiRadius.pill),
                                    ),
                                    child: Text(
                                      q,
                                      style: TextStyle(
                                        fontSize: UiType.small,
                                        fontWeight: FontWeight.w500,
                                        color: c.text,
                                      ),
                                    ),
                                  ),
                                ),
                                if (idx + 1 < suggestions.length)
                                  const SizedBox(width: 8),
                              ],
                            ],
                          ),
                        ),
                        const SizedBox(height: 10),
                      ],
                      Row(
                        children: [
                          Expanded(
                            child: TextField(
                              key: const ValueKey('record-ask-input'),
                              controller: _askCtrl,
                              textInputAction: TextInputAction.send,
                              onSubmitted: (v) {
                                final q = v.trim();
                                if (q.isEmpty) return;
                                _askCtrl.clear();
                                _askAi(initialPrompt: q);
                              },
                              decoration: InputDecoration(
                                hintText: '针对这段记录提问…',
                                filled: true,
                                fillColor: c.surfaceSubtle,
                                isDense: true,
                                contentPadding: const EdgeInsets.symmetric(
                                  horizontal: 14,
                                  vertical: 10,
                                ),
                                border: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(999),
                                  borderSide: BorderSide.none,
                                ),
                                enabledBorder: OutlineInputBorder(
                                  borderRadius: BorderRadius.circular(999),
                                  borderSide: BorderSide.none,
                                ),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          IconButton.filled(
                            key: const ValueKey('record-ask-send'),
                            tooltip: '发送提问',
                            style: IconButton.styleFrom(
                              backgroundColor: c.text,
                              foregroundColor: c.onText,
                              minimumSize: const Size(38, 38),
                              padding: EdgeInsets.zero,
                            ),
                            onPressed: () {
                              final q = _askCtrl.text.trim();
                              if (q.isEmpty) {
                                _askAi();
                                return;
                              }
                              _askCtrl.clear();
                              _askAi(initialPrompt: q);
                            },
                            icon: const Icon(Icons.arrow_forward_rounded, size: 18),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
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
  });

  final IconData icon;
  final String label;
  final String tooltip;
  final VoidCallback onTap;
  final bool destructive;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final fg = destructive ? c.red : c.text;
    final labelColor = destructive ? c.red : c.muted;
    return Expanded(
      child: Tooltip(
        message: tooltip,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 2),
          child: Material(
            color: Colors.transparent,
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
      value: s.translate ? '翻译' : '记录',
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
              '记录',
              detail: '记录原文并整理要点',
            ),
          ],
        );
        if (v != null) await s.setTranslate(v);
      },
    );
  }
}

/// Which engine hears each side when both are written down; null when only one side is.
String? hearingNote(CallSettings s) {
  if (!s.showCaptions || !(s.transcribeMe || s.speaking)) return null;
  return switch (s.localSide) {
    localMe => '本机识别自己，云端识别对方',
    localThem => '本机识别对方，云端识别自己',
    _ => '双路均由云端识别',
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

  String _cloudSpeechLabel() {
    final snap = widget.settings.providerStore.snapshot;
    return snap.isSpeechReady
        ? speechPresetById(snap.activeSpeechPresetId).label
        : '云端识别模型';
  }

  Future<void> _pick() async {
    final s = widget.settings;
    final mine = languageName(s.myLanguage);
    final theirs = s.theirAuto ? '对方语言' : languageName(s.theirLanguage);
    final cloudLabel = _cloudSpeechLabel();
    final v = await pickOption<String>(
      context,
      title: '离线识别方式',
      selected: s.localSide,
      choices: [
        Choice('', '仅用云端', detail: '双路均使用$cloudLabel，支持自动识别语言'),
        Choice(
          localMe,
          '我方用本机离线',
          detail: '我方说的$mine在本机识别并译为$theirs，对方仍用$cloudLabel',
        ),
        Choice(
          localThem,
          '对方用本机离线',
          detail: '对方说的$theirs在本机识别并译为$mine，我方仍用$cloudLabel',
        ),
      ],
    );
    if (v == null || v == s.localSide) return;
    await s.setLocalSide(v);
    _refresh();
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([
      widget.settings,
      widget.settings.providerStore,
      widget.local,
    ]),
    builder: (context, _) {
      final s = widget.settings, local = widget.local;
      final pair = s.localPair;
      final cloudLabel = _cloudSpeechLabel();
      final st = pair != null && local.checkedSource == pair.source
          ? local.status
          : null;
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          const GroupLabel('离线识别'),
          Group(
            children: [
              Cell(
                key: const ValueKey('dev-local-mode'),
                title: '离线识别方式',
                value: switch (s.localSide) {
                  localMe => '我方用本机离线',
                  localThem => '对方用本机离线',
                  _ => '仅用云端',
                },
                chevron: true,
                onTap: _pick,
              ),
              if (s.localNeedsExplicitLanguage)
                const Cell(
                  title: '请先在「语言和翻译」中指定对方语言',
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
              '本机一次只能离线识别一路，另一路继续使用$cloudLabel。下载离线语音和翻译包时会连接系统服务'
              '${widget.inCall ? '，切换后从下一通通话起生效' : ''}。',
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
