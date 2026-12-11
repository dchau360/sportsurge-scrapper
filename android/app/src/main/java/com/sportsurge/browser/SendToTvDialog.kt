package com.sportsurge.browser

import android.app.Activity
import android.app.AlertDialog
import android.content.Context
import android.graphics.Color
import android.net.nsd.NsdManager
import android.net.nsd.NsdServiceInfo
import android.os.Handler
import android.os.Looper
import android.text.InputType
import android.util.TypedValue
import android.view.Gravity
import android.widget.EditText
import android.widget.LinearLayout
import android.widget.RadioButton
import android.widget.RadioGroup
import android.widget.TextView
import android.widget.Toast

/**
 * "Send to TV": an editable address (pre-filled with the current page) sent to the Sportsurge browser
 * on an Android TV, over the phone-mouse connection ([RemoteMouseProtocol] OPEN command).
 */
class SendToTvDialog(private val activity: Activity, private val initialUrl: String) {

    private val main = Handler(Looper.getMainLooper())
    private val prefs = activity.getSharedPreferences("remote_mouse_client", Context.MODE_PRIVATE)
    private var nsd: NsdManager? = null
    private var discovery: NsdManager.DiscoveryListener? = null
    private val resolveQueue = ArrayDeque<NsdServiceInfo>()
    private var resolving = false
    private val found = linkedMapOf<String, String>() // TV name -> host
    private var client: RemoteMouseClient? = null

    private lateinit var dialog: AlertDialog
    private lateinit var urlField: EditText
    private lateinit var hostField: EditText
    private lateinit var tvGroup: RadioGroup
    private lateinit var status: TextView

    private fun dp(v: Float) = TypedValue.applyDimension(TypedValue.COMPLEX_UNIT_DIP, v, activity.resources.displayMetrics).toInt()

    fun show() {
        val pad = dp(20f)
        val col = LinearLayout(activity).apply {
            orientation = LinearLayout.VERTICAL
            setPadding(pad, dp(8f), pad, 0)
        }
        col.addView(caption("Address"))
        urlField = EditText(activity).apply {
            setText(initialUrl)
            isSingleLine = false
            maxLines = 4
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI or InputType.TYPE_TEXT_FLAG_MULTI_LINE
            setSelectAllOnFocus(true)
        }
        col.addView(urlField)

        col.addView(caption("TV").apply { setPadding(0, dp(14f), 0, 0) })
        status = TextView(activity).apply { text = "Searching for TVs…"; setTextColor(Color.GRAY) }
        col.addView(status)
        tvGroup = RadioGroup(activity).apply {
            setOnCheckedChangeListener { g, id -> g.findViewById<RadioButton>(id)?.tag?.let { hostField.setText(it as String) } }
        }
        col.addView(tvGroup)
        hostField = EditText(activity).apply {
            hint = "or the TV's IP address, e.g. 10.0.0.26"
            setText(prefs.getString("last_host", "") ?: "")
            isSingleLine = true
            inputType = InputType.TYPE_CLASS_TEXT or InputType.TYPE_TEXT_VARIATION_URI
        }
        col.addView(hostField)

        dialog = AlertDialog.Builder(activity)
            .setTitle("Send to TV")
            .setView(col)
            .setPositiveButton("Send", null) // overridden below so the dialog stays open while sending
            .setNegativeButton("Cancel", null)
            .setOnDismissListener { stopDiscovery(); client?.close() }
            .create()
        dialog.setOnShowListener {
            dialog.getButton(AlertDialog.BUTTON_POSITIVE).setOnClickListener { send() }
        }
        dialog.show()
        startDiscovery()
    }

    private fun caption(text: String) = TextView(activity).apply {
        this.text = text
        setTypeface(typeface, android.graphics.Typeface.BOLD)
    }

    private fun send() {
        val url = urlField.text.toString().trim()
        val host = hostField.text.toString().trim()
        if (url.isEmpty()) { urlField.error = "Enter an address"; return }
        if (host.isEmpty()) { hostField.error = "Pick a TV or enter its IP"; return }
        dialog.getButton(AlertDialog.BUTTON_POSITIVE).isEnabled = false
        status.text = "Connecting to $host…"
        client?.close()
        val c = RemoteMouseClient(activity) { state, msg -> onState(state, msg, url) }
        client = c
        c.connect(host)
    }

