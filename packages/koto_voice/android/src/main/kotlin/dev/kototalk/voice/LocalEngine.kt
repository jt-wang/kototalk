package dev.kototalk.voice

import android.Manifest
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.AudioFormat
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.provider.Settings
import android.speech.ModelDownloadListener
import android.speech.RecognitionListener
import android.speech.RecognitionService
import android.speech.RecognitionSupport
import android.speech.RecognitionSupportCallback
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import com.google.mlkit.common.model.DownloadConditions
import com.google.mlkit.common.model.RemoteModelManager
import com.google.mlkit.nl.translate.TranslateLanguage
import com.google.mlkit.nl.translate.TranslateRemoteModel
import com.google.mlkit.nl.translate.Translation
import com.google.mlkit.nl.translate.Translator
import com.google.mlkit.nl.translate.TranslatorOptions
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.IOException
import java.util.Locale
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit
import kotlin.math.sqrt

/**
 * 手机本地: the platform's on-device SpeechRecognizer reads the PCM Dart sends (our microphone
 * after the echo gate, or 试音's recording) through EXTRA_AUDIO_SOURCE (API 33), and ML Kit
 * translate turns each finished sentence into the target language on the phone. Adapted from 实时字幕's
 * LocalEngine.kt, without its ML Kit GenAI recognizer.
 *
 * Nothing of the audio leaves the phone. ML Kit itself connects to Google on first use
 * (Firebase Installations, remote config) and to download translation models.
 *
 * Events go to Dart as maps with event `local` (per session) or `localDownload`.
 */
class LocalEngine(private val context: Context, private val emit: (Map<String, Any?>) -> Unit) {
    companion object {
        /** 20 ms frames louder than this count as speech when measuring the recognizer's delay. */
        private const val VOICE_RMS = 300.0
        private const val BYTES_PER_MS = 32
        /** A write to the recognizer blocked this long: it is not reading our audio. */
        private const val STALL_MS = 6000L
    }

    private val main = Handler(Looper.getMainLooper())
    /** Main thread only. */
    private val sessions = HashMap<String, Session>()

