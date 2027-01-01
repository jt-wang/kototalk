package dev.kototalk.callaudio;

import android.content.AttributionSource;
import android.content.Context;
import android.content.ContextWrapper;
import android.content.pm.PackageManager;
import android.media.AudioAttributes;
import android.media.AudioDeviceCallback;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioRecord;
import android.media.AudioRecordingConfiguration;
import android.media.AudioRouting;
import android.media.AudioTrack;
import android.media.MediaRecorder;
import android.media.audiofx.AcousticEchoCanceler;
import android.media.audiofx.NoiseSuppressor;
import android.media.audiopolicy.AudioMix;
import android.media.audiopolicy.AudioMixingRule;
import android.media.audiopolicy.AudioPolicy;
import android.os.Bundle;
import android.os.Handler;
import android.os.HandlerThread;
import android.os.IBinder;
import android.os.ParcelFileDescriptor;
import android.os.Process;
import android.os.SystemClock;
import android.system.ErrnoException;
import android.system.Os;
import android.system.OsConstants;
import android.system.StructPollfd;

import org.json.JSONArray;
import org.json.JSONObject;

import java.io.FileInputStream;
import java.nio.ByteBuffer;
import java.nio.channels.FileChannel;
import java.nio.channels.FileLock;
import java.nio.charset.StandardCharsets;
import java.util.concurrent.atomic.AtomicBoolean;
import java.nio.file.Paths;
import java.nio.file.StandardOpenOption;
import java.io.FileOutputStream;
import java.io.IOException;
import java.lang.reflect.Method;
import java.util.List;

/**
 * Runs in the Shizuku UserService process as shell (uid 2000).
 *
 * Injection: a hidden AudioPolicy mix in the injector role (MIX_TYPE_RECORDERS) that matches the
 * capture preset VOICE_COMMUNICATION of any uid in any profile, except shell's own (RULE_EXCLUDE_UID
 * 2000, so our microphone recording stays on the real microphone), with ROUTE_FLAG_LOOP_BACK. An
 * AudioTrack with USAGE_VIRTUAL_SOURCE and the mix's addr tag plays into it. While that track plays,
 * every matching recording is routed to the mix's remote-submix input instead of the microphone,
 * also recordings already open (AOSP main AudioPolicyMix.cpp isCriterionMatched / areMixCriteriaMatched,
 * getDeviceAndMixForInputSource; AudioPolicyManager::startOutput makes IN_REMOTE_SUBMIX available).
 * The track always plays: the app's speech when there is some, silence otherwise, so the meeting
 * never hears the user's own voice while this runs. Unregistering the policy gives the microphone back.
 *
 * Microphone: an AudioRecord (VOICE_COMMUNICATION for echo cancellation, 16 kHz mono) attributed to
 * com.android.shell, streamed to the app through a pipe for recognition. It follows the call's input:
 * setPreferredDevice to the input side of AudioManager#getCommunicationDevice (a Bluetooth or wired
 * headset's microphone), the built-in microphone otherwise, re-picked on every device or
 * communication-device change. It is not privacy sensitive: AudioPolicyService::updateUidStates_l
 * favors the call owner among privacy-sensitive captures, so a sensitive one would always lose to
 * the meeting app; a non-sensitive one is allowed next to it only when the client can bypass the
 * concurrent capture policy (CAPTURE_AUDIO_OUTPUT, or BYPASS_CONCURRENT_RECORD_AUDIO_RESTRICTION
 * when that permission exists; AudioPolicyInterfaceImpl.cpp getInputForAttr). The status reports
 * which applies, and mic.silenced says what the system actually did.
 *
 * Far end: what the phone plays for calls and media (USAGE_VOICE_COMMUNICATION or USAGE_MEDIA, any
 * app), captured with a second hidden AudioPolicy, a players mix with ROUTE_FLAG_LOOP_BACK_RENDER so
 * the phone still plays it (the capture of meeting_captions' CaptureEngine, all-apps mode). It is the
 * echo reference: the app drops the microphone while the far end speaks, so the other side's voice
 * coming back from the speaker is never recognized and translated. Each 100 ms microphone block goes
 * into the pipe followed by the far-end samples captured meanwhile (zeros when the capture failed).
 *
 * Self-monitor (off unless the app asks, setMonitor): the same 20 ms frames the injection track gets,
 * written to a second track right after it, so the user hears what the meeting hears when it
 * hears it. USAGE_ASSISTANCE_ACCESSIBILITY, the usage TalkBack speaks with during calls:
 * - in a call it goes where the call plays (Engine.cpp getProductStrategyForAttributes maps
 *   accessibility to STRATEGY_PHONE while isInCall, so Bluetooth SCO next to the far end);
 * - the call's audio focus does not mute it (MediaFocusControl USAGES_TO_MUTE_IN_RING_OR_CALL is
 *   MEDIA and GAME); its volume is capped at the call volume + 3 dB (AudioPolicyManager
 *   computeVolume, IN_CALL_EARPIECE_HEADROOM_DB);
 * - no capture sees it: loopback-render mixes (our far end, meeting_captions' CaptureEngine,
 *   MediaProjection) match only UNKNOWN, MEDIA, GAME and VOICE_COMMUNICATION and never a player
 *   with AUDIO_FLAG_NO_SYSTEM_CAPTURE, which ALLOW_CAPTURE_BY_NONE sets (AudioPolicyMix.cpp
 *   mixMatch), and the injector mix matches recordings, not players. So it never reaches the
 *   meeting, the echo gate or recognition through the system.
 * Not USAGE_VOICE_COMMUNICATION: a second PCM call-stream player is forced onto the direct VoIP
 * output (AudioPolicyManager::getOutputForDevices, VOIP_RX | DIRECT) the meeting app plays on.
 * It never plays from the phone's own speaker or earpiece (the room and the microphone would hear
 * it): it stops itself when the call moves there or the system routes it there.
 *
 * Listen (off unless the app asks, setListen): other speech for the user only, such as the far end
 * translated, from a second pipe. Each 20 ms frame of it is added to the monitor's frame (the
 * injected speech at the monitor volume) and clipped, on the same track and the same rules: never
 * the phone's own speaker or earpiece. It never reaches the injection.
 *
 * One app at a time: two injector mixes on the same recordings would route them unpredictably, so
 * start() takes a lock file every app using this engine shares (HOLDER, shell owns /data/local/tmp)
 * and refuses, naming the holder, while another session holds it. The lock goes with the process.
 *
 * Everything stops, and the policy is unregistered, when the app's listener binder dies, when the
 * Shizuku UserService is destroyed, or on stop(). If this process dies, AudioService drops the
 * policy with its binder.
 */
public final class VoiceEngine {
    public static final int MIC_RATE = 16000;
    public static final int SPEECH_RATE = 48000;
    private static final int FRAME = SPEECH_RATE / 50; // 20 ms
    private static final int FRAME_BYTES = FRAME * 2;
    /** A partial frame left this long is the end of an utterance: play it padded with silence. */
    private static final long TAIL_MS = 30;
    /** Pass-through (setInject false): how late the user's voice goes into the call, at least. */
    static final long PASS_DELAY_MS = 150;
    /** And at most, before the oldest is dropped. */
    static final long PASS_MAX_MS = 500;
    /**
     * Blocks arriving this soon after setInject(false) are not passed through: a 100 ms block (plus
     * capture latency) holds sound from before the switch, the end of what the user told us
     * privately.
     */
    static final long PASS_SKIP_MS = 200;
    /**
     * A failing track or microphone ends the session after this long. A dead injection track means
     * the meeting app is back on the real microphone, so the user's voice would reach the meeting.
     */
    private static final long INJECT_FAIL_MS = 200, MIC_FAIL_MS = 1000;
    /**
     * The self-monitor keeps 40 to 80 ms queued. Its output and the injection run on different
     * clocks; the difference is taken out of silence (a silent frame skipped or doubled), never
     * out of speech. Its buffer (400 ms) leaves room for long speech while the clocks drift.
     */
    private static final int MONITOR_LOW = 2 * FRAME, MONITOR_HIGH = 4 * FRAME, MONITOR_BUFFER = 20 * FRAME_BYTES;
    /** Speech waiting to be played is capped at two minutes; more is dropped (reported). */
    private static final int MAX_BUFFER = SPEECH_RATE * 2 * 120;
    /** Speech for the user only (setListen): one minute waiting at most. */
    private static final int MAX_LISTEN = SPEECH_RATE * 2 * 60;
    /** Held by the session that injects; the file names its app. */
    private static final String HOLDER = "/data/local/tmp/dev.kototalk.callaudio.inject.lock";
    private static final int SHELL_UID = 2000;
    /** AudioAttributes.USAGE_VIRTUAL_SOURCE (@SystemApi, value 15). */
    private static final int USAGE_VIRTUAL_SOURCE = 15;
    /** AudioManager.MODE_CALL_REDIRECT (@SystemApi, value 5). */
    private static final int MODE_CALL_REDIRECT = 5;
    /** Which microphone recognition records: the call's input device, or a fixed choice. */
    public static final int MIC_AUTO = 0, MIC_PHONE = 1, MIC_HEADSET = 2;
    /** 100 ms of microphone, the unit of the pipe: this many mic samples, then as many far-end ones. */
    public static final int BLOCK = MIC_RATE / 10;
    /** Call and media playback: meeting apps play the other side as one of these. */
    private static final int[] FAR_USAGES = {AudioAttributes.USAGE_VOICE_COMMUNICATION, AudioAttributes.USAGE_MEDIA};
    /** MediaRecorder.AudioSource.REMOTE_SUBMIX (hidden): the capture preset a mix sink uses. */
    private static final int REMOTE_SUBMIX = 8;
    private static final String BYPASS_PERMISSION = "android.permission.BYPASS_CONCURRENT_RECORD_AUDIO_RESTRICTION";
    private static final String CAPTURE_OUTPUT_PERMISSION = "android.permission.CAPTURE_AUDIO_OUTPUT";

    private final Context context;
    private final AudioManager audioManager;
    private final Handler status;

    /** One session; stop() detaches it under the lock, so a late teardown never touches a newer one. */
    private static final class Run {
        int micMode;
        AudioRecord mic;
        NoiseSuppressor ns;
        volatile AudioDeviceInfo micWanted;
        AudioPolicy policy;
        String address;
        AudioTrack track;
        ParcelFileDescriptor micWrite, micReadForApp, speechRead, speechWriteForApp;
        ParcelFileDescriptor listenRead, listenWriteForApp;
        FileChannel holderFile;
        FileLock holder;
        /** This run took {@link #HELD}. */
        boolean held;
        IVoiceListener listener;
        IBinder.DeathRecipient death;
        Thread micThread, speechThread, listenThread, writerThread;
        /** Only these apps' uids, or null for every app (start, setApps). */
        int[] uids;
        /** setApps: the new mixes until the writer and far threads take them over (guarded by `this`). */
        Mixes next;
        /** setInject(false): the user's voice between our speech (guarded by `this`). */
        boolean passthrough;
        /** Microphone blocks at SPEECH_RATE, oldest first, and when each arrived. */
        final java.util.ArrayDeque<short[]> pass = new java.util.ArrayDeque<>();
        final java.util.ArrayDeque<Long> passAts = new java.util.ArrayDeque<>();
        int passOffset;
        /** When setInject(false) arrived. */
        long passSince;
        short passLast;
        volatile boolean running;
        long startedAt;

