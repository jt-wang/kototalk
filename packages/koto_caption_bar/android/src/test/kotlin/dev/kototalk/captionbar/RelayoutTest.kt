package dev.kototalk.captionbar

import android.content.pm.ActivityInfo
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class RelayoutTest {
    @Test
    fun rotationSizeAndFontScaleLayTheBarOutAgain() {
        assertTrue(CaptionOverlay.relayoutFor(ActivityInfo.CONFIG_ORIENTATION or ActivityInfo.CONFIG_SCREEN_SIZE))
        assertTrue(CaptionOverlay.relayoutFor(ActivityInfo.CONFIG_SCREEN_SIZE))
        assertTrue(CaptionOverlay.relayoutFor(ActivityInfo.CONFIG_FONT_SCALE))
        assertTrue(CaptionOverlay.relayoutFor(ActivityInfo.CONFIG_FONT_SCALE or ActivityInfo.CONFIG_UI_MODE))
    }

    @Test
    fun darkModeAndLanguageLeaveTheBar() {
        assertFalse(CaptionOverlay.relayoutFor(ActivityInfo.CONFIG_UI_MODE))
        assertFalse(CaptionOverlay.relayoutFor(ActivityInfo.CONFIG_LOCALE or ActivityInfo.CONFIG_LAYOUT_DIRECTION))
        assertFalse(CaptionOverlay.relayoutFor(0))
    }

    @Test
    fun foregroundSuppressionHidesLiveOverlayButKeepsPreviewVisible() {
        assertFalse(CaptionOverlay.shouldShowWindow(active = false, suppressed = false, previewMode = false))
        assertTrue(CaptionOverlay.shouldShowWindow(active = true, suppressed = false, previewMode = false))
        assertFalse(CaptionOverlay.shouldShowWindow(active = true, suppressed = true, previewMode = false))
        assertTrue(CaptionOverlay.shouldShowWindow(active = true, suppressed = true, previewMode = true))
    }
}
