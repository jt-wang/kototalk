import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:koto_ui/koto_ui.dart';

import 'brand_icon.dart';
import 'record.dart';

/// A single bundled open-source project notice shown inside KotoTalk.
class OpenSourceLicense {
  const OpenSourceLicense({
    required this.id,
    required this.name,
    required this.author,
    required this.url,
    required this.licenseName,
    required this.summary,
    required this.licenseText,
  });

  final String id;
  final String name;
  final String author;
  final String url;
  final String licenseName;
  final String summary;
  final String licenseText;

  String get displayUrl =>
      url.replaceFirst('https://', '').replaceFirst('http://', '');
}

/// Attribution record for a third-party brand or logo shown inside KotoTalk.
class ThirdPartyTrademarkNotice {
  const ThirdPartyTrademarkNotice({
    required this.id,
    required this.brand,
    required this.owner,
    this.iconId,
  });

  final String id;
  final String brand;
  final String owner;
  final String? iconId;
}

const _apache2Text = '''
Apache License
Version 2.0, January 2004
http://www.apache.org/licenses/

Licensed under the Apache License, Version 2.0 (the "License"); you may not use this file except in compliance with the License. You may obtain a copy of the License at:

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software distributed under the License is distributed on an "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied. See the License for the specific language governing permissions and limitations under the License.
''';

String _mitText(String copyright) => '''
MIT License

$copyright

Permission is hereby granted, free of charge, to any person obtaining a copy of this software and associated documentation files (the "Software"), to deal in the Software without restriction, including without limitation the rights to use, copy, modify, merge, publish, distribute, sublicense, and/or sell copies of the Software, and to permit persons to whom the Software is furnished to do so, subject to the following conditions:

The above copyright notice and this permission notice shall be included in all copies or substantial portions of the Software.

THE SOFTWARE IS PROVIDED "AS IS", WITHOUT WARRANTY OF ANY KIND, EXPRESS OR IMPLIED, INCLUDING BUT NOT LIMITED TO THE WARRANTIES OF MERCHANTABILITY, FITNESS FOR A PARTICULAR PURPOSE AND NONINFRINGEMENT. IN NO EVENT SHALL THE AUTHORS OR COPYRIGHT HOLDERS BE LIABLE FOR ANY CLAIM, DAMAGES OR OTHER LIABILITY, WHETHER IN AN ACTION OF CONTRACT, TORT OR OTHERWISE, ARISING FROM, OUT OF OR IN CONNECTION WITH THE SOFTWARE OR THE USE OR OTHER DEALINGS IN THE SOFTWARE.
''';

final bundledOpenSourceLicenses = <OpenSourceLicense>[
  OpenSourceLicense(
    id: 'kototalk',
    name: 'KotoTalk',
    author: 'Copyright 2026 Jingtao Wang (jingtao.io)',
    url: 'https://github.com/jt-wang/kototalk',
    licenseName: 'Apache-2.0',
    summary: 'Main Android and companion iOS application',
    licenseText: 'Copyright 2026 Jingtao Wang (https://jingtao.io)\n\n$_apache2Text',
  ),
  OpenSourceLicense(
    id: 'kotocore',
    name: 'KotoCore',
    author: 'Copyright (c) 2026 Jingtao Wang',
    url: 'https://github.com/jt-wang/kotocore',
    licenseName: 'MIT',
    summary: 'Cross-platform session lifecycle, turn isolation, and MCP runtime',
    licenseText: _mitText('Copyright (c) 2026 Jingtao Wang'),
  ),
  OpenSourceLicense(
    id: 'voxt',
    name: 'Voxt (SGLang-Omni)',
    author: 'Copyright 2026 ActNow and the SGLang-Omni Team',
    url: 'https://github.com/sgl-project/sglang-omni',
    licenseName: 'Apache-2.0',
    summary:
        'Provider and connector directory design, bundled brand icon assets, privacy-tiered DiagnosticsLog architecture, energy VAD and SpeechGate, ASR protocol/error helpers, and open-source license notice UI patterns',
    licenseText:
        'Copyright 2026 ActNow and the SGLang-Omni Team\n\n$_apache2Text',
  ),
  OpenSourceLicense(
    id: 'shizuku_api',
    name: 'Shizuku-API',
    author: 'Copyright (c) 2021 RikkaW',
    url: 'https://github.com/RikkaApps/Shizuku-API',
    licenseName: 'MIT',
    summary: 'Trimmed Shizuku IPC AIDL interfaces for optional call-audio capture',
    licenseText: _mitText('Copyright (c) 2021 RikkaW'),
  ),
  OpenSourceLicense(
    id: 'gtcrn',
    name: 'GTCRN',
    author: 'Copyright (c) 2024 Xiaobin Rong',
    url: 'https://github.com/Xiaobin-Rong/gtcrn',
    licenseName: 'MIT',
    summary:
        'Ultralow-complexity speech enhancement model weights (ICASSP 2024) used in native/koto_dsp',
    licenseText: _mitText('Copyright (c) 2024 Xiaobin Rong'),
  ),
  OpenSourceLicense(
    id: 'flutter_agent_harness',
    name: 'flutter_agent_harness',
    author: 'IstiN (pinned 1.0.927)',
    url: 'https://github.com/IstiN/flutter_agent_harness',
    licenseName: 'MIT',
    summary:
        'Pure-Dart agent loop, steering/follow-up queues, and live web verification tools',
    licenseText: _mitText('Copyright (c) IstiN'),
  ),
  OpenSourceLicense(
    id: 'flutter_agent_memory',
    name: 'flutter_agent_memory',
    author: 'IstiN (pinned 0.3.2)',
    url: 'https://github.com/IstiN/flutter_agent_memory',
    licenseName: 'MIT',
    summary:
        'Local persistent agent memory store with capture deduplication, deletion tombstones, and offline BM25 search',
    licenseText: _mitText('Copyright (c) IstiN'),
  ),
];

