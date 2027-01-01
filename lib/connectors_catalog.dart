/// Curated directory of 12 MCP connectors aligned with Voxt's
/// `VoxtConnectorDirectory.swift` plus arbitrary custom MCP URLs.
class ConnectorPreset {
  const ConnectorPreset({
    required this.id,
    required this.name,
    required this.endpoint,
    required this.websiteDomain,
    required this.summary,
    this.preferredTools = const [],
    this.keywords = const [],
  });

  final String id;
  final String name;
  final String endpoint;
  final String websiteDomain;
  final String summary;
  final List<String> preferredTools;
  final List<String> keywords;
}

const connectorPresets = <ConnectorPreset>[
  ConnectorPreset(
    id: 'notion',
    name: 'Notion',
    endpoint: 'https://mcp.notion.com/mcp',
    websiteDomain: 'notion.so',
    summary: '会中查排期与文档，确认后写入页面',
    preferredTools: ['notion-create-pages', 'create-pages', 'create_page'],
    keywords: ['notion', 'notes', 'wiki', 'docs', '笔记', '文档'],
  ),
  ConnectorPreset(
    id: 'feishu',
    name: '飞书',
    endpoint: 'https://mcp.feishu.cn/mcp',
    websiteDomain: 'feishu.cn',
    summary: '读取云文档并保存纪要与待办',
    preferredTools: ['create-doc', 'create_doc', 'create-document'],
    keywords: ['feishu', '飞书', '云文档', '妙记'],
  ),
  ConnectorPreset(
    id: 'lark',
    name: 'Lark',
    endpoint: 'https://mcp.larksuite.com/mcp',
    websiteDomain: 'larksuite.com',
    summary: '国际版飞书云文档与协作',
    preferredTools: ['create-doc', 'create_doc', 'create-document'],
    keywords: ['lark', 'docs', 'workspace', '国际版飞书'],
  ),
  ConnectorPreset(
    id: 'linear',
    name: 'Linear',
    endpoint: 'https://mcp.linear.app/mcp',
    websiteDomain: 'linear.app',
    summary: '查询项目排期，确认后创建或更新任务',
    preferredTools: ['save_document', 'save_issue', 'create_issue'],
    keywords: ['linear', 'issue', 'tasks', 'todos', '待办', '任务'],
  ),
  ConnectorPreset(
    id: 'confluence',
    name: 'Confluence',
    endpoint: 'https://mcp.atlassian.com/v1/mcp',
    websiteDomain: 'atlassian.com',
    summary: '检索团队空间并保存会议页面',
    preferredTools: ['createConfluencePage', 'create_page', 'create-page'],
    keywords: ['confluence', 'atlassian', 'wiki', '团队文档'],
  ),
  ConnectorPreset(
    id: 'asana',
    name: 'Asana',
    endpoint: 'https://mcp.asana.com/v2/mcp',
    websiteDomain: 'asana.com',
    summary: '把讨论结论同步为项目任务',
    preferredTools: ['asana_create_task', 'create_task', 'create-task'],
    keywords: ['asana', 'tasks', 'project', '任务'],
  ),
  ConnectorPreset(
    id: 'jira',
    name: 'Jira',
    endpoint: 'https://mcp.atlassian.com/v1/mcp',
    websiteDomain: 'atlassian.com',
    summary: '查询进度并新建跟进工单',
    preferredTools: ['createJiraIssue', 'create_issue', 'create-issue'],
    keywords: ['jira', 'atlassian', 'ticket', 'bug', '工单'],
  ),
  ConnectorPreset(
    id: 'github',
    name: 'GitHub',
    endpoint: 'https://api.githubcopilot.com/mcp/',
    websiteDomain: 'github.com',
    summary: '查阅仓库议题并同步待办或讨论',
    preferredTools: ['create_issue', 'add_issue_comment', 'create-issue'],
    keywords: ['github', 'issue', 'pr', 'repo', '代码'],
  ),
  ConnectorPreset(
    id: 'todoist',
    name: 'Todoist',
    endpoint: 'https://ai.todoist.net/mcp',
    websiteDomain: 'todoist.com',
    summary: '把行动项快速转成个人待办',
    preferredTools: ['add-tasks', 'add_task', 'create_task'],
    keywords: ['todoist', 'todo', 'checklist', '待办'],
  ),
  ConnectorPreset(
    id: 'clickup',
    name: 'ClickUp',
    endpoint: 'https://mcp.clickup.com/mcp',
    websiteDomain: 'clickup.com',
    summary: '同步任务、文档与项目状态',
    preferredTools: ['clickup_create_task', 'create_task', 'create-task'],
    keywords: ['clickup', 'task', 'doc', 'project'],
  ),
  ConnectorPreset(
    id: 'monday',
    name: 'monday.com',
    endpoint: 'https://mcp.monday.com/mcp',
    websiteDomain: 'monday.com',
    summary: '把会议跟进项写入协作看板',
    preferredTools: ['create_item', 'create-item', 'create_update'],
    keywords: ['monday', 'board', 'item', '看板'],
  ),
  ConnectorPreset(
    id: 'hubspot',
    name: 'HubSpot',
    endpoint: 'https://mcp.hubspot.com',
    websiteDomain: 'hubspot.com',
    summary: '查阅客户记录并同步跟进笔记',
    preferredTools: ['create_note', 'create-note', 'create_task'],
    keywords: ['hubspot', 'crm', 'sales', 'contact', '客户'],
  ),
];

ConnectorPreset? connectorPresetById(String id) {
  final lower = id.trim().toLowerCase();
  for (final c in connectorPresets) {
    if (c.id == lower) return c;
  }
  return null;
}

List<ConnectorPreset> filterConnectorPresets(String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return connectorPresets;
  return [
    for (final c in connectorPresets)
      if (c.name.toLowerCase().contains(q) ||
          c.id.toLowerCase().contains(q) ||
          c.summary.toLowerCase().contains(q) ||
          c.keywords.any((k) => k.toLowerCase().contains(q)))
        c,
  ];
}
