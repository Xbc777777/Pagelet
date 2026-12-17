package com.leaflow.legado.jvm

import com.google.gson.Gson
import com.google.gson.GsonBuilder
import com.google.gson.JsonParser
import com.leaflow.legado.spi.DebugSink
import com.leaflow.legado.spi.RequestContext
import com.leaflow.legado.spi.RuntimeConfigSnapshot
import io.legado.app.data.entities.BaseSource
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.ReplaceRule
import io.legado.app.help.source.clearExploreKindsCache
import java.io.File
import kotlin.coroutines.CoroutineContext
import kotlin.coroutines.EmptyCoroutineContext

/**
 * Pure 5-primitive stateless iOS platform port (Clean Architecture v3 Route B2).
 *
 * ZERO HTTP fallback (`httpRequest` permanently removed — 100% of HTTP runs on OkHttp 5.3.2).
 * ZERO Graphics JNI codec, ZERO Legado domain objects.
 */
interface LegadoPlatformPort {
    /** 1. Stateless headless WKWebView load (all WebJs session IDs, scripts & regexes passed inside requestJson). */
    fun webViewLoad(requestJson: String): RawPlatformResponse? = null

    /**
     * 2. Pure interactive UI prompt:
     *    - "captcha": metaJson={"title":...}, binaryData=pre-downloaded image bytes; returns body=enteredCode
     *    - "browser": metaJson={"url":...,"title":...,"html":...,"headers":{...},"method":...,"body":...,"awaitResult":bool,"refetchAfterSuccess":bool}
     *    - "toast": metaJson={"message":...,"isLong":bool}
     *    - "openUrl": metaJson={"name":...,"url":...,"title":...,"origin":...,"mimeType":...}
     *    - "copyText": metaJson={"text":...}
     */
    fun presentUiPrompt(kind: String, metaJson: String? = null, binaryData: ByteArray? = null): RawPlatformResponse? = null

    /** 3. WebKit cookie mirror ("sync", "clear", "clearAll") driven by JVM CookieStore. */
    fun webCookies(op: String, payloadJson: String? = null): String? = null

    /** 4. Stateless OS & SQLite host queries ("store.op", "entity.get", "deviceInfo", "evalPac", "icloudRoot", "uiAppearance"). */
    fun platformQuery(op: String, payloadJson: String? = null): String? = null

    /** 5. Unidirectional JVM -> Swift UI domain event stream. */
    fun onDomainEvent(topic: String, payloadJson: String? = null) {}

    fun invalidateDeviceInfoCache() {}

    fun deviceInfo(): DeviceInfo {
        val raw = platformQuery("deviceInfo", null)
        return parseDeviceInfo(raw)
    }

    // ---- Typed convenience helpers for upstream compat shims (never need overriding by Swift) ----

    fun getAndroidId(): String {
        val snap = RuntimeConfigSnapshot.getCurrent()
        return if (snap.pushedByHost) snap.androidId else deviceInfo().androidId
    }
    fun getWebViewUserAgent(): String {
        val snap = RuntimeConfigSnapshot.getCurrent()
        return if (snap.pushedByHost) snap.userAgent else deviceInfo().userAgent
    }
    fun getSandboxRootPath(): String {
        val snap = RuntimeConfigSnapshot.getCurrent()
        return if (snap.pushedByHost) snap.sandboxRootPath else deviceInfo().sandboxRootPath
    }

    fun log(message: String) {
        onDomainEvent("log", PORT_GSON.toJson(mapOf("message" to message)))
    }

    fun toast(message: String, isLong: Boolean) {
        presentUiPrompt("toast", PORT_GSON.toJson(mapOf("message" to message, "isLong" to isLong)))
    }

    fun copyText(text: String) {
        presentUiPrompt("copyText", PORT_GSON.toJson(mapOf("text" to text)))
    }

    fun openUrl(url: String, mimeType: String? = null) {
        presentUiPrompt("openUrl", PORT_GSON.toJson(linkedMapOf("name" to "url", "url" to url, "mimeType" to mimeType)))
    }

    fun openRoute(name: String, url: String? = null, title: String? = null, origin: String? = null, html: String? = null) {
        presentUiPrompt(
            "openUrl",
            PORT_GSON.toJson(linkedMapOf("name" to name, "url" to url, "title" to title, "origin" to origin, "html" to html))
        )
    }

    fun refreshExplore() {
        val ctx = RequestContext.current()
        val sk = LegadoPlatformRegistry.activeSourceKey()
        val bookSource = (ctx?.activeSource as? BookSource)
            ?: sk?.takeIf { it.isNotEmpty() }?.let { io.legado.app.data.appDb.bookSourceDao.getBookSource(it) }
        if (bookSource != null) {
            LegadoEngine.runTrackedBlocking(ctx?.taskId) {
                bookSource.clearExploreKindsCache()
            }
        }
        onDomainEvent("explore", PORT_GSON.toJson(mapOf("op" to "refresh", "sourceKey" to sk)))
    }

