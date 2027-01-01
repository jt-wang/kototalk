import 'dart:async';

import 'package:flutter/material.dart';
import 'package:koto_meeting_notes/mcp_client.dart';
import 'package:koto_meeting_notes/meeting_markdown.dart';
import 'package:koto_ui/koto_ui.dart';

import 'brand_icon.dart';
import 'connectors_catalog.dart';
import 'record.dart';
import 'settings.dart';

/// Manage external Streamable HTTP MCP servers in 通话翻译 Settings.
class McpServersPage extends StatefulWidget {
  const McpServersPage({
    super.key,
    required this.settings,
    this.transport,
  });

  final CallSettings settings;
  final McpTransport? transport;

  @override
  State<McpServersPage> createState() => _McpServersPageState();
}

class _McpServersPageState extends State<McpServersPage> {
  Future<void> _editServer({
    McpServerConfig? existing,
    ConnectorPreset? preset,
  }) async {
    final saved = await showModalBottomSheet<bool>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _McpServerEditorSheet(
        settings: widget.settings,
        existing: existing,
        preset: preset,
        transport: widget.transport,
      ),
    );
    if (saved == true && mounted) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('已保存 MCP 服务')));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = widget.settings;
    return Scaffold(
      appBar: AppBar(
        title: const Text('外部 MCP 服务'),
        actions: [
          IconButton(
            tooltip: '添加 MCP 服务',
            icon: const Icon(Icons.add_rounded),
            onPressed: () => unawaited(_editServer()),
          ),
        ],
      ),
      body: ListenableBuilder(
        listenable: s,
        builder: (context, _) {
          final servers = s.mcpServers;
          return ListView(
            padding: const EdgeInsets.fromLTRB(UiSpace.l, UiSpace.s, UiSpace.l, 32),
            children: [
              if (servers.isNotEmpty) ...[
                const GroupLabel('已连接的连接器'),
                Group(
                  children: [
                    for (final srv in servers)
                      Cell(
                        key: ValueKey('mcp-server-${srv.id}'),
                        leading: BrandIcon(
                          id: srv.id,
                          fallbackGlyph: srv.displayName,
                          size: 28,
                          radius: 7,
                        ),
                        title: srv.displayName,
                        value: srv.defaultTool.isEmpty ? '已配置' : srv.defaultTool,
                        detail: [
                          srv.url,
                          if (srv.hasToken) '已配置 Token',
                        ].join('\n'),
                        chevron: true,
                        onTap: () => unawaited(_editServer(existing: srv)),
                      ),
                  ],
                ),
                const GroupFooter('Token 存在系统密钥库，不写入日志。仅支持 https://（本机调试允许 http://127.0.0.1）。'),
                const SizedBox(height: UiSpace.l),
              ] else ...[
                const GroupFooter(
                  '连接常用工具后，会中可直接查阅排期与文档，并在你确认后创建待办或写入纪要。',
                ),
                const SizedBox(height: UiSpace.m),
              ],
              const GroupLabel('常用连接器（12 家）'),
              Group(
                children: [
                  for (final preset in connectorPresets)
                    Builder(
                      builder: (ctx) {
                        final linked = servers.where(
                          (srv) =>
                              srv.id == preset.id ||
                              srv.url == preset.endpoint,
                        ).firstOrNull;
                        return Cell(
                          key: ValueKey('mcp-preset-${preset.id}'),
                          leading: BrandIcon(
                            id: preset.id,
                            fallbackGlyph: preset.name,
                            size: 28,
                            radius: 7,
                          ),
                          title: preset.name,
                          detail: preset.summary,
                          value: linked != null ? '已连接' : '连接',
                          chevron: true,
                          onTap: () => unawaited(
                            _editServer(existing: linked, preset: preset),
                          ),
                        );
                      },
                    ),
                ],
              ),
              const SizedBox(height: UiSpace.l),
              Button(
                '添加自定义 MCP 地址',
                primary: false,
                expand: true,
                onPressed: () => unawaited(_editServer()),
              ),
            ],
          );
        },
      ),
    );
  }
}

class _McpServerEditorSheet extends StatefulWidget {
  const _McpServerEditorSheet({
    required this.settings,
    this.existing,
    this.preset,
    this.transport,
  });

  final CallSettings settings;
  final McpServerConfig? existing;
  final ConnectorPreset? preset;
  final McpTransport? transport;

  @override
  State<_McpServerEditorSheet> createState() => _McpServerEditorSheetState();
}