        // Speech buffer: reader thread fills, writer thread drains (guarded by `this`).
        final byte[] buf = new byte[MAX_BUFFER];
        int head, size;
        long lastSpeechIn;
        long droppedBytes;

        // PSTN cellular call redirection (Android 13+ MODE_CALL_REDIRECT) & barge-in flush.
        volatile boolean pstn;
        volatile boolean acquiredRedirectMode;
        volatile String pstnPath = "";
        volatile int trackRate = SPEECH_RATE;
        volatile int farRate = MIC_RATE;
        volatile boolean flushTrack;
        boolean pstnSwitchTried;
        // Speech for the user only (setListen), same scheme (guarded by `this`).
        final byte[] lbuf = new byte[MAX_LISTEN];
        int lhead, lsize;
        long lastListenIn;
        long listenDroppedBytes;

        volatile long speechFrames, silenceFrames;
        volatile long lastSpeechOut;
        volatile double injectDb = -120;
        volatile String injectError = "";
        volatile double micDb = -120, micPeakDb = -120, micZeroPct = 100;
        volatile long micSamples;
        volatile String micError = "";
        String stopReason = "";

        // Far end: the loopback capture of what the phone plays, the echo reference.
        AudioPolicy farPolicy;
        AudioRecord far;
        Thread farThread;
        volatile String farError = "";
        volatile double farDb = -120;
        volatile long farSamples;
        // Captured, not yet paired with a microphone block (guarded by farBuf).
        final short[] farBuf = new short[MIC_RATE];
        int farSize;

        // Self-monitor (guarded by monitorLock; monitorPlaying is read by the writer).
        final Object monitorLock = new Object();
        AudioTrack monitor;
        volatile boolean monitorPlaying;
        /** What the app asked for, 0 off; reset to 0 when the monitor stops itself. */
        volatile float monitorVolume;
        /** The same for the listen pipe (setListen). */
        volatile float listenVolume;
        /** Why the monitor stopped itself, empty otherwise. */
        volatile String monitorOff = "";
        /** setMonitor calls received: the app ignores snapshots older than its last call. */
        int monitorRequests;
        volatile long monitorDroppedFrames;
        /** Frames written since the monitor last started playing (the writer's own). */
        long monitorWritten;
        /** Set when the monitor starts playing: the writer then counts from 0. */
        volatile boolean monitorRestart;
    }

    private Run current;
    /** This process holds the one-app-at-a-time lock or is about to. */
    private static final AtomicBoolean HELD = new AtomicBoolean();
    private final AudioManager.AudioRecordingCallback recordingCallback = new AudioManager.AudioRecordingCallback() {
        @Override
        public void onRecordingConfigChanged(List<AudioRecordingConfiguration> configs) {
            push();
        }
    };
    private final AudioDeviceCallback deviceCallback = new AudioDeviceCallback() {
        @Override
        public void onAudioDevicesAdded(AudioDeviceInfo[] added) {
            follow();
        }

        @Override
        public void onAudioDevicesRemoved(AudioDeviceInfo[] removed) {
            follow();
        }
    };
    private final AudioManager.OnCommunicationDeviceChangedListener commListener = d -> follow();
    private final Runnable tick = new Runnable() {
        @Override
        public void run() {
            Run r = activeRun();
            if (r != null && r.running && !r.pstn && !r.pstnSwitchTried
                    && audioManager.getMode() == AudioManager.MODE_IN_CALL) {
                r.pstnSwitchTried = true;
                new Thread(() -> switchToPstn(r), "voice-pstn-switch").start();
            }
            push();
            if (activeRun() != null) status.postDelayed(this, 1000);
        }
    };

    public VoiceEngine(Context context) {
        this.context = context;
        this.audioManager = context.getSystemService(AudioManager.class);
        HandlerThread t = new HandlerThread("voice-status");
        t.start();
        status = new Handler(t.getLooper());
    }

    /** Mixes for one set of apps: the injection and its track, the far end and its record. */
    private static final class Mixes {
        int[] uids;
        AudioPolicy policy;
        String address;
        AudioTrack track;
        AudioPolicy farPolicy;
        AudioRecord far;
        String farError = "";
        boolean pstn;
        String pstnPath = "";
        int trackRate = SPEECH_RATE;
        int farRate = MIC_RATE;
    }

    /** setApps runs one at a time. */
    private final Object appsLock = new Object();

    private synchronized Run activeRun() {
        return current;
    }

    public synchronized Bundle start(int micMode, IVoiceListener listener) {
        return start(micMode, null, listener);
    }

    /**
     * As {@link #start(int, IVoiceListener)}, limited to the apps with these uids (any profile):
     * only their recordings are injected into and only what they play is the far end. Null or
     * empty: every app, as before.
     */
    public synchronized Bundle start(int micMode, int[] uids, IVoiceListener listener) {
        Bundle out = new Bundle();
        if (current != null) return error(out, "已经在进行中");
        if (Process.myUid() != SHELL_UID) return error(out, "注入服务不是以 shell(2000) 运行，uid=" + Process.myUid());
        if (micMode != MIC_AUTO && micMode != MIC_PHONE && micMode != MIC_HEADSET) {
            return error(out, "不支持的麦克风选择 " + micMode);
        }
        if (listener == null) return error(out, "缺少回调");
        Run r = new Run();
        r.micMode = micMode;
        r.uids = uids == null || uids.length == 0 ? null : uids.clone();
        r.listener = listener;
        String busy = hold(r);
        if (busy != null) return error(out, busy);
        try {
            // 1. The user's own voice from the real microphone, before anything is redirected.
            r.mic = new AudioRecord.Builder()
                    .setAudioSource(MediaRecorder.AudioSource.VOICE_COMMUNICATION)
                    .setPrivacySensitive(false)
                    .setAudioFormat(new AudioFormat.Builder().setSampleRate(MIC_RATE)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setChannelMask(AudioFormat.CHANNEL_IN_MONO).build())
                    .setBufferSizeInBytes(MIC_RATE * 2)
                    .setContext(new ShellContext(context))
                    .build();
            if (r.mic.getState() != AudioRecord.STATE_INITIALIZED) {
                teardown(r);
                return error(out, "麦克风录音创建失败");
            }
            r.micWanted = pickMic(micMode);
            r.mic.setPreferredDevice(r.micWanted);
            if (NoiseSuppressor.isAvailable()) {
                try {
                    NoiseSuppressor ns = NoiseSuppressor.create(r.mic.getAudioSessionId());
                    if (ns != null) {
                        ns.setEnabled(true);
                        r.ns = ns;
                    }
                } catch (Throwable ignored) { }
            }
            r.mic.startRecording();

            // 2 and 3. PSTN call redirection (when a cellular call is active) or VoIP AudioPolicy mix.
            Mixes m = new Mixes();
            int curMode = audioManager.getMode();
            boolean startPstn = (curMode == AudioManager.MODE_IN_CALL || curMode == MODE_CALL_REDIRECT);
            String why;
            if (startPstn) {
                why = openPstn(m, r);
                if (why != null) {
                    // Fall back cleanly to VoIP mix if PSTN redirection could not open.
                    releasePstnModeIfNeeded(r);
                    m = new Mixes();
                    why = openInjection(r.uids, m);
                }
            } else {
                why = openInjection(r.uids, m);
            }
            r.policy = m.policy;
            r.address = m.address;
            r.track = m.track;
            r.pstn = m.pstn;
            r.pstnPath = m.pstnPath;
            r.trackRate = m.trackRate;
            r.farRate = m.farRate;
            if (why != null) {
                teardown(r);
                return error(out, why);
            }

            ParcelFileDescriptor[] micPipe = ParcelFileDescriptor.createPipe();
            r.micReadForApp = micPipe[0];
            r.micWrite = micPipe[1];
            ParcelFileDescriptor[] speechPipe = ParcelFileDescriptor.createPipe();
            r.speechRead = speechPipe[0];
            r.speechWriteForApp = speechPipe[1];
            ParcelFileDescriptor[] listenPipe = ParcelFileDescriptor.createPipe();
            r.listenRead = listenPipe[0];
            r.listenWriteForApp = listenPipe[1];

            r.death = () -> end(r, "App 已退出");
            listener.asBinder().linkToDeath(r.death, 0);
            r.track.play();
            // 4. The far end, after the injection: in PSTN mode openPstn already opened downlink.
            if (!r.pstn) {
                openFar(r.uids, m);
            }
            r.farPolicy = m.farPolicy;
            r.far = m.far;
            r.farError = m.farError;
        } catch (Throwable t) {
            teardown(r);
            return error(out, "开始失败：" + brief(t));
        }
        r.running = true;
        r.startedAt = SystemClock.elapsedRealtime();
        current = r;
        r.micThread = new Thread(() -> micLoop(r), "voice-mic");
        r.speechThread = new Thread(() -> pipeLoop(r, r.speechRead, false), "voice-speech-in");
        r.listenThread = new Thread(() -> pipeLoop(r, r.listenRead, true), "voice-listen-in");
        r.writerThread = new Thread(() -> writeLoop(r), "voice-inject");
        r.micThread.start();
        r.speechThread.start();
        r.listenThread.start();
        r.writerThread.start();
        if (r.far != null) {
            r.farThread = new Thread(() -> farLoop(r), "voice-far");
            r.farThread.start();
        }
        audioManager.registerAudioRecordingCallback(recordingCallback, status);
        audioManager.registerAudioDeviceCallback(deviceCallback, status);
        audioManager.addOnCommunicationDeviceChangedListener(status::post, commListener);
        status.post(tick);
        out.putParcelable("mic", r.micReadForApp);
        out.putInt("micRate", MIC_RATE);
        out.putParcelable("speech", r.speechWriteForApp);
        out.putInt("speechRate", SPEECH_RATE);
        out.putParcelable("listen", r.listenWriteForApp);
        return out;
    }

    public void stop(String reason) {
        end(null, reason);
    }

    /** Takes the one-app-at-a-time lock for r; returns why not, in the user's words. */
    private String hold(Run r) {
        // The last session's teardown runs outside the lock and releases it
        // last. Opening the file again meanwhile is not an option: closing
        // any of this process's descriptors of it drops the process's fcntl
        // lock (fcntl(2)), and another app could start injecting.
        if (!HELD.compareAndSet(false, true)) return "上一次还没停完，稍等几秒再开始。";
        r.held = true;
        try {
            r.holderFile = FileChannel.open(Paths.get(HOLDER), StandardOpenOption.CREATE,
                    StandardOpenOption.READ, StandardOpenOption.WRITE);
            r.holder = r.holderFile.tryLock();
            if (r.holder == null) {
                ByteBuffer b = ByteBuffer.allocate(256);
                r.holderFile.read(b, 0);
                String pkg = new String(b.array(), 0, b.position(), StandardCharsets.UTF_8).trim();
                release(r);
                return "「" + appName(pkg) + "」正在把声音送进会议。先在那边停止，再开始。";
            }
            byte[] me = context.getPackageName().getBytes(StandardCharsets.UTF_8);
            r.holderFile.truncate(0);
            r.holderFile.write(ByteBuffer.wrap(me), 0);
            return null;
        } catch (Throwable t) {
            release(r);
            return "确认不了有没有别的 App 正在送声音进会议（" + brief(t) + "）";
        }
    }