    fun startBrowser(
        url: String,
        title: String,
        html: String?,
        headers: Map<String, String>? = null,
        method: String? = null,
        body: String? = null,
        jsInjection: String? = null
    ) {
        val meta = linkedMapOf<String, Any?>(
            "url" to url,
            "title" to title,
            "html" to html,
            "headers" to headers,
            "method" to method,
            "body" to body,
            "jsInjection" to jsInjection,
            "awaitResult" to false,
            "refetchAfterSuccess" to false,
            "sourceKey" to LegadoPlatformRegistry.activeSourceKey()
        )
        presentUiPrompt("browser", PORT_GSON.toJson(meta))
    }

    fun startBrowserAwait(
        url: String,
        title: String,
        refetchAfterSuccess: Boolean,
        html: String?,
        headers: Map<String, String>? = null,
        method: String? = null,
        body: String? = null,
        jsInjection: String? = null
    ): RawPlatformResponse? {
        val meta = linkedMapOf<String, Any?>(
            "url" to url,
            "title" to title,
            "html" to html,
            "headers" to headers,
            "method" to method,
            "body" to body,
            "jsInjection" to jsInjection,
            "awaitResult" to true,
            "refetchAfterSuccess" to refetchAfterSuccess,
            "sourceKey" to LegadoPlatformRegistry.activeSourceKey()
        )
        return presentUiPrompt("browser", PORT_GSON.toJson(meta))
    }

    /**
     * Resolves & downloads captcha image bytes inside JVM OkHttp first (or decodes data: URI),
     * then presents pure binary imageData to iOS UI — ZERO re-entrant JNI!
     */
    fun getVerificationCode(imageUrl: String): String {
        val rawUrl = imageUrl.trim()
        val imageBytes: ByteArray? = resolveCaptchaImageBytes(rawUrl)
        val meta = linkedMapOf<String, Any?>(
            "imageUrl" to rawUrl,
            "sourceKey" to LegadoPlatformRegistry.activeSourceKey()
        )
        return presentUiPrompt("captcha", PORT_GSON.toJson(meta), imageBytes)?.body.orEmpty()
    }

    companion object {
        private val PORT_GSON: Gson = GsonBuilder().disableHtmlEscaping().create()

        internal fun parseDeviceInfo(raw: String?): DeviceInfo {
            if (raw.isNullOrBlank()) return DeviceInfo()
            return try {
                val obj = JsonParser.parseString(raw).asJsonObject
                fun str(k: String): String? = obj.get(k)?.takeIf { !it.isJsonNull }?.asString?.ifBlank { null }
                fun port(k: String): Int = obj.get(k)?.takeIf { !it.isJsonNull }?.asInt ?: 0
                val exceptions: List<String> = obj.get("proxyExceptions")
                    ?.takeIf { it.isJsonArray }
                    ?.asJsonArray
                    ?.mapNotNull { it.takeIf { e -> !e.isJsonNull }?.asString?.trim()?.takeIf { s -> s.isNotEmpty() } }
                    ?: emptyList()
                DeviceInfo(
                    androidId = str("androidId") ?: "leaflow-ios-device",
                    userAgent = str("userAgent") ?: DeviceInfo().userAgent,
                    sandboxRootPath = str("sandboxRootPath") ?: DeviceInfo().sandboxRootPath,
                    httpProxyHost = str("httpProxyHost"),
                    httpProxyPort = port("httpProxyPort"),
                    httpsProxyHost = str("httpsProxyHost"),
                    httpsProxyPort = port("httpsProxyPort"),
                    socksProxyHost = str("socksProxyHost"),
                    socksProxyPort = port("socksProxyPort"),
                    proxyExceptions = exceptions,
                    pacUrl = str("pacUrl")
                )
            } catch (_: Throwable) {
                DeviceInfo()
            }
        }

        private fun resolveCaptchaImageBytes(imageUrl: String): ByteArray? {
            if (imageUrl.isEmpty()) return null
            if (imageUrl.startsWith("data:", ignoreCase = true)) {
                return try {
                    val commaIdx = imageUrl.indexOf(',')
                    if (commaIdx <= 0) return null
                    val meta = imageUrl.substring(5, commaIdx)
                    val dataPart = imageUrl.substring(commaIdx + 1)
                    if (meta.contains(";base64", ignoreCase = true)) {
                        android.util.Base64.decode(dataPart, android.util.Base64.DEFAULT)
                    } else {
                        java.net.URLDecoder.decode(dataPart, "UTF-8").toByteArray(Charsets.UTF_8)
                    }
                } catch (_: Throwable) {
                    null
                }
            }
            return try {
                val sourceKey = LegadoPlatformRegistry.activeSourceKey()
                val source = sourceKey?.let { io.legado.app.data.appDb.bookSourceDao.getBookSource(it) }
                val baseUrl = source?.bookSourceUrl
                val resolved = io.legado.app.utils.NetworkUtils.getAbsoluteURL(baseUrl, imageUrl)
                val taskId = RequestContext.current()?.taskId
                LegadoEngine.runTrackedBlocking(taskId) {
                    val au = io.legado.app.model.analyzeRule.AnalyzeUrl(
                        mUrl = resolved,
                        baseUrl = baseUrl ?: "",
                        source = source,
                        coroutineContext = kotlin.coroutines.coroutineContext
                    )
                    au.getByteArrayAwait()
                }
            } catch (_: Throwable) {
                null
            }
        }
    }
}

