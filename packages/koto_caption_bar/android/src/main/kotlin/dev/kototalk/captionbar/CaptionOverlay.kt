package dev.kototalk.captionbar

import android.annotation.SuppressLint
import android.content.ComponentCallbacks
import android.content.Context
import android.content.pm.ActivityInfo
import android.content.res.Configuration
import android.graphics.Color
import android.graphics.PixelFormat
import android.graphics.drawable.GradientDrawable
import android.hardware.display.DisplayManager
import android.util.TypedValue
import android.view.Display
import android.view.GestureDetector
import android.view.Gravity
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewGroup
import android.view.WindowInsets
import android.view.WindowManager
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import kotlin.math.abs

/**
 * The floating caption bar over the meeting app (TYPE_APPLICATION_OVERLAY).
 *
 * The bar shows the newest [Style.lines] sentences, each as original over translation; a new
 * sentence comes in at the bottom and pushes the older ones up. Rows are bound in place, so a
 * translation that is still changing never removes the lines above it. The header names only the
 * chosen app that is playing now. 展开 opens a scrolling panel with every sentence; it follows new
 * sentences only while scrolled to the bottom, and 回到最新 jumps back. Drag up or down to move
 * (remembered; sideways too when narrower than the screen), tap to show or hide the original lines, long-press to shrink to a dot. 更多 shows
 * A− / A+, 收起 and 停止; font size and 停止 are handled in Dart through [onAction].
 */
class CaptionOverlay(appContext: Context, private val onAction: (String) -> Unit) {
    data class Line(val key: String, val original: String, val translation: String, val draft: Boolean)
    /** [width] is a fraction of the screen width; below 1 the bar can also be dragged sideways. */
    data class Style(val lines: Int = 3, val fontSize: Float = 16f, val opacity: Float = 0.9f, val width: Float = 1f) {
        companion object {
            /** Reads the arguments of barStyleArgs (bar_style.dart); a missing value keeps its default. */
            fun from(args: Any?): Style {
                val m = args as? Map<*, *> ?: return Style()
                val d = Style()
                return Style(
                    (m["lines"] as? Number)?.toInt() ?: d.lines,
                    (m["fontSize"] as? Number)?.toFloat() ?: d.fontSize,
                    (m["opacity"] as? Number)?.toFloat() ?: d.opacity,
                    (m["width"] as? Number)?.toFloat() ?: d.width,
                )
            }
        }
    }

    companion object {
        /** Whether a configuration change (Configuration.diff bits) moves or resizes the bar. */
        fun relayoutFor(changes: Int) = changes and (ActivityInfo.CONFIG_ORIENTATION or
            ActivityInfo.CONFIG_SCREEN_SIZE or ActivityInfo.CONFIG_FONT_SCALE) != 0

        /** Whether the floating overlay window should currently be attached to WindowManager. */
        fun shouldShowWindow(active: Boolean, suppressed: Boolean, previewMode: Boolean) =
            active && (!suppressed || previewMode)

        /** Sample sentences for the preview: enough to scroll the expanded panel. */
        private val PREVIEW = listOf(
            "皆さん、お疲れ様です。" to "大家辛苦了。",
            "では、定例会を始めます。" to "那我们开始例会。",
            "まず先週の振り返りからです。" to "先回顾一下上周。",
            "試作品の外装は三案ありました。" to "样机外壳有三个方案。",
            "マット仕上げが一番評判が良かったです。" to "磨砂那版评价最好。",
            "ただ、コストが少し高いです。" to "不过成本稍微高一点。",
            "見積もりは二社から取りました。" to "已经拿到两家的报价。",
            "どちらも納期は一月中旬です。" to "两家的交期都是一月中旬。",
            "初回は二百台の予定です。" to "首批计划两百台。",
            "パッケージの件は来週決めましょう。" to "包装的事下周再定。",
            "他に何かありますか。" to "还有别的事吗？",
            "来週の打ち合わせの件ですが、" to "关于下周开会的事，",
            "水曜日の午後に変更してもいいですか。" to "可以改到周三下午吗？",
        )
    }

