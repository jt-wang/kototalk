package dev.kototalk.app

import android.app.Activity
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ActivityNotFoundException
import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.media.AudioManager
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.ParcelFileDescriptor
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import androidx.core.content.FileProvider
import dev.kototalk.captionbar.CaptionOverlay
import dev.kototalk.callaudio.IVoiceListener
import dev.kototalk.callaudio.IVoiceService
import dev.kototalk.callaudio.ShizukuClient
import dev.kototalk.callaudio.VoiceEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.util.concurrent.Executors
import org.json.JSONException
import org.json.JSONObject

/**
 * Native side for Dart: Shizuku and permission state, and the call session of the shared engine
 * (packages/koto_call_audio): our microphone and what the phone plays out over an event
 * channel, speech into the meeting through "speak", speech to the user only through "listen".
 * One session at a time; state changes happen on the main thread.
 */
class Bridge(private val context: Context, messenger: BinaryMessenger) : ShizukuClient.Listener {
    var activity: Activity? = null
    var pendingProjectionCallback: ((Int, Intent?) -> Unit)? = null
    @Volatile var keepShowWhenLocked: Boolean = false

    private val main = Handler(Looper.getMainLooper())
    private val shizuku = ShizukuClient.get()
    private val methods = MethodChannel(messenger, "dev.kototalk.app/native")
    private var stateSink: EventChannel.EventSink? = null
    private var audioSink: EventChannel.EventSink? = null
    private val speechWriter = Executors.newSingleThreadExecutor()
    private val listenWriter = Executors.newSingleThreadExecutor()
    private val captureWorker = Executors.newSingleThreadExecutor()
    /** setListen calls, in order, off the main thread. */
    private val listenWorker = Executors.newSingleThreadExecutor()

    /** setInject calls and the one after start, in order, each with the latest wish. */
    private val injectWorker = Executors.newSingleThreadExecutor()
    /** setApps calls, one at a time in the order they came, so the last one asked for wins. */
    private val appsWorker = Executors.newSingleThreadExecutor()
    @Volatile private var wantInject = true
    /** The apps of the session (empty: every app), for a start after Shizuku comes back too. */
    @Volatile private var uids = IntArray(0)
    /** VoiceEngine.MIC_* for the session's recording of the user. */
    @Volatile private var micMode = VoiceEngine.MIC_AUTO

    private var session = false
    private var running = false
    private var sessionError: String? = null
    private var activeCaptureMode = "shizuku"
    private var localCapture: LocalAudioCapture? = null
    private var speechOut: FileOutputStream? = null
    private var listenOut: FileOutputStream? = null
    /** The listen volume asked for in this session; the engine plays it only on a headset. */
    private var listenVolume = 0f
    private var triedService: Any? = null
    private var listener: Listener? = null
    private var pendingProbe: MethodChannel.Result? = null
    private var probeTimeout: Runnable? = null

    /** The other side's lines over the meeting app, when the user allows it. Dart keeps its style. */
    private val overlay: CaptionOverlay = CaptionOverlay(context) { action ->
        when (action) {
            "stop" -> if (session) stopFromNotification() else {
                overlay.hide()
                emit(mapOf("event" to "overlay", "action" to "previewEnded"))
            }
            "smaller", "larger" -> emit(mapOf("event" to "overlay", "action" to action))
        }
    }

    private inner class Listener : IVoiceListener.Stub() {
        override fun onStatus(json: String) {
            val ended = try {
                val o = JSONObject(json)
                if (!o.optBoolean("running", true)) o.optString("stopReason").ifEmpty { null } else null
            } catch (e: JSONException) { null }
            main.post {
                if (listener !== this) return@post
                emit(mapOf("event" to "status", "json" to json))
                if (ended != null && running) fail(ended)
            }
        }
    }

    @Volatile private var wasInAnyCall = false

    private val callPromptChannelId = "kototalk_call_prompt"
    private val callPromptNotificationId = 2042
    private val knownCallApps = mapOf(
        "com.tencent.mm" to "微信",
        "com.tencent.wemeet.app" to "腾讯会议",
        "com.ss.android.lark" to "飞书",
        "com.larksuite.suite" to "飞书",
        "us.zoom.videomeetings" to "Zoom",
        "com.whatsapp" to "WhatsApp",
        "com.alibaba.android.rimet" to "钉钉",
        "org.telegram.messenger" to "Telegram",
        "com.microsoft.teams" to "Teams",
    )

