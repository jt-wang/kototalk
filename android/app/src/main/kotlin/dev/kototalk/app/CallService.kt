package dev.kototalk.app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.net.wifi.WifiManager
import android.os.Build
import android.os.IBinder
import android.os.PowerManager
import android.os.SystemClock

/**
 * Keeps the process (and its Dart engine) alive during a meeting or call.
 * Acquires both a scoped partial WakeLock and a low-latency WifiLock so Doze
 * and screen-off Wi-Fi sleep never stall `AudioRecord` or STT uploads.
 * Routes foreground-ready / failed directly to [Bridge] so an older service's
 * async `onDestroy()` can never wipe a new session's callback.
 */
class CallService : Service() {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val bridge = (application as CallApp).bridge
        when (intent?.action) {
            ACTION_STOP -> {
                bridge.stopFromNotification()
                stopSelf()
                return START_NOT_STICKY
            }
            ACTION_BOOKMARK -> {
                bridge.bookmarkFromNotification()
                return START_NOT_STICKY
            }
        }
        val fgsType = intent?.getIntExtra(EXTRA_FGS_TYPE, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
            ?: ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
        val token = intent?.getLongExtra(EXTRA_SESSION_TOKEN, 0L) ?: 0L
        val title = intent?.getStringExtra(EXTRA_TITLE) ?: "KotoTalk 正在开始…"
        try {
            acquireLocks()
            startForeground(ID, build(this, title, "", emptyList(), publicVisible = true), fgsType)
            bridge.onForegroundStarted(token)
        } catch (e: Exception) {
            releaseLocks()
            bridge.onForegroundFailed(token, e.message ?: e.javaClass.simpleName)
            stopSelf(startId)
        }
        return START_NOT_STICKY
    }

    private fun acquireLocks() {
        try {
            if (wakeLock?.isHeld != true) {
                val pm = getSystemService(PowerManager::class.java)
                wakeLock = pm?.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "kototalk:recording")?.apply {
                    setReferenceCounted(false)
                    acquire(4L * 60L * 60L * 1000L) // 4-hour safety cap
                }
            }
        } catch (_: Exception) {
        }
        try {
            if (wifiLock?.isHeld != true) {
                val wm = applicationContext.getSystemService(WifiManager::class.java)
                @Suppress("DEPRECATION")
                val mode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY
                } else {
                    WifiManager.WIFI_MODE_FULL_HIGH_PERF
                }
                wifiLock = wm?.createWifiLock(mode, "kototalk:wifi")?.apply {
                    setReferenceCounted(false)
                    acquire()
                }
            }
        } catch (_: Exception) {
        }
    }

    private fun releaseLocks() {
        try {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        } catch (_: Exception) {
        }
        wakeLock = null
        try {
            if (wifiLock?.isHeld == true) wifiLock?.release()
        } catch (_: Exception) {
        }
        wifiLock = null
    }

    override fun onDestroy() {
        releaseLocks()
        super.onDestroy()
    }

    override fun onBind(intent: Intent?): IBinder? = null

    companion object {
        private const val CHANNEL = "call"
        private const val ID = 1
        private const val ACTION_STOP = "dev.kototalk.app.STOP"
        private const val ACTION_BOOKMARK = "dev.kototalk.app.BOOKMARK"
        private const val MIN_UPDATE_INTERVAL_MS = 500L
        const val EXTRA_FGS_TYPE = "fgsType"
        const val EXTRA_TITLE = "title"
        const val EXTRA_SESSION_TOKEN = "sessionToken"

        @Volatile private var channelCreated = false
        @Volatile private var lastNotifyAtMs = 0L
        @Volatile private var lastTitle = ""

        private fun ensureChannel(context: Context): NotificationManager {
            val nm = context.getSystemService(NotificationManager::class.java)
            if (!channelCreated) {
                nm.createNotificationChannel(
                    NotificationChannel(CHANNEL, "会议与通话记录", NotificationManager.IMPORTANCE_LOW),
                )
                channelCreated = true
            }
            return nm
        }

        fun build(
            context: Context,
            title: String,
            text: String,
            lines: List<String> = emptyList(),
            publicVisible: Boolean = true,
        ): Notification {
            ensureChannel(context)
            val open = PendingIntent.getActivity(
                context,
                0,
                Intent(context, MainActivity::class.java),
                PendingIntent.FLAG_IMMUTABLE,
            )
            val bookmark = PendingIntent.getService(
                context,
                2,
                Intent(context, CallService::class.java).setAction(ACTION_BOOKMARK),
                PendingIntent.FLAG_IMMUTABLE,
            )
            val stop = PendingIntent.getService(
                context,
                1,
                Intent(context, CallService::class.java).setAction(ACTION_STOP),
                PendingIntent.FLAG_IMMUTABLE,
            )

            val builder = Notification.Builder(context, CHANNEL)
                .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                .setContentTitle(title)
                .setContentText(text)
                .setContentIntent(open)
                .setOngoing(true)
                .setOnlyAlertOnce(true)
                .addAction(Notification.Action.Builder(null, "标重点", bookmark).build())
                .addAction(Notification.Action.Builder(null, "停止", stop).build())

            if (lines.isNotEmpty()) {
                val style = Notification.InboxStyle().setBigContentTitle(title)
                for (line in lines.take(5)) {
                    style.addLine(line)
                }
                builder.setStyle(style)
            } else if (text.isNotEmpty()) {
                builder.setStyle(Notification.BigTextStyle().bigText(text))
            }

            if (publicVisible) {
                builder.setVisibility(Notification.VISIBILITY_PUBLIC)
            } else {
                builder.setVisibility(Notification.VISIBILITY_PRIVATE)
                val redacted = Notification.Builder(context, CHANNEL)
                    .setSmallIcon(android.R.drawable.ic_btn_speak_now)
                    .setContentTitle("KotoTalk 正在记录")
                    .setContentText("解锁后查看实时转写与总结")
                    .setOngoing(true)
                    .build()
                builder.setPublicVersion(redacted)
            }

            if (Build.VERSION.SDK_INT >= 36) {
                try {
                    val m = builder.javaClass.getMethod("setRequestPromotedOngoing", Boolean::class.javaPrimitiveType)
                    m.invoke(builder, true)
                } catch (_: Exception) {
                }
            }
            return builder.build()
        }

        fun update(context: Context, title: String, text: String) {
            val now = SystemClock.elapsedRealtime()
            if (title == lastTitle && now - lastNotifyAtMs < MIN_UPDATE_INTERVAL_MS) return
            lastTitle = title
            lastNotifyAtMs = now
            ensureChannel(context).notify(ID, build(context, title, text))
        }

        fun updateGlance(
            context: Context,
            title: String,
            lines: List<String>,
            publicVisible: Boolean,
        ) {
            val now = SystemClock.elapsedRealtime()
            if (title == lastTitle && now - lastNotifyAtMs < MIN_UPDATE_INTERVAL_MS) return
            lastTitle = title
            lastNotifyAtMs = now
            val summary = lines.firstOrNull() ?: "正在记录"
            ensureChannel(context).notify(ID, build(context, title, summary, lines, publicVisible))
        }
    }
}