    /** True when [call] was one of ours. */
    fun handle(call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "localStatus" -> status(call.argument("source")!!, result)
            "localDeleteModel" -> deleteModel(call.argument("language")!!, result)
            "localOpenSpeechSettings" -> result.success(openSpeechSettings())
            "localDownload" -> {
                download(call.argument("what")!!, call.argument("source")!!, call.argument("target")!!)
                result.success(null)
            }
            "localStart" -> {
                val id = call.argument<String>("session")!!
                val s = Session(id, call.argument("source")!!, call.argument("target")!!)
                sessions[id] = s
                s.begin(result)
            }
            "localPcm" -> {
                sessions[call.argument<String>("session")]?.pcm(call.argument<ByteArray>("bytes")!!)
                result.success(null)
            }
            "localFinish" -> {
                val s = sessions[call.argument<String>("session")]
                if (s == null) result.success(null) else s.finish(result)
            }
            "localCancel" -> {
                sessions[call.argument<String>("session")]?.release()
                result.success(null)
            }
            else -> return false
        }
        return true
    }

    private fun micGranted() =
        context.checkSelfPermission(Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED

    /** The recognizer's own tag for an app language code, as its last status check found it. */
    private val resolvedTags = HashMap<String, String>()

    /** BCP-47 tag the recognizer expects for an app language code. */
    private fun speechTag(code: String) = resolvedTags[code] ?: when (code) {
        "zh" -> "zh-CN"
        "en" -> "en-US"
        "ja" -> "ja-JP"
        "ko" -> "ko-KR"
        "fr" -> "fr-FR"
        "de" -> "de-DE"
        "es" -> "es-ES"
        else -> code
    }

    private fun recognizeIntent(tag: String) = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH)
        .putExtra(RecognizerIntent.EXTRA_LANGUAGE_MODEL, RecognizerIntent.LANGUAGE_MODEL_FREE_FORM)
        .putExtra(RecognizerIntent.EXTRA_LANGUAGE, tag)

    /**
     * The recognizer's state and own tag for [tag] across its lists (installed first): the same
     * tag, else the same language and region, else the same language, so zh-CN takes
     * cmn-Hans-CN and not cmn-Hant-TW. Google's recognizer names Mandarin cmn-*, so cmn counts
     * as zh.
     */
    private fun find(lists: List<Pair<String, List<String>>>, tag: String): Pair<String, String>? {
        fun lang(t: String) = Locale.forLanguageTag(t).language.let { if (it == "cmn") "zh" else it }
        val region = Locale.forLanguageTag(tag).country
        val tests: List<(String) -> Boolean> = listOf(
            { it.equals(tag, ignoreCase = true) },
            { lang(it) == lang(tag) && Locale.forLanguageTag(it).country.equals(region, ignoreCase = true) },
            { lang(it) == lang(tag) },
        )
        for (test in tests) for ((state, list) in lists) list.firstOrNull(test)?.let { return state to it }
        return null
    }

    private fun describe(e: Throwable): String = e.javaClass.simpleName + (e.message?.let { ": $it" } ?: "")

    // ---- What this phone has -------------------------------------------------------------

    /**
     * The recognizer's language pack for [source] (`system`: installed, pending, supported,
     * unsupported, none, create_failed, support_error, timeout, old), what the probe saw
     * (`probe`, copied into the test report), and the downloaded translation languages with
     * their sizes.
     */
    private fun status(source: String, result: MethodChannel.Result) {
        val out = HashMap<String, Any?>()
        out["sdk"] = Build.VERSION.SDK_INT
        var waiting = 2
        fun part(key: String, value: Any?) = main.post {
            out[key] = value
            if (--waiting == 0) result.success(out)
        }
        systemLanguage(source) { state, probe ->
            out["probe"] = probe
            part("system", state)
        }
        try {
            RemoteModelManager.getInstance().getDownloadedModels(TranslateRemoteModel::class.java)
                .addOnSuccessListener { m ->
                    val langs = m.map { it.language }.sorted()
                    part("translation", mapOf("downloaded" to langs, "sizes" to modelSizes(langs)))
                }
                .addOnFailureListener { e -> part("translation", mapOf("error" to describe(e))) }
        } catch (e: Exception) {
            part("translation", mapOf("error" to describe(e)))
        }
    }

    private fun versionOf(pkg: String): String? = try {
        context.packageManager.getPackageInfo(pkg, 0).versionName ?: "?"
    } catch (e: PackageManager.NameNotFoundException) { null }

    /**
     * Calls [done] once with the state and the raw probe: whether the system names an on-device
     * recognizer, why creating one failed, the support check's error code or its three lists,
     * the tag asked for and the one found. Also remembers the recognizer's own tag for [code],
     * used for downloads and sessions.
     */
    private fun systemLanguage(code: String, done: (String, Map<String, Any?>) -> Unit) {
        val tag = speechTag(code)
        val probe = HashMap<String, Any?>()
        probe["tag"] = tag
        probe["speechServices"] = versionOf("com.google.android.tts")
        probe["recognizers"] = try {
            context.packageManager.queryIntentServices(Intent(RecognitionService.SERVICE_INTERFACE), 0)
                .map { it.serviceInfo.packageName }.distinct()
        } catch (e: Exception) { listOf(describe(e)) }
        if (Build.VERSION.SDK_INT < 33) { done("old", probe); return }
        val available = SpeechRecognizer.isOnDeviceRecognitionAvailable(context)
        probe["available"] = available
        if (!available) { done("none", probe); return }
        main.post {
            val r = try { SpeechRecognizer.createOnDeviceSpeechRecognizer(context) } catch (e: Exception) {
                probe["createError"] = describe(e)
                done("create_failed", probe); return@post
            }
            val started = SystemClock.elapsedRealtime()
            var answered = false
            fun answer(state: String) {
                if (answered) return
                answered = true
                probe["ms"] = SystemClock.elapsedRealtime() - started
                r.destroy()
                done(state, probe)
            }
            main.postDelayed({ answer("timeout") }, 10000)
            r.checkRecognitionSupport(recognizeIntent(tag), context.mainExecutor, object : RecognitionSupportCallback {
                override fun onSupportResult(s: RecognitionSupport) {
                    probe["installed"] = s.installedOnDeviceLanguages
                    probe["pending"] = s.pendingOnDeviceLanguages
                    probe["supported"] = s.supportedOnDeviceLanguages
                    val found = find(listOf(
                        "installed" to s.installedOnDeviceLanguages,
                        "pending" to s.pendingOnDeviceLanguages,
                        "supported" to s.supportedOnDeviceLanguages,
                    ), tag)
                    if (found != null) {
                        resolvedTags[code] = found.second
                        probe["found"] = found.second
                    }
                    answer(found?.first ?: "unsupported")
                }

                override fun onError(error: Int) {
                    probe["supportError"] = error
                    answer("support_error")
                }
            })
        }
    }

    /**
     * Bytes per downloaded translation language. ML Kit has no size API; its models sit in this
     * app's no-backup files (the AAR names the folder com.google.mlkit.%s.models), and a
     * language's size is that of the files under a folder named for it or for a pair with it
     * (en_ja), null when none is. Whole names only, so de does not match a hash like a1de9f.
     * As 实时字幕 does.
     */
    private fun modelSizes(langs: List<String>): Map<String, Long?> {
        val dir = java.io.File(context.noBackupFilesDir, "com.google.mlkit.translate.models")
        val files = dir.walkTopDown().filter { it.isFile }.toList()
        fun sizeOf(lang: String): Long? {
            val own = files.filter { f ->
                f.relativeTo(dir).invariantSeparatorsPath.split('/')
                    .any { seg -> seg.split('_').any { it.equals(lang, ignoreCase = true) } }
            }
            return if (own.isEmpty()) null else own.sumOf { it.length() }
        }
        return langs.associateWith(::sizeOf)
    }

    /** Deletes one translation language; replies null, or why it failed. */
    private fun deleteModel(language: String, result: MethodChannel.Result) {
        val code = TranslateLanguage.fromLanguageTag(language)
        if (code == null) { result.success("不认识的语言"); return }
        try {
            RemoteModelManager.getInstance().deleteDownloadedModel(TranslateRemoteModel.Builder(code).build())
                .addOnCompleteListener { t -> result.success(if (t.isSuccessful) null else t.exception?.let(::describe) ?: "失败") }
        } catch (e: Exception) { result.success(describe(e)) }
    }

    /**
     * Opens Settings. The offline speech languages live in Android System Intelligence's own
     * page (Settings > System > Languages > Speech > On-device recognition), which other apps
     * may not start; voice input settings is the digital assistant page and Speech Services'
     * app page has no language packs (实时字幕 checked on API 35). Replies whether it opened.
     */
    private fun openSpeechSettings(): String? = try {
        context.startActivity(Intent(Settings.ACTION_SETTINGS).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        "settings"
    } catch (e: Exception) { null }

    // ---- Downloads -----------------------------------------------------------------------

    /** [what]: `system` (the recognizer's language pack) or `translate` (source and target models). */
    private fun download(what: String, source: String, target: String) {
        fun ev(state: String, vararg fields: Pair<String, Any?>) =
            emit(mapOf("event" to "localDownload", "what" to what, "source" to source, "state" to state, *fields))
        if (what == "system") {
            if (Build.VERSION.SDK_INT < 33) { ev("failed", "error" to "需要 Android 13 或更新，用 Soniox"); return }
            main.post {
                val r = try { SpeechRecognizer.createOnDeviceSpeechRecognizer(context) } catch (e: Exception) {
                    ev("failed", "error" to "系统没有离线识别（${describe(e)}），用 Soniox"); return@post
                }
                val intent = recognizeIntent(speechTag(source))
                if (Build.VERSION.SDK_INT >= 34) {
                    r.triggerModelDownload(intent, context.mainExecutor, object : ModelDownloadListener {
                        override fun onProgress(completedPercent: Int) = ev("progress", "percent" to completedPercent)
                        override fun onSuccess() { ev("done"); r.destroy() }
                        override fun onScheduled() { ev("scheduled"); r.destroy() }
                        override fun onError(error: Int) {
                            // ERROR_CLIENT is what the system dialog's Cancel returns.
                            when (error) {
                                SpeechRecognizer.ERROR_CLIENT -> ev("cancelled", "code" to error)
                                SpeechRecognizer.ERROR_NETWORK, SpeechRecognizer.ERROR_NETWORK_TIMEOUT ->
                                    ev("failed", "code" to error, "error" to "没有连上网络，联网后再点下载")
                                SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE, SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED ->
                                    ev("failed", "code" to error, "error" to "系统没有这个语言的离线识别，用 Soniox")
                                SpeechRecognizer.ERROR_SERVER_DISCONNECTED, SpeechRecognizer.ERROR_RECOGNIZER_BUSY ->
                                    ev("failed", "code" to error, "error" to "系统识别服务忙或断开，稍后再点下载")
                                else -> ev("failed", "code" to error, "error" to "系统返回错误 $error，去系统设置里下载")
                            }
                            r.destroy()
                        }
                    })
                } else {
                    r.triggerModelDownload(intent)
                    ev("scheduled")
                    main.postDelayed({ r.destroy() }, 5000)
                }
            }
            return
        }
        // Only the two languages; ML Kit chooses any pivot itself.
        val codes = listOf(source, target).distinct().mapNotNull { TranslateLanguage.fromLanguageTag(it) }
        val manager = RemoteModelManager.getInstance()
        fun next(i: Int) {
            if (i == codes.size) { ev("done"); return }
            ev("progress")
            manager.download(TranslateRemoteModel.Builder(codes[i]).build(), DownloadConditions.Builder().build())
                .addOnSuccessListener { next(i + 1) }
                .addOnFailureListener { e -> ev("failed", "error" to "${describe(e)}，检查网络和存储空间后再点下载") }
        }
        try { next(0) } catch (e: Exception) { ev("failed", "error" to "${describe(e)}，检查网络和存储空间后再点下载") }
    }

    // ---- Sessions ------------------------------------------------------------------------

    /**
     * One recognition session: PCM from Dart is written to a pipe at real-time pace by its own
     * thread; the on-device recognizer reads the other end, a result per sentence, and is started
     * again when it ends early. Finals are translated in order of arrival. Each final carries how
     * long after its last voiced audio reached the recognizer it came (`recognizeMs`), each
     * translation how long ML Kit took (`translateMs`).
     */
    private inner class Session(val id: String, val source: String, val target: String) {
        private val queue = LinkedBlockingQueue<ByteArray>()
        @Volatile private var out: ParcelFileDescriptor.AutoCloseOutputStream? = null
        @Volatile private var written = 0L
        /** When the last voiced frame went to the recognizer (elapsedRealtime), -1 when none since the last final. */
        @Volatile private var lastVoicedAt = -1L
        /**
         * Where the first and last voiced frames since the last final sit in this session's audio,
         * in ms from its start; -1 when none. Written by the writer thread, read and cleared by
         * sentence() on the main thread. Approximate: the writer runs up to 2 s ahead of real
         * time and the recognizer's final comes later, so the end may already reach into the
         * next sentence. Good enough to place both sides' sentences on one timeline.
         */
        @Volatile private var firstVoicedMs = -1L
        @Volatile private var lastVoicedMs = -1L
        @Volatile private var blockedSince = 0L
        @Volatile private var finishing = false
        @Volatile private var closed = false
        private var seq = 0
        private var pendingTranslations = 0
        private var finishResult: MethodChannel.Result? = null
        /** The recognizer finished after the audio was closed. */
        private var ended = false
        private var translator: Translator? = null
        private var recognizer: SpeechRecognizer? = null
        private var readEnd: ParcelFileDescriptor? = null
        private val restarts = ArrayDeque<Long>()
        private val tag = speechTag(source)
        private val writer = Thread(::writeLoop, "local-pcm")
        private val watchdog = object : Runnable {
            override fun run() {
                if (closed) return
                val since = blockedSince
                if (!finishing && since > 0 && SystemClock.elapsedRealtime() - since > STALL_MS) {
                    fail("ignored_audio", fatal = true)
                    return
                }
                main.postDelayed(this, 1000)
            }
        }

        /** Replies to `localStart` with null, or an error code. */
        fun begin(result: MethodChannel.Result) {
            // The same language: only recognized, no translator (通话翻译's 只转写).
            val translating = source != target
            val from = TranslateLanguage.fromLanguageTag(source)
            val to = TranslateLanguage.fromLanguageTag(target)
            val refused = when {
                Build.VERSION.SDK_INT < 33 -> "old"
                !SpeechRecognizer.isOnDeviceRecognitionAvailable(context) -> "unavailable"
                !micGranted() -> "mic"
                translating && (from == null || to == null) -> "translate_language"
                else -> null
            }
            if (refused != null) { release(); result.success(refused); return }
            if (translating) translator = Translation.getClient(TranslatorOptions.Builder()
                .setSourceLanguage(from!!).setTargetLanguage(to!!).build())
            recognizer = SpeechRecognizer.createOnDeviceSpeechRecognizer(context).apply { setRecognitionListener(listener) }
            writer.start()
            main.postDelayed(watchdog, 1000)
            listen()
            result.success(null)
        }

        fun pcm(bytes: ByteArray) { if (!finishing && !closed) queue.offer(bytes) }

        private fun writeLoop() {
            val started = SystemClock.elapsedRealtime()
            while (!closed) {
                val chunk = queue.poll(100, TimeUnit.MILLISECONDS)
                if (chunk == null) {
                    if (finishing) break else continue
                }
                // Real-time pace, at most 2 s ahead.
                val ahead = written / BYTES_PER_MS - (SystemClock.elapsedRealtime() - started) - 2000
                if (ahead > 0) Thread.sleep(ahead)
                val o = out
                if (o != null) {
                    blockedSince = SystemClock.elapsedRealtime()
                    try { o.write(chunk) } catch (e: IOException) { /* the recognizer restarts */ }
                    blockedSince = 0
                }
                if (voiced(chunk)) {
                    lastVoicedAt = SystemClock.elapsedRealtime()
                    val at = written / BYTES_PER_MS
                    if (firstVoicedMs < 0) firstVoicedMs = at
                    lastVoicedMs = at + chunk.size / BYTES_PER_MS
                }
                written += chunk.size
            }
            main.post { closeOut() }
        }

        private fun voiced(chunk: ByteArray): Boolean {
            var i = 0
            while (i + 640 <= chunk.size) {
                var sum = 0.0
                var j = i
                while (j < i + 640) {
                    val v = ((chunk[j].toInt() and 0xff) or (chunk[j + 1].toInt() shl 8)).toShort().toDouble()
                    sum += v * v
                    j += 2
                }
                if (sqrt(sum / 320) > VOICE_RMS) return true
                i += 640
            }
            return false
        }

        private fun closeOut() {
            val o = out
            out = null
            try { o?.close() } catch (e: IOException) { }
        }

        private fun ev(type: String, vararg fields: Pair<String, Any?>) =
            emit(mapOf("event" to "local", "session" to id, "type" to type, *fields))

        private fun partial(text: String) { if (!closed && text.isNotBlank()) ev("partial", "text" to text) }

        private fun sentence(text: String) {
            if (closed || text.isBlank()) return
            val voicedAt = lastVoicedAt
            lastVoicedAt = -1
            val first = firstVoicedMs
            val last = lastVoicedMs
            firstVoicedMs = -1
            lastVoicedMs = -1
            val now = SystemClock.elapsedRealtime()
            val n = seq++
            ev(
                "final", "seq" to n, "text" to text.trim(),
                "recognizeMs" to if (voicedAt < 0) null else now - voicedAt,
                "startMs" to if (first < 0) null else first,
                "endMs" to if (first < 0) null else last,
            )
            val t = translator ?: return
            pendingTranslations++
            t.translate(text.trim()).addOnCompleteListener { task ->
                pendingTranslations--
                if (!closed) {
                    val ms = SystemClock.elapsedRealtime() - now
                    if (task.isSuccessful) ev("translation", "seq" to n, "text" to task.result, "translateMs" to ms)
                    else ev("translation", "seq" to n, "error" to (task.exception?.let(::describe) ?: "失败"), "translateMs" to ms)
                }
                done()
            }
        }

        private fun fail(code: String, fatal: Boolean = false, detail: String? = null) {
            if (closed) return
            ev("error", "code" to code, "fatal" to fatal, "detail" to detail)
        }

        fun finish(result: MethodChannel.Result) {
            if (finishResult != null) { result.success(null); return }
            finishing = true
            finishResult = result
            main.postDelayed({ reply() }, 8000)
            done()
        }

        /** Replies to finish once the recognizer ended and the last translations are in. */
        private fun done() {
            if (finishing && ended && pendingTranslations == 0) reply()
        }

        private fun reply() {
            val r = finishResult ?: return
            finishResult = null
            r.success(null)
            release()
        }

        fun release() {
            if (closed) return
            closed = true
            sessions.remove(id)
            main.removeCallbacks(watchdog)
            closeOut()
            recognizer?.destroy()
            recognizer = null
            try { readEnd?.close() } catch (e: IOException) { }
            readEnd = null
            translator?.close()
            finishResult?.success(null)
            finishResult = null
        }

        private fun listen() {
            val (read, write) = ParcelFileDescriptor.createPipe()
            try { readEnd?.close() } catch (e: IOException) { }
            readEnd = read
            out = ParcelFileDescriptor.AutoCloseOutputStream(write)
            recognizer?.startListening(recognizeIntent(tag)
                .putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
                .putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
                .putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE, read)
                .putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_CHANNEL_COUNT, 1)
                .putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_ENCODING, AudioFormat.ENCODING_PCM_16BIT)
                .putExtra(RecognizerIntent.EXTRA_AUDIO_SOURCE_SAMPLING_RATE, 16000)
                // Runs until the audio is closed, a result per sentence.
                .putExtra(RecognizerIntent.EXTRA_SEGMENTED_SESSION, RecognizerIntent.EXTRA_AUDIO_SOURCE))
        }

        /** The recognizer ended on its own: listen again, unless it keeps doing so. */
        private fun restart() {
            if (finishing || closed) return
            val now = SystemClock.elapsedRealtime()
            restarts.addLast(now)
            while (restarts.first() < now - 30000) restarts.removeFirst()
            if (restarts.size > 6) { fail("restarts"); return }
            closeOut()
            listen()
        }

        private fun finished() {
            ended = true
            done()
        }

        private fun text(b: Bundle?) = b?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)?.firstOrNull().orEmpty()

        private val listener = object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {}
            override fun onEvent(eventType: Int, params: Bundle?) {}
            override fun onPartialResults(partialResults: Bundle?) = partial(text(partialResults))
            override fun onSegmentResults(segmentResults: Bundle) = sentence(text(segmentResults))
            override fun onEndOfSegmentedSession() { if (finishing) finished() else restart() }
            override fun onResults(results: Bundle?) {
                sentence(text(results))
                if (finishing) finished() else restart()
            }
            override fun onError(error: Int) {
                if (finishing) { finished(); return }
                when (error) {
                    SpeechRecognizer.ERROR_NO_MATCH, SpeechRecognizer.ERROR_SPEECH_TIMEOUT -> restart()
                    SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS -> fail("mic", fatal = true)
                    SpeechRecognizer.ERROR_LANGUAGE_NOT_SUPPORTED -> fail("language", fatal = true)
                    SpeechRecognizer.ERROR_LANGUAGE_UNAVAILABLE -> fail("language_pack", fatal = true)
                    // The service runs one session at a time unless it says otherwise
                    // (RecognitionService.getMaxConcurrentSessionsCount): another one, ours or
                    // another app's, holds it. Retrying would wait forever without a word.
                    SpeechRecognizer.ERROR_RECOGNIZER_BUSY, SpeechRecognizer.ERROR_TOO_MANY_REQUESTS ->
                        fail("busy", fatal = true)
                    else -> fail("system", detail = "错误 $error")
                }
            }
        }
    }
}