    private static void release(Run r) {
        try { if (r.holder != null) r.holder.release(); } catch (Throwable ignored) { }
        try { if (r.holderFile != null) r.holderFile.close(); } catch (Throwable ignored) { }
        r.holder = null;
        r.holderFile = null;
        if (r.held) {
            r.held = false;
            HELD.set(false);
        }
    }

    /** An app's name as the launcher shows it; the package when unknown. */
    private String appName(String pkg) {
        if (pkg.isEmpty()) return "另一个 App";
        try {
            PackageManager pm = context.getPackageManager();
            return String.valueOf(pm.getApplicationInfo(pkg, 0).loadLabel(pm));
        } catch (Throwable t) {
            return pkg;
        }
    }

    /**
     * Plays what the app writes to the listen pipe to the user at volume (0 to 1, 0 stops), on the
     * monitor's track and rules, or reports in the status why it cannot.
     */
    public void setListen(float volume) {
        Run r = activeRun();
        if (r == null) return;
        synchronized (r.monitorLock) {
            r.monitorRequests++;
            r.listenVolume = Math.max(0f, Math.min(1f, volume));
            if (r.listenVolume > 0) r.monitorOff = "";
        }
        applyMonitor(r);
        push();
    }

    /**
     * Plays the injected speech to the user too at volume (0 to 1 of the accessibility stream,
     * 0 stops), or reports in the status why it cannot.
     */
    public void setMonitor(float volume) {
        Run r = activeRun();
        if (r == null) return;
        synchronized (r.monitorLock) {
            r.monitorRequests++;
            r.monitorVolume = Math.max(0f, Math.min(1f, volume));
            // The reason it stopped itself stays until the app asks for it again.
            if (r.monitorVolume > 0) r.monitorOff = "";
        }
        applyMonitor(r);
        push();
    }

    /**
     * The injector mix (VOICE_COMMUNICATION recordings of every app except shell, or of these
     * uids only) and the track that feeds it, into m; the redirect lasts while the track plays.
     * The track is not playing yet. Returns why it failed, in the user's words, leaving what was
     * made in m for the caller to release.
     */
    private String openInjection(int[] uids, Mixes m) {
        try {
            return openInjectionOrThrow(uids, m);
        } catch (Throwable t) {
            return "注入失败：" + brief(t);
        }
    }

