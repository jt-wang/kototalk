package dev.kototalk.app

import android.app.Application
import dev.kototalk.callaudio.ShizukuClient
import io.flutter.FlutterInjector
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterEngineCache
import io.flutter.embedding.engine.dart.DartExecutor

/**
 * Owns the Flutter engine for the whole process, so the call (Soniox, the agent) keeps running
 * while the meeting app is in front. The foreground service keeps the process alive during a call.
 */
class CallApp : Application() {
    lateinit var bridge: Bridge
        private set

    override fun onCreate() {
        super.onCreate()
        ShizukuClient.get().init(this)
        val engine = FlutterEngine(this)
        bridge = Bridge(this, engine.dartExecutor.binaryMessenger)
        engine.dartExecutor.executeDartEntrypoint(
            DartExecutor.DartEntrypoint(FlutterInjector.instance().flutterLoader().findAppBundlePath(), "main"),
        )
        FlutterEngineCache.getInstance().put(ENGINE_ID, engine)
    }

    companion object {
        const val ENGINE_ID = "call"
    }
}
