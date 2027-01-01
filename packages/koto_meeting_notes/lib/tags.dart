import 'package:koto_core/koto_core.dart';

/// Canonical `#tag` normalization and `@session`/`#tag` scope expansion shared
/// across recorder and meeting apps.
class VoiceTagPolicy {
  VoiceTagPolicy._();

  static const int maxTagLength = 24;

  static const List<String> presetTags = <String>[
    '周会',
    '客户',
    '产品',
    '1on1',
    '复盘',
    '面试',
  ];

  static String normalizeTag(String raw) {
    var clean = raw.trim();
    while (clean.startsWith('#')) {
      clean = clean.substring(1).trim();
    }
    clean = clean.replaceAll(RegExp(r'\s+'), ' ');
    if (clean.length > maxTagLength) {
      clean = clean.substring(0, maxTagLength).trim();
    }
    return clean;
  }

  static List<String> normalizeTags(Iterable<String> rawTags) {
    final native = KotoCoreRuntime.nativeOrNull;
    if (native != null) {
      return List.unmodifiable(native.normalizeTags(rawTags));
    }
    return normalizeTagsDart(rawTags);
  }

  static List<String> normalizeTagsDart(Iterable<String> rawTags) {
    final out = <String>[];
    for (final item in rawTags) {
      final norm = normalizeTag(item);
      if (norm.isNotEmpty && !out.contains(norm)) out.add(norm);
    }
    return List.unmodifiable(out);
  }
}

/// Represents the meetings selected for an Agent conversation via explicit `@`
/// session references and/or `#tag` group references.
class AgentScopeSelection {
  const AgentScopeSelection({
    this.lockedSessionId,
    this.sessionIds = const [],
    this.tags = const [],
  });

  final String? lockedSessionId;
  final List<String> sessionIds;
  final List<String> tags;

  bool get isLocked => lockedSessionId != null && lockedSessionId!.isNotEmpty;
  bool get isEmpty => !isLocked && sessionIds.isEmpty && tags.isEmpty;
}

/// Expands an [AgentScopeSelection] into a deterministic, deduplicated list of
/// session IDs in [orderedSessionIds] order.
List<String> resolveScopedSessionIds({
  required AgentScopeSelection scope,
  required Iterable<String> orderedSessionIds,
  required List<String> Function(String sessionId) tagsOf,
}) {
  return resolveScopedSessionIdsDart(
    scope: scope,
    orderedSessionIds: orderedSessionIds,
    tagsOf: tagsOf,
  );
}

List<String> resolveScopedSessionIdsDart({
  required AgentScopeSelection scope,
  required Iterable<String> orderedSessionIds,
  required List<String> Function(String sessionId) tagsOf,
}) {
  if (scope.isLocked) {
    return List.unmodifiable([scope.lockedSessionId!]);
  }
  final normalizedTags = VoiceTagPolicy.normalizeTags(scope.tags).toSet();
  final explicitIds = scope.sessionIds.where((id) => id.isNotEmpty).toSet();
  final result = <String>[];
  final seen = <String>{};

  for (final id in orderedSessionIds) {
    if (id.isEmpty || seen.contains(id)) continue;
    final direct = explicitIds.contains(id);
    final byTag =
        normalizedTags.isNotEmpty &&
        tagsOf(
          id,
        ).map(VoiceTagPolicy.normalizeTag).any(normalizedTags.contains);
    if (direct || byTag) {
      seen.add(id);
      result.add(id);
    }
  }

  // Keep explicitly pinned IDs even if not present in orderedSessionIds yet.
  for (final id in scope.sessionIds) {
    if (id.isNotEmpty && seen.add(id)) {
      result.add(id);
    }
  }
  return List.unmodifiable(result);
}
