package com.sportsurge.browser

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.Context
import android.content.pm.PackageManager
import android.graphics.Canvas
import android.graphics.Color
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PixelFormat
import android.graphics.Rect
import android.graphics.Typeface
import android.graphics.drawable.GradientDrawable
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.DisplayMetrics
import android.util.Log
import android.util.TypedValue
import android.view.Gravity
import android.view.View
import android.view.WindowManager
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import android.view.accessibility.AccessibilityWindowInfo
import android.widget.TextView
import dadb.AdbKeyPair
import dadb.Dadb
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.io.PrintWriter
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.security.SecureRandom
import java.util.Collections
import java.util.UUID
import java.util.concurrent.Executors
import kotlin.math.abs

/**
 * TV side of the phone-as-mouse feature.
 *
 * Runs as an accessibility service so it can draw a cursor over every app. A paired phone running
 * [TouchpadActivity] connects over TCP (see [RemoteMouseProtocol]); the TV advertises itself over NSD.
 *
 * Taps and scrolls are delivered, in order of preference, by:
 *  1. [ShellInjector], started once over the TV's own ADB-over-network connection (real touch events;
 *     needed on TVs like the Chromecast, which report no touchscreen and so refuse accessibility gestures);
 *  2. accessibility gestures, on devices that report touch support;
 *  3. accessibility node actions (click / scroll the element under the cursor).
 */
class RemoteMouseService : AccessibilityService() {

    companion object {
        private const val TAG = "RemoteMouse"
        private const val CURSOR_HIDE_MS = 8_000L
        private const val PIN_TIMEOUT_MS = 90_000L
        private const val DRAG_END_MS = 160L

        @Volatile
        var isRunning = false
            private set
        @Volatile
        var injectorReady = false
            private set

        /** Lets the TV app hide its own D-pad cursor while the phone mouse is in use (main thread). */
        var phoneActivityListener: (() -> Unit)? = null

        /** Set by the TV app while it's on screen: reloads its page (main thread). */
        var refreshListener: (() -> Unit)? = null
    }

    private val main = Handler(Looper.getMainLooper())
    private val prefs by lazy { getSharedPreferences("remote_mouse_server", Context.MODE_PRIVATE) }
    private val random = SecureRandom()

    private lateinit var wm: WindowManager
    private var cursorView: CursorPointerView? = null
    private val cursorLp = WindowManager.LayoutParams()
    private var pinView: TextView? = null

    private var screenW = 1920f
    private var screenH = 1080f
    private var cursorX = 960f
    private var cursorY = 540f
    private var hasTouch = false

    private var serverSocket: ServerSocket? = null
    @Volatile private var stopped = false
    private var nsdManager: NsdManager? = null
    private var nsdListener: NsdManager.RegistrationListener? = null
    private val clients = Collections.synchronizedSet(mutableSetOf<PrintWriter>())

    private var activePin: String? = null
    private val hideCursor = Runnable { cursorView?.visibility = View.GONE }
    private val clearPin = Runnable { activePin = null; removePin() }

    // ---------------------------------------------------------------- lifecycle

