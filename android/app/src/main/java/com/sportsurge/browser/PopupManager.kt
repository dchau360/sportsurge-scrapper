package com.sportsurge.browser

import android.content.Context
import org.json.JSONObject

enum class PopupPolicy(val label: String) {
    ASK("Ask"),
    ALLOW("Allow"),
    BLOCK("Block")
}

class PopupManager(private val context: Context) {
    private val prefs = context.getSharedPreferences("popup_policies", Context.MODE_PRIVATE)
    private val policies = mutableMapOf<String, PopupPolicy>()
    private val deniedUntil = mutableMapOf<String, Long>()
    var blockedCount: Int = 0
        private set

    init {
        loadDefaultsAndSaved()
    }

    private fun loadDefaultsAndSaved() {
        try {
            val jsonStr = context.assets.open("default_popup_policies.json")
                .bufferedReader().use { it.readText() }
            val obj = JSONObject(jsonStr)
            obj.keys().forEach { host ->
                val v = obj.optString(host)
                val p = PopupPolicy.entries.firstOrNull { it.label.equals(v, ignoreCase = true) }
                if (p != null) policies[host.lowercase()] = p
            }
        } catch (_: Exception) {}

        val savedJson = prefs.getString("rules", null)
        if (!savedJson.isNullOrBlank()) {
            try {
                val obj = JSONObject(savedJson)
                obj.keys().forEach { host ->
                    val v = obj.optString(host)
                    val p = PopupPolicy.entries.firstOrNull { it.label.equals(v, ignoreCase = true) }
                    if (p != null) policies[host.lowercase()] = p
                }
            } catch (_: Exception) {}
        }
    }

    fun getPolicy(host: String): PopupPolicy {
        return policies[host.lowercase().trim()] ?: PopupPolicy.ASK
    }

    fun setPolicy(host: String, policy: PopupPolicy) {
        val norm = host.lowercase().trim()
        if (norm.isEmpty()) return
        if (policy == PopupPolicy.ASK) {
            policies.remove(norm)
        } else {
            policies[norm] = policy
        }
        save()
    }

    fun allPolicies(): Map<String, PopupPolicy> = policies.toSortedMap()

    fun shouldAutoHandle(targetHost: String, scheme: String): Boolean? {
        val s = scheme.lowercase()
        if (s == "about" || s == "javascript" || s.isEmpty()) {
            blockedCount++
            return false
        }
        val norm = targetHost.lowercase().trim()
        if (norm.isEmpty()) return null
        return when (getPolicy(norm)) {
            PopupPolicy.BLOCK -> {
                blockedCount++
                false
            }
            PopupPolicy.ALLOW -> true
            PopupPolicy.ASK -> {
                val until = deniedUntil[norm] ?: 0L
                if (System.currentTimeMillis() < until) {
                    blockedCount++
                    false
                } else null
            }
        }
    }

    fun markDenied(targetHost: String) {
        val norm = targetHost.lowercase().trim()
        if (norm.isNotEmpty()) {
            deniedUntil[norm] = System.currentTimeMillis() + 10_000L
        }
        blockedCount++
    }

    fun incrementBlocked() {
        blockedCount++
    }

    private fun save() {
        val obj = JSONObject()
        policies.forEach { (k, v) -> obj.put(k, v.label) }
        prefs.edit().putString("rules", obj.toString()).apply()
    }
}
