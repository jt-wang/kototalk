import 'dart:math' as math;
import 'dart:typed_data';

import 'package:koto_call/audio_route.dart';
import 'package:test/test.dart';

Uint8List _pcmFromSamples(List<double> samples) {
  final bd = ByteData(samples.length * 2);
  for (var i = 0; i < samples.length; i++) {
    final s = (samples[i].clamp(-1.0, 1.0) * 32767.0).round();
    bd.setInt16(i * 2, s, Endian.little);
  }
  return bd.buffer.asUint8List();
}

void main() {
  group('AutoAudioRoute resolver (zero manual mode switching)', () {
    test('prefers Shizuku call audio when an active call is detected', () {
      final route = AutoAudioRoute.resolve(
        inActiveCall: true,
        shizukuReady: true,
        headsetConnected: true,
        headsetName: 'AirPods Pro',
        callAppLabel: '微信语音',
      );
      expect(route.source, AudioInputSource.callAudio);
      expect(route.profile, AcousticProfile.closeField);
      expect(route.label, '微信语音');
    });

    test('falls back to headset mic when active call is present without Shizuku', () {
      final route = AutoAudioRoute.resolve(
        inActiveCall: true,
        shizukuReady: false,
        headsetConnected: true,
        headsetName: 'AirPods Pro',
      );
      expect(route.source, AudioInputSource.headsetMic);
      expect(route.profile, AcousticProfile.closeField);
      expect(route.label, 'AirPods Pro');
    });

    test('uses ambientMeeting profile for built-in phone microphone', () {
      final route = AutoAudioRoute.resolve(
        inActiveCall: false,
        shizukuReady: false,
        headsetConnected: false,
      );
      expect(route.source, AudioInputSource.phoneMic);
      expect(route.profile, AcousticProfile.ambientMeeting);
      expect(route.label, '手机麦克风');
    });
  });

  group('LiveNoiseMonitor (stationary loud roar detector)', () {
    test('triggers once on loud flat noise >= 1.0s and stays silent on clean speech', () {
      final monitor = LiveNoiseMonitor();
      final rng = math.Random(7);
      // Clean speech-like syllable modulation: alternating 160ms silence and 160ms loud tone.
      final speech = <double>[];
      for (var i = 0; i < 16000 * 2; i++) {
        final on = (i ~/ 2560) % 2 == 1;
        speech.add(on ? 0.35 * math.sin(2 * math.pi * 400 * i / 16000) : 0.001);
      }
      expect(monitor.ingest(_pcmFromSamples(speech)), isFalse);
      expect(monitor.isNoisy, isFalse);

      // Pure stationary roar at ~ -24 dBFS for 1.5s.
      monitor.reset();
      final roar = List<double>.generate(
        16000 * 2,
        (_) => (rng.nextDouble() * 2 - 1) * 0.11,
      );
      // Feed in 100ms chunks: first trigger must fire exactly once.
      var triggers = 0;
      const chunkSamples = 1600;
      for (var off = 0; off + chunkSamples <= roar.length; off += chunkSamples) {
        if (monitor.ingest(_pcmFromSamples(roar.sublist(off, off + chunkSamples)))) {
          triggers++;
        }
      }
      expect(triggers, 1);
      expect(monitor.isNoisy, isTrue);
    });
  });
}
