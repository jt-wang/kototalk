package dev.kototalk.callaudio;

import androidx.annotation.NonNull;

import io.flutter.embedding.engine.plugins.FlutterPlugin;

/**
 * Registers nothing: each app talks to the engine through its own Bridge (ShizukuClient,
 * IVoiceService). The plugin only brings the engine's classes, AIDL and manifest entries.
 */
public final class CallAudioPlugin implements FlutterPlugin {
    @Override
    public void onAttachedToEngine(@NonNull FlutterPluginBinding binding) { }

    @Override
    public void onDetachedFromEngine(@NonNull FlutterPluginBinding binding) { }
}
