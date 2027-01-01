# koto_call_audio

Android engine shared by KotoTalk (`voice`) and 通话翻译 (`kototalk`). A Shizuku
UserService runs it as shell (uid 2000): it records the user's microphone, captures what the phone
plays for calls and media, replaces the microphone of every app's VOICE_COMMUNICATION recording
with the app's speech, and plays private audio to the user's headset. See `VoiceEngine.java`.

Each app keeps its own Bridge and talks to the engine through `ShizukuClient` and `IVoiceService`.
The plugin's manifest adds the Shizuku provider (`${applicationId}.shizuku`), the Shizuku API
permission and the package query. The hidden AudioPolicy classes are compile-only stubs
(`android/hiddenapi`), never packaged.

Shizuku-derived files: see `LICENSE-Shizuku-API.txt`.
