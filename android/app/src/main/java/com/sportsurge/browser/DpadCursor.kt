package com.sportsurge.browser

import android.os.SystemClock
import android.util.TypedValue
import android.view.Choreographer
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.widget.FrameLayout
import android.webkit.WebView
import kotlin.math.min

/**
 * Built-in "mouse toggle" for TV remotes: while enabled and the page has focus, the D-pad moves a
 * cursor over the WebView and OK taps where it points (hold OK = long-press / drag).
 * Pushing against the top or bottom edge scrolls the element under the cursor; pushing up when the
 * page can't scroll any further hands focus back to the toolbar via [onExitTop].
 */
class DpadCursor(
    private val webView: WebView,
    host: FrameLayout,
    private val onExitTop: () -> Unit,
) {
    private val density = webView.resources.displayMetrics.density
    private val cursor = CursorPointerView(webView.context).apply { visibility = View.GONE }
    private val choreographer = Choreographer.getInstance()

    private var x = -1f
    private var y = -1f
    private val held = linkedSetOf<Int>()
    private var holdStart = 0L
    private var lastFrame = 0L
    private var lastEdgeScroll = 0L
    private var exitPending = false
    private var touchDownTime = -1L

    var enabled = false
        set(v) {
            field = v
            if (!v) { releaseTouch(); held.clear() }
            refreshVisibility()
        }

    init {
        val size = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, 26f, webView.resources.displayMetrics).toInt()
        host.addView(cursor, FrameLayout.LayoutParams(size, size))
    }

    private val idleHide = Runnable { cursor.visibility = View.GONE }

    /** Hide until the next D-pad press (e.g. when the phone mouse takes over). */
    fun hideNow() {
        cursor.removeCallbacks(idleHide)
        cursor.visibility = View.GONE
    }

    /** Call when the WebView gains or loses focus. */
    fun refreshVisibility() {
        val show = enabled && webView.hasFocus()
        cursor.removeCallbacks(idleHide)
        if (show) cursor.postDelayed(idleHide, 10_000)
        if (show && (x < 0 || x > webView.width || y > webView.height)) {
            x = webView.width / 2f
            y = webView.height / 2f
        }
        cursor.visibility = if (show) View.VISIBLE else View.GONE
        place()
    }

    private fun place() {
        cursor.translationX = webView.left + x
        cursor.translationY = webView.top + y
    }

    /** Returns true when the key was consumed by the cursor. */
    fun handleKey(e: KeyEvent): Boolean {
        if (!enabled || !webView.hasFocus()) return false
        if (e.action == KeyEvent.ACTION_DOWN && e.keyCode in CURSOR_KEYS) refreshVisibility()
        when (e.keyCode) {
            KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_DPAD_DOWN,
            KeyEvent.KEYCODE_DPAD_LEFT, KeyEvent.KEYCODE_DPAD_RIGHT -> {
                if (e.action == KeyEvent.ACTION_DOWN && e.repeatCount == 0) {
                    val first = held.isEmpty()
                    held += e.keyCode
                    if (first) {
                        holdStart = SystemClock.uptimeMillis()
                        lastFrame = holdStart
                        exitPending = false
                        choreographer.postFrameCallback(frame)
                    }
                    step(nudgePx(), only = e.keyCode) // a single press moves a small, precise step
                } else if (e.action == KeyEvent.ACTION_UP) {
                    held -= e.keyCode
                }
                return true
            }
            KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER,
            KeyEvent.KEYCODE_NUMPAD_ENTER, KeyEvent.KEYCODE_BUTTON_A -> {
                if (e.action == KeyEvent.ACTION_DOWN && e.repeatCount == 0) {
                    touchDownTime = SystemClock.uptimeMillis()
                    cursor.held = true
                    touch(MotionEvent.ACTION_DOWN)
                } else if (e.action == KeyEvent.ACTION_UP) {
                    releaseTouch()
                }
                return true
            }
        }
        return false
    }

    private fun nudgePx() = 6f * density

    private companion object {
        val CURSOR_KEYS = setOf(
            KeyEvent.KEYCODE_DPAD_UP, KeyEvent.KEYCODE_DPAD_DOWN, KeyEvent.KEYCODE_DPAD_LEFT,
            KeyEvent.KEYCODE_DPAD_RIGHT, KeyEvent.KEYCODE_DPAD_CENTER, KeyEvent.KEYCODE_ENTER,
            KeyEvent.KEYCODE_NUMPAD_ENTER, KeyEvent.KEYCODE_BUTTON_A
        )
    }

    private val frame = object : Choreographer.FrameCallback {
        override fun doFrame(frameTimeNanos: Long) {
            if (held.isEmpty() || !enabled) return
            val now = SystemClock.uptimeMillis()
            val held = now - holdStart
            if (held > 180) {
                val dt = (now - lastFrame).coerceIn(1, 50)
                // Ramp from ~250dp/s to ~1100dp/s over about 1.5 seconds of holding.
                val dpPerSec = 250f + min(held / 1500f, 1f) * 850f
                step(dpPerSec * density * dt / 1000f)
            }
            lastFrame = now
            choreographer.postFrameCallback(this)
        }
    }

    private fun step(px: Float, only: Int? = null) {
        var dx = 0f
        var dy = 0f
        for (k in (only?.let { setOf(it) } ?: held)) when (k) {
            KeyEvent.KEYCODE_DPAD_LEFT -> dx -= px
            KeyEvent.KEYCODE_DPAD_RIGHT -> dx += px
            KeyEvent.KEYCODE_DPAD_UP -> dy -= px
            KeyEvent.KEYCODE_DPAD_DOWN -> dy += px
        }
        val w = webView.width.toFloat()
        val h = webView.height.toFloat()
        val nx = x + dx
        val ny = y + dy
        x = nx.coerceIn(0f, w - 1)
        y = ny.coerceIn(0f, h - 1)
        place()
        if (touchDownTime >= 0) touch(MotionEvent.ACTION_MOVE)

        // Pushing past the top/bottom edge scrolls instead.
        val overY = ny - y
        val overX = nx - x
        if ((overY != 0f || overX != 0f) && touchDownTime < 0) edgeScroll(overX, overY, px)
    }

    private fun edgeScroll(overX: Float, overY: Float, px: Float) {
        val now = SystemClock.uptimeMillis()
        if (now - lastEdgeScroll < 40) return
        lastEdgeScroll = now
        val amount = (px * 4f / density).coerceAtLeast(40f)
        val sx = if (overX < 0) -amount else if (overX > 0) amount else 0f
        val sy = if (overY < 0) -amount else if (overY > 0) amount else 0f
        val cx = x / density
        val cy = y / density
        val js = """
            (function(){
              var dx=$sx, dy=$sy, e=document.elementFromPoint($cx,$cy);
              while(e && e!==document.body && e!==document.documentElement){
                var s=getComputedStyle(e);
                if((dy && /(auto|scroll)/.test(s.overflowY) && e.scrollHeight>e.clientHeight) ||
                   (dx && /(auto|scroll)/.test(s.overflowX) && e.scrollWidth>e.clientWidth)){
                  var bx=e.scrollLeft, by=e.scrollTop; e.scrollBy(dx,dy);
                  if(e.scrollLeft!==bx || e.scrollTop!==by) return true;
                }
                e=e.parentElement;
              }
              var wx=window.scrollX, wy=window.scrollY; window.scrollBy(dx,dy);
              return window.scrollX!==wx || window.scrollY!==wy;
            })()
        """.trimIndent()
        val pushingUp = sy < 0
        webView.evaluateJavascript(js) { result ->
            if (pushingUp && result == "false" && !exitPending && touchDownTime < 0) {
                exitPending = true
                held.clear()
                cursor.visibility = View.GONE
                onExitTop()
            }
        }
    }

    private fun releaseTouch() {
        if (touchDownTime < 0) return
        touch(MotionEvent.ACTION_UP)
        touchDownTime = -1L
        cursor.held = false
    }

    private fun touch(action: Int) {
        val ev = MotionEvent.obtain(touchDownTime, SystemClock.uptimeMillis(), action, x, y, 0)
        ev.source = InputDevice.SOURCE_TOUCHSCREEN
        webView.dispatchTouchEvent(ev)
        ev.recycle()
    }
}
