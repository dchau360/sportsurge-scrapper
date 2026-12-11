package com.sportsurge.browser

import android.annotation.SuppressLint
import android.app.AlertDialog
import android.content.Context
import android.graphics.Color
import android.graphics.drawable.GradientDrawable
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.text.Editable
import android.text.InputType
import android.text.TextWatcher
import android.util.TypedValue
import android.view.Gravity
import android.view.HapticFeedbackConstants
import android.view.KeyEvent
import android.view.MotionEvent
import android.view.View
import android.view.ViewConfiguration
import android.view.ViewGroup
import android.view.WindowManager
import android.view.inputmethod.EditorInfo
import android.widget.Button
import android.widget.EditText
import android.widget.FrameLayout
import android.widget.LinearLayout
import android.widget.ScrollView
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import kotlin.math.abs
import kotlin.math.hypot
import kotlin.math.min

/** Phone screen that turns the touchscreen into a trackpad for a TV running [RemoteMouseService]. */
class TouchpadActivity : AppCompatActivity() {

    private lateinit var client: RemoteMouseClient
    private lateinit var container: FrameLayout
    private lateinit var tvList: LinearLayout
    private lateinit var searchStatus: TextView
    private lateinit var hostInput: EditText
    private lateinit var padStatus: TextView

    private var pickerView: View? = null
    private var padView: View? = null
    private var pinDialog: AlertDialog? = null

    private var nsd: NsdManager? = null
    private var discovery: NsdManager.DiscoveryListener? = null
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private val found = linkedMapOf<String, String>() // service name -> host

    private val main = Handler(Looper.getMainLooper())
    private val bg = Color.parseColor("#111318")
    private val panel = Color.parseColor("#1E222B")
    private val accent = Color.parseColor("#4F8CFF")

