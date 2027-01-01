import 'dart:async';

import 'package:flutter/material.dart';
import 'package:koto_meeting_notes/mcp_client.dart';
import 'package:koto_ui/koto_ui.dart';

import 'brand_icon.dart';
import 'call.dart';
import 'chatgpt_ui.dart';
import 'llm.dart';
import 'native.dart';
import 'settings.dart';
import 'speech_providers.dart';

/// 2-step first-run onboarding following Voxt iOS `OnboardingPage` style:
/// Step 1 shows a concrete visual before/after card;
/// Step 2 asks only for microphone permission and one-tap voice/AI connection.
class OnboardingFlowPage extends StatefulWidget {
  const OnboardingFlowPage({
    super.key,
    required this.native,
    required this.settings,
    required this.call,
    required this.onFinished,
    this.mcpTransport,
    this.isReplay = false,
  });

  final Phone native;
  final CallSettings settings;
  final Call call;
  final VoidCallback onFinished;
  final McpTransport? mcpTransport;
  final bool isReplay;

  @override
  State<OnboardingFlowPage> createState() => _OnboardingFlowPageState();
}

class _OnboardingFlowPageState extends State<OnboardingFlowPage>
    with WidgetsBindingObserver {
  late int _step = widget.isReplay
      ? 0
      : widget.settings.onboardingStep.clamp(0, 1);
  NativeState _state = const NativeState();
  StreamSubscription<Map<Object?, Object?>>? _sub;

  late String _speechPresetId = widget.settings.speechKey.isNotEmpty ||
          widget.settings.sonioxKey.isNotEmpty
      ? widget.settings.speechPreset
      : 'siliconflow';
  late final TextEditingController _speechKeyCtrl = TextEditingController(
    text: _initialSpeechKey(),
  );
  bool _revealSpeechKey = false;

  late String _llmPresetId = widget.settings.llmKey.isNotEmpty
      ? widget.settings.llmPreset
      : 'siliconflow';
  late final TextEditingController _llmKeyCtrl = TextEditingController(
    text: widget.settings.llmKey,
  );
  bool _revealLlmKey = false;
  bool _showSeparateLlm = false;

  String _initialSpeechKey() {
    if (widget.settings.speechPreset == 'soniox' &&
        widget.settings.sonioxKey.isNotEmpty) {
      return widget.settings.sonioxKey;
    }
    return widget.settings.speechKey;
  }

  bool get _canShareKey =>
      speechPresetById(_speechPresetId).sharedLlmPresetId == _llmPresetId;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _sub = widget.native.events.listen((e) {
      if (e['event'] == 'state' && mounted) {
        setState(() => _state = NativeState.fromMap(e));
      }
    });
    unawaited(_refreshState());
  }

  @override
  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    unawaited(_sub?.cancel());
    _speechKeyCtrl.dispose();
    _llmKeyCtrl.dispose();
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) {
      unawaited(_refreshState());
    }
  }

  Future<void> _refreshState() async {
    try {
      final st = await widget.native.state();
      if (mounted) setState(() => _state = st);
    } catch (_) {}
  }

  Future<void> _goTo(int next) async {
    final clamped = next.clamp(0, 1);
    setState(() => _step = clamped);
    await widget.settings.setOnboardingStep(clamped);
  }

  Future<void> _skipToApp() async {
    await widget.settings.setCaptureMode(CaptureMode.mic);
    await widget.settings.setTranslate(false);
    await widget.settings.setOnboardingCompleted(true);
    widget.onFinished();
    if (widget.isReplay && mounted) Navigator.pop(context);
  }

  Future<void> _finish() async {
    final sPreset = speechPresetById(_speechPresetId);
    final sKey = _speechKeyCtrl.text.trim();
    if (sKey.isNotEmpty || sPreset.keyOptional) {
      await widget.settings.setSpeechProvider(
        preset: sPreset.id,
        baseUrl: sPreset.httpEndpoint,
        model: sPreset.defaultModel,
        key: sKey,
      );
      await widget.settings.setConsent(true);
    }
    final useShared = !_showSeparateLlm && _canShareKey;
    await widget.settings.setShareSpeechLlmKey(useShared);
    final lPreset = llmPresetById(_llmPresetId);
    final effectiveLlmKey = useShared ? sKey : _llmKeyCtrl.text.trim();
    if (!widget.settings.usingChatGpt &&
        lPreset != null &&
        (effectiveLlmKey.isNotEmpty || llmMetaFor(lPreset.id).keyOptional)) {
      await widget.settings.setLlm(
        preset: lPreset.id,
        baseUrl: lPreset.baseUrl,
        model: lPreset.model,
        key: effectiveLlmKey,
      );
      await widget.settings.setLlmConsent(true);
    }
    await widget.settings.setCaptureMode(CaptureMode.mic);
    await widget.settings.setTranslate(false);
    await widget.settings.setOnboardingCompleted(true);
    widget.onFinished();
    if (widget.isReplay && mounted) Navigator.pop(context);
  }

  Future<void> _pickSpeechPreset() async {
    final chosen = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _PresetPickerSheet(
        title: '语音识别',
        selectedId: _speechPresetId,
        items: [
          for (final p in speechPresets)
            (id: p.id, title: p.label, subtitle: p.detail),
        ],
      ),
    );
    if (chosen == null || !mounted) return;
    setState(() => _speechPresetId = chosen);
  }

  Future<void> _pickLlmPreset() async {
    final chosen = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _PresetPickerSheet(
        title: 'AI 助手',
        selectedId: _llmPresetId,
        items: [
          for (final p in llmPresets)
            (id: p.id, title: p.label, subtitle: p.detail),
        ],
      ),
    );
    if (chosen == null || !mounted) return;
    setState(() => _llmPresetId = chosen);
  }

  Future<void> _openChatGptSignIn() async {
    final ok = await showChatGptLoginSheet(
      context,
      settings: widget.settings,
      phone: widget.native,
    );
    if (ok) {
      await widget.settings.setLlmConsent(true);
    }
    if (mounted) setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      backgroundColor: c.background,
      body: SafeArea(
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(22, 14, 22, 0),
              child: _ProgressBar(filled: _step + 1, total: 2),
            ),
            Expanded(
              child: _step == 0 ? _buildStep1(c) : _buildStep2(c),
            ),
            _buildDock(c),
          ],
        ),
      ),
    );
  }

  Widget _buildDock(UiColors c) {
    final (
      String primary,
      VoidCallback onPrimary,
      String secondary,
      VoidCallback onSecondary,
    ) = _step == 0
        ? (
            '开始使用',
            () => unawaited(_goTo(1)),
            '先逛逛',
            () => unawaited(_skipToApp()),
          )
        : (
            '进入 KotoTalk',
            () => unawaited(_finish()),
            '稍后设置',
            () => unawaited(_skipToApp()),
          );
    return Padding(
      padding: const EdgeInsets.fromLTRB(22, 10, 22, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: double.infinity,
            height: 50,
            child: FilledButton(
              key: const ValueKey('onboarding-primary-btn'),
              style: FilledButton.styleFrom(
                backgroundColor: c.text,
                foregroundColor: c.onText,
                shape: const StadiumBorder(),
                elevation: 0,
              ),
              onPressed: onPrimary,
              child: Text(
                primary,
                style: const TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 34,
            child: TextButton(
              key: const ValueKey('onboarding-secondary-btn'),
              style: TextButton.styleFrom(
                foregroundColor: c.muted,
                padding: const EdgeInsets.symmetric(horizontal: 16),
              ),
              onPressed: onSecondary,
              child: Text(
                secondary,
                style: const TextStyle(
                  fontSize: 13.5,
                  fontWeight: FontWeight.w500,
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  // Step 1: Voxt iOS Welcome — one bold headline + one concrete visual card.
  Widget _buildStep1(UiColors c) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(22, 26, 22, 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          '开会、通话\n实时记下重点',
          style: TextStyle(
            fontSize: 30,
            fontWeight: FontWeight.w700,
            height: 1.2,
            letterSpacing: -0.6,
            color: c.text,
          ),
        ),
        const SizedBox(height: 20),
        _PaperCard(
          padding: const EdgeInsets.all(18),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                '现场发言',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: c.muted,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '周二发布前，确认登录页和支付回调回归测试。API 限流先按每分钟 120 次配置。',
                style: TextStyle(fontSize: 15, height: 1.55, color: c.muted),
              ),
              const SizedBox(height: 14),
              Row(
                children: [
                  Container(
                    width: 44,
                    height: 26,
                    decoration: BoxDecoration(
                      color: c.text,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    child: Icon(Icons.mic_rounded, size: 14, color: c.onText),
                  ),
                  const SizedBox(width: 10),
                  Expanded(child: Container(height: uiHairline, color: c.line)),
                ],
              ),
              const SizedBox(height: 14),
              Text(
                '实时要点',
                style: TextStyle(
                  fontSize: 12.5,
                  fontWeight: FontWeight.w600,
                  color: c.muted,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '待办：登录页和支付回调回归；限流暂定 120 次/分钟。',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                  height: 1.55,
                  color: c.text,
                ),
              ),
              const SizedBox(height: 10),
              Text(
                '可追问：灰度比例是否先从 10% 起步？',
                style: TextStyle(fontSize: 13.5, height: 1.45, color: c.muted),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  // Step 2: Only the two prerequisites needed to start recording & summarizing.
  Widget _buildStep2(UiColors c) {
    final sPreset = speechPresetById(_speechPresetId);
    final lPreset = llmPresetById(_llmPresetId);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 26, 22, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '只需两项准备',
            style: TextStyle(
              fontSize: 30,
              fontWeight: FontWeight.w700,
              height: 1.2,
              letterSpacing: -0.6,
              color: c.text,
            ),
          ),
          const SizedBox(height: 18),
          _PaperCard(
            padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
            child: Row(
              children: [
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '麦克风权限',
                        style: TextStyle(
                          fontSize: 15,
                          fontWeight: FontWeight.w600,
                          color: c.text,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        '开会和面对面收音',
                        style: TextStyle(fontSize: 12.5, color: c.muted),
                      ),
                    ],
                  ),
                ),
                if (_state.mic)
                  Text(
                    '已允许',
                    style: TextStyle(
                      fontSize: 13,
                      fontWeight: FontWeight.w600,
                      color: c.accent,
                    ),
                  )
                else
                  FilledButton(
                    style: FilledButton.styleFrom(
                      backgroundColor: c.text,
                      foregroundColor: c.onText,
                      minimumSize: const Size(0, 32),
                      padding: const EdgeInsets.symmetric(horizontal: 14),
                      shape: const StadiumBorder(),
                      elevation: 0,
                    ),
                    onPressed: () => unawaited(widget.native.requestMic()),
                    child: const Text(
                      '允许',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _PaperCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  '连接语音和 AI',
                  style: TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                    color: c.muted,
                  ),
                ),
                const SizedBox(height: 12),
                SizedBox(
                  width: double.infinity,
                  height: 44,
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      foregroundColor: c.text,
                      side: BorderSide(color: c.line, width: 1),
                      shape: const StadiumBorder(),
                    ),
                    onPressed: () => unawaited(_openChatGptSignIn()),
                    child: Text(
                      widget.settings.chatGptSignedIn
                          ? '已登录 ChatGPT'
                          : '用 ChatGPT 登录',
                      style: const TextStyle(
                        fontSize: 14.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Row(
                  children: [
                    Expanded(
                      child: _InsetKeyField(
                        controller: _speechKeyCtrl,
                        hint: '或粘贴 API Key',
                        obscure: !_revealSpeechKey,
                        onToggleObscure: () =>
                            setState(() => _revealSpeechKey = !_revealSpeechKey),
                      ),
                    ),
                    const SizedBox(width: 8),
                    _OutlinedPill(
                      leading: BrandIcon(
                        id: _speechPresetId,
                        size: 16,
                        radius: 4,
                      ),
                      label: sPreset.label,
                      trailing: Icons.keyboard_arrow_down_rounded,
                      onTap: _pickSpeechPreset,
                    ),
                  ],
                ),
                if (_showSeparateLlm) ...[
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      Expanded(
                        child: _InsetKeyField(
                          controller: _llmKeyCtrl,
                          hint: 'AI 模型 API Key（可选）',
                          obscure: !_revealLlmKey,
                          onToggleObscure: () =>
                              setState(() => _revealLlmKey = !_revealLlmKey),
                        ),
                      ),
                      const SizedBox(width: 8),
                      _OutlinedPill(
                        leading: BrandIcon(
                          id: _llmPresetId,
                          size: 16,
                          radius: 4,
                        ),
                        label: lPreset?.label ?? _llmPresetId,
                        trailing: Icons.keyboard_arrow_down_rounded,
                        onTap: _pickLlmPreset,
                      ),
                    ],
                  ),
                ] else ...[
                  const SizedBox(height: 6),
                  TextButton(
                    key: const ValueKey('onboarding-separate-llm'),
                    style: TextButton.styleFrom(
                      foregroundColor: c.accent,
                      padding: EdgeInsets.zero,
                      minimumSize: const Size(0, 32),
                    ),
                    onPressed: () => setState(() => _showSeparateLlm = true),
                    child: const Text(
                      '分别配置语音和 AI',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ],
              ],
            ),
          ),
          const SizedBox(height: 12),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 4),
            child: Text(
              '记忆、外部连接和锁屏等可选功能，随时在设置里开启。',
              style: TextStyle(fontSize: 12.5, height: 1.45, color: c.muted),
            ),
          ),
        ],
      ),
    );
  }
}

class _ProgressBar extends StatelessWidget {
  const _ProgressBar({required this.filled, required this.total});
  final int filled;
  final int total;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Row(
      children: [
        for (var i = 0; i < total; i++) ...[
          if (i > 0) const SizedBox(width: 8),
          Expanded(
            child: Container(
              height: 4,
              decoration: BoxDecoration(
                color: i < filled ? c.text : c.line,
                borderRadius: BorderRadius.circular(999),
              ),
            ),
          ),
        ],
      ],
    );
  }
}

class _PaperCard extends StatelessWidget {
  const _PaperCard({
    required this.child,
    this.padding = const EdgeInsets.all(16),
  });
  final Widget child;
  final EdgeInsetsGeometry padding;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Container(
      width: double.infinity,
      padding: padding,
      decoration: BoxDecoration(
        color: c.group,
        borderRadius: BorderRadius.circular(18),
        border: Border.all(color: c.line, width: uiHairline),
      ),
      child: child,
    );
  }
}

