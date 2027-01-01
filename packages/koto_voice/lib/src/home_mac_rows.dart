import 'dart:async';

import 'package:flutter/material.dart';
import 'package:koto_ui/koto_ui.dart';

import 'home_mac.dart';

/// 家里的 Mac: pair, get the user's voice onto the Mac, turn it on, unpair.
class HomeMacSection extends StatefulWidget {
  const HomeMacSection({
    super.key,
    required this.settings,
    required this.hasKey,
    required this.fallbackVoice,
    required this.onRecord,
    required this.device,
    this.recordHint = '重新克隆一次声音会一起传过去',
    this.api,
    this.onChanged,
  });

  final HomeMacSettings settings;

  /// A Soniox key is saved: the clone that also reaches the Mac needs it.
  /// Pass true when [onRecord] does not need Soniox.
  final bool hasKey;

  /// The Soniox voice that speaks when the Mac cannot, as the rows name it.
  final String fallbackVoice;

  /// Opens the voice clone, whose clip also goes to the Mac.
  final VoidCallback onRecord;

  /// What [onRecord] does, ending the rows that say the Mac has no voice.
  final String recordHint;

  /// This app's name, shown on the Mac when it asks to approve the pairing.
  final String device;

  /// The Mac's API with a token; the real one by default.
  final HomeMacApi Function(String token)? api;

  /// A setting changed here.
  final VoidCallback? onChanged;

  @override
  State<HomeMacSection> createState() => _HomeMacSectionState();
}

class _HomeMacSectionState extends State<HomeMacSection> {
  /// The Mac's state as GET /v1/status said, null while unchecked.
  String? _macState;

  HomeMacSettings get settings => widget.settings;
  HomeMacApi _api(String token) =>
      (widget.api ?? (t) => HomeMacApi(token: t))(token);

  void _changed() {
    widget.onChanged?.call();
    if (mounted) setState(() {});
  }

  Future<void> _checkMac() async {
    if (settings.macToken.isEmpty || settings.macVoiceId.isEmpty) return;
    String text;
    try {
      final st = await _api(settings.macToken).status(settings.macVoiceId);
      text = !st.voiceExists
          ? 'Mac 上没有你的声音，${widget.recordHint}'
          : switch (st.model) {
              'ready' => 'Mac 已就绪',
              'loading' => 'Mac 正在加载模型',
              'unloaded' => 'Mac 空闲，开始时会加载模型，头几句用 Soniox',
              'offline' => 'Mac 上的合成服务没运行，这时全部用 Soniox',
              final m => 'Mac 返回 $m',
            };
    } on HomeMacException catch (e) {
      if (e.type == 'unauthorized') {
        // Revoked on the Mac: the rows offer 配对 again.
        await settings.setMacToken('');
        _macState = null;
        _changed();
        return;
      }
      text = '$e，这时全部用 Soniox';
    }
    if (mounted) setState(() => _macState = text);
  }

