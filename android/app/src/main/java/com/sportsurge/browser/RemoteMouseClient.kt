package com.sportsurge.browser

import android.content.Context
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Base64
import java.io.BufferedReader
import java.io.InputStreamReader
import java.io.PrintWriter
import java.net.InetSocketAddress
import java.net.Socket
import java.util.UUID
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.TimeUnit

/** Phone side of [RemoteMouseProtocol]: one TCP connection to a TV running [RemoteMouseService]. */
class RemoteMouseClient(context: Context, private val onState: (State, String?) -> Unit) {

    enum class State { CONNECTING, NEED_PIN, CONNECTED, MODE, DISCONNECTED, FAILED }

    private val prefs = context.getSharedPreferences("remote_mouse_client", Context.MODE_PRIVATE)
    private val main = Handler(Looper.getMainLooper())
    private val queue = LinkedBlockingQueue<String>()
    @Volatile private var socket: Socket? = null
    @Volatile private var closed = false
    @Volatile var isConnected = false
        private set
    private var host = ""

    private val clientId: String
        get() = prefs.getString("client_id", null) ?: UUID.randomUUID().toString().replace("-", "").also {
            prefs.edit().putString("client_id", it).apply()
        }

    fun connect(host: String, port: Int = RemoteMouseProtocol.PORT) {
        this.host = host
        closed = false
        post(State.CONNECTING, host)
        Thread({ run(host, port) }, "RemoteMouseClient").start()
    }

    private fun run(host: String, port: Int) {
        try {
            val s = Socket()
            s.connect(InetSocketAddress(host, port), 4000)
            s.tcpNoDelay = true
            socket = s
            val out = PrintWriter(s.getOutputStream(), true)
            val reader = BufferedReader(InputStreamReader(s.getInputStream(), Charsets.UTF_8))

            val token = prefs.getString("token_$host", null) ?: "-"
            val name = Build.MODEL.replace(Regex("\\s+"), " ").trim()
            out.println("HELLO $clientId $token $name")

            Thread({
                try {
                    while (!closed) {
                        val line = queue.poll(15, TimeUnit.SECONDS) ?: "PING"
                        out.println(line)
                        if (out.checkError()) break
                    }
                } catch (_: InterruptedException) {}
            }, "RemoteMouseWriter").start()

            while (!closed) {
                val line = reader.readLine() ?: break
                val parts = line.trim().split(" ")
                when (parts[0]) {
                    "OK" -> {
                        parts.getOrNull(1)?.let { prefs.edit().putString("token_$host", it).apply() }
                        isConnected = true
                        prefs.edit().putString("last_host", host).apply()
                        post(State.CONNECTED, host)
                    }
                    "PIN" -> post(State.NEED_PIN, null)
                    "BAD" -> post(State.NEED_PIN, "Wrong PIN, try again")
                    "MODE" -> post(State.MODE, parts.getOrNull(1))
                }
            }
            if (!closed) post(State.DISCONNECTED, "The TV closed the connection")
        } catch (e: Exception) {
            if (!closed) post(State.FAILED, e.message ?: e.javaClass.simpleName)
        } finally {
            isConnected = false
            try { socket?.close() } catch (_: Exception) {}
            closed = true
            queue.offer("PING") // wake the writer so it exits
        }
    }

    private fun post(state: State, msg: String?) = main.post { onState(state, msg) }

    fun send(line: String) { if (!closed) queue.offer(line) }

    fun submitPin(pin: String) = send("PIN ${pin.trim()}")

    fun move(dx: Float, dy: Float) = send("M ${"%.1f".format(java.util.Locale.US, dx)} ${"%.1f".format(java.util.Locale.US, dy)}")

    fun scroll(dx: Float, dy: Float) = send("S ${"%.1f".format(java.util.Locale.US, dx)} ${"%.1f".format(java.util.Locale.US, dy)}")

    fun type(text: String) {
        if (text.isEmpty()) return
        send("T " + Base64.encodeToString(text.toByteArray(Charsets.UTF_8), Base64.NO_WRAP))
    }

    /** Send to TV: open [url] in the TV's Sportsurge browser. */
    fun openUrl(url: String) = send("OPEN " + Base64.encodeToString(url.toByteArray(Charsets.UTF_8), Base64.NO_WRAP))

    fun close() {
        closed = true
        isConnected = false
        try { socket?.close() } catch (_: Exception) {}
        queue.offer("PING")
    }

    fun lastHost(): String? = prefs.getString("last_host", null)
}
