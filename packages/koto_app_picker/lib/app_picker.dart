import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:koto_ui/koto_ui.dart';

/// An app in one profile: [user] is the Android user id of the profile
/// (0 personal, 10 or so for a work profile).
typedef AppKey = ({String pkg, int user});

String appKeyText(AppKey k) => '${k.user}:${k.pkg}';

AppKey? parseAppKey(String s) {
  final i = s.indexOf(':');
  final user = i < 0 ? null : int.tryParse(s.substring(0, i));
  return user == null ? null : (pkg: s.substring(i + 1), user: user);
}

/// A launchable app in one profile of this phone.
class InstalledApp {
  const InstalledApp({
    required this.pkg,
    required this.uid,
    required this.profile,
    required this.label,
    String? badgedLabel,
    this.icon,
  }) : badgedLabel = badgedLabel ?? label;

  /// [label] is the plain name, shown next to the icon (which carries the
  /// profile badge); [badgedLabel] is the system's name with the profile, as
  /// Android shows it where there is no icon.
  final String pkg, label, badgedLabel;

  /// Differs per profile: 10xxxxx is profile 10, such as the work profile.
  final int uid;

  /// `personal`, `work` or `private`.
  final String profile;

  /// PNG bytes of the launcher icon (with the work badge), if any.
  final Uint8List? icon;

  int get user => uid ~/ 100000;

  static InstalledApp? fromMap(Object? m) => switch (m) {
    {
      'pkg': final String pkg,
      'uid': final int uid,
      'profile': final String profile,
      'label': final String label,
    } =>
      InstalledApp(
        pkg: pkg,
        uid: uid,
        profile: profile,
        label: label,
        badgedLabel: m['badgedLabel'] as String?,
        icon: m['icon'] as Uint8List?,
      ),
    _ => null,
  };
}

const _channel = MethodChannel('dev.kototalk.apppicker');

/// Every launchable app in every profile, slow (icons).
Future<List<InstalledApp>> installedApps() async {
  if (!kIsWeb && (Platform.isIOS || Platform.isMacOS)) return const [];
  return [
    ...(await _channel.invokeMethod<List<Object?>>('apps') ?? const [])
        .map(InstalledApp.fromMap)
        .nonNulls,
  ];
}

/// Meeting apps, ticked when the user first chooses (any profile).
const meetingPackages = {
  'us.zoom.videomeetings',
  'com.google.android.apps.tachyon',
  'com.google.android.apps.meetings',
  'com.microsoft.teams',
  'com.tencent.wemeet.app',
  'com.ss.android.lark',
  'com.larksuite.suite',
  'com.cisco.webex.meetings',
  'com.skype.raider',
  'com.slack',
  'com.discord',
};

/// Apps people make internet calls with, ticked when the user first chooses.
const callPackages = {
  ...meetingPackages,
  'com.tencent.mm',
  'com.tencent.mobileqq',
  'com.tencent.wework',
  'com.alibaba.android.rimet',
  'com.whatsapp',
  'com.whatsapp.w4b',
  'jp.naver.line.android',
  'org.telegram.messenger',
  'org.thoughtcrime.securesms',
  'com.facebook.orca',
  'com.kakao.talk',
  'com.viber.voip',
};

AppKey keyOf(InstalledApp a) => (pkg: a.pkg, user: a.user);

/// The name shown for an app where there is no icon: the system's own name,
/// which says the profile for work and private space apps.
String appLabel(InstalledApp a) => a.badgedLabel;

/// The installed apps among [packages]: the first suggestion.
Set<AppKey> suggestedApps(
  List<InstalledApp> installed, [
  Set<String> packages = meetingPackages,
]) => {
  for (final a in installed)
    if (packages.contains(a.pkg)) keyOf(a),
};

/// Profiles of this phone in the order the system share sheet shows them,
/// with the tab name for each; one entry when there is no work profile or
/// private space.
List<(String, String)> profilesOf(List<InstalledApp> apps) => [
  for (final p in const [('personal', '个人'), ('work', '工作'), ('private', '私密')])
    if (p.$1 == 'personal' || apps.any((a) => a.profile == p.$1)) p,
];

/// How a page names the chosen apps next to their icons: the name of one,
/// else how many.
String chosenSummary(List<InstalledApp> chosen) =>
    chosen.length == 1 ? appLabel(chosen.single) : '${chosen.length} 个 App';

