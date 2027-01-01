import 'dart:math' as math;
import 'dart:typed_data';

/// Acoustic capture profile matched automatically to the active hardware route.
enum AcousticProfile {
  /// Close-field capture (Bluetooth/wired headsets, carrier/VoIP calls):
  /// enables echo cancellation, hardware noise suppression, and tighter HPF.
  closeField,

  /// Ambient face-to-face capture (built-in phone microphone):
  /// disables aggressive hardware suppression so distant speakers remain clear.
  ambientMeeting,
}

/// Active audio pipeline chosen automatically without manual user mode buttons.
enum AudioInputSource {
  callAudio,
  headsetMic,
  phoneMic,
}

/// Resolved audio route + acoustic profile derived from live OS state.
class AutoAudioRoute {
  const AutoAudioRoute({
    required this.source,
    required this.profile,
    required this.label,
  });

  final AudioInputSource source;
  final AcousticProfile profile;
  final String label;

  /// Automatically resolves the right pipeline from live device state:
  /// 1. Active call / VoIP + Shizuku ready -> bidirectional call audio (closeField)
  /// 2. Connected headset -> headset mic (closeField)
  /// 3. Built-in phone mic -> face-to-face mic (ambientMeeting)
  static AutoAudioRoute resolve({
    required bool inActiveCall,
    required bool shizukuReady,
    required bool headsetConnected,
    String? headsetName,
    String? callAppLabel,
  }) {
    if (inActiveCall && shizukuReady) {
      final name = callAppLabel?.trim();
      return AutoAudioRoute(
        source: AudioInputSource.callAudio,
        profile: AcousticProfile.closeField,
        label: (name != null && name.isNotEmpty) ? name : '通话音频',
      );
    }
    if (headsetConnected) {
      final name = headsetName?.trim();
      return AutoAudioRoute(
        source: AudioInputSource.headsetMic,
        profile: AcousticProfile.closeField,
        label: (name != null && name.isNotEmpty) ? name : '蓝牙耳机',
      );
    }
    return const AutoAudioRoute(
      source: AudioInputSource.phoneMic,
      profile: AcousticProfile.ambientMeeting,
      label: '手机麦克风',
    );
  }
}

/// Dataset-validated rolling stationary-noise detector for 16 kHz mono PCM16.
///
/// Tracks 20 ms sub-frames across a 1.2 s rolling window (evaluated from 1.0 s).
/// Continuous human speech exhibits strong syllable modulation (p90 - p10 >= 6 dB),
/// whereas stationary loud roar (subway, airplane, rain, street wind) stays flat
/// (p10 > -32 dBFS and p90 - p10 < 5.0 dB).
class LiveNoiseMonitor {
  LiveNoiseMonitor({
    int sampleRate = 16000,
    int frameMs = 20,
    this.minFrames = 50,
    this.windowFrames = 60,
    this.triggerFloorDB = -32.0,
    this.triggerMaxDynamicRangeDB = 5.0,
  }) : _frameSamples = math.max(1, sampleRate * frameMs ~/ 1000);

  final int _frameSamples;
  final int minFrames;
  final int windowFrames;
  final double triggerFloorDB;
  final double triggerMaxDynamicRangeDB;

  double _remainderSumSq = 0;
  int _remainderCount = 0;
  final List<double> _frameDBs = [];
  bool _isNoisy = false;

  bool get isNoisy => _isNoisy;

  void reset() {
    _remainderSumSq = 0;
    _remainderCount = 0;
    _frameDBs.clear();
    _isNoisy = false;
  }

  /// Feeds one 16 kHz mono little-endian PCM16 chunk and returns `true` only on
  /// the single transition from quiet (`false`) to sustained loud noise (`true`).
  bool ingest(Uint8List pcm16) {
    if (_isNoisy) return false;
    final sampleCount = pcm16.length ~/ 2;
    if (sampleCount == 0) return false;
    final view = ByteData.sublistView(pcm16);
    var triggered = false;
    for (var i = 0; i < sampleCount; i++) {
      final v = view.getInt16(i * 2, Endian.little) / 32768.0;
      _remainderSumSq += v * v;
      _remainderCount++;
      if (_remainderCount == _frameSamples) {
        final rms = math.sqrt(_remainderSumSq / _frameSamples);
        final db = rms > 0 ? math.max(20.0 * (math.log(rms) / math.ln10), -120.0) : -120.0;
        _remainderSumSq = 0;
        _remainderCount = 0;
        if (_recordFrame(db)) triggered = true;
      }
    }
    return triggered;
  }

  bool _recordFrame(double db) {
    if (_isNoisy) return false;
    _frameDBs.add(db);
    if (_frameDBs.length > windowFrames) {
      _frameDBs.removeRange(0, _frameDBs.length - windowFrames);
    }
    if (_frameDBs.length < minFrames) return false;
    final sorted = List<double>.from(_frameDBs)..sort();
    final last = sorted.length - 1;
    final p10 = sorted[(last * 0.10).round().clamp(0, last)];
    final p90 = sorted[(last * 0.90).round().clamp(0, last)];
    final dynamicRange = math.max(0.0, p90 - p10);
    if (p10 > triggerFloorDB && dynamicRange < triggerMaxDynamicRangeDB) {
      _isNoisy = true;
      return true;
    }
    return false;
  }
}
