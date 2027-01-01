import 'dart:io';

import 'package:kototalk/call.dart';
import 'package:kototalk/llm.dart';
import 'package:kototalk/record.dart';
import 'package:kototalk/settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:koto_core/koto_core.dart';
import 'package:koto_voice/fake.dart';

import 'fakes.dart';

void main() {
  String resolveKotoCoreLib() {
    final env = Platform.environment['KOTOCORE_LIB_PATH'] ?? Platform.environment['KOTOCORE_LIB'];
    if (env != null && env.isNotEmpty) return env;
    for (final candidate in const [
      'build/kotocore/libkotocore.dylib',
      '../kotocore/build/native/macos/libkotocore.dylib',
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
    return 'build/kotocore/libkotocore.dylib';
  }

  test(
    'KotoTalk Call runs end-to-end against real native Go KotoCore L3 policy engine',
    () async {
      final libPath = Platform.environment['KOTOCORE_LIB_PATH'] ?? resolveKotoCoreLib();
      if (!File(libPath).existsSync()) {
        markTestSkipped('Native libkotocore.dylib not present at $libPath');
        return;
      }

      final koto = NativeKotoCoreClient.tryOpen(libraryPath: libPath)!;
      koto.reset();
      koto.setProfile(KotoProfile.l3CoAgency);
      KotoCoreRuntime.overrideNative(koto);
      addTearDown(() => KotoCoreRuntime.overrideNative(null));

      final dir = await Directory.systemTemp.createTemp('kototalk-koto-l3-');
      addTearDown(() => dir.delete(recursive: true));

      final engine = FakeEngine();
      final settings = CallSettings(MemoryStorage())
        ..sonioxKey = 'sk-test'
        ..consent = true
        ..llmKey = 'llm-test'
        ..allApps = true;
      settings.llmConsent = settings.llmConsentId;

      final llm = FakeLlm([
        const LlmReply(
          '',
          [
            (
              id: 's1',
              name: 'suggest_reply',
              args: {'say': '7:30 PM works great.', 'gloss': '7点半没问题。'},
            ),
          ],
          100,
          20,
        ),
      ]);

      final call = Call(
        engine: engine,
        settings: settings,
        apps: fakeApps(),
        kit: FakeVoiceKit(),
        store: CallStore(Directory('${dir.path}/calls')),
        newStt: (_, _, ctx) => FakeStt(ctx),
        newTts: (_, _, _, {speed = 1.0}) => FakeTts(),
        newLlm: (_) => llm,
        log: (_) {},
      );

      final err = await call.start(
        topic: 'Book dinner for 2 at 7pm',
        initialControlMode: CallControlMode.agentAuto,
      );
      expect(err, isNull);
      final sid = call.kotoSessionId;
      expect(sid, isNotNull);

      // Verify real Go KotoCore created the session in agent_auto mode.
      final created = koto.getSession(sid!, includePrivate: false);
      expect((created['session'] as Map)['control_mode'], 'agent_auto');

      // Private human steering is recorded in Go KotoCore, triggers barge-in,
      // and NEVER leaks into public session.get or MCP reads.
      await call.ask('秘密指令：绝对不要提供信用卡号');
      final publicRead = koto.getSession(sid, includePrivate: false);
      expect(publicRead.toString(), isNot(contains('信用卡号')));
      final privateRead = koto.getSession(sid, includePrivate: true);
      expect(privateRead.toString(), contains('信用卡号'));

      // Human takeover updates KotoCore's control_mode to human_direct.
      call.setControlMode(CallControlMode.humanDirect);
      final afterTakeover = koto.getSession(sid, includePrivate: false);
      expect((afterTakeover['session'] as Map)['control_mode'], 'human_direct');

      // Stopping the call closes the KotoCore session cleanly.
      await call.stop();
      expect(call.kotoSessionId, isNull);
      final ended = koto.getSession(sid, includePrivate: false);
      expect(((ended['session'] as Map)['ended_at_ms'] as int), greaterThan(0));
    },
  );
}