/// Playing now first, then recently used, then [suggested] apps, then by
/// name. [query] matches the name or the package.
List<InstalledApp> orderApps(
  List<InstalledApp> apps, {
  Set<int> playing = const {},
  List<AppKey> recent = const [],
  String query = '',
  Set<String> suggested = meetingPackages,
}) {
  final q = query.trim().toLowerCase();
  int rank(InstalledApp a) {
    if (playing.contains(a.uid)) return 0;
    final r = recent.indexOf(keyOf(a));
    if (r >= 0) return 1 + r;
    return suggested.contains(a.pkg) ? 100 : 200;
  }

  return [
    for (final a in apps)
      if (q.isEmpty ||
          a.label.toLowerCase().contains(q) ||
          a.pkg.toLowerCase().contains(q))
        a,
  ]..sort((a, b) {
    final c = rank(a).compareTo(rank(b));
    if (c != 0) return c;
    final l = a.label.toLowerCase().compareTo(b.label.toLowerCase());
    return l != 0 ? l : a.user.compareTo(b.user);
  });
}

/// The apps of this phone and which of them play sound now. One copy for
/// the pages that show them and the picker.
class AppCatalog extends ChangeNotifier {
  AppCatalog({Future<List<InstalledApp>> Function()? apps, this.players})
    : _apps = apps ?? installedApps;
  final Future<List<InstalledApp>> Function() _apps;

  /// uids of apps playing sound now; null when the app cannot tell.
  final Future<Set<int>> Function()? players;

  /// Null until loaded.
  List<InstalledApp>? apps;
  Set<int> playing = const {};

  Future<List<InstalledApp>> load() async {
    final list = await _apps();
    apps = list;
    notifyListeners();
    return list;
  }

  Future<void> refreshPlaying() async {
    final now = await players?.call() ?? const <int>{};
    if (setEquals(now, playing)) return;
    playing = now;
    notifyListeners();
  }
}

/// Every app of the phone, any profile; playing now and recently used first,
/// with a search over all profiles. The app keeps the choice: the page shows
/// [chosen] and [allApps] as they are whenever [listenable] changes, and
/// reports each change to [onChoose].
class AppPickerPage extends StatefulWidget {
  const AppPickerPage({
    super.key,
    required this.title,
    required this.catalog,
    required this.listenable,
    required this.chosen,
    required this.allApps,
    required this.allAppsText,
    required this.onChoose,
    this.recent = _none,
    this.suggested = meetingPackages,
  });

  final String title;
  final AppCatalog catalog;
  final Listenable listenable;

  /// The chosen apps, given the installed ones (for a first suggestion).
  final Set<AppKey> Function(List<InstalledApp> installed) chosen;
  final bool Function() allApps;

  /// What choosing every app means, in the app's words.
  final String allAppsText;
  final Future<void> Function(Set<AppKey> apps, {required bool all}) onChoose;
  final List<AppKey> Function() recent;
  final Set<String> suggested;

  static List<AppKey> _none() => const [];

  @override
  State<AppPickerPage> createState() => _AppPickerPageState();
}

class _AppPickerPageState extends State<AppPickerPage> {
  final _query = TextEditingController();
  Timer? _poll;

  AppCatalog get catalog => widget.catalog;

  @override
  void initState() {
    super.initState();
    // A phone always has apps: an empty list is one that failed to load.
    if (catalog.apps?.isEmpty ?? true) unawaited(catalog.load());
    if (catalog.players != null) {
      unawaited(catalog.refreshPlaying());
      _poll = Timer.periodic(
        const Duration(seconds: 3),
        (_) => catalog.refreshPlaying(),
      );
    }
    _query.addListener(() => setState(() {}));
  }

  @override
  void dispose() {
    _poll?.cancel();
    _query.dispose();
    super.dispose();
  }