    override fun onServiceConnected() {
        super.onServiceConnected()
        isRunning = true
        stopped = false
        wm = getSystemService(WINDOW_SERVICE) as WindowManager
        hasTouch = packageManager.hasSystemFeature(PackageManager.FEATURE_TOUCHSCREEN) ||
            packageManager.hasSystemFeature(PackageManager.FEATURE_FAKETOUCH)
        readScreenSize()
        cursorX = screenW / 2f
        cursorY = screenH / 2f
        addCursor()
        startServer()
        registerNsd()
        if (!hasTouch) injector.ensure()
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {}

    override fun onInterrupt() {}

    override fun onDestroy() {
        shutdown()
        super.onDestroy()
    }

    override fun onUnbind(intent: android.content.Intent?): Boolean {
        shutdown()
        return super.onUnbind(intent)
    }

    private fun shutdown() {
        if (stopped) return
        stopped = true
        isRunning = false
        try { serverSocket?.close() } catch (_: Exception) {}
        nsdListener?.let { try { nsdManager?.unregisterService(it) } catch (_: Exception) {} }
        nsdListener = null
        injector.close()
        main.removeCallbacksAndMessages(null)
        cursorView?.let { try { wm.removeView(it) } catch (_: Exception) {} }
        cursorView = null
        removePin()
    }

    private fun readScreenSize() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            val b = wm.maximumWindowMetrics.bounds
            screenW = b.width().toFloat()
            screenH = b.height().toFloat()
        } else {
            val dm = DisplayMetrics()
            @Suppress("DEPRECATION")
            wm.defaultDisplay.getRealMetrics(dm)
            screenW = dm.widthPixels.toFloat()
            screenH = dm.heightPixels.toFloat()
        }
    }

    // ---------------------------------------------------------------- overlay windows

    private fun dp(v: Float) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, resources.displayMetrics)

    private fun overlayParams(w: Int, h: Int) = WindowManager.LayoutParams(
        w, h,
        WindowManager.LayoutParams.TYPE_ACCESSIBILITY_OVERLAY,
        WindowManager.LayoutParams.FLAG_NOT_FOCUSABLE or
            WindowManager.LayoutParams.FLAG_NOT_TOUCHABLE or
            WindowManager.LayoutParams.FLAG_LAYOUT_IN_SCREEN or
            WindowManager.LayoutParams.FLAG_LAYOUT_NO_LIMITS,
        PixelFormat.TRANSLUCENT
    )

    /** The cursor is its own small window that we move, so nothing full-screen sits over the app. */
    private fun addCursor() {
        val size = dp(28f).toInt()
        val view = CursorPointerView(this).apply { visibility = View.GONE }
        cursorLp.copyFrom(overlayParams(size, size))
        cursorLp.gravity = Gravity.TOP or Gravity.START
        try {
            wm.addView(view, cursorLp)
            cursorView = view
        } catch (e: Exception) {
            Log.e(TAG, "Could not add cursor overlay", e)
        }
    }

    private fun showCursor() {
        val c = cursorView ?: return
        cursorLp.x = cursorX.toInt()
        cursorLp.y = cursorY.toInt()
        try { wm.updateViewLayout(c, cursorLp) } catch (_: Exception) {}
        c.visibility = View.VISIBLE
        main.removeCallbacks(hideCursor)
        main.postDelayed(hideCursor, CURSOR_HIDE_MS)
    }

    private fun showPin(pin: String, deviceName: String) {
        activePin = pin
        removePin()
        val view = TextView(this).apply {
            setTextColor(Color.WHITE)
            textSize = 22f
            typeface = Typeface.DEFAULT_BOLD
            gravity = Gravity.CENTER
            val pad = dp(18f).toInt()
            setPadding(pad * 2, pad, pad * 2, pad)
            background = GradientDrawable().apply {
                cornerRadius = dp(14f)
                setColor(Color.parseColor("#E6111318"))
                setStroke(dp(2f).toInt(), Color.parseColor("#4F8CFF"))
            }
            text = "Phone mouse pairing\n$deviceName\n\nPIN  $pin"
        }
        val lp = overlayParams(WindowManager.LayoutParams.WRAP_CONTENT, WindowManager.LayoutParams.WRAP_CONTENT).apply {
            gravity = Gravity.TOP or Gravity.CENTER_HORIZONTAL
            y = dp(48f).toInt()
        }
        try { wm.addView(view, lp); pinView = view } catch (e: Exception) { Log.e(TAG, "PIN overlay failed", e) }
        main.removeCallbacks(clearPin)
        main.postDelayed(clearPin, PIN_TIMEOUT_MS)
    }

    private fun removePin() {
        pinView?.let { try { wm.removeView(it) } catch (_: Exception) {} }
        pinView = null
    }

    // ---------------------------------------------------------------- input

    private fun moveBy(dx: Float, dy: Float) {
        cursorX = (cursorX + dx).coerceIn(0f, screenW - 1)
        cursorY = (cursorY + dy).coerceIn(0f, screenH - 1)
        showCursor()
        phoneActivityListener?.invoke()
    }

    private fun tap(longPress: Boolean) {
        showCursor()
        endDrag()
        val x = cursorX.toInt()
        val y = cursorY.toInt()
        when {
            injector.send(if (longPress) "HOLD $x $y 800" else "TAP $x $y") -> {}
            hasTouch -> {
                val path = Path().apply { moveTo(cursorX, cursorY) }
                dispatchStroke(GestureDescription.StrokeDescription(path, 0, if (longPress) 800 else 60))
            }
            else -> nodeClick(longPress)
        }
    }

    // Scrolling with real touch events = one continuous finger drag that ends shortly after the last delta.
    private var dragging = false
    private var dragX = 0f
    private var dragY = 0f
    private val endDragRunnable = Runnable { endDrag() }
    private var nodeScrollAcc = 0f
    private var nodeScrollAccX = 0f

    private fun scroll(dx: Float, dy: Float) {
        showCursor()
        if (injector.ready) {
            if (!dragging) startDrag(dx, dy)
            var nx = dragX + dx
            var ny = dragY + dy
            if (nx < 2 || ny < 2 || nx > screenW - 2 || ny > screenH - 2) {
                // Ran out of screen: lift the finger and put it down again with room to move.
                endDrag()
                startDrag(dx, dy)
                nx = dragX + dx
                ny = dragY + dy
            }
            dragX = nx; dragY = ny
            injector.send("MOVE ${dragX.toInt()} ${dragY.toInt()}")
            main.removeCallbacks(endDragRunnable)
            main.postDelayed(endDragRunnable, DRAG_END_MS)
        } else if (hasTouch) {
            val sx = cursorX.coerceIn(8f, screenW - 8f)
            val sy = cursorY.coerceIn(8f, screenH - 8f)
            val path = Path().apply { moveTo(sx, sy); lineTo((sx + dx * 3).coerceIn(1f, screenW - 1), (sy + dy * 3).coerceIn(1f, screenH - 1)) }
            dispatchStroke(GestureDescription.StrokeDescription(path, 0, 120))
        } else {
            nodeScroll(dx, dy)
        }
    }

    private fun startDrag(dx: Float, dy: Float) {
        // Start at the cursor unless that leaves no room in the direction of travel.
        dragX = when {
            dx < 0 && cursorX < screenW * 0.25f -> screenW * 0.75f
            dx > 0 && cursorX > screenW * 0.75f -> screenW * 0.25f
            else -> cursorX
        }
        dragY = when {
            dy < 0 && cursorY < screenH * 0.25f -> screenH * 0.75f
            dy > 0 && cursorY > screenH * 0.75f -> screenH * 0.25f
            else -> cursorY
        }
        injector.send("DOWN ${dragX.toInt()} ${dragY.toInt()}")
        dragging = true
    }

    private fun endDrag() {
        main.removeCallbacks(endDragRunnable)
        if (!dragging) return
        dragging = false
        injector.send("UP ${dragX.toInt()} ${dragY.toInt()}")
    }

    private fun dispatchStroke(stroke: GestureDescription.StrokeDescription) {
        dispatchGesture(GestureDescription.Builder().addStroke(stroke).build(), null, main)
    }

    // ---- fallback: act on the accessibility node under the cursor

    private fun nodeUnderCursor(): AccessibilityNodeInfo? {
        val x = cursorX.toInt()
        val y = cursorY.toInt()
        val r = Rect()
        for (w in windows) {
            if (w.type == AccessibilityWindowInfo.TYPE_ACCESSIBILITY_OVERLAY) continue
            w.getBoundsInScreen(r)
            if (!r.contains(x, y)) continue
            val root = w.root ?: continue
            return deepestAt(root, x, y, r) ?: root
        }
        return null
    }

    private fun deepestAt(node: AccessibilityNodeInfo, x: Int, y: Int, r: Rect): AccessibilityNodeInfo? {
        for (i in node.childCount - 1 downTo 0) {
            val child = node.getChild(i) ?: continue
            if (!child.isVisibleToUser) continue
            child.getBoundsInScreen(r)
            if (r.contains(x, y)) return deepestAt(child, x, y, r) ?: child
        }
        return null
    }

    private fun nodeClick(longPress: Boolean) {
        var n = nodeUnderCursor()
        while (n != null && !(if (longPress) n.isLongClickable else n.isClickable)) n = n.parent
        n?.performAction(if (longPress) AccessibilityNodeInfo.ACTION_LONG_CLICK else AccessibilityNodeInfo.ACTION_CLICK)
    }

    private fun nodeScroll(dx: Float, dy: Float) {
        nodeScrollAcc += dy
        nodeScrollAccX += dx
        val vertical = abs(nodeScrollAcc) >= 160f
        val horizontal = abs(nodeScrollAccX) >= 160f
        if (!vertical && !horizontal) return
        // Fingers moving up/left = content moves forward.
        val forward = if (vertical) nodeScrollAcc < 0 else nodeScrollAccX < 0
        nodeScrollAcc = 0f
        nodeScrollAccX = 0f
        var n = nodeUnderCursor()
        while (n != null && !n.isScrollable) n = n.parent
        n?.performAction(if (forward) AccessibilityNodeInfo.ACTION_SCROLL_FORWARD else AccessibilityNodeInfo.ACTION_SCROLL_BACKWARD)
    }

    /** Send to TV: bring the Sportsurge browser to the front and load the page there. */
    private fun openInBrowser(url: String) {
        val intent = android.content.Intent(this, MainActivity::class.java)
            .putExtra(MainActivity.EXTRA_OPEN_URL, url)
            .addFlags(android.content.Intent.FLAG_ACTIVITY_NEW_TASK)
        try {
            startActivity(intent)
        } catch (e: Exception) {
            Log.w(TAG, "Could not open browser for sent URL", e)
        }
    }

    // ---- text

    private fun focusedInput(): AccessibilityNodeInfo? =
        findFocus(AccessibilityNodeInfo.FOCUS_INPUT) ?: rootInActiveWindow?.findFocus(AccessibilityNodeInfo.FOCUS_INPUT)

    private fun currentText(node: AccessibilityNodeInfo): String =
        if (node.isShowingHintText) "" else node.text?.toString() ?: ""

    private fun setText(node: AccessibilityNodeInfo, value: String) {
        val args = Bundle().apply {
            putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, value)
        }
        node.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, args)
    }

    private fun typeText(add: String) {
        val node = focusedInput() ?: return
        setText(node, currentText(node) + add)
    }

    private fun backspace() {
        if (injector.send("KEY 67")) return // KEYCODE_DEL
        val node = focusedInput() ?: return
        val cur = currentText(node)
        if (cur.isNotEmpty()) setText(node, cur.dropLast(1))
    }

    private fun pressEnter() {
        if (injector.send("KEY 66")) return // KEYCODE_ENTER
        val node = focusedInput() ?: return
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
            node.performAction(AccessibilityNodeInfo.AccessibilityAction.ACTION_IME_ENTER.id)
        }
    }

    // ---------------------------------------------------------------- shell injector link

    private val injector = InjectorLink()

    private inner class InjectorLink {
        private val io = Executors.newSingleThreadExecutor()
        @Volatile private var out: PrintWriter? = null
        @Volatile private var socket: Socket? = null
        @Volatile private var busy = false
        private var lastLaunch = 0L

        val ready get() = out != null

        private val token: String
            get() = prefs.getString("inject_token", null) ?: UUID.randomUUID().toString().replace("-", "").also {
                prefs.edit().putString("inject_token", it).apply()
            }

        /** Connect to a running injector, or start one over local ADB. Safe to call often. */
        fun ensure() {
            if (ready || busy || stopped) return
            busy = true
            Thread({
                try {
                    if (!connect()) {
                        val now = System.currentTimeMillis()
                        if (now - lastLaunch > 20_000) {
                            lastLaunch = now
                            if (launch()) {
                                var ok = false
                                for (i in 0 until 40) {
                                    Thread.sleep(250)
                                    if (connect()) { ok = true; break }
                                }
                                if (!ok) Log.w(TAG, "Injector did not come up after launch")
                            }
                        }
                    }
                } catch (e: Exception) {
                    Log.w(TAG, "Injector unavailable: ${e.message}")
                } finally {
                    busy = false
                    modeChanged()
                }
            }, "InjectorLink").start()
        }

        private fun connect(): Boolean {
            return try {
                val s = Socket()
                s.connect(InetSocketAddress("127.0.0.1", ShellInjector.PORT), 600)
                s.tcpNoDelay = true
                s.soTimeout = 2000
                val w = PrintWriter(s.getOutputStream(), true)
                val r = BufferedReader(InputStreamReader(s.getInputStream()))
                w.println(token)
                if (r.readLine() != "OK") { s.close(); return false }
                s.soTimeout = 0
                socket = s
                out = w
                injectorReady = true
                Log.i(TAG, "Connected to shell injector")
                Thread({
                    try { while (r.readLine() != null) {} } catch (_: Exception) {}
                    if (socket === s) { out = null; socket = null; injectorReady = false; modeChanged() }
                }, "InjectorWatch").start()
                true
            } catch (_: Exception) {
                false
            }
        }

        /** Start [ShellInjector] as the shell user through the TV's own ADB (needs network debugging on). */
        private fun launch(): Boolean {
            val priv = File(filesDir, "adbkey")
            val pub = File(filesDir, "adbkey.pub")
            if (!priv.exists() || !pub.exists()) AdbKeyPair.generate(priv, pub)
            val keys = AdbKeyPair.read(priv, pub)
            val apk = applicationInfo.sourceDir
            // The "[S]" and the quotes keep pkill's pattern from matching this shell's own command line.
            val cmd = "pkill -f 'com.sportsurge.browser.[S]hellInjector'; sleep 0.3; " +
                "SS_INJECT_TOKEN=$token CLASSPATH=$apk setsid nohup app_process / " +
                "com.sportsurge.browser.Shell\"Injector\" >/dev/null 2>&1 </dev/null &"
            Log.i(TAG, "Starting shell injector over local ADB (the TV may ask to allow debugging)")
            // Generous timeout: the first time, someone has to accept the "Allow debugging?" prompt.
            val res = Dadb.create("127.0.0.1", 5555, keys, 3_000, 60_000).use { it.shell(cmd) }
            Log.i(TAG, "Injector launch command exited ${res.exitCode} ${res.allOutput.take(200)}")
            return true
        }

        fun send(cmd: String): Boolean {
            val w = out ?: return false
            io.execute {
                w.println(cmd)
                if (w.checkError() && out === w) { out = null; injectorReady = false; main.post { modeChanged() } }
            }
            return true
        }

        fun close() {
            try { socket?.close() } catch (_: Exception) {}
            out = null
            injectorReady = false
            io.shutdownNow()
        }
    }

    private fun modeLine() = when {
        injector.ready -> "MODE full"
        hasTouch -> "MODE gestures"
        else -> "MODE limited"
    }

    private fun modeChanged() {
        val line = modeLine()
        val dead = mutableListOf<PrintWriter>()
        synchronized(clients) {
            for (c in clients) { c.println(line); if (c.checkError()) dead += c }
            clients.removeAll(dead.toSet())
        }
    }

    // ---------------------------------------------------------------- network server

    private fun startServer() {
        Thread({
            try {
                val ss = ServerSocket().apply {
                    reuseAddress = true
                    bind(InetSocketAddress(RemoteMouseProtocol.PORT))
                }
                serverSocket = ss
                while (!stopped) {
                    val s = ss.accept()
                    Thread({ handleClient(s) }, "RemoteMouseClient").start()
                }
            } catch (e: Exception) {
                if (!stopped) Log.e(TAG, "Server stopped", e)
            }
        }, "RemoteMouseServer").start()
    }

    private fun handleClient(socket: Socket) {
        var out: PrintWriter? = null
        socket.use { s ->
            s.tcpNoDelay = true
            val reader = BufferedReader(InputStreamReader(s.getInputStream(), Charsets.UTF_8))
            val w = PrintWriter(s.getOutputStream(), true)
            out = w
            var authorized = false
            var clientId = ""
            try {
                while (!stopped) {
                    val line = reader.readLine() ?: break
                    val parts = line.trim().split(" ")
                    val cmd = parts[0]

                    if (!authorized) {
                        when (cmd) {
                            "HELLO" -> {
                                clientId = parts.getOrNull(1).orEmpty()
                                val token = parts.getOrNull(2).orEmpty()
                                val deviceName = parts.drop(3).joinToString(" ").ifBlank { "Phone" }
                                val saved = prefs.getString("token_$clientId", null)
                                if (clientId.isNotEmpty() && saved != null && saved == token) {
                                    authorized = true
                                    w.println("OK")
                                } else {
                                    val pin = String.format("%04d", random.nextInt(10_000))
                                    main.post { showPin(pin, deviceName) }
                                    w.println("PIN")
                                }
                            }
                            "PIN" -> {
                                val pin = activePin
                                if (clientId.isNotEmpty() && pin != null && parts.getOrNull(1) == pin) {
                                    val token = UUID.randomUUID().toString().replace("-", "")
                                    prefs.edit().putString("token_$clientId", token).apply()
                                    authorized = true
                                    main.post(clearPin)
                                    w.println("OK $token")
                                } else {
                                    w.println("BAD")
                                }
                            }
                            "PING" -> w.println("PONG")
                            else -> w.println("AUTH")
                        }
                        if (authorized) {
                            clients += w
                            w.println(modeLine())
                            if (!hasTouch) injector.ensure()
                        }
                        continue
                    }

                    val a = parts.getOrNull(1)?.toFloatOrNull() ?: 0f
                    val b = parts.getOrNull(2)?.toFloatOrNull() ?: 0f
                    when (cmd) {
                        "M" -> main.post { moveBy(a, b) }
                        "S" -> main.post { scroll(a, b) }
                        "C" -> main.post { tap(false) }
                        "LC" -> main.post { tap(true) }
                        "BACK" -> main.post { performGlobalAction(GLOBAL_ACTION_BACK) }
                        "REFRESH" -> main.post {
                            // Our browser reloads directly; other apps get the generic refresh key.
                            refreshListener?.invoke() ?: injector.send("KEY ${android.view.KeyEvent.KEYCODE_REFRESH}")
                        }
                        "HOME" -> main.post { performGlobalAction(GLOBAL_ACTION_HOME) }
                        "RECENTS" -> main.post { performGlobalAction(GLOBAL_ACTION_RECENTS) }
                        "T" -> {
                            val text = try {
                                String(Base64.decode(parts.getOrNull(1).orEmpty(), Base64.NO_WRAP), Charsets.UTF_8)
                            } catch (_: Exception) { "" }
                            if (text.isNotEmpty()) main.post { typeText(text) }
                        }
                        "OPEN" -> {
                            val url = try {
                                String(Base64.decode(parts.getOrNull(1).orEmpty(), Base64.NO_WRAP), Charsets.UTF_8).trim()
                            } catch (_: Exception) { "" }
                            if (url.isNotEmpty()) main.post { openInBrowser(url) }
                        }
                        "BKSP" -> main.post { backspace() }
                        "ENTER" -> main.post { pressEnter() }
                        "PING" -> w.println("PONG")
                    }
                }
            } catch (_: Exception) {
                // client went away
            }
        }
        out?.let { clients -= it }
    }

    private fun registerNsd() {
        val mgr = getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
        nsdManager = mgr
        val info = NsdServiceInfo().apply {
            serviceName = "Sportsurge TV (${Build.MODEL})"
            serviceType = RemoteMouseProtocol.SERVICE_TYPE
            port = RemoteMouseProtocol.PORT
        }
        val listener = object : NsdManager.RegistrationListener {
            override fun onServiceRegistered(i: NsdServiceInfo) { Log.i(TAG, "NSD registered ${i.serviceName}") }
            override fun onRegistrationFailed(i: NsdServiceInfo, code: Int) { Log.w(TAG, "NSD register failed $code") }
            override fun onServiceUnregistered(i: NsdServiceInfo) {}
            override fun onUnregistrationFailed(i: NsdServiceInfo, code: Int) {}
        }
        nsdListener = listener
        try {
            mgr.registerService(info, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (e: Exception) {
            Log.w(TAG, "NSD register threw", e)
        }
    }
}
