// Narrow interface of the injection UserService (runs as shell, uid 2000, under Shizuku).
package dev.kototalk.callaudio;

import dev.kototalk.callaudio.IVoiceListener;

interface IVoiceService {
    // Records the user's voice (VOICE_COMMUNICATION) from the microphone micMode picks (0 the call's
    // input device, following changes; 1 the phone's; 2 a headset's) and replaces the microphone of every app's VOICE_COMMUNICATION
    // recording (any profile; shell's own excepted) with the speech written to "speech", silence
    // while there is none. Status goes to listener; when listener dies, everything stops.
    // Also captures what the phone plays for calls and media (the far end, the echo reference).
    // Returns a Bundle: "mic" (read end: 100 ms blocks, each VoiceEngine.BLOCK microphone samples
    // then as many far-end samples, PCM16 mono LE at "micRate"), "speech" (write end, PCM16 mono LE
    // at "speechRate"), "listen" (write end, PCM16 mono LE at "speechRate": speech for the user
    // only, see setListen), or "error" (text) when nothing was started, also while another app
    // using this engine injects (the text names it).
    Bundle start(int micMode, IVoiceListener listener) = 1;

    // Stops recording and injecting and unregisters the audio policy. Safe when not running.
    void stop() = 2;

    // Self-monitor: plays the injected speech to the user as well, at volume (0 to 1, 0 off),
    // never from the phone's own speaker or earpiece. The status's "monitor" says what it does.
    void setMonitor(float volume) = 3;

    // Plays what the app writes to "listen" to the user at volume (0 to 1, 0 off), mixed into the
    // monitor's track under the same rules; it never reaches the meeting. The status's "monitor"
    // has "listen" too.
    void setListen(float volume) = 4;

    // As start, limited to the apps with these uids (any profile): only their VOICE_COMMUNICATION
    // recordings get our speech and only what they play is the far end. Empty: every app.
    Bundle startFor(int micMode, in int[] uids, IVoiceListener listener) = 5;

    // On (the default after start): the recordings get our speech, silence between. Off: between
    // our speech they get the user's own voice from our microphone, at least 150 ms late, so a
    // switch back on always lands before anything said after it; what the microphone heard in
    // the first 200 ms after switching off is never passed through. Nothing is rerouted either way;
    // the monitor mirrors only our speech. The status's "inject" has "on".
    void setInject(boolean on) = 6;

    // During a session, changes the apps as startFor does (empty: every app). The new rules are
    // registered and fed before the old ones are dropped, so a recording never falls back to the
    // real microphone. Returns why not, in the user's words, keeping the old apps; null when done.
    String setApps(in int[] uids) = 7;

    // Read-only probe of PSTN call audio redirection / telephony device capabilities from shell
    // (uid 2000). Does not switch audio mode, open streams, or touch calls. Returns a JSON object.
    String probePstn() = 8;

    // Immediately drops all queued speech and flushes the injection track (barge-in / takeover).
    void clearSpeech() = 9;
}
