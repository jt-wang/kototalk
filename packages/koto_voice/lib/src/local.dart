import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:koto_soniox/stt_types.dart';

import 'kit.dart';

/// Why 手机本地 cannot run, in the user's words, for an error code from
/// LocalEngine.kt; null when the code is not fatal (the session goes on).
String? localErrorText(String code) => switch (code) {
  'old' => '手机本地需要 Android 13 或更新',
  'unavailable' => '这台手机没有离线语音识别，换回 Soniox',
  'mic' => '手机本地识别需要麦克风权限',
  'language' => '这台手机的离线识别不支持这个语言',
  'language_pack' => '先在「识别和翻译」里下载离线语音识别',
  'translate_language' => '离线翻译不支持这个语言',
  'ignored_audio' => '手机的离线识别没有在读声音，停止后再试',
  'busy' => '手机的离线识别一次只能听一路，已经有一路在用。关掉另一路后再试，或者改用 Soniox',
  _ => null,
};

/// What stops 手机本地 for good in [e], in the user's words; null when [e]
/// is not from it or the session can just be opened again.
String? localFailure(SttStreamEvent e) {
  final code = e.failureCode;
  return code != null && code.startsWith('local:')
      ? localErrorText(code.substring(6))
      : null;
}

/// Delays the local engine measured for one sentence, in ms; null when unknown.
typedef LocalTiming = ({int? recognizeMs, int? translateMs, String? error});

/// One session of 手机本地 (LocalEngine.kt), shaped like a Soniox session so
/// the interpreter and 试音 treat both alike: each sentence the phone
/// recognizes becomes a translated turn once ML Kit has translated it. With
/// [target] the same as [source] it is only recognized: nothing to wait for.
class LocalSession implements SttStreamSession {
  LocalSession(this.kit, {required this.source, required this.target})
    : id = 'local-${_count++}';

  static int _count = 0;
  final VoiceKit kit;
  final String source, target, id;
  final _ctl = StreamController<SttStreamEvent>.broadcast(sync: true);
  StreamSubscription<Map<Object?, Object?>>? _sub;
  final _originals = <String>[];
  final _translations = <String?>[];
  final _timings = <LocalTiming>[];

  /// Where each sentence was said in this session's audio, in ms; approximate
  /// (LocalEngine.kt's firstVoicedMs): enough to order both sides of a call.
  final _spans = <(int?, int?)>[];
  String _partial = '';
  bool _open = false;
  int _timed = 0, _used = 0;

  /// What was measured for the sentence said as [original] whose Japanese
  /// includes [text]. Lines are asked for in order, a sentence's Japanese may
  /// become several lines and the same words may be said twice, so it looks
  /// from where the last line ended.
  LocalTiming? timing(String original, String text) {
    final piece = text.trim();
    for (var i = _timed; i < _originals.length; i++) {
      if (_originals[i] != original.trim()) continue;
      final at = (_translations[i] ?? '').indexOf(
        piece,
        i == _timed ? _used : 0,
      );
      if (at < 0) continue;
      _timed = i;
      _used = at + piece.length;
      return _timings[i];
    }
    return null;
  }

  @override
  Stream<SttStreamEvent> get events => _ctl.stream;
  @override
  bool get isOpen => _open;
  @override
  bool get isServerReady => _open;

  /// Throws [LocalEngineError] when the phone refuses.
  @override
  Future<void> start({Duration timeout = const Duration(seconds: 15)}) async {
    _sub = kit.events.listen(_onEvent);
    final refused = await kit.localStart(id, source, target).timeout(timeout);
    if (refused != null) {
      await _sub?.cancel();
      _sub = null;
      throw LocalEngineError(refused);
    }
    _open = true;
  }

