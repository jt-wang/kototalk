package dev.kototalk.securestore

import android.app.Activity
import android.app.KeyguardManager
import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Intent
import android.hardware.biometrics.BiometricManager.Authenticators
import android.hardware.biometrics.BiometricPrompt
import android.os.Build
import android.os.CancellationSignal
import android.os.PersistableBundle
import android.provider.Settings
import android.view.ViewTreeObserver
import android.view.WindowManager
import com.google.android.gms.common.ConnectionResult
import com.google.android.gms.common.GoogleApiAvailability
import com.google.android.gms.common.api.ApiException
import com.google.android.gms.common.api.CommonStatusCodes
import com.google.android.gms.common.moduleinstall.InstallStatusListener
import com.google.android.gms.common.moduleinstall.ModuleInstall
import com.google.android.gms.common.moduleinstall.ModuleInstallClient
import com.google.android.gms.common.moduleinstall.ModuleInstallRequest
import com.google.android.gms.common.moduleinstall.ModuleInstallStatusUpdate.InstallState
import com.google.mlkit.vision.barcode.common.Barcode
import com.google.mlkit.vision.codescanner.GmsBarcodeScannerOptions
import com.google.mlkit.vision.codescanner.GmsBarcodeScanning
import io.flutter.embedding.engine.plugins.activity.ActivityAware
import io.flutter.embedding.engine.plugins.activity.ActivityPluginBinding
import io.flutter.plugin.common.PluginRegistry
import java.util.UUID
import android.content.Context
import android.content.SharedPreferences
import android.os.Handler
import android.os.Looper
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.Base64
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.security.KeyStore
import java.security.UnrecoverableKeyException
import java.util.concurrent.Executors
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

class KotoSecureStorePlugin : FlutterPlugin, MethodChannel.MethodCallHandler, ActivityAware, PluginRegistry.ActivityResultListener {
    private companion object {
        const val ALIAS = "koto_secure_store_v1"
        const val PROVIDER = "AndroidKeyStore"
    }
    private lateinit var channel: MethodChannel
    private lateinit var prefs: SharedPreferences
    private val main = Handler(Looper.getMainLooper())
    private var executor = Executors.newSingleThreadExecutor()
    private var host: ActivityPluginBinding? = null
    private var auth: MethodChannel.Result? = null
    private class ScanRequest(val result: MethodChannel.Result, val modules: ModuleInstallClient) {
        var listener: InstallStatusListener? = null
        fun stopListening() {
            listener?.let { modules.unregisterListener(it) }
            listener = null
        }
    }
    private var scanRequest: ScanRequest? = null
    private var requestCode = 0x5240
    private var signal: CancellationSignal? = null
    private lateinit var clipboard: ClipboardManager
    private lateinit var clipPrefs: SharedPreferences
    private var marker: String? = null
    private var expiresAtMillis = 0L
    private val expiry = Runnable { checkClip() }
    private val changed = ClipboardManager.OnPrimaryClipChangedListener { checkClip() }
    private val focus = ViewTreeObserver.OnWindowFocusChangeListener { focused -> if (focused) checkClip() }

    override fun onAttachedToActivity(binding: ActivityPluginBinding) {
        host = binding
        binding.addActivityResultListener(this)
        binding.activity.window.decorView.viewTreeObserver.addOnWindowFocusChangeListener(focus)
        checkClip()
    }
    override fun onDetachedFromActivity() {
        cancelScan()
        host?.activity?.window?.decorView?.viewTreeObserver?.removeOnWindowFocusChangeListener(focus)
        host?.removeActivityResultListener(this)
        host = null
        val pending = auth
        auth = null
        signal?.cancel()
        signal = null
        pending?.success(false)
    }
    override fun onDetachedFromActivityForConfigChanges() = onDetachedFromActivity()
    override fun onReattachedToActivityForConfigChanges(binding: ActivityPluginBinding) = onAttachedToActivity(binding)
    override fun onActivityResult(request: Int, code: Int, data: Intent?): Boolean {
        val pending = auth ?: return false
        if (request != requestCode || Build.VERSION.SDK_INT >= 29) return false
        auth = null
        pending.success(code == Activity.RESULT_OK)
        return true
    }

