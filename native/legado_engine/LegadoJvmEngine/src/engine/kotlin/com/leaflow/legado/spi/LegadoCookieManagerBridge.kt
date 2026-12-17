package com.leaflow.legado.spi

import android.webkit.CookieManager
import com.google.gson.Gson
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import io.legado.app.utils.NetworkUtils
import java.util.concurrent.ConcurrentHashMap

/**
 * Platform-SPI backing for android.webkit.CookieManager (1:1 Android WebView cookie isolation).
 *
 * Owns both in-JVM WebView cookie state and iOS WKHTTPCookieStore mirroring (`host.webCookies`)
 * so `src/android-runtime` remains 100% decoupled from `com.leaflow.legado.jvm.*`.
 */
object LegadoCookieManagerBridge : CookieManager.Bridge {
    private val GSON = Gson()

    private class DomainCookies {
        val persistent = LinkedHashMap<String, String>()
        val session = LinkedHashMap<String, String>()
    }

    private val domains = ConcurrentHashMap<String, DomainCookies>()

    fun install() {
        CookieManager.installBridge(this)
    }

    private fun domainKey(url: String?): String {
        if (url.isNullOrEmpty()) return ""
        val sub = NetworkUtils.getSubDomain(url)
        return if (sub.isNotEmpty()) sub else url.trim()
    }

    override fun hasCookies(): Boolean {
        for (bucket in domains.values) {
            synchronized(bucket) {
                if (bucket.persistent.isNotEmpty() || bucket.session.isNotEmpty()) return true
            }
        }
        return false
    }

    override fun getCookie(url: String): String {
        val key = domainKey(url)
        if (key.isEmpty()) return ""
        val bucket = domains[key] ?: return ""
        val merged = LinkedHashMap<String, String>()
        synchronized(bucket) {
            merged.putAll(bucket.persistent)
            merged.putAll(bucket.session)
        }
        if (merged.isEmpty()) return ""
        return merged.entries.joinToString("; ") { "${it.key}=${it.value}" }
    }

    override fun setCookie(url: String, kvCookie: String, isPersistent: Boolean) {
        val key = domainKey(url)
        if (key.isEmpty() || kvCookie.isEmpty()) return
        val bucket = domains.computeIfAbsent(key) { DomainCookies() }
        synchronized(bucket) {
            val target = if (isPersistent) bucket.persistent else bucket.session
            val other = if (isPersistent) bucket.session else bucket.persistent
            for (seg in kvCookie.split(';')) {
                val t = seg.trim()
                val eq = t.indexOf('=')
                if (eq > 0) {
                    val name = t.substring(0, eq).trim()
                    val value = t.substring(eq + 1).trim()
                    target[name] = value
                    other.remove(name)
                }
            }
        }
        runCatching {
            val payload = linkedMapOf<String, Any>(
                "url" to url,
                "cookie" to kvCookie,
                "isPersistent" to isPersistent
            )
            LegadoPlatformRegistry.activeHost().webCookies("sync", GSON.toJson(payload))
        }
    }

    override fun removeCookieKey(url: String, cookieName: String) {
        val key = domainKey(url)
        if (key.isEmpty() || cookieName.isEmpty()) return
        domains[key]?.let { bucket ->
            synchronized(bucket) {
                bucket.persistent.remove(cookieName)
                bucket.session.remove(cookieName)
            }
        }
        runCatching {
            val payload = linkedMapOf("url" to url, "name" to cookieName)
            LegadoPlatformRegistry.activeHost().webCookies("removeKey", GSON.toJson(payload))
        }
    }

    override fun removeAllCookies() {
        domains.clear()
        runCatching { LegadoPlatformRegistry.activeHost().webCookies("clearAll", null) }
    }

    override fun removeSessionCookies() {
        for (bucket in domains.values) {
            synchronized(bucket) {
                bucket.session.clear()
            }
        }
        runCatching { LegadoPlatformRegistry.activeHost().webCookies("clearSession", null) }
    }

    fun removeCookieForUrl(url: String) {
        val key = domainKey(url)
        if (key.isNotEmpty()) {
            domains.remove(key)
        }
    }
}
