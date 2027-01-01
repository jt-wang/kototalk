import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_app_picker/app_picker.dart';
import 'package:koto_ui/koto_ui.dart';

const _wechat = InstalledApp(
  pkg: 'com.tencent.mm',
  uid: 10123,
  profile: 'personal',
  label: '微信',
);
const _workWechat = InstalledApp(
  pkg: 'com.tencent.mm',
  uid: 1010123,
  profile: 'work',
  label: '微信',
  badgedLabel: '工作微信',
);
const _music = InstalledApp(
  pkg: 'com.example.music',
  uid: 10200,
  profile: 'personal',
  label: 'Aaa 音乐',
);
const _zoom = InstalledApp(
  pkg: 'us.zoom.videomeetings',
  uid: 10300,
  profile: 'personal',
  label: 'Zoom',
);

void main() {
  test('playing, then recent, then suggested apps, then by name', () {
    final apps = [_music, _workWechat, _zoom, _wechat];
    String names(List<InstalledApp> l) =>
        l.map((a) => '${a.label}/${a.user}').join(',');
    expect(
      names(orderApps(apps, suggested: callPackages)),
      'Zoom/0,微信/0,微信/10,Aaa 音乐/0',
    );
    expect(
      names(
        orderApps(
          apps,
          playing: {_music.uid},
          recent: [keyOf(_workWechat)],
          suggested: callPackages,
        ),
      ),
      'Aaa 音乐/0,微信/10,Zoom/0,微信/0',
    );
    // The package name matches too; a search keeps both profiles.
    expect(names(orderApps(apps, query: 'TENCENT')), '微信/0,微信/10');
    // Meeting apps only by default: 微信 is not suggested there.
    expect(suggestedApps(apps), {keyOf(_zoom)});
    expect(suggestedApps(apps, callPackages), {
      keyOf(_zoom),
      keyOf(_wechat),
      keyOf(_workWechat),
    });
  });

  test('a key survives being saved, profile included', () {
    final k = keyOf(_workWechat);
    expect(k.user, 10);
    expect(parseAppKey(appKeyText(k)), k);
    expect(parseAppKey('com.tencent.mm'), isNull);
  });

  testWidgets('the picker reports each choice; all apps keeps it', (
    tester,
  ) async {
    final chosen = ValueNotifier<Set<AppKey>>({keyOf(_zoom)});
    var all = false;
    final catalog = AppCatalog(apps: () async => [_zoom, _wechat, _workWechat]);
    await tester.pumpWidget(
      MaterialApp(
        theme: uiTheme(Brightness.light),
        home: AppPickerPage(
          title: '要翻译的 App',
          catalog: catalog,
          listenable: chosen,
          chosen: (_) => chosen.value,
          allApps: () => all,
          allAppsText: '所有 App 的通话声音',
          suggested: callPackages,
          onChoose: (apps, {required all}) async {
            chosen.value = apps;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('只听选中的 App，已选 1 个'), findsOneWidget);
    // Personal and work tabs; the personal one shows.
    expect(find.text('工作'), findsOneWidget);
    await tester.tap(find.text('微信'));
    await tester.pumpAndSettle();
    expect(chosen.value, {keyOf(_zoom), keyOf(_wechat)});
    expect(find.text('只听选中的 App，已选 2 个'), findsOneWidget);

    // Typing keeps the field focused (the keyboard stays) as the tabs go.
    await tester.tap(find.byType(TextField));
    await tester.enterText(find.byType(TextField), 'zoom');
    await tester.pumpAndSettle();
    expect(find.text('工作'), findsNothing);
    await tester.enterText(find.byType(TextField), '微信');
    await tester.pumpAndSettle();
    // Both profiles in one list: the work one says so.
    expect(find.text('工作微信'), findsOneWidget);
    await tester.enterText(find.byType(TextField), 'zoom');
    await tester.pumpAndSettle();
    expect(
      tester.widget<EditableText>(find.byType(EditableText)).focusNode.hasFocus,
      isTrue,
    );
    await tester.tap(find.text('Zoom'));
    await tester.pumpAndSettle();
    expect(chosen.value, {keyOf(_wechat)});
  });
}
