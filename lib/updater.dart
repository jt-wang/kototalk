import 'dart:convert';
import 'dart:io';
import 'dart:ui' show Locale;

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'native.dart';
import 'settings.dart';

/// Official brand, site, repository, and contact constants.
const kotoTalkSiteUrl = 'https://kototalk.jingtao.io';
const kotoTalkSiteHost = 'kototalk.jingtao.io';
const kotoTalkTwitterUrl = 'https://x.com/thejingtao';
const kotoTalkTwitterHandle = '@thejingtao';
const kotoTalkEmail = 'hi@jingtao.io';
const kotoTalkRepoUrl = 'https://github.com/jt-wang/kototalk';
const kotoTalkReleasesApiUrl =
    'https://api.github.com/repos/jt-wang/kototalk/releases?per_page=20';

/// Current semantic version and injected build commit (`--dart-define=GIT_COMMIT=...`).
const appSemver = '0.6.0';
const appGitCommit = String.fromEnvironment('GIT_COMMIT', defaultValue: 'dev');

/// Release check cadence (mirrors Voxt's `updates_github.go`: once every 24h).
const updateCheckInterval = Duration(hours: 24);
const _updateTimeout = Duration(seconds: 12);

final _semverRe = RegExp(r'^v?(\d+)\.(\d+)\.(\d+)(?:-beta\.(\d+)(?:\.(\d+))?)?$');

/// Parsed semantic version tuple: `[major, minor, patch, isRelease(1/0), betaA, betaB]`.
List<int>? parseReleaseVersion(String raw) {
  final m = _semverRe.firstMatch(raw.trim());
  if (m == null) return null;
  final isRelease = m.group(4) == null ? 1 : 0;
  return [
    int.parse(m.group(1)!),
    int.parse(m.group(2)!),
    int.parse(m.group(3)!),
    isRelease,
    int.tryParse(m.group(4) ?? '') ?? 0,
    int.tryParse(m.group(5) ?? '') ?? 0,
  ];
}

/// True when [candidate] is strictly newer than [current].
bool isNewerVersion(String candidate, String current) {
  final a = parseReleaseVersion(candidate);
  final b = parseReleaseVersion(current);
  if (a == null || b == null) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return a[i] > b[i];
  }
  return false;
}

class ReleaseInfo {
  const ReleaseInfo({
    required this.version,
    required this.tagName,
    required this.notes,
    required this.pageUrl,
    this.apkName,
    this.apkUrl,
    this.sha256SumsUrl,
  });

  final String version;
  final String tagName;
  final String notes;
  final String pageUrl;
  final String? apkName;
  final String? apkUrl;
  final String? sha256SumsUrl;

  String notesForLocale(Locale locale) => localizedReleaseNotes(notes, locale);

  String summaryLineForLocale(Locale locale) {
    final localized = notesForLocale(locale);
    for (final raw in localized.split('\n')) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      final cleaned = line
          .replaceFirst(RegExp(r'^#{1,6}\s+'), '')
          .replaceFirst(RegExp(r'^[-*+]\s+'), '')
          .replaceFirst(RegExp(r'^\d+\.\s+'), '')
          .replaceFirst(RegExp(r'^>\s+'), '')
          .replaceAll('**', '')
          .replaceAll('__', '')
          .trim();
      if (cleaned.isNotEmpty) return cleaned;
    }
    return '';
  }
}

final _langMarkerRe = RegExp(r'<!--\s*lang:([a-zA-Z0-9_-]+)\s*-->');
final _langHeadingRe = RegExp(
  r'^#{1,3}\s*(?:中文|简体中文|繁體中文|繁体中文|English|日本語|日本語版)\s*$',
  caseSensitive: false,
);

