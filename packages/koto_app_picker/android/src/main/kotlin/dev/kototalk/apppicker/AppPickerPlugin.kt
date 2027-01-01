package dev.kototalk.apppicker

import android.content.Context
import android.content.pm.LauncherApps
import android.graphics.Bitmap
import android.graphics.Canvas
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.os.UserManager
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodChannel
import java.io.ByteArrayOutputStream

/** "apps" on dev.kototalk.apppicker: the phone's apps for the picker (lib/app_picker.dart). */
class AppPickerPlugin : FlutterPlugin {
    private var channel: MethodChannel? = null

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val context = binding.applicationContext
        val main = Handler(Looper.getMainLooper())
        channel = MethodChannel(binding.binaryMessenger, "dev.kototalk.apppicker").apply {
            setMethodCallHandler { call, result ->
                when (call.method) {
                    // Icons make it slow: off the main thread.
                    "apps" -> Thread({
                        val apps = try { installedApps(context) } catch (e: Exception) { emptyList() }
                        main.post { result.success(apps) }
                    }, "apps").start()
                    else -> result.notImplemented()
                }
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        channel?.setMethodCallHandler(null)
        channel = null
    }

    /**
     * Every launchable app in every profile of this user (personal, work, private space when
     * unlocked), one entry per app and profile, with its badged icon as PNG. LauncherApps sees
     * apps in the other profiles; their uid carries the profile (10xxxxx).
     */
    private fun installedApps(context: Context): List<Map<String, Any?>> {
        val launcher = context.getSystemService(LauncherApps::class.java)
        val me = Process.myUserHandle()
        val px = (40 * context.resources.displayMetrics.density).toInt()
        return launcher.profiles.flatMap { user ->
            val profile = when {
                user == me -> "personal"
                Build.VERSION.SDK_INT >= 35 && launcher.getLauncherUserInfo(user)?.userType ==
                    UserManager.USER_TYPE_PROFILE_PRIVATE -> "private"
                else -> "work"
            }
            launcher.getActivityList(null, user)
                .filter { it.applicationInfo.packageName != context.packageName }
                .distinctBy { it.applicationInfo.packageName }
                .map { a ->
                    val icon = try {
                        val d = a.getBadgedIcon(0)
                        val bmp = Bitmap.createBitmap(px, px, Bitmap.Config.ARGB_8888)
                        d.setBounds(0, 0, px, px)
                        d.draw(Canvas(bmp))
                        ByteArrayOutputStream().also { bmp.compress(Bitmap.CompressFormat.PNG, 100, it) }.toByteArray()
                    } catch (e: Exception) { null }
                    // The system's own name for an app outside the personal profile, as in the
                    // share sheet and Settings (e.g. "Work Chrome"), for places without the icon.
                    val badged = context.packageManager.getUserBadgedLabel(a.label, user).toString()
                    mapOf("pkg" to a.applicationInfo.packageName, "uid" to a.applicationInfo.uid,
                        "profile" to profile, "label" to a.label.toString(), "badgedLabel" to badged,
                        "icon" to icon)
                }
        }
    }
}
