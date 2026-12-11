package com.sportsurge.browser

import android.os.SystemClock
import android.view.InputDevice
import android.view.InputEvent
import android.view.KeyEvent
import android.view.MotionEvent
import java.io.BufferedReader
import java.io.InputStreamReader
import java.lang.reflect.Method
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket

/**
 * Tiny touch injector that runs as the ADB *shell* user (which may inject input), launched with:
 *
 *   SS_INJECT_TOKEN=<secret> CLASSPATH=<this apk> app_process / com.sportsurge.browser.ShellInjector
 *
 * Android TV devices like the Chromecast report no touchscreen, so the system refuses gestures from
 * accessibility services. Events injected here as SOURCE_TOUCHSCREEN still reach apps (WebView included).
 * [RemoteMouseService] starts it once over the TV's own ADB connection and then talks to it on
 * 127.0.0.1:[PORT]. Every connection must first send the secret token, so other apps can't use it.
 *
 * Commands (one per line): DOWN x y | MOVE x y | UP x y | TAP x y | HOLD x y ms | KEY keycode | QUIT
 */
object ShellInjector {
    const val PORT = 47801
    private const val INJECT_ASYNC = 0

    private lateinit var inputManager: Any
    private lateinit var injectMethod: Method
    private var downTime = 0L

    @JvmStatic
    fun main(args: Array<String>) {
        val token = System.getenv("SS_INJECT_TOKEN")
        if (token.isNullOrBlank()) {
            System.err.println("SS_INJECT_TOKEN not set")
            return
        }
        val imClass = Class.forName("android.hardware.input.InputManager")
        inputManager = imClass.getMethod("getInstance").invoke(null)!!
        injectMethod = imClass.getMethod("injectInputEvent", InputEvent::class.java, Int::class.javaPrimitiveType)

        val server = ServerSocket(PORT, 4, InetAddress.getByName("127.0.0.1"))
        println("ShellInjector listening on 127.0.0.1:$PORT")
        while (true) {
            val s = server.accept()
            Thread { handle(s, token) }.start()
        }
    }

    private fun handle(socket: Socket, token: String) {
        socket.use { s ->
            s.tcpNoDelay = true
            val reader = BufferedReader(InputStreamReader(s.getInputStream()))
            val out = s.getOutputStream()
            if (reader.readLine()?.trim() != token) return
            out.write("OK\n".toByteArray()); out.flush()
            while (true) {
                val line = reader.readLine() ?: break
                val p = line.trim().split(" ")
                val x = p.getOrNull(1)?.toFloatOrNull() ?: 0f
                val y = p.getOrNull(2)?.toFloatOrNull() ?: 0f
                synchronized(this) {
                    when (p[0]) {
                        "DOWN" -> { downTime = SystemClock.uptimeMillis(); touch(MotionEvent.ACTION_DOWN, x, y) }
                        "MOVE" -> touch(MotionEvent.ACTION_MOVE, x, y)
                        "UP" -> touch(MotionEvent.ACTION_UP, x, y)
                        "TAP", "HOLD" -> {
                            val hold = if (p[0] == "TAP") 40L else (p.getOrNull(3)?.toLongOrNull() ?: 700L)
                            downTime = SystemClock.uptimeMillis()
                            touch(MotionEvent.ACTION_DOWN, x, y)
                            Thread.sleep(hold)
                            touch(MotionEvent.ACTION_UP, x, y)
                        }
                        "KEY" -> key(p.getOrNull(1)?.toIntOrNull() ?: return@synchronized)
                        "QUIT" -> System.exit(0)
                    }
                }
            }
        }
    }

    private fun touch(action: Int, x: Float, y: Float) {
        val props = MotionEvent.PointerProperties().apply { id = 0; toolType = MotionEvent.TOOL_TYPE_FINGER }
        val coords = MotionEvent.PointerCoords().apply { this.x = x; this.y = y; pressure = 1f; size = 1f }
        val ev = MotionEvent.obtain(
            downTime, SystemClock.uptimeMillis(), action, 1,
            arrayOf(props), arrayOf(coords), 0, 0, 1f, 1f, 0, 0,
            InputDevice.SOURCE_TOUCHSCREEN, 0
        )
        injectMethod.invoke(inputManager, ev, INJECT_ASYNC)
        ev.recycle()
    }

    private fun key(code: Int) {
        val now = SystemClock.uptimeMillis()
        for (action in intArrayOf(KeyEvent.ACTION_DOWN, KeyEvent.ACTION_UP)) {
            val ev = KeyEvent(now, now, action, code, 0, 0, -1, 0, 0, InputDevice.SOURCE_KEYBOARD)
            injectMethod.invoke(inputManager, ev, INJECT_ASYNC)
        }
    }
}
