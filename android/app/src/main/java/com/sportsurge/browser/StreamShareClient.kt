package com.sportsurge.browser

import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import org.json.JSONObject
import java.net.HttpURLConnection
import java.net.URL
import java.util.UUID

data class DetectedStream(
    val id: String = UUID.randomUUID().toString(),
    val url: String,
    val title: String,
    val pageUrl: String,
    val iframeUrl: String,
    val origin: String,
    val clearKeys: Map<String, String> = emptyMap(),
    val detectedAt: Long = System.currentTimeMillis()
)

object StreamShareClient {
    suspend fun share(
        serverBaseUrl: String,
        stream: DetectedStream,
        userAgent: String,
        cookies: String
    ): Result<String?> = withContext(Dispatchers.IO) {
        runCatching {
            val base = serverBaseUrl.trim().trimEnd('/')
            val payload = JSONObject().apply {
                put("id", stream.id)
                put("title", stream.title)
                put("stream_url", stream.url)
                put("iframe_url", stream.iframeUrl)
                put("page_url", stream.pageUrl)
                put("referer", stream.pageUrl)
                put("origin", stream.origin)
                put("user_agent", userAgent)
                put("cookies", cookies)
                if (stream.clearKeys.isNotEmpty()) {
                    put("clear_keys", JSONObject(stream.clearKeys))
                }
            }
            val conn = URL("$base/api/streams").openConnection() as HttpURLConnection
            conn.requestMethod = "POST"
            conn.doOutput = true
            conn.connectTimeout = 6000
            conn.readTimeout = 6000
            conn.setRequestProperty("Content-Type", "application/json")
            conn.outputStream.use { it.write(payload.toString().toByteArray()) }
            val code = conn.responseCode
            if (code !in 200..299) error("HTTP $code")
            val resp = conn.inputStream.bufferedReader().use { it.readText() }
            val json = JSONObject(resp)
            json.optString("decrypted_url").takeIf { it.isNotBlank() }
        }
    }
}