    init {
        shizuku.addListener(this)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            try {
                val am = context.getSystemService(AudioManager::class.java)
                am?.addOnModeChangedListener(context.mainExecutor) { mode ->
                    handleAudioModeChanged(mode)
                }
            } catch (_: Exception) { }
        }
        methods.setMethodCallHandler { call, result ->
            when (call.method) {
                "state" -> result.success(state())
                "openShizuku" -> result.success(openShizuku())
                "requestShizukuPermission" -> { shizuku.requestPermission(); result.success(null) }
                "requestNotifications" -> {
                    (activity as? MainActivity)?.requestNotifications()
                    result.success(null)
                }
                "style" -> {
                    overlay.setStyle(CaptionOverlay.Style.from(call.arguments))
                    result.success(null)
                }
                // Lets the user place and size the bar before a call; its 停止 closes it.
                "preview" -> {
                    if (!session) {
                        if (call.arguments == true && Settings.canDrawOverlays(context)) overlay.showPreview()
                        else {
                            overlay.hide()
                            overlay.setForegroundSuppressed(activity != null)
                        }
                    }
                    result.success(null)
                }
                "start" -> {
                    uids = uidsOf(call.argument<List<Any?>>("uids"))
                    micMode = call.argument<Int>("mic") ?: VoiceEngine.MIC_AUTO
                    val mode = call.argument<String>("captureMode") ?: "shizuku"
                    result.success(start(mode))
                }
                "updateGlance" -> {
                    val args = call.arguments as? Map<*, *>
                    if (session && args != null) {
                        val title = (args["title"] as? String).orEmpty().ifEmpty { "KotoTalk" }
                        val privacy = args["privacy"] as? String ?: "public"
                        val publicVisible = privacy != "redacted"
                        val lines = ArrayList<String>()
                        val hint = (args["activeHint"] as? String)?.trim().orEmpty()
                        val transcript = (args["latestTranscript"] as? String)?.trim().orEmpty()
                        val bullets = (args["summaryBullets"] as? List<*>) ?: emptyList<Any?>()
                        if (!publicVisible) {
                            lines.add("正在记录，解锁后查看内容")
                        } else {
                            if (hint.isNotEmpty()) lines.add("提示：$hint")
                            if (transcript.isNotEmpty()) lines.add(transcript)
                            for (b in bullets) {
                                val s = (b as? String)?.trim().orEmpty()
                                if (s.isNotEmpty() && lines.size < 4) lines.add("要点：$s")
                            }
                        }
                        CallService.updateGlance(context, title, lines, publicVisible)
                    }
                    result.success(null)
                }
                "openAccessibilitySettings" -> {
                    result.success(open(Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS)))
                }
                "setLockScreenView" -> {
                    val on = call.arguments == true
                    keepShowWhenLocked = on
                    (activity as? MainActivity)?.setShowWhenLockedCompat(on)
                    result.success(null)
                }
                "installApk" -> {
                    val path = call.argument<String>("path") ?: ""
                    val apkFile = File(path)
                    if (!apkFile.exists() || !apkFile.isFile) {
                        result.success(false)
                    } else if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O &&
                        !context.packageManager.canRequestPackageInstalls()
                    ) {
                        open(
                            Intent(
                                Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                Uri.parse("package:${context.packageName}"),
                            )
                        )
                        result.success(false)
                    } else {
                        val authority = "${context.packageName}.fileprovider"
                        val uri = FileProvider.getUriForFile(context, authority, apkFile)
                        val intent = Intent(Intent.ACTION_VIEW)
                            .setDataAndType(uri, "application/vnd.android.package-archive")
                            .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION or Intent.FLAG_ACTIVITY_NEW_TASK)
                        result.success(open(intent))
                    }
                }
                "monitorVolume" -> {
                    val v = (call.arguments as Number).toFloat()
                    val service = if (running) shizuku.voice() else null
                    if (service != null) injectWorker.execute { try { service.setMonitor(v) } catch (e: Exception) { } }
                    result.success(null)
                }
                "requestMic" -> {
                    (activity as? MainActivity)?.requestMic()
                    result.success(null)
                }
                "openAppSettings" -> {
                    try {
                        context.startActivity(Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
                            Uri.fromParts("package", context.packageName, null)).addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
                    } catch (e: ActivityNotFoundException) { }
                    result.success(null)
                }
                "setApps" -> {
                    val u = uidsOf(call.arguments)
                    val service = if (running) shizuku.voice() else null
                    if (service == null) {
                        uids = u
                        result.success(null)
                    } else appsWorker.execute {
                        val why = try { service.setApps(u) } catch (e: Exception) { "通话服务没有响应" }
                        main.post {
                            if (why == null) uids = u
                            result.success(why)
                        }
                    }
                }
                "stop" -> { stop(call.argument<String>("reason") ?: "用户停止"); result.success(null) }
                "speak" -> { write(speechWriter, speechOut, call.arguments as ByteArray); result.success(null) }
                "clearSpeech" -> {
                    val service = if (running) shizuku.voice() else null
                    if (service != null) injectWorker.execute { try { service.clearSpeech() } catch (e: Exception) { } }
                    result.success(null)
                }
                "listen" -> { listen(call.arguments as ByteArray); result.success(null) }
                "inject" -> {
                    wantInject = call.arguments as Boolean
                    if (session) applyInject(shizuku.voice())
                    result.success(null)
                }
                "captions" -> {
                    if (session) {
                        val text = call.argument<String>("text")
                        if (text != null) CallService.update(context, call.argument<String>("title") ?: "", text)
                        if (Settings.canDrawOverlays(context)) {
                            val lines = (call.argument<List<Map<String, Any?>>>("lines") ?: emptyList()).map {
                                CaptionOverlay.Line(it["key"] as String, it["original"] as String,
                                    it["translation"] as String, it["draft"] == true)
                            }
                            overlay.update(call.argument<Int>("from") ?: 0, lines, "")
                        }
                    }
                    result.success(null)
                }
                "hideCaptions" -> { hideOverlay(); result.success(null) }
                "openOverlaySettings" -> result.success(open(Intent(Settings.ACTION_MANAGE_OVERLAY_PERMISSION,
                    Uri.parse("package:${context.packageName}"))))
                "share" -> {
                    open(Intent.createChooser(
                        Intent(Intent.ACTION_SEND).setType("text/plain")
                            .putExtra(Intent.EXTRA_SUBJECT, call.argument<String>("subject"))
                            .putExtra(Intent.EXTRA_TEXT, call.argument<String>("text")),
                        null,
                    ))
                    result.success(null)
                }
                "shareFiles" -> {
                    val paths = call.argument<List<String>>("paths") ?: emptyList()
                    val mime = call.argument<String>("mimeType") ?: "text/markdown"
                    val subject = call.argument<String>("subject")
                    val uris = ArrayList<Uri>()
                    val authority = "${context.packageName}.fileprovider"
                    for (rawPath in paths) {
                        val f = File(rawPath)
                        if (f.exists() && f.isFile) {
                            uris.add(FileProvider.getUriForFile(context, authority, f))
                        }
                    }
                    if (uris.isNotEmpty()) {
                        val intent = if (uris.size == 1) {
                            Intent(Intent.ACTION_SEND)
                                .setType(mime)
                                .putExtra(Intent.EXTRA_STREAM, uris[0])
                        } else {
                            Intent(Intent.ACTION_SEND_MULTIPLE)
                                .setType(mime)
                                .putParcelableArrayListExtra(Intent.EXTRA_STREAM, uris)
                        }
                        if (!subject.isNullOrBlank()) {
                            intent.putExtra(Intent.EXTRA_SUBJECT, subject)
                        }
                        intent.addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                        val clip = ClipData.newUri(context.contentResolver, subject ?: "导出文件", uris[0])
                        for (i in 1 until uris.size) {
                            clip.addItem(ClipData.Item(uris[i]))
                        }
                        intent.clipData = clip
                        open(Intent.createChooser(intent, subject))
                    }
                    result.success(null)
                }
                "openUrl" -> {
                    val raw = call.argument<String>("url") ?: ""
                    val uri = try { Uri.parse(raw) } catch (e: Exception) { null }
                    val ok = if (uri != null && (uri.scheme == "https" || uri.scheme == "http")) {
                        open(Intent(Intent.ACTION_VIEW, uri))
                    } else false
                    result.success(ok)
                }
                "copy" -> {
                    context.getSystemService(ClipboardManager::class.java)
                        .setPrimaryClip(ClipData.newPlainText("通话翻译", call.arguments as String))
                    result.success(null)
                }
                "probePstn" -> probePstn(result)
                "dialPhone" -> {
                    val raw = (call.argument<String>("number") ?: "").trim()
                    val clean = raw.replace(Regex("[^0-9+*#]"), "")
                    val ok = if (clean.isNotEmpty()) {
                        open(Intent(Intent.ACTION_DIAL, Uri.parse("tel:${Uri.encode(clean)}")))
                    } else false
                    result.success(ok)
                }
                else -> result.notImplemented()
            }
        }
        EventChannel(messenger, "dev.kototalk.app/state").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) { stateSink = events; notifyState() }
            override fun onCancel(arguments: Any?) { stateSink = null }
        })
        EventChannel(messenger, "dev.kototalk.app/audio").setStreamHandler(object : EventChannel.StreamHandler {
            override fun onListen(arguments: Any?, events: EventChannel.EventSink) { audioSink = events }
            override fun onCancel(arguments: Any?) { audioSink = null }
        })
    }

    private fun installed(pkg: String) = try {
        context.packageManager.getPackageInfo(pkg, 0); true
    } catch (e: PackageManager.NameNotFoundException) { false }

    fun state(): Map<String, Any?> = mapOf(
        "event" to "state",
        "shizukuInstalled" to installed(ShizukuClient.SHIZUKU_PACKAGE),
        "shizukuRunning" to shizuku.hasBinder(),
        "shizukuGranted" to shizuku.granted(),
        "shizukuReady" to shizuku.ready(),
        "shizukuRefused" to shizuku.refused(),
        "shizukuError" to shizuku.lastError(),
        "overlay" to Settings.canDrawOverlays(context),
        "mic" to (context.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED),
        "notifications" to (Build.VERSION.SDK_INT < 33 ||
            context.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) == PackageManager.PERMISSION_GRANTED),
        "session" to session,
        "running" to running,
        "sessionError" to sessionError,
        // A work-profile copy of the app has its own settings and records.
        "workProfile" to context.getSystemService(android.os.UserManager::class.java).isManagedProfile,
        "inPhoneCall" to run {
            val m = context.getSystemService(AudioManager::class.java)?.mode ?: 0
            m == AudioManager.MODE_IN_CALL || m == 5
        },
        "inVoipCall" to run {
            val m = context.getSystemService(AudioManager::class.java)?.mode ?: 0
            m == AudioManager.MODE_IN_COMMUNICATION
        },
        "activeCallApp" to detectActiveCallApp(),
        "accessibilityEnabled" to (CallAccessibilityService.activeInstance != null),
    )

    private fun detectActiveCallApp(): String? {
        val am = context.getSystemService(AudioManager::class.java) ?: return null
        val mode = am.mode
        if (mode != AudioManager.MODE_IN_COMMUNICATION && mode != AudioManager.MODE_IN_CALL && mode != 5) {
            return null
        }
        return try {
            for (cfg in am.activeRecordingConfigurations) {
                val pkg = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    try {
                        val field = cfg.javaClass.getMethod("getClientPackageName")
                        field.invoke(cfg) as? String
                    } catch (_: Exception) {
                        null
                    }
                } else {
                    null
                }
                if (pkg != null && knownCallApps.containsKey(pkg)) {
                    return knownCallApps[pkg]
                }
            }
            null
        } catch (_: Exception) {
            null
        }
    }

    private fun handleAudioModeChanged(mode: Int) {
        val inCall = mode == AudioManager.MODE_IN_CALL ||
            mode == 5 ||
            mode == AudioManager.MODE_IN_COMMUNICATION
        val entered = inCall && !wasInAnyCall
        wasInAnyCall = inCall
        val nm = context.getSystemService(NotificationManager::class.java)
        if (!inCall || session) {
            nm?.cancel(callPromptNotificationId)
        } else if (entered && activity == null) {
            val canNotify = Build.VERSION.SDK_INT < 33 ||
                context.checkSelfPermission(android.Manifest.permission.POST_NOTIFICATIONS) ==
                PackageManager.PERMISSION_GRANTED
            if (canNotify && nm != null) {
                nm.createNotificationChannel(
                    NotificationChannel(
                        callPromptChannelId,
                        "通话记录提醒",
                        NotificationManager.IMPORTANCE_DEFAULT,
                    ).apply { setShowBadge(false) }
                )
                val appLabel = detectActiveCallApp()
                val title = if (appLabel != null) "检测到${appLabel}通话" else "检测到通话中"
                val openIntent = Intent(context, MainActivity::class.java)
                    .addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
                val pi = PendingIntent.getActivity(
                    context,
                    callPromptNotificationId,
                    openIntent,
                    PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
                )
                val n = Notification.Builder(context, callPromptChannelId)
                    .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                    .setContentTitle(title)
                    .setContentText("点此立刻开始记录")
                    .setAutoCancel(true)
                    .setContentIntent(pi)
                    .build()
                nm.notify(callPromptNotificationId, n)
            }
        }
        notifyState()
    }

    fun notifyState() = main.post { stateSink?.success(state()) }

    private fun emit(event: Map<String, Any?>) = main.post { stateSink?.success(event) }

    override fun onChanged() {
        val probe = pendingProbe
        if (probe != null) {
            val service = shizuku.voice()
            if (service != null) {
                pendingProbe = null
                probeTimeout?.let { main.removeCallbacks(it) }
                probeTimeout = null
                runProbe(service, probe, keepBound = session)
            } else if (!shizuku.ready()) {
                pendingProbe = null
                probeTimeout?.let { main.removeCallbacks(it) }
                probeTimeout = null
                probe.success(JSONObject(mapOf("ok" to false, "error" to (shizuku.lastError() ?: "Shizuku 已断开"))).toString())
            }
        }
        if (session && !running && activeCaptureMode == "shizuku") {
            if (shizuku.ready() && shizuku.voice() == null && !shizuku.binding()) shizuku.bindVoiceService()
            val service = shizuku.voice()
            if (service != null && service !== triedService) begin(service)
        }
        if (running && activeCaptureMode == "shizuku" && shizuku.voice() == null) {
            fail("Shizuku 或通话服务已断开，会议 App 已恢复使用真实麦克风")
        }
        notifyState()
    }

    private fun probePstn(result: MethodChannel.Result) {
        if (!shizuku.ready()) {
            val msg = when {
                !installed(ShizukuClient.SHIZUKU_PACKAGE) -> "未安装 Shizuku"
                !shizuku.hasBinder() -> "Shizuku 未运行，请先打开 Shizuku 用无线调试启动"
                shizuku.refused() != null -> shizuku.refused()!!
                !shizuku.granted() -> "Shizuku 尚未授权 KotoTalk，请先在首页或设置里授权"
                else -> shizuku.lastError() ?: "Shizuku 尚未就绪"
            }
            result.success(JSONObject(mapOf("ok" to false, "error" to msg)).toString())
            return
        }
        val service = shizuku.voice()
        if (service != null) {
            runProbe(service, result, keepBound = session)
            return
        }
        if (pendingProbe != null) {
            result.success(JSONObject(mapOf("ok" to false, "error" to "正在检测中，请稍候")).toString())
            return
        }
        pendingProbe = result
        val timeout = Runnable {
            val p = pendingProbe ?: return@Runnable
            pendingProbe = null
            probeTimeout = null
            if (!session) shizuku.removeVoiceService()
            p.success(JSONObject(mapOf("ok" to false, "error" to (shizuku.lastError() ?: "绑定 Shizuku 音频服务超时（8 秒）"))).toString())
        }
        probeTimeout = timeout
        main.postDelayed(timeout, 8000)
        if (!shizuku.binding()) shizuku.bindVoiceService()
    }

    private fun runProbe(service: IVoiceService, result: MethodChannel.Result, keepBound: Boolean) {
        Thread({
            val out = try {
                service.probePstn()
            } catch (e: Exception) {
                JSONObject(mapOf("ok" to false, "error" to "调用 probePstn 失败: ${e.javaClass.simpleName}: ${e.message}")).toString()
            }
            main.post {
                result.success(out)
                if (!keepBound && !session) shizuku.removeVoiceService()
            }
        }, "pstn-probe").start()
    }

    private fun openShizuku(): Boolean {
        val launch = context.packageManager.getLaunchIntentForPackage(ShizukuClient.SHIZUKU_PACKAGE)
        return if (launch != null) open(launch)
        else open(Intent(Intent.ACTION_VIEW, Uri.parse("https://github.com/RikkaApps/Shizuku/releases")))
    }

    private fun open(intent: Intent): Boolean = try {
        val a = activity
        if (a != null) a.startActivity(intent) else context.startActivity(intent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK))
        true
    } catch (e: ActivityNotFoundException) { false }

    /** Null when the session is starting (wait for "started" or "ended"), otherwise why not. */
    private fun start(captureMode: String): String? {
        if (session) return "已经在进行中"
        context.getSystemService(NotificationManager::class.java)?.cancel(callPromptNotificationId)
        activeCaptureMode = captureMode
        if (captureMode == "mic" || captureMode == "playback" || captureMode == "accessibilityMic") {
            val hasMic = context.checkSelfPermission(android.Manifest.permission.RECORD_AUDIO) == PackageManager.PERMISSION_GRANTED
            if (!hasMic) return "需要麦克风权限"
            if (captureMode == "accessibilityMic" && CallAccessibilityService.activeInstance == null) {
                return "需要开启无障碍并发服务"
            }
            if (captureMode == "playback") {
                val act = activity as? MainActivity ?: return "请回到应用前台后再开启内录"
                val projToken = ++sessionTokenCounter
                activeSessionToken = projToken
                session = true
                sessionError = null
                notifyState()
                act.requestMediaProjection { resultCode, data ->
                    if (!session || activeSessionToken != projToken) return@requestMediaProjection
                    if (resultCode != Activity.RESULT_OK || data == null) {
                        fail("未授权手机内录")
                        return@requestMediaProjection
                    }
                    startLocalForeground(
                        fgsType = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION,
                        projectionData = Pair(resultCode, data),
                    )
                }
                return null
            }
            session = true
            sessionError = null
            return startLocalForeground(
                fgsType = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE,
                projectionData = null,
            )
        }

        if (!shizuku.ready()) return "Shizuku 还没有就绪"
        try {
            val intent = Intent(context, CallService::class.java)
                .putExtra(CallService.EXTRA_FGS_TYPE, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
                .putExtra(CallService.EXTRA_TITLE, "通话翻译正在开始…")
            context.startForegroundService(intent)
        } catch (e: Exception) {
            return "无法启动前台服务：${e.message}"
        }
        session = true
        if (Settings.canDrawOverlays(context)) {
            overlay.clear()
            overlay.update(0, emptyList(), "")
        }
        sessionError = null
        triedService = null
        listenVolume = 0f
        wantInject = true
        val service = shizuku.voice()
        if (service != null) begin(service) else shizuku.bindVoiceService()
        notifyState()
        return null
    }

    private var sessionTokenCounter = 0L
    private var activeSessionToken = 0L
    @Volatile private var pendingProjectionData: Pair<Int, Intent>? = null
    @Volatile private var pendingFgsType: Int = ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE

    fun onForegroundStarted(readyToken: Long) {
        main.post {
            if (!session || readyToken != activeSessionToken) return@post
            val projData = pendingProjectionData
            pendingProjectionData = null
            launchLocalCapture(readyToken, projData)
        }
    }

    fun onForegroundFailed(failedToken: Long, message: String) {
        main.post {
            if (!session || failedToken != activeSessionToken) return@post
            pendingProjectionData = null
            fail("无法启动前台服务：$message")
        }
    }

    private fun launchLocalCapture(
        token: Long,
        projectionData: Pair<Int, Intent>?,
    ) {
        captureWorker.execute {
            if (!session || activeSessionToken != token) return@execute
            val projection = if (projectionData != null) {
                try {
                    val mp = context.getSystemService(MediaProjectionManager::class.java)
                        ?.getMediaProjection(projectionData.first, projectionData.second)
                    if (mp == null) {
                        main.post {
                            if (session && activeSessionToken == token) fail("无法获取手机内录权限")
                        }
                        return@execute
                    }
                    mp
                } catch (e: Exception) {
                    main.post {
                        if (session && activeSessionToken == token) {
                            fail("无法启动手机内录：${e.message ?: e.javaClass.simpleName}")
                        }
                    }
                    return@execute
                }
            } else null

            val modeAtStart = activeCaptureMode
            val micModeAtStart = micMode
            val cap = LocalAudioCapture(
                appContext = context,
                contextProvider = {
                    if (modeAtStart == "accessibilityMic") {
                        CallAccessibilityService.activeInstance ?: context
                    } else {
                        context
                    }
                },
                micMode = micModeAtStart,
                projection = projection,
                onBlock = { chunk ->
                    main.post { if (session && running && activeSessionToken == token) audioSink?.success(chunk) }
                },
                onError = { msg ->
                    main.post { if (session && running && activeSessionToken == token) fail(msg) }
                },
                onStatus = { json ->
                    main.post {
                        if (session && running && activeSessionToken == token) {
                            emit(mapOf("event" to "status", "json" to json))
                        }
                    }
                },
                onDiag = { name, fields ->
                    main.post {
                        emit(
                            mapOf(
                                "event" to "diag",
                                "category" to "audio",
                                "name" to name,
                                "fields" to fields,
                            ),
                        )
                    }
                },
            )
            // Start AudioRecord strictly BEFORE emitting "started" so a mic open
            // failure can never put Dart into a zombie recording state.
            val err = cap.start()
            main.post {
                if (!session || activeSessionToken != token) {
                    cap.stopAsync()
                    return@post
                }
                if (err != null) {
                    cap.stopAsync()
                    fail(err)
                    return@post
                }
                localCapture = cap
                running = true
                if (Settings.canDrawOverlays(context)) {
                    overlay.clear()
                    overlay.update(0, emptyList(), "")
                }
                emit(mapOf("event" to "started"))
                notifyState()
            }
        }
    }

    private fun startLocalForeground(
        fgsType: Int,
        projectionData: Pair<Int, Intent>?,
    ): String? {
        val token = ++sessionTokenCounter
        activeSessionToken = token
        pendingFgsType = fgsType
        pendingProjectionData = projectionData
        try {
            val intent = Intent(context, CallService::class.java)
                .putExtra(CallService.EXTRA_FGS_TYPE, fgsType)
                .putExtra(CallService.EXTRA_SESSION_TOKEN, token)
                .putExtra(CallService.EXTRA_TITLE, "KotoTalk 正在记录")
            context.startForegroundService(intent)
        } catch (e: Exception) {
            pendingProjectionData = null
            session = false
            return "无法启动前台服务：${e.message}"
        }
        return null
    }

    private fun begin(service: IVoiceService) {
        triedService = service
        running = true
        val l = Listener()
        listener = l
        Thread({
            // The call's input device: a headset's microphone when the call is on one.
            val out = try { service.startFor(micMode, uids, l) } catch (e: Exception) { null }
            val error = out?.getString("error") ?: if (out == null) "通话服务没有响应" else null
            @Suppress("DEPRECATION")
            val mic = out?.getParcelable<ParcelFileDescriptor>("mic")
            @Suppress("DEPRECATION")
            val speech = out?.getParcelable<ParcelFileDescriptor>("speech")
            @Suppress("DEPRECATION")
            val listen = out?.getParcelable<ParcelFileDescriptor>("listen")
            main.post {
                if (listener !== l) {
                    mic?.close(); speech?.close(); listen?.close()
                    Thread({ try { service.stop() } catch (e: Exception) { } }, "call-stop").start()
                    return@post
                }
                if (error != null || mic == null || speech == null || listen == null) {
                    mic?.close(); speech?.close(); listen?.close()
                    fail(error ?: "通话服务没有返回音频通道")
                    return@post
                }
                speechOut = ParcelFileDescriptor.AutoCloseOutputStream(speech)
                listenOut = ParcelFileDescriptor.AutoCloseOutputStream(listen)
                // A wish made while starting (the user's 说进通话 off from the start).
                if (!wantInject) applyInject(service)
                emit(mapOf("event" to "started"))
                notifyState()
                Thread({ read(mic, l) }, "call-mic-read").start()
            }
        }, "call-start").start()
    }

    /** Forwards the 100 ms blocks (microphone, then what the phone played) until the pipe closes. */
    private fun read(pipe: ParcelFileDescriptor, l: Listener) {
        val buf = ByteArray(VoiceEngine.BLOCK * 4)
        try {
            ParcelFileDescriptor.AutoCloseInputStream(pipe).use { input ->
                while (true) {
                    var filled = 0
                    while (filled < buf.size) {
                        val n = input.read(buf, filled, buf.size - filled)
                        if (n < 0) break
                        filled += n
                    }
                    if (filled < buf.size) break
                    val chunk = buf.copyOf()
                    main.post { if (listener === l) audioSink?.success(chunk) }
                }
            }
        } catch (e: IOException) {
            // Closed by stop() or by the service.
        }
        main.postDelayed({ if (listener === l && running) fail("麦克风录音中断，通话翻译已停止") }, 300)
    }

    private fun uidsOf(arguments: Any?): IntArray =
        (arguments as? List<*>)?.mapNotNull { (it as? Number)?.toInt() }?.toIntArray() ?: IntArray(0)

    private fun applyInject(service: IVoiceService?) {
        service ?: return
        val asked = SystemClock.elapsedRealtime()
        injectWorker.execute {
            val on = wantInject
            try { service.setInject(on) } catch (e: Exception) { }
            // How long a switch takes to reach the engine: pass-through holds the user's voice
            // back 150 ms so a press to talk privately lands first (adb logcat -s CallTranslate).
            Log.i("CallTranslate", "inject $on reached the engine after ${SystemClock.elapsedRealtime() - asked} ms")
        }
    }

    private fun write(writer: java.util.concurrent.Executor, out: FileOutputStream?, pcm: ByteArray) {
        out ?: return
        writer.execute { try { out.write(pcm) } catch (e: IOException) { } }
    }

    /**
     * Speech for the user only. The engine plays it on the call's headset and nowhere else (it
     * reports in the status why not); the first write of a session turns it on.
     */
    private fun listen(pcm: ByteArray) {
        if (listenOut == null) return
        if (listenVolume == 0f) {
            listenVolume = 1f
            val service = shizuku.voice()
            listenWorker.execute { try { service?.setListen(1f) } catch (e: Exception) { } }
        }
        write(listenWriter, listenOut, pcm)
    }

    private fun fail(message: String) {
        if (!session) return
        stop(message)
        sessionError = message
        notifyState()
    }

    /** Automatically hides the live floating caption bar while KotoTalk is in the foreground. */
    fun setAppForeground(inForeground: Boolean) {
        overlay.setForegroundSuppressed(inForeground)
    }

    private fun hideOverlay() {
        overlay.hide()
        overlay.clear()
    }

    /** 停止 in the notification or on the caption bar: the user's own stop. */
    fun stopFromNotification() {
        // No reason: the user's own stop, not a failure to show.
        if (session) emit(mapOf("event" to "ended"))
        stop("从通知栏停止", tell = false)
    }

    /** 标重点 in the notification: asks Dart to add a timestamped highlight note. */
    fun bookmarkFromNotification() {
        if (session) emit(mapOf("event" to "bookmark"))
    }

    fun stop(reason: String, tell: Boolean = true) {
        if (!session) return
        val wasRunning = running
        val wasShizuku = activeCaptureMode == "shizuku"
        activeSessionToken = ++sessionTokenCounter
        pendingProjectionData = null
        pendingProjectionCallback = null
        session = false
        running = false
        sessionError = null
        listener = null
        localCapture?.stopAsync()
        localCapture = null
        speechOut?.let { out -> speechWriter.execute { try { out.close() } catch (e: IOException) { } } }
        listenOut?.let { out -> listenWriter.execute { try { out.close() } catch (e: IOException) { } } }
        speechOut = null
        listenOut = null
        if (wasShizuku) {
            val service = shizuku.voice()
            Thread({
                if (wasRunning) try { service?.stop() } catch (e: Exception) { }
                main.post { if (!session) shizuku.removeVoiceService() }
            }, "call-stop").start()
        }
        context.stopService(Intent(context, CallService::class.java))
        hideOverlay()
        if (tell) emit(mapOf("event" to "ended", "reason" to reason))
        notifyState()
    }
}