/// Complete directory of third-party brands and trademark owners referenced in
/// KotoTalk's speech, LLM, and connector directories. Logos are used solely to
/// identify supported services and imply no affiliation or endorsement.
const thirdPartyTrademarkNotices = <ThirdPartyTrademarkNotice>[
  ThirdPartyTrademarkNotice(
    id: 'aliyun',
    brand: 'Alibaba Cloud, Qwen',
    owner: 'Alibaba Group Holding Limited',
    iconId: 'aliyun',
  ),
  ThirdPartyTrademarkNotice(
    id: 'anthropic',
    brand: 'Anthropic, Claude',
    owner: 'Anthropic, PBC',
    iconId: 'anthropic',
  ),
  ThirdPartyTrademarkNotice(
    id: 'asana',
    brand: 'Asana',
    owner: 'Asana, Inc.',
    iconId: 'asana',
  ),
  ThirdPartyTrademarkNotice(
    id: 'atlassian',
    brand: 'Confluence, Jira',
    owner: 'Atlassian Pty Ltd',
    iconId: 'confluence',
  ),
  ThirdPartyTrademarkNotice(
    id: 'clickup',
    brand: 'ClickUp',
    owner: 'Mango Technologies, Inc.',
    iconId: 'clickup',
  ),
  ThirdPartyTrademarkNotice(
    id: 'deepseek',
    brand: 'DeepSeek',
    owner: 'Hangzhou DeepSeek Artificial Intelligence Co., Ltd.',
    iconId: 'deepseek',
  ),
  ThirdPartyTrademarkNotice(
    id: 'feishu',
    brand: 'Feishu, Lark',
    owner: 'ByteDance Ltd.',
    iconId: 'feishu',
  ),
  ThirdPartyTrademarkNotice(
    id: 'fireworks',
    brand: 'Fireworks AI',
    owner: 'Fireworks AI, Inc.',
    iconId: 'fireworks',
  ),
  ThirdPartyTrademarkNotice(
    id: 'github',
    brand: 'GitHub',
    owner: 'GitHub, Inc.',
    iconId: 'github',
  ),
  ThirdPartyTrademarkNotice(
    id: 'google',
    brand: 'Google, Android, Gemini, ML Kit',
    owner: 'Google LLC',
    iconId: 'gemini',
  ),
  ThirdPartyTrademarkNotice(
    id: 'groq',
    brand: 'Groq',
    owner: 'Groq, Inc.',
    iconId: 'groq',
  ),
  ThirdPartyTrademarkNotice(
    id: 'hubspot',
    brand: 'HubSpot',
    owner: 'HubSpot, Inc.',
    iconId: 'hubspot',
  ),
  ThirdPartyTrademarkNotice(
    id: 'linear',
    brand: 'Linear',
    owner: 'Linear Orbit, Inc.',
    iconId: 'linear',
  ),
  ThirdPartyTrademarkNotice(
    id: 'lmstudio',
    brand: 'LM Studio',
    owner: 'Element Labs, Inc.',
    iconId: 'lmstudio',
  ),
  ThirdPartyTrademarkNotice(
    id: 'minimax',
    brand: 'MiniMax',
    owner: 'MiniMax Group',
    iconId: 'minimax',
  ),
  ThirdPartyTrademarkNotice(
    id: 'mistral',
    brand: 'Mistral AI, Voxtral',
    owner: 'Mistral AI',
    iconId: 'mistral',
  ),
  ThirdPartyTrademarkNotice(
    id: 'monday',
    brand: 'monday.com',
    owner: 'monday.com Ltd.',
    iconId: 'monday',
  ),
  ThirdPartyTrademarkNotice(
    id: 'moonshot',
    brand: 'Moonshot AI, Kimi',
    owner: 'Moonshot AI Ltd.',
    iconId: 'moonshot',
  ),
  ThirdPartyTrademarkNotice(
    id: 'moss',
    brand: 'MOSS',
    owner: 'MOSI Intelligence',
    iconId: 'moss',
  ),
  ThirdPartyTrademarkNotice(
    id: 'notion',
    brand: 'Notion',
    owner: 'Notion Labs, Inc.',
    iconId: 'notion',
  ),
  ThirdPartyTrademarkNotice(
    id: 'ollama',
    brand: 'Ollama',
    owner: 'Ollama Inc.',
    iconId: 'ollama',
  ),
  ThirdPartyTrademarkNotice(
    id: 'omlx',
    brand: 'oMLX',
    owner: 'oMLX Contributors',
    iconId: 'omlx',
  ),
  ThirdPartyTrademarkNotice(
    id: 'openai',
    brand: 'OpenAI, ChatGPT',
    owner: 'OpenAI, L.L.C.',
    iconId: 'openai',
  ),
  ThirdPartyTrademarkNotice(
    id: 'openrouter',
    brand: 'OpenRouter',
    owner: 'OpenRouter, Inc.',
    iconId: 'openrouter',
  ),
  ThirdPartyTrademarkNotice(
    id: 'shizuku',
    brand: 'Shizuku',
    owner: 'RikkaApps / RikkaW',
  ),
  ThirdPartyTrademarkNotice(
    id: 'siliconflow',
    brand: 'SiliconFlow',
    owner: 'SiliconFlow, Inc.',
    iconId: 'siliconflow',
  ),
  ThirdPartyTrademarkNotice(
    id: 'soniox',
    brand: 'Soniox',
    owner: 'Soniox, Inc.',
    iconId: 'soniox',
  ),
  ThirdPartyTrademarkNotice(
    id: 'stepfun',
    brand: 'StepFun',
    owner: 'StepFun AI',
    iconId: 'stepfun',
  ),
  ThirdPartyTrademarkNotice(
    id: 'tencent',
    brand: 'Tencent Hunyuan',
    owner: 'Tencent Holdings Limited',
    iconId: 'hunyuan',
  ),
  ThirdPartyTrademarkNotice(
    id: 'todoist',
    brand: 'Todoist',
    owner: 'Doist Inc.',
    iconId: 'todoist',
  ),
  ThirdPartyTrademarkNotice(
    id: 'together',
    brand: 'Together AI',
    owner: 'Together Computer, Inc.',
    iconId: 'together',
  ),
  ThirdPartyTrademarkNotice(
    id: 'volcengine',
    brand: 'Volcengine, Doubao',
    owner: 'ByteDance Ltd.',
    iconId: 'volcengine',
  ),
  ThirdPartyTrademarkNotice(
    id: 'xai',
    brand: 'xAI, Grok',
    owner: 'xAI Corp.',
    iconId: 'xai',
  ),
  ThirdPartyTrademarkNotice(
    id: 'xiaomi',
    brand: 'Xiaomi, MiMo',
    owner: 'Xiaomi Corporation',
    iconId: 'mimo',
  ),
  ThirdPartyTrademarkNotice(
    id: 'zhipu',
    brand: 'Zhipu AI, GLM',
    owner: 'Zhipu AI',
    iconId: 'zhipu',
  ),
];

