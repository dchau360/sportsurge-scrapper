package com.sportsurge.browser

import android.annotation.SuppressLint
import android.app.AlertDialog
import android.content.Context
import android.content.Intent
import android.graphics.Color
import android.net.Uri
import android.os.Bundle
import android.os.Message
import android.text.InputType
import android.view.Gravity
import android.view.KeyEvent
import android.view.View
import android.view.ViewGroup
import android.view.inputmethod.EditorInfo
import android.webkit.CookieManager
import android.webkit.JavascriptInterface
import android.webkit.WebChromeClient
import android.webkit.WebResourceRequest
import android.webkit.WebResourceResponse
import android.webkit.WebSettings
import android.webkit.WebView
import android.webkit.WebViewClient
import android.widget.Button
import android.widget.EditText
import android.widget.HorizontalScrollView
import android.widget.LinearLayout
import android.widget.TextView
import android.widget.Toast
import androidx.appcompat.app.AppCompatActivity
import androidx.lifecycle.lifecycleScope
import androidx.mediarouter.app.MediaRouteButton
import com.google.android.gms.cast.MediaInfo
import com.google.android.gms.cast.MediaLoadRequestData
import com.google.android.gms.cast.MediaMetadata
import com.google.android.gms.cast.framework.CastButtonFactory
import com.google.android.gms.cast.framework.CastContext
import kotlinx.coroutines.launch
import org.json.JSONArray
import org.json.JSONObject
import java.io.ByteArrayInputStream
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale

class MainActivity : AppCompatActivity() {
    companion object {
        const val EXTRA_OPEN_URL = "com.sportsurge.browser.OPEN_URL"
    }

    private lateinit var webView: WebView
    private lateinit var urlInput: EditText
    private lateinit var favoritesContainer: LinearLayout
    private lateinit var castBtn: Button
    private lateinit var starBtn: Button
    private lateinit var popupManager: PopupManager
    private lateinit var mouseBtn: Button
    private var dpadCursor: DpadCursor? = null
    private lateinit var webFrame: android.widget.FrameLayout
    private val chromeBars = mutableListOf<View>()
    private var fullscreenView: View? = null
    /** Host of the page in front, kept for the background request filter (WebView getters are main-thread only). */
    @Volatile private var currentPageHost: String = ""
    private var fullscreenCallback: WebChromeClient.CustomViewCallback? = null
    private var lastPlayPauseAt = 0L

    private val detectedStreams = mutableListOf<DetectedStream>()
    private val recentStreams = mutableListOf<DetectedStream>()
    private val bookmarks = mutableListOf<Pair<String, String>>() // title, url
    private val latestClearKeys = mutableMapOf<String, String>()
    private var activePopupDialog: AlertDialog? = null

    private val prefs by lazy { getSharedPreferences("sportsurge_browser", Context.MODE_PRIVATE) }

    @SuppressLint("SetJavaScriptEnabled")
    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        popupManager = PopupManager(this)
        loadBookmarks()
        loadRecentStreams()

        val root = LinearLayout(this).apply {
            orientation = LinearLayout.VERTICAL
            setBackgroundColor(Color.parseColor("#111318"))
            layoutParams = ViewGroup.LayoutParams(
                ViewGroup.LayoutParams.MATCH_PARENT,
                ViewGroup.LayoutParams.MATCH_PARENT
            )
        }

