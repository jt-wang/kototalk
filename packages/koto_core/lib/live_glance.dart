/// Cross-platform live session snapshot rendered by native lock-screen and
/// ambient surfaces (iOS Live Activities / Dynamic Island, Android lock-screen
/// ongoing notification & optional read-only lock-screen companion).
enum LiveGlancePrivacy { public, redacted }

enum LiveGlanceStatus { listening, assisting, paused }

class LiveGlanceSnapshot {
  const LiveGlanceSnapshot({
    this.status = LiveGlanceStatus.listening,
    this.title = 'KotoTalk',
    this.elapsedSec = 0,
    this.latestTranscript = '',
    this.summaryBullets = const [],
    this.activeHint = '',
    this.privacy = LiveGlancePrivacy.public,
  });

  final LiveGlanceStatus status;
  final String title;
  final int elapsedSec;
  final String latestTranscript;
  final List<String> summaryBullets;
  final String activeHint;
  final LiveGlancePrivacy privacy;

  String get formattedElapsed {
    final s = elapsedSec < 0 ? 0 : elapsedSec;
    final h = s ~/ 3600;
    final m = (s % 3600) ~/ 60;
    final sec = s % 60;
    String two(int n) => n.toString().padLeft(2, '0');
    return h > 0 ? '$h:${two(m)}:${two(sec)}' : '${two(m)}:${two(sec)}';
  }

  String get statusLabel => switch (status) {
    LiveGlanceStatus.listening => '正在记录',
    LiveGlanceStatus.assisting => '会中协助中',
    LiveGlanceStatus.paused => '已暂停',
  };

  /// Returns a safe snapshot with sensitive speech/summary text stripped when
  /// [privacy] is [LiveGlancePrivacy.redacted].
  LiveGlanceSnapshot redactedForLockScreen() {
    if (privacy == LiveGlancePrivacy.public) return this;
    return LiveGlanceSnapshot(
      status: status,
      title: title,
      elapsedSec: elapsedSec,
      privacy: privacy,
    );
  }

  /// Clean, concise plain-text lines suitable for Android `InboxStyle` and
  /// compact lock-screen views (no decorative dots or middots).
  List<String> lockScreenLines({int maxLines = 4}) {
    final safe = redactedForLockScreen();
    final out = <String>[];
    void addLine(String raw) {
      final clean = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (clean.isEmpty || out.length >= maxLines) return;
      out.add(clean);
    }

    if (safe.privacy == LiveGlancePrivacy.redacted) {
      addLine('$statusLabel，解锁后查看内容');
      return out;
    }
    if (safe.activeHint.trim().isNotEmpty) {
      addLine('提示：${safe.activeHint}');
    }
    if (safe.latestTranscript.trim().isNotEmpty) {
      addLine(safe.latestTranscript);
    }
    for (final b in safe.summaryBullets) {
      addLine('要点：$b');
    }
    if (out.isEmpty) {
      addLine(statusLabel);
    }
    return out;
  }

  Map<String, Object?> toJson() => {
    'status': status.name,
    'title': title,
    'elapsedSec': elapsedSec,
    'latestTranscript': latestTranscript,
    'summaryBullets': summaryBullets,
    'activeHint': activeHint,
    'privacy': privacy.name,
  };

  factory LiveGlanceSnapshot.fromJson(Map<Object?, Object?> json) {
    final statusName = '${json['status'] ?? ''}';
    final privacyName = '${json['privacy'] ?? ''}';
    final rawBullets = json['summaryBullets'];
    return LiveGlanceSnapshot(
      status: LiveGlanceStatus.values.firstWhere(
        (v) => v.name == statusName,
        orElse: () => LiveGlanceStatus.listening,
      ),
      title: '${json['title'] ?? 'KotoTalk'}',
      elapsedSec: (json['elapsedSec'] as num?)?.toInt() ?? 0,
      latestTranscript: '${json['latestTranscript'] ?? ''}',
      summaryBullets: rawBullets is List
          ? [for (final item in rawBullets) '$item']
          : const [],
      activeHint: '${json['activeHint'] ?? ''}',
      privacy: LiveGlancePrivacy.values.firstWhere(
        (v) => v.name == privacyName,
        orElse: () => LiveGlancePrivacy.public,
      ),
    );
  }
}