bool _licensesRegistered = false;

/// Registers KotoTalk's bundled open-source notices into Flutter's
/// [LicenseRegistry] so both the custom monochrome page and `showLicensePage`
/// include them.
void registerKotoTalkLicenses() {
  if (_licensesRegistered) return;
  _licensesRegistered = true;
  LicenseRegistry.addLicense(() async* {
    for (final item in bundledOpenSourceLicenses) {
      yield LicenseEntryWithLineBreaks(
        [item.name],
        '${item.summary}\n${item.url}\n\n${item.licenseText}',
      );
    }
  });
}

/// Filters bundled open-source notices by name, author, license, or URL.
List<OpenSourceLicense> filterOpenSourceLicenses(String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return bundledOpenSourceLicenses;
  return bundledOpenSourceLicenses.where((item) {
    return item.name.toLowerCase().contains(q) ||
        item.author.toLowerCase().contains(q) ||
        item.licenseName.toLowerCase().contains(q) ||
        item.summary.toLowerCase().contains(q) ||
        item.url.toLowerCase().contains(q);
  }).toList();
}

/// Filters third-party trademark notices by brand or legal owner.
List<ThirdPartyTrademarkNotice> filterTrademarkNotices(String query) {
  final q = query.trim().toLowerCase();
  if (q.isEmpty) return thirdPartyTrademarkNotices;
  return thirdPartyTrademarkNotices.where((item) {
    return item.brand.toLowerCase().contains(q) ||
        item.owner.toLowerCase().contains(q) ||
        item.id.toLowerCase().contains(q);
  }).toList();
}