        // Top address bar (D-pad & touch friendly)
        val topBar = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
            gravity = Gravity.CENTER_VERTICAL
            setPadding(16, 12, 16, 8)
        }

        val backBtn = makeIconButton("◀") { if (webView.canGoBack()) webView.goBack() }
        val reloadBtn = makeIconButton("↻") { webView.reload() }

        urlInput = EditText(this).apply {
            setText("https://v2.sportsurge.net/")
            setTextColor(Color.WHITE)
            setHintTextColor(Color.GRAY)
            hint = "Enter URL or search"
            isSingleLine = true
            imeOptions = EditorInfo.IME_ACTION_GO
            inputType = InputType.TYPE_TEXT_VARIATION_URI
            setBackgroundColor(Color.parseColor("#1E222B"))
            setPadding(20, 14, 20, 14)
            layoutParams = LinearLayout.LayoutParams(0, ViewGroup.LayoutParams.WRAP_CONTENT, 1f).apply {
                setMargins(10, 0, 10, 0)
            }
            setSelectAllOnFocus(true)
            setOnEditorActionListener { _, actionId, event ->
                val enterKey = actionId == EditorInfo.IME_NULL &&
                    event?.keyCode == KeyEvent.KEYCODE_ENTER && event.action == KeyEvent.ACTION_DOWN
                if (actionId == EditorInfo.IME_ACTION_GO || actionId == EditorInfo.IME_ACTION_DONE || enterKey) {
                    loadInput(text.toString())
                    true
                } else false
            }
        }

        starBtn = makeIconButton("☆") { toggleBookmarkCurrent() }
        castBtn = makeIconButton("Cast (0)") { showCastSheet() }
        val rulesBtn = makeIconButton("🛡") { showPopupRulesDialog() }
        mouseBtn = makeIconButton("🖱") { if (isTv()) toggleDpadMouse() else showPhoneMouse() }
        if (isTv()) mouseBtn.setOnLongClickListener { showPhoneMouse(); true }
        // Phones: send the page (or any address) to the TV's browser.
        val sendTvBtn = makeIconButton("📺") { SendToTvDialog(this, webView.url ?: urlInput.text.toString()).show() }

        topBar.addView(backBtn)
        topBar.addView(reloadBtn)
        topBar.addView(urlInput)
        topBar.addView(starBtn)
        topBar.addView(castBtn)
        topBar.addView(rulesBtn)
        topBar.addView(mouseBtn)
        if (!isTv()) topBar.addView(sendTvBtn)

        // Favorites bar
        val favScroll = HorizontalScrollView(this).apply {
            isHorizontalScrollBarEnabled = false
            setPadding(16, 4, 16, 8)
        }
        favoritesContainer = LinearLayout(this).apply {
            orientation = LinearLayout.HORIZONTAL
        }
        favScroll.addView(favoritesContainer)
        renderFavorites()

        // WebView
        webView = WebView(this).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
            settings.javaScriptEnabled = true
            settings.domStorageEnabled = true
            settings.mediaPlaybackRequiresUserGesture = false
            settings.setSupportMultipleWindows(true)
            settings.javaScriptCanOpenWindowsAutomatically = true
            settings.mixedContentMode = WebSettings.MIXED_CONTENT_COMPATIBILITY_MODE
            addJavascriptInterface(JsBridge(), StreamSniffer.JS_BRIDGE_NAME)
        }

        webView.webViewClient = object : WebViewClient() {
            override fun onPageStarted(view: WebView?, url: String?, favicon: android.graphics.Bitmap?) {
                currentPageHost = url?.let { Uri.parse(it).host } ?: ""
                if (url != null) {
                    urlInput.setText(url)
                    updateStarIcon()
                }
                view?.evaluateJavascript(StreamSniffer.injectionScript, null)
            }

            override fun onPageFinished(view: WebView?, url: String?) {
                view?.evaluateJavascript(StreamSniffer.injectionScript, null)
                updateStarIcon()
            }

            // On the Chromecast the WebView sometimes doesn't put a newly loaded page on screen until
            // something else redraws it (e.g. a key press); nudge it when the new page becomes visible.
            override fun onPageCommitVisible(view: WebView?, url: String?) {
                view?.invalidate()
                view?.postDelayed({ view.invalidate() }, 500)
            }

            override fun doUpdateVisitedHistory(view: WebView?, url: String?, isReload: Boolean) {
                currentPageHost = url?.let { Uri.parse(it).host } ?: currentPageHost
            }

            // A crashed or killed page renderer would otherwise take the whole app down with it.
            override fun onRenderProcessGone(view: WebView?, detail: android.webkit.RenderProcessGoneDetail?): Boolean {
                android.util.Log.w("MainActivity", "WebView renderer gone (crashed=${detail?.didCrash()}); restarting page")
                Toast.makeText(this@MainActivity, "The page stopped responding — reloading", Toast.LENGTH_SHORT).show()
                recreate()
                return true
            }

            override fun shouldInterceptRequest(view: WebView?, request: WebResourceRequest?): WebResourceResponse? {
                val u = request?.url?.toString() ?: return null
                if (u.contains(".m3u8", true) || u.contains("/hls/", true) || u.contains("manifest.mpd", true)) {
                    if (!u.contains(".ts", true)) {
                        runOnUiThread {
                            recordDetectedStream(
                                url = u,
                                jsTitle = webView.title ?: "",
                                pageUrl = webView.url ?: u,
                                iframeUrl = "",
                                origin = ""
                            )
                        }
                    }
                }
                val host = request.url?.host ?: ""
                if (host.isNotBlank() && popupManager.getPolicy(host) == PopupPolicy.BLOCK && host != currentPageHost) {
                    return WebResourceResponse("text/plain", "utf-8", ByteArrayInputStream(ByteArray(0)))
                }
                return super.shouldInterceptRequest(view, request)
            }

            override fun shouldOverrideUrlLoading(view: WebView?, request: WebResourceRequest?): Boolean {
                val target = request?.url ?: return false
                val host = target.host ?: ""
                val currentHost = Uri.parse(view?.url ?: "").host ?: ""
                if (host.isNotBlank() && host != currentHost && popupManager.getPolicy(host) == PopupPolicy.BLOCK) {
                    popupManager.incrementBlocked()
                    return true
                }
                return false
            }
        }

        webView.webChromeClient = object : WebChromeClient() {
            // Page video fullscreen (the player's maximize button).
            override fun onShowCustomView(view: View, callback: CustomViewCallback) = enterFullscreen(view, callback)
            override fun onHideCustomView() = exitFullscreen()

            override fun onCreateWindow(view: WebView?, isDialog: Boolean, isUserGesture: Boolean, resultMsg: Message?): Boolean {
                val hit = view?.hitTestResult
                val extraUrl = hit?.extra
                if (!extraUrl.isNullOrBlank()) {
                    handlePopupUrl(extraUrl)
                } else {
                    val tempWeb = WebView(this@MainActivity)
                    tempWeb.webViewClient = object : WebViewClient() {
                        override fun shouldOverrideUrlLoading(v: WebView?, req: WebResourceRequest?): Boolean {
                            req?.url?.toString()?.let { handlePopupUrl(it) }
                            tempWeb.destroy()
                            return true
                        }
                    }
                    val transport = resultMsg?.obj as? WebView.WebViewTransport
                    transport?.webView = tempWeb
                    resultMsg?.sendToTarget()
                }
                return true
            }
        }

        root.addView(topBar)
        root.addView(favScroll)
        chromeBars += topBar
        chromeBars += favScroll
        webFrame = android.widget.FrameLayout(this).apply {
            layoutParams = LinearLayout.LayoutParams(ViewGroup.LayoutParams.MATCH_PARENT, 0, 1f)
        }
        webView.layoutParams = android.widget.FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT
        )
        webFrame.addView(webView)
        root.addView(webFrame)
        setContentView(root)

        // Back (remote, phone mouse, or system gesture) goes to the previous page; leaves the app only
        // when there is no page history.
        onBackPressedDispatcher.addCallback(this, object : androidx.activity.OnBackPressedCallback(true) {
            override fun handleOnBackPressed() {
                if (fullscreenView != null) {
                    exitFullscreen()
                } else if (webView.canGoBack()) {
                    webView.goBack()
                } else {
                    isEnabled = false
                    onBackPressedDispatcher.onBackPressed()
                    isEnabled = true
                }
            }
        })

        if (isTv()) {
            installTvLiteMode()
            // Built-in "mouse toggle": D-pad drives a cursor over the page, OK clicks.
            dpadCursor = DpadCursor(webView) {
                (webView.focusSearch(View.FOCUS_UP) ?: mouseBtn).requestFocus()
            }.apply { enabled = prefs.getBoolean("dpad_mouse", true) }
            webView.setOnFocusChangeListener { _, _ -> dpadCursor?.refreshVisibility() }
            webView.post { webView.requestFocus() }
        }

        val sentUrl = intent?.getStringExtra(EXTRA_OPEN_URL)
        if (sentUrl.isNullOrBlank()) webView.loadUrl("https://v2.sportsurge.net/") else loadInput(sentUrl)
    }

    private fun makeIconButton(label: String, onClick: () -> Unit): Button {
        return Button(this).apply {
            text = label
            isFocusable = true
            isFocusableInTouchMode = false
            setTextColor(Color.WHITE)
            setBackgroundColor(Color.parseColor("#252A34"))
            setPadding(18, 10, 18, 10)
            layoutParams = LinearLayout.LayoutParams(
                ViewGroup.LayoutParams.WRAP_CONTENT,
                ViewGroup.LayoutParams.WRAP_CONTENT
            ).apply { setMargins(4, 0, 4, 0) }
            setOnClickListener { onClick() }
        }
    }

    private fun loadInput(raw: String) {
        val t = raw.trim()
        if (t.isEmpty()) return
        val finalUrl = when {
            t.startsWith("http://") || t.startsWith("https://") -> t
            t.contains(".") && !t.contains(" ") -> "https://$t"
            else -> "https://duckduckgo.com/?q=${Uri.encode(t)}"
        }
        detectedStreams.clear()
        updateCastBadge()
        webView.loadUrl(finalUrl)
    }

    private fun handlePopupUrl(targetUrl: String) {
        val uri = runCatching { Uri.parse(targetUrl) }.getOrNull() ?: return
        val host = uri.host ?: ""
        val scheme = uri.scheme ?: ""

        when (popupManager.shouldAutoHandle(host, scheme)) {
            false -> return
            true -> {
                webView.loadUrl(targetUrl)
                return
            }
            null -> Unit
        }

        if (activePopupDialog?.isShowing == true) return
        val sourceHost = Uri.parse(webView.url ?: "").host ?: "This site"
        val popupDomain = host.ifBlank { "Popup Domain" }

        activePopupDialog = AlertDialog.Builder(this)
            .setTitle("Pop-up Attempt")
            .setMessage("$sourceHost wants to open:\n$targetUrl")
            .setPositiveButton("Allow") { _, _ -> webView.loadUrl(targetUrl) }
            .setNeutralButton("Allow $popupDomain Always") { _, _ ->
                popupManager.setPolicy(popupDomain, PopupPolicy.ALLOW)
                webView.loadUrl(targetUrl)
            }
            .setNegativeButton("Block $popupDomain") { _, _ ->
                popupManager.setPolicy(popupDomain, PopupPolicy.BLOCK)
            }
            .setOnCancelListener {
                popupManager.markDenied(popupDomain)
            }
            .show()
    }

    private fun recordDetectedStream(url: String, jsTitle: String, pageUrl: String, iframeUrl: String, origin: String) {
        if (detectedStreams.any { it.url == url }) return
        val mainTitle = webView.title?.trim().orEmpty()
        val bestTitle = when {
            mainTitle.isNotEmpty() && mainTitle != "about:blank" -> mainTitle
            jsTitle.isNotBlank() -> jsTitle
            else -> Uri.parse(pageUrl).host ?: "Stream"
        }
        val stream = DetectedStream(
            url = url,
            title = bestTitle,
            pageUrl = pageUrl,
            iframeUrl = iframeUrl,
            origin = origin,
            clearKeys = latestClearKeys.toMap()
        )
        detectedStreams.add(0, stream)
        recordRecentStream(stream)
        updateCastBadge()
    }

    private fun recordRecentStream(stream: DetectedStream) {
        recentStreams.removeAll { it.url == stream.url }
        recentStreams.add(0, stream)
        if (recentStreams.size > 25) {
            recentStreams.subList(25, recentStreams.size).clear()
        }
        saveRecentStreams()
    }

    private fun updateCastBadge() {
        castBtn.text = "Cast (${detectedStreams.size})"
    }

    private fun showCastSheet() {
        val combined = (detectedStreams + recentStreams.filter { r -> detectedStreams.none { it.url == r.url } })
        val fmt = SimpleDateFormat("MMM d, h:mm a", Locale.getDefault())
        val labels = combined.map { s ->
            "${s.title}\n${fmt.format(Date(s.detectedAt))} • ${s.url.take(48)}"
        }.toTypedArray()

        if (combined.isEmpty()) {
            Toast.makeText(this, "No streams detected yet. Start the video on the page first.", Toast.LENGTH_SHORT).show()
            return
        }

        var selectedIdx = 0
        AlertDialog.Builder(this)
            .setTitle("Streams & Cast")
            .setSingleChoiceItems(labels, 0) { _, which -> selectedIdx = which }
            .setPositiveButton("Play (PiP)") { _, _ ->
                val s = combined[selectedIdx]
                val ua = webView.settings.userAgentString
                val cookies = CookieManager.getInstance().getCookie(s.pageUrl) ?: ""
                startActivity(Intent(this, PlayerActivity::class.java).apply {
                    putExtra("stream_url", s.url)
                    putExtra("referer", s.pageUrl)
                    putExtra("origin", s.origin)
                    putExtra("user_agent", ua)
                    putExtra("cookies", cookies)
                })
            }
            .setNeutralButton("Cast / Share") { _, _ ->
                showCastOptionsForStream(combined[selectedIdx])
            }
            .setNegativeButton("Remove Bad") { _, _ ->
                val s = combined[selectedIdx]
                detectedStreams.removeAll { it.url == s.url }
                recentStreams.removeAll { it.url == s.url }
                saveRecentStreams()
                updateCastBadge()
            }
            .show()
    }

    private fun showCastOptionsForStream(stream: DetectedStream) {
        val options = arrayOf("Chromecast (Google Cast)", "DLNA / UPnP TV", "Share to Mac Server (/player)")
        AlertDialog.Builder(this)
            .setTitle(stream.title)
            .setItems(options) { _, which ->
                when (which) {
                    0 -> castToChromecast(stream)
                    1 -> castToDLNA(stream)
                    2 -> shareToServer(stream)
                }
            }
            .show()
    }

    private fun castToChromecast(stream: DetectedStream) {
        val castSession = runCatching { CastContext.getSharedInstance(this).sessionManager.currentCastSession }.getOrNull()
        if (castSession == null || !castSession.isConnected) {
            val routeBtn = MediaRouteButton(this)
            CastButtonFactory.setUpMediaRouteButton(this, routeBtn)
            AlertDialog.Builder(this)
                .setTitle("Connect Chromecast")
                .setMessage("Tap the Cast button below to pick your TV, then cast again.")
                .setView(routeBtn)
                .setPositiveButton("OK", null)
                .show()
            return
        }
        val metadata = MediaMetadata(MediaMetadata.MEDIA_TYPE_GENERIC).apply {
            putString(MediaMetadata.KEY_TITLE, stream.title)
        }
        val mediaInfo = MediaInfo.Builder(stream.url)
            .setStreamType(if (stream.url.contains(".m3u8", true)) MediaInfo.STREAM_TYPE_LIVE else MediaInfo.STREAM_TYPE_BUFFERED)
            .setContentType("application/x-mpegurl")
            .setMetadata(metadata)
            .build()
        castSession.remoteMediaClient?.load(MediaLoadRequestData.Builder().setMediaInfo(mediaInfo).setAutoplay(true).build())
        Toast.makeText(this, "Casting to ${castSession.castDevice?.friendlyName ?: "Chromecast"}", Toast.LENGTH_SHORT).show()
    }

    private fun castToDLNA(stream: DetectedStream) {
        lifecycleScope.launch {
            Toast.makeText(this@MainActivity, "Scanning for DLNA devices...", Toast.LENGTH_SHORT).show()
            val devices = DLNAController.discover()
            if (devices.isEmpty()) {
                Toast.makeText(this@MainActivity, "No DLNA devices found.", Toast.LENGTH_SHORT).show()
                return@launch
            }
            val names = devices.map { it.friendlyName }.toTypedArray()
            AlertDialog.Builder(this@MainActivity)
                .setTitle("Select DLNA TV")
                .setItems(names) { _, idx ->
                    lifecycleScope.launch {
                        val res = DLNAController.cast(devices[idx], stream.url, stream.title)
                        val msg = if (res.isSuccess) "Playing on ${devices[idx].friendlyName}" else "DLNA error: ${res.exceptionOrNull()?.message}"
                        Toast.makeText(this@MainActivity, msg, Toast.LENGTH_SHORT).show()
                    }
                }
                .show()
        }
    }

    private fun shareToServer(stream: DetectedStream) {
        val currentServer = prefs.getString("share_server", "http://192.168.1.100:5050") ?: "http://192.168.1.100:5050"
        val input = EditText(this).apply { setText(currentServer) }
        AlertDialog.Builder(this)
            .setTitle("Share Server URL")
            .setView(input)
            .setPositiveButton("Share") { _, _ ->
                val server = input.text.toString().trim()
                prefs.edit().putString("share_server", server).apply()
                lifecycleScope.launch {
                    val ua = webView.settings.userAgentString
                    val cookies = CookieManager.getInstance().getCookie(stream.pageUrl) ?: ""
                    val res = StreamShareClient.share(server, stream, ua, cookies)
                    val msg = if (res.isSuccess) "Shared to $server/player" else "Share failed: ${res.exceptionOrNull()?.message}"
                    Toast.makeText(this@MainActivity, msg, Toast.LENGTH_SHORT).show()
                }
            }
            .setNegativeButton("Cancel", null)
            .show()
    }

    /**
     * Blur-behind effects (CSS backdrop-filter) are the most expensive thing streaming sites draw and can
     * stall the TV's GPU for seconds. Turn them off in every frame of every page, from document start.
     */
    private fun installTvLiteMode() {
        if (!androidx.webkit.WebViewFeature.isFeatureSupported(androidx.webkit.WebViewFeature.DOCUMENT_START_SCRIPT)) return
        val js = """
            (function(){
              var css='*,*::before,*::after{backdrop-filter:none!important;-webkit-backdrop-filter:none!important}';
              function add(){
                if(document.getElementById('__ss_tv_lite')) return;
                var s=document.createElement('style'); s.id='__ss_tv_lite'; s.textContent=css;
                (document.head||document.documentElement).appendChild(s);
              }
              add(); document.addEventListener('DOMContentLoaded', add);
            })();
        """.trimIndent()
        androidx.webkit.WebViewCompat.addDocumentStartJavaScript(webView, js, setOf("*"))
    }

    override fun onDestroy() {
        dpadCursor?.release()
        super.onDestroy()
    }

    private fun enterFullscreen(view: View, callback: WebChromeClient.CustomViewCallback) {
        if (fullscreenView != null) { callback.onCustomViewHidden(); return }
        fullscreenView = view
        fullscreenCallback = callback
        view.setBackgroundColor(Color.BLACK)
        view.isFocusable = true
        // Inside webFrame (under the D-pad cursor layer), with the toolbar hidden so it fills the screen.
        webFrame.addView(view, 1, android.widget.FrameLayout.LayoutParams(
            ViewGroup.LayoutParams.MATCH_PARENT, ViewGroup.LayoutParams.MATCH_PARENT
        ))
        chromeBars.forEach { it.visibility = View.GONE }
        androidx.core.view.WindowCompat.getInsetsController(window, window.decorView).apply {
            hide(androidx.core.view.WindowInsetsCompat.Type.systemBars())
            systemBarsBehavior = androidx.core.view.WindowInsetsControllerCompat.BEHAVIOR_SHOW_TRANSIENT_BARS_BY_SWIPE
        }
        view.requestFocus()
        dpadCursor?.touchTarget = view
    }

    private fun exitFullscreen() {
        val view = fullscreenView ?: return
        fullscreenView = null
        dpadCursor?.touchTarget = null
        webFrame.removeView(view)
        chromeBars.forEach { it.visibility = View.VISIBLE }
        androidx.core.view.WindowCompat.getInsetsController(window, window.decorView)
            .show(androidx.core.view.WindowInsetsCompat.Type.systemBars())
        fullscreenCallback?.onCustomViewHidden()
        fullscreenCallback = null
        webView.requestFocus()
    }

    /** A phone sent a page to open (Send to TV), while the browser was already running. */
    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        val url = intent.getStringExtra(EXTRA_OPEN_URL) ?: return
        exitFullscreen()
        loadInput(url)
        webView.requestFocus()
    }

    override fun onResume() {
        super.onResume()
        RemoteMouseService.phoneActivityListener = { dpadCursor?.hideNow() }
        RemoteMouseService.refreshListener = { webView.reload() }
        webView.postDelayed({ webView.invalidate() }, 300)
    }

    override fun onPause() {
        RemoteMouseService.phoneActivityListener = null
        RemoteMouseService.refreshListener = null
        super.onPause()
    }

    override fun dispatchKeyEvent(event: KeyEvent): Boolean {
        val cursor = dpadCursor
        if (cursor != null) {
            // Double-press play/pause toggles the cursor, like the Mouse Toggle app.
            if (event.keyCode == KeyEvent.KEYCODE_MEDIA_PLAY_PAUSE && event.action == KeyEvent.ACTION_DOWN && event.repeatCount == 0) {
                val now = android.os.SystemClock.uptimeMillis()
                if (now - lastPlayPauseAt < 450) { lastPlayPauseAt = 0; toggleDpadMouse(); return true }
                lastPlayPauseAt = now
            }
            if (cursor.handleKey(event)) return true
        }
        return super.dispatchKeyEvent(event)
    }

    private fun toggleDpadMouse() {
        val cursor = dpadCursor ?: return
        cursor.enabled = !cursor.enabled
        prefs.edit().putBoolean("dpad_mouse", cursor.enabled).apply()
        if (cursor.enabled) {
            webView.requestFocus()
            Toast.makeText(this, "Mouse ON: arrows move the cursor, OK clicks, push past the top/bottom edge to scroll", Toast.LENGTH_LONG).show()
        } else {
            Toast.makeText(this, "Mouse OFF: arrows move between links", Toast.LENGTH_SHORT).show()
        }
    }

    private fun isTv(): Boolean =
        (getSystemService(Context.UI_MODE_SERVICE) as android.app.UiModeManager).currentModeType ==
            android.content.res.Configuration.UI_MODE_TYPE_TELEVISION

    /** Phone: open the touchpad. TV: show whether the cursor service is on and how to turn it on. */
    private fun showPhoneMouse() {
        if (!isTv()) {
            startActivity(Intent(this, TouchpadActivity::class.java))
            return
        }
        val ip = try {
            java.net.NetworkInterface.getNetworkInterfaces().toList()
                .filter { it.isUp && !it.isLoopback }
                .flatMap { it.inetAddresses.toList() }
                .firstOrNull { it is java.net.Inet4Address }?.hostAddress
        } catch (_: Exception) { null } ?: "unknown"
        val on = RemoteMouseService.isRunning
        val msg = if (on) {
            "Phone Mouse is ON.\n\nOn your phone, open Sportsurge Browser, tap 🖱 and pick this TV " +
                "(or enter $ip). The first time, type the PIN that appears at the top of the TV."
        } else {
            "Phone Mouse is OFF.\n\nTo use your phone as a mouse for this TV, open Accessibility settings and turn on " +
                "\"Sportsurge Phone Mouse\". Then on your phone, open Sportsurge Browser, tap 🖱 and pick this TV (or enter $ip)."
        }
        val b = AlertDialog.Builder(this).setTitle("Phone Mouse").setMessage(msg)
            .setPositiveButton(if (on) "OK" else "Open Accessibility settings") { _, _ ->
                if (!on) {
                    try {
                        startActivity(Intent(android.provider.Settings.ACTION_ACCESSIBILITY_SETTINGS))
                    } catch (_: Exception) {
                        Toast.makeText(this, "Accessibility settings not available", Toast.LENGTH_LONG).show()
                    }
                }
            }
        if (!on) b.setNegativeButton("Cancel", null)
        b.show()
    }

    private fun showPopupRulesDialog() {
        val entries = popupManager.allPolicies().entries.toList()
        val lines = entries.map { "${it.key} — ${it.value.label}" }.toTypedArray()
        AlertDialog.Builder(this)
            .setTitle("Popup Rules (${entries.size}) • Blocked: ${popupManager.blockedCount}")
            .setItems(lines) { _, idx ->
                val host = entries[idx].key
                popupManager.setPolicy(host, PopupPolicy.ASK)
                Toast.makeText(this, "Removed rule for $host", Toast.LENGTH_SHORT).show()
            }
            .setPositiveButton("Done", null)
            .show()
    }

    private fun toggleBookmarkCurrent() {
        val u = webView.url ?: return
        val existing = bookmarks.indexOfFirst { it.second.equals(u, ignoreCase = true) }
        if (existing >= 0) {
            bookmarks.removeAt(existing)
        } else {
            val t = webView.title?.takeIf { it.isNotBlank() } ?: Uri.parse(u).host ?: u
            bookmarks.add(t to u)
        }
        saveBookmarks()
        renderFavorites()
        updateStarIcon()
    }

    private fun updateStarIcon() {
        val u = webView.url ?: ""
        val saved = bookmarks.any { it.second.equals(u, ignoreCase = true) }
        starBtn.text = if (saved) "★" else "☆"
    }

    private fun renderFavorites() {
        favoritesContainer.removeAllViews()
        for ((title, url) in bookmarks) {
            val pill = Button(this).apply {
                text = "★ $title"
                isFocusable = true
                setTextColor(Color.WHITE)
                setBackgroundColor(Color.parseColor("#1E222B"))
                setPadding(16, 6, 16, 6)
                layoutParams = LinearLayout.LayoutParams(
                    ViewGroup.LayoutParams.WRAP_CONTENT,
                    ViewGroup.LayoutParams.WRAP_CONTENT
                ).apply { setMargins(0, 0, 8, 0) }
                setOnClickListener { loadInput(url) }
            }
            favoritesContainer.addView(pill)
        }
    }

    private fun loadBookmarks() {
        val raw = prefs.getString("bookmarks", null)
        if (raw.isNullOrBlank()) {
            bookmarks.add("Sportsurge" to "https://v2.sportsurge.net/")
            return
        }
        runCatching {
            val arr = JSONArray(raw)
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                bookmarks.add(o.getString("t") to o.getString("u"))
            }
        }
    }

    private fun saveBookmarks() {
        val arr = JSONArray()
        bookmarks.forEach { (t, u) -> arr.put(JSONObject().put("t", t).put("u", u)) }
        prefs.edit().putString("bookmarks", arr.toString()).apply()
    }

    private fun loadRecentStreams() {
        val raw = prefs.getString("recent_streams", null) ?: return
        runCatching {
            val arr = JSONArray(raw)
            for (i in 0 until arr.length()) {
                val o = arr.getJSONObject(i)
                recentStreams.add(
                    DetectedStream(
                        url = o.getString("url"),
                        title = o.optString("title", "Stream"),
                        pageUrl = o.optString("pageUrl", ""),
                        iframeUrl = o.optString("iframeUrl", ""),
                        origin = o.optString("origin", ""),
                        detectedAt = o.optLong("detectedAt", System.currentTimeMillis())
                    )
                )
            }
        }
    }

    private fun saveRecentStreams() {
        val arr = JSONArray()
        recentStreams.forEach { s ->
            arr.put(
                JSONObject()
                    .put("url", s.url)
                    .put("title", s.title)
                    .put("pageUrl", s.pageUrl)
                    .put("iframeUrl", s.iframeUrl)
                    .put("origin", s.origin)
                    .put("detectedAt", s.detectedAt)
            )
        }
        prefs.edit().putString("recent_streams", arr.toString()).apply()
    }

    inner class JsBridge {
        @JavascriptInterface
        fun onStreamDetected(url: String, title: String, pageUrl: String, iframeUrl: String, origin: String) {
            runOnUiThread { recordDetectedStream(url, title, pageUrl, iframeUrl, origin) }
        }

        @JavascriptInterface
        fun onClearKeys(jsonStr: String) {
            runCatching {
                val obj = JSONObject(jsonStr)
                obj.keys().forEach { k -> latestClearKeys[k] = obj.getString(k) }
            }
        }

        @JavascriptInterface
        fun onPopupAttempt(url: String) {
            runOnUiThread { handlePopupUrl(url) }
        }
    }
}