    private fun onState(state: RemoteMouseClient.State, msg: String?, url: String) {
        when (state) {
            RemoteMouseClient.State.CONNECTED -> {
                client?.openUrl(url)
                status.text = "Sent"
                // Give the writer a moment to flush before hanging up.
                main.postDelayed({ client?.close() }, 600)
                Toast.makeText(activity, "Sent to TV", Toast.LENGTH_SHORT).show()
                dialog.dismiss()
            }
            RemoteMouseClient.State.NEED_PIN -> askPin(msg)
            RemoteMouseClient.State.FAILED, RemoteMouseClient.State.DISCONNECTED -> {
                status.text = "Couldn't send: ${msg ?: "connection failed"}"
                status.setTextColor(Color.parseColor("#E5484D"))
                dialog.getButton(AlertDialog.BUTTON_POSITIVE).isEnabled = true
            }
            else -> {}
        }
    }

    private fun askPin(error: String?) {
        val input = EditText(activity).apply {
            inputType = InputType.TYPE_CLASS_NUMBER
            hint = "4-digit PIN"
            gravity = Gravity.CENTER
            textSize = 24f
        }
        AlertDialog.Builder(activity)
            .setTitle("Pair with TV")
            .setMessage((error?.let { "$it\n\n" } ?: "") + "Enter the PIN shown at the top of the TV screen.")
            .setView(input)
            .setPositiveButton("Pair") { _, _ -> client?.submitPin(input.text.toString()) }
            .setNegativeButton("Cancel") { _, _ ->
                client?.close()
                dialog.getButton(AlertDialog.BUTTON_POSITIVE).isEnabled = true
                status.text = "Pairing cancelled"
            }
            .show()
    }

    // ---- discovery (same Bonjour/NSD service the TV advertises for the phone mouse)

    private fun startDiscovery() {
        val mgr = activity.getSystemService(Context.NSD_SERVICE) as? NsdManager ?: return
        nsd = mgr
        val listener = object : NsdManager.DiscoveryListener {
            override fun onDiscoveryStarted(type: String) {}
            override fun onDiscoveryStopped(type: String) {}
            override fun onStartDiscoveryFailed(type: String, code: Int) {
                main.post { status.text = "Network search unavailable; enter the TV's IP" }
            }
            override fun onStopDiscoveryFailed(type: String, code: Int) {}
            override fun onServiceFound(info: NsdServiceInfo) { main.post { resolveQueue.addLast(info); resolveNext() } }
            override fun onServiceLost(info: NsdServiceInfo) { main.post { found.remove(info.serviceName); renderTvs() } }
        }
        discovery = listener
        try {
            mgr.discoverServices(RemoteMouseProtocol.SERVICE_TYPE, NsdManager.PROTOCOL_DNS_SD, listener)
        } catch (_: Exception) {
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
            override fun onResolveFailed(i: NsdServiceInfo, code: Int) { main.post { resolving = false; resolveNext() } }
            override fun onServiceResolved(i: NsdServiceInfo) {
                val host = i.host?.hostAddress
                main.post {
                    resolving = false
                    if (host != null && !host.contains(":")) { found[i.serviceName] = host; renderTvs() }
                    resolveNext()
                }
            }
        })
    }

    private fun renderTvs() {
        tvGroup.removeAllViews()
        val current = hostField.text.toString().trim()
        for ((name, host) in found) {
            val rb = RadioButton(activity).apply { text = "$name  ($host)"; tag = host; id = android.view.View.generateViewId() }
            tvGroup.addView(rb)
            if (host == current || (current.isEmpty() && found.size == 1)) rb.isChecked = true
        }
        status.text = if (found.isEmpty()) "Searching for TVs…" else ""
        status.visibility = if (found.isEmpty()) android.view.View.VISIBLE else android.view.View.GONE
    }

    private fun stopDiscovery() {
        discovery?.let { try { nsd?.stopServiceDiscovery(it) } catch (_: Exception) {} }
        discovery = null
    }
}
