package com.sportsurge.browser

import android.os.SystemClock
import android.util.TypedValue
import android.view.Choreographer
import android.view.InputDevice
import android.view.KeyEvent
import android.view.MotionEvent
import android.graphics.PixelFormat
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.webkit.WebView
import kotlin.math.min

/**
 * Built-in "mouse toggle" for TV remotes: while enabled and the page has focus, the D-pad moves a
 * cursor over the WebView and OK taps where it points (hold OK = long-press / drag).
 * Pushing against the top or bottom edge scrolls the element under the cursor; pushing up when the
 * page can't scroll any further hands focus back to the toolbar via [onExitTop].
 *
 * The pointer lives in its own small panel window: moving a view inside the activity window would make
 * the whole WebView redraw every frame, which overloads weak TV GPUs.
 */
class DpadCursor(
    private val webView: WebView,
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

    /** While a page video is fullscreen, taps go to its fullscreen view instead of the WebView. */
    var touchTarget: View? = null
        set(v) { releaseTouch(); field = v; refreshVisibility() }

    private val target get() = touchTarget ?: webView

    var enabled = false
        set(v) {
            field = v
            if (!v) { releaseTouch(); held.clear() }
            refreshVisibility()
        }

    private val wm = webView.context.getSystemService(WindowManager::class.java)
    private val size = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, 26f, webView.resources.displayMetrics).toInt()
    private val lp = WindowManager.LayoutParams(
        size, size,
        WindowManager.LayoutParams.TYPE_APPLICATION_PANEL,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
        PixelFormat.TRANSLUCENT
    ).apply { gravity = Gravity.TOP or Gravity.START }
    private var attached = false
    private val loc = IntArray(2)

    private val idleHide = Runnable { cursor.visibility = View.GONE }

    /** Hide until the next D-pad press (e.g. when the phone mouse takes over). */
    fun hideNow() {
        webView.removeCallbacks(idleHide)
        cursor.visibility = View.GONE
    }

    /** Remove the pointer window (call from the activity's onDestroy). */
    fun release() {
        webView.removeCallbacks(idleHide)
        if (attached) try { wm.removeView(cursor) } catch (_: Exception) {}
        attached = false
    }

    private fun ensureWindow(): Boolean {
        if (attached) return true
        val token = webView.windowToken ?: return false
        lp.token = token
        return try { wm.addView(cursor, lp); attached = true; true } catch (_: Exception) { false }
    }

    /** Call when the WebView gains or loses focus. */
    fun refreshVisibility() {
        val show = enabled && target.hasFocus()
        webView.removeCallbacks(idleHide)
        if (show) webView.postDelayed(idleHide, 10_000)
        if (show && (x < 0 || x > webView.width || y > webView.height)) {
            x = webView.width / 2f
            y = webView.height / 2f
        }
        cursor.visibility = if (show) View.VISIBLE else View.GONE
        place()
    }

    private fun place() {
        if (cursor.visibility != View.VISIBLE || !ensureWindow()) return
        webView.getLocationInWindow(loc)
        lp.x = loc[0] + x.toInt()
        lp.y = loc[1] + y.toInt()
        try { wm.updateViewLayout(cursor, lp) } catch (_: Exception) {}
    }

    /** Returns true when the key was consumed by the cursor. */
    fun handleKey(e: KeyEvent): Boolean {
        if (!enabled || !target.hasFocus()) return false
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
            if (pushingUp && result == "false" && !exitPending && touchDownTime < 0 && touchTarget == null) {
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
        target.dispatchTouchEvent(ev)
        ev.recycle()
    }
}
