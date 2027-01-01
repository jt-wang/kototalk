package dev.kototalk.app

import android.Manifest
import android.content.Context
import android.content.Intent
import android.media.projection.MediaProjectionManager
import android.os.Build
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache

class MainActivity : FlutterActivity() {
    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        FlutterEngineCache.getInstance().get(CallApp.ENGINE_ID)

    // The engine outlives the activity: a running call keeps going.
    override fun shouldDestroyEngineWithHost(): Boolean = false

    override fun onResume() {
        super.onResume()
        val bridge = (application as CallApp).bridge
        bridge.activity = this
        bridge.setAppForeground(true)
        setShowWhenLockedCompat(bridge.keepShowWhenLocked)
        bridge.notifyState()
    }

    override fun onPause() {
        val bridge = (application as CallApp).bridge
        bridge.activity = null
        bridge.setAppForeground(false)
        super.onPause()
    }

    fun requestNotifications() {
        if (Build.VERSION.SDK_INT >= 33) {
            requestPermissions(arrayOf(Manifest.permission.POST_NOTIFICATIONS), 1)
        }
    }

    /** Everyday mic capture, 试音 and 手机本地 record with the app's own permission. */
    fun requestMic() {
        requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), 2)
    }

    fun requestMediaProjection(callback: (Int, Intent?) -> Unit) {
        val mpm = getSystemService(MediaProjectionManager::class.java)
        if (mpm == null) {
            callback(RESULT_CANCELED, null)
            return
        }
        (application as CallApp).bridge.pendingProjectionCallback = callback
        @Suppress("DEPRECATION")
        startActivityForResult(mpm.createScreenCaptureIntent(), REQ_MEDIA_PROJECTION)
    }

    fun setShowWhenLockedCompat(enabled: Boolean) {
        runOnUiThread {
            setShowWhenLocked(enabled)
        }
    }

    @Deprecated("Deprecated in Java")
    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        @Suppress("DEPRECATION")
        super.onActivityResult(requestCode, resultCode, data)
        if (requestCode == REQ_MEDIA_PROJECTION) {
            val bridge = (application as CallApp).bridge
            val cb = bridge.pendingProjectionCallback
            bridge.pendingProjectionCallback = null
            cb?.invoke(resultCode, data)
        }
    }

    override fun onRequestPermissionsResult(requestCode: Int, permissions: Array<out String>, grantResults: IntArray) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        (application as CallApp).bridge.notifyState()
    }

    companion object {
        private const val REQ_MEDIA_PROJECTION = 1004
    }
}
