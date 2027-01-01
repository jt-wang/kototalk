import 'dart:async';

import 'package:flutter/material.dart';
import 'package:koto_meeting_notes/mcp_client.dart';
import 'package:koto_ui/koto_ui.dart';

import 'brand_icon.dart';
import 'call.dart';
import 'chatgpt_ui.dart';
import 'connectors_catalog.dart';
import 'llm.dart';
import 'mcp_ui.dart';
import 'native.dart';
import 'settings.dart';
import 'speech_providers.dart';

/// 6-step resumable first-run walkthrough in Voxt 10-step monochrome
/// Paper & Ink (`#F7F7F7` / `#FFFFFF` light, `#151515` / `#1C1C1C` dark).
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
      : widget.settings.onboardingStep.clamp(0, 5);
  NativeState _state = const NativeState();
  StreamSubscription<Map<Object?, Object?>>? _sub;

  // Step 2: Audio source (zero-Shizuku mic default).
  late CaptureMode _selectedCapture = widget.settings.captureMode == CaptureMode.playback
      ? CaptureMode.playback
      : CaptureMode.mic;

  // Step 3: Speech & AI providers (neutral default: SiliconFlow + key reuse).
  late String _speechPresetId = widget.settings.speechKey.isNotEmpty ||
          widget.settings.sonioxKey.isNotEmpty
      ? widget.settings.speechPreset
      : 'siliconflow';
  late final TextEditingController _speechKeyCtrl = TextEditingController(
    text: _initialSpeechKey(),
  );
  bool _revealSpeechKey = false;
  bool _testingSpeech = false;
  String? _speechTestMsg;

  late String _llmPresetId = widget.settings.llmKey.isNotEmpty
      ? widget.settings.llmPreset
      : 'siliconflow';
  late final TextEditingController _llmKeyCtrl = TextEditingController(
    text: widget.settings.llmKey,
  );
  bool _revealLlmKey = false;
  bool _shareKey = true;
  bool _testingLlm = false;
  String? _llmTestMsg;

  // Step 4: Memory starter.
  bool _memoryOn = true;
  final TextEditingController _memoryCtrl = TextEditingController();

  // Step 5: Try-it preview.
  bool _tryReady = false;

  // Step 6: Optional toggles.
  late bool _translateOn = false;
  late bool _lockScreenShow = widget.settings.lockScreenShowContent;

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
    _memoryOn = widget.call.memory?.on ?? true;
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
    _memoryCtrl.dispose();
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
    final clamped = next.clamp(0, 5);
    setState(() => _step = clamped);
    await widget.settings.setOnboardingStep(clamped);
  }

  Future<void> _skipToApp() async {
    await widget.settings.setCaptureMode(_selectedCapture);
    await widget.settings.setTranslate(_translateOn);
    await widget.settings.setOnboardingCompleted(true);
    widget.onFinished();
    if (widget.isReplay && mounted) Navigator.pop(context);
  }

  Future<void> _persistStep2() async {
    await widget.settings.setCaptureMode(_selectedCapture);
    await _goTo(2);
  }

  Future<void> _persistStep3() async {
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
    final useShared = _canShareKey && _shareKey;
    await widget.settings.setShareSpeechLlmKey(useShared);
    final lPreset = llmPresetById(_llmPresetId);
    final effectiveLlmKey = useShared ? sKey : _llmKeyCtrl.text.trim();
    if (lPreset != null &&
        (effectiveLlmKey.isNotEmpty || llmMetaFor(lPreset.id).keyOptional)) {
      await widget.settings.setLlm(
        preset: lPreset.id,
        baseUrl: lPreset.baseUrl,
        model: lPreset.model,
        key: effectiveLlmKey,
      );
      await widget.settings.setLlmConsent(true);
    }
    await _goTo(3);
  }

  Future<void> _persistStep4() async {
    final mem = widget.call.memory;
    if (mem != null) {
      await mem.setOn(_memoryOn);
      final draft = _memoryCtrl.text.trim();
      if (_memoryOn && draft.isNotEmpty) {
        if (!mem.items.any((i) => i.text == draft)) {
          await mem.add(draft);
        }
      }
    }
    await _goTo(4);
  }

  Future<void> _finish() async {
    await widget.settings.setCaptureMode(_selectedCapture);
    await widget.settings.setTranslate(_translateOn);
    await widget.settings.setLockScreenShowContent(_lockScreenShow);
    await widget.settings.setOnboardingCompleted(true);
    widget.onFinished();
    if (widget.isReplay && mounted) Navigator.pop(context);
  }

  Future<void> _runSpeechTest() async {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _testingSpeech = true;
      _speechTestMsg = null;
    });
    final preset = speechPresetById(_speechPresetId);
    final res = await testSpeechProvider(
      preset: preset,
      apiKey: _speechKeyCtrl.text.trim(),
    );
    if (!mounted) return;
    setState(() {
      _testingSpeech = false;
      _speechTestMsg = res.message;
    });
  }

  Future<void> _runLlmTest() async {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _testingLlm = true;
      _llmTestMsg = null;
    });
    final preset = llmPresetById(_llmPresetId);
    final meta = llmMetaFor(_llmPresetId);
    final key = (_canShareKey && _shareKey)
        ? _speechKeyCtrl.text.trim()
        : _llmKeyCtrl.text.trim();
    if (preset == null) {
      setState(() {
        _testingLlm = false;
        _llmTestMsg = '未找到所选模型预设';
      });
      return;
    }
    final client = OpenAiCompatibleClient(
      baseUrl: preset.baseUrl,
      apiKey: key,
      model: preset.model,
      extra: preset.extra,
      customHeaders: meta.headers,
      keyOptional: meta.keyOptional,
      apiKind: meta.apiKind,
    );
    final res = await testLlmProvider(client);
    if (!mounted) return;
    setState(() {
      _testingLlm = false;
      _llmTestMsg = res.message;
    });
  }

  Future<void> _pickSpeechPreset() async {
    final chosen = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _PresetPickerSheet(
        title: '选择语音识别服务（16 家）',
        selectedId: _speechPresetId,
        items: [
          for (final p in speechPresets)
            (id: p.id, title: p.label, subtitle: p.detail),
        ],
      ),
    );
    if (chosen == null || !mounted) return;
    setState(() {
      _speechPresetId = chosen;
      _speechTestMsg = null;
      if (_canShareKey) _shareKey = true;
    });
  }

  Future<void> _pickLlmPreset() async {
    final chosen = await showModalBottomSheet<String>(
      context: context,
      isScrollControlled: true,
      builder: (ctx) => _PresetPickerSheet(
        title: '选择 AI 模型服务（24 家）',
        selectedId: _llmPresetId,
        items: [
          for (final p in llmPresets)
            (id: p.id, title: p.label, subtitle: p.detail),
        ],
      ),
    );
    if (chosen == null || !mounted) return;
    setState(() {
      _llmPresetId = chosen;
      _llmTestMsg = null;
      _shareKey = _canShareKey;
    });
  }

  Future<void> _openChatGptSignIn() async {
    await showChatGptLoginSheet(
      context,
      settings: widget.settings,
      phone: widget.native,
    );
    if (mounted) setState(() {});
  }

  Future<void> _openConnectors() async {
    await Navigator.push(
      context,
      MaterialPageRoute<void>(
        builder: (_) => McpServersPage(
          settings: widget.settings,
          transport: widget.mcpTransport,
        ),
      ),
    );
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
            if (_step > 0)
              Padding(
                padding: const EdgeInsets.fromLTRB(22, 14, 22, 0),
                child: _ProgressBar(filled: _step + 1, total: 6),
              ),
            Expanded(
              child: switch (_step) {
                0 => _buildStep1(c),
                1 => _buildStep2(c),
                2 => _buildStep3(c),
                3 => _buildStep4(c),
                4 => _buildStep5(c),
                _ => _buildStep6(c),
              },
            ),
            _buildDock(c),
          ],
        ),
      ),
    );
  }

  Widget _buildDock(UiColors c) {
    final (String primary, VoidCallback onPrimary, String? secondary, VoidCallback? onSecondary) =
        switch (_step) {
      0 => ('开始设置', () => unawaited(_goTo(1)), '先逛逛', () => unawaited(_skipToApp())),
      1 => ('继续', () => unawaited(_persistStep2()), '稍后设置', () => unawaited(_goTo(2))),
      2 => ('继续', () => unawaited(_persistStep3()), '稍后再填', () => unawaited(_goTo(3))),
      3 => ('继续', () => unawaited(_persistStep4()), '稍后再设', () => unawaited(_goTo(4))),
      4 => ('继续', () => unawaited(_goTo(5)), '跳过试音', () => unawaited(_goTo(5))),
      _ => ('进入 KotoTalk', () => unawaited(_finish()), null, null),
    };
    return Padding(
      padding: const EdgeInsets.fromLTRB(22, 10, 22, 20),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: double.infinity,
            height: 48,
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
                  fontSize: 15.5,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
          const SizedBox(height: 6),
          SizedBox(
            height: 30,
            child: secondary == null
                ? const SizedBox.shrink()
                : TextButton(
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

  // Step 1: Welcome — single elevated white card on #F7F7F7 paper canvas.
  Widget _buildStep1(UiColors c) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(22, 34, 22, 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          'KotoTalk',
          style: TextStyle(
            fontSize: 30,
            fontWeight: FontWeight.w700,
            letterSpacing: -0.6,
            color: c.text,
          ),
        ),
        const SizedBox(height: 20),
        _PaperCard(
          padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 22),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('对话中说到', style: TextStyle(fontSize: 12, color: c.muted)),
              const SizedBox(height: 8),
              Text(
                '“下周二先发内测，\n把导出功能一起带上。”',
                style: TextStyle(fontSize: 15, height: 1.56, color: c.muted),
              ),
              const SizedBox(height: 16),
              Row(
                children: [
                  Container(
                    width: 42,
                    height: 26,
                    decoration: BoxDecoration(
                      color: c.text,
                      borderRadius: BorderRadius.circular(999),
                    ),
                    alignment: Alignment.center,
                    child: Icon(Icons.mic_rounded, size: 14, color: c.onText),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Container(height: uiHairline, color: c.line),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              Text('KotoTalk 会中协助', style: TextStyle(fontSize: 12, color: c.muted)),
              const SizedBox(height: 8),
              Text(
                'Notion 排期里「导出」下周四才就绪，\n下周二发会撞期。',
                style: TextStyle(
                  fontSize: 15,
                  fontWeight: FontWeight.w500,
                  height: 1.58,
                  color: c.text,
                ),
              ),
              const SizedBox(height: 8),
              Text(
                '可当场问：“先发不含导出的版本，\n还是顺延两天？”\n确认后直接更新 Linear 排期。',
                style: TextStyle(fontSize: 13.5, height: 1.56, color: c.muted),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            '支持 16 家语音、24 家模型与 12 家常用工具。\n记忆与录音仅存本机，随时可改、可删、可关。',
            style: TextStyle(fontSize: 12.5, height: 1.58, color: c.muted),
          ),
        ),
      ],
    ),
  );

  // Step 2: Audio source — zero-Shizuku mic default + brief playback capture intro.
  Widget _buildStep2(UiColors c) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(22, 24, 22, 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _header(c, '选择声音来源', '线下开会与面对面只需麦克风，随时可切换。'),
        const SizedBox(height: 16),
        _PaperCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              _SelectRow(
                title: '日常开会与面对面',
                subtitle: '手机或耳机麦克风，打开就能用',
                selected: _selectedCapture == CaptureMode.mic,
                onTap: () => setState(() => _selectedCapture = CaptureMode.mic),
              ),
              _insetDivider(c),
              _SelectRow(
                title: '同时录手机里的声音',
                subtitle: '支持网课、播客和允许内录的 App，开始时点一次允许即可',
                selected: _selectedCapture == CaptureMode.playback,
                onTap: () => setState(() => _selectedCapture = CaptureMode.playback),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        _PaperCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 14),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  '麦克风权限',
                  style: TextStyle(
                    fontSize: 14.5,
                    fontWeight: FontWeight.w500,
                    color: c.text,
                  ),
                ),
              ),
              if (_state.mic)
                Row(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(Icons.check_rounded, size: 15, color: c.text),
                    const SizedBox(width: 4),
                    Text(
                      '已开启',
                      style: TextStyle(
                        fontSize: 13,
                        fontWeight: FontWeight.w500,
                        color: c.text,
                      ),
                    ),
                  ],
                )
              else
                _SubtlePill(
                  label: '去开启',
                  onTap: () => unawaited(widget.native.requestMic()),
                ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4),
          child: Text(
            '如需在同一台手机外放或戴耳机接管微信、电话，可在设置中按需开启无障碍并发或 Shizuku 增强。',
            style: TextStyle(fontSize: 12.5, height: 1.58, color: c.muted),
          ),
        ),
      ],
    ),
  );

  // Step 3: Speech (16 presets) + AI (24 presets + same-vendor key reuse + ChatGPT OAuth).
  Widget _buildStep3(UiColors c) {
    final sPreset = speechPresetById(_speechPresetId);
    final lPreset = llmPresetById(_llmPresetId);
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 22, 22, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _header(c, '连接语音与 AI', '国内与海外服务均可接入，密钥只存本机。'),
          const SizedBox(height: 14),
          _PaperCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '语音识别',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: c.text,
                      ),
                    ),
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
                const SizedBox(height: 11),
                _InsetKeyField(
                  controller: _speechKeyCtrl,
                  hint: sPreset.keyOptional ? '可选：粘贴 API Key' : '粘贴 API Key',
                  obscure: !_revealSpeechKey,
                  onToggleObscure: () =>
                      setState(() => _revealSpeechKey = !_revealSpeechKey),
                ),
                const SizedBox(height: 11),
                Row(
                  children: [
                    _SubtlePill(
                      label: _testingSpeech ? '测试中…' : '测试连接',
                      onTap: _testingSpeech ? null : () => unawaited(_runSpeechTest()),
                    ),
                    if (_speechTestMsg != null) ...[
                      const SizedBox(width: 10),
                      Flexible(
                        child: Text(
                          _speechTestMsg!,
                          style: TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w500,
                            color: c.text,
                          ),
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ],
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '支持豆包、阿里云百炼、智谱、硅基流动、OpenAI、Groq、Gemini、Soniox 等 16 家；设备支持时也可选本机语音。',
                  style: TextStyle(fontSize: 12, height: 1.5, color: c.muted),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _PaperCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      'AI 助手',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: c.text,
                      ),
                    ),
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
                const SizedBox(height: 10),
                if (_canShareKey) ...[
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        '与语音识别共用同一份 Key',
                        style: TextStyle(fontSize: 13.5, color: c.text),
                      ),
                      Switch(
                        value: _shareKey,
                        onChanged: (v) => setState(() => _shareKey = v),
                      ),
                    ],
                  ),
                ],
                if (!_canShareKey || !_shareKey) ...[
                  const SizedBox(height: 4),
                  _InsetKeyField(
                    controller: _llmKeyCtrl,
                    hint: '粘贴模型 API Key',
                    obscure: !_revealLlmKey,
                    onToggleObscure: () =>
                        setState(() => _revealLlmKey = !_revealLlmKey),
                  ),
                  const SizedBox(height: 10),
                  Row(
                    children: [
                      _SubtlePill(
                        label: _testingLlm ? '测试中…' : '测试连接',
                        onTap: _testingLlm ? null : () => unawaited(_runLlmTest()),
                      ),
                      if (_llmTestMsg != null) ...[
                        const SizedBox(width: 10),
                        Flexible(
                          child: Text(
                            _llmTestMsg!,
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: c.text,
                            ),
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      ],
                    ],
                  ),
                ],
                const SizedBox(height: 10),
                SizedBox(
                  width: double.infinity,
                  height: 38,
                  child: OutlinedButton(
                    style: OutlinedButton.styleFrom(
                      backgroundColor: Colors.transparent,
                      foregroundColor: c.text,
                      side: BorderSide(color: c.line, width: 1),
                      shape: const StadiumBorder(),
                    ),
                    onPressed: () => unawaited(_openChatGptSignIn()),
                    child: Text(
                      widget.settings.chatGptSignedIn
                          ? '已登录 ChatGPT'
                          : '或用 ChatGPT 登录',
                      style: const TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                const SizedBox(height: 8),
                Text(
                  '内置 24 家国内外模型，也可切换其他厂商填 Key。',
                  style: TextStyle(fontSize: 12, height: 1.5, color: c.muted),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // Step 4: Bidirectional Memory + 12 curated MCP connectors (borderless subtle tiles).
  Widget _buildStep4(UiColors c) {
    final previewIds = const [
      'notion',
      'feishu',
      'linear',
      'github',
      'jira',
      'hubspot',
    ];
    final previewConnectors = [
      for (final id in previewIds) ?connectorPresetById(id),
    ];
    return SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(22, 22, 22, 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _header(c, '记忆与连接器', '记忆帮会中接上背景，连接器让会中直接推进。'),
          const SizedBox(height: 14),
          _PaperCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '个人记忆',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: c.text,
                      ),
                    ),
                    Switch(
                      value: _memoryOn,
                      onChanged: (v) => setState(() => _memoryOn = v),
                    ),
                  ],
                ),
                const SizedBox(height: 8),
                TextField(
                  controller: _memoryCtrl,
                  minLines: 2,
                  maxLines: 3,
                  style: TextStyle(fontSize: 13, height: 1.5, color: c.text),
                  decoration: InputDecoration(
                    hintText: '我在负责下周四的客户演示，\n要提前确认演示账号、网络和参会名单。',
                    hintStyle: TextStyle(fontSize: 13, height: 1.5, color: c.faint),
                    filled: true,
                    fillColor: c.background,
                    contentPadding: const EdgeInsets.all(12),
                    border: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide(color: c.line, width: uiHairline),
                    ),
                    enabledBorder: OutlineInputBorder(
                      borderRadius: BorderRadius.circular(10),
                      borderSide: BorderSide(color: c.line, width: uiHairline),
                    ),
                  ),
                ),
                const SizedBox(height: 10),
                Text(
                  '会中调用背景与提醒，也会持续沉淀新记忆，\n随时可改、可删、可关。',
                  style: TextStyle(fontSize: 12, height: 1.5, color: c.muted),
                ),
              ],
            ),
          ),
          const SizedBox(height: 14),
          _PaperCard(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  mainAxisAlignment: MainAxisAlignment.spaceBetween,
                  children: [
                    Text(
                      '外部连接器',
                      style: TextStyle(
                        fontSize: 15,
                        fontWeight: FontWeight.w600,
                        color: c.text,
                      ),
                    ),
                    GestureDetector(
                      onTap: () => unawaited(_openConnectors()),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '全部 12 家',
                            style: TextStyle(
                              fontSize: 12.5,
                              fontWeight: FontWeight.w500,
                              color: c.muted,
                            ),
                          ),
                          Icon(
                            Icons.chevron_right_rounded,
                            size: 16,
                            color: c.muted,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                GridView.count(
                  crossAxisCount: 2,
                  shrinkWrap: true,
                  physics: const NeverScrollableScrollPhysics(),
                  mainAxisSpacing: 8,
                  crossAxisSpacing: 8,
                  childAspectRatio: 3.1,
                  children: [
                    for (final preset in previewConnectors)
                      Builder(
                        builder: (ctx) {
                          final linked = widget.settings.mcpServers.any(
                            (s) => s.id == preset.id || s.url == preset.endpoint,
                          );
                          return InkWell(
                            borderRadius: BorderRadius.circular(10),
                            onTap: () => unawaited(_openConnectors()),
                            child: Container(
                              padding: const EdgeInsets.symmetric(horizontal: 12),
                              decoration: BoxDecoration(
                                color: c.surfaceSubtle,
                                borderRadius: BorderRadius.circular(10),
                              ),
                              child: Row(
                                children: [
                                  BrandIcon(
                                    id: preset.id,
                                    fallbackGlyph: preset.name,
                                    size: 20,
                                    radius: 5,
                                  ),
                                  const SizedBox(width: 8),
                                  Expanded(
                                    child: Text(
                                      preset.name,
                                      maxLines: 1,
                                      overflow: TextOverflow.ellipsis,
                                      style: TextStyle(
                                        fontSize: 13.5,
                                        fontWeight: FontWeight.w500,
                                        color: c.text,
                                      ),
                                    ),
                                  ),
                                  const SizedBox(width: 4),
                                  if (linked)
                                    Icon(Icons.check_rounded, size: 15, color: c.text)
                                  else
                                    Text(
                                      '连接',
                                      style: TextStyle(fontSize: 12, color: c.muted),
                                    ),
                                ],
                              ),
                            ),
                          );
                        },
                      ),
                  ],
                ),
                const SizedBox(height: 10),
                Text(
                  '会中可查文档与进度，确认后直接建待办、写纪要；\n支持任意 MCP 地址。',
                  style: TextStyle(fontSize: 12, height: 1.5, color: c.muted),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  // Step 5: Try it — coherent preview linked to Step 4 memory + elevated monochrome orb.
  Widget _buildStep5(UiColors c) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(22, 24, 22, 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _header(c, '现场试一句', '对着麦克风说一句日常安排，体验会中实时协助。'),
        const SizedBox(height: 16),
        _PaperCard(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('刚刚听到', style: TextStyle(fontSize: 12, color: c.muted)),
              const SizedBox(height: 8),
              Text(
                '“明天上午十点彩排下周四的演示，\n把流程先过一遍。”',
                style: TextStyle(
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                  height: 1.48,
                  color: c.text,
                ),
              ),
              const SizedBox(height: 14),
              Container(height: uiHairline, color: c.line),
              const SizedBox(height: 14),
              Text('会中实时协助', style: TextStyle(fontSize: 12, color: c.muted)),
              const SizedBox(height: 8),
              Text(
                '建议顺便问：\n“演示账号和现场网络谁来提前测？”',
                style: TextStyle(
                  fontSize: 14.5,
                  fontWeight: FontWeight.w500,
                  height: 1.5,
                  color: c.text,
                ),
              ),
              const SizedBox(height: 6),
              Text(
                '来自记忆：你重点盯账号、网络与参会名单，\n可顺手记待办。',
                style: TextStyle(fontSize: 13, height: 1.46, color: c.muted),
              ),
            ],
          ),
        ),
        const SizedBox(height: 14),
        _PaperCard(
          padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 13),
          child: Row(
            children: [
              Icon(Icons.check_rounded, size: 16, color: c.text),
              const SizedBox(width: 10),
              Text(
                _tryReady || _state.mic
                    ? '收音、记忆与实时协助已就绪'
                    : '点击下方按钮检测麦克风',
                style: TextStyle(
                  fontSize: 14,
                  fontWeight: FontWeight.w500,
                  color: c.text,
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 26),
        Center(
          child: Column(
            children: [
              Material(
                color: c.text,
                shape: const CircleBorder(),
                elevation: 4,
                shadowColor: Colors.black26,
                child: InkWell(
                  customBorder: const CircleBorder(),
                  onTap: () {
                    if (!_state.mic) {
                      unawaited(widget.native.requestMic());
                    }
                    setState(() => _tryReady = true);
                  },
                  child: SizedBox(
                    width: 76,
                    height: 76,
                    child: Icon(Icons.graphic_eq_rounded, size: 30, color: c.onText),
                  ),
                ),
              ),
              const SizedBox(height: 12),
              Text(
                _tryReady ? '再说一句试试' : '点一下试音',
                style: TextStyle(fontSize: 13, color: c.muted),
              ),
            ],
          ),
        ),
      ],
    ),
  );

  // Step 6: Optional extras — translation is optional, lock-screen glance ready.
  Widget _buildStep6(UiColors c) => SingleChildScrollView(
    padding: const EdgeInsets.fromLTRB(22, 24, 22, 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        _header(c, '按需开启', '按你的使用习惯开启，之后随时可在设置里调整。'),
        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text('可选功能', style: TextStyle(fontSize: 12, color: c.muted)),
        ),
        _PaperCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              _ToggleRow(
                title: '外语实时翻译',
                subtitle: '遇到跨语言对话时同步显示译文',
                value: _translateOn,
                onChanged: (v) => setState(() => _translateOn = v),
              ),
              _insetDivider(c),
              _ToggleRow(
                title: '锁屏实时卡片',
                subtitle: '锁屏上直接看最新转写、总结与提示',
                value: _lockScreenShow,
                onChanged: (v) => setState(() => _lockScreenShow = v),
              ),
              _insetDivider(c),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '悬浮字幕',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w500,
                              color: c.text,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '切到其他应用时继续看文字',
                            style: TextStyle(fontSize: 12.5, color: c.muted),
                          ),
                        ],
                      ),
                    ),
                    if (_state.overlay)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.check_rounded, size: 15, color: c.text),
                          const SizedBox(width: 4),
                          Text('已开启', style: TextStyle(fontSize: 13, color: c.text)),
                        ],
                      )
                    else
                      _SubtlePill(
                        label: '开启',
                        onTap: () => unawaited(widget.native.openOverlaySettings()),
                      ),
                  ],
                ),
              ),
              _insetDivider(c),
              Padding(
                padding: const EdgeInsets.all(16),
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            '通知权限',
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w500,
                              color: c.text,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            '后台通话和录音时保持运行',
                            style: TextStyle(fontSize: 12.5, color: c.muted),
                          ),
                        ],
                      ),
                    ),
                    if (_state.notifications)
                      Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(Icons.check_rounded, size: 15, color: c.text),
                          const SizedBox(width: 4),
                          Text('已开启', style: TextStyle(fontSize: 13, color: c.text)),
                        ],
                      )
                    else
                      _SubtlePill(
                        label: '开启',
                        onTap: () => unawaited(widget.native.requestNotifications()),
                      ),
                  ],
                ),
              ),
            ],
          ),
        ),
        const SizedBox(height: 16),
        Padding(
          padding: const EdgeInsets.only(left: 4, bottom: 8),
          child: Text('更多能力', style: TextStyle(fontSize: 12, color: c.muted)),
        ),
        _PaperCard(
          padding: EdgeInsets.zero,
          child: Column(
            children: [
              _InfoRow(
                title: '开会时实时联网核对',
                subtitle: '遇到数据或事实自动查证并附来源',
              ),
              _insetDivider(c),
              _InfoRow(
                title: '会中直连推进与后台常驻',
                subtitle: '对话进行中即可查资料、建待办与更新记忆',
              ),
            ],
          ),
        ),
      ],
    ),
  );

  Widget _header(UiColors c, String title, String lead) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text(
        title,
        style: TextStyle(
          fontSize: 28,
          fontWeight: FontWeight.w700,
          letterSpacing: -0.6,
          height: 1.18,
          color: c.text,
        ),
      ),
      const SizedBox(height: 8),
      Text(
        lead,
        style: TextStyle(fontSize: 14, height: 1.52, color: c.muted),
      ),
    ],
  );

  Widget _insetDivider(UiColors c) => Padding(
    padding: const EdgeInsets.symmetric(horizontal: 16),
    child: Container(height: uiHairline, color: c.line),
  );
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
          if (i > 0) const SizedBox(width: 6),
          Expanded(
            child: Container(
              height: 3.5,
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
        borderRadius: BorderRadius.circular(16),
        border: Border.all(color: c.line, width: uiHairline),
      ),
      child: child,
    );
  }
}

