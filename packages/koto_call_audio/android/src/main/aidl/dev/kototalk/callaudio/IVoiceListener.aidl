// The app's callback for the injection UserService. Its binder is also the liveness token: when
// the app dies, the service stops injecting and gives the microphone back.
package dev.kototalk.callaudio;

oneway interface IVoiceListener {
    // JSON snapshot (VoiceEngine.statusJson): sent on every recording change and once a second.
    void onStatus(String json);
}
