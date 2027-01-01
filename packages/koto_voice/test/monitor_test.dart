import 'package:flutter_test/flutter_test.dart';
import 'package:koto_voice/koto_voice.dart';

class _Settings implements MonitorSettings {
  @override
  bool monitor = false;
  @override
  double monitorVolume = 0.3;
  @override
  Future<void> setMonitor(bool value) async => monitor = value;
  @override
  Future<void> setMonitorVolume(double value) async => monitorVolume = value;
}

void main() {
  late _Settings settings;
  late List<double> sent;
  late List<String> log;
  late bool running;
  late DateTime t;
  late SelfMonitor m;

  setUp(() {
    settings = _Settings();
    sent = [];
    log = [];
    running = true;
    t = DateTime(2026);
    m = SelfMonitor(
      settings: settings,
      send: (v) async => sent.add(v),
      running: () => running,
      log: log.add,
      now: () => t,
    );
  });

  /// A status snapshot; it has seen every call so far unless [requests] says otherwise.
  void status(
    String comm, {
    String product = '',
    Map<String, Object?> monitor = const {},
  }) => m.onStatus(
    MonitorStatus.fromStatus({
      'mic': {'comm': comm, 'commProduct': product},
      'monitor': {'requests': sent.length, ...monitor},
    }),
  );

  test('only on a headset, and off once the call leaves it', () async {
    expect(m.available, isFalse, reason: 'no status yet');
    expect(m.note, '开始后，连着耳机时可以打开');

    status('usb_device', product: 'Jabra SPEAK 510');
    expect(
      m.available,
      isTrue,
      reason: 'a USB speakerphone counts as a headset',
    );
    expect(sent, isEmpty, reason: 'off by default');
    expect(m.note, '在这个设备里听到送进会议的日语，不进会议，不影响识别');

    await m.setOn(true);
    expect(sent, [0.3], reason: 'quiet by default');
    await m.setVolume(0.6);
    expect(sent, [0.3, 0.6]);
    status('usb_device', monitor: {'on': true, 'routed': 'usb_device'});
    expect(sent, [0.3, 0.6], reason: 'snapshots while it plays send nothing');
    expect(m.note, '正在播放：USB 耳机，和送进会议的声音同时播放');

    status('builtin_speaker');
    expect(settings.monitor, isFalse);
    expect(sent.last, 0);
    expect(m.available, isFalse);
    expect(m.note, '只在耳机上可用，现在是外放（手机扬声器）');
    expect(log.where((l) => l.contains('自己听已自动关闭')), hasLength(1));
    await m.setOn(true);
    expect(settings.monitor, isFalse, reason: 'cannot turn on in open air');

    status('none');
    expect(m.note, '只在耳机上可用，还没认出现在的输出设备');
    status('wired_headset');
    expect(sent, [0.3, 0.6, 0], reason: 'back on a headset, still off');

    running = false;
    expect(m.available, isFalse, reason: 'the session ended');
  });

  test(
    'a stop by the Android side counts only once it saw the last call',
    () async {
      status('wired_headset');
      await m.setOn(true);
      // Taken before the Android side got the call: the old reason is ignored.
      status(
        'wired_headset',
        monitor: {'on': false, 'off': '声音被系统送到手机扬声器', 'requests': 0},
      );
      expect(settings.monitor, isTrue);
      expect(m.note, '正在打开…');
      status('wired_headset', monitor: {'on': false, 'off': '声音被系统送到手机扬声器'});
      expect(settings.monitor, isFalse);
      expect(sent.last, 0);
      expect(m.note, '已自动关闭：声音被系统送到手机扬声器');
    },
  );

  test('a call the Android side never gets turns it off after 3 s', () async {
    void neverGot() => status(
      'wired_headset',
      monitor: {'requests': 0, 'on': false, 'off': '声音被系统送到手机扬声器'},
    );
    neverGot();
    await m.setOn(true);
    t = t.add(const Duration(milliseconds: 2900));
    neverGot();
    expect(settings.monitor, isTrue, reason: 'may still be on its way');
    expect(m.note, '正在打开…');
    t = t.add(const Duration(milliseconds: 200));
    neverGot();
    expect(settings.monitor, isFalse);
    expect(sent.last, 0);
    expect(m.note, '已自动关闭：没有打开成功，可以再试一次', reason: 'its own reason');
    await m.setOn(true);
    expect(m.note, '正在打开…');
  });

  test('reset forgets the last session', () async {
    status('wired_headset');
    await m.setOn(true);
    m.reset();
    expect(m.status, isNull);
    status(
      'wired_headset',
      monitor: {'requests': 0, 'on': true, 'routed': 'wired_headset'},
    );
    expect(sent, [0.3, 0.3], reason: 'the new session gets the volume again');
  });
}