    // A window context for overlays follows the display's rotation even while another app is in
    // front, so its metrics and configuration callbacks are current; the bar's views and window use it.
    private val context: Context = appContext.createWindowContext(
        appContext.getSystemService(DisplayManager::class.java).getDisplay(Display.DEFAULT_DISPLAY),
        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
        null,
    )
    private val wm = context.getSystemService(WindowManager::class.java)
    private val prefs = context.getSharedPreferences("overlay", Context.MODE_PRIVATE)
    private val density = context.resources.displayMetrics.density
    private fun dp(v: Int) = (v * density).toInt()
    // The overlay is laid out inside the system bars and the camera cutout, so its x and y
    // count from that area's corner; sizes and clamps use the same area.
    private val area
        get() = wm.currentWindowMetrics.let { m ->
            val i = m.windowInsets.getInsetsIgnoringVisibility(
                WindowInsets.Type.systemBars() or WindowInsets.Type.displayCutout(),
            )
            Pair(m.bounds.width() - i.left - i.right, m.bounds.height() - i.top - i.bottom)
        }
    private val screenW get() = area.first
    private val screenH get() = area.second

    private var root: View? = null
    private var dot: View? = null
    private lateinit var card: LinearLayout
    private lateinit var statusView: TextView
    private lateinit var rowsBox: LinearLayout
    private lateinit var scroll: ScrollView
    private lateinit var latest: TextView
    private lateinit var moreRow: LinearLayout
    private class Row(val original: TextView, val main: TextView, val note: TextView)
    private val rows = mutableListOf<Row>()
    private var panelRows = 0
    private var followPanel = true

    private val lines = mutableListOf<Line>()
    private var status = ""
    /** Shown in the header when there is no status: the chosen apps playing now, if any. */
    private var playing = ""
    private var style = Style()
    private var collapsed = false
    private var expanded = false
    private var moreOpen = false
    private var active = false
    private var suppressed = false
    private var previewMode = false
    private var showOriginal = prefs.getBoolean("showOriginal", true)

    val visible get() = root != null || dot != null

    /**
     * Suppresses the live floating bar while the main KotoTalk activity is in the foreground
     * without clearing [lines] or collapsed/expanded state. Preview mode always stays visible.
     */
    fun setForegroundSuppressed(value: Boolean) {
        if (suppressed == value) return
        suppressed = value
        if (shouldShowWindow(active, suppressed, previewMode)) {
            if (!visible) {
                ensureListening()
                if (collapsed) addDot() else addBar()
            }
            if (root != null) render(0)
        } else {
            detachWindow()
        }
    }

    private fun ensureListening() {
        if (!listening) {
            shownIn = Configuration(context.resources.configuration)
            context.registerComponentCallbacks(onRotate)
            listening = true
        }
    }

    private fun detachWindow() {
        if (listening) { context.unregisterComponentCallbacks(onRotate); listening = false }
        root?.let { try { wm.removeView(it) } catch (_: Exception) {} }
        dot?.let { try { wm.removeView(it) } catch (_: Exception) {} }
        root = null
        dot = null
    }

    /**
     * Rotation changes the screen size, and the system font size the captions' size: lay the bar
     * out again ([relayoutFor]). Other changes (dark mode, language) leave the bar as it is.
     */
    private val onRotate = object : ComponentCallbacks {
        override fun onConfigurationChanged(newConfig: Configuration) {
            val changed = newConfig.diff(shownIn)
            shownIn = Configuration(newConfig)
            if (!relayoutFor(changed)) return
            if (root != null) rebuild()
            else dot?.let { wm.removeView(it); dot = null; addDot() }
        }

        override fun onLowMemory() {}
    }
    private var listening = false
    private var shownIn = Configuration()

