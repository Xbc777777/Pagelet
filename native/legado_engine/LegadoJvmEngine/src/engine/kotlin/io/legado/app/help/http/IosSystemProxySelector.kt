package io.legado.app.help.http

import com.google.gson.Gson
import com.google.gson.JsonParser
import com.leaflow.legado.jvm.DeviceInfo
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import okhttp3.OkHttpClient
import okhttp3.Request
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.ProxySelector
import java.net.SocketAddress
import java.net.URI
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * JVM-level ProxySelector consulting iOS CFNetwork system Wi-Fi/VPN/PAC proxy settings.
 * PAC script fetching runs 100% on direct OkHttp sockets inside JVM (ZERO Swift URLSession),
 * while Swift only runs Apple's pure offline CFNetworkCopyProxiesForAutoConfigurationScript evaluator.
 */
object IosSystemProxySelector : ProxySelector() {
    private val installed = AtomicBoolean(false)
    private const val CACHE_TTL_MS = 5_000L
    private const val PAC_TTL_MS = 10_000L
    private const val PAC_SCRIPT_TTL_MS = 60_000L
    private const val PAC_NEGATIVE_TTL_MS = 30_000L
    private const val MAX_PAC_HOST_ENTRIES = 256
    private const val MAX_PAC_SCRIPT_ENTRIES = 32

    private data class PacCacheEntry(val proxies: List<Proxy>, val expiresAtMs: Long)
    private data class PacScriptEntry(val script: String?, val expiresAtMs: Long)

    @Volatile
    private var cachedInfo: DeviceInfo? = null

    @Volatile
    private var cachedAtMs: Long = 0L

    private val pacHostCache = ConcurrentHashMap<String, PacCacheEntry>()
    private val pacScriptCache = ConcurrentHashMap<String, PacScriptEntry>()
    private val gson = Gson()

    private val directPacClient by lazy {
        OkHttpClient.Builder()
            .proxy(Proxy.NO_PROXY)
            .connectTimeout(5, TimeUnit.SECONDS)
            .readTimeout(5, TimeUnit.SECONDS)
            .build()
    }

    fun installOnce() {
        if (!installed.compareAndSet(false, true)) return
        try {
            setDefault(this)
        } catch (_: Throwable) {
        }
    }

    fun invalidateCache() {
        cachedAtMs = 0L
        pacHostCache.clear()
        pacScriptCache.clear()
        runCatching { LegadoPlatformRegistry.activeHostOrNull()?.invalidateDeviceInfoCache() }
        runCatching { LegadoPlatformRegistry.defaultHost.invalidateDeviceInfoCache() }
    }

    fun resetAndEvict() {
        invalidateCache()
        runCatching { okHttpClient.connectionPool.evictAll() }
    }

    private fun currentDeviceInfo(): DeviceInfo {
        val now = System.currentTimeMillis()
        val prev = cachedInfo
        if (prev != null && now - cachedAtMs < CACHE_TTL_MS) {
            return prev
        }
        val fresh = try {
            LegadoPlatformRegistry.activeHost().deviceInfo()
        } catch (_: Throwable) {
            DeviceInfo()
        }
        cachedInfo = fresh
        cachedAtMs = now
        return fresh
    }

    private fun parseIpv4(ip: String): Long? {
        val parts = ip.split('.')
        if (parts.size != 4) return null
        var acc = 0L
        for (p in parts) {
            val v = p.toIntOrNull() ?: return null
            if (v !in 0..255) return null
            acc = (acc shl 8) or v.toLong()
        }
        return acc
    }

    private fun isLoopbackHost(host: String?): Boolean {
        val h = host?.trim()?.lowercase() ?: return false
        if (h == "localhost" || h == "0.0.0.0" || h == "::1" || h == "[::1]") return true
        val ipv4 = parseIpv4(h) ?: return false
        return ((ipv4 ushr 24) and 0xFFL) == 127L
    }

    private fun matchesCidr(host: String, cidr: String): Boolean {
        val slash = cidr.indexOf('/')
        if (slash <= 0) return false
        val hostIp = parseIpv4(host) ?: return false
        val netIp = parseIpv4(cidr.substring(0, slash)) ?: return false
        val prefix = cidr.substring(slash + 1).toIntOrNull() ?: return false
        if (prefix !in 0..32) return false
        val mask = if (prefix == 0) 0L else (-1L shl (32 - prefix)) and 0xFFFFFFFFL
        return (hostIp and mask) == (netIp and mask)
    }

    private fun matchesException(host: String?, exceptions: List<String>): Boolean {
        if (host.isNullOrBlank() || exceptions.isEmpty()) return false
        val h = host.trim().lowercase()
        for (raw in exceptions) {
            val pattern = raw.trim().lowercase()
            if (pattern.isEmpty()) continue
            if (pattern == "<local>") {
                if (!h.contains('.')) return true
                continue
            }
            if (pattern == "*" || pattern == h) return true
            if (pattern.contains('/') && matchesCidr(h, pattern)) return true
            if (pattern.startsWith("*.")) {
                val suffix = pattern.substring(1)
                if (h.endsWith(suffix) || h == suffix.substring(1)) return true
            } else if (pattern.endsWith(".*")) {
                val prefix = pattern.substring(0, pattern.length - 1)
                if (h.startsWith(prefix)) return true
            } else if (pattern.contains("*")) {
                val regex = Regex("^" + Regex.escape(pattern).replace("\\*", ".*") + "$")
                if (regex.matches(h)) return true
            }
        }
        return false
    }