String _cleanLangSection(String raw) {
  var text = raw.trim();
  if (text.isEmpty) return '';
  final lines = text.split('\n');
  if (lines.isNotEmpty && _langHeadingRe.hasMatch(lines.first.trim())) {
    lines.removeAt(0);
    while (lines.isNotEmpty && lines.first.trim().isEmpty) {
      lines.removeAt(0);
    }
  }
  while (lines.isNotEmpty && lines.last.trim() == '---') {
    lines.removeLast();
  }
  return lines.join('\n').trim();
}

/// Extracts localized release notes from `<!-- lang:<code> -->` sections.
/// Falls back `language-script` -> `language-country` -> `language` -> `en`
/// -> first available section -> trimmed raw body.
String localizedReleaseNotes(String body, Locale locale) {
  final matches = _langMarkerRe.allMatches(body).toList();
  if (matches.isEmpty) return body.trim();

  final sections = <String, String>{};
  for (var i = 0; i < matches.length; i++) {
    final tag = matches[i].group(1)!.toLowerCase().replaceAll('_', '-');
    final start = matches[i].end;
    final end = (i + 1 < matches.length) ? matches[i + 1].start : body.length;
    final cleaned = _cleanLangSection(body.substring(start, end));
    if (cleaned.isNotEmpty) {
      sections.putIfAbsent(tag, () => cleaned);
    }
  }
  if (sections.isEmpty) return body.trim();

  final lang = locale.languageCode.toLowerCase();
  final script = locale.scriptCode?.toLowerCase();
  final country = locale.countryCode?.toLowerCase();
  final candidates = <String>[
    if (script != null && script.isNotEmpty) '$lang-$script',
    if (country != null && country.isNotEmpty) '$lang-$country',
    lang,
    'en',
  ];
  for (final key in candidates) {
    final hit = sections[key];
    if (hit != null && hit.isNotEmpty) return hit;
  }
  return sections.values.first;
}

/// Picks the newest stable (non-draft, non-prerelease) release from GitHub API JSON.
ReleaseInfo? pickNewestRelease(
  List<dynamic> releases, {
  bool preferArm64 = true,
}) {
  ReleaseInfo? best;
  List<int>? bestVer;
  for (final item in releases) {
    if (item is! Map) continue;
    if (item['draft'] == true || item['prerelease'] == true) continue;
    final tag = '${item['tag_name'] ?? ''}'.trim();
    final parsed = parseReleaseVersion(tag);
    if (parsed == null) continue;
    final version = tag.startsWith('v') ? tag.substring(1) : tag;
    final assets = (item['assets'] as List?)?.whereType<Map>() ?? const [];
    String? arm64Name, arm64Url, uniName, uniUrl, sumsUrl;
    for (final a in assets) {
      final name = '${a['name'] ?? ''}'.trim();
      final url = '${a['browser_download_url'] ?? ''}'.trim();
      if (name.isEmpty || url.isEmpty) continue;
      if (name == 'SHA256SUMS.txt') {
        sumsUrl = url;
      } else if (name.endsWith('-android-arm64-v8a.apk')) {
        arm64Name = name;
        arm64Url = url;
      } else if (name.endsWith('-android-universal.apk')) {
        uniName = name;
        uniUrl = url;
      } else if (name.endsWith('.apk') && uniUrl == null) {
        uniName = name;
        uniUrl = url;
      }
    }
    final chosenName = preferArm64 ? (arm64Name ?? uniName) : (uniName ?? arm64Name);
    final chosenUrl = preferArm64 ? (arm64Url ?? uniUrl) : (uniUrl ?? arm64Url);
    final info = ReleaseInfo(
      version: version,
      tagName: tag,
      notes: '${item['body'] ?? ''}'.trim(),
      pageUrl: '${item['html_url'] ?? kotoTalkRepoUrl}'.trim(),
      apkName: chosenName,
      apkUrl: chosenUrl,
      sha256SumsUrl: sumsUrl,
    );
    var newer = bestVer == null;
    if (!newer) {
      for (var i = 0; i < parsed.length; i++) {
        if (parsed[i] != bestVer[i]) {
          newer = parsed[i] > bestVer[i];
          break;
        }
      }
    }
    if (newer) {
      best = info;
      bestVer = parsed;
    }
  }
  return best;
}