  Future<void> _pair() async {
    final token = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => HomeMacPairDialog(api: _api(''), device: widget.device),
    );
    if (token == null) return;
    await settings.setMacToken(token);
    _macState = null;
    _changed();
    unawaited(_checkMac());
  }

  Future<void> _unpair() async {
    final voice = settings.macVoiceId, token = settings.macToken;
    if (voice.isNotEmpty &&
        !await confirmAction(
          context,
          title: '取消配对？',
          body: '这台手机不再用家里的 Mac 合成，Mac 上存的你的声音也一起删除',
          action: '取消配对',
          destructive: true,
        )) {
      return;
    }
    if (voice.isNotEmpty) {
      unawaited(_api(token).deleteVoice(voice).catchError((_) {}));
    }
    await settings.setMacToken('');
    await settings.setMacVoice('');
    await settings.setUseMac(false);
    _macState = null;
    _changed();
  }

  @override
  Widget build(BuildContext context) {
    final rows = <Widget>[];
    if (settings.macToken.isEmpty) {
      rows.add(
        Cell(
          title: '配对家里的 Mac',
          detail: settings.macVoiceId.isEmpty
              ? '用你自己的 Mac 合成你的声音，Mac 来不及的句子改用 Soniox'
              : 'Mac 撤销了这台手机的配对，重新配对后接着用',
          trailing: Link('配对', onPressed: _pair),
        ),
      );
    } else if (settings.macVoiceId.isEmpty) {
      rows.addAll([
        Cell(
          title: '把我的声音传到 Mac',
          detail: !widget.hasKey
              ? '已配对。先填写 Soniox API Key，再重新克隆一次声音传过去'
              : '已配对。Mac 还没有你的声音，${widget.recordHint}',
          enabled: widget.hasKey,
          trailing: widget.hasKey
              ? Link('录音', onPressed: widget.onRecord)
              : null,
        ),
        Cell(title: '取消配对', destructive: true, onTap: _unpair),
      ]);
    } else {
      if (_macState == null) unawaited(_checkMac());
      rows.addAll([
        Cell(
          title: '用家里的 Mac 合成',
          detail:
              '${_macState ?? '正在检查 Mac'}。Mac 来不及的句子改用 Soniox 的「${widget.fallbackVoice}」',
          switchValue: settings.useMac,
          onSwitch: (v) async {
            await settings.setUseMac(v);
            _changed();
          },
        ),
        Cell(title: '取消配对并删除 Mac 上的声音', destructive: true, onTap: _unpair),
      ]);
    }
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const GroupLabel('家里的 Mac'),
        Group(children: rows),
      ],
    );
  }
}

/// Asks the Mac to pair and waits for its owner to approve on the Mac; pops
/// with the token, or null when cancelled.
class HomeMacPairDialog extends StatefulWidget {
  const HomeMacPairDialog({super.key, required this.api, required this.device});
  final HomeMacApi api;
  final String device;

  @override
  State<HomeMacPairDialog> createState() => _HomeMacPairDialogState();
}

class _HomeMacPairDialogState extends State<HomeMacPairDialog> {
  String? _code, _error;
  Timer? _poll;
  bool _gone = false;

  @override
  void initState() {
    super.initState();
    unawaited(_start());
  }

  @override
  void dispose() {
    _gone = true;
    _poll?.cancel();
    super.dispose();
  }

  Future<void> _start() async {
    _poll?.cancel();
    setState(() {
      _code = null;
      _error = null;
    });
    try {
      final p = await widget.api.pair(widget.device);
      if (_gone) return;
      setState(() => _code = p.code);
      _poll = Timer.periodic(const Duration(seconds: 2), (t) async {
        try {
          final s = await widget.api.pairStatus(p.requestId);
          if (_gone || !mounted) return;
          switch (s.status) {
            case 'approved' when s.token != null:
              t.cancel();
              Navigator.pop(context, s.token);
            case 'denied':
              t.cancel();
              setState(() => _error = 'Mac 上拒绝了这次配对');
            case 'expired':
              t.cancel();
              setState(() => _error = '5 分钟内没有批准，已过期');
          }
        } on HomeMacException catch (_) {
          // A missed poll; the next one tries again.
        }
      });
    } on HomeMacException catch (e) {
      if (!_gone) setState(() => _error = '$e');
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return AlertDialog(
      title: const Text('和家里的 Mac 配对'),
      content: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (_error != null)
            Note(_error!, tone: NoteTone.error)
          else if (_code == null)
            const Note('正在连接家里的 Mac…', busy: true)
          else ...[
            const Text('在 Mac 上打开本机语音合成页面，核对这 6 位数后点批准：'),
            const SizedBox(height: UiSpace.m),
            Text(
              _code!,
              style: TextStyle(
                fontSize: UiType.title,
                fontWeight: FontWeight.w600,
                color: c.text,
              ),
            ),
            const SizedBox(height: UiSpace.m),
            const Text('只能在 Mac 上批准，因为配好后这台手机就能用你的声音说话。'),
          ],
        ],
      ),
      actions: [
        if (_error != null) Link('重试', onPressed: _start),
        Link('取消', onPressed: () => Navigator.pop(context)),
      ],
    );
  }
}