    private val pacScriptLock = Any()

    private fun fetchPacScript(pacUrl: String): String? {
        val now = System.currentTimeMillis()
        pacScriptCache[pacUrl]?.let { if (now < it.expiresAtMs) return it.script }
        synchronized(pacScriptLock) {
            val nowLocked = System.currentTimeMillis()
            pacScriptCache[pacUrl]?.let { if (nowLocked < it.expiresAtMs) return it.script }
            val script = runCatching {
                val req = Request.Builder().url(pacUrl).get().build()
                directPacClient.newCall(req).execute().use { resp ->
                    if (!resp.isSuccessful) return@use null
                    resp.body.string().takeIf { it.isNotBlank() }
                }
            }.getOrNull()
            if (pacScriptCache.size >= MAX_PAC_SCRIPT_ENTRIES) {
                pacScriptCache.entries.removeIf { nowLocked >= it.value.expiresAtMs }
                if (pacScriptCache.size >= MAX_PAC_SCRIPT_ENTRIES) pacScriptCache.clear()
            }
            val ttl = if (script != null) PAC_SCRIPT_TTL_MS else PAC_NEGATIVE_TTL_MS
            pacScriptCache[pacUrl] = PacScriptEntry(script, nowLocked + ttl)
            return script
        }
    }

    private fun resolvePacProxies(uri: URI, pacUrl: String): List<Proxy>? {
        val cacheKey = "${pacUrl}|${uri.scheme}|${uri.host}|${uri.port}"
        val now = System.currentTimeMillis()
        pacHostCache[cacheKey]?.let { entry ->
            if (now < entry.expiresAtMs) return entry.proxies
        }
        val script = fetchPacScript(pacUrl) ?: return null
        val payload = gson.toJson(mapOf("script" to script, "url" to uri.toString()))
        val raw = runCatching { LegadoPlatformRegistry.activeHost().platformQuery("evalPac", payload) }.getOrNull()
        if (raw.isNullOrBlank()) return null
        val resolved = mutableListOf<Proxy>()
        runCatching {
            val arr = JsonParser.parseString(raw).asJsonArray
            for (el in arr) {
                if (!el.isJsonObject) continue
                val obj = el.asJsonObject
                val type = obj.get("type")?.asString?.lowercase() ?: "direct"
                val host = obj.get("host")?.asString?.trim().orEmpty()
                val port = obj.get("port")?.asInt ?: 0
                when (type) {
                    "direct" -> resolved.add(Proxy.NO_PROXY)
                    "http", "https" -> if (host.isNotEmpty() && port > 0) {
                        resolved.add(Proxy(Proxy.Type.HTTP, InetSocketAddress.createUnresolved(host, port)))
                    }
                    "socks", "socks4", "socks5" -> if (host.isNotEmpty() && port > 0) {
                        resolved.add(Proxy(Proxy.Type.SOCKS, InetSocketAddress.createUnresolved(host, port)))
                    }
                }
            }
        }
        if (resolved.isEmpty()) return null
        if (pacHostCache.size >= MAX_PAC_HOST_ENTRIES) {
            pacHostCache.entries.removeIf { now >= it.value.expiresAtMs }
            if (pacHostCache.size >= MAX_PAC_HOST_ENTRIES) pacHostCache.clear()
        }
        pacHostCache[cacheKey] = PacCacheEntry(resolved, now + PAC_TTL_MS)
        return resolved
    }

    override fun select(uri: URI?): MutableList<Proxy> {
        if (uri == null || isLoopbackHost(uri.host)) {
            return mutableListOf(Proxy.NO_PROXY)
        }
        val info = currentDeviceInfo()
        if (matchesException(uri.host, info.proxyExceptions)) {
            return mutableListOf(Proxy.NO_PROXY)
        }
        val pacUrl = info.pacUrl?.trim().orEmpty()
        if (pacUrl.isNotEmpty()) {
            resolvePacProxies(uri, pacUrl)?.let { return it.toMutableList() }
        }
        val scheme = uri.scheme?.lowercase() ?: ""
        if (scheme == "https" || scheme == "wss") {
            val h = info.httpsProxyHost?.trim().orEmpty()
            val p = info.httpsProxyPort
            if (h.isNotEmpty() && p > 0) {
                return mutableListOf(Proxy(Proxy.Type.HTTP, InetSocketAddress.createUnresolved(h, p)))
            }
        }
        if (scheme == "http" || scheme == "https" || scheme == "ws" || scheme == "wss") {
            val h = info.httpProxyHost?.trim().orEmpty()
            val p = info.httpProxyPort
            if (h.isNotEmpty() && p > 0) {
                return mutableListOf(Proxy(Proxy.Type.HTTP, InetSocketAddress.createUnresolved(h, p)))
            }
        }
        val sh = info.socksProxyHost?.trim().orEmpty()
        val sp = info.socksProxyPort
        if (sh.isNotEmpty() && sp > 0) {
            return mutableListOf(Proxy(Proxy.Type.SOCKS, InetSocketAddress.createUnresolved(sh, sp)))
        }
        return mutableListOf(Proxy.NO_PROXY)
    }

    override fun connectFailed(uri: URI?, sa: SocketAddress?, ioe: IOException?) {
        val host = uri?.host?.lowercase()
        if (!host.isNullOrEmpty()) {
            val needle = "|$host|"
            pacHostCache.keys.removeIf { it.lowercase().contains(needle) }
        } else {
            pacHostCache.clear()
        }
    }
}