class _SelectRow extends StatelessWidget {
  const _SelectRow({
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return InkWell(
      onTap: onTap,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      fontSize: 15,
                      fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                      color: c.text,
                    ),
                  ),
                  const SizedBox(height: 3),
                  Text(
                    subtitle,
                    style: TextStyle(fontSize: 12.5, height: 1.44, color: c.muted),
                  ),
                ],
              ),
            ),
            if (selected)
              Padding(
                padding: const EdgeInsets.only(top: 2, left: 10),
                child: Icon(Icons.check_rounded, size: 18, color: c.text),
              ),
          ],
        ),
      ),
    );
  }
}

class _ToggleRow extends StatelessWidget {
  const _ToggleRow({
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Row(
        children: [
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  title,
                  style: TextStyle(
                    fontSize: 15,
                    fontWeight: FontWeight.w500,
                    color: c.text,
                  ),
                ),
                const SizedBox(height: 3),
                Text(
                  subtitle,
                  style: TextStyle(fontSize: 12.5, color: c.muted),
                ),
              ],
            ),
          ),
          Switch(value: value, onChanged: onChanged),
        ],
      ),
    );
  }
}

class _InfoRow extends StatelessWidget {
  const _InfoRow({required this.title, required this.subtitle});
  final String title;
  final String subtitle;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.all(16),
      child: SizedBox(
        width: double.infinity,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              title,
              style: TextStyle(
                fontSize: 15,
                fontWeight: FontWeight.w500,
                color: c.text,
              ),
            ),
            const SizedBox(height: 3),
            Text(
              subtitle,
              style: TextStyle(fontSize: 12.5, color: c.muted),
            ),
          ],
        ),
      ),
    );
  }
}

