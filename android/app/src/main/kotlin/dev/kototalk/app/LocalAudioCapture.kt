package dev.kototalk.app

import android.annotation.SuppressLint
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioDeviceCallback
import android.media.AudioDeviceInfo
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioPlaybackCaptureConfiguration
import android.media.AudioRecord
import android.media.AudioRecordingConfiguration
import android.media.MediaRecorder
import android.media.projection.MediaProjection
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import dev.kototalk.callaudio.VoiceEngine
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import org.json.JSONObject

/**
 * Self-contained zero-Shizuku audio capture emitting 100 ms blocks
 * (3200 bytes mic + 3200 bytes far-end playback = 6400 bytes), matching
 * VoiceEngine's exact wire format expected by Dart's `AudioBlock.split`.
 *
 * Key production invariants (aligned with Voxt Capture.swift & DSP architecture):
 *  - `THREAD_PRIORITY_URGENT_AUDIO` capture thread
 *  - DC-settled 80 Hz HPF ONLY before VAD (leveling runs post-VAD in Dart)
 *  - `AudioRecordingCallback` tracks `isClientSilenced` so OS silencing never
 *    burns recovery retries or tears down a healthy background `AudioRecord`
 *  - Multi-attempt recovery (3 attempts with backoff, reset after 5 s healthy audio)
 *    on `ERROR_DEAD_OBJECT`, sustained zero-reads (1.5 s), or non-silenced zero-frames
 *    with `VOICE_RECOGNITION -> MIC` fallback for OEMs
 *  - Dynamic `contextProvider` so `CallAccessibilityService` is never leaked if disabled
 *  - `AudioDeviceCallback` + real headset/speaker `status` JSON updates
 *  - `MediaProjection.Callback` updates `farOk = false` if OS revokes内录
 */