  Future<void> _toggle(InstalledApp a, List<InstalledApp> installed) {
    final keys = {...widget.chosen(installed)};
    if (!keys.remove(keyOf(a))) keys.add(keyOf(a));
    return widget.onChoose(keys, all: widget.allApps());
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: Listenable.merge([widget.listenable, catalog]),
    builder: (context, _) {
      final installed = catalog.apps;
      final appBar = AppBar(title: Text(widget.title));
      if (installed == null) {
        return Scaffold(
          appBar: appBar,
          body: const Padding(
            padding: EdgeInsets.symmetric(horizontal: 20),
            child: Note('正在读取手机上的 App', busy: true),
          ),
        );
      }
      final c = UiColors.of(context);
      final all = widget.allApps();
      final chosen = widget.chosen(installed);
      final recent = widget.recent();
      final count = installed.where((a) => chosen.contains(keyOf(a))).length;
      // Like the system share sheet: one tab per profile when there is more
      // than one; the icons carry the profile badge. A search covers every
      // profile.
      final searching = _query.text.trim().isNotEmpty;
      final profiles = profilesOf(installed);
      final tabs = profiles.length > 1 && !searching;
      Widget list(String? profile) {
        final apps = orderApps(
          [
            for (final a in installed)
              if (profile == null || a.profile == profile) a,
          ],
          playing: catalog.playing,
          recent: recent,
          query: _query.text,
          suggested: widget.suggested,
        );
        return ListView(
          padding: const EdgeInsets.only(top: 12, bottom: 32),
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          children: [
            Group(
              children: [
                if (apps.isEmpty)
                  const Cell(title: '没有找到')
                else
                  for (final a in apps)
                    _AppCell(
                      app: a,
                      // Without the tabs, the name says the profile too.
                      title: searching ? appLabel(a) : a.label,
                      selected: chosen.contains(keyOf(a)),
                      enabled: !all,
                      playing: catalog.playing.contains(a.uid),
                      recent: recent.contains(keyOf(a)),
                      onTap: () => _toggle(a, installed),
                    ),
              ],
            ),
          ],
        );
      }

      return Scaffold(
        appBar: appBar,
        body: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: TextField(
                  controller: _query,
                  style: TextStyle(fontSize: UiType.item, color: c.text),
                  decoration: const InputDecoration(
                    hintText: '搜索 App',
                    prefixIcon: Icon(Icons.search_rounded, size: 20),
                    isDense: true,
                  ),
                ),
              ),
              const SizedBox(height: 16),
              Group(
                children: [
                  Cell(
                    title: '所有 App',
                    detail: all ? null : widget.allAppsText,
                    warning: all ? widget.allAppsText : null,
                    switchValue: all,
                    onSwitch: (v) => widget.onChoose(chosen, all: v),
                  ),
                ],
              ),
              GroupLabel(all ? '已选所有 App，下面的选择暂不生效' : '只听选中的 App，已选 $count 个'),
              // Only the list is rebuilt when the tabs come back after a
              // search, so the search field keeps the keyboard.
              Expanded(
                child: tabs
                    ? DefaultTabController(
                        length: profiles.length,
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            TabBar(
                              labelColor: c.text,
                              unselectedLabelColor: c.muted,
                              indicatorColor: c.text,
                              dividerColor: c.line,
                              dividerHeight: uiHairline,
                              labelStyle: const TextStyle(
                                fontSize: UiType.body,
                              ),
                              tabs: [
                                for (final p in profiles)
                                  Tab(text: p.$2, height: 40),
                              ],
                            ),
                            Expanded(
                              child: TabBarView(
                                children: [
                                  for (final p in profiles) list(p.$1),
                                ],
                              ),
                            ),
                          ],
                        ),
                      )
                    : list(null),
              ),
            ],
          ),
        ),
      );
    },
  );
}

class _AppCell extends StatelessWidget {
  const _AppCell({
    required this.app,
    required this.title,
    required this.selected,
    required this.enabled,
    required this.playing,
    required this.recent,
    required this.onTap,
  });

  final InstalledApp app;
  final String title;
  final bool selected, enabled, playing, recent;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final icon = app.icon;
    final detail = [if (playing) '正在播放声音', if (!playing && recent) '最近用过'];
    return Opacity(
      opacity: enabled ? 1 : 0.4,
      child: Cell(
        leading: icon == null
            ? const SizedBox(width: 32, height: 32)
            : Image.memory(icon, width: 32, height: 32),
        // The icon carries the profile badge, as in the system share sheet.
        title: title,
        detail: detail.isEmpty ? null : detail.first,
        trailing: Icon(
          selected ? Icons.check_rounded : null,
          size: 20,
          color: UiColors.of(context).text,
        ),
        onTap: enabled ? onTap : null,
      ),
    );
  }
}