data class DeviceInfo(
    val androidId: String = "leaflow-ios-device",
    val userAgent: String = "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    val sandboxRootPath: String = System.getProperty("java.io.tmpdir", "/tmp"),
    val httpProxyHost: String? = null,
    val httpProxyPort: Int = 0,
    val httpsProxyHost: String? = null,
    val httpsProxyPort: Int = 0,
    val socksProxyHost: String? = null,
    val socksProxyPort: Int = 0,
    val proxyExceptions: List<String> = emptyList(),
    val pacUrl: String? = null
)

data class RawPlatformResponse(
    val url: String = "",
    val body: String = "",
    val bodyBytes: ByteArray? = null,
    val statusCode: Int = 200,
    val headers: Map<String, String> = emptyMap(),
    val multiHeaders: Map<String, List<String>>? = null,
    val isRedirect: Boolean = false,
    val cookieHeader: String? = null
)

/**
 * RequestContext-backed platform host, domain event emitter, and sandbox data directory registry.
 */
object LegadoPlatformRegistry {
    private val EVENT_GSON: Gson = GsonBuilder().disableHtmlEscaping().create()

    private val NOOP_HOST: LegadoPlatformPort = object : LegadoPlatformPort {}

    @Volatile
    var defaultHost: LegadoPlatformPort = NOOP_HOST

    /**
     * Raw HTTP HTML capture is OFF by default so production search/toc/content never ships
     * multi-megabyte raw HTML across JNI. Enabled only during explicit Debug sessions.
     */
    @Volatile
    var debugRecordingEnabled: Boolean = false

    @Volatile
    var dataDir: File = File(System.getProperty("java.io.tmpdir", "/tmp"), "LegadoJvmState").apply { mkdirs() }

    @JvmStatic
    fun registerDefaultHost(host: LegadoPlatformPort) {
        defaultHost = host
        io.legado.app.help.http.IosSystemProxySelector.invalidateCache()
    }

    @JvmStatic
    fun resetDefaultHost() {
        registerDefaultHost(NOOP_HOST)
    }

    @JvmStatic
    fun configureDataDir(path: String?) {
        if (!path.isNullOrBlank()) {
            val dir = File(path)
            if (!dir.exists()) dir.mkdirs()
            dataDir = dir
        }
        android.content.Context.setDataDirSupplier { dataDir }
        android.content.Context.setStringResolver { resId -> io.legado.app.R.resolveString(resId) }
    }

    @JvmStatic
    fun emitDomainEvent(topic: String, payload: Any? = null) {
        val json = when (payload) {
            null -> null
            is String -> payload
            else -> EVENT_GSON.toJson(payload)
        }
        try {
            activeHost().onDomainEvent(topic, json)
        } catch (_: Throwable) {
        }
    }

    @JvmStatic
    fun coroutineContext(
        host: LegadoPlatformPort? = RequestContext.current()?.host,
        sourceKey: String? = RequestContext.current()?.sourceKey
    ): CoroutineContext {
        val cur = RequestContext.current()
        if (cur != null && (host == null || host === cur.host) && (sourceKey == null || sourceKey == cur.sourceKey)) {
            return cur
        }
        val effectiveHost = host ?: cur?.host ?: defaultHost
        val effectiveKey = sourceKey ?: cur?.sourceKey
        return RequestContext(
            taskId = cur?.taskId,
            subTaskId = cur?.subTaskId,
            isBatchMode = cur?.isBatchMode ?: false,
            sourceKey = effectiveKey,
            host = effectiveHost,
            activeSource = cur?.activeSource,
            activeBook = cur?.activeBook,
            activeChapter = cur?.activeChapter,
            activeReplaceRules = cur?.activeReplaceRules,
            chineseConverterType = cur?.chineseConverterType,
            adaptSpecialStyle = cur?.adaptSpecialStyle,
            threadCount = cur?.threadCount,
            precisionSearch = cur?.precisionSearch,
            debugSink = cur?.debugSink,
            batchProgressSink = cur?.batchProgressSink,
            lastRawResponse = cur?.lastRawResponse ?: java.util.concurrent.atomic.AtomicReference(null),
            webviewResult = cur?.webviewResult ?: java.util.concurrent.atomic.AtomicReference(null),
            entityOverlay = cur?.entityOverlay ?: com.leaflow.legado.spi.RequestEntityOverlay()
        )
    }