    @Suppress("DEPRECATION")
    private fun confirm(activity: Activity, reason: String, result: MethodChannel.Result) {
        val lock = activity.getSystemService(Context.KEYGUARD_SERVICE) as KeyguardManager
        if (!lock.isDeviceSecure) { result.error("not_secure", "未设置锁屏密码", null); return }
        if (auth != null) { result.error("auth_failed", "正在确认身份", null); return }
        auth = result
        try {
            if (Build.VERSION.SDK_INT < 29) {
                val intent = requireNotNull(lock.createConfirmDeviceCredentialIntent(reason, null))
                requestCode = if (requestCode == 0x62ff) 0x5240 else requestCode + 1
                activity.startActivityForResult(intent, requestCode)
                return
            }
            val prompt = BiometricPrompt.Builder(activity).setTitle(reason).apply {
                if (Build.VERSION.SDK_INT >= 30) setAllowedAuthenticators(Authenticators.BIOMETRIC_STRONG or Authenticators.DEVICE_CREDENTIAL)
                else setDeviceCredentialAllowed(true)
            }.build()
            val cancel = CancellationSignal()
            signal = cancel
            prompt.authenticate(cancel, activity.mainExecutor, object : BiometricPrompt.AuthenticationCallback() {
                override fun onAuthenticationSucceeded(value: BiometricPrompt.AuthenticationResult) {
                    if (auth !== result) return
                    auth = null; signal = null; result.success(true)
                }
                override fun onAuthenticationError(code: Int, message: CharSequence) {
                    if (auth !== result) return
                    auth = null; signal = null
                    if (code == BiometricPrompt.BIOMETRIC_ERROR_USER_CANCELED) result.success(false)
                    else if (code == BiometricPrompt.BIOMETRIC_ERROR_NO_DEVICE_CREDENTIAL) result.error("not_secure", message.toString(), null)
                    else result.error("auth_failed", message.toString(), null)
                }
            })
        } catch (e: Exception) {
            auth = null; signal = null; result.error("auth_failed", e.javaClass.simpleName, null)
        }
    }

    private fun stopWatchingClip() {
        if (marker != null) clipboard.removePrimaryClipChangedListener(changed)
        main.removeCallbacks(expiry)
    }
    private fun forgetClip() {
        stopWatchingClip()
        check(clipPrefs.edit().clear().commit())
        marker = null
        expiresAtMillis = 0L
    }
    private fun checkClip() {
        val expected = marker ?: return
        if (host?.activity?.hasWindowFocus() != true) return
        val label = clipboard.primaryClipDescription?.label?.toString()
        if (label != expected) { forgetClip(); return }
        val remaining = expiresAtMillis - System.currentTimeMillis()
        main.removeCallbacks(expiry)
        if (remaining > 0) { main.postDelayed(expiry, remaining); return }
        if (Build.VERSION.SDK_INT >= 28) clipboard.clearPrimaryClip()
        else clipboard.setPrimaryClip(ClipData.newPlainText("", ""))
        forgetClip()
    }
    private fun copy(text: String, seconds: Int) {
        val tag = UUID.randomUUID().toString()
        val clip = ClipData.newPlainText(tag, text)
        if (Build.VERSION.SDK_INT >= 24) clip.description.extras = PersistableBundle().apply {
            putBoolean(if (Build.VERSION.SDK_INT >= 33) ClipDescription.EXTRA_IS_SENSITIVE else "android.content.extra.IS_SENSITIVE", true)
        }
        val deadline = System.currentTimeMillis() + seconds * 1000L
        check(clipPrefs.edit().putString("marker", tag).putLong("expiresAtMillis", deadline).commit())
        stopWatchingClip()
        marker = tag
        expiresAtMillis = deadline
        clipboard.setPrimaryClip(clip)
        clipboard.addPrimaryClipChangedListener(changed)
        checkClip()
    }

    private fun cancelScan() {
        val request = scanRequest ?: return
        scanRequest = null
        request.stopListening()
        request.result.success(null)
    }

