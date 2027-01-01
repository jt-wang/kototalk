import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_voice/koto_voice.dart';

class _Settings implements HomeMacSettings {
  @override
  String macToken = 'token', macVoiceId = '';
  @override
  bool useMac = false;
  @override
  Future<void> setMacToken(String v) async => macToken = v;
  @override
  Future<void> setMacVoice(String v) async => macVoiceId = v;
  @override
  Future<void> setUseMac(bool v) async => useMac = v;
}

Future<void> _pump(WidgetTester tester, {String? recordHint}) async {
  var recorded = 0;
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: ListView(
          children: [
            recordHint == null
                ? HomeMacSection(
                    settings: _Settings(),
                    hasKey: true,
                    fallbackVoice: '我的声音',
                    onRecord: () => recorded++,
                    device: 'KotoTalk',
                  )
                : HomeMacSection(
                    settings: _Settings(),
                    hasKey: true,
                    fallbackVoice: '我的声音',
                    onRecord: () => recorded++,
                    device: '通话翻译',
                    recordHint: recordHint,
                  ),
          ],
        ),
      ),
    ),
  );
  await tester.tap(find.text('录音'));
  expect(recorded, 1);
}

void main() {
  testWidgets('paired without a voice: the clone wording by default', (
    tester,
  ) async {
    await _pump(tester);
    expect(find.text('已配对。Mac 还没有你的声音，重新克隆一次声音会一起传过去'), findsOneWidget);
  });

  testWidgets('an app with its own recording names it', (tester) async {
    await _pump(tester, recordHint: '录一段声音传过去');
    expect(find.text('已配对。Mac 还没有你的声音，录一段声音传过去'), findsOneWidget);
    expect(find.textContaining('克隆'), findsNothing);
  });
}
