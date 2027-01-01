# koto_voice

The voice pieces KotoTalk and 通话翻译 share: 手机本地 recognition and translation, 试音, 自己听, 语速, the microphone choice and 家里的 Mac, with their rows. Its Android side records and plays with the app's own permissions; it never uses Shizuku, so an app's own Bridge needs nothing for it.

## Add it

```yaml
dependencies:
  koto_voice:
    path: ../packages/koto_voice
```

Then run `flutter pub get --offline` and `import 'package:koto_voice/koto_voice.dart';`. The plugin registers itself on any `FlutterEngine(context)`.

It brings ML Kit translate 17.0.3 with okhttp 4.12.0, okio 3.6.0 and play-services-basement 18.9.0 held strictly; these passed the  audit. Send any change to them for review first. Its consumer rules keep ML Kit's components and drop `Log.d` and `Log.v`, which would otherwise print ML Kit's Firebase Installations tokens.

ML Kit also pulls in Google's datatransport pipeline, which uploads usage telemetry to firebaselogging.googleapis.com. There is no official opt-out, so every app that uses this package removes it in its own `AndroidManifest.xml`, inside `<application>` (with `xmlns:tools` on `<manifest>`):

```xml
<service
    android:name="com.google.android.datatransport.runtime.backends.TransportBackendDiscovery"
    tools:node="remove"/>
<service
    android:name="com.google.android.datatransport.runtime.scheduling.jobscheduling.JobInfoSchedulerService"
    tools:node="remove"/>
<receiver
    android:name="com.google.android.datatransport.runtime.scheduling.jobscheduling.AlarmManagerSchedulerBroadcastReceiver"
    tools:node="remove"/>
```

Check the release APK: `aapt2 dump xmltree --file AndroidManifest.xml` must not name datatransport (the classes stay in the dex; without the manifest entries nothing starts them), dexdump must find no `Log.d` or `Log.v` call (the consumer rules apply only when R8 runs, as it does in Flutter release builds), and the dex strings must name `dev.kototalk.voice.VoicePlugin` in GeneratedPluginRegistrant.

## Use it

```dart
final kit = ChannelVoiceKit(); // FakeVoiceKit in tests: package:koto_voice/fake.dart

// 手机本地 in place of a Soniox session; LocalCheck is the one copy of what the phone has.
SttStreamSession newStt() => LocalSession(kit, source: 'zh', target: 'ja');
final local = LocalCheck(kit)..refresh('zh', 'ja');

// 试音: refusal says why it cannot start now (no key, no consent, a session running). It is
// the only guard: the plugin records even while the app's own session runs, so return a reason
// whenever a call or meeting session is active.
final checker = SoundChecker(
  kit: kit,
  newStt: newStt,
  newTts: () => SonioxTts(apiKey: key, voice: voice, speed: speed),
  target: 'ja',
  refusal: () => session.active ? '通话翻译进行中，先停止再试音' : null,
  alreadyTarget: '听到的是英语，不用翻译。用中文说一句', // the default speaks of 日语
);

// 自己听: settings is the app's own, implementing MonitorSettings; send goes through the
// app's Bridge to VoiceEngine.setMonitor. Pass every status snapshot:
final monitor = SelfMonitor(
  settings: settings,
  send: bridge.setMonitor,
  running: () => session.running,
  into: '通话',
  targetName: '英语',
);
monitor.reset(); // when a session starts
monitor.onStatus(MonitorStatus.fromStatus(jsonDecode(statusJson)));
```

家里的 Mac speaks with the user's own cloned voice on their Mac over the tailnet, and each sentence the Mac cannot start within 3 s, or finish within 15 s, with Soniox. Your settings implement `HomeMacSettings`:

```dart
// The session's synthesis: Soniox alone unless the Mac is on, paired and has the voice.
TtsSession newTts() => homeMacTts(
  settings: settings,
  soniox: SonioxTts(apiKey: key, voice: voice, speed: speed),
  note: session.log,
  language: 'en',
);

// After the Soniox clone, the same clip to the Mac; null when not paired.
final result = await sendVoiceToMac(settings, wav);

// The rows: pair (approved on the Mac), its state, on or off, unpair.
HomeMacSection(
  settings: settings,
  hasKey: key.isNotEmpty,
  fallbackVoice: '我的声音',
  onRecord: openClone,
  device: '通话翻译',
)
```

`onRecord` opens the app's own recording, and its clip goes to `sendVoiceToMac`. The rows end with 「重新克隆一次声音会一起传过去」, written for KotoTalk's clone; an app with another recording passes its own `recordHint`, such as `'录一段声音传过去'`, and `hasKey: true` when that recording does not need Soniox.

Show the rows only once the user's Mac runs the service; until then `useMac` stays off and nothing talks to the Mac. Tests reach a fake Mac with `HomeMacApi(base:, client: HttpClient.new)` in plain tests, since `testWidgets` replaces HttpClient.

| Piece | What it is |
|---|---|
| `EngineSection`, `DownloadedSection` | 识别和翻译 with what 手机本地 still needs, and what it downloaded. |
| `SpeedCell`, `speeds` | 语速, one row for the app's voice group. |
| `SoundCheckSection` | 试音, with its states, the microphone permission and the result. |
| `selfMonitorRows` | 自己听's switch and, while on, its volume, for the running session's group. |
| `micChoices`, `micAuto`, `micPhone`, `micHeadset` | 识别用的麦克风, for `pickOption`, with VoiceEngine's codes. |
| `StepCell` | A setup step: done or not, what it found, and the one thing to do. |
| `HomeMacSection`, `HomeMacPairDialog` | 家里的 Mac's rows and its pairing dialog. |

The rows name the language spoken back with `targetName` (日语 by default); pass yours. The rows use only koto_ui's widgets and `context.colors`. Show them in each app's screenshot tour, in light and dark.