class _OutlinedPill extends StatelessWidget {
  const _OutlinedPill({
    this.leading,
    required this.label,
    required this.trailing,
    required this.onTap,
  });

  final Widget? leading;
  final String label;
  final IconData trailing;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        height: 42,
        padding: EdgeInsets.fromLTRB(leading == null ? 11 : 8, 0, 8, 0),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(12),
          border: Border.all(color: c.line, width: uiHairline),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (leading != null) ...[leading!, const SizedBox(width: 5)],
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: c.text,
              ),
            ),
            Icon(trailing, size: 15, color: c.muted),
          ],
        ),
      ),
    );
  }
}

class _InsetKeyField extends StatelessWidget {
  const _InsetKeyField({
    required this.controller,
    required this.hint,
    required this.obscure,
    required this.onToggleObscure,
  });

  final TextEditingController controller;
  final String hint;
  final bool obscure;
  final VoidCallback onToggleObscure;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SizedBox(
      height: 42,
      child: TextField(
        controller: controller,
        obscureText: obscure,
        style: TextStyle(fontSize: 13.5, color: c.text),
        decoration: InputDecoration(
          hintText: hint,
          hintStyle: TextStyle(fontSize: 13, color: c.faint),
          filled: true,
          fillColor: c.surfaceSubtle,
          contentPadding: const EdgeInsets.symmetric(horizontal: 12),
          suffixIcon: IconButton(
            icon: Icon(
              obscure ? Icons.visibility_outlined : Icons.visibility_off_outlined,
              size: 16,
              color: c.muted,
            ),
            onPressed: onToggleObscure,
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
    );
  }
}

class _PresetPickerSheet extends StatelessWidget {
  const _PresetPickerSheet({
    required this.title,
    required this.selectedId,
    required this.items,
  });

  final String title;
  final String selectedId;
  final List<({String id, String title, String subtitle})> items;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return SafeArea(
      child: DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.65,
        maxChildSize: 0.9,
        builder: (ctx, scrollCtrl) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 4, 20, 12),
              child: Align(
                alignment: Alignment.centerLeft,
                child: Text(
                  title,
                  style: TextStyle(
                    fontSize: 16,
                    fontWeight: FontWeight.w600,
                    color: c.text,
                  ),
                ),
              ),
            ),
            Expanded(
              child: ListView.separated(
                controller: scrollCtrl,
                itemCount: items.length,
                separatorBuilder: (_, _) => Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 20),
                  child: Container(height: uiHairline, color: c.line),
                ),
                itemBuilder: (_, i) {
                  final item = items[i];
                  final selected = item.id == selectedId;
                  return ListTile(
                    contentPadding: const EdgeInsets.symmetric(horizontal: 20),
                    leading: BrandIcon(
                      id: item.id,
                      fallbackGlyph: item.title,
                      size: 24,
                      radius: 6,
                    ),
                    title: Text(
                      item.title,
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                        color: c.text,
                      ),
                    ),
                    subtitle: item.subtitle.isEmpty
                        ? null
                        : Text(
                            item.subtitle,
                            style: TextStyle(fontSize: 12.5, color: c.muted),
                          ),
                    trailing: selected
                        ? Icon(Icons.check_rounded, size: 18, color: c.text)
                        : null,
                    onTap: () => Navigator.pop(ctx, item.id),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
