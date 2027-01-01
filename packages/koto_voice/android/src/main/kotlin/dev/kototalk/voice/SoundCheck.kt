package dev.kototalk.voice

import android.Manifest
import android.content.Context
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.AudioTrack
import android.media.MediaRecorder
import android.os.Build
import android.os.SystemClock
import kotlin.math.max

/**
 * 试音: one sentence from the phone's microphone with this app's own RECORD_AUDIO (MIC, 16 kHz
 * mono PCM16, streamed to Dart in 100 ms "check" events), then its Japanese played back to the
 * user. Nothing goes through Shizuku, so no meeting app's recording gets any of it.
 *
 * Playback is USAGE_ASSISTANCE_ACCESSIBILITY with ALLOW_CAPTURE_BY_NONE, like the self-monitor:
 * no loopback capture (实时字幕, screen recording) matches a player with AUDIO_FLAG_NO_SYSTEM_CAPTURE
 * (AudioPolicyMix.cpp mixMatch). A microphone still hears the phone's speaker, so while another app
 * records it does not play there and says why.
 */
class SoundCheck(private val context: Context, private val emit: (Map<String, Any?>) -> Unit) {
    companion object {
        const val RATE = 16000
        /** One sentence; stops by itself after this. */
        const val MAX_MS = 15_000L
        /** Silenced this long (another app has the microphone): stop and say so. */
        const val SILENCED_MS = 1000
        /** MediaRecorder.AudioSource.REMOTE_SUBMIX and HOTWORD (@SystemApi). */
        private const val REMOTE_SUBMIX = 8
        private const val HOTWORD = 1999
    }

    private val audio = context.getSystemService(AudioManager::class.java)
    @Volatile private var recording = false
    private var thread: Thread? = null
    @Volatile private var stopPlay = false