class _McpServerEditorSheetState extends State<_McpServerEditorSheet> {
  late final TextEditingController _name = TextEditingController(
    text: widget.existing?.name ?? widget.preset?.name ?? '',
  );
  late final TextEditingController _url = TextEditingController(
    text: widget.existing?.url ?? widget.preset?.endpoint ?? '',
  );
  final _token = TextEditingController();
  String _defaultTool = '';
  List<McpTool> _tools = const [];
  bool _testing = false;
  bool _saving = false;
  bool _tokenLoaded = false;
  String? _status;
  bool _error = false;

  @override
  void initState() {
    super.initState();
    _defaultTool =
        widget.existing?.defaultTool ??
        widget.preset?.preferredTools.firstOrNull ??
        '';
    if (widget.existing != null) {
      unawaited(
        widget.settings.readMcpToken(widget.existing!).then((value) {
          if (!mounted) return;
          _token.text = value ?? '';
          setState(() => _tokenLoaded = true);
        }),
      );
    } else {
      _tokenLoaded = true;
    }
  }

  @override
  void dispose() {
    _name.dispose();
    _url.dispose();
    _token.dispose();
    super.dispose();
  }

  Future<void> _test() async {
    FocusManager.instance.primaryFocus?.unfocus();
    setState(() {
      _testing = true;
      _status = null;
      _error = false;
    });
    try {
      final client = McpHttpClient(
        url: _url.text.trim(),
        bearerToken: _token.text.trim().isEmpty ? null : _token.text.trim(),
        clientName: 'kototalk',
        transport: widget.transport,
      );
      await client.initialize();
      final tools = await client.listTools();
      if (!mounted) return;
      setState(() {
        _tools = tools;
        if (_defaultTool.isEmpty && tools.isNotEmpty) {
          _defaultTool = tools.first.name;
        }
        _status = tools.isEmpty
            ? '连接成功，但服务没有暴露任何工具'
            : '连接成功，拉取到 ${tools.length} 个工具';
        _error = false;
      });
    } on McpException catch (e) {
      if (!mounted) return;
      setState(() {
        _status = e.toString();
        _error = true;
      });
    } finally {
      if (mounted) setState(() => _testing = false);
    }
  }

  Future<void> _save() async {
    FocusManager.instance.primaryFocus?.unfocus();
    final urlText = _url.text.trim();
    try {
      validateMcpUrl(urlText);
    } on McpException catch (e) {
      setState(() {
        _status = e.message;
        _error = true;
      });
      return;
    }
    setState(() => _saving = true);
    try {
      final id =
          widget.existing?.id ??
          'mcp_${DateTime.now().millisecondsSinceEpoch}';
      final cfg = McpServerConfig(
        id: id,
        name: _name.text.trim(),
        url: urlText,
        defaultTool: _defaultTool,
        hasToken: _token.text.trim().isNotEmpty,
      );
      await widget.settings.saveMcpServer(
        cfg,
        bearerToken: _tokenLoaded ? _token.text.trim() : null,
      );
      if (mounted) Navigator.pop(context, true);
    } finally {
      if (mounted) setState(() => _saving = false);
    }
  }

