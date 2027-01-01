/// A [VoiceKit] for tests: records what is asked, and lets the test push the
/// Android side's events. Not exported by koto_voice.dart; import
/// `package:koto_voice/fake.dart` from tests only.
library;

import 'dart:async';
import 'dart:typed_data';

import 'src/kit.dart';

class FakeVoiceKit implements VoiceKit {
  final _events = StreamController<Map<Object?, Object?>>.broadcast();
  @override
  Stream<Map<Object?, Object?>> get events => _events.stream;
  void emit(Map<Object?, Object?> e) => _events.add(e);

  /// Every call, by method name, in order.
  final calls = <String>[];

  // 试音.
  String? checkRefusal;
  bool checkRecording = false;
  CheckPlayed checkResult = const CheckPlayed(
    played: true,
    device: 'wired_headset',
  );
  final checkPlayed = <Uint8List>[];

  /// Completes checkPlay when set; otherwise it returns at once.
  Completer<void>? checkPlaying;

  /// Holds checkRecord until completed, when set.
  Completer<void>? checkRecordGate;

  @override
  Future<String?> checkRecord() async {
    calls.add('checkRecord');
    await checkRecordGate?.future;
    if (checkRefusal == null) checkRecording = true;
    return checkRefusal;
  }

  @override
  Future<void> checkStop() async {
    calls.add('checkStop');
    if (!checkRecording) return;
    checkRecording = false;
    emit({'event': 'check', 'state': 'recorded'});
  }

  /// 100 ms of microphone audio while 试音 records.
  void checkAudio(Uint8List pcm) =>
      emit({'event': 'check', 'state': 'audio', 'pcm': pcm});

  /// The Android side stopped recording itself.
  void checkError(String message) {
    checkRecording = false;
    emit({'event': 'check', 'state': 'error', 'message': message});
  }

  @override
  Future<CheckPlayed> checkPlay(Uint8List pcm, int rate) async {
    calls.add('checkPlay');
    if (checkResult.played) checkPlayed.add(pcm);
    await checkPlaying?.future;
    return checkResult;
  }

  @override
  Future<void> checkPlayStop() async {
    calls.add('checkPlayStop');
    checkPlaying?.complete();
  }

  // 手机本地.
  Map<Object?, Object?> localState = const {
    'system': 'installed',
    'translation': {
      'downloaded': ['en', 'ja', 'zh'],
    },
  };
  String? localRefusal;
  final localSessions = <String>[];
  final localAudio = <String, BytesBuilder>{};
  final localDownloads = <({String what, String source})>[];
  final localDeleted = <String>[];

  @override
  Future<Map<Object?, Object?>> localStatus(String source) async => localState;
  @override
  Future<void> localDownload(String what, String source, String target) async =>
      localDownloads.add((what: what, source: source));
  @override
  Future<String?> localDeleteModel(String language) async {
    localDeleted.add(language);
    return null;
  }

  @override
  Future<String?> localOpenSpeechSettings() async => 'voice_input';
  @override
  Future<String?> localStart(
    String session,
    String source,
    String target,
  ) async {
    if (localRefusal == null) localSessions.add(session);
    return localRefusal;
  }

  @override
  Future<void> localPcm(String session, Uint8List pcm) async =>
      (localAudio[session] ??= BytesBuilder()).add(pcm);
  @override
  Future<void> localFinish(String session) async => calls.add('localFinish');
  @override
  Future<void> localCancel(String session) async {
    calls.add('localCancel');
    localSessions.remove(session);
  }

  /// A `local` event from LocalEngine.kt for [session].
  void local(String session, Map<String, Object?> e) =>
      emit({'event': 'local', 'session': session, ...e});
}
