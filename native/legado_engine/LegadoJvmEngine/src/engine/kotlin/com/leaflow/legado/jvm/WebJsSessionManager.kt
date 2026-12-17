package com.leaflow.legado.jvm

import android.webkit.WebView
import com.google.gson.GsonBuilder
import com.google.gson.JsonElement
import com.google.gson.JsonObject
import com.leaflow.legado.jvm.bridge.EngineCodec
import com.leaflow.legado.jvm.bridge.EngineCodec.OUT_GSON
import com.leaflow.legado.jvm.bridge.EngineCodec.evalRhinoSuspended
import com.leaflow.legado.jvm.bridge.EngineCodec.optStr
import com.leaflow.legado.jvm.bridge.EngineCodec.parseAnyBaseSource
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBook
import com.leaflow.legado.jvm.bridge.EngineCodec.parseChapter
import com.leaflow.legado.jvm.bridge.EngineCodec.str
import io.legado.app.data.entities.BaseSource
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource
import io.legado.app.help.CacheManager
import io.legado.app.help.http.CookieStore
import io.legado.app.help.source.getBookType
import io.legado.app.help.webView.WebJsExtensions
import io.legado.app.model.analyzeRule.AnalyzeRule.Companion.setChapter
import io.legado.app.model.analyzeRule.AnalyzeRule.Companion.setRuleData
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.runBlocking
import org.mozilla.javascript.NativeArray
import org.mozilla.javascript.NativeJavaObject
import org.mozilla.javascript.NativeObject
import org.mozilla.javascript.Scriptable
import org.mozilla.javascript.Undefined
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit

/**
 * Stateful per-WebView-load session holding a single `WebJsExtensions` + `AnalyzeRule` +
 * cancellable `CoroutineScope` across all JS bridge calls during one `<webjs>` lifecycle.
 *
 * Binds full [com.leaflow.legado.spi.RequestContext] per bridge call (zero global `ReadBook` clobbering).
 */
object WebJsSessionManager {
    private const val SESSION_TTL_MS = 5 * 60 * 1000L
    private val GSON = GsonBuilder().disableHtmlEscaping().serializeNulls().create()
    private val ASYNC_NAMES = setOf(
        "run", "ajaxAwait", "connectAwait", "getAwait", "headAwait", "postAwait",
        "webViewAwait", "webViewGetSourceAwait", "decryptStrAwait", "encryptBase64Await",
        "encryptHexAwait", "createSignHexAwait", "downloadFileAwait", "readTxtFileAwait",
        "importScriptAwait", "getStringAwait"
    )
    private val SAFE_JS_IDENT_REGEX = Regex("^(?:(java|source|cache|cookie)\\.)?[A-Za-z_\$][A-Za-z0-9_\$]*$")

    /**
     * Dynamic host proxy stored in `Session.scope` so async `<webjs>` coroutines always route JNI
     * callbacks through the currently live `ScopedHost` of the active `executeBridgeCall` (never
     * a stale handle freed when `open()` returned).
     */
    internal class DynamicSessionHost(initialHost: LegadoPlatformPort) : LegadoPlatformPort {
        @Volatile
        var delegate: LegadoPlatformPort = initialHost

        override fun webViewLoad(requestJson: String) = delegate.webViewLoad(requestJson)
        override fun presentUiPrompt(kind: String, metaJson: String?, binaryData: ByteArray?) =
            delegate.presentUiPrompt(kind, metaJson, binaryData)
        override fun webCookies(op: String, payloadJson: String?) = delegate.webCookies(op, payloadJson)
        override fun platformQuery(op: String, payloadJson: String?) = delegate.platformQuery(op, payloadJson)
        override fun onDomainEvent(topic: String, payloadJson: String?) = delegate.onDomainEvent(topic, payloadJson)
        override fun invalidateDeviceInfoCache() = delegate.invalidateDeviceInfoCache()
        override fun deviceInfo() = delegate.deviceInfo()
    }