    private fun dp(v: Float) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, resources.displayMetrics)

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        client = RemoteMouseClient(this, ::onClientState)
        container = FrameLayout(this).apply { setBackgroundColor(bg) }
        setContentView(container)
        showPicker()
    }

    override fun onDestroy() {
        stopDiscovery()
        client.close()
        super.onDestroy()
    }

    // ------------------------------------------------------------ TV picker

    private fun showPicker() {
        window.clearFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        padView = null
        val pad = dp(20f).toInt()
        val col = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(pad, pad * 2, pad, pad)
        }
        col.addView(label("Phone Mouse", 26f, Color.WHITE, bold = true))
        col.addView(label(
            "Use this phone as a mouse for your Android TV.\n\n" +
                "On the TV: open Sportsurge Browser, press the 🖱 button and turn on " +
                "\"Sportsurge Phone Mouse\" in Accessibility settings. The phone and TV must be on the same Wi-Fi.",
            14f, Color.parseColor("#AAB2C0")
        ).apply { setPadding(0, dp(8f).toInt(), 0, dp(20f).toInt()) })

        col.addView(label("TVs on this network", 16f, Color.WHITE, bold = true))
        searchStatus = label("Searching…", 14f, Color.GRAY).apply { setPadding(0, dp(6f).toInt(), 0, dp(6f).toInt()) }
        col.addView(searchStatus)
        tvList = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        col.addView(tvList)

        col.addView(label("Or enter the TV's IP address", 16f, Color.WHITE, bold = true).apply {
            setPadding(0, dp(24f).toInt(), 0, dp(8f).toInt())
        })
        val row = LinearLayout(this).apply { orientation = LinearLayout.HORIZONTAL; gravity = Gravity.CENTER_VERTICAL }
        hostInput = EditText(this).apply {
            setText(client.lastHost() ?: "")
            hint = "e.g. 10.0.0.26"
            setTextColor(Color.WHITE)
            setHintTextColor(Color.GRAY)
            isSingleLine = true
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
            imeOptions = EditorInfo.IME_ACTION_GO
            background = rounded(panel)
            setPadding(dp(14f).toInt(), dp(12f).toInt(), dp(14f).toInt(), dp(12f).toInt())
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
            setOnEditorActionListener { _, _, _ -> connectTo(text.toString()); true }
        }
        row.addView(hostInput)
        row.addView(button("Connect", accent) { connectTo(hostInput.text.toString()) }.apply {
            (layoutParams as LinearLayout.LayoutParams).marginStart = dp(10f).toInt()
        })
        col.addView(row)

        val scroll = ScrollView(this).apply { addView(col) }
        container.removeAllViews()
        container.addView(scroll)
        pickerView = scroll
        renderFound()
        startDiscovery()
    }

    private fun renderFound() {
        if (!::tvList.isInitialized) return
        tvList.removeAllViews()
        for ((name, host) in found) {
            tvList.addView(button("📺  $name\n$host", panel) { connectTo(host) }.apply {
                gravity = Gravity.START or Gravity.CENTER_VERTICAL
                layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                    .apply { bottomMargin = dp(8f).toInt() }
            })
        }
        searchStatus.text = if (found.isEmpty()) "Searching…" else ""
        searchStatus.visibility = if (found.isEmpty()) View.VISIBLE else View.GONE
    }

    private fun startDiscovery() {
        if (discovery != null) return
        val mgr = getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
        nsd = mgr
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(type: String) {}
            override fun onDiscoveryStopped(type: String) {}
            override fun onStartDiscoveryFailed(type: String, code: Int) {
                main.post { searchStatus.text = "Network search unavailable ($code); enter the IP below." }
            }
            override fun onStopDiscoveryFailed(type: String, code: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) {
                main.post { resolveQueue.addLast(info); resolveNext() }
            }
            override fun onServiceLost(info: NsdServiceInfo) {
                main.post { found.remove(info.serviceName); renderFound() }
            }
        }
        discovery = listener
        try {
            mgr.discoverServices(RemoteMouseProtocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (e: Exception) {
            discovery = null
        }
    }

    @Suppress("DEPRECATION")
    private fun resolveNext() {
        if (resolving) return
        val info = resolveQueue.removeFirstOrNull() ?: return
        val mgr = nsd ?: return
        resolving = true
        mgr.resolveService(info, object : NsdManager.ResolveListener {
            override fun onResolveFailed(i: NsdServiceInfo, code: Int) {
                main.post { resolving = false; resolveNext() }
            }
            override fun onServiceResolved(i: NsdServiceInfo) {
                val host = i.host?.hostAddress
                main.post {
                    resolving = false
                    if (host != null && !host.contains(":")) { found[i.serviceName] = host; renderFound() }
                    resolveNext()
                }
            }
        })
    }

    private fun stopDiscovery() {
        discovery?.let { try { nsd?.stopServiceDiscovery(it) } catch (_: Exception) {} }
        discovery = null
        resolveQueue.clear()
        resolving = false
    }

    private fun connectTo(raw: String) {
        val host = raw.trim()
        if (host.isEmpty()) return
        client.close()
        client = RemoteMouseClient(this, ::onClientState)
        client.connect(host)
    }

    // ------------------------------------------------------------ connection state

    private fun onClientState(state: RemoteMouseClient.State, msg: String?) {
        when (state) {
            RemoteMouseClient.State.CONNECTING -> toast("Connecting to $msg…")
            RemoteMouseClient.State.NEED_PIN -> askPin(msg)
            RemoteMouseClient.State.CONNECTED -> {
                pinDialog?.dismiss()
                stopDiscovery()
                showPad(msg ?: "TV")
            }
            RemoteMouseClient.State.MODE -> if (padView != null) {
                val (text, color) = when (msg) {
                    "full", "gestures" -> "● Connected to $connectedHost" to "#5BD27A"
                    else -> "● Connected to $connectedHost (limited: accept \"Allow debugging\" on the TV for full taps & scrolling)" to "#E8B04B"
                }
                padStatus.text = text
                padStatus.setTextColor(Color.parseColor(color))
            }
            RemoteMouseClient.State.DISCONNECTED, RemoteMouseClient.State.FAILED -> {
                pinDialog?.dismiss()
                val text = if (state == RemoteMouseClient.State.FAILED)
                    "Couldn't connect: $msg\n\nCheck the TV is on, on the same Wi-Fi, and that Sportsurge Phone Mouse is turned on in its Accessibility settings."
                else "Disconnected: $msg"
                if (padView != null) showPicker()
                AlertDialog.Builder(this).setMessage(text).setPositiveButton("OK", null).show()
            }
        }
    }

    private fun askPin(error: String?) {
        pinDialog?.dismiss()
        val input = EditText(this).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            hint = "4-digit PIN"
            gravity = Gravity.CENTER
            textSize = 24f
        }
        pinDialog = AlertDialog.Builder(this)
            .setTitle("Pair with TV")
            .setMessage((error?.let { "$it\n\n" } ?: "") + "Enter the PIN shown at the top of the TV screen.")
            .setView(input)
            .setPositiveButton("Pair") { _, _ -> client.submitPin(input.text.toString()) }
            .setNegativeButton("Cancel") { _, _ -> client.close() }
            .show()
        input.requestFocus()
    }

    // ------------------------------------------------------------ touchpad

    private var connectedHost = ""

    private fun showPad(host: String) {
        connectedHost = host
        window.addFlags(WindowManager.LayoutParams.FLAG_KEEP_SCREEN_ON)
        val col = LinearLayout(this).apply { orientation = LinearLayout.VERTICAL }
        val m = dp(12f).toInt()

        val top = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(m, m * 2, m, m)
        }
        padStatus = label("● Connected to $host", 14f, Color.parseColor("#5BD27A")).apply {
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f)
        }
        top.addView(padStatus)
        top.addView(button("Disconnect", panel) { client.close(); showPicker() })
        col.addView(top)

        val pad = TouchpadView(this).apply {
            background = rounded(Color.parseColor("#181C24"), stroke = Color.parseColor("#2A3040"))
        }
        val padFrame = FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.MATCH_PARENT, 1f)
            addView(pad, FrameLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT))
            addView(label(
                "Drag to move\nTap to click · Long-press to long-click\nTwo-finger drag to scroll · Two-finger tap = Back",
                13f, Color.parseColor("#55606F")
            ).apply {
                gravity = Gravity.CENTER
                isClickable = false
                isFocusable = false
            }, FrameLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT, Gravity.CENTER))
        }

        // Scroll Up / Scroll Down down the right side of the touchpad: hold to keep scrolling.
        val side = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            layoutParams = LinearLayout.LayoutParams(dp(72f).toInt(), ViewGroup.LayoutParams.MATCH_PARENT).apply {
                marginStart = dp(8f).toInt()
            }
        }
        side.addView(scrollButton("▲\nScroll\nUp", up = true).apply {
            (layoutParams as LinearLayout.LayoutParams).bottomMargin = dp(8f).toInt()
        })
        side.addView(scrollButton("Scroll\nDown\n▼", up = false))

        val padRow = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f).apply {
                setMargins(m, 0, m, m)
            }
            addView(padFrame)
            addView(side)
        }
        col.addView(padRow)

        col.addView(keyboardField().apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.WRAP_CONTENT)
                .apply { setMargins(m, 0, m, m) }
        })

        val keys = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            setPadding(m, 0, m, m * 2)
        }
        fun key(text: String, cmd: String) = button(text, panel) { client.send(cmd); haptic() }.apply {
            layoutParams = LinearLayout.LayoutParams(0, dp(56f).toInt(), 1f).apply { setMargins(dp(4f).toInt(), 0, dp(4f).toInt(), 0) }
        }
        keys.addView(key("◀ Back", "BACK"))
        keys.addView(key("⌂ Home", "HOME"))
        keys.addView(key("↻ Refresh", "REFRESH"))
        keys.addView(key("▢ Apps", "RECENTS"))
        col.addView(keys)

        container.removeAllViews()
        container.addView(col)
        pickerView = null
        padView = col
    }

    /** Text field whose edits are mirrored live into the focused input on the TV. */
    private fun keyboardField(): EditText {
        var suppress = false
        return EditText(this).apply {
            hint = "⌨  Type here to send text to the TV"
            setTextColor(Color.WHITE)
            setHintTextColor(Color.GRAY)
            isSingleLine = true
            // Visible-password mode turns off autocorrect/compose so edits map 1:1 to keystrokes.
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_VISIBLE_PASSWORD
            imeOptions = EditorInfo.IME_ACTION_GO
            background = rounded(panel)
            setPadding(dp(14f).toInt(), dp(12f).toInt(), dp(14f).toInt(), dp(12f).toInt())
            addTextChangedListener(object : TextWatcher {
                override fun beforeTextChanged(s: CharSequence?, start: Int, count: Int, after: Int) {}
                override fun afterTextChanged(s: Editable?) {}
                override fun onTextChanged(s: CharSequence, start: Int, before: Int, count: Int) {
                    if (suppress) return
                    repeat(before) { client.send("BKSP") }
                    if (count > 0) client.type(s.subSequence(start, start + count).toString())
                }
            })
            setOnKeyListener { _, keyCode, event ->
                if (keyCode == KeyEvent.KEYCODE_DEL && event.action == KeyEvent.ACTION_DOWN && text.isEmpty()) {
                    client.send("BKSP"); true
                } else false
            }
            setOnEditorActionListener { _, _, _ ->
                client.send("ENTER")
                suppress = true
                setText("")
                suppress = false
                true
            }
        }
    }

    /** Scrolls while held (TV pixels per tick, same direction a finger would drag), stops on release. */
    @SuppressLint("ClickableViewAccessibility")
    private fun scrollButton(text: String, up: Boolean): Button {
        val btn = button(text, panel) {}
        btn.textSize = 15f
        btn.layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
        // Scrolling up = finger drags down (+y); scrolling down = finger drags up (-y).
        val dy = if (up) SCROLL_STEP_PX else -SCROLL_STEP_PX
        val tick = object : Runnable {
            override fun run() {
                client.scroll(0f, dy)
                btn.postDelayed(this, SCROLL_TICK_MS)
            }
        }
        btn.setOnTouchListener { v, e ->
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> { v.isPressed = true; haptic(); tick.run() }
                MotionEvent.ACTION_UP, MotionEvent.ACTION_CANCEL -> { v.isPressed = false; v.removeCallbacks(tick) }
            }
            true
        }
        return btn
    }

    private companion object {
        const val SCROLL_STEP_PX = 28f
        const val SCROLL_TICK_MS = 30L
    }

    private fun haptic() = window.decorView.performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)

    @SuppressLint("ViewConstructor")
    private inner class TouchpadView(context: Context) : View(context) {
        private val density = resources.displayMetrics.density
        private val slop = ViewConfiguration.get(context).scaledTouchSlop.toFloat()
        private val longPressMs = 450L

        private var lastX = 0f
        private var lastY = 0f
        private var lastT = 0L
        private var downX = 0f
        private var downY = 0f
        private var downT = 0L
        private var maxPointers = 1
        private var moved = false
        private var longPressed = false
        private var scrollMode = false

        private val longPress = Runnable {
            if (!moved && maxPointers == 1) {
                longPressed = true
                client.send("LC")
                performHapticFeedback(HapticFeedbackConstants.LONG_PRESS)
            }
        }

        private fun avgX(e: MotionEvent) = (0 until e.pointerCount).sumOf { e.getX(it).toDouble() }.toFloat() / e.pointerCount
        private fun avgY(e: MotionEvent) = (0 until e.pointerCount).sumOf { e.getY(it).toDouble() }.toFloat() / e.pointerCount

        @SuppressLint("ClickableViewAccessibility")
        override fun onTouchEvent(e: MotionEvent): Boolean {
            when (e.actionMasked) {
                MotionEvent.ACTION_DOWN -> {
                    downX = e.x; downY = e.y; downT = SystemClock.uptimeMillis()
                    lastX = e.x; lastY = e.y; lastT = downT
                    maxPointers = 1; moved = false; longPressed = false; scrollMode = false
                    postDelayed(longPress, longPressMs)
                }
                MotionEvent.ACTION_POINTER_DOWN -> {
                    maxPointers = maxOf(maxPointers, e.pointerCount)
                    removeCallbacks(longPress)
                    if (e.pointerCount == 2) {
                        scrollMode = true
                        lastX = avgX(e); lastY = avgY(e)
                    }
                }
                MotionEvent.ACTION_POINTER_UP -> {
                    // Re-anchor on the remaining finger(s) so the cursor doesn't jump.
                    val remaining = (0 until e.pointerCount).filter { it != e.actionIndex }
                    lastX = remaining.map { e.getX(it) }.average().toFloat()
                    lastY = remaining.map { e.getY(it) }.average().toFloat()
                }
                MotionEvent.ACTION_MOVE -> {
                    val now = SystemClock.uptimeMillis()
                    if (scrollMode && e.pointerCount >= 2) {
                        val x = avgX(e); val y = avgY(e)
                        val dx = x - lastX; val dy = y - lastY
                        if (abs(x - downX) + abs(y - downY) > slop) moved = true
                        if (moved) client.scroll(dx / density * 4f, dy / density * 4f)
                        lastX = x; lastY = y
                    } else if (!scrollMode && !longPressed) {
                        val dx = e.x - lastX; val dy = e.y - lastY
                        if (!moved && hypot(e.x - downX, e.y - downY) > slop) {
                            moved = true
                            removeCallbacks(longPress)
                        }
                        if (moved) {
                            val dt = maxOf(1L, now - lastT).toFloat()
                            val dxDp = dx / density; val dyDp = dy / density
                            val speed = hypot(dxDp, dyDp) / dt // dp per ms
                            val gain = 3f * (1f + min(speed, 2f) * 1.5f)
                            client.move(dxDp * gain, dyDp * gain)
                        }
                        lastX = e.x; lastY = e.y; lastT = now
                    }
                }
                MotionEvent.ACTION_UP -> {
                    removeCallbacks(longPress)
                    val quick = SystemClock.uptimeMillis() - downT < 300
                    if (!moved && !longPressed && quick) {
                        if (maxPointers == 1) client.send("C") else client.send("BACK")
                        performHapticFeedback(HapticFeedbackConstants.KEYBOARD_TAP)
                    }
                }
                MotionEvent.ACTION_CANCEL -> removeCallbacks(longPress)
            }
            return true
        }
    }

    // ------------------------------------------------------------ view helpers

    private fun label(text: String, size: Float, color: Int, bold: Boolean = false) = TextView(this).apply {
        this.text = text
        textSize = size
        setTextColor(color)
        if (bold) setTypeface(typeface, android.graphics.Typeface.BOLD)
    }

    private fun rounded(color: Int, stroke: Int? = null) = GradientDrawable().apply {
        cornerRadius = dp(12f)
        setColor(color)
        stroke?.let { setStroke(dp(1f).toInt(), it) }
    }

    private fun button(text: String, color: Int, onClick: () -> Unit) = Button(this).apply {
        this.text = text
        isAllCaps = false
        setTextColor(Color.WHITE)
        background = rounded(color)
        setPadding(dp(16f).toInt(), dp(10f).toInt(), dp(16f).toInt(), dp(10f).toInt())
        layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.WRAP_CONTENT, ViewGroup.LayoutParams.WRAP_CONTENT)
        setOnClickListener { onClick() }
    }

    private fun toast(msg: String) = Toast.makeText(this, msg, Toast.LENGTH_SHORT).show()
}
