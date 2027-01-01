import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_agent_memory/flutter_agent_memory.dart';

/// Where an automatic memory save originated, used for subtle user nudges.
enum MemorySaveSource {
  liveCall('通话中'),
  postCall('纪要复盘'),
  askAi('问 AI');

  const MemorySaveSource(this.label);
  final String label;
}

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

  static MemoryCategory fromTags(List<String> tags) {
    for (final t in tags) {
      if (t.startsWith('cat:')) {
        return parse(t.substring(4));
      }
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
    this.kbId,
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

  /// Backing entity id inside `flutter_agent_memory`'s [KBMemoryStore].
  String? kbId;

  Map<String, Object?> toJson() => {
    'id': id,
    't': text,
    'cat': category.name,
    'at': at.toIso8601String(),
    if (calls.isNotEmpty) 'calls': [...calls],
    'from': ?createdIn,
    'kbId': ?kbId,
  };
}

/// Emitted whenever an automatic capture creates or updates a memory item so
/// the UI can show a quiet non-blocking nudge with quick edit/undo actions.
class MemoryAutoSaveNudge {
  const MemoryAutoSaveNudge({
    required this.item,
    required this.source,
    required this.at,
    this.previousText,
  });

  final MemoryItem item;
  final String? previousText;
  final MemorySaveSource source;
  final DateTime at;

  bool get isUpdate => previousText != null;
}

/// What the agent keeps across calls: backed by `flutter_agent_memory`'s
/// [KBMemoryStore] (Markdown notes, capture-time fingerprint deduplication,
/// deletion tombstones in `DELETIONS.md`/`deleted/`, and offline BM25 search).
///
/// The user sees, edits, searches, and deletes every item, and can turn memory
/// off; when off, the agent neither reads nor writes it, and saved items stay
/// until the user deletes them.
class Memory extends ChangeNotifier {
  Memory(this.file, {DateTime Function()? now})
    : now = now ?? DateTime.now,
      kbDir = Directory('${file.path}.kb') {
    _storage = FileKbStorage(kbDir);
    _agentStore = KBMemoryStore(
      _storage,
      source: 'kototalk',
      deduplicateOnCapture: true,
      respectTombstones: true,
    );
    _userStore = KBMemoryStore(
      _storage,
      source: 'kototalk',
      deduplicateOnCapture: true,
      respectTombstones: false,
    );
    _search = MemorySearch(_agentStore);
  }

  static const _metaFile = 'kototalk_meta.json';
  static final _cjkRegex = RegExp(r'[\u4E00-\u9FFF\u3040-\u30FF\uAC00-\uD7AF]');

  final File file;
  final Directory kbDir;
  final DateTime Function() now;

  late final FileKbStorage _storage;
  late final KBMemoryStore _agentStore;
  late final KBMemoryStore _userStore;
  late final MemorySearch _search;

  bool on = true;
  final items = <MemoryItem>[];

  /// The next item's id; ids are never reused, so an undo shown for one
  /// item cannot reach another.
  int _next = 1;

  /// Whether one-time legacy `memory.json` migration has finished.
  bool _migratedLegacy = false;

  /// Whether [kbDir] has been initialized in this process.
  bool _initialized = false;

  /// Why the last change could not be kept, in the user's words.
  String? error;

  /// Latest non-blocking nudge for an auto-saved memory item.
  MemoryAutoSaveNudge? pendingNudge;

  final StreamController<MemoryAutoSaveNudge> _autoSaves =
      StreamController<MemoryAutoSaveNudge>.broadcast();

  /// Broadcast stream of newly auto-saved memory events (never fires on
  /// manual user edits, dedup skips, or tombstone skips).
  Stream<MemoryAutoSaveNudge> get autoSaves => _autoSaves.stream;

  Future<void>? _queue;

  Future<T> _serialized<T>(Future<T> Function() action) {
    final completer = Completer<T>();
    final prev = _queue ?? Future<void>.value();
    _queue = prev.then((_) async {
      try {
        final result = await _quiet(action);
        if (!completer.isCompleted) completer.complete(result);
      } catch (e, st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      }
    });
    return completer.future;
  }

  Future<T> _quiet<T>(Future<T> Function() body) {
    return runZoned(
      body,
      zoneSpecification: ZoneSpecification(print: (_, _, _, _) {}),
    );
  }

  Future<bool> _ensureReady() async {
    if (_initialized && kbDir.existsSync()) return true;
    try {
      await _storage.initialize();
      _initialized = true;
      return true;
    } catch (_) {
      error = '没存上，手机存储可能满了；腾出空间后再改一次，不然关掉 App 后会丢';
      return false;
    }
  }

  void dismissNudge() {
    if (pendingNudge == null) return;
    pendingNudge = null;
    notifyListeners();
  }

  Future<void> load() => _serialized(_loadImpl);

  Future<void> _loadImpl() async {
    if (!await _ensureReady()) {
      notifyListeners();
      return;
    }
    try {
      final rawMeta = _storage.readFile(_metaFile);
      final hasMeta = rawMeta != null && rawMeta.trim().isNotEmpty;
      if (!hasMeta && file.existsSync()) {
        await _migrateLegacyJson();
        notifyListeners();
        return;
      }

      Map<String, dynamic> metaJson = const {};
      Map<String, dynamic> byKbId = const {};
      if (hasMeta) {
        metaJson = jsonDecode(rawMeta) as Map<String, dynamic>;
        on = metaJson['on'] != false;
        _migratedLegacy = metaJson['migratedLegacy'] == true;
        _next = (metaJson['next'] as num?)?.toInt() ?? 1;
        final rawMap = metaJson['meta'];
        if (rawMap is Map<String, dynamic>) byKbId = rawMap;
      }

      final records = await _agentStore.list(type: 'note', limit: null);
      final loaded = <MemoryItem>[];
      var maxNext = _next;
      var metaDirty = false;
      for (final rec in records) {
        final kbId = rec.id;
        final m = byKbId[kbId];
        if (m is Map) {
          final id = (m['id'] as num?)?.toInt() ?? maxNext++;
          if (id >= maxNext) maxNext = id + 1;
          loaded.add(
            MemoryItem(
              id,
              rec.text,
              DateTime.tryParse('${m['at']}') ??
                  DateTime.tryParse(rec.date) ??
                  now(),
              category: MemoryCategory.parse(m['cat']),
              calls: {
                for (final c in (m['calls'] as List? ?? const [])) '$c',
              },
              createdIn: m['from'] as String?,
              kbId: kbId,
            ),
          );
        } else {
          final id = maxNext++;
          metaDirty = true;
          loaded.add(
            MemoryItem(
              id,
              rec.text,
              DateTime.tryParse(rec.date) ?? now(),
              category: MemoryCategory.fromTags(rec.tags),
              kbId: kbId,
            ),
          );
        }
      }
      _next = maxNext;
      items
        ..clear()
        ..addAll(loaded);
      if (metaDirty) {
        _writeMeta();
      }
      error = null;
    } catch (_) {
      error = '助手记得的事读不出来，新记的会另存';
    }
    notifyListeners();
  }

  Future<void> _migrateLegacyJson() async {
    final raw = await file.readAsString();
    Map<String, dynamic>? parsed;
    try {
      parsed = jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      error = '助手记得的事读不出来，新记的会另存';
      try {
        await file.rename('${file.path}.bad');
      } on FileSystemException {
        // Left in place; next save proceeds inside .kb.
      }
      _migratedLegacy = true;
      _writeMeta();
      return;
    }
    final j = parsed;

    on = j['on'] != false;
    final legacyItems = <MemoryItem>[];
    for (final m in (j['items'] as List? ?? const []).whereType<Map>()) {
      legacyItems.add(
        MemoryItem(
          (m['id'] as num).toInt(),
          '${m['t']}',
          DateTime.tryParse('${m['at']}') ?? now(),
          category: MemoryCategory.parse(m['cat']),
          calls: {for (final c in (m['calls'] as List? ?? const [])) '$c'},
          createdIn: m['from'] as String?,
        ),
      );
    }
    _next = [
      (j['next'] as num?)?.toInt() ?? 1,
      for (final i in legacyItems) i.id + 1,
    ].reduce((a, b) => a > b ? a : b);

    final migrated = <MemoryItem>[];
    for (final item in legacyItems) {
      final text = item.text.trim();
      if (text.isEmpty) continue;
      final res = await _userStore.rememberNote(
        text,
        author: item.createdIn == null ? 'user' : 'agent',
        tags: ['cat:${item.category.name}', 'kt:${item.id}'],
      );
      item
        ..text = res.record.text
        ..kbId = res.record.id;
      if (!migrated.any((e) => e.kbId == item.kbId)) {
        migrated.add(item);
      }
    }

    items
      ..clear()
      ..addAll(migrated);
    _migratedLegacy = true;
    _writeMeta();
    error = null;
  }

  void _writeMeta() {
    final map = <String, Object?>{};
    for (final item in items) {
      final kbId = item.kbId;
      if (kbId == null) continue;
      map[kbId] = {
        'id': item.id,
        'cat': item.category.name,
        'at': item.at.toIso8601String(),
        if (item.calls.isNotEmpty) 'calls': [...item.calls],
        'from': ?item.createdIn,
      };
    }
    _storage.writeFile(
      _metaFile,
      jsonEncode({
        'on': on,
        'next': _next,
        'migratedLegacy': _migratedLegacy,
        'meta': map,
      }),
    );
  }

  void _emitNudge(MemoryItem item, MemorySaveSource source, String? before) {
    final nudge = MemoryAutoSaveNudge(
      item: item,
      source: source,
      at: now(),
      previousText: before,
    );
    pendingNudge = nudge;
    if (!_autoSaves.isClosed) {
      _autoSaves.add(nudge);
    }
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
    notifyListeners();
    return _serialized(() async {
      try {
        if (await _ensureReady()) {
          _writeMeta();
          error = null;
        }
      } catch (_) {
        error = '没存上，手机存储可能满了；腾出空间后再改一次，不然关掉 App 后会丢';
      }
      notifyListeners();
    });
  }

  /// The agent saves [text], or changes item [replaces] to it, and gets
  /// the item and its text [before] (null when new), for the user's undo.
  /// Returns null when empty, memory is off, duplicate, or previously deleted
  /// (tombstoned). Emits a [MemoryAutoSaveNudge] only on actual writes.
  Future<({MemoryItem item, String? before})?> remember(
    String text, {
    MemoryCategory category = MemoryCategory.fact,
    int? replaces,
    String? from,
    MemorySaveSource source = MemorySaveSource.liveCall,
  }) => _serialized(() async {
    final t = text.trim();
    if (!on || t.isEmpty) return null;
    if (!await _ensureReady()) {
      notifyListeners();
      return null;
    }
    try {
      final old = replaces == null
          ? null
          : items.where((i) => i.id == replaces).firstOrNull;
      if (old != null && old.kbId != null) {
        final before = old.text;
        final updated = await _agentStore.updateRecord(
          old.kbId!,
          text: t,
          tags: ['cat:${category.name}', 'kt:${old.id}'],
        );
        old
          ..text = updated.text
          ..category = category
          ..at = now();
        if (from != null) old.calls.add(from);
        _writeMeta();
        error = null;
        _emitNudge(old, source, before);
        notifyListeners();
        return (item: old, before: before);
      }

      final res = await _agentStore.rememberNote(
        t,
        author: 'agent',
        tags: ['cat:${category.name}'],
      );
      if (!res.created) {
        error = null;
        return null;
      }
      final id = _next++;
      final item = MemoryItem(
        id,
        res.record.text,
        now(),
        category: category,
        createdIn: from,
        kbId: res.record.id,
      );
      items.add(item);
      _writeMeta();
      error = null;
      _emitNudge(item, source, null);
      notifyListeners();
      return (item: item, before: null);
    } catch (_) {
      error = '没存上，手机存储可能满了；腾出空间后再改一次，不然关掉 App 后会丢';
      notifyListeners();
      return null;
    }
  });

  /// Something the user wrote; works while memory is off too and bypasses
  /// deletion tombstones so the user can intentionally re-add a deleted fact.
  Future<MemoryItem> add(
    String text, {
    MemoryCategory category = MemoryCategory.fact,
  }) {
    final t = text.trim();
    final existingLocal = items
        .where((i) => i.text.trim().toLowerCase() == t.toLowerCase())
        .firstOrNull;
    if (existingLocal != null) {
      return Future.value(existingLocal);
    }
    final optimistic = MemoryItem(_next++, t, now(), category: category);
    items.add(optimistic);
    notifyListeners();
    return _serialized(() async {
      if (!await _ensureReady()) {
        items.remove(optimistic);
        notifyListeners();
        return optimistic;
      }
      try {
        final res = await _userStore.rememberNote(
          t,
          author: 'user',
          tags: ['cat:${category.name}', 'kt:${optimistic.id}'],
        );
        final duplicate = items
            .where((i) => !identical(i, optimistic) && i.kbId == res.record.id)
            .firstOrNull;
        if (duplicate != null) {
          items.remove(optimistic);
          error = null;
          notifyListeners();
          return duplicate;
        }
        optimistic
          ..text = res.record.text
          ..kbId = res.record.id;
        _writeMeta();
        error = null;
        notifyListeners();
        return optimistic;
      } catch (_) {
        items.remove(optimistic);
        error = '没存上，手机存储可能满了；腾出空间后再改一次，不然关掉 App 后会丢';
        notifyListeners();
        return optimistic;
      }
    });
  }

  /// The user's own change; works while memory is off too.
  Future<void> edit(int id, String text, {MemoryCategory? category}) {
    if (text.trim().isEmpty) {
      return forget(id);
    }
    final item = items.where((i) => i.id == id).firstOrNull;
    if (item == null) return Future.value();
    final nextCat = category ?? item.category;
    final trimmed = text.trim();
    final kbId = item.kbId;
    // Optimistically reflect the user's change immediately (same invariant as
    // the original JSON Memory store so UI & widget tests never lag behind).
    if (item.createdIn case final c?) item.calls.add(c);
    item
      ..text = trimmed
      ..category = nextCat
      ..at = now()
      ..createdIn = null;
    notifyListeners();
    return _serialized(() async {
      if (!await _ensureReady()) {
        notifyListeners();
        return;
      }
      try {
        if (kbId != null) {
          final updated = await _userStore.updateRecord(
            kbId,
            text: trimmed,
            tags: ['cat:${nextCat.name}', 'kt:${item.id}'],
          );
          item.text = updated.text;
        }
        _writeMeta();
        error = null;
      } catch (_) {
        error = '没存上，手机存储可能满了；腾出空间后再改一次，不然关掉 App 后会丢';
      }
      notifyListeners();
    });
  }

  /// Deletes item [id] and records a tombstone in `DELETIONS.md`/`deleted/` so
  /// future auto-captures cannot resurrect it.
  Future<void> forget(int id) {
    final item = items.where((i) => i.id == id).firstOrNull;
    if (item == null) return Future.value();
    final kbId = item.kbId;
    items.removeWhere((i) => i.id == id);
    if (pendingNudge?.item.id == id) pendingNudge = null;
    notifyListeners();
    return _serialized(() async {
      if (!await _ensureReady()) {
        notifyListeners();
        return;
      }
      try {
        if (kbId != null) {
          await _agentStore.deleteRecord(kbId);
        }
        _writeMeta();
        error = null;
      } catch (_) {
        error = '没存上，手机存储可能满了；腾出空间后再改一次，不然关掉 App 后会丢';
      }
      notifyListeners();
    });
  }

  /// Undoes an auto-saved memory nudge: restores [MemoryAutoSaveNudge.previousText]
  /// if it was an update, or deletes and tombstones it if newly created.
  Future<void> undoAutoSave(MemoryAutoSaveNudge nudge) async {
    final current = items.where((i) => i.id == nudge.item.id).firstOrNull;
    if (current != null) {
      final before = nudge.previousText;
      if (before == null) {
        await forget(current.id);
      } else {
        await edit(current.id, before, category: current.category);
      }
    }
    if (pendingNudge?.item.id == nudge.item.id &&
        pendingNudge?.at == nudge.at) {
      pendingNudge = null;
      notifyListeners();
    }
  }

  /// Offline search using `flutter_agent_memory`'s BM25 [MemorySearch] plus a
  /// deterministic CJK substring/bigram fallback (no LLM calls).
  Future<List<MemoryItem>> search(String query, {int limit = 10}) async {
    final q = query.trim();
    if (q.isEmpty || items.isEmpty || limit <= 0) return const [];
    final results = <MemoryItem>[];
    final seenIds = <int>{};

    if (await _ensureReady()) {
      try {
        final hits = await _quiet(
          () => _search.search(q, limit: limit),
        );
        for (final hit in hits) {
          final item = items.where((i) => i.kbId == hit.record.id).firstOrNull;
          if (item != null && seenIds.add(item.id)) {
            results.add(item);
          }
        }
      } catch (_) {
        // Fall through to deterministic local CJK/substring scan.
      }
    }

    if (results.length < limit &&
        (_cjkRegex.hasMatch(q) || results.isEmpty)) {
      final scored = <({MemoryItem item, double score})>[];
      final lowerQ = q.toLowerCase();
      final bigrams = _cjkBigrams(lowerQ);
      for (final item in items) {
        if (seenIds.contains(item.id)) continue;
        final lowerT = item.text.toLowerCase();
        var score = 0.0;
        if (lowerT.contains(lowerQ)) {
          score += 2.0;
        }
        if (bigrams.isNotEmpty) {
          var matched = 0;
          for (final bg in bigrams) {
            if (lowerT.contains(bg)) matched++;
          }
          if (matched > 0) {
            score += matched / bigrams.length;
          }
        }
        if (score > 0) {
          scored.add((item: item, score: score));
        }
      }
      scored.sort((a, b) {
        final cmp = b.score.compareTo(a.score);
        if (cmp != 0) return cmp;
        return b.item.at.compareTo(a.item.at);
      });
      for (final s in scored) {
        if (results.length >= limit) break;
        if (seenIds.add(s.item.id)) results.add(s.item);
      }
    }
    return results;
  }

  static Set<String> _cjkBigrams(String input) {
    final chars = _cjkRegex
        .allMatches(input)
        .map((m) => m.group(0)!)
        .toList();
    if (chars.length < 2) return chars.toSet();
    final out = <String>{};
    for (var i = 0; i < chars.length - 1; i++) {
      out.add('${chars[i]}${chars[i + 1]}');
    }
    return out;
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

  Future<void> clear() => _serialized(() async {
    if (!await _ensureReady()) {
      notifyListeners();
      return;
    }
    try {
      for (final item in [...items]) {
        if (item.kbId != null) {
          await _agentStore.deleteRecord(item.kbId!);
        }
      }
      items.clear();
      pendingNudge = null;
      _writeMeta();
      error = null;
    } catch (_) {
      error = '没存上，手机存储可能满了；腾出空间后再改一次，不然关掉 App 后会丢';
    }
    notifyListeners();
  });

  @override
  void dispose() {
    if (!_autoSaves.isClosed) {
      unawaited(_autoSaves.close());
    }
    super.dispose();
  }
}