    private String openInjectionOrThrow(int[] uids, Mixes m) throws Exception {
        // AudioAttributes.Builder#setInternalCapturePreset: @SystemApi.
        AudioAttributes.Builder pb = new AudioAttributes.Builder();
        AudioAttributes.Builder.class.getMethod("setInternalCapturePreset", int.class)
                .invoke(pb, MediaRecorder.AudioSource.VOICE_COMMUNICATION);
        AudioAttributes preset = pb.build();
        AudioMixingRule.Builder rb = new AudioMixingRule.Builder()
                .setTargetMixRole(AudioMixingRule.MIX_ROLE_INJECTOR)
                .addRule(preset, AudioMixingRule.RULE_MATCH_ATTRIBUTE_CAPTURE_PRESET);
        if (uids == null) {
            rb.excludeMixRule(AudioMixingRule.RULE_MATCH_UID, Integer.valueOf(SHELL_UID));
        } else {
            // Rules of one kind match any of them; the preset rule still applies to all.
            for (int uid : uids) rb.addMixRule(AudioMixingRule.RULE_MATCH_UID, Integer.valueOf(uid));
        }
        AudioMixingRule rule = rb.build();
        AudioFormat format = new AudioFormat.Builder().setSampleRate(SPEECH_RATE)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build();
        AudioMix mix = new AudioMix.Builder(rule).setFormat(format)
                .setRouteFlags(AudioMix.ROUTE_FLAG_LOOP_BACK).build();
        AudioPolicy policy = new AudioPolicy.Builder(new ShellContext(context)).addMix(mix).build();
        // AudioManager.registerAudioPolicyStatic: package-private.
        int reg = (Integer) audioMethod("registerAudioPolicyStatic").invoke(null, policy);
        if (reg != 0) return "注册注入失败（" + reg + "）";
        m.policy = policy;
        m.address = mix.getRegistration();

        AudioAttributes.Builder ab = new AudioAttributes.Builder().setUsage(USAGE_VIRTUAL_SOURCE);
        // AudioAttributes.Builder#addTag: hidden.
        AudioAttributes.Builder.class.getMethod("addTag", String.class).invoke(ab, "addr=" + m.address);
        int minBuf = AudioTrack.getMinBufferSize(SPEECH_RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
        AudioTrack track = new AudioTrack.Builder()
                .setAudioAttributes(ab.build())
                .setAudioFormat(format)
                .setBufferSizeInBytes(Math.max(minBuf, FRAME_BYTES * 4))
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setContext(new ShellContext(context))
                .build();
        if (track.getState() != AudioTrack.STATE_INITIALIZED) {
            track.release();
            return "注入声音通道创建失败";
        }
        m.track = track;
        return null;
    }

    /**
     * On (the default): the recordings get our speech, silence between. Off: between our speech
     * they get the user's own voice from our microphone, {@link #PASS_DELAY_MS} late (pass-through),
     * so the other side hears the user. The injection stays registered either way, so switching
     * reroutes nothing: speech written while off still plays in full, and turning it on again
     * drops the voice not yet passed through, which the delay guarantees covers everything said
     * after the call. The self-monitor mirrors only our speech, never the passed-through voice.
     */
    public void setInject(boolean on) {
        Run r = activeRun();
        if (r == null) return;
        synchronized (r) {
            r.passthrough = !on;
            clearPass(r);
            r.passSince = SystemClock.elapsedRealtime();
        }
        push();
    }

    /** Immediately drops all queued speech and flushes the injection track (barge-in / takeover). */
    public void clearSpeech() {
        Run r = activeRun();
        if (r == null) return;
        synchronized (r) {
            r.head = 0;
            r.size = 0;
            clearPass(r);
            r.flushTrack = true;
        }
        push();
    }

    /**
     * Opens PSTN cellular call redirection (Android 13+ MODE_CALL_REDIRECT):
     * - Uplink: AudioManager#getCallUplinkInjectionAudioTrack (48 kHz mono, fallback 16 kHz mono),
     *   falling back to a TYPE_TELEPHONY AudioTrack if needed.
     * - Downlink: AudioManager#getCallDownlinkExtractionAudioRecord (16 kHz mono, fallback 48 kHz mono).
     */
    private String openPstn(Mixes m, Run r) {
        AudioManager am = new ShellContext(context).getSystemService(AudioManager.class);
        if (am == null) am = this.audioManager;
        try {
            Boolean interceptable = (Boolean) AudioManager.class
                    .getMethod("isPstnCallAudioInterceptable")
                    .invoke(am);
            if (!Boolean.TRUE.equals(interceptable)) {
                return "设备不支持 PSTN 电话音频重定向";
            }
            am.setMode(MODE_CALL_REDIRECT);
            r.acquiredRedirectMode = true;
            long deadline = SystemClock.elapsedRealtime() + 600;
            while (am.getMode() != MODE_CALL_REDIRECT && SystemClock.elapsedRealtime() < deadline) {
                SystemClock.sleep(20);
            }
            if (am.getMode() != MODE_CALL_REDIRECT) {
                return "未能进入电话重定向模式（mode=" + am.getMode() + "）";
            }

            // 1. PSTN Uplink Injection AudioTrack (prefer 48 kHz mono, fallback 16 kHz mono, then TYPE_TELEPHONY).
            Method getUplink = AudioManager.class.getMethod("getCallUplinkInjectionAudioTrack", AudioFormat.class);
            AudioTrack track = null;
            int chosenTrackRate = SPEECH_RATE;
            String path = "call_redirect";
            String uplinkErr = "";
            for (int rate : new int[] { SPEECH_RATE, MIC_RATE }) {
                try {
                    AudioFormat fmt = new AudioFormat.Builder()
                            .setSampleRate(rate)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                            .build();
                    AudioTrack t = (AudioTrack) getUplink.invoke(am, fmt);
                    if (t != null && t.getState() == AudioTrack.STATE_INITIALIZED) {
                        track = t;
                        chosenTrackRate = rate;
                        break;
                    }
                    if (t != null) t.release();
                } catch (Throwable t) {
                    uplinkErr = brief(t);
                }
            }
            if (track == null) {
                // Fallback: TYPE_TELEPHONY dedicated AudioTrack.
                AudioDeviceInfo telSink = null;
                for (AudioDeviceInfo d : am.getDevices(AudioManager.GET_DEVICES_OUTPUTS)) {
                    if (d.getType() == AudioDeviceInfo.TYPE_TELEPHONY) {
                        telSink = d;
                        break;
                    }
                }
                if (telSink != null) {
                    AudioAttributes aa = new AudioAttributes.Builder()
                            .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                            .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                            .setAllowedCapturePolicy(AudioAttributes.ALLOW_CAPTURE_BY_NONE)
                            .build();
                    int minBuf = AudioTrack.getMinBufferSize(SPEECH_RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
                    AudioTrack t = new AudioTrack.Builder()
                            .setAudioAttributes(aa)
                            .setAudioFormat(new AudioFormat.Builder()
                                    .setSampleRate(SPEECH_RATE)
                                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                                    .setChannelMask(AudioFormat.CHANNEL_OUT_MONO)
                                    .build())
                            .setBufferSizeInBytes(Math.max(minBuf, FRAME_BYTES * 4))
                            .setTransferMode(AudioTrack.MODE_STREAM)
                            .setContext(new ShellContext(context))
                            .build();
                    if (t.getState() == AudioTrack.STATE_INITIALIZED) {
                        t.setPreferredDevice(telSink);
                        track = t;
                        chosenTrackRate = SPEECH_RATE;
                        path = "telephony_track";
                    } else {
                        t.release();
                    }
                }
            }
            if (track == null) {
                return "运营商电话上行注入通道创建失败" + (uplinkErr.isEmpty() ? "" : "：" + uplinkErr);
            }

            // 2. PSTN Downlink Extraction AudioRecord (prefer 16 kHz mono, fallback 48 kHz mono).
            Method getDownlink = AudioManager.class.getMethod("getCallDownlinkExtractionAudioRecord", AudioFormat.class);
            AudioRecord far = null;
            int chosenFarRate = MIC_RATE;
            String farErr = "";
            for (int rate : new int[] { MIC_RATE, SPEECH_RATE }) {
                try {
                    AudioFormat fmt = new AudioFormat.Builder()
                            .setSampleRate(rate)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                            .build();
                    AudioRecord rec = (AudioRecord) getDownlink.invoke(am, fmt);
                    if (rec != null && rec.getState() == AudioRecord.STATE_INITIALIZED) {
                        rec.startRecording();
                        far = rec;
                        chosenFarRate = rate;
                        break;
                    }
                    if (rec != null) rec.release();
                } catch (Throwable t) {
                    farErr = brief(t);
                }
            }

            m.pstn = true;
            m.pstnPath = path;
            m.address = "pstn:" + path;
            m.track = track;
            m.trackRate = chosenTrackRate;
            m.far = far;
            m.farRate = chosenFarRate;
            m.farError = far != null ? "" : (farErr.isEmpty() ? "下行提取创建失败" : farErr);
            return null;
        } catch (Throwable t) {
            return "运营商电话重定向失败：" + brief(t);
        }
    }

    /** Hot-swaps an already-running VoIP session into PSTN mode when a cellular call connects. */
    private void switchToPstn(Run r) {
        synchronized (appsLock) {
            if (!r.running || r.pstn) return;
            Mixes m = new Mixes();
            String why = openPstn(m, r);
            if (why != null) {
                releasePstnModeIfNeeded(r);
                releaseMixes(m);
                return;
            }
            try {
                m.track.play();
            } catch (Throwable t) {
                releasePstnModeIfNeeded(r);
                releaseMixes(m);
                return;
            }
            Mixes stale;
            AudioPolicy oldFarPolicy = null;
            synchronized (r) {
                if (!r.running) {
                    stale = m;
                } else {
                    stale = r.next;
                    r.next = m;
                    if (r.farThread == null && m.far != null) {
                        oldFarPolicy = r.farPolicy;
                        r.far = m.far;
                        r.farPolicy = null;
                        r.farRate = m.farRate;
                        r.farError = m.farError;
                        m.far = null;
                        r.farThread = new Thread(() -> farLoop(r), "voice-far");
                        r.farThread.start();
                    }
                }
            }
            if (oldFarPolicy != null) unregister(oldFarPolicy);
            if (stale != null) releaseMixes(stale);
            push();
        }
    }

    private void releasePstnModeIfNeeded(Run r) {
        if (!r.acquiredRedirectMode) return;
        r.acquiredRedirectMode = false;
        try {
            AudioManager am = new ShellContext(context).getSystemService(AudioManager.class);
            if (am == null) am = this.audioManager;
            if (am != null) am.setMode(AudioManager.MODE_NORMAL);
        } catch (Throwable ignored) { }
    }

    /**
     * Changes the apps (see {@link #start(int, int[], IVoiceListener)}; null or empty: every app)
     * during the session. The new mixes are registered and their track plays before the old ones
     * go: the writer and far threads take them over at their next frame, then unregister the old
     * ones, so a recording on the old mix reopens on the new one and never on the real
     * microphone. Returns why not, in the user's words, keeping the old apps.
     */
    public String setApps(int[] uids) {
        Run r = activeRun();
        if (r == null) return "没有在进行中";
        // One switch at a time, in the order they came: the last one asked for is the one used.
        synchronized (appsLock) {
            Mixes m = new Mixes();
            m.uids = uids == null || uids.length == 0 ? null : uids.clone();
            String why = openInjection(m.uids, m);
            if (why == null) {
                openFar(m.uids, m);
                if (m.far == null) why = "录不到对方的声音：" + m.farError;
            }
            // Played last, so it is not starved while the far end opens.
            if (why == null) {
                try {
                    m.track.play();
                } catch (Throwable t) {
                    why = "注入声音通道启动失败：" + brief(t);
                }
            }
            Mixes stale = m;
            AudioPolicy oldFarPolicy = null;
            if (why == null) {
                synchronized (r) {
                    if (r.running) {
                        stale = r.next;
                        r.next = m;
                        // The far end failed at start, so no thread reads it yet: it starts here.
                        if (r.farThread == null) {
                            oldFarPolicy = r.farPolicy;
                            r.far = m.far;
                            r.farPolicy = m.farPolicy;
                            r.farError = "";
                            m.far = null;
                            m.farPolicy = null;
                            r.farThread = new Thread(() -> farLoop(r), "voice-far");
                            r.farThread.start();
                        }
                    } else {
                        why = "没有在进行中";
                    }
                }
            }
            if (stale != null) releaseMixes(stale);
            if (oldFarPolicy != null) unregister(oldFarPolicy);
            return why;
        }
    }

    /** Releases mixes no thread uses: the injection's policy first, so no recording reopens on it. */
    private void releaseMixes(Mixes m) {
        if (m.policy != null) unregister(m.policy);
        if (m.track != null) {
            try { m.track.stop(); } catch (Throwable ignored) { }
            m.track.release();
        }
        if (m.far != null) {
            try { m.far.stop(); } catch (Throwable ignored) { }
            m.far.release();
        }
        if (m.farPolicy != null) unregister(m.farPolicy);
    }

    /** Plays, retunes or pauses the monitor to match monitorVolume and where the call plays. */
    private void applyMonitor(Run r) {
        synchronized (r.monitorLock) {
            if (!r.running) return;
            if (r.monitorVolume <= 0 && r.listenVolume <= 0) {
                pauseMonitor(r);
                return;
            }
            AudioDeviceInfo comm = audioManager.getCommunicationDevice();
            if (comm == null || isPhoneOutput(comm)) {
                stopMonitor(r, "通话在" + phoneOutputName(comm) + "上");
                return;
            }
            try {
                if (r.monitor == null) {
                    r.monitor = buildMonitor();
                    r.monitor.addOnRoutingChangedListener((AudioRouting router) -> {
                        checkMonitorRoute(r);
                    }, status);
                }
                // Each source's volume is applied in writeMonitor, where they are mixed.
                r.monitor.setVolume(1f);
                if (!r.monitorPlaying) {
                    r.monitorRestart = true;
                    // The writer may have put one frame into the paused track after
                    // pauseMonitor's flush; drop it instead of playing it now.
                    r.monitor.flush();
                    r.monitor.play();
                    r.monitorPlaying = true;
                    // The routing callback comes only on a change: check where it starts too.
                    checkMonitorRoute(r);
                }
            } catch (Throwable t) {
                stopMonitor(r, brief(t));
            }
        }
    }

    /** The system moved the monitor: never let it play from the phone itself. */
    private void checkMonitorRoute(Run r) {
        synchronized (r.monitorLock) {
            if (!r.running || !r.monitorPlaying) return;
            AudioDeviceInfo d = r.monitor.getRoutedDevice();
            if (isPhoneOutput(d)) stopMonitor(r, "声音被系统送到" + phoneOutputName(d));
        }
        push();
    }

    /** Stops the monitor until the app asks again (guarded by monitorLock). */
    private static void stopMonitor(Run r, String why) {
        r.monitorVolume = 0;
        r.listenVolume = 0;
        r.monitorOff = why;
        pauseMonitor(r);
    }

    private static void pauseMonitor(Run r) {
        if (!r.monitorPlaying) return;
        r.monitorPlaying = false;
        try { r.monitor.pause(); r.monitor.flush(); } catch (Throwable ignored) { }
    }

    /** Where the monitor will not play, in the user's words. */
    private static String phoneOutputName(AudioDeviceInfo d) {
        if (d == null) return "未知设备";
        return d.getType() == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE ? "听筒" : "手机扬声器";
    }

    private AudioTrack buildMonitor() {
        AudioAttributes a = new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_ASSISTANCE_ACCESSIBILITY)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .setAllowedCapturePolicy(AudioAttributes.ALLOW_CAPTURE_BY_NONE)
                .build();
        int minBuf = AudioTrack.getMinBufferSize(SPEECH_RATE, AudioFormat.CHANNEL_OUT_MONO, AudioFormat.ENCODING_PCM_16BIT);
        AudioTrack t = new AudioTrack.Builder()
                .setAudioAttributes(a)
                .setAudioFormat(new AudioFormat.Builder().setSampleRate(SPEECH_RATE)
                        .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                        .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                .setBufferSizeInBytes(Math.max(minBuf, MONITOR_BUFFER))
                .setTransferMode(AudioTrack.MODE_STREAM)
                .setContext(new ShellContext(context))
                .build();
        if (t.getState() != AudioTrack.STATE_INITIALIZED) {
            t.release();
            throw new IllegalStateException("自己听的声音通道创建失败");
        }
        return t;
    }

    /** The phone's own speaker or earpiece: what the room and the microphone hear. */
    private static boolean isPhoneOutput(AudioDeviceInfo d) {
        if (d == null) return false;
        int t = d.getType();
        return t == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER || t == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE
                || t == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER_SAFE;
    }

    /** Ends the current session, or only session `only` when it is still the current one. */
    private void end(Run only, String reason) {
        Run r;
        synchronized (this) {
            r = current;
            if (r == null || (only != null && r != only)) return;
            current = null;
        }
        r.stopReason = reason;
        // Tell the app why before teardown closes the pipes, so it shows this reason.
        try {
            r.listener.onStatus(new JSONObject().put("running", false).put("stopReason", reason).toString());
        } catch (Throwable ignored) { }
        try { r.listener.asBinder().unlinkToDeath(r.death, 0); } catch (Throwable ignored) { }
        // Before teardown: it releases the lock last, and a session started
        // after that registers these again.
        audioManager.unregisterAudioRecordingCallback(recordingCallback);
        audioManager.unregisterAudioDeviceCallback(deviceCallback);
        try { audioManager.removeOnCommunicationDeviceChangedListener(commListener); } catch (IllegalArgumentException ignored) { }
        status.removeCallbacks(tick);
        teardown(r);
        // The last snapshot: the meeting app's recordings are back on the microphone.
        String json = statusJson(r).toString();
        try { r.listener.onStatus(json); } catch (Throwable ignored) { }
    }

    /** A headset was plugged in or out, or the call moved to another device: record from the new one. */
    private void follow() {
        Run r = activeRun();
        if (r == null || !r.running) return;
        boolean monitorWas = r.monitorPlaying;
        applyMonitor(r);
        if (monitorWas != r.monitorPlaying) push();
        AudioDeviceInfo want = pickMic(r.micMode);
        AudioDeviceInfo had = r.micWanted;
        if (want != null && had != null && want.getId() == had.getId()) return;
        if (want == null && had == null) return;
        r.micWanted = want;
        try {
            r.mic.setPreferredDevice(want);
        } catch (Throwable t) {
            r.micError = "切换麦克风失败：" + brief(t);
        }
        push();
    }

    /**
     * The input to record from. Auto: the input side of the call's communication device when that
     * is a headset (Bluetooth SCO or LE Audio, wired, USB), the built-in microphone when the call
     * is on the earpiece or speaker. Headset: any connected headset microphone, the call's first.
     */
    AudioDeviceInfo pickMic(int mode) {
        AudioDeviceInfo[] inputs = audioManager.getDevices(AudioManager.GET_DEVICES_INPUTS);
        AudioDeviceInfo builtin = null;
        for (AudioDeviceInfo d : inputs) {
            if (d.getType() == AudioDeviceInfo.TYPE_BUILTIN_MIC) { builtin = d; break; }
        }
        if (mode == MIC_PHONE) return builtin;
        AudioDeviceInfo comm = audioManager.getCommunicationDevice();
        AudioDeviceInfo forCall = comm == null ? null : headsetInputFor(comm, inputs);
        if (forCall != null) return forCall;
        if (mode == MIC_AUTO && comm != null) return builtin;
        for (int type : HEADSET_INPUTS) {
            for (AudioDeviceInfo d : inputs) if (d.getType() == type) return d;
        }
        return builtin;
    }

    private static final int[] HEADSET_INPUTS = {
        AudioDeviceInfo.TYPE_BLE_HEADSET, AudioDeviceInfo.TYPE_BLUETOOTH_SCO,
        AudioDeviceInfo.TYPE_USB_HEADSET, AudioDeviceInfo.TYPE_WIRED_HEADSET,
        AudioDeviceInfo.TYPE_USB_DEVICE,
    };

    /** The microphone of the same headset as output device [out], or null when it has none. */
    private static AudioDeviceInfo headsetInputFor(AudioDeviceInfo out, AudioDeviceInfo[] inputs) {
        int type = out.getType();
        boolean headset = false;
        for (int t : HEADSET_INPUTS) headset |= t == type;
        if (!headset) return null;
        AudioDeviceInfo sameType = null;
        for (AudioDeviceInfo d : inputs) {
            if (d.getType() != type) continue;
            if (d.getAddress().equals(out.getAddress())) return d;
            if (sameType == null) sameType = d;
        }
        return sameType;
    }

    /**
     * The far-end capture: a players mix in loopback-render mode (the phone still plays everything)
     * and its sink record, as meeting_captions' CaptureEngine in all-apps mode. Privileged capture
     * also reaches players that allow only system capture; it requires a 16 kHz mono 16-bit mix.
     * Players that opted out of all capture (ALLOW_CAPTURE_BY_NONE) are not captured
     * (AudioPolicyMix.cpp, loopback render: AUDIO_FLAG_NO_SYSTEM_CAPTURE never matches).
     */
    private void openFar(int[] uids, Mixes m) {
        try {
            AudioMixingRule.Builder rb = new AudioMixingRule.Builder()
                    .setTargetMixRole(AudioMixingRule.MIX_ROLE_PLAYERS);
            for (int usage : FAR_USAGES) {
                rb.addMixRule(AudioMixingRule.RULE_MATCH_ATTRIBUTE_USAGE,
                        new AudioAttributes.Builder().setUsage(usage).build());
            }
            // Only the chosen apps, as AudioPlaybackCaptureConfiguration#addMatchingUid does.
            if (uids != null) {
                for (int uid : uids) rb.addMixRule(AudioMixingRule.RULE_MATCH_UID, Integer.valueOf(uid));
            }
            AudioMixingRule rule = rb.voiceCommunicationCaptureAllowed(true)
                    .allowPrivilegedPlaybackCapture(true).build();
            AudioMix mix = new AudioMix.Builder(rule)
                    .setFormat(new AudioFormat.Builder().setSampleRate(MIC_RATE)
                            .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                            .setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
                    .setRouteFlags(AudioMix.ROUTE_FLAG_LOOP_BACK_RENDER)
                    .build();
            AudioPolicy policy = new AudioPolicy.Builder(new ShellContext(context)).addMix(mix).build();
            int reg = (Integer) audioMethod("registerAudioPolicyStatic").invoke(null, policy);
            if (reg != 0) {
                m.farError = "注册失败（" + reg + "）";
                return;
            }
            m.farPolicy = policy;
            AudioRecord record = buildSinkRecord(mix);
            if (record.getState() != AudioRecord.STATE_INITIALIZED) {
                record.release();
                m.farError = "录音创建失败";
                return;
            }
            record.startRecording();
            m.far = record;
        } catch (Throwable t) {
            m.farError = brief(t);
        }
    }

    /** Mirrors AudioPolicy#createAudioRecordSink, with our shell attribution (hidden members by reflection). */
    private AudioRecord buildSinkRecord(AudioMix mix) throws Exception {
        AudioFormat mixFormat = mix.getFormat();
        AudioFormat.Builder fb = new AudioFormat.Builder(mixFormat);
        fb.setChannelMask((Integer) AudioFormat.class
                .getMethod("inChannelMaskFromOutChannelMask", int.class)
                .invoke(null, mixFormat.getChannelMask()));
        AudioAttributes.Builder ab = new AudioAttributes.Builder();
        AudioAttributes.Builder.class.getMethod("setInternalCapturePreset", int.class).invoke(ab, REMOTE_SUBMIX);
        Method addTag = AudioAttributes.Builder.class.getMethod("addTag", String.class);
        addTag.invoke(ab, "addr=" + mix.getRegistration());
        // AudioRecord.SUBMIX_FIXED_VOLUME (hidden tag): the level before the phone's volume.
        addTag.invoke(ab, "fixedVolume");
        int minBuf = AudioRecord.getMinBufferSize(mixFormat.getSampleRate(),
                AudioFormat.CHANNEL_IN_STEREO, mixFormat.getEncoding());
        AudioRecord.Builder rb = new AudioRecord.Builder().setAudioFormat(fb.build()).setBufferSizeInBytes(minBuf);
        AudioRecord.Builder.class.getMethod("setAudioAttributes", AudioAttributes.class).invoke(rb, ab.build());
        rb.setContext(new ShellContext(context));
        return rb.build();
    }

    /** Reads the far end in 20 ms frames into farBuf, keeping at most the last second. */
    private void farLoop(Run r) {
        short[] buf16 = new short[MIC_RATE / 50];
        short[] buf48 = new short[SPEECH_RATE / 50];
        while (r.running) {
            // setApps / switchToPstn: read only the new record from now on, so nothing is heard twice.
            AudioRecord oldFar = null;
            AudioPolicy oldFarPolicy = null;
            synchronized (r) {
                Mixes n = r.next;
                if (r.running && n != null && n.far != null) {
                    oldFar = r.far;
                    oldFarPolicy = r.farPolicy;
                    r.far = n.far;
                    r.farPolicy = n.farPolicy;
                    r.farRate = n.farRate;
                    r.farError = "";
                    n.far = null;
                    n.farPolicy = null;
                    if (n.track == null) r.next = null;
                }
            }
            if (oldFar != null) {
                try { oldFar.stop(); } catch (Throwable ignored) { }
                oldFar.release();
            }
            if (oldFarPolicy != null) unregister(oldFarPolicy);
            short[] buf;
            int n;
            if (r.farRate == SPEECH_RATE) {
                int got = r.far.read(buf48, 0, buf48.length);
                if (got <= 0) {
                    n = got;
                    buf = buf16;
                } else {
                    n = got / 3;
                    for (int i = 0; i < n; i++) {
                        int avg = (buf48[3 * i] + buf48[3 * i + 1] + buf48[3 * i + 2]) / 3;
                        buf16[i] = (short) avg;
                    }
                    buf = buf16;
                }
            } else {
                buf = buf16;
                n = r.far.read(buf, 0, buf.length);
            }
            if (n <= 0) {
                if (!r.running) return;
                r.farError = "read 返回 " + n;
                SystemClock.sleep(20);
                continue;
            }
            double sum = 0;
            for (int i = 0; i < n; i++) sum += (double) buf[i] * buf[i];
            r.farDb = db(Math.sqrt(sum / n));
            r.farSamples += n;
            synchronized (r.farBuf) {
                int drop = Math.max(0, r.farSize + n - r.farBuf.length);
                if (drop > 0) {
                    System.arraycopy(r.farBuf, drop, r.farBuf, 0, r.farSize - drop);
                    r.farSize -= drop;
                }
                System.arraycopy(buf, 0, r.farBuf, r.farSize, n);
                r.farSize += n;
            }
        }
    }

    /**
     * The far-end samples to pair with one microphone block, oldest first; zeros where none arrived.
     * More than two blocks waiting means the capture ran ahead (it started first): the oldest go.
     */
    private static void takeFar(Run r, short[] into) {
        synchronized (r.farBuf) {
            if (r.farSize > 2 * into.length) {
                int drop = r.farSize - 2 * into.length;
                System.arraycopy(r.farBuf, drop, r.farBuf, 0, r.farSize - drop);
                r.farSize -= drop;
            }
            int take = Math.min(into.length, r.farSize);
            System.arraycopy(r.farBuf, 0, into, 0, take);
            for (int i = take; i < into.length; i++) into[i] = 0;
            System.arraycopy(r.farBuf, take, r.farBuf, 0, r.farSize - take);
            r.farSize -= take;
        }
    }

    /**
     * Reads the microphone in 100 ms blocks and writes each to the app followed by the far end
     * captured meanwhile; ends the session when the app stops reading.
     */
    private void micLoop(Run r) {
        short[] buf = new short[BLOCK];
        short[] far = new short[BLOCK];
        byte[] bytes = new byte[BLOCK * 4];
        long failingSince = 0;
        try (FileOutputStream out = new FileOutputStream(r.micWrite.getFileDescriptor())) {
            while (r.running) {
                int n = 0;
                while (n < BLOCK && r.running) {
                    int got = r.mic.read(buf, n, BLOCK - n);
                    if (got <= 0) {
                        n = got;
                        break;
                    }
                    n += got;
                }
                if (!r.running) break;
                if (n <= 0) {
                    long now = SystemClock.elapsedRealtime();
                    if (failingSince == 0) failingSince = now;
                    r.micError = "read 返回 " + n;
                    if (now - failingSince >= MIC_FAIL_MS) {
                        stopAsync(r, "麦克风录音出错（" + n + "），已停止注入");
                        return;
                    }
                    SystemClock.sleep(50);
                    continue;
                }
                failingSince = 0;
                int zeros = 0, peak = 0;
                double sum = 0;
                for (int i = 0; i < n; i++) {
                    short s = buf[i];
                    if (s == 0) zeros++;
                    peak = Math.max(peak, Math.abs(s));
                    sum += (double) s * s;
                    bytes[2 * i] = (byte) s;
                    bytes[2 * i + 1] = (byte) (s >> 8);
                }
                r.micDb = db(Math.sqrt(sum / n));
                r.micPeakDb = Math.max(r.micPeakDb - 0.5, db(peak));
                r.micZeroPct = 100.0 * zeros / n;
                r.micSamples += n;
                feedPass(r, buf, n);
                takeFar(r, far);
                for (int i = 0; i < BLOCK; i++) {
                    bytes[2 * BLOCK + 2 * i] = (byte) far[i];
                    bytes[2 * BLOCK + 2 * i + 1] = (byte) (far[i] >> 8);
                }
                out.write(bytes, 0, bytes.length);
            }
        } catch (IOException e) {
            if (r.running) {
                r.micError = "App 不再读取麦克风";
                stopAsync(r, "App 不再读取麦克风");
            }
        }
    }

    /** Moves the app's speech from the pipe into the buffer the writer plays from. */
    /** Fills the speech buffer (listen false) or the listen buffer from the app's pipe. */
    private void pipeLoop(Run r, ParcelFileDescriptor pipe, boolean listen) {
        byte[] chunk = new byte[8192];
        // Poll so teardown ends this thread even while the app still holds the write end.
        StructPollfd p = new StructPollfd();
        p.fd = pipe.getFileDescriptor();
        p.events = (short) OsConstants.POLLIN;
        try (FileInputStream in = new FileInputStream(pipe.getFileDescriptor())) {
            while (r.running) {
                try {
                    if (Os.poll(new StructPollfd[] {p}, 200) == 0) continue;
                } catch (ErrnoException e) {
                    if (e.errno == OsConstants.EINTR) continue;
                    break;
                }
                int n = in.read(chunk);
                if (n < 0) break;
                synchronized (r) {
                    if (listen) {
                        int free = MAX_LISTEN - r.lsize;
                        if (n > free) r.listenDroppedBytes += n - free;
                        int take = Math.min(n, free);
                        for (int i = 0; i < take; i++) r.lbuf[(r.lhead + r.lsize + i) % MAX_LISTEN] = chunk[i];
                        r.lsize += take;
                        r.lastListenIn = SystemClock.elapsedRealtime();
                    } else {
                        int free = MAX_BUFFER - r.size;
                        if (n > free) r.droppedBytes += n - free;
                        int take = Math.min(n, free);
                        for (int i = 0; i < take; i++) r.buf[(r.head + r.size + i) % MAX_BUFFER] = chunk[i];
                        r.size += take;
                        r.lastSpeechIn = SystemClock.elapsedRealtime();
                    }
                }
            }
        } catch (IOException e) {
            // Closed by teardown.
        }
    }

    /** Plays speech when there is some and silence otherwise, in real time (WRITE_BLOCKING). */
    private void writeLoop(Run r) {
        byte[] frame = new byte[FRAME_BYTES], lframe = new byte[FRAME_BYTES];
        short[] samples = new short[FRAME], mixed = new short[FRAME];
        short[] samples16 = new short[FRAME / 3];
        long failingSince = 0;
        while (r.running) {
            // setApps / switchToPstn: the new track already plays. Drop the old policy first, so recordings
            // reopen on the new mix, then the old track.
            AudioTrack oldTrack = null;
            AudioPolicy oldPolicy = null;
            synchronized (r) {
                Mixes n = r.next;
                if (r.running && n != null && n.track != null) {
                    oldTrack = r.track;
                    oldPolicy = r.policy;
                    r.track = n.track;
                    r.policy = n.policy;
                    r.address = n.address;
                    r.uids = n.uids;
                    r.pstn = n.pstn;
                    r.pstnPath = n.pstnPath;
                    r.trackRate = n.trackRate;
                    n.track = null;
                    n.policy = null;
                    if (n.far == null) r.next = null;
                }
            }
            if (oldTrack != null) {
                if (oldPolicy != null) unregister(oldPolicy);
                try { oldTrack.pause(); oldTrack.flush(); oldTrack.stop(); } catch (Throwable ignored) { }
                oldTrack.release();
                failingSince = 0;
                push();
            }
            if (r.flushTrack) {
                r.flushTrack = false;
                try { r.track.pause(); r.track.flush(); r.track.play(); } catch (Throwable ignored) { }
            }
            int got = 0;
            synchronized (r) {
                boolean tail = r.size > 0 && SystemClock.elapsedRealtime() - r.lastSpeechIn >= TAIL_MS;
                if (r.size >= FRAME_BYTES || tail) {
                    got = Math.min(FRAME_BYTES, r.size) & ~1;
                    for (int i = 0; i < got; i++) frame[i] = r.buf[(r.head + i) % MAX_BUFFER];
                    r.head = (r.head + got) % MAX_BUFFER;
                    r.size -= got;
                    if (got == 0) r.size = 0; // a lone odd byte cannot be a sample
                }
            }
            for (int i = got; i < FRAME_BYTES; i++) frame[i] = 0;
            // No speech: the user's own voice when not injecting (setInject). Over our speech it
            // is dropped, and after it the delay starts again.
            boolean passed;
            if (got > 0) {
                synchronized (r) {
                    clearPass(r);
                }
                passed = false;
            } else {
                passed = takePass(r, frame);
            }
            int lgot = 0;
            synchronized (r) {
                boolean tail = r.lsize > 0 && SystemClock.elapsedRealtime() - r.lastListenIn >= TAIL_MS;
                if (r.lsize >= FRAME_BYTES || tail) {
                    lgot = Math.min(FRAME_BYTES, r.lsize) & ~1;
                    for (int i = 0; i < lgot; i++) lframe[i] = r.lbuf[(r.lhead + i) % MAX_LISTEN];
                    r.lhead = (r.lhead + lgot) % MAX_LISTEN;
                    r.lsize -= lgot;
                    if (lgot == 0) r.lsize = 0;
                }
            }
            for (int i = lgot; i < FRAME_BYTES; i++) lframe[i] = 0;
            double sum = 0;
            for (int i = 0; i < FRAME; i++) {
                samples[i] = (short) ((frame[2 * i] & 0xff) | (frame[2 * i + 1] << 8));
                sum += (double) samples[i] * samples[i];
            }
            r.injectDb = db(Math.sqrt(sum / FRAME));
            int n;
            if (r.trackRate == MIC_RATE) {
                int len16 = FRAME / 3;
                for (int i = 0; i < len16; i++) {
                    samples16[i] = (short) ((samples[3 * i] + samples[3 * i + 1] + samples[3 * i + 2]) / 3);
                }
                n = r.track.write(samples16, 0, len16, AudioTrack.WRITE_BLOCKING);
            } else {
                n = r.track.write(samples, 0, FRAME, AudioTrack.WRITE_BLOCKING);
            }
            if (n < 0) {
                long now = SystemClock.elapsedRealtime();
                if (failingSince == 0) failingSince = now;
                r.injectError = "write 返回 " + n;
                if (n == AudioTrack.ERROR_DEAD_OBJECT || now - failingSince >= INJECT_FAIL_MS) {
                    stopAsync(r, "注入中断，会议 App 已恢复真实麦克风");
                    return;
                }
                SystemClock.sleep(20);
                continue;
            }
            failingSince = 0;
            // The same frame to the user's headset; never holds up the injection.
            if (r.monitorPlaying) {
                float mv = r.monitorVolume, lv = r.listenVolume;
                for (int i = 0; i < FRAME; i++) {
                    short l = (short) ((lframe[2 * i] & 0xff) | (lframe[2 * i + 1] << 8));
                    int v = Math.round((passed ? 0 : samples[i]) * mv + l * lv);
                    mixed[i] = (short) Math.max(Short.MIN_VALUE, Math.min(Short.MAX_VALUE, v));
                }
                writeMonitor(r, mixed, (got > 0 && mv > 0) || (lgot > 0 && lv > 0));
            }
            if (got > 0) {
                r.speechFrames++;
                r.lastSpeechOut = SystemClock.elapsedRealtime();
            } else {
                r.silenceFrames++;
            }
        }
    }

    /** A microphone block for pass-through, tripled to SPEECH_RATE by linear interpolation. */
    private static void feedPass(Run r, short[] mic, int n) {
        synchronized (r) {
            if (!r.passthrough) return;
            long now = SystemClock.elapsedRealtime();
            if (now - r.passSince < PASS_SKIP_MS) return;
            short[] up = new short[n * 3];
            short prev = r.passLast;
            for (int i = 0; i < n; i++) {
                for (int k = 0; k < 3; k++) up[3 * i + k] = (short) (prev + (mic[i] - prev) * (k + 1) / 3);
                prev = mic[i];
            }
            r.passLast = prev;
            r.pass.addLast(up);
            r.passAts.addLast(now);
            // At most PASS_MAX_MS behind: drop the oldest when the writer falls behind.
            while (r.pass.size() > PASS_MAX_MS / 100) {
                r.pass.removeFirst();
                r.passAts.removeFirst();
                r.passOffset = 0;
            }
        }
    }

    /**
     * Fills frame with the user's voice from blocks that arrived PASS_DELAY_MS ago or earlier
     * (silence where the next is younger), or returns false when there is none. Each block is
     * checked, so no sample goes out sooner even when the track drains several frames at once.
     * The delay is longer than a setInject(true) takes to arrive, so a press to talk privately
     * always lands before anything said after it is passed through.
     */
    private static boolean takePass(Run r, byte[] frame) {
        synchronized (r) {
            if (!r.passthrough || !passReady(r)) return false;
            for (int i = 0; i < FRAME; i++) {
                short[] head = passReady(r) ? r.pass.peekFirst() : null;
                if (head == null) {
                    frame[2 * i] = 0;
                    frame[2 * i + 1] = 0;
                    continue;
                }
                short s = head[r.passOffset++];
                frame[2 * i] = (byte) s;
                frame[2 * i + 1] = (byte) (s >> 8);
                if (r.passOffset == head.length) {
                    r.pass.removeFirst();
                    r.passAts.removeFirst();
                    r.passOffset = 0;
                }
            }
            return true;
        }
    }

    /** The oldest pass-through block is old enough to go out (caller holds r). */
    private static boolean passReady(Run r) {
        Long at = r.passAts.peekFirst();
        return at != null && SystemClock.elapsedRealtime() - at >= PASS_DELAY_MS;
    }

    /** Drops the voice not passed through yet (caller holds r). */
    private static void clearPass(Run r) {
        r.pass.clear();
        r.passAts.clear();
        r.passOffset = 0;
    }

    /** One frame to the monitor; a silent one is skipped or doubled to keep 40 to 80 ms queued. */
    private static void writeMonitor(Run r, short[] frame, boolean speech) {
        AudioTrack m = r.monitor;
        if (r.monitorRestart) {
            r.monitorRestart = false;
            r.monitorWritten = 0;
        }
        // The head position is reset by flush (pauseMonitor) and wraps at 2^32 frames.
        long queued = r.monitorWritten - (m.getPlaybackHeadPosition() & 0xffffffffL);
        if (!speech && queued > MONITOR_HIGH) return;
        int copies = !speech && queued < MONITOR_LOW ? 2 : 1;
        for (int c = 0; c < copies; c++) {
            int n = m.write(frame, 0, FRAME, AudioTrack.WRITE_NON_BLOCKING);
            if (n > 0) r.monitorWritten += n;
            if (n < FRAME) {
                r.monitorDroppedFrames++;
                return;
            }
        }
    }

    /** Ends r from one of its own threads; stop() joins them, so it runs on a new one. */
    private void stopAsync(Run r, String reason) {
        if (activeRun() != r) return;
        new Thread(() -> end(r, reason), "voice-stop").start();
    }

    private void teardown(Run r) {
        Mixes pending;
        synchronized (r) {
            r.running = false;
            pending = r.next;
            r.next = null;
        }
        // A switch not taken over yet goes first: once the current policy is gone, recordings
        // must not reopen on it.
        if (pending != null) releaseMixes(pending);
        // Stop the track and drop the policy first: the meeting app gets the microphone back at once.
        if (r.track != null) {
            try { r.track.pause(); r.track.flush(); r.track.stop(); } catch (Throwable ignored) { }
        }
        synchronized (r.monitorLock) {
            pauseMonitor(r);
        }
        if (r.policy != null) {
            unregister(r.policy);
            r.policy = null;
        }
        closeQuietly(r.speechRead);
        closeQuietly(r.speechWriteForApp);
        closeQuietly(r.listenRead);
        closeQuietly(r.listenWriteForApp);
        closeQuietly(r.micWrite);
        closeQuietly(r.micReadForApp);
        if (r.mic != null) {
            try { r.mic.stop(); } catch (Throwable ignored) { }
        }
        if (r.far != null) {
            try { r.far.stop(); } catch (Throwable ignored) { } // unblocks a pending read()
        }
        if (r.farPolicy != null) {
            unregister(r.farPolicy);
            r.farPolicy = null;
        }
        join(r.writerThread);
        join(r.micThread);
        join(r.speechThread);
        join(r.listenThread);
        join(r.farThread);
        if (r.track != null) r.track.release();
        synchronized (r.monitorLock) {
            if (r.monitor != null) r.monitor.release();
        }
        if (r.ns != null) {
            try { r.ns.release(); } catch (Throwable ignored) { }
            r.ns = null;
        }
        if (r.mic != null) r.mic.release();
        if (r.far != null) r.far.release();
        releasePstnModeIfNeeded(r);
        // Last: another app may start injecting once this policy is gone.
        release(r);
    }

    private void push() {
        Run r = activeRun();
        if (r == null) return;
        try {
            r.listener.onStatus(statusJson(r).toString());
        } catch (Throwable t) {
            // The app is gone; the death recipient stops the session.
        }
    }

    /** Everything the app shows: our injection, our microphone, and where each recording goes. */
    JSONObject statusJson(Run r) {
        JSONObject s = new JSONObject();
        try {
            s.put("running", r.running);
            s.put("stopReason", r.stopReason);
            s.put("elapsedMs", SystemClock.elapsedRealtime() - r.startedAt);
            s.put("mode", audioManager.getMode());
            s.put("address", r.address);
            s.put("pstn", r.pstn);
            s.put("pstnPath", r.pstnPath);
            s.put("trackRate", r.trackRate);
            s.put("farRate", r.farRate);
            JSONObject inj = new JSONObject();
            inj.put("speechMs", r.speechFrames * 20);
            inj.put("speechAgoMs", r.lastSpeechOut == 0 ? -1 : SystemClock.elapsedRealtime() - r.lastSpeechOut);
            inj.put("silenceMs", r.silenceFrames * 20);
            synchronized (r) {
                inj.put("bufferedMs", r.size / 2 * 1000L / SPEECH_RATE);
                inj.put("droppedMs", r.droppedBytes / 2 * 1000L / SPEECH_RATE);
                AudioTrack track = r.track;
                if (track != null) {
                    try {
                        inj.put("underruns", track.getUnderrunCount());
                        long headFrames = track.getPlaybackHeadPosition() & 0xffffffffL;
                        int rate = r.trackRate > 0 ? r.trackRate : SPEECH_RATE;
                        inj.put("playedMs", headFrames * 1000L / rate);
                    } catch (Throwable ignored) { }
                }
            }
            inj.put("db", round(r.injectDb));
            inj.put("error", r.injectError);
            synchronized (r) {
                inj.put("on", !r.passthrough);
            }
            s.put("inject", inj);
            JSONObject mic = new JSONObject();
            mic.put("source", "VOICE_COMMUNICATION");
            mic.put("mode", r.micMode == MIC_PHONE ? "phone" : r.micMode == MIC_HEADSET ? "headset" : "auto");
            AudioDeviceInfo wanted = r.micWanted;
            mic.put("wanted", deviceName(wanted));
            mic.put("product", wanted == null ? "" : String.valueOf(wanted.getProductName()));
            AudioDeviceInfo comm = audioManager.getCommunicationDevice();
            mic.put("comm", deviceName(comm));
            // A USB or Bluetooth device may be a speakerphone (Jabra Speak, a car): its name tells.
            mic.put("commProduct", comm == null ? "" : String.valueOf(comm.getProductName()));
            mic.put("clientRate", MIC_RATE);
            if (r.mic != null && r.running) mic.put("routed", deviceName(r.mic.getRoutedDevice()));
            s.put("concurrency", concurrency());
            mic.put("db", round(r.micDb));
            mic.put("peakDb", round(r.micPeakDb));
            mic.put("zeroPct", Math.round(r.micZeroPct));
            mic.put("seconds", r.micSamples / (double) MIC_RATE);
            mic.put("error", r.micError);
            // Whether the platform offers an echo canceller effect (the Pixel's runs in the audio
            // HAL for VOICE_COMMUNICATION, which this does not show).
            mic.put("aecEffect", AcousticEchoCanceler.isAvailable());
            mic.put("nsEffect", NoiseSuppressor.isAvailable());
            JSONObject far = new JSONObject();
            far.put("ok", r.far != null && r.farError.isEmpty());
            far.put("error", r.farError);
            far.put("db", round(r.farDb));
            far.put("seconds", r.farSamples / (double) MIC_RATE);
            s.put("far", far);
            JSONObject mon = new JSONObject();
            synchronized (r.monitorLock) {
                mon.put("on", r.monitorPlaying);
                mon.put("volume", (double) r.monitorVolume);
                mon.put("listen", (double) r.listenVolume);
                mon.put("off", r.monitorOff);
                mon.put("requests", r.monitorRequests);
                AudioDeviceInfo routed = r.monitorPlaying ? r.monitor.getRoutedDevice() : null;
                mon.put("routed", deviceName(routed));
                mon.put("routedProduct", routed == null ? "" : String.valueOf(routed.getProductName()));
                if (r.monitor != null) {
                    try {
                        mon.put("underruns", r.monitor.getUnderrunCount());
                    } catch (Throwable ignored) { }
                }
            }
            mon.put("droppedMs", r.monitorDroppedFrames * 20);
            synchronized (r) {
                mon.put("listenDroppedMs", r.listenDroppedBytes / (SPEECH_RATE * 2 / 1000));
            }
            s.put("monitor", mon);
            JSONArray recs = new JSONArray();
            int session = r.mic == null || !r.running ? -1 : r.mic.getAudioSessionId();
            for (AudioRecordingConfiguration c : audioManager.getActiveRecordingConfigurations()) {
                JSONObject o = new JSONObject();
                int uid = clientUid(c);
                AudioDeviceInfo dev = c.getAudioDevice();
                boolean self = c.getClientAudioSessionId() == session;
                boolean injected = dev != null && dev.getType() == AudioDeviceInfo.TYPE_REMOTE_SUBMIX
                        && r.address != null && r.address.equals(dev.getAddress());
                o.put("uid", uid);
                o.put("pkg", clientPackage(c, uid));
                o.put("source", sourceName(c.getClientAudioSource()));
                o.put("device", deviceName(dev));
                o.put("injected", injected);
                o.put("silenced", c.isClientSilenced());
                o.put("self", self);
                recs.put(o);
                if (self) {
                    mic.put("silenced", c.isClientSilenced());
                    mic.put("device", deviceName(dev));
                    // The device side of the recording: what the headset or microphone delivers.
                    mic.put("deviceRate", c.getFormat().getSampleRate());
                }
            }
            s.put("mic", mic);
            s.put("recordings", recs);
        } catch (Exception e) {
            try { s.put("statusError", brief(e)); } catch (Exception ignored) { }
        }
        return s;
    }

    /**
     * Whether shell may record next to the meeting app's call. AudioPolicyInterfaceImpl.cpp
     * getInputForAttr: canBypassConcurrentPolicy is CAPTURE_AUDIO_OUTPUT, or, when the
     * concurrent_audio_record_bypass_permission flag is on (the permission is then defined, its
     * featureFlag in core AndroidManifest.xml), BYPASS_CONCURRENT_RECORD_AUDIO_RESTRICTION.
     */
    private JSONObject concurrency() throws org.json.JSONException {
        boolean defined;
        try {
            context.getPackageManager().getPermissionInfo(BYPASS_PERMISSION, 0);
            defined = true;
        } catch (PackageManager.NameNotFoundException e) {
            defined = false;
        }
        boolean bypass = granted(BYPASS_PERMISSION), capture = granted(CAPTURE_OUTPUT_PERMISSION);
        JSONObject o = new JSONObject();
        o.put("bypassRule", defined);
        o.put("bypassPermission", bypass);
        o.put("captureAudioOutput", capture);
        o.put("canBypass", defined ? bypass : capture);
        return o;
    }

    private boolean granted(String permission) {
        return context.checkPermission(permission, Process.myPid(), Process.myUid()) == PackageManager.PERMISSION_GRANTED;
    }

    private static double round(double v) {
        return Math.round(v * 10) / 10.0;
    }

    private static int clientUid(AudioRecordingConfiguration c) {
        try {
            // AudioRecordingConfiguration#getClientUid: @SystemApi.
            return (Integer) AudioRecordingConfiguration.class.getMethod("getClientUid").invoke(c);
        } catch (Throwable t) {
            return -1;
        }
    }

    private String clientPackage(AudioRecordingConfiguration c, int uid) {
        try {
            // AudioRecordingConfiguration#getClientPackageName: hidden.
            Object p = AudioRecordingConfiguration.class.getMethod("getClientPackageName").invoke(c);
            if (p instanceof String && !((String) p).isEmpty()) return (String) p;
        } catch (Throwable ignored) { }
        try {
            String n = context.getPackageManager().getNameForUid(uid);
            if (n != null) return n;
        } catch (Throwable ignored) { }
        return "";
    }

    private static String deviceName(AudioDeviceInfo d) {
        if (d == null) return "none";
        switch (d.getType()) {
            case AudioDeviceInfo.TYPE_BUILTIN_MIC: return "builtin_mic";
            case AudioDeviceInfo.TYPE_REMOTE_SUBMIX: return "remote_submix";
            case AudioDeviceInfo.TYPE_BLUETOOTH_SCO: return "bluetooth_sco";
            case AudioDeviceInfo.TYPE_BLE_HEADSET: return "ble_headset";
            case AudioDeviceInfo.TYPE_WIRED_HEADSET: return "wired_headset";
            case AudioDeviceInfo.TYPE_USB_HEADSET: return "usb_headset";
            case AudioDeviceInfo.TYPE_USB_DEVICE: return "usb_device";
            case AudioDeviceInfo.TYPE_BUILTIN_EARPIECE: return "builtin_earpiece";
            case AudioDeviceInfo.TYPE_BUILTIN_SPEAKER: return "builtin_speaker";
            case AudioDeviceInfo.TYPE_WIRED_HEADPHONES: return "wired_headphones";
            case AudioDeviceInfo.TYPE_BLUETOOTH_A2DP: return "bluetooth_a2dp";
            case AudioDeviceInfo.TYPE_HEARING_AID: return "hearing_aid";
            default: return "type_" + d.getType();
        }
    }

    private static String sourceName(int s) {
        switch (s) {
            case MediaRecorder.AudioSource.DEFAULT: return "DEFAULT";
            case MediaRecorder.AudioSource.MIC: return "MIC";
            case MediaRecorder.AudioSource.CAMCORDER: return "CAMCORDER";
            case MediaRecorder.AudioSource.VOICE_RECOGNITION: return "VOICE_RECOGNITION";
            case MediaRecorder.AudioSource.VOICE_COMMUNICATION: return "VOICE_COMMUNICATION";
            case MediaRecorder.AudioSource.UNPROCESSED: return "UNPROCESSED";
            case MediaRecorder.AudioSource.VOICE_PERFORMANCE: return "VOICE_PERFORMANCE";
            case 8: return "REMOTE_SUBMIX";
            case 1999: return "HOTWORD";
            default: return String.valueOf(s);
        }
    }

    private static double db(double amplitude) {
        return amplitude <= 0 ? -120 : 20 * Math.log10(amplitude / 32768.0);
    }

    /** Synchronous unregister (AudioManager#unregisterAudioPolicy, hidden), falling back to async. */
    private void unregister(AudioPolicy p) {
        try {
            AudioManager.class.getMethod("unregisterAudioPolicy", AudioPolicy.class).invoke(audioManager, p);
        } catch (Throwable t) {
            try {
                audioMethod("unregisterAudioPolicyAsyncStatic").invoke(null, p);
            } catch (Throwable ignored) { }
        }
    }

    private static Method audioMethod(String name) throws NoSuchMethodException {
        Method m = AudioManager.class.getDeclaredMethod(name, AudioPolicy.class);
        m.setAccessible(true);
        return m;
    }

    private static void join(Thread t) {
        if (t == null || t == Thread.currentThread()) return;
        try { t.join(2000); } catch (InterruptedException ignored) { }
    }

    private static void closeQuietly(ParcelFileDescriptor p) {
        if (p == null) return;
        try { p.close(); } catch (IOException ignored) { }
    }

    private static Bundle error(Bundle out, String message) {
        out.putString("error", message);
        return out;
    }

    static String brief(Throwable t) {
        Throwable c = t instanceof java.lang.reflect.InvocationTargetException && t.getCause() != null ? t.getCause() : t;
        String m = c.getMessage();
        return c.getClass().getSimpleName() + (m == null ? "" : ": " + m);
    }

    /**
     * Strictly read-only capability probe for PSTN call audio redirection and telephony devices
     * from the Shizuku shell process (uid 2000). Never switches audio mode, opens streams, or
     * touches calls.
     */
    public String probePstn() {
        JSONObject out = new JSONObject();
        try {
            out.put("ok", true);
            out.put("uid", Process.myUid());
            out.put("pid", Process.myPid());
            out.put("model", android.os.Build.MODEL);
            out.put("release", android.os.Build.VERSION.RELEASE);
            out.put("sdk", android.os.Build.VERSION.SDK_INT);
            out.put("buildId", android.os.Build.ID);

            String[] permNames = {
                "android.permission.CALL_AUDIO_INTERCEPTION",
                "android.permission.MODIFY_AUDIO_ROUTING",
                "android.permission.CAPTURE_AUDIO_OUTPUT",
                "android.permission.CAPTURE_VOICE_COMMUNICATION_OUTPUT",
                "android.permission.MODIFY_PHONE_STATE",
                "android.permission.CONTROL_INCALL_EXPERIENCE",
                BYPASS_PERMISSION,
            };
            JSONObject perms = new JSONObject();
            for (String p : permNames) {
                perms.put(p.substring(p.lastIndexOf('.') + 1), granted(p));
            }
            out.put("permissions", perms);

            AudioManager am = new ShellContext(context).getSystemService(AudioManager.class);
            if (am == null) am = this.audioManager;
            out.put("currentAudioMode", am != null ? am.getMode() : -999);

            // Check MODE_CALL_REDIRECT constant.
            try {
                java.lang.reflect.Field f = AudioManager.class.getField("MODE_CALL_REDIRECT");
                out.put("modeCallRedirectConst", f.getInt(null));
            } catch (Throwable t) {
                out.put("modeCallRedirectConst", JSONObject.NULL);
                out.put("modeCallRedirectError", brief(t));
            }

            // Check isPstnCallAudioInterceptable().
            Boolean interceptable = null;
            String interceptableErr = null;
            if (am != null) {
                try {
                    Method m = AudioManager.class.getMethod("isPstnCallAudioInterceptable");
                    Object r = m.invoke(am);
                    if (r instanceof Boolean) interceptable = (Boolean) r;
                } catch (Throwable t) {
                    interceptableErr = brief(t);
                }
            }
            out.put("isPstnCallAudioInterceptable", interceptable == null ? JSONObject.NULL : interceptable);
            if (interceptableErr != null) out.put("isPstnCallAudioInterceptableError", interceptableErr);

            // Check presence of Android 13+ call downlink/uplink methods (plus list exact matching signatures).
            boolean hasDownlinkApi = false;
            boolean hasUplinkApi = false;
            JSONArray matchedCallApis = new JSONArray();
            for (Method m : AudioManager.class.getDeclaredMethods()) {
                String mn = m.getName();
                if (mn.contains("CallDownlink") || mn.contains("CallUplink") || mn.contains("PstnCall") || mn.contains("CallRedirect")) {
                    matchedCallApis.put(mn + "(" + m.getParameterCount() + ")");
                    if (mn.equals("getCallDownlinkExtractionAudioRecord")) hasDownlinkApi = true;
                    if (mn.equals("getCallUplinkInjectionAudioTrack")) hasUplinkApi = true;
                }
            }
            out.put("hasDownlinkExtractionApi", hasDownlinkApi);
            out.put("hasUplinkInjectionApi", hasUplinkApi);
            out.put("matchedCallApis", matchedCallApis);

            // Enumerate TYPE_TELEPHONY (18) input & output devices (read-only).
            JSONArray telephonySinks = new JSONArray();
            JSONArray telephonySources = new JSONArray();
            if (am != null) {
                AudioDeviceInfo[] devs = am.getDevices(AudioManager.GET_DEVICES_ALL);
                for (AudioDeviceInfo d : devs) {
                    if (d.getType() != AudioDeviceInfo.TYPE_TELEPHONY) continue;
                    JSONObject item = new JSONObject();
                    item.put("id", d.getId());
                    item.put("address", d.getAddress() == null ? "" : d.getAddress());
                    item.put("product", d.getProductName() == null ? "" : d.getProductName().toString());
                    JSONArray rates = new JSONArray();
                    for (int r : d.getSampleRates()) rates.put(r);
                    item.put("sampleRates", rates);
                    JSONArray ch = new JSONArray();
                    for (int c : d.getChannelCounts()) ch.put(c);
                    item.put("channelCounts", ch);
                    if (d.isSink()) telephonySinks.put(item);
                    if (d.isSource()) telephonySources.put(item);
                }
            }
            out.put("telephonySinks", telephonySinks);
            out.put("telephonySources", telephonySources);

            // Read-only visibility check of /dev/snd (never opens any node).
            JSONObject snd = new JSONObject();
            java.io.File sndDir = new java.io.File("/dev/snd");
            java.io.File[] sndFiles = sndDir.listFiles();
            int pcmCount = 0, pcmWritable = 0, ctrlCount = 0, ctrlWritable = 0;
            if (sndFiles != null) {
                for (java.io.File f : sndFiles) {
                    String n = f.getName();
                    if (n.startsWith("pcm")) {
                        pcmCount++;
                        if (f.canWrite()) pcmWritable++;
                    } else if (n.startsWith("control")) {
                        ctrlCount++;
                        if (f.canWrite()) ctrlWritable++;
                    }
                }
            }
            snd.put("listed", sndFiles != null);
            snd.put("pcmTotal", pcmCount);
            snd.put("pcmWritable", pcmWritable);
            snd.put("controlTotal", ctrlCount);
            snd.put("controlWritable", ctrlWritable);
            out.put("devSnd", snd);

            boolean hasCallAudioPerm = perms.optBoolean("CALL_AUDIO_INTERCEPTION", false);
            boolean path1Ready = Boolean.TRUE.equals(interceptable) && hasCallAudioPerm && hasDownlinkApi && hasUplinkApi;
            boolean path2Ready = telephonySinks.length() > 0 && granted("android.permission.MODIFY_AUDIO_ROUTING");
            boolean path3Ready = pcmWritable > 0 && ctrlWritable > 0;

            StringBuilder summary = new StringBuilder();
            summary.append("设备: ").append(android.os.Build.MODEL)
                   .append(" (Android ").append(android.os.Build.VERSION.RELEASE)
                   .append(" / API ").append(android.os.Build.VERSION.SDK_INT)
                   .append(" / ").append(android.os.Build.ID).append(")\n");
            summary.append("进程 UID: ").append(Process.myUid()).append("\n");
            summary.append("1. 系统电话重定向 (LynxVOIP 主路径): ")
                   .append(path1Ready ? "可用" : "不可用")
                   .append(" [interceptable=").append(interceptable)
                   .append(", perm=").append(hasCallAudioPerm)
                   .append(", api=").append(hasDownlinkApi && hasUplinkApi)
                   .append(interceptableErr != null ? ", err=" + interceptableErr : "")
                   .append("]\n");
            summary.append("2. TYPE_TELEPHONY 框架音轨 (备选): ")
                   .append(path2Ready ? "有设备" : "无设备")
                   .append(" [sinks=").append(telephonySinks.length())
                   .append(", sources=").append(telephonySources.length())
                   .append(", routingPerm=").append(perms.optBoolean("MODIFY_AUDIO_ROUTING", false))
                   .append("]\n");
            summary.append("3. 原生 ALSA /dev/snd (驱动直送): ")
                   .append(path3Ready ? "可写" : "不可写")
                   .append(" [pcmW=").append(pcmWritable).append("/").append(pcmCount)
                   .append(", ctrlW=").append(ctrlWritable).append("/").append(ctrlCount).append("]");
            out.put("summary", summary.toString());
        } catch (Throwable t) {
            try {
                out.put("ok", false);
                out.put("error", brief(t));
            } catch (Exception ignored) { }
        }
        return out.toString();
    }

    /**
     * Attributes the policy, track and microphone record to shell. Under Shizuku the process is set
     * up with ActivityThread.systemMain(), whose default attribution (uid 2000, package "android")
     * Android 16+ audioserver rejects; uid 2000's only valid package is com.android.shell.
     */
    private static final class ShellContext extends ContextWrapper {
        ShellContext(Context base) { super(base); }

        @Override
        public AttributionSource getAttributionSource() {
            return new AttributionSource.Builder(Process.myUid())
                    .setPid(Process.myPid())
                    .setPackageName("com.android.shell")
                    .build();
        }
    }
}
