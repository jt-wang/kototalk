import 'dart:io';

import 'package:koto_core/koto_core.dart';
import 'package:test/test.dart';

void main() {
  String resolveKotoCoreLib() {
    final env = Platform.environment['KOTOCORE_LIB_PATH'] ?? Platform.environment['KOTOCORE_LIB'];
    if (env != null && env.isNotEmpty) return env;
    for (final candidate in const [
      '../../build/kotocore/libkotocore.dylib',
      '../../../kotocore/build/native/macos/libkotocore.dylib',
    ]) {
      if (File(candidate).existsSync()) return candidate;
    }
    return '../../build/kotocore/libkotocore.dylib';
  }

  test('Native Dart -> Go C-ABI round-trip across L1, L2, and L3 profiles', () {
    final libPath = resolveKotoCoreLib();
    if (!File(libPath).existsSync()) {
      markTestSkipped('Native libkotocore.dylib not present at $libPath');
      return;
    }

    final client = NativeKotoCoreClient.tryOpen(libraryPath: libPath);
    expect(client, isNotNull);
    final koto = client!;
    koto.reset();

    // 1. ABI check
    final info = koto.abiInfo();
    expect(info['abi'], 'kotocore/1');
    expect(info['backend'], 'go');

    // 2. L1 Context profile (L1 Context mode): hides L2/L3 tools & blocks policy actions
    koto.setProfile(KotoProfile.l1Context);
    final l1List = koto.handleMcpRpc({
      'jsonrpc': '2.0',
      'id': 1,
      'method': 'tools/list',
    });
    final l1Tools =
        (((l1List['rpc'] as Map)['result'] as Map)['tools'] as List)
            .map((t) => (t as Map)['name'] as String)
            .toSet();
    expect(l1Tools, containsAll(['koto_list_sessions', 'koto_resolve_scope', 'koto_put_artifact']));
    expect(l1Tools, isNot(contains('koto_snapshot')));
    expect(l1Tools, isNot(contains('koto_propose_action')));

    final s1 = koto.createSession(id: 'rec-1', title: 'Client Sync', tags: ['#客户', '产品']);
    final s2 = koto.createSession(id: 'rec-2', title: 'Sprint Plan', tags: ['产品', '周会']);
    expect((s1['session'] as Map)['id'], 'rec-1');
    expect((s2['session'] as Map)['id'], 'rec-2');

    expect(koto.normalizeTags([' #周会 ', '周会', '客户']), ['周会', '客户']);
    expect(koto.resolveScope({'tags': ['产品']}), containsAll(['rec-1', 'rec-2']));

    koto.upsertSegment(
      sessionId: 'rec-1',
      id: 'seg-1',
      speaker: 'them',
      startMs: 1000,
      endMs: 3000,
      text: 'Budget confirmed at 500k',
    );
    final art = koto.putArtifact(
      sessionIds: ['rec-1', 'rec-2'],
      kind: 'weekly_digest',
      body: 'Budget locked at 500k.',
      refs: [
        {'session_id': 'rec-1', 'segment_id': 'seg-1', 'label': 'Budget'},
      ],
    );
    expect((art['artifact'] as Map)['id'], isNotEmpty);

    expect(
      () => koto.proposeAction(sessionId: 'rec-1', kind: 'speak'),
      throwsA(isA<KotoCoreException>().having((e) => e.code, 'code', 'capability_unsupported')),
    );

    // 3. L3 Co-Agency profile (KotoTalk mode): full takeover, private steer, approval gate
    koto.setProfile(KotoProfile.l3CoAgency);
    koto.createSession(id: 'call-1', title: 'Restaurant Booking', controlMode: 'agent_auto');
    final proposed = koto.proposeAction(
      sessionId: 'call-1',
      kind: 'speak',
      needsApproval: true,
      payload: {'text': 'Confirming credit card'},
    );
    expect((proposed['action'] as Map)['status'], 'pending_approval');

    final steer = koto.steer('call-1', '不要提供信用卡号');
    expect(steer['interrupted'], isTrue);

    // Private steer note must never leak into public session.get
    final pub = koto.getSession('call-1', includePrivate: false);
    expect(pub.toString(), isNot(contains('信用卡号')));

    // Human takeover emits interrupt
    final mode = koto.setControlMode('call-1', 'human_direct');
    expect(mode['interrupted'], isTrue);
  });
}
