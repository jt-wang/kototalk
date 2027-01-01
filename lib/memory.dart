import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';

/// Structured dimension of what the AI gradually learns about the user.
enum MemoryCategory {
  profile('身份与工作', '你在做什么、所处团队或角色'),
  strength('强项', '你擅长的领域、优势与谈判筹码'),
  watchout('弱点与易忽略点', '容易忘问的细节、盲点或需要 AI 提醒的风险'),
  preference('沟通偏好', '怎么称呼你、语言风格与决策习惯'),
  openLoop('长期关注', '持续跟进的项目、目标或未决事项'),
  fact('其他', '其他跨对话有用的背景信息');

  const MemoryCategory(this.label, this.description);
  final String label;
  final String description;

  static MemoryCategory parse(Object? raw) {
    final name = '$raw'.trim();
    for (final c in MemoryCategory.values) {
      if (c.name == name) return c;
    }
    return MemoryCategory.fact;
  }
}

/// One thing the agent remembers about the user.
class MemoryItem {
  MemoryItem(
    this.id,
    this.text,
    this.at, {
    this.category = MemoryCategory.fact,
    Set<String>? calls,
    this.createdIn,
  }) : calls = calls ?? {};
  final int id;
  String text;
  MemoryCategory category;

  /// When it was saved or last changed.
  DateTime at;

  /// The calls the agent changed it in, so deleting a call can offer to
  /// delete it too. Empty for what the user wrote.
  final Set<String> calls;

  /// The call the agent first wrote it in, while the text is still the
  /// agent's; null once the user wrote or edited it.
  String? createdIn;

  Map<String, Object?> toJson() => {
    'id': id,
    't': text,
    'cat': category.name,
    'at': at.toIso8601String(),
    if (calls.isNotEmpty) 'calls': [...calls],
    'from': ?createdIn,
  };
}

/// What the agent keeps across calls: it decides what to save during a call
/// and reads it in later ones. The user sees, edits and deletes every item,
/// and can turn memory off; off, the agent neither reads nor writes it, and
/// what is saved stays until the user deletes it.
class Memory extends ChangeNotifier {
  Memory(this.file, {DateTime Function()? now}) : now = now ?? DateTime.now;
  final File file;
  final DateTime Function() now;

  bool on = true;
  final items = <MemoryItem>[];

  /// The next item's id; ids are never reused, so an undo shown for one
  /// item cannot reach another.
  int _next = 1;

  /// Why the last change could not be kept, in the user's words.
  String? error;

  Future<void> load() async {
    try {
      if (!file.existsSync()) return;
      final j = jsonDecode(await file.readAsString()) as Map<String, dynamic>;
      on = j['on'] != false;
      items
        ..clear()
        ..addAll([
          for (final m in (j['items'] as List? ?? const []).whereType<Map>())
            MemoryItem(
              (m['id'] as num).toInt(),
              '${m['t']}',
              DateTime.tryParse('${m['at']}') ?? now(),
              category: MemoryCategory.parse(m['cat']),
              calls: {for (final c in (m['calls'] as List? ?? const [])) '$c'},
              createdIn: m['from'] as String?,
            ),
        ]);
      _next = [
        (j['next'] as num?)?.toInt() ?? 1,
        for (final i in items) i.id + 1,
      ].reduce((a, b) => a > b ? a : b);
    } catch (_) {
      // A damaged file must not keep the app from starting. It is set aside,
      // so the next save starts a new file instead of overwriting it.
      error = '助手记得的事读不出来，新记的会另存';
      try {
        await file.rename('${file.path}.bad');
      } on FileSystemException {
        // Left in place; the next save replaces it.
      }
    }
    notifyListeners();
  }

  /// Items grouped by [MemoryCategory] in canonical order, newest first.
  Map<MemoryCategory, List<MemoryItem>> get grouped {
    final result = <MemoryCategory, List<MemoryItem>>{};
    final sorted = [...items]..sort((a, b) => b.at.compareTo(a.at));
    for (final cat in MemoryCategory.values) {
      final list = [
        for (final item in sorted)
          if (item.category == cat) item,
      ];
      if (list.isNotEmpty) result[cat] = list;
    }
    return result;
  }