    private fun params(width: Int, height: Int, gravity: Int, y: Int) = WindowManager.LayoutParams(
        width,
        height,
        WindowManager.LayoutParams.TYPE_APPLICATION_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
        PixelFormat.TRANSLUCENT,
    ).apply {
        this.gravity = gravity
        this.y = y
        // Lay out inside the bars even when the app in front hides them, matching [area].
        isFitInsetsIgnoringVisibility = true
    }

    private fun defaultY() = screenH / 2

    /** Replaces the lines from [from] on; empty [update] with from = 0 clears the bar. */
    fun update(from: Int, update: List<Line>, status: String) {
        val start = from.coerceIn(0, lines.size)
        while (lines.size > start) lines.removeAt(lines.size - 1)
        lines.addAll(update)
        this.status = status
        active = true
        if (!shouldShowWindow(active, suppressed, previewMode)) return
        if (!visible) {
            ensureListening()
            if (collapsed) addDot() else addBar()
        }
        if (root != null) render(start)
    }

    fun setPlaying(title: String) {
        playing = title
        if (root != null) statusView.text = headerText()
    }

    fun setStyle(s: Style) {
        if (s == style) return
        style = s
        if (root != null) rebuild()
    }

    /**
     * Shows the bar with sample sentences, the last one still changing, so the user can place it
     * and try its style before a call. [hide] closes it; 停止 on the bar comes through [onAction].
     */
    fun showPreview() {
        previewMode = true
        active = true
        setPlaying("预览")
        clear()
        update(0, PREVIEW.mapIndexed { i, (o, t) -> Line("p$i", o, t, i == PREVIEW.size - 1) }, "")
    }

    fun clear() {
        lines.clear()
        status = ""
    }

    fun hide() {
        active = false
        previewMode = false
        detachWindow()
        collapsed = false
        expanded = false
        moreOpen = false
    }

    private fun bg(alpha: Float) = Color.argb((alpha * 255).toInt(), 20, 20, 20)

    private fun text(sizeSp: Float, color: Int) = TextView(context).apply {
        setTextSize(TypedValue.COMPLEX_UNIT_SP, sizeSp)
        setTextColor(color)
        setLineSpacing(0f, 1.15f)
    }

    private fun button(label: String, description: String, action: () -> Unit) = TextView(context).apply {
        text = label
        contentDescription = description
        setTextSize(TypedValue.COMPLEX_UNIT_SP, 14f)
        setTextColor(Color.argb(220, 255, 255, 255))
        gravity = Gravity.CENTER
        minWidth = dp(36)
        minHeight = dp(36)
        setPadding(dp(8), 0, dp(8), 0)
        setOnClickListener { action() }
    }

    private fun originalSize() = (style.fontSize * 0.8f).coerceAtLeast(12f)