class _SubtlePill extends StatelessWidget {
  const _SubtlePill({required this.label, this.onTap});
  final String label;
  final VoidCallback? onTap;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return InkWell(
      borderRadius: BorderRadius.circular(999),
      onTap: onTap,
      child: Container(
        height: 32,
        padding: const EdgeInsets.symmetric(horizontal: 14),
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: c.surfaceSubtle,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          label,
          style: TextStyle(
            fontSize: 12.5,
            fontWeight: FontWeight.w500,
            color: onTap == null ? c.faint : c.text,
          ),
        ),
      ),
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
        height: 30,
        padding: EdgeInsets.fromLTRB(leading == null ? 11 : 7, 0, 10, 0),
        decoration: BoxDecoration(
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: c.line, width: 1),
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (leading != null) ...[
              leading!,
              const SizedBox(width: 6),
            ],
            Text(
              label,
              style: TextStyle(
                fontSize: 12.5,
                fontWeight: FontWeight.w500,
                color: c.text,
              ),
            ),
            const SizedBox(width: 3),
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
      height: 40,
      child: TextField(
        controller: controller,
        obscureText: obscure,
        style: TextStyle(fontSize: 13, color: c.text),
        decoration: InputDecoration(
          hintText: hint,
          hintStyle: TextStyle(fontSize: 13, color: c.faint),
          filled: true,
          fillColor: c.background,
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
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: c.line, width: uiHairline),
          ),
          enabledBorder: OutlineInputBorder(
            borderRadius: BorderRadius.circular(10),
            borderSide: BorderSide(color: c.line, width: uiHairline),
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
