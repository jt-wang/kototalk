import 'package:koto_core/koto_core.dart';
import 'package:test/test.dart';

void main() {
  test('LiveGlanceSnapshot serializes and formats elapsed time cleanly', () {
    const snap = LiveGlanceSnapshot(
      status: LiveGlanceStatus.assisting,
      title: '内测排期评审',
      elapsedSec: 125,
      latestTranscript: '下周二先发内测，把导出功能一起带上。',
      summaryBullets: ['确认测试时间', '更新 Linear 排期'],
      activeHint: '导出功能下周四才就绪',
    );
    final decoded = LiveGlanceSnapshot.fromJson(snap.toJson());
    expect(decoded.status, LiveGlanceStatus.assisting);
    expect(decoded.title, '内测排期评审');
    expect(decoded.formattedElapsed, '02:05');
    expect(decoded.summaryBullets, ['确认测试时间', '更新 Linear 排期']);
    final lines = decoded.lockScreenLines(maxLines: 3);
    expect(lines.length, 3);
    expect(lines[0], '提示：导出功能下周四才就绪');
    expect(lines[1], '下周二先发内测，把导出功能一起带上。');
    expect(lines[2], '要点：确认测试时间');
  });

  test('LiveGlanceSnapshot redacts sensitive content on lock screen', () {
    const snap = LiveGlanceSnapshot(
      status: LiveGlanceStatus.listening,
      title: '客户演示',
      elapsedSec: 3661,
      latestTranscript: '秘密数字 12345',
      summaryBullets: ['敏感结论'],
      activeHint: '敏感提示',
      privacy: LiveGlancePrivacy.redacted,
    );
    final redacted = snap.redactedForLockScreen();
    expect(redacted.latestTranscript, isEmpty);
    expect(redacted.summaryBullets, isEmpty);
    expect(redacted.activeHint, isEmpty);
    expect(redacted.formattedElapsed, '1:01:01');
    expect(snap.lockScreenLines(), ['正在记录，解锁后查看内容']);
  });
}