    /** One sentence: original (dim, smaller) over translation, then a note when it has none. */
    private fun newRow(parent: LinearLayout): Row {
        val row = Row(
            text(originalSize(), Color.argb(170, 255, 255, 255)),
            text(style.fontSize, Color.WHITE),
            text(originalSize(), Color.argb(140, 255, 255, 255)).apply { text = "没翻出来"; visibility = View.GONE },
        )
        val box = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(0, dp(4), 0, dp(4))
            addView(row.original)
            addView(row.main)
            addView(row.note)
        }
        parent.addView(box)
        return row
    }

    private fun bind(row: Row, line: Line?) {
        val original = row.original
        val translation = row.main
        (original.parent as View).visibility = if (line == null) View.GONE else View.VISIBLE
        if (line == null) return
        // Finished with no translation: linesFor puts speech already in the target language in
        // translation, so this one's translation failed or never came.
        val failed = !line.draft && line.translation.isEmpty() && line.original.isNotEmpty()
        row.note.visibility = if (failed) View.VISIBLE else View.GONE
        // Untranslated speech shows as the main line, dimmed, until its translation arrives.
        val main = line.translation.ifEmpty { line.original }
        val sub = if (line.translation.isEmpty()) "" else line.original
        if (translation.text.toString() != main) translation.text = main
        translation.setTextColor(if (line.draft) Color.argb(170, 255, 255, 255) else Color.WHITE)
        if (original.text.toString() != sub) original.text = sub
        original.visibility = if (showOriginal && sub.isNotEmpty()) View.VISIBLE else View.GONE
    }

    private fun headerText() = status.ifEmpty { playing.ifEmpty { if (lines.isEmpty()) "等待对方说话…" else "" } }

    private fun render(changedFrom: Int) {
        statusView.text = headerText()
        if (expanded) {
            // Rows already in the panel keep their views; only changed ones rebind.
            while (panelRows < lines.size) { rows.add(newRow(rowsBox)); panelRows++ }
            for (i in changedFrom until rows.size) bind(rows[i], lines.getOrNull(i))
            if (followPanel) scroll.post { scroll.fullScroll(View.FOCUS_DOWN) }
            latest.visibility = if (followPanel) View.GONE else View.VISIBLE
        } else {
            val shown = lines.takeLast(style.lines)
            val pad = style.lines - shown.size
            // Empty slots on top, so the newest sentence sits at the bottom.
            for (i in rows.indices) bind(rows[i], if (i < pad) null else shown[i - pad])
            if (lines.isEmpty()) bind(rows.last(), null)
        }
    }

    private fun rebuild() {
        val wasExpanded = expanded
        root?.let { wm.removeView(it) }
        root = null
        expanded = wasExpanded
        addBar()
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun addBar() {
        rows.clear()
        panelRows = 0
        followPanel = true
        statusView = text(14f, Color.argb(200, 255, 255, 255)).apply {
            maxLines = 1
            ellipsize = android.text.TextUtils.TruncateAt.END
        }
        moreRow = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            visibility = if (moreOpen) View.VISIBLE else View.GONE
            addView(button("A−", "字号变小") { onAction("smaller") })
            addView(button("A+", "字号变大") { onAction("larger") })
            addView(View(context), LinearLayout.LayoutParams(0, 1, 1f))
            addView(button("收起", "收起为小圆点") { collapse() })
            addView(button("停止", "停止字幕") { onAction("stop") })
        }
        val header = LinearLayout(context).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            addView(statusView, LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f))
            addView(button(if (expanded) "还原" else "展开", if (expanded) "还原为字幕条" else "展开全部字幕") {
                expanded = !expanded
                rebuild()
            })
            addView(button("更多", "字号、收起和停止") {
                moreOpen = !moreOpen
                moreRow.visibility = if (moreOpen) View.VISIBLE else View.GONE
            })
        }
        // Comfortable 20dp grab strip signalling the bar can be dragged in any mode.
        val handle = View(context).apply {
            background = GradientDrawable().apply {
                cornerRadius = dp(2).toFloat()
                setColor(Color.argb(110, 255, 255, 255))
            }
        }
        val handleWrap = FrameLayout(context).apply {
            addView(handle, FrameLayout.LayoutParams(dp(36), dp(4), Gravity.CENTER))
            setPadding(0, dp(2), dp(8), dp(2))
        }
        rowsBox = LinearLayout(context).apply { orientation = LinearLayout.VERTICAL }
        scroll = ScrollView(context).apply {
            isVerticalScrollBarEnabled = expanded
            addView(rowsBox)
            setOnScrollChangeListener { v, _, y, _, _ ->
                if (!expanded) return@setOnScrollChangeListener
                val bottom = rowsBox.height - v.height
                followPanel = y >= bottom - dp(8)
                latest.visibility = if (followPanel) View.GONE else View.VISIBLE
            }
        }
        latest = button("回到最新", "回到最新的字幕") {
            followPanel = true
            latest.visibility = View.GONE
            scroll.fullScroll(View.FOCUS_DOWN)
        }.apply {
            visibility = View.GONE
            setTextColor(Color.rgb(17, 17, 19))
            background = GradientDrawable().apply { cornerRadius = dp(18).toFloat(); setColor(Color.WHITE) }
        }
        val body = FrameLayout(context).apply {
            addView(scroll)
            addView(latest, FrameLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT,
                Gravity.BOTTOM or Gravity.CENTER_HORIZONTAL).apply { bottomMargin = dp(8) })
        }
        card = LinearLayout(context).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(dp(14), dp(6), dp(6), dp(10))
            background = GradientDrawable().apply {
                cornerRadius = dp(16).toFloat()
                setColor(bg(style.opacity))
            }
            // Centred on the card: its padding is 14 left, 6 right.
            addView(handleWrap, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, dp(20)))
            addView(header)
            addView(moreRow, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT))
            addView(body, LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT,
                if (expanded) 0 else ViewGroup.LayoutParams.WRAP_CONTENT, if (expanded) 1f else 0f))
        }
        if (!expanded) repeat(style.lines) { rows.add(newRow(rowsBox)) }
        val frame = FrameLayout(context).apply {
            setPadding(dp(12), 0, dp(12), 0)
            addView(card)
        }
        val height = if (expanded) screenH * 3 / 5 else WindowManager.LayoutParams.WRAP_CONTENT
        val yKey = if (expanded) "expandedY" else "y"
        // Kept on screen after a rotation; refined below once the bar's height is known.
        val y = prefs.getInt(yKey, if (expanded) screenH / 6 else defaultY())
            .coerceIn(0, maxOf(0, screenH - dp(96)))
        // The expanded panel is always full width; a narrower bar starts centred and keeps its x.
        val narrow = !expanded && style.width < 1f
        val w = (screenW * style.width).toInt()
        val lp = if (narrow) {
            params(w, height, Gravity.TOP or Gravity.START, y).apply {
                // Stored as a fraction of the free space (0.5 is centred), so it survives
                // rotation and 宽度 changes.
                x = (prefs.getFloat("xf", 0.5f).coerceIn(0f, 1f) * maxOf(0, screenW - w)).toInt()
            }
        } else {
            params(WindowManager.LayoutParams.MATCH_PARENT, height, Gravity.TOP, y)
        }
        if (!expanded) {
            // The bar grows with its sentences but never past half the screen; then it scrolls.
            scroll.layoutParams = FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
            rowsBox.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
                val max = screenH / 2
                val want = rowsBox.height
                val lpScroll = scroll.layoutParams
                val h = if (want > max) max else ViewGroup.LayoutParams.WRAP_CONTENT
                if (lpScroll.height != h) { lpScroll.height = h; scroll.layoutParams = lpScroll }
                if (want > max) scroll.post { scroll.fullScroll(View.FOCUS_DOWN) }
            }
        }
        val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
        val gestures = GestureDetector(context, object : GestureDetector.SimpleOnGestureListener() {
            override fun onSingleTapUp(e: MotionEvent): Boolean {
                showOriginal = !showOriginal
                prefs.edit().putBoolean("showOriginal", showOriginal).apply()
                render(0)
                return true
            }

            override fun onLongPress(e: MotionEvent) = collapse()
        })
        var startY = 0
        var startX = 0
        var downRaw = 0f
        var downRawX = 0f
        var moved = false
        val drag = View.OnTouchListener { _, e ->
            gestures.onTouchEvent(e)
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    startY = lp.y; startX = lp.x; downRaw = e.rawY; downRawX = e.rawX; moved = false
                }
                MotionEvent.ACTION_MOVE -> {
                    val dy = e.rawY - downRaw
                    val dx = e.rawX - downRawX
                    if (!moved && (abs(dy) > touchSlop || abs(dx) > touchSlop)) moved = true
                    if (moved) {
                        val hNow = if (expanded) height else card.height
                        val max = maxOf(0, screenH - hNow)
                        lp.y = (startY + dy.toInt()).coerceIn(0, max)
                        if (narrow) lp.x = (startX + dx.toInt()).coerceIn(0, maxOf(0, screenW - w))
                        root?.let { wm.updateViewLayout(it, lp) }
                    }
                }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> {
                    if (moved) {
                        val edit = prefs.edit().putInt(yKey, lp.y)
                        if (narrow && screenW > w) edit.putFloat("xf", lp.x.toFloat() / (screenW - w))
                        edit.apply()
                    }
                }
            }
            true
        }
        // Handle and header drag the bar in BOTH compact and expanded modes; compact body drags too.
        handleWrap.setOnTouchListener(drag)
        header.setOnTouchListener(drag)
        if (!expanded) {
            card.setOnTouchListener(drag)
            scroll.setOnTouchListener { v, e -> drag.onTouch(v, e) }
        }
        wm.addView(frame, lp)
        root = frame
        if (!expanded) {
            // Once its height is known (and whenever it grows), keep the whole bar on screen.
            card.addOnLayoutChangeListener { _, _, _, _, _, _, _, _, _ ->
                val max = maxOf(0, screenH - card.height)
                if (lp.y > max && root === frame) { lp.y = max; wm.updateViewLayout(frame, lp) }
            }
        }
        render(0)
    }

    @SuppressLint("ClickableViewAccessibility")
    private fun addDot() {
        val size = dp(44)
        val margin = dp(8)
        val touchSlop = ViewConfiguration.get(context).scaledTouchSlop
        val v = TextView(context).apply {
            text = "字"
            gravity = Gravity.CENTER
            setTextSize(TypedValue.COMPLEX_UNIT_SP, 16f)
            setTextColor(Color.WHITE)
            background = GradientDrawable().apply {
                shape = GradientDrawable.OVAL
                setColor(bg(1f))
            }
            contentDescription = "展开字幕"
        }
        val onLeft = prefs.getBoolean("dotLeft", false)
        val y = prefs.getInt("y", defaultY()).coerceIn(0, maxOf(0, screenH - size))
        val lp = params(size, size, Gravity.TOP or Gravity.START, y).apply {
            x = if (onLeft) margin else maxOf(margin, screenW - size - margin)
        }
        var startX = 0
        var startY = 0
        var downRawX = 0f
        var downRawY = 0f
        var moved = false
        v.setOnTouchListener { _, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    startX = lp.x; startY = lp.y; downRawX = e.rawX; downRawY = e.rawY; moved = false
                    true
                }
                MotionEvent.ACTION_MOVE -> {
                    val dx = e.rawX - downRawX
                    val dy = e.rawY - downRawY
                    if (!moved && (abs(dx) > touchSlop || abs(dy) > touchSlop)) moved = true
                    if (moved) {
                        lp.x = (startX + dx.toInt()).coerceIn(0, maxOf(0, screenW - size))
                        lp.y = (startY + dy.toInt()).coerceIn(0, maxOf(0, screenH - size))
                        dot?.let { wm.updateViewLayout(it, lp) }
                    }
                    true
                }
                MotionEvent.ACTION_UP -> {
                    if (!moved) {
                        expand()
                    } else {
                        val snapLeft = lp.x + size / 2 < screenW / 2
                        lp.x = if (snapLeft) margin else maxOf(margin, screenW - size - margin)
                        dot?.let { wm.updateViewLayout(it, lp) }
                        prefs.edit().putBoolean("dotLeft", snapLeft).putInt("y", lp.y).apply()
                    }
                    true
                }
                MotionEvent.ACTION_CANCEL -> true
                else -> false
            }
        }
        wm.addView(v, lp)
        dot = v
    }

    private fun collapse() {
        if (collapsed) return
        root?.let { wm.removeView(it) }
        root = null
        expanded = false
        collapsed = true
        addDot()
    }

    private fun expand() {
        dot?.let { wm.removeView(it) }
        dot = null
        collapsed = false
        addBar()
    }
}