  void _onEvent(Map<Object?, Object?> e) {
    if (e['event'] != 'local' || e['session'] != id) return;
    switch (e['type']) {
      case 'partial':
        _partial = '${e['text'] ?? ''}';
      case 'final':
        _partial = '';
        _originals.add('${e['text']}'.trim());
        _translations.add(source == target ? '' : null);
        _spans.add((e['startMs'] as int?, e['endMs'] as int?));
        _timings.add((
          recognizeMs: e['recognizeMs'] as int?,
          translateMs: null,
          error: null,
        ));
      case 'translation':
        final i = e['seq'] as int;
        if (i >= _translations.length) return;
        final error = e['error'] as String?;
        // A failed translation is not spoken; the log says why.
        _translations[i] = error == null ? '${e['text'] ?? ''}' : '';
        _timings[i] = (
          recognizeMs: _timings[i].recognizeMs,
          translateMs: e['translateMs'] as int?,
          error: error,
        );
        if (error != null) {
          _ctl.add(
            SttStreamEvent(
              type: 'note',
              error: '离线翻译失败（$error），这句没说：${_originals[i]}',
            ),
          );
        }
      case 'error':
        _ctl.add(
          SttStreamEvent(
            type: 'error',
            failureCode: 'local:${e['code']}',
            error: e['detail'] as String?,
          ),
        );
        return;
      case _:
        return;
    }
    _ctl.add(_snapshot());
  }

  SttStreamEvent _snapshot({String type = 'partial'}) {
    final waiting = _translations.indexWhere((t) => t == null);
    // Sentences go out in the order they were said: one translated ahead of
    // an earlier one still translating waits for it.
    final done = waiting < 0 ? _originals.length : waiting;
    final turns = [
      for (var i = 0; i < _originals.length; i++)
        SttTranslationTurn(
          targetLanguage: target,
          sourceLanguage: source,
          text: i < done ? _translations[i]! : '',
          isFinal: i < done,
          sourceText: _originals[i],
        ),
      if (_partial.isNotEmpty)
        SttTranslationTurn(
          targetLanguage: target,
          sourceLanguage: source,
          text: '',
          isFinal: false,
          sourceText: _partial,
        ),
    ];
    final pending = waiting >= 0
        ? _originals[waiting]
        : _partial.isNotEmpty
        ? _partial
        : null;
    // The same sentences for a caller that reads [SttStreamEvent.sentences]
    // (通话翻译 places them on the call's timeline).
    final sentences = [
      for (var i = 0; i < _originals.length; i++)
        SttSentence(
          text: _originals[i],
          translation: i < done && _translations[i]!.isNotEmpty
              ? _translations[i]
              : null,
          startMs: _spans[i].$1,
          endMs: _spans[i].$2,
          language: source,
          closed: true,
          sourceFinal: true,
          translationFinal: i < done,
        ),
      if (_partial.isNotEmpty)
        SttSentence(
          text: _partial,
          language: source,
          closed: false,
          sourceFinal: false,
          translationFinal: false,
        ),
    ];
    return SttStreamEvent(
      type: type,
      sentences: sentences,
      translationTurns: turns,
      pendingTranslationSource: pending == null
          ? null
          : SttSourceChunk(language: source, text: pending),
      // Every sentence is translated: hand the last one out now.
      endpoint: pending == null && _originals.isNotEmpty,
    );
  }

  @override
  void sendPcm(Uint8List pcm16le) {
    if (_open) unawaited(kit.localPcm(id, pcm16le));
  }

  @override
  void finalizeUtterance() {}

  /// Closes the audio; the recognizer finishes its last sentence and the
  /// translations still running come in.
  @override
  Future<SttStreamEvent?> finish({
    Duration timeout = const Duration(seconds: 20),
  }) async {
    if (!_open) return null;
    _open = false;
    await kit.localFinish(id).timeout(timeout, onTimeout: () {});
    _partial = '';
    // A translation still running now never comes: count it as failed, so
    // the sentences after it go out.
    for (var i = 0; i < _translations.length; i++) {
      if (_translations[i] != null) continue;
      _translations[i] = '';
      _ctl.add(
        SttStreamEvent(
          type: 'note',
          error: '离线翻译没有在结束前完成，这句没说：${_originals[i]}',
        ),
      );
    }
    return _snapshot(type: 'done');
  }