  Future<void> _delete() async {
    final existing = widget.existing;
    if (existing == null) return;
    final ok = await confirmAction(
      context,
      title: '删除这个 MCP 服务？',
      body: existing.displayName,
      action: '删除',
      destructive: true,
    );
    if (!ok || !mounted) return;
    await widget.settings.deleteMcpServer(existing.id);
    if (mounted) Navigator.pop(context, false);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        UiSpace.l,
        0,
        UiSpace.l,
        MediaQuery.viewInsetsOf(context).bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              widget.existing == null ? '添加外部 MCP' : '编辑外部 MCP',
              style: TextStyle(
                fontSize: UiType.item,
                fontWeight: FontWeight.w600,
                color: c.text,
              ),
            ),
            const SizedBox(height: UiSpace.m),
            TextField(
              key: const ValueKey('mcp-name-field'),
              controller: _name,
              decoration: const InputDecoration(
                labelText: '名称（选填）',
                hintText: '例如：我的 Notion MCP / 飞书同步',
              ),
            ),
            const SizedBox(height: UiSpace.m),
            TextField(
              key: const ValueKey('mcp-url-field'),
              controller: _url,
              keyboardType: TextInputType.url,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Streamable HTTP 地址',
                hintText: 'https://mcp.example.com/mcp',
              ),
            ),
            const SizedBox(height: UiSpace.m),
            TextField(
              key: const ValueKey('mcp-token-field'),
              controller: _token,
              obscureText: true,
              autocorrect: false,
              decoration: const InputDecoration(
                labelText: 'Bearer Token（选填）',
                hintText: '无认证可留空',
              ),
            ),
            const SizedBox(height: UiSpace.m),
            Button(
              _testing ? '正在测试并拉取工具…' : '测试连接并拉取工具',
              primary: false,
              expand: true,
              onPressed: _testing || _saving ? null : _test,
            ),
            if (_status != null)
              Padding(
                padding: const EdgeInsets.only(top: UiSpace.s),
                child: Note(
                  _status!,
                  tone: _error ? NoteTone.error : NoteTone.success,
                ),
              ),
            if (_tools.isNotEmpty) ...[
              const GroupLabel('默认推送工具'),
              Group(
                children: [
                  for (final tool in _tools)
                    Cell(
                      key: ValueKey('mcp-tool-${tool.name}'),
                      title: tool.name,
                      detail: tool.description.isEmpty ? null : tool.description,
                      trailing: _defaultTool == tool.name
                          ? Icon(Icons.check_rounded, color: c.text, size: 20)
                          : null,
                      onTap: () => setState(() => _defaultTool = tool.name),
                    ),
                ],
              ),
            ] else if (_defaultTool.isNotEmpty) ...[
              const SizedBox(height: UiSpace.s),
              Text(
                '当前默认工具：$_defaultTool',
                style: TextStyle(fontSize: UiType.small, color: c.muted),
              ),
            ],
            const SizedBox(height: UiSpace.l),
            Row(
              children: [
                if (widget.existing != null) ...[
                  Link('删除', destructive: true, onPressed: _delete),
                  const SizedBox(width: UiSpace.m),
                ],
                Expanded(
                  child: Button(
                    _saving ? '正在保存…' : '保存',
                    expand: true,
                    onPressed: _saving ? null : _save,
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

/// Bottom sheet to push one or more [CallRecord]s to a configured MCP server.
Future<void> showMcpPushSheet(
  BuildContext context, {
  required CallSettings settings,
  required List<CallRecord> records,
  McpTransport? transport,
}) => showModalBottomSheet<void>(
  context: context,
  isScrollControlled: true,
  builder: (_) => _McpPushSheet(
    settings: settings,
    records: records,
    transport: transport,
  ),
);

class _McpPushSheet extends StatefulWidget {
  const _McpPushSheet({
    required this.settings,
    required this.records,
    this.transport,
  });

  final CallSettings settings;
  final List<CallRecord> records;
  final McpTransport? transport;

  @override
  State<_McpPushSheet> createState() => _McpPushSheetState();
}

class _McpPushSheetState extends State<_McpPushSheet> {
  McpServerConfig? _selectedServer;
  List<McpTool> _tools = const [];
  McpTool? _selectedTool;
  bool _loadingTools = false;
  bool _pushing = false;
  String? _message;
  bool _isError = false;

  @override
  void initState() {
    super.initState();
    final enabled = widget.settings.mcpServers.where((s) => s.enabled).toList();
    if (enabled.isNotEmpty) {
      _selectedServer = enabled.first;
      unawaited(_loadTools(enabled.first));
    }
  }

  Future<McpHttpClient> _clientFor(McpServerConfig server) async {
    final token = await widget.settings.readMcpToken(server);
    return McpHttpClient(
      url: server.url,
      bearerToken: token,
      clientName: 'kototalk',
      transport: widget.transport,
    );
  }

  Future<void> _loadTools(McpServerConfig server) async {
    setState(() {
      _loadingTools = true;
      _message = null;
      _isError = false;
      _tools = const [];
      _selectedTool = null;
    });
    try {
      final client = await _clientFor(server);
      await client.initialize();
      final tools = await client.listTools();
      if (!mounted) return;
      final preferred =
          tools.where((t) => t.name == server.defaultTool).firstOrNull ??
          tools.firstOrNull;
      setState(() {
        _tools = tools;
        _selectedTool = preferred;
      });
    } on McpException catch (e) {
      if (!mounted) return;
      setState(() {
        _message = e.toString();
        _isError = true;
      });
    } finally {
      if (mounted) setState(() => _loadingTools = false);
    }
  }

  Future<void> _push() async {
    final server = _selectedServer;
    final toolName = _selectedTool?.name ?? server?.defaultTool ?? '';
    if (server == null || toolName.isEmpty) return;
    setState(() {
      _pushing = true;
      _message = null;
      _isError = false;
    });
    try {
      final client = await _clientFor(server);
      await client.initialize();
      final exportedAt = DateTime.now().toUtc();
      final rs = widget.records;
      final title = rs.length == 1
          ? rs.single.title
          : '${rs.length} 通会议记录汇总';
      final date = rs.first.startedAt.toIso8601String();
      final summary = renderMergedCallsMarkdown(
        rs,
        exportedAt: exportedAt,
        summaryOnly: true,
      );
      final markdown = rs.length == 1
          ? renderMeetingMarkdown(meetingDocument(rs.single, exportedAt: exportedAt))
          : renderMergedCallsMarkdown(rs, exportedAt: exportedAt);
      final actionItems = [
        for (final r in rs)
          if (r.minutes != null)
            for (final a in r.minutes!.actions) a.task,
      ];
      final args = buildMcpMeetingArguments(
        _selectedTool,
        title: title,
        summary: summary,
        markdown: markdown,
        date: date,
        actionItems: actionItems,
      );
      final res = await client.callTool(toolName, args);
      if (!mounted) return;
      setState(() {
        _message = res.text;
        _isError = res.isError;
      });
    } on McpException catch (e) {
      if (!mounted) return;
      setState(() {
        _message = e.toString();
        _isError = true;
      });
    } finally {
      if (mounted) setState(() => _pushing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final servers = widget.settings.mcpServers.where((s) => s.enabled).toList();
    return Padding(
      padding: EdgeInsets.fromLTRB(
        UiSpace.l,
        0,
        UiSpace.l,
        MediaQuery.viewInsetsOf(context).bottom + 24,
      ),
      child: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '推送到外部 MCP（${widget.records.length} 通记录）',
              style: TextStyle(
                fontSize: UiType.item,
                fontWeight: FontWeight.w600,
                color: c.text,
              ),
            ),
            const SizedBox(height: UiSpace.m),
            if (servers.isEmpty) ...[
              Text(
                '还没有配置外部 MCP 服务。先添加一个支持 Streamable HTTP 的 MCP 服务即可一键推送会议纪要。',
                style: TextStyle(fontSize: UiType.body, color: c.muted),
              ),
              const SizedBox(height: UiSpace.l),
              Button(
                '去配置 MCP 服务',
                expand: true,
                onPressed: () {
                  Navigator.pop(context);
                  Navigator.push(
                    context,
                    MaterialPageRoute<void>(
                      builder: (_) => McpServersPage(
                        settings: widget.settings,
                        transport: widget.transport,
                      ),
                    ),
                  );
                },
              ),
            ] else ...[
              Wrap(
                spacing: UiSpace.s,
                runSpacing: UiSpace.s,
                children: [
                  for (final s in servers)
                    PillChip(
                      label: s.displayName,
                      active: _selectedServer?.id == s.id,
                      onTap: () {
                        setState(() => _selectedServer = s);
                        unawaited(_loadTools(s));
                      },
                    ),
                ],
              ),
              const SizedBox(height: UiSpace.m),
              if (_loadingTools)
                const Note('正在获取 MCP 工具列表…', busy: true)
              else if (_tools.isNotEmpty) ...[
                const GroupLabel('选择目标工具'),
                Group(
                  children: [
                    for (final tool in _tools)
                      Cell(
                        title: tool.name,
                        detail: tool.description.isEmpty ? null : tool.description,
                        trailing: _selectedTool?.name == tool.name
                            ? Icon(Icons.check_rounded, size: 20, color: c.text)
                            : null,
                        onTap: () => setState(() => _selectedTool = tool),
                      ),
                  ],
                ),
              ],
              if (_message != null)
                Padding(
                  padding: const EdgeInsets.only(top: UiSpace.s),
                  child: Note(
                    _message!,
                    tone: _isError ? NoteTone.error : NoteTone.success,
                  ),
                ),
              const SizedBox(height: UiSpace.l),
              Button(
                _pushing ? '正在推送…' : '立即推送',
                expand: true,
                onPressed:
                    _pushing ||
                        _loadingTools ||
                        (_selectedTool == null &&
                            (_selectedServer?.defaultTool.isEmpty ?? true))
                    ? null
                    : _push,
              ),
            ],
          ],
        ),
      ),
    );
  }
}
