package dev.kototalk.app

import android.accessibilityservice.AccessibilityService
import android.view.accessibility.AccessibilityEvent

/**
 * Optional minimal AccessibilityService strictly used to qualify KotoTalk for
 * Android 10+ concurrent `VOICE_RECOGNITION` audio capture during speakerphone
 * VoIP calls (zero UI scraping, `canRetrieveWindowContent="false"`).
 */
class CallAccessibilityService : AccessibilityService() {
    override fun onServiceConnected() {
        super.onServiceConnected()
        activeInstance = this
        (application as? CallApp)?.bridge?.notifyState()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // Intentionally empty: zero screen reading or UI scraping.
    }

    override fun onInterrupt() {}

    override fun onDestroy() {
        if (activeInstance === this) activeInstance = null
        (application as? CallApp)?.bridge?.notifyState()
        super.onDestroy()
    }

    companion object {
        @Volatile
        var activeInstance: CallAccessibilityService? = null
    }
}