    private fun scanQrCode(activity: Activity, result: MethodChannel.Result) {
        cancelScan()
        val ctx = activity.applicationContext
        val code = GoogleApiAvailability.getInstance().isGooglePlayServicesAvailable(ctx)
        if (code != ConnectionResult.SUCCESS) {
            result.error("play_services_missing", "GooglePlayServicesUtil ${code}", null)
            return
        }
        val scanner = GmsBarcodeScanning.getClient(activity, GmsBarcodeScannerOptions.Builder()
            .setBarcodeFormats(Barcode.FORMAT_QR_CODE).build())
        val modules = ModuleInstall.getClient(ctx)
        val availabilityTask = modules.areModulesAvailable(scanner)
        val request = ScanRequest(result, modules)
        scanRequest = request
        fun failureDetail(e: Exception): String = if (e is ApiException) {
            "ApiException ${e.statusCode} ${CommonStatusCodes.getStatusCodeString(e.statusCode)}"
        } else {
            e.javaClass.simpleName
        }
        fun downloadFailed(message: String) {
            scanRequest = null
            result.error("scanner_download_failed", message, null)
        }
        fun startScan() {
            if (scanRequest !== request) return
            scanner.startScan().addOnCompleteListener { task ->
                if (scanRequest !== request) return@addOnCompleteListener
                scanRequest = null
                when {
                    task.isCanceled -> result.success(null)
                    task.isSuccessful -> result.success(task.result.rawValue)
                    else -> result.error("scan_failed", task.exception?.let(::failureDetail), null)
                }
            }
        }
        availabilityTask.addOnSuccessListener available@{ availability ->
            if (scanRequest !== request) return@available
            if (availability.areModulesAvailable()) { startScan(); return@available }
            fun finishInstall(error: String? = null) {
                // Both the task and the status listener deliver on the main thread.
                if (request.listener == null) return
                request.stopListening()
                if (error == null) startScan() else downloadFailed(error)
            }
            val listener = InstallStatusListener { update ->
                if (scanRequest !== request) return@InstallStatusListener
                when (update.installState) {
                    InstallState.STATE_COMPLETED -> finishInstall()
                    InstallState.STATE_FAILED, InstallState.STATE_CANCELED ->
                        finishInstall("install state=${update.installState} error=${update.errorCode}")
                }
            }
            request.listener = listener
            val install = ModuleInstallRequest.newBuilder().addApi(scanner).setListener(listener).build()
            modules.installModules(install)
                .addOnSuccessListener { if (scanRequest === request && it.areModulesAlreadyInstalled()) finishInstall() }
                .addOnFailureListener { if (scanRequest === request) finishInstall(failureDetail(it)) }
        }.addOnFailureListener { if (scanRequest === request) downloadFailed(failureDetail(it)) }
    }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        if (executor.isShutdown) executor = Executors.newSingleThreadExecutor()
        clipboard = binding.applicationContext.getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        clipPrefs = binding.applicationContext.getSharedPreferences("koto_clip", Context.MODE_PRIVATE)
        marker = clipPrefs.getString("marker", null)
        expiresAtMillis = clipPrefs.getLong("expiresAtMillis", 0L)
        if (marker != null) clipboard.addPrimaryClipChangedListener(changed)
        prefs = binding.applicationContext.getSharedPreferences("koto_secure_store", Context.MODE_PRIVATE)
        channel = MethodChannel(binding.binaryMessenger, "koto_secure_store")
        channel.setMethodCallHandler(this)
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        stopWatchingClip()
        channel.setMethodCallHandler(null)
        executor.shutdown()
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method == "cancelScan") { cancelScan(); result.success(null); return }
        if (call.method == "deviceModel") { result.success("${Build.MANUFACTURER} ${Build.MODEL}"); return }
        if (call.method in listOf("confirmOwner", "setSecureScreen", "copySensitive", "openAppSettings", "scanQrCode")) {
            val activity = host?.activity
            if (activity == null) { result.error(if (call.method == "scanQrCode") "scan_failed" else "auth_failed", "未找到当前窗口", null); return }
            try {
                when (call.method) {
                    "scanQrCode" -> { scanQrCode(activity, result); return }
                    "confirmOwner" -> { confirm(activity, requireNotNull(call.argument<String>("reason")), result); return }
                    "copySensitive" -> copy(requireNotNull(call.argument<String>("text")), call.argument<Int>("clearAfterSeconds") ?: 60)
                    "setSecureScreen" -> if (call.argument<Boolean>("enabled") == true) activity.window.addFlags(WindowManager.LayoutParams.FLAG_SECURE) else activity.window.clearFlags(WindowManager.LayoutParams.FLAG_SECURE)
                    "openAppSettings" -> activity.startActivity(Intent(Settings.ACTION_SECURITY_SETTINGS))
                }
                result.success(null)
            } catch (e: Exception) { result.error("platform_error", e.javaClass.simpleName, null) }
            return
        }
        if (call.method !in listOf("read", "write", "delete")) { result.notImplemented(); return }
        executor.execute {
            try {
                val key = requireNotNull(call.argument<String>("key"))
                val value = when (call.method) {
                    "read" -> read(key)
                    "write" -> { write(key, requireNotNull(call.argument<String>("value"))); null }
                    else -> { delete(key); null }
                }
                main.post { result.success(value) }
            } catch (e: Exception) {
                val code = if (call.method == "read") "secret_unreadable" else "keystore_error"
                main.post { result.error(code, e.javaClass.simpleName, null) }
            }
        }
    }

    private fun existingKey(): SecretKey? = KeyStore.getInstance(PROVIDER).apply { load(null) }
        .getKey(ALIAS, null) as SecretKey?

    private fun generateKey(): SecretKey = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, PROVIDER).run {
        init(KeyGenParameterSpec.Builder(ALIAS, KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT)
            .setKeySize(256).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setRandomizedEncryptionRequired(true).build())
        this.generateKey()
    }

    private fun write(key: String, value: String) {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        try {
            cipher.init(Cipher.ENCRYPT_MODE, existingKey() ?: generateKey())
        } catch (e: Exception) {
            if (e !is KeyPermanentlyInvalidatedException && e !is UnrecoverableKeyException) throw e
            cipher.init(Cipher.ENCRYPT_MODE, generateKey())
        }
        val ciphertext = cipher.doFinal(value.toByteArray(Charsets.UTF_8))
        val encoded = Base64.encodeToString(cipher.iv, Base64.NO_WRAP) + ":" +
            Base64.encodeToString(ciphertext, Base64.NO_WRAP)
        check(prefs.edit().putString(key, encoded).commit())
    }

    private fun read(key: String): String? {
        val encoded = prefs.getString(key, null) ?: return null
        val secret = existingKey() ?: throw UnrecoverableKeyException()
        val (iv, ciphertext) = encoded.split(':', limit = 2)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, secret, GCMParameterSpec(128, Base64.decode(iv, Base64.NO_WRAP)))
        return String(cipher.doFinal(Base64.decode(ciphertext, Base64.NO_WRAP)), Charsets.UTF_8)
    }

    private fun delete(key: String) { check(prefs.edit().remove(key).commit()) }
}