    class Session internal constructor(
        val id: String,
        val source: BaseSource,
        val book: Book?,
        val chapter: BookChapter?,
        val baseUrl: String,
        val initialContent: String?,
        val scope: CoroutineScope,
        val webView: WebView,
        val webJsExt: WebJsExtensions,
        private val dynamicHost: DynamicSessionHost,
        @Volatile var lastAccessMs: Long = System.currentTimeMillis()
    ) {
        val pendingCallbacks = ConcurrentHashMap<String, (Boolean, String?) -> Unit>()
        val analyzeRuleLock = Any()
        private val activeBridgeCallCount = java.util.concurrent.atomic.AtomicInteger(0)

        fun enterBridgeCall(host: LegadoPlatformPort) {
            activeBridgeCallCount.incrementAndGet()
            dynamicHost.delegate = host
        }

        fun leaveBridgeCall() {
            if (activeBridgeCallCount.decrementAndGet() <= 0) {
                activeBridgeCallCount.set(0)
                dynamicHost.delegate = LegadoPlatformRegistry.defaultHost
            }
        }

        fun cancelAll() {
            scope.cancel()
            dynamicHost.delegate = LegadoPlatformRegistry.defaultHost
            val pending = ArrayList(pendingCallbacks.entries)
            pendingCallbacks.clear()
            pending.forEach { (reqId, cb) ->
                CacheManager.deleteMemory(reqId)
                cb.invoke(false, "WebJsSession closed")
            }
        }
    }

    private val sessions = ConcurrentHashMap<String, Session>()

    fun pruneExpired() {
        val cutoff = System.currentTimeMillis() - SESSION_TTL_MS
        sessions.entries.forEach { entry ->
            if (entry.value.lastAccessMs < cutoff && sessions.remove(entry.key, entry.value)) {
                entry.value.cancelAll()
            }
        }
    }