class LocalAudioCapture(
    private val appContext: Context,
    private val contextProvider: () -> Context,
    private val micMode: Int = VoiceEngine.MIC_AUTO,
    private val projection: MediaProjection? = null,
    private val onBlock: (ByteArray) -> Unit,
    private val onError: (String) -> Unit,
    private val onStatus: (String) -> Unit = {},
    private val onDiag: (String, Map<String, String>) -> Unit = { _, _ -> },
) {
    private val running = AtomicBoolean(false)
    private val recordLock = Any()
    private val teardownExec = Executors.newSingleThreadExecutor()
    private var thread: Thread? = null
    @Volatile private var micRecord: AudioRecord? = null
    @Volatile private var farRecord: AudioRecord? = null
    @Volatile private var activeSource = MediaRecorder.AudioSource.VOICE_RECOGNITION
    @Volatile private var clientSilenced = false
    @Volatile private var farEnabled = false
    private val frontEnd = LocalAudioFrontEnd(sampleRate = SAMPLE_RATE)
    private val audioManager = appContext.getSystemService(AudioManager::class.java)
    private val mainHandler = Handler(Looper.getMainLooper())

    private val recordingCallback = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
        object : AudioManager.AudioRecordingCallback() {
            override fun onRecordingConfigChanged(configs: List<AudioRecordingConfiguration>) {
                val rec = micRecord ?: return
                val sessionId = rec.audioSessionId
                val mine = configs.firstOrNull { it.clientAudioSessionId == sessionId } ?: return
                val nowSilenced = mine.isClientSilenced
                if (nowSilenced != clientSilenced) {
                    clientSilenced = nowSilenced
                    onDiag(
                        if (nowSilenced) "client_silenced" else "client_unsilenced",
                        mapOf("source" to sourceName(activeSource), "route" to routeLabel(rec)),
                    )
                    emitStatus(rec)
                }
            }
        }
    } else null

    private val deviceCallback = object : AudioDeviceCallback() {
        override fun onAudioDevicesAdded(addedDevices: Array<out AudioDeviceInfo>) {
            val rec = micRecord
            if (rec != null) {
                applyPreferredMic(rec)
                emitStatus(rec)
            }
        }

        override fun onAudioDevicesRemoved(removedDevices: Array<out AudioDeviceInfo>) {
            val rec = micRecord
            if (rec != null) {
                applyPreferredMic(rec)
                emitStatus(rec)
            }
        }
    }

    private val projectionCallback = object : MediaProjection.Callback() {
        override fun onStop() {
            farEnabled = false
            synchronized(recordLock) {
                try { farRecord?.stop() } catch (_: Exception) {}
                try { farRecord?.release() } catch (_: Exception) {}
                farRecord = null
            }
            onDiag("projection_stopped", emptyMap())
            emitStatus(micRecord)
        }
    }

    private fun sourceName(src: Int): String = when (src) {
        MediaRecorder.AudioSource.MIC -> "MIC"
        MediaRecorder.AudioSource.VOICE_RECOGNITION -> "VOICE_RECOGNITION"
        else -> "$src"
    }

    private fun pickPreferredInput(): AudioDeviceInfo? {
        val am = audioManager ?: return null
        val inputs = am.getDevices(AudioManager.GET_DEVICES_INPUTS)
        return when (micMode) {
            VoiceEngine.MIC_PHONE -> inputs.firstOrNull { it.type == AudioDeviceInfo.TYPE_BUILTIN_MIC }
            VoiceEngine.MIC_HEADSET -> inputs.firstOrNull {
                it.type == AudioDeviceInfo.TYPE_BLUETOOTH_SCO ||
                    it.type == AudioDeviceInfo.TYPE_BLE_HEADSET ||
                    it.type == AudioDeviceInfo.TYPE_WIRED_HEADSET ||
                    it.type == AudioDeviceInfo.TYPE_USB_HEADSET ||
                    it.type == AudioDeviceInfo.TYPE_USB_DEVICE
            }
            else -> null
        }
    }

    private fun applyPreferredMic(rec: AudioRecord) {
        try {
            rec.preferredDevice = pickPreferredInput()
        } catch (_: Exception) {
        }
    }

    private fun commRoute(rec: AudioRecord?): Pair<String, String> {
        val dev = try {
            rec?.routedDevice
        } catch (_: Exception) {
            null
        }
        val type = dev?.type ?: AudioDeviceInfo.TYPE_UNKNOWN
        val product = dev?.productName?.toString().orEmpty()
        val label = when (type) {
            AudioDeviceInfo.TYPE_BLUETOOTH_SCO -> "bt_sco"
            AudioDeviceInfo.TYPE_BLUETOOTH_A2DP -> "bt_a2dp"
            AudioDeviceInfo.TYPE_BLE_HEADSET -> "ble_headset"
            AudioDeviceInfo.TYPE_WIRED_HEADSET -> "wired_headset"
            AudioDeviceInfo.TYPE_WIRED_HEADPHONES -> "wired_headphones"
            AudioDeviceInfo.TYPE_USB_HEADSET -> "usb_headset"
            AudioDeviceInfo.TYPE_USB_DEVICE -> "usb_device"
            AudioDeviceInfo.TYPE_HEARING_AID -> "hearing_aid"
            AudioDeviceInfo.TYPE_BUILTIN_EARPIECE -> "builtin_earpiece"
            else -> "builtin_speaker"
        }
        return label to product
    }

    private fun emitStatus(rec: AudioRecord?) {
        val (comm, product) = commRoute(rec)
        val json = JSONObject(
            mapOf(
                "running" to running.get(),
                "far" to mapOf("ok" to farEnabled),
                "mic" to mapOf(
                    "comm" to comm,
                    "commProduct" to product,
                    "silenced" to clientSilenced,
                    "source" to sourceName(activeSource),
                ),
                "recordings" to emptyList<Any>(),
            ),
        ).toString()
        onStatus(json)
    }

    @SuppressLint("MissingPermission")
    private fun openMicRecord(bufBytes: Int, source: Int): Pair<AudioRecord?, String?> {
        val ctx = contextProvider()
        val mic = try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                val fmt = AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(SAMPLE_RATE)
                    .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                    .build()
                AudioRecord.Builder()
                    .setContext(ctx)
                    .setAudioSource(source)
                    .setAudioFormat(fmt)
                    .setBufferSizeInBytes(bufBytes)
                    .build()
            } else {
                AudioRecord(
                    source,
                    SAMPLE_RATE,
                    AudioFormat.CHANNEL_IN_MONO,
                    AudioFormat.ENCODING_PCM_16BIT,
                    bufBytes,
                )
            }
        } catch (e: Exception) {
            return null to "无法打开麦克风：${e.message}"
        }
        if (mic.state != AudioRecord.STATE_INITIALIZED) {
            mic.release()
            return null to "麦克风初始化失败"
        }
        applyPreferredMic(mic)
        return mic to null
    }

    private fun routeLabel(rec: AudioRecord?): String {
        val (comm, product) = commRoute(rec)
        return if (product.isEmpty()) comm else "$comm:$product"
    }

    @SuppressLint("MissingPermission")
    fun start(): String? {
        if (running.get()) return null
        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) return "设备不支持 16 kHz 单声道录音"
        val bufBytes = maxOf(minBuf * 2, BLOCK_BYTES * 4)

        var chosenSource = MediaRecorder.AudioSource.VOICE_RECOGNITION
        var (mic, micErr) = openMicRecord(bufBytes, chosenSource)
        if (mic == null) {
            // OEM fallback: try plain AudioSource.MIC when VOICE_RECOGNITION is held/rejected.
            chosenSource = MediaRecorder.AudioSource.MIC
            val fb = openMicRecord(bufBytes, chosenSource)
            mic = fb.first
            micErr = fb.second
        }
        if (mic == null) {
            onDiag("capture_error", mapOf("stage" to "open_mic", "reason" to (micErr ?: "unknown")))
            return micErr
        }
        activeSource = chosenSource

        var far: AudioRecord? = null
        if (projection != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            try {
                projection.registerCallback(projectionCallback, mainHandler)
                val cfg = AudioPlaybackCaptureConfiguration.Builder(projection)
                    .addMatchingUsage(AudioAttributes.USAGE_MEDIA)
                    .addMatchingUsage(AudioAttributes.USAGE_GAME)
                    .addMatchingUsage(AudioAttributes.USAGE_UNKNOWN)
                    .build()
                val fmt = AudioFormat.Builder()
                    .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                    .setSampleRate(SAMPLE_RATE)
                    .setChannelMask(AudioFormat.CHANNEL_IN_MONO)
                    .build()
                val rec = AudioRecord.Builder()
                    .setAudioFormat(fmt)
                    .setBufferSizeInBytes(bufBytes)
                    .setAudioPlaybackCaptureConfig(cfg)
                    .build()
                if (rec.state == AudioRecord.STATE_INITIALIZED) {
                    far = rec
                } else {
                    rec.release()
                }
            } catch (_: Exception) {
                far = null
            }
        }
        farEnabled = far != null

        synchronized(recordLock) {
            micRecord = mic
            farRecord = far
        }
        try {
            mic.startRecording()
            if (mic.recordingState != AudioRecord.RECORDSTATE_RECORDING) {
                throw IllegalStateException("AudioRecord 未进入录音状态")
            }
            far?.startRecording()
        } catch (e: Exception) {
            onDiag("capture_error", mapOf("stage" to "start_recording", "reason" to (e.message ?: "unknown")))
            stopSync()
            return "启动录音失败：${e.message}"
        }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && recordingCallback != null) {
            try {
                audioManager?.registerAudioRecordingCallback(recordingCallback, mainHandler)
            } catch (_: Exception) {
            }
        }
        try {
            audioManager?.registerAudioDeviceCallback(deviceCallback, mainHandler)
        } catch (_: Exception) {
        }

        running.set(true)
        frontEnd.reset()
        var lastRoute = routeLabel(mic)
        emitStatus(mic)
        onDiag(
            "capture_started",
            mapOf(
                "audioSource" to sourceName(activeSource),
                "micMode" to "$micMode",
                "minBuf" to "$minBuf",
                "bufBytes" to "$bufBytes",
                "farEnabled" to "$farEnabled",
                "route" to lastRoute,
            ),
        )

        thread = Thread({
            try {
                Process.setThreadPriority(Process.THREAD_PRIORITY_URGENT_AUDIO)
            } catch (_: Exception) {
            }
            val micBuf = ByteArray(BLOCK_BYTES)
            val farBuf = ByteArray(BLOCK_BYTES)
            var totalBlocks = 0L
            var totalZeroBlocks = 0L
            var consecutiveZeroBlocks = 0
            var healthyNonZeroStreak = 0
            var incidentRecoveries = 0
            var totalRecoveries = 0
            var persistsReported = false
            var activeMic: AudioRecord = mic

            fun recoverMic(reasonStage: String): Boolean {
                if (incidentRecoveries >= MAX_INCIDENT_RECOVERIES) return false
                val delayMs = RECOVERY_BACKOFF_MS.getOrElse(incidentRecoveries) { 1500L }
                incidentRecoveries++
                totalRecoveries++
                onDiag(
                    reasonStage,
                    mapOf(
                        "attempt" to "$incidentRecoveries",
                        "source" to sourceName(activeSource),
                        "route" to lastRoute,
                    ),
                )
                synchronized(recordLock) {
                    try { activeMic.stop() } catch (_: Exception) {}
                    try { activeMic.release() } catch (_: Exception) {}
                    if (micRecord === activeMic) micRecord = null
                }
                if (!running.get()) return false
                try {
                    Thread.sleep(delayMs)
                } catch (_: InterruptedException) {
                    return false
                }
                if (!running.get()) return false

                // Alternate source on retry 2+ to escape OEM VOICE_RECOGNITION hijacks.
                val nextSource = if (activeSource == MediaRecorder.AudioSource.VOICE_RECOGNITION) {
                    MediaRecorder.AudioSource.MIC
                } else {
                    MediaRecorder.AudioSource.VOICE_RECOGNITION
                }
                var (reopened, _) = openMicRecord(bufBytes, nextSource)
                var pickedSource = nextSource
                if (reopened == null) {
                    val alt = openMicRecord(bufBytes, activeSource)
                    reopened = alt.first
                    pickedSource = activeSource
                }
                if (reopened == null) {
                    onDiag("capture_error", mapOf("stage" to "recover_open_failed", "route" to lastRoute))
                    return false
                }

                var started = false
                synchronized(recordLock) {
                    if (!running.get()) {
                        try { reopened.release() } catch (_: Exception) {}
                    } else {
                        try {
                            reopened.startRecording()
                            if (reopened.recordingState == AudioRecord.RECORDSTATE_RECORDING) {
                                micRecord = reopened
                                activeMic = reopened
                                activeSource = pickedSource
                                started = true
                            } else {
                                try { reopened.release() } catch (_: Exception) {}
                                micRecord = null
                            }
                        } catch (_: Exception) {
                            try { reopened.release() } catch (_: Exception) {}
                            micRecord = null
                        }
                    }
                }
                if (!started) {
                    if (running.get()) {
                        onDiag("capture_error", mapOf("stage" to "recover_start_failed", "route" to lastRoute))
                    }
                    return false
                }
                frontEnd.reset()
                consecutiveZeroBlocks = 0
                healthyNonZeroStreak = 0
                lastRoute = routeLabel(reopened)
                emitStatus(reopened)
                return true
            }

            try {
                while (running.get()) {
                    val gotMic = readExact(activeMic, micBuf)
                    if (gotMic < 0) {
                        if (!running.get()) break
                        if (gotMic == AudioRecord.ERROR_DEAD_OBJECT && recoverMic("dead_object_recover")) {
                            continue
                        }
                        onDiag("capture_error", mapOf("stage" to "read", "code" to "$gotMic"))
                        onError("麦克风读取中断")
                        break
                    }
                    if (gotMic < BLOCK_BYTES) {
                        if (!running.get()) break
                        if (recoverMic("zero_reads_recover")) {
                            continue
                        }
                        onDiag("capture_error", mapOf("stage" to "zero_reads", "got" to "$gotMic"))
                        onError("麦克风没有返回音频数据")
                        break
                    }

                    frontEnd.processInPlace(micBuf)
                    totalBlocks++

                    // Track hardware route switches (e.g. speaker <-> Bluetooth SCO).
                    if (totalBlocks % 20L == 0L) {
                        val r = routeLabel(activeMic)
                        if (r != lastRoute) {
                            onDiag("route_changed", mapOf("from" to lastRoute, "to" to r))
                            lastRoute = r
                            emitStatus(activeMic)
                        }
                    }

                    // Watchdog: only trigger recovery on strict raw zeros when OS is NOT
                    // reporting clientSilenced (prevents burning retries during other calls).
                    if (frontEnd.lastRawPeakAbs < 2) {
                        totalZeroBlocks++
                        healthyNonZeroStreak = 0
                        if (!clientSilenced) {
                            consecutiveZeroBlocks++
                            if (consecutiveZeroBlocks >= 30) {
                                if (!recoverMic("zero_gated_recover") && !persistsReported) {
                                    persistsReported = true
                                    onDiag(
                                        "zero_gated_persists",
                                        mapOf(
                                            "zeroBlocks" to "$consecutiveZeroBlocks",
                                            "source" to sourceName(activeSource),
                                            "route" to lastRoute,
                                        ),
                                    )
                                }
                            }
                        }
                    } else {
                        consecutiveZeroBlocks = 0
                        persistsReported = false
                        healthyNonZeroStreak++
                        if (healthyNonZeroStreak >= 50) {
                            incidentRecoveries = 0
                        }
                    }

                    val activeFar = farRecord
                    if (activeFar != null && farEnabled) {
                        val gotFar = activeFar.read(farBuf, 0, BLOCK_BYTES, AudioRecord.READ_NON_BLOCKING)
                        if (gotFar < BLOCK_BYTES) {
                            val start = gotFar.coerceAtLeast(0)
                            farBuf.fill(0, start, BLOCK_BYTES)
                        }
                    } else {
                        farBuf.fill(0)
                    }

                    val combined = ByteArray(BLOCK_BYTES * 2)
                    System.arraycopy(micBuf, 0, combined, 0, BLOCK_BYTES)
                    System.arraycopy(farBuf, 0, combined, BLOCK_BYTES, BLOCK_BYTES)
                    onBlock(combined)
                }
            } catch (e: Exception) {
                if (running.get()) {
                    onDiag("capture_error", mapOf("stage" to "loop", "reason" to (e.message ?: "unknown")))
                    onError("录音出错：${e.message}")
                }
            } finally {
                onDiag(
                    "capture_stopped",
                    mapOf(
                        "blocks" to "$totalBlocks",
                        "zeroBlocks" to "$totalZeroBlocks",
                        "recoveries" to "$totalRecoveries",
                        "source" to sourceName(activeSource),
                        "lastClipped" to "${frontEnd.lastClippedCount}",
                    ),
                )
            }
        }, "local-audio-capture").apply { start() }

        return null
    }

    /** Loops until the entire block is filled, tolerating up to 1.5 s of 0-byte reads during route switches. */
    private fun readExact(record: AudioRecord, dst: ByteArray): Int {
        var filled = 0
        var zeroReads = 0
        while (filled < dst.size && running.get()) {
            val n = record.read(dst, filled, dst.size - filled)
            if (n < 0) return n
            if (n == 0) {
                zeroReads++
                if (zeroReads > 150) return filled
                try {
                    Thread.sleep(10)
                } catch (_: InterruptedException) {
                    return filled
                }
                continue
            }
            zeroReads = 0
            filled += n
        }
        return filled
    }

    /** Stops capture immediately without blocking the Android main thread on `join()`. */
    fun stopAsync() {
        running.set(false)
        unregisterCallbacks()
        synchronized(recordLock) {
            try { micRecord?.stop() } catch (_: Exception) {}
            try { farRecord?.stop() } catch (_: Exception) {}
        }
        val t = thread
        thread = null
        teardownExec.execute {
            try { t?.join(600) } catch (_: InterruptedException) {}
            releaseAll()
        }
    }

    fun stopSync() {
        running.set(false)
        unregisterCallbacks()
        synchronized(recordLock) {
            try { micRecord?.stop() } catch (_: Exception) {}
            try { farRecord?.stop() } catch (_: Exception) {}
        }
        val t = thread
        thread = null
        try { t?.join(400) } catch (_: InterruptedException) {}
        releaseAll()
    }

    private fun unregisterCallbacks() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && recordingCallback != null) {
            try { audioManager?.unregisterAudioRecordingCallback(recordingCallback) } catch (_: Exception) {}
        }
        try { audioManager?.unregisterAudioDeviceCallback(deviceCallback) } catch (_: Exception) {}
        try { projection?.unregisterCallback(projectionCallback) } catch (_: Exception) {}
    }

    private fun releaseAll() {
        synchronized(recordLock) {
            try { micRecord?.release() } catch (_: Exception) {}
            micRecord = null
            try { farRecord?.release() } catch (_: Exception) {}
            farRecord = null
        }
        try { projection?.stop() } catch (_: Exception) {}
    }

    companion object {
        const val SAMPLE_RATE = 16000
        const val BLOCK_BYTES = SAMPLE_RATE * 2 / 10 // 100 ms PCM16 mono = 3200 bytes
        private const val MAX_INCIDENT_RECOVERIES = 3
        private val RECOVERY_BACKOFF_MS = longArrayOf(300L, 800L, 1500L)
    }
}