    /** Null when recording started, otherwise why not.
     *  [ambient] uses VOICE_RECOGNITION (minimal hardware suppression) so distant
     *  speakers in face-to-face meetings remain clear; otherwise VOICE_COMMUNICATION
     *  for close-field headset capture. */
    fun record(ambient: Boolean = false): String? {
        if (recording) return "已经在听"
        if (context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) != PackageManager.PERMISSION_GRANTED) {
            return "需要麦克风权限"
        }
        val source = if (ambient) MediaRecorder.AudioSource.VOICE_RECOGNITION else MediaRecorder.AudioSource.VOICE_COMMUNICATION
        val min = AudioRecord.getMinBufferSize(RATE, AudioFormat.CHANNEL_IN_MONO, AudioFormat.ENCODING_PCM_16BIT)
        val rec = try {
            AudioRecord(source, RATE, AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT, max(min, RATE))
        } catch (e: SecurityException) {
            return "需要麦克风权限"
        }
        if (rec.state != AudioRecord.STATE_INITIALIZED) {
            rec.release()
            return "麦克风打不开，可能正被其他 App 占用"
        }
        recording = true
        rec.startRecording()
        thread = Thread({ loop(rec) }, "sound-check").also { it.start() }
        return null
    }

    /** Ends the recording; the loop then emits "recorded" (or the error it hit). */
    fun stop() {
        recording = false
        thread?.join(2000)
        thread = null
    }

    private fun loop(rec: AudioRecord) {
        val buf = ByteArray(RATE / 10 * 2)
        var bytes = 0L
        var silencedMs = 0
        var error: String? = null
        try {
            while (recording) {
                val n = rec.read(buf, 0, buf.size)
                if (n < 0) { error = "麦克风读取出错（$n）"; break }
                if (n == 0) continue
                // A call (or another app with priority) has the microphone: this one gets zeros.
                silencedMs = if (rec.activeRecordingConfiguration?.isClientSilenced == true) silencedMs + n * 500 / RATE else 0
                if (silencedMs >= SILENCED_MS) { error = silencedReason(); break }
                emit(mapOf("event" to "check", "state" to "audio", "pcm" to buf.copyOf(n)))
                bytes += n
                if (bytes * 500 / RATE >= MAX_MS) break
            }
        } finally {
            recording = false
            rec.stop()
            rec.release()
        }
        emit(if (error != null) mapOf("event" to "check", "state" to "error", "message" to error)
             else mapOf("event" to "check", "state" to "recorded"))
    }

    /** Android silences other apps' recordings during a call ("Sharing audio input": voice call + ordinary app). */
    private fun silencedReason(): String {
        val mode = audio.mode
        return if (mode == AudioManager.MODE_IN_COMMUNICATION || mode == AudioManager.MODE_IN_CALL) {
            "正在通话或开会，系统不让其他 App 同时录音。离开会议后再试音"
        } else {
            "录到的是静音：麦克风正被其他 App 占用，先停止那边的录音"
        }
    }

    private val attributes = AudioAttributes.Builder()
        .setUsage(AudioAttributes.USAGE_ASSISTANCE_ACCESSIBILITY)
        .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
        .setAllowedCapturePolicy(AudioAttributes.ALLOW_CAPTURE_BY_NONE)
        .build()

    /**
     * Plays PCM16 mono at [rate] to the user and returns when it has played: "played", "device"
     * (where it played, VoiceEngine's device codes), "product"; or "played" false and "reason".
     */
    fun play(pcm: ByteArray, rate: Int): Map<String, Any?> {
        val planned = plannedOutput()
        if (isPhoneOutput(planned) && audio.activeRecordingConfigurations.any { hearsSpeaker(it.clientAudioSource) }) {
            return mapOf("played" to false, "device" to deviceName(planned),
                "reason" to "另一个 App 正在录音，手机外放的日语会被它录进去。戴上耳机再试，或先停止那边的录音")
        }
        stopPlay = false
        val track = AudioTrack.Builder()
            .setAudioAttributes(attributes)
            .setAudioFormat(AudioFormat.Builder().setSampleRate(rate)
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT).setChannelMask(AudioFormat.CHANNEL_OUT_MONO).build())
            .setBufferSizeInBytes(max(AudioTrack.getMinBufferSize(rate, AudioFormat.CHANNEL_OUT_MONO,
                AudioFormat.ENCODING_PCM_16BIT), rate / 5 * 2))
            .setTransferMode(AudioTrack.MODE_STREAM)
            .build()
        var routed: AudioDeviceInfo? = null
        try {
            track.play()
            val total = pcm.size - pcm.size % 2
            val step = rate / 10 * 2
            var at = 0
            while (at < total && !stopPlay) {
                val n = track.write(pcm, at, minOf(step, total - at), AudioTrack.WRITE_BLOCKING)
                if (n < 0) break
                at += n
                if (routed == null) routed = track.routedDevice
            }
            // Let what was written drain before releasing.
            val frames = at / 2
            val until = SystemClock.elapsedRealtime() + 2000
            while (!stopPlay && track.playbackHeadPosition < frames && SystemClock.elapsedRealtime() < until) {
                SystemClock.sleep(20)
            }
            if (routed == null) routed = track.routedDevice
            track.stop()
        } finally {
            track.release()
        }
        val d = routed ?: planned
        // The phone's own speaker reports the phone's model as its product: name the type instead.
        return mapOf("played" to true, "device" to deviceName(d),
            "product" to (if (isPhoneOutput(d)) "" else d?.productName?.toString() ?: ""))
    }

    fun playStop() { stopPlay = true }

    /**
     * Whether a recording with this source hears the phone's speaker. Not REMOTE_SUBMIX: loopback
     * captures (实时字幕, our own far end, MediaProjection) record the playback mix through an
     * AudioPolicy sink whose preset is REMOTE_SUBMIX (AudioPolicy.createAudioRecordSink), and
     * this player opts out of them. Not HOTWORD: an always-on hotword listener keeps nothing.
     */
    private fun hearsSpeaker(source: Int): Boolean =
        source != REMOTE_SUBMIX && source != HOTWORD

    /** Where the system will play [attributes] now; before Android 13, a guess from what is connected. */
    private fun plannedOutput(): AudioDeviceInfo? {
        if (Build.VERSION.SDK_INT >= 33) return audio.getAudioDevicesForAttributes(attributes).firstOrNull()
        val outs = audio.getDevices(AudioManager.GET_DEVICES_OUTPUTS)
        return outs.firstOrNull { !isPhoneOutput(it) && it.type != AudioDeviceInfo.TYPE_TELEPHONY }
            ?: outs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER }
    }

    /** The phone's own speaker or earpiece: what a microphone hears. Unknown counts as the phone. */
    private fun isPhoneOutput(d: AudioDeviceInfo?): Boolean {
        if (d == null) return true
        val t = d.type
        return t == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER || t == AudioDeviceInfo.TYPE_BUILTIN_EARPIECE ||
            t == AudioDeviceInfo.TYPE_BUILTIN_SPEAKER_SAFE
    }

    private fun deviceName(d: AudioDeviceInfo?): String = when (d?.type) {
        null -> "none"
        AudioDeviceInfo.TYPE_BUILTIN_SPEAKER, AudioDeviceInfo.TYPE_BUILTIN_SPEAKER_SAFE -> "builtin_speaker"
        AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "builtin_earpiece"
        AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "bluetooth_sco"
        AudioDeviceInfo.TYPE_BLE_HEADSET -> "ble_headset"
        AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "bluetooth_a2dp"
        AudioDeviceInfo.TYPE_WIRED_HEADSET -> "wired_headset"
        AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "wired_headphones"
        AudioDeviceInfo.TYPE_USB_HEADSET -> "usb_headset"
        AudioDeviceInfo.TYPE_USB_DEVICE -> "usb_device"
        AudioDeviceInfo.TYPE_HEARING_AID -> "hearing_aid"
        else -> "type_${d.type}"
    }
}