/// Monochrome Paper & Ink screen listing bundled open-source components,
/// Flutter/Dart dependency notices, and third-party trademark ownership.
class OpenSourceLicensesPage extends StatefulWidget {
  const OpenSourceLicensesPage({super.key});

  @override
  State<OpenSourceLicensesPage> createState() => _OpenSourceLicensesPageState();
}

class _OpenSourceLicensesPageState extends State<OpenSourceLicensesPage> {
  final _searchCtrl = TextEditingController();
  String _query = '';

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  static const _trademarkKeywords = [
    'trademark',
    'brand',
    'logo',
    '商标',
    '品牌',
    '徽标',
    '版权',
  ];

  bool get _showTrademarks {
    final q = _query.trim().toLowerCase();
    if (q.isEmpty) return true;
    if (_trademarkKeywords.any((k) => k.contains(q) || q.contains(k))) {
      return true;
    }
    return filterTrademarkNotices(q).isNotEmpty;
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final items = filterOpenSourceLicenses(_query);
    return Scaffold(
      appBar: AppBar(title: const Text('开源许可与商标声明')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(UiSpace.l, UiSpace.s, UiSpace.l, 32),
        children: [
          _SearchBar(
            controller: _searchCtrl,
            hint: '搜索开源组件或商标…',
            onChanged: (v) => setState(() => _query = v),
          ),
          if (items.isEmpty && !_showTrademarks)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 48),
              child: Center(
                child: Text(
                  '没有匹配的许可或商标记录',
                  style: TextStyle(fontSize: UiType.body, color: c.muted),
                ),
              ),
            )
          else ...[
            if (items.isNotEmpty) ...[
              GroupLabel('开源组件（${items.length}）'),
              Group(
                children: [
                  for (final item in items)
                    Cell(
                      key: ValueKey('license-row-${item.id}'),
                      title: item.name,
                      value: item.licenseName,
                      detail: '${item.author}\n${item.displayUrl}',
                      chevron: true,
                      onTap: () => Navigator.push(
                        context,
                        MaterialPageRoute<void>(
                          builder: (_) => OpenSourceLicenseDetailPage(item: item),
                        ),
                      ),
                    ),
                ],
              ),
            ],
            if (_query.trim().isEmpty) ...[
              const SizedBox(height: UiSpace.m),
              Group(
                children: [
                  Cell(
                    key: const ValueKey('license-flutter-registry'),
                    title: '全部 Flutter 与 Dart 依赖许可',
                    detail: '查看所有打包依赖的完整开源许可证原文',
                    chevron: true,
                    onTap: () => showLicensePage(
                      context: context,
                      applicationName: 'KotoTalk',
                      applicationVersion: appVersion,
                    ),
                  ),
                ],
              ),
            ],
            if (_showTrademarks) ...[
              const GroupLabel('品牌与商标声明'),
              Group(
                children: [
                  Padding(
                    padding: const EdgeInsets.fromLTRB(14, 12, 14, 12),
                    child: Text(
                      '所有产品名称、徽标与品牌均为其各自所有者的财产。在 KotoTalk 中仅用于标识所支持的服务，不代表任何关联或背书。',
                      style: TextStyle(
                        fontSize: UiType.small,
                        height: 1.5,
                        color: c.muted,
                      ),
                    ),
                  ),
                  Cell(
                    key: const ValueKey('license-trademarks'),
                    title: '第三方商标归属',
                    value: '${thirdPartyTrademarkNotices.length} 家',
                    chevron: true,
                    onTap: () => Navigator.push(
                      context,
                      MaterialPageRoute<void>(
                        builder: (_) => ThirdPartyTrademarksPage(
                          initialQuery: _trademarkKeywords.any(
                                (k) =>
                                    k.contains(_query.trim().toLowerCase()) ||
                                    _query.trim().toLowerCase().contains(k),
                              )
                              ? ''
                              : _query,
                        ),
                      ),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }
}

/// Detail screen displaying metadata, source URL, and full license text.
class OpenSourceLicenseDetailPage extends StatelessWidget {
  const OpenSourceLicenseDetailPage({super.key, required this.item});

  final OpenSourceLicense item;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Scaffold(
      appBar: AppBar(title: Text(item.name)),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(UiSpace.l, UiSpace.s, UiSpace.l, 32),
        children: [
          Group(
            children: [
              Cell(
                title: item.name,
                value: item.licenseName,
                detail: '${item.author}\n${item.summary}\n${item.url}',
              ),
            ],
          ),
          const SizedBox(height: UiSpace.m),
          Button(
            '复制许可全文',
            primary: false,
            expand: true,
            onPressed: () async {
              await Clipboard.setData(ClipboardData(text: item.licenseText));
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('已复制许可证全文')),
                );
              }
            },
          ),
          const GroupLabel('许可证原文'),
          Group(
            children: [
              Padding(
                padding: const EdgeInsets.all(14),
                child: SelectableText(
                  item.licenseText.trim(),
                  style: TextStyle(
                    fontSize: 12.5,
                    height: 1.55,
                    color: c.text,
                  ),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}

/// Searchable directory of third-party brands and their trademark owners.
class ThirdPartyTrademarksPage extends StatefulWidget {
  const ThirdPartyTrademarksPage({super.key, this.initialQuery = ''});

  final String initialQuery;

  @override
  State<ThirdPartyTrademarksPage> createState() =>
      _ThirdPartyTrademarksPageState();
}

class _ThirdPartyTrademarksPageState extends State<ThirdPartyTrademarksPage> {
  late final _searchCtrl = TextEditingController(text: widget.initialQuery);
  late String _query = widget.initialQuery;

  @override
  void dispose() {
    _searchCtrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    final entries = filterTrademarkNotices(_query);
    return Scaffold(
      appBar: AppBar(title: const Text('第三方商标归属')),
      body: ListView(
        padding: const EdgeInsets.fromLTRB(UiSpace.l, UiSpace.s, UiSpace.l, 32),
        children: [
          _SearchBar(
            controller: _searchCtrl,
            hint: '搜索品牌或权利人…',
            onChanged: (v) => setState(() => _query = v),
          ),
          const GroupFooter(
            '所有产品名称、徽标与品牌均为其各自所有者的财产。在 KotoTalk 中仅用于标识所支持的服务，不代表任何关联或背书。',
          ),
          if (entries.isEmpty)
            Padding(
              padding: const EdgeInsets.symmetric(vertical: 48),
              child: Center(
                child: Text(
                  '没有匹配的商标记录',
                  style: TextStyle(fontSize: UiType.body, color: c.muted),
                ),
              ),
            )
          else ...[
            GroupLabel('品牌与权利人（${entries.length}）'),
            Group(
              children: [
                for (final entry in entries)
                  Cell(
                    key: ValueKey('trademark-row-${entry.id}'),
                    leading: entry.iconId == null
                        ? null
                        : BrandIcon(
                            id: entry.iconId!,
                            fallbackGlyph: entry.brand.substring(0, 1),
                            size: 24,
                            radius: 6,
                          ),
                    title: entry.brand,
                    detail: entry.owner,
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _SearchBar extends StatelessWidget {
  const _SearchBar({
    required this.controller,
    required this.hint,
    required this.onChanged,
  });

  final TextEditingController controller;
  final String hint;
  final ValueChanged<String> onChanged;

  @override
  Widget build(BuildContext context) {
    final c = context.colors;
    return Padding(
      padding: const EdgeInsets.only(bottom: UiSpace.s),
      child: SizedBox(
        height: 42,
        child: TextField(
          controller: controller,
          onChanged: onChanged,
          style: TextStyle(fontSize: UiType.body, color: c.text),
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: TextStyle(fontSize: UiType.body, color: c.faint),
            prefixIcon: Icon(Icons.search_rounded, size: 18, color: c.muted),
            suffixIcon: controller.text.isEmpty
                ? null
                : IconButton(
                    icon: Icon(Icons.close_rounded, size: 16, color: c.muted),
                    onPressed: () {
                      controller.clear();
                      onChanged('');
                    },
                  ),
            filled: true,
            fillColor: c.group,
            contentPadding: const EdgeInsets.symmetric(horizontal: 12),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(UiRadius.group),
              borderSide: BorderSide(color: c.line, width: uiHairline),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(UiRadius.group),
              borderSide: BorderSide(color: c.line, width: uiHairline),
            ),
          ),
        ),
      ),
    );
  }
}