  @override
  Future<void> close() => dispose();

  @override
  Future<void> dispose() async {
    _open = false;
    await _sub?.cancel();
    _sub = null;
    await kit.localCancel(id);
    if (!_ctl.isClosed) await _ctl.close();
  }
}

/// The phone refused to start 手机本地; [code] as in LocalEngine.kt.
class LocalEngineError implements Exception {
  const LocalEngineError(this.code);
  final String code;
  @override
  String toString() => localErrorText(code) ?? '手机本地出错（$code）';
}

/// The language of 手机本地 as its rows name it.
String localLanguageName(String code) => localLanguageNames[code] ?? code;

/// Spoken languages as 手机本地's rows name them: recognition is of speech
/// (普通话), translation of writing (中文).
const localLanguageNames = {
  'zh': '普通话',
  'en': '英语',
  'ja': '日语',
  'ko': '韩语',
  'fr': '法语',
  'de': '德语',
  'es': '西班牙语',
};

/// What this phone has for 手机本地, from LocalEngine.kt's `localStatus`.
class LocalStatus {
  const LocalStatus({
    this.system = 'error',
    this.probe = const {},
    this.models,
    this.sizes = const {},
    this.modelsError,
  });

  factory LocalStatus.fromMap(Map<Object?, Object?> m) {
    final tr = m['translation'] as Map? ?? const {};
    return LocalStatus(
      system: m['system'] as String? ?? 'error',
      probe: m['probe'] as Map? ?? const {},
      models: (tr['downloaded'] as List?)?.cast<String>(),
      sizes: {
        for (final e in (tr['sizes'] as Map? ?? const {}).entries)
          '${e.key}': e.value as int?,
      },
      modelsError: tr['error'] as String?,
    );
  }

  /// The recognizer's language pack: `installed`, `pending`, `supported`
  /// (can be downloaded), `unsupported`, `none` (the system names no offline
  /// recognizer), `create_failed`, `support_error`, `timeout`, `old` (before
  /// Android 13) or `error`.
  final String system;

  /// What the check saw, as LocalEngine.kt's `systemLanguage` reports it.
  final Map<Object?, Object?> probe;

  /// Downloaded translation languages; null when the query failed.
  final List<String>? models;

  /// Bytes per downloaded language; null when its files were not found.
  final Map<String, int?> sizes;
  final String? modelsError;

  bool hasModels(String source, String target) =>
      (models?.contains(source) ?? false) &&
      (models?.contains(target) ?? false);

  /// The offline recognition row: what it found and what to do next, for
  /// [language] (`zh` or `en`).
  String packDetail(String language) {
    final name = localLanguageName(language);
    return switch (system) {
      'installed' => '$name，已下载，由系统管理',
      'pending' => '$name，系统正在下载，由系统管理',
      'supported' => '$name，还没下载，下载后由系统管理',
      'unsupported' => '系统的离线识别不支持$name，用 Soniox',
      'none' => '系统没有设置离线识别服务，这台手机用不了，用 Soniox',
      'create_failed' =>
        '系统没让本 App 用离线识别（${probe['createError']}），用 Soniox，并复制测试结果发给开发者',
      'support_error' => '系统查询失败（错误 ${probe['supportError']}），点重试，还不行就去系统设置看',
      'timeout' => '系统 10 秒没有回答，点重试',
      'old' => '需要 Android 13 或更新，用 Soniox',
      _ => '检查失败，点重试',
    };
  }