    @JvmStatic
    fun activeHost(): LegadoPlatformPort = RequestContext.current()?.host ?: defaultHost

    @JvmStatic
    fun activeHostOrNull(): LegadoPlatformPort? = RequestContext.current()?.host

    @JvmStatic
    fun activeSourceKey(): String? = RequestContext.current()?.let { it.sourceKey ?: it.activeSource?.getKey() }

    @JvmStatic
    fun recordLastRawResponse(body: String?) {
        if (debugRecordingEnabled && body != null) {
            RequestContext.current()?.lastRawResponse?.set(body)
        }
    }

    @JvmStatic
    fun consumeLastRawResponse(): String? = RequestContext.current()?.lastRawResponse?.getAndSet(null)

    @JvmStatic
    fun <T> withHost(
        host: LegadoPlatformPort?,
        sourceKey: String? = null,
        taskId: String? = null,
        activeSource: BaseSource? = null,
        activeBook: Book? = null,
        activeChapter: BookChapter? = null,
        activeReplaceRules: List<ReplaceRule>? = null,
        chineseConverterType: Int? = null,
        adaptSpecialStyle: Boolean? = null,
        threadCount: Int? = null,
        precisionSearch: Boolean? = null,
        debugSink: DebugSink? = null,
        batchProgressSink: com.leaflow.legado.spi.BatchProgressSink? = null,
        block: () -> T
    ): T {
        val prev = RequestContext.current()
        val next = RequestContext(
            taskId = taskId ?: prev?.taskId,
            subTaskId = prev?.subTaskId,
            isBatchMode = prev?.isBatchMode ?: false,
            sourceKey = sourceKey ?: activeSource?.getKey() ?: prev?.sourceKey,
            host = host ?: prev?.host ?: defaultHost,
            activeSource = activeSource ?: prev?.activeSource,
            activeBook = activeBook ?: prev?.activeBook,
            activeChapter = activeChapter ?: prev?.activeChapter,
            activeReplaceRules = activeReplaceRules ?: prev?.activeReplaceRules,
            chineseConverterType = chineseConverterType ?: prev?.chineseConverterType,
            adaptSpecialStyle = adaptSpecialStyle ?: prev?.adaptSpecialStyle,
            threadCount = threadCount ?: prev?.threadCount,
            precisionSearch = precisionSearch ?: prev?.precisionSearch,
            debugSink = debugSink ?: prev?.debugSink,
            batchProgressSink = batchProgressSink ?: prev?.batchProgressSink,
            lastRawResponse = java.util.concurrent.atomic.AtomicReference(null),
            entityOverlay = prev?.entityOverlay ?: com.leaflow.legado.spi.RequestEntityOverlay()
        )
        return RequestContext.withContext(next, block)
    }

    @JvmStatic
    fun sandboxRootDir(): File {
        val p = activeHost().getSandboxRootPath().trim()
        val dir = File(if (p.isNotEmpty()) p else dataDir.path)
        if (!dir.exists()) dir.mkdirs()
        return dir
    }

    private val ALLOWED_DATA_SUBDIRS = setOf("files", "cache", "ext_cache", "acache", "tmp")

    @JvmStatic
    fun resolveSafeSandboxFile(target: File): File {
        val sandboxRoot = sandboxRootDir().canonicalFile
        val dataRoot = dataDir.canonicalFile
        val candidate = if (target.isAbsolute) target.canonicalFile else File(sandboxRoot, target.path).canonicalFile
        val candPath = candidate.path

        // 1. Allowed inside explicit JS sandbox root (when distinct from dataRoot)
        if (sandboxRoot.path != dataRoot.path &&
            (candPath == sandboxRoot.path || candPath.startsWith(sandboxRoot.path + File.separator))
        ) {
            return candidate
        }

        // 2. Inside dataDir: ONLY allow dedicated subdirectories (files/cache/ext_cache/acache/tmp),
        //    blocking direct access to sensitive root files (.android_id, legacy cookies.json, *.sqlite, etc.).
        if (candPath.startsWith(dataRoot.path + File.separator)) {
            val rel = candPath.substring(dataRoot.path.length + 1)
            val firstSegment = rel.substringBefore(File.separatorChar)
            if (firstSegment in ALLOWED_DATA_SUBDIRS) {
                return candidate
            }
        }

        throw SecurityException("Path escapes Legado sandbox: ${target.path}")
    }
}
