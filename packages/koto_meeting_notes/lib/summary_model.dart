import 'recording_snapshot.dart';

List<int> _times(List<int> values) {
  if (values.isEmpty || values.any((n) => n < 0)) {
    throw ArgumentError('atMs must contain recording-relative timestamps');
  }
  return List.unmodifiable(values.toSet().toList()..sort());
}

class SummaryItem {
  SummaryItem({required this.text, required List<int> atMs})
    : atMs = _times(atMs);
  final String text;
  final List<int> atMs;
  Map<String, Object?> toJson() => {'text': text, 'atMs': atMs};
}

class SummaryAction {
  SummaryAction({
    required this.task,
    this.owner,
    this.due,
    required List<int> atMs,
  }) : atMs = _times(atMs);
  final String task;
  final String? owner, due;
  final List<int> atMs;
  Map<String, Object?> toJson() => {
    'task': task,
    'owner': owner,
    'due': due,
    'atMs': atMs,
  };
}

class RecordingSummary {
  const RecordingSummary({
    required this.snapshotVersion,
    required this.recordingId,
    required this.gaps,
    required this.complete,
    required this.model,
    required this.generatedAt,
    required this.language,
    required this.estimatedTimes,
    this.keyPoints = const [],
    this.decisions = const [],
    this.openQuestions = const [],
    this.actions = const [],
  });
  final int snapshotVersion;
  final String model, generatedAt, language, recordingId;
  final List<SnapshotGap> gaps;
  final bool complete;
  final bool estimatedTimes;
  final List<SummaryItem> keyPoints, decisions, openQuestions;
  final List<SummaryAction> actions;
  bool get isEmpty =>
      keyPoints.isEmpty &&
      decisions.isEmpty &&
      openQuestions.isEmpty &&
      actions.isEmpty;

  Map<String, Object?> toJson() => {
    'snapshotVersion': snapshotVersion,
    'recordingId': recordingId,
    'gaps': [for (final gap in gaps) gap.toJson()],
    'complete': complete,
    'model': model,
    'generatedAt': generatedAt,
    'language': language,
    'estimatedTimes': estimatedTimes,
    'keyPoints': [for (final i in keyPoints) i.toJson()],
    'decisions': [for (final i in decisions) i.toJson()],
    'openQuestions': [for (final i in openQuestions) i.toJson()],
    'actions': [for (final i in actions) i.toJson()],
  };

  static RecordingSummary? decode(Object? json, {String? legacyRecordingId}) {
    if (json is! Map) return null;
    final legacy = !json.containsKey('snapshotVersion');
    final revision = legacy ? json['sourceRevision'] : json['snapshotVersion'],
        model = json['model'],
        date = json['generatedAt'],
        estimated = json['estimatedTimes'];
    if (revision is! int ||
        model is! String ||
        date is! String ||
        estimated is! bool) {
      return null;
    }
    final generated = DateTime.tryParse(date);
    if (generated == null) return null;
    final id = legacy ? legacyRecordingId ?? '' : json['recordingId'];
    final language = json['language'] ?? (legacy ? 'auto' : null);
    final complete = legacy ? true : json['complete'];
    final rawGaps = legacy ? const [] : json['gaps'];
    if (id is! String ||
        language is! String ||
        complete is! bool ||
        rawGaps is! List) {
      return null;
    }
    final gaps = <SnapshotGap>[];
    for (final raw in rawGaps) {
      final gap = SnapshotGap.decode(raw);
      if (gap == null) return null;
      gaps.add(gap);
    }
    String? string(Object? value) =>
        value is String && value.trim().isNotEmpty ? value.trim() : null;
    List<T> items<T>(
      String key,
      String field,
      T Function(Map, String, List<int>) make,
    ) {
      final array = json[key];
      if (array is! List) return [];
      final result = <T>[];
      for (final row in array.whereType<Map>()) {
        final text = string(row[field]), times = row['atMs'];
        if (text == null || times is! List) continue;
        final valid = times.whereType<int>().where((n) => n >= 0).toList();
        if (valid.isNotEmpty) result.add(make(row, text, valid));
      }
      return result;
    }

    List<SummaryItem> points(String key) => items(
      key,
      'text',
      (_, text, times) => SummaryItem(text: text, atMs: times),
    );
    return RecordingSummary(
      snapshotVersion: revision,
      recordingId: id,
      complete: complete,
      gaps: List.unmodifiable(gaps),
      model: model,
      generatedAt: generated.toUtc().toIso8601String(),
      language: language,
      estimatedTimes: estimated,
      keyPoints: points('keyPoints'),
      decisions: points('decisions'),
      openQuestions: points('openQuestions'),
      actions: items(
        'actions',
        'task',
        (row, task, times) => SummaryAction(
          task: task,
          owner: string(row['owner']),
          due: string(row['due']),
          atMs: times,
        ),
      ),
    );
  }
}

class SummaryException implements Exception {
  const SummaryException(this.code, {this.statusCode, this.detail});
  final String code;
  final int? statusCode;
  final String? detail;
  String get message {
    final text = switch (code) {
      'missing' => '未配置云端模型，请在设置中填写连接信息',
      'consent' => '需要先同意上传转写文本',
      'credentials' => '服务拒绝了 API Key，请核对 API Key 和 Base URL',
      'permission' => '账号无权使用此模型，请检查服务权限',
      'model' => '找不到所填模型，请检查模型名',
      'balance' => '余额不足，请充值后重试',
      'rate_limit' => '请求过多，稍后重试',
      'network' => '无法连接服务，请检查网络或服务地址',
      'server' => '服务暂时出错，稍后重试',
      'response' => '模型返回内容无法解析',
      'insecure' => 'Base URL 需要以 https:// 开头',
      'cancelled' => '摘要生成已取消',
      'empty_transcript' => '没有可总结的转写文本',
      'unavailable' => '手机本地模型不可用',
      'context' => '内容超出模型上下文',
      _ => '生成摘要失败，请重试',
    };
    final base = statusCode == null ? text : '$text（HTTP $statusCode）';
    final extra = detail?.trim() ?? '';
    if (extra.isEmpty || extra == text || extra == base) return base;
    return '$base：$extra';
  }

  @override
  String toString() => message;
}
