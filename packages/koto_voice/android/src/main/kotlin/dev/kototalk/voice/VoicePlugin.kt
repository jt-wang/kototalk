package dev.kototalk.voice

import android.os.Handler
import android.os.Looper
import io.flutter.embedding.engine.plugins.FlutterPlugin
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors

/**
 * 手机本地 (LocalEngine.kt) and 试音 (SoundCheck.kt) for Dart, on `dev.kototalk/voice`. Events
 * (`local`, `localDownload`, `check`) go out on `dev.kototalk/voice/events`. Neither uses
 * Shizuku, so an app's own Bridge needs nothing for them.
 */
class VoicePlugin : FlutterPlugin, EventChannel.StreamHandler {
    private lateinit var methods: MethodChannel
    private lateinit var events: EventChannel
    private val main = Handler(Looper.getMainLooper())
    private var sink: EventChannel.EventSink? = null
    private lateinit var local: LocalEngine
    private lateinit var check: SoundCheck
    /** 试音: its own worker, playback blocks until it has played. */
    private lateinit var checkWorker: ExecutorService

    private fun emit(event: Map<String, Any?>) = main.post { sink?.success(event) }

    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        val context = binding.applicationContext
        local = LocalEngine(context) { emit(it) }
        check = SoundCheck(context) { emit(it) }
        checkWorker = Executors.newSingleThreadExecutor()
        events = EventChannel(binding.binaryMessenger, "dev.kototalk/voice/events")
        events.setStreamHandler(this)
        methods = MethodChannel(binding.binaryMessenger, "dev.kototalk/voice")
        methods.setMethodCallHandler { call, result ->
            if (local.handle(call, result)) return@setMethodCallHandler
            when (call.method) {
                "checkRecord" -> result.success(check.record())
                "checkStop" -> checkWorker.execute { check.stop(); main.post { result.success(null) } }
                "checkPlay" -> {
                    val pcm = call.argument<ByteArray>("pcm")!!
                    val rate = call.argument<Int>("rate")!!
                    checkWorker.execute {
                        val out = try { check.play(pcm, rate) } catch (e: Exception) {
                            mapOf("played" to false, "reason" to "播放失败：${e.message}")
                        }
                        main.post { result.success(out) }
                    }
                }
                "checkPlayStop" -> { check.playStop(); result.success(null) }
                else -> result.notImplemented()
            }
        }
    }

    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {
        methods.setMethodCallHandler(null)
        events.setStreamHandler(null)
        check.playStop()
        checkWorker.execute { check.stop() }
        checkWorker.shutdown()
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) { sink = events }
    override fun onCancel(arguments: Any?) { sink = null }
}
