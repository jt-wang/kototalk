import 'dart:convert';
import 'dart:io';
import 'dart:ui';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:kototalk/settings.dart';
import 'package:kototalk/updater.dart';

import 'fakes.dart';

void main() {
  test('parseReleaseVersion and isNewerVersion compare semver and betas cleanly', () {
    expect(isNewerVersion('0.6.0', '0.5.0'), isTrue);
    expect(isNewerVersion('0.5.1', '0.5.0'), isTrue);
    expect(isNewerVersion('1.0.0', '0.9.9'), isTrue);
    expect(isNewerVersion('0.5.0', '0.5.0'), isFalse);
    expect(isNewerVersion('0.4.9', '0.5.0'), isFalse);
    expect(isNewerVersion('0.6.0-beta.1', '0.6.0'), isFalse);
    expect(isNewerVersion('0.6.0', '0.6.0-beta.1'), isTrue);
    expect(parseReleaseVersion('v0.6.0'), isNotNull);
    expect(parseReleaseVersion('not-a-version'), isNull);
  });

  test('pickNewestRelease skips drafts/prereleases and prefers arm64 APK with SHA256SUMS', () {
    final jsonList = [
      {
        'tag_name': 'v0.7.0',
        'draft': true,
        'prerelease': false,
        'body': 'Draft notes',
        'html_url': 'https://github.com/jt-wang/kototalk/releases/tag/v0.7.0',
        'assets': [],
      },
      {
        'tag_name': 'v0.6.1-beta.1',
        'draft': false,
        'prerelease': true,
        'body': 'Beta notes',
        'html_url': 'https://github.com/jt-wang/kototalk/releases/tag/v0.6.1-beta.1',
        'assets': [],
      },
      {
        'tag_name': 'v0.6.0',
        'draft': false,
        'prerelease': false,
        'body': '优化收音稳定性，修复字幕同步。',
        'html_url': 'https://github.com/jt-wang/kototalk/releases/tag/v0.6.0',
        'assets': [
          {
            'name': 'KotoTalk-v0.6.0-android-universal.apk',
            'browser_download_url': 'https://example.com/universal.apk',
          },
          {
            'name': 'KotoTalk-v0.6.0-android-arm64-v8a.apk',
            'browser_download_url': 'https://example.com/arm64.apk',
          },
          {
            'name': 'SHA256SUMS.txt',
            'browser_download_url': 'https://example.com/SHA256SUMS.txt',
          },
        ],
      },
    ];
    final picked = pickNewestRelease(jsonList, preferArm64: true);
    expect(picked, isNotNull);
    expect(picked!.version, '0.6.0');
    expect(picked.apkName, 'KotoTalk-v0.6.0-android-arm64-v8a.apk');
    expect(picked.apkUrl, 'https://example.com/arm64.apk');
    expect(picked.sha256SumsUrl, 'https://example.com/SHA256SUMS.txt');

    final universal = pickNewestRelease(jsonList, preferArm64: false);
    expect(universal!.apkName, 'KotoTalk-v0.6.0-android-universal.apk');
  });

  test('AppUpdater auto-check obeys 24h throttle, ETag 304, dismiss, and dev-build guard', () async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    final phone = FakePhone();
    var now = DateTime.utc(2027, 1, 1, 12, 0);
    var hits = 0;
    String? lastIfNoneMatch;

    final client = MockClient((req) async {
      hits++;
      lastIfNoneMatch = req.headers['If-None-Match'];
      if (hits == 1) {
        return http.Response(
          jsonEncode([
            {
              'tag_name': 'v0.6.0',
              'draft': false,
              'prerelease': false,
              'body': 'Stability improvements',
              'html_url': 'https://github.com/jt-wang/kototalk/releases/tag/v0.6.0',
              'assets': [
                {
                  'name': 'KotoTalk-v0.6.0-android-arm64-v8a.apk',
                  'browser_download_url': 'https://example.com/arm64.apk',
                },
              ],
            },
          ]),
          200,
          headers: {'etag': '"etag-v1"'},
        );
      }
      return http.Response('', 304, headers: {'etag': '"etag-v1"'});
    });

    final devUpdater = AppUpdater(
      settings: settings,
      client: client,
      currentVersion: '0.5.0',
      isDevBuild: true,
      now: () => now,
    );
    await devUpdater.maybeAutoCheck();
    expect(hits, 0);

    final updater = AppUpdater(
      settings: settings,
      client: client,
      currentVersion: '0.5.0',
      isDevBuild: false,
      now: () => now,
    );
    await updater.maybeAutoCheck();
    expect(hits, 1);
    expect(updater.available?.version, '0.6.0');
    expect(updater.bannerRelease?.version, '0.6.0');
    expect(settings.updateEtag, '"etag-v1"');

    // Within 24h: skipped.
    now = now.add(const Duration(hours: 6));
    await updater.maybeAutoCheck();
    expect(hits, 1);

    // Dismiss hides Home banner but keeps About update available.
    await updater.dismissBanner();
    expect(updater.bannerRelease, isNull);
    expect(updater.available?.version, '0.6.0');
    expect(settings.updateDismissedVersion, '0.6.0');

    // Past 24h: sends ETag and accepts 304.
    now = now.add(const Duration(hours: 20));
    await updater.maybeAutoCheck();
    expect(hits, 2);
    expect(lastIfNoneMatch, '"etag-v1"');
    expect(updater.available?.version, '0.6.0');

    // Network failure during auto-check stays silent.
    final errUpdater = AppUpdater(
      settings: settings,
      client: MockClient((_) async => throw const SocketException('offline')),
      currentVersion: '0.5.0',
      isDevBuild: false,
      now: () => now.add(const Duration(days: 2)),
    );
    await errUpdater.maybeAutoCheck();
    expect(errUpdater.error, isNull);
    expect(phone.installedApks, isEmpty);
  });

  test('downloadAndInstall verifies SHA-256 and deletes tampered APKs', () async {
    final settings = CallSettings(MemoryStorage());
    await settings.load();
    final phone = FakePhone();
    final tmp = Directory.systemTemp.createTempSync('koto_upd_');
    addTearDown(() {
      if (tmp.existsSync()) tmp.deleteSync(recursive: true);
    });

    final validBytes = utf8.encode('fake-apk-binary-payload');
    final validHash = sha256.convert(validBytes).toString();
    var serveTampered = false;

    final client = MockClient((req) async {
      final path = req.url.path;
      if (path.endsWith('/releases')) {
        return http.Response(
          jsonEncode([
            {
              'tag_name': 'v0.6.0',
              'draft': false,
              'prerelease': false,
              'body': 'Release v0.6.0',
              'html_url': 'https://github.com/jt-wang/kototalk/releases/tag/v0.6.0',
              'assets': [
                {
                  'name': 'KotoTalk-v0.6.0-android-arm64-v8a.apk',
                  'browser_download_url': 'https://example.com/KotoTalk-v0.6.0-android-arm64-v8a.apk',
                },
                {
                  'name': 'SHA256SUMS.txt',
                  'browser_download_url': 'https://example.com/SHA256SUMS.txt',
                },
              ],
            },
          ]),
          200,
        );
      }
      if (path.endsWith('SHA256SUMS.txt')) {
        return http.Response('$validHash  KotoTalk-v0.6.0-android-arm64-v8a.apk\n', 200);
      }
      return http.Response.bytes(
        serveTampered ? utf8.encode('tampered-bytes') : validBytes,
        200,
      );
    });

    final updater = AppUpdater(
      settings: settings,
      client: client,
      currentVersion: '0.5.0',
      isDevBuild: false,
      cacheDir: () async => tmp,
    );
    await updater.checkNow();
    expect(updater.available?.version, '0.6.0');

    // Tampered APK must be rejected and deleted.
    serveTampered = true;
    final badErr = await updater.downloadAndInstall(phone);
    expect(badErr, isNotNull);
    expect(phone.installedApks, isEmpty);
    expect(
      tmp.listSync(recursive: true).where((e) => e.path.endsWith('.apk')),
      isEmpty,
    );

    // Valid APK installs cleanly.
    serveTampered = false;
    final okErr = await updater.downloadAndInstall(phone);
    expect(okErr, isNull);
    expect(phone.installedApks, hasLength(1));
    expect(phone.installedApks.first, endsWith('KotoTalk-v0.6.0-android-arm64-v8a.apk'));
  });

  test('localizedReleaseNotes selects matching app locale with clean fallback', () {
    const body = '''
<!-- lang:zh -->
## 中文

**全屏首页点击与实时翻译**

- **全屏首页**：点击空白处即可开始记录。
- **自动更新**：内置版本检查与校验。

<!-- lang:en -->
## English

- **Full-canvas Home**: Tap anywhere on Home to start recording.
- **Auto-update**: Built-in release check and verification.

<!-- lang:ja -->
## 日本語

- **フルスクリーンホーム**：画面をタップしてすぐ記録を開始。
''';

    final zh = localizedReleaseNotes(body, const Locale('zh', 'CN'));
    expect(zh, contains('全屏首页'));
    expect(zh, isNot(contains('## 中文')));
    expect(zh, isNot(contains('Full-canvas Home')));
    expect(zh, isNot(contains('フルスクリーン')));

    final en = localizedReleaseNotes(body, const Locale('en', 'US'));
    expect(en, contains('Full-canvas Home'));
    expect(en, isNot(contains('## English')));
    expect(en, isNot(contains('全屏首页')));

    final ja = localizedReleaseNotes(body, const Locale('ja'));
    expect(ja, contains('フルスクリーンホーム'));
    expect(ja, isNot(contains('## 日本語')));

    final frFallback = localizedReleaseNotes(body, const Locale('fr', 'FR'));
    expect(frFallback, contains('Full-canvas Home'));
    expect(frFallback, isNot(contains('全屏首页')));

    const plain = '  Plain release notes\nSecond line  ';
    expect(localizedReleaseNotes(plain, const Locale('zh', 'CN')), 'Plain release notes\nSecond line');

    const zhHantBody = '''
<!-- lang:zh-Hant -->
## 繁體中文
繁體更新說明。
<!-- lang:zh -->
## 中文
简体更新说明。
''';
    expect(
      localizedReleaseNotes(zhHantBody, const Locale.fromSubtags(languageCode: 'zh', scriptCode: 'Hant')),
      '繁體更新說明。',
    );
    expect(
      localizedReleaseNotes(zhHantBody, const Locale('zh', 'CN')),
      '简体更新说明。',
    );

    final rel = ReleaseInfo(
      version: '0.6.0',
      tagName: 'v0.6.0',
      notes: body,
      pageUrl: 'https://github.com/jt-wang/kototalk/releases/tag/v0.6.0',
    );
    expect(
      rel.notesForLocale(const Locale('en', 'US')),
      contains('Full-canvas Home'),
    );
    expect(
      rel.summaryLineForLocale(const Locale('zh', 'CN')),
      '全屏首页点击与实时翻译',
    );
    expect(
      rel.summaryLineForLocale(const Locale('en', 'US')),
      'Full-canvas Home: Tap anywhere on Home to start recording.',
    );
    expect(
      rel.summaryLineForLocale(const Locale('ja')),
      'フルスクリーンホーム：画面をタップしてすぐ記録を開始。',
    );
  });
}