    fun open(
        source: BaseSource,
        book: Book?,
        chapter: BookChapter?,
        baseUrl: String,
        content: String?
    ): Session {
        pruneExpired()
        val id = "wjs_sess_${UUID.randomUUID().toString().replace("-", "")}"
        val callerCtx = com.leaflow.legado.spi.RequestContext.current()
        val rootTaskId = callerCtx?.taskId
        val dynamicHost = DynamicSessionHost(LegadoPlatformRegistry.activeHost())
        val baseCtx = com.leaflow.legado.spi.RequestContext(
            host = dynamicHost,
            sourceKey = source.getKey(),
            taskId = rootTaskId,
            activeSource = source,
            activeBook = book,
            activeChapter = chapter,
            webviewResult = callerCtx?.webviewResult ?: java.util.concurrent.atomic.AtomicReference(null)
        )
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO + baseCtx)
        lateinit var session: Session
        val compatWebView = WebView(splitties.init.appCtx)
        val bookType = (source as? BookSource)?.getBookType() ?: 0
        val webJsExt = WebJsExtensions(source, scope, compatWebView, bookType, null) { reqId, isSuccess ->
            val data = CacheManager.getFromMemory(reqId)?.toString()
            CacheManager.deleteMemory(reqId)
            session.pendingCallbacks.remove(reqId)?.invoke(isSuccess, data)
        }
        webJsExt.analyzeRule.setRuleData(book)
        webJsExt.analyzeRule.setChapter(chapter)
        if (content != null) {
            webJsExt.analyzeRule.setContent(content, baseUrl)
        } else {
            webJsExt.analyzeRule.setBaseUrl(baseUrl)
        }
        session = Session(
            id = id,
            source = source,
            book = book,
            chapter = chapter,
            baseUrl = baseUrl,
            initialContent = content,
            scope = scope,
            webView = compatWebView,
            webJsExt = webJsExt,
            dynamicHost = dynamicHost
        )
        sessions[id] = session
        return session
    }

    fun closeAll() {
        val all = ArrayList(sessions.values)
        sessions.clear()
        all.forEach { it.cancelAll() }
    }

    fun get(sessionId: String?): Session? {
        if (sessionId.isNullOrBlank()) return null
        val s = sessions[sessionId] ?: return null
        s.lastAccessMs = System.currentTimeMillis()
        return s
    }

    fun close(sessionId: String?): Session? {
        if (sessionId.isNullOrBlank()) return null
        return sessions.remove(sessionId)?.also { it.cancelAll() }
    }

    fun executeBridgeCall(
        session: Session,
        funName: String,
        args: Array<String?>,
        script: String?,
        host: LegadoPlatformPort,
        taskId: String?,
        rawArgs: List<JsonElement?>? = null,
        evalFallback: (Session, String, String?) -> Any?
    ): Map<String, Any?> {
        session.lastAccessMs = System.currentTimeMillis()
        session.enterBridgeCall(host)
        return try {
            LegadoPlatformRegistry.withHost(
                host = host,
                sourceKey = session.source.getKey(),
                taskId = taskId,
                activeSource = session.source,
                activeBook = session.book,
                activeChapter = session.chapter
            ) {
                if (funName in ASYNC_NAMES) {
                    val doneLatch = CountDownLatch(1)
                    val okRef = java.util.concurrent.atomic.AtomicBoolean(false)
                    val resultRef = java.util.concurrent.atomic.AtomicReference<String?>(null)
                    val reqId = "wjs_${UUID.randomUUID().toString().replace("-", "")}"
                    session.pendingCallbacks[reqId] = { success, data ->
                        okRef.set(success)
                        resultRef.set(data)
                        doneLatch.countDown()
                    }
                    // Capture the exact child Job(s) spawned by `session.webJsExt.request` on `session.scope`
                    // so cancellation or 60s timeout cancels those coroutines immediately (zero orphaned jobs /
                    // zero post-return `ScopedHost` dereferences / zero unsynchronized `AnalyzeRule` races).
                    val spawnedJobs: List<Job> = runBlocking(Dispatchers.Main) {
                        val scopeJob = session.scope.coroutineContext[Job]
                        val before = scopeJob?.children?.toSet() ?: emptySet()
                        session.webJsExt.request(funName, args, reqId)
                        scopeJob?.children?.filter { it !in before }?.toList() ?: emptyList()
                    }
                    val deadline = System.currentTimeMillis() + 60_000L
                    var completed = false
                    while (System.currentTimeMillis() < deadline) {
                        if (taskId != null && LegadoEngine.isTaskCancelled(taskId)) {
                            session.pendingCallbacks.remove(reqId)
                            CacheManager.deleteMemory(reqId)
                            spawnedJobs.forEach { it.cancel(CancellationException("WebJsExtensions.$funName cancelled")) }
                            return@withHost mapOf("ok" to false, "type" to "string", "value" to "WebJsExtensions.$funName cancelled")
                        }
                        if (doneLatch.await(150, TimeUnit.MILLISECONDS)) {
                            completed = true
                            break
                        }
                    }
                    if (!completed) {
                        session.pendingCallbacks.remove(reqId)
                        CacheManager.deleteMemory(reqId)
                        spawnedJobs.forEach { it.cancel(CancellationException("WebJsExtensions.$funName timed out")) }
                        return@withHost mapOf("ok" to false, "type" to "string", "value" to "WebJsExtensions.$funName timed out")
                    }
                    return@withHost mapOf("ok" to okRef.get(), "type" to "string", "value" to (resultRef.get() ?: ""))
                }

                val expr = script?.takeIf { it.isNotBlank() } ?: buildInvocationScript(funName, args, rawArgs)
                try {
                    val evaluated = synchronized(session.analyzeRuleLock) {
                        evalFallback(session, expr, taskId)
                    }
                    encodeTypedResult(true, evaluated)
                } catch (t: Throwable) {
                    mapOf("ok" to false, "type" to "string", "value" to (t.message ?: t.toString()))
                }
            }
        } finally {
            session.leaveBridgeCall()
        }
    }

    private fun buildInvocationScript(funName: String, args: Array<String?>, rawArgs: List<JsonElement?>? = null): String {
        val safeName = funName.trim()
        require(SAFE_JS_IDENT_REGEX.matches(safeName)) { "Unsafe WebJs bridge method name: $safeName" }
        val targetCall = if (safeName.contains('.')) safeName else "java.$safeName"
        val argLiterals = if (rawArgs != null) {
            rawArgs.joinToString(", ") { el -> if (el == null || el.isJsonNull) "null" else el.toString() }
        } else {
            args.joinToString(", ") { a -> if (a == null) "null" else GSON.toJson(a) }
        }
        return "$targetCall($argLiterals)"
    }

    fun encodeTypedResult(ok: Boolean, raw: Any?): Map<String, Any?> {
        val v = if (raw is NativeJavaObject) raw.unwrap() else raw
        if (v == null || v === Undefined.instance || v === Scriptable.NOT_FOUND) {
            return mapOf("ok" to ok, "type" to "null", "value" to null)
        }
        return when (v) {
            is Boolean -> mapOf("ok" to ok, "type" to "boolean", "value" to v)
            is Number -> mapOf("ok" to ok, "type" to "number", "value" to v)
            is CharSequence -> mapOf("ok" to ok, "type" to "string", "value" to v.toString())
            is ByteArray -> mapOf("ok" to ok, "type" to "string", "value" to String(v, Charsets.UTF_8))
            is JsonElement -> mapOf("ok" to ok, "type" to "json", "value" to v.toString())
            is List<*>, is Array<*>, is Map<*, *>, is NativeArray, is NativeObject ->
                mapOf("ok" to ok, "type" to "json", "value" to GSON.toJson(EngineCodec.detachRhinoValue(v)))
            else -> mapOf("ok" to ok, "type" to "string", "value" to v.toString())
        }
    }

    fun handleRequest(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String = when (val op = req.str("op")) {
        "open" -> {
            val source = parseAnyBaseSource(req)
            val book = parseBook(req.optStr("bookJson"))
            val chapter = parseChapter(req.optStr("chapterJson"))
            val baseUrl = req.optStr("baseUrl")?.ifEmpty { null } ?: source.getKey()
            val session = open(source, book, chapter, baseUrl, req.optStr("content"))
            OUT_GSON.toJson(mapOf(
                "sessionId" to session.id,
                "jsInjection" to WebJsExtensions.JS_INJECTION,
                "nameJava" to WebJsExtensions.nameJava,
                "nameSource" to WebJsExtensions.nameSource,
                "nameCache" to WebJsExtensions.nameCache,
                "resultFn" to WebJsExtensions.JSBridgeResult
            ))
        }
        "close" -> {
            val session = close(req.optStr("sessionId"))
            OUT_GSON.toJson(mapOf("ok" to true, "book" to session?.book, "chapter" to session?.chapter))
        }
        "invoke" -> {
            val existing = get(req.optStr("sessionId"))
            val ephemeral = existing == null
            val session = existing ?: open(
                source = parseAnyBaseSource(req),
                book = parseBook(req.optStr("bookJson")),
                chapter = parseChapter(req.optStr("chapterJson")),
                baseUrl = req.optStr("baseUrl")?.ifEmpty { null } ?: "",
                content = req.optStr("content")
            )
            val argsEl = req.get("args")
            val rawArgs: List<JsonElement?>? = if (argsEl != null && argsEl.isJsonArray) argsEl.asJsonArray.map { it } else null
            val args: Array<String?> = if (argsEl != null && argsEl.isJsonArray) {
                Array(argsEl.asJsonArray.size()) { i ->
                    val el = argsEl.asJsonArray[i]
                    when {
                        el == null || el.isJsonNull -> null
                        el.isJsonPrimitive -> el.asString
                        else -> el.toString()
                    }
                }
            } else emptyArray()
            try {
                val res = executeBridgeCall(
                    session = session,
                    funName = req.str("funName"),
                    args = args,
                    script = req.optStr("script"),
                    host = host,
                    taskId = taskId,
                    rawArgs = rawArgs
                ) { s, expr, tid ->
                    LegadoEngine.runTrackedBlocking(tid) {
                        evalRhinoSuspended(expr, s.source.jsLib, analyzeRule = s.webJsExt.analyzeRule) {
                            put("java", s.webJsExt)
                            put("source", s.source)
                            put("cache", CacheManager)
                            put("cookie", CookieStore)
                            put("book", s.book)
                            put("chapter", s.chapter)
                            put("baseUrl", s.baseUrl)
                            put("result", s.initialContent ?: "")
                        }
                    }
                }
                OUT_GSON.toJson(res)
            } finally {
                if (ephemeral) close(session.id)
            }
        }
        else -> throw IllegalArgumentException("Unknown webjs.session op: $op")
    }
}