  /// Concise categorized block for system prompts, newest first within [maxChars].
  String promptBlock({int maxChars = 3000}) {
    if (items.isEmpty) return '(nothing yet)';
    final out = StringBuffer();
    var chars = 0;
    var omitted = 0;
    for (final entry in grouped.entries) {
      final header = '[${entry.key.label}]';
      final lines = <String>[];
      for (final i in entry.value) {
        final line = '[${i.id}] ${i.text}';
        if (chars + line.length > maxChars) {
          omitted++;
          continue;
        }
        chars += line.length;
        lines.add(line);
      }
      if (lines.isNotEmpty) {
        if (out.isNotEmpty) out.writeln();
        out.writeln(header);
        for (final l in lines) {
          out.writeln(l);
        }
      }
    }
    if (omitted > 0) {
      out.writeln('($omitted older items not listed)');
    }
    return out.toString().trimRight();
  }

  Future<void> setOn(bool v) {
    on = v;
    return _save();
  }

  /// The agent saves [text], or changes item [replaces] to it, and gets
  /// the item and its text [before] (null when new), for the user's undo.
  /// Null when it is empty or memory is off.
  /// [from] is the call it happens in.
  Future<({MemoryItem item, String? before})?> remember(
    String text, {
    MemoryCategory category = MemoryCategory.fact,
    int? replaces,
    String? from,
  }) async {
    final t = text.trim();
    if (!on || t.isEmpty) return null;
    final old = items.where((i) => i.id == replaces).firstOrNull;
    if (old == null) {
      final item = MemoryItem(
        _next++,
        t,
        now(),
        category: category,
        createdIn: from,
      );
      items.add(item);
      await _save();
      return (item: item, before: null);
    }
    final before = old.text;
    old
      ..text = t
      ..category = category
      ..at = now();
    if (from != null) old.calls.add(from);
    await _save();
    return (item: old, before: before);
  }

  /// Something the user wrote; kept while memory is off too.
  Future<MemoryItem> add(
    String text, {
    MemoryCategory category = MemoryCategory.fact,
  }) async {
    final item = MemoryItem(_next++, text.trim(), now(), category: category);
    items.add(item);
    await _save();
    return item;
  }

  /// The user's own change; works while memory is off too.
  Future<void> edit(int id, String text, {MemoryCategory? category}) async {
    final item = items.where((i) => i.id == id).firstOrNull;
    if (item == null) return;
    if (text.trim().isEmpty) return forget(id);
    // The user's text now: deleting the call it came from no longer offers
    // to delete it by default.
    if (item.createdIn case final c?) item.calls.add(c);
    item
      ..text = text.trim()
      ..category = category ?? item.category
      ..at = now()
      ..createdIn = null;
    await _save();
  }

  Future<void> forget(int id) {
    items.removeWhere((i) => i.id == id);
    return _save();
  }

  /// What the agent wrote in any of [calls] and is still its text.
  List<MemoryItem> createdIn(Iterable<String> calls) => [
    for (final i in items)
      if (calls.contains(i.createdIn)) i,
  ];

  /// Older items the agent or the user changed in any of [calls].
  List<MemoryItem> changedIn(Iterable<String> calls) => [
    for (final i in items)
      if (!calls.contains(i.createdIn) && calls.any(i.calls.contains)) i,
  ];

  Future<void> clear() {
    items.clear();
    return _save();
  }

  /// Shows the change at once and writes it after any write in flight:
  /// they share the temporary file.
  Future<void> _save() {
    notifyListeners();
    return _writing = (_writing ?? Future.value()).then((_) => _write());
  }

  Future<void>? _writing;

  Future<void> _write() async {
    try {
      file.parent.createSync(recursive: true);
      final tmp = File('${file.path}.tmp');
      await tmp.writeAsString(
        jsonEncode({
          'on': on,
          'next': _next,
          'items': [for (final i in items) i.toJson()],
        }),
        flush: true,
      );
      await tmp.rename(file.path);
      error = null;
    } catch (_) {
      // Any failure: say so, and let the next save run.
      error = '没存上，手机存储可能满了；腾出空间后再改一次，不然关掉 App 后会丢';
    }
    notifyListeners();
  }
}