/// Parses standard `sha256sum` output (`<hex>  <filename>`) into filename -> lowercase hex.
Map<String, String> parseSha256Sums(String body) {
  final out = <String, String>{};
  for (final raw in body.split('\n')) {
    final line = raw.trim();
    if (line.isEmpty) continue;
    final m = RegExp(r'^([a-fA-F0-9]{64})\s+\*?(.+)$').firstMatch(line);
    if (m != null) {
      out[m.group(2)!.trim()] = m.group(1)!.toLowerCase();
    }
  }
  return out;
}

Future<bool> verifyFileSha256(File file, String expectedHex) async {
  final bytes = await file.readAsBytes();
  final actual = sha256.convert(bytes).toString().toLowerCase();
  return actual == expectedHex.trim().toLowerCase();
}

/// GitHub Releases updater following Voxt's `updates_github.go` semantics:
/// - Background check at most once per 24h using `If-None-Match` ETag.
/// - Silent on network errors in background checks.
/// - Non-intrusive dismissible banner on Home (remembers dismissed version).
/// - Android APK download verifies `SHA256SUMS.txt` before handing off to installer.
class AppUpdater extends ChangeNotifier {
  AppUpdater({
    required this.settings,
    http.Client? client,
    this.releasesUrl = kotoTalkReleasesApiUrl,
    this.currentVersion = appSemver,
    bool? isDevBuild,
    this.preferArm64 = true,
    DateTime Function()? now,
    Future<Directory> Function()? cacheDir,
  }) : _client = client ?? http.Client(),
       isDevBuild = isDevBuild ?? (appGitCommit == 'dev'),
       _now = now ?? DateTime.now,
       _cacheDir = cacheDir ?? getTemporaryDirectory;

  final CallSettings settings;
  final http.Client _client;
  final String releasesUrl;
  final String currentVersion;
  final bool isDevBuild;
  final bool preferArm64;
  final DateTime Function() _now;
  final Future<Directory> Function() _cacheDir;

  bool checking = false;
  bool downloading = false;
  double? downloadProgress;
  ReleaseInfo? available;
  String? error;
  bool checkedOnce = false;

  /// Newer release shown in the Home dismissible banner (null if dismissed or none).
  ReleaseInfo? get bannerRelease {
    final rel = available;
    if (rel == null) return null;
    if (settings.updateDismissedVersion == rel.version) return null;
    return rel;
  }

  Future<void> maybeAutoCheck() async {
    if (isDevBuild || !settings.autoCheckUpdates) return;
    final lastMs = settings.updateLastCheckMs;
    if (lastMs > 0) {
      final elapsed = _now().difference(
        DateTime.fromMillisecondsSinceEpoch(lastMs, isUtc: true),
      );
      if (elapsed < updateCheckInterval) return;
    }
    await _check(silent: true);
  }

  Future<void> checkNow() => _check(silent: false);