  /// The raw check, for the test report.
  String report(String language) {
    final p = probe;
    String list(Object? l) =>
        l is List ? (l.isEmpty ? '无' : l.join(' ')) : '未查';
    return [
      '离线语音识别检查（$language）：$system',
      '查询的语言：${p['tag'] ?? '未知'}，系统用的：${p['found'] ?? '无'}',
      '系统有离线识别服务：${p['available'] ?? '未查'}，创建失败：${p['createError'] ?? '无'}，'
          '查询错误码：${p['supportError'] ?? '无'}，用时 ${p['ms'] ?? '未知'} ms',
      '已下载：${list(p['installed'])}',
      '正在下载：${list(p['pending'])}',
      '可下载：${list(p['supported'])}',
      '识别服务：${list(p['recognizers'])}，Speech Services by Google：${p['speechServices'] ?? '没装或看不到'}',
      '离线翻译：${modelsError ?? (models ?? const []).map((m) => '$m ${sizes[m] ?? '大小未知'}').join('，')}',
    ].join('\n');
  }
}

/// Bytes as the rows show them.
String sizeText(int? bytes) => bytes == null
    ? '大小未知'
    : bytes < 1000000
    ? '${(bytes / 1000).ceil()} KB'
    : '${(bytes / 1000000).toStringAsFixed(1)} MB';

/// 手机本地 on this phone: one copy of its state, refreshed when the setup
/// page shows it, when the app comes back and after a download.
class LocalCheck extends ChangeNotifier {
  LocalCheck(this.kit) {
    kit.events.listen(_onEvent);
  }

  final VoiceKit kit;

  /// Null until checked for [checkedSource].
  LocalStatus? status;
  String checkedSource = '';

  /// `system` or `translate` -> what its download is doing, while it runs or failed.
  final downloads = <String, String>{};
  String _source = 'zh', _target = 'ja';

  /// Which system page 去系统设置 last opened, for the test report.
  String? openedSettings;

  Future<void> refresh(String source, String target) async {
    _source = source;
    _target = target;
    if (checkedSource != source) status = null;
    final m = await kit.localStatus(source);
    status = LocalStatus.fromMap(m);
    checkedSource = source;
    notifyListeners();
  }

  Future<void> download(String what) async {
    downloads[what] = '正在下载，需要联网';
    notifyListeners();
    await kit.localDownload(what, _source, _target);
  }

  /// Deletes one translation language; null when deleted, otherwise why not.
  Future<String?> deleteModel(String language) async {
    final error = await kit.localDeleteModel(language);
    await refresh(_source, _target);
    return error;
  }

  Future<void> openSpeechSettings() async {
    openedSettings = await kit.localOpenSpeechSettings() ?? '打不开系统设置';
    notifyListeners();
  }

  /// The raw check and the last download results, for the test report.
  String report() => [
    status?.report(_source) ?? '离线语音识别检查：还没查',
    if (downloads.isNotEmpty)
      '下载：${downloads.entries.map((e) => '${e.key} ${e.value}').join('，')}',
    if (openedSettings != null) '去系统设置打开了：$openedSettings',
  ].join('\n');

  void _onEvent(Map<Object?, Object?> e) {
    if (e['event'] != 'localDownload') return;
    final what = '${e['what']}';
    // Another check's recognizer pack (通话翻译 checks both sides' languages);
    // the translation models are the same pair for both.
    if (what == 'system' && e['source'] != null && e['source'] != _source) {
      return;
    }
    final percent = e['percent'];
    switch (e['state']) {
      case 'progress':
        downloads[what] = percent is int ? '正在下载 $percent%' : '正在下载，需要联网';
      case 'scheduled':
        downloads[what] = '已排队，系统会在合适的时候下载';
        unawaited(refresh(_source, _target));
      case 'done' || 'cancelled':
        downloads.remove(what);
        unawaited(refresh(_source, _target));
      case 'failed':
        downloads[what] = '下载失败：${e['error'] ?? ''}';
    }
    notifyListeners();
  }

  /// What 手机本地 still needs before it can start, in the user's words.
  List<String> missing({required bool mic}) {
    final st = status;
    if (st == null) return const ['这台手机的检查结果'];
    return [
      if (st.system != 'installed') '离线语音识别',
      if (_source != _target && !st.hasModels(_source, _target)) '离线翻译',
      if (!mic) '麦克风权限',
    ];
  }
}
