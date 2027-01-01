package dev.kototalk.captionbar

import io.flutter.embedding.engine.plugins.FlutterPlugin

/**
 * Registers nothing: each app shows the bar from its own Bridge ([CaptionOverlay]). The plugin
 * only brings the class and the overlay permission.
 */
class CaptionBarPlugin : FlutterPlugin {
    override fun onAttachedToEngine(binding: FlutterPlugin.FlutterPluginBinding) {}
    override fun onDetachedFromEngine(binding: FlutterPlugin.FlutterPluginBinding) {}
}