  Future<void> _check({required bool silent}) async {
    if (checking) return;
    checking = true;
    if (!silent) error = null;
    notifyListeners();
    try {
      final headers = <String, String>{
        'Accept': 'application/vnd.github+json',
        'User-Agent': 'KotoTalk/$currentVersion',
        if (settings.updateEtag.isNotEmpty) 'If-None-Match': settings.updateEtag,
      };
      final resp = await _client
          .get(Uri.parse(releasesUrl), headers: headers)
          .timeout(_updateTimeout);
      final checkedAtMs = _now().toUtc().millisecondsSinceEpoch;
      if (resp.statusCode == 304) {
        await settings.setUpdateCache(
          etag: resp.headers['etag'] ?? settings.updateEtag,
          lastCheckMs: checkedAtMs,
        );
        checkedOnce = true;
        return;
      }
      if (resp.statusCode == 429 ||
          (resp.statusCode == 403 && resp.headers['x-ratelimit-remaining'] == '0')) {
        if (!silent) error = '检查过于频繁，请稍后再试';
        return;
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        if (!silent) error = '检查更新失败（HTTP ${resp.statusCode}）';
        return;
      }
      final decoded = jsonDecode(utf8.decode(resp.bodyBytes));
      if (decoded is! List) {
        if (!silent) error = '更新响应格式异常';
        return;
      }
      await settings.setUpdateCache(
        etag: resp.headers['etag'] ?? '',
        lastCheckMs: checkedAtMs,
      );
      final newest = pickNewestRelease(decoded, preferArm64: preferArm64);
      available = (newest != null && isNewerVersion(newest.version, currentVersion))
          ? newest
          : null;
      checkedOnce = true;
    } catch (_) {
      if (!silent) error = '暂时无法连接 GitHub，请稍后重试';
    } finally {
      checking = false;
      notifyListeners();
    }
  }

  Future<void> dismissBanner() async {
    final rel = available;
    if (rel == null) return;
    await settings.setUpdateDismissedVersion(rel.version);
    notifyListeners();
  }

  /// Downloads the selected APK, verifies `SHA256SUMS.txt` when available,
  /// and launches Android's native in-place package installer.
  /// Returns null on success or a concise user-facing error message.
  Future<String?> downloadAndInstall(Phone phone) async {
    final rel = available;
    if (rel == null) return '没有可用更新';
    final apkUrl = rel.apkUrl;
    final apkName = rel.apkName;
    if (apkUrl == null || apkName == null) {
      await phone.openUrl(rel.pageUrl);
      return null;
    }
    if (downloading) return null;
    downloading = true;
    downloadProgress = 0;
    error = null;
    notifyListeners();

    File? apkFile;
    try {
      String? expectedHash;
      if (rel.sha256SumsUrl case final sumsUrl?) {
        final sumsResp = await _client
            .get(Uri.parse(sumsUrl))
            .timeout(_updateTimeout);
        if (sumsResp.statusCode == 200) {
          expectedHash = parseSha256Sums(utf8.decode(sumsResp.bodyBytes))[apkName];
        }
      }

      final base = await _cacheDir();
      final updatesDir = Directory(p.join(base.path, 'updates'));
      if (!updatesDir.existsSync()) {
        updatesDir.createSync(recursive: true);
      }
      apkFile = File(p.join(updatesDir.path, apkName));

      final req = http.Request('GET', Uri.parse(apkUrl));
      final streamed = await _client.send(req).timeout(const Duration(minutes: 2));
      if (streamed.statusCode < 200 || streamed.statusCode >= 300) {
        error = '下载失败（HTTP ${streamed.statusCode}）';
        return error;
      }
      final total = streamed.contentLength ?? 0;
      var received = 0;
      final sink = apkFile.openWrite();
      await for (final chunk in streamed.stream) {
        sink.add(chunk);
        received += chunk.length;
        if (total > 0) {
          downloadProgress = (received / total).clamp(0.0, 1.0);
          notifyListeners();
        }
      }
      await sink.flush();
      await sink.close();

      if (expectedHash != null && !await verifyFileSha256(apkFile, expectedHash)) {
        if (apkFile.existsSync()) apkFile.deleteSync();
        error = '安装包校验未通过，已自动删除';
        return error;
      }

      final launched = await phone.installApk(apkFile.path);
      if (!launched) {
        error = '请在系统设置中允许安装未知应用后再试';
        return error;
      }
      return null;
    } catch (_) {
      try {
        if (apkFile != null && apkFile.existsSync()) apkFile.deleteSync();
      } catch (_) {}
      error = '下载更新失败，请稍后重试';
      return error;
    } finally {
      downloading = false;
      downloadProgress = null;
      notifyListeners();
    }
  }
}
