@file:Suppress("unused", "MemberVisibilityCanBePrivate")

package com.leaflow.legado.jvm

import com.google.gson.JsonParser
import com.leaflow.legado.jvm.bridge.EngineCodec
import com.leaflow.legado.jvm.bridge.EngineCodec.optStr
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBook
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBookSource
import com.leaflow.legado.jvm.bridge.EngineCodec.parseChapter
import com.leaflow.legado.jvm.bridge.EngineCodec.parseReplaceRules
import com.leaflow.legado.jvm.bridge.EngineCodec.parseReqObject
import com.leaflow.legado.jvm.bridge.EngineCodec.str
import com.leaflow.legado.jvm.bridge.BatchSearchService
import com.leaflow.legado.jvm.bridge.ContentProcessService
import com.leaflow.legado.jvm.bridge.LoginService
import com.leaflow.legado.jvm.bridge.MediaTtsService
import com.leaflow.legado.jvm.bridge.SourceDebugService
import com.leaflow.legado.jvm.bridge.WebBookService
import com.leaflow.legado.spi.RequestContext
import com.leaflow.legado.spi.RuntimeConfigSnapshot
import com.leaflow.legado.spi.TaskCancellationRegistry
import com.script.rhino.ReadOnlyJavaObject
import com.script.rhino.RhinoScriptEngine
import com.script.rhino.RhinoWrapFactory
import io.legado.app.R
import io.legado.app.data.HostEntityDecoder
import io.legado.app.data.appDb
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.HttpTTS
import io.legado.app.data.entities.ReplaceRule
import io.legado.app.data.entities.rule.BookInfoRule
import io.legado.app.data.entities.rule.ContentRule
import io.legado.app.data.entities.rule.ExploreRule
import io.legado.app.data.entities.rule.ReviewRule
import io.legado.app.data.entities.rule.SearchRule
import io.legado.app.data.entities.rule.TocRule
import io.legado.app.help.AppCacheManager
import io.legado.app.help.CacheManager
import io.legado.app.help.ConcurrentRateLimiter
import io.legado.app.help.http.IosSystemProxySelector
import io.legado.app.help.rhino.NativeBaseSource
import io.legado.app.help.source.clearAllExploreCaches
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.runBlocking
import org.bouncycastle.jce.provider.BouncyCastleProvider
import java.security.Security
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList

/**
 * Single thin JNI entrypoint and 13-action book-source router (Clean Architecture v3).
 *
 * 13 Orthogonal Book-Source Actions:
 *   1. book.search        2. book.explore       3. book.info          4. book.toc
 *   5. book.content       6. book.reviews       7. book.action        8. content.process
 *   9. source.login      10. source.fetch      11. tts.synthesize    12. webjs.session
 *  13. source.debug
 */
object LegadoEngine {

    private val initLock = Any()
    @Volatile
    private var initialized = false
    private val activeJobs = ConcurrentHashMap<String, CopyOnWriteArrayList<Job>>()
    private val cancelledTaskIds = ConcurrentHashMap<String, Long>()

    init {
        configureSecurityOnce()
    }

    private fun configureSecurityOnce() {
        try {
            if (Security.getProvider(BouncyCastleProvider.PROVIDER_NAME) == null) {
                Security.addProvider(BouncyCastleProvider())
            }
        } catch (_: Throwable) {
        }
    }

    // ==================== 1. Lifecycle ====================

    @JvmStatic
    fun initialize(dataDirPath: String?) {
        if (!dataDirPath.isNullOrBlank()) {
            val prevDir = LegadoPlatformRegistry.dataDir
            LegadoPlatformRegistry.configureDataDir(dataDirPath)
            if (prevDir.absolutePath != LegadoPlatformRegistry.dataDir.absolutePath) {
                appDb.resetMemoryFallbacks()
            }
        }
        if (initialized) return
        synchronized(initLock) {
            if (initialized) return
            android.content.Context.setDataDirSupplier { LegadoPlatformRegistry.dataDir }
            android.content.Context.setStringResolver { resId -> R.resolveString(resId) }
            android.util.Log.setLogSink { line -> LegadoPlatformRegistry.activeHost().log(line) }
            android.webkit.WebSettings.setUserAgentSupplier { RuntimeConfigSnapshot.getCurrent().userAgent }
            com.leaflow.legado.spi.LegadoCookieManagerBridge.install()
            configureSecurityOnce()
            IosSystemProxySelector.installOnce()
            io.legado.app.help.http.okHttpClient
            io.legado.app.help.config.AppConfig.isCronet = false
            PlatformURLStreamHandlerFactory.installOnce()
            appDb.entityDecoder = object : HostEntityDecoder {
                override fun decodeBookSource(json: String): BookSource? = runCatching { parseBookSource(json) }.getOrNull()
                override fun decodeBookSourceList(json: String): List<BookSource> = runCatching {
                    JsonParser.parseString(json).asJsonArray.mapNotNull { runCatching { parseBookSource(it.toString()) }.getOrNull() }
                }.getOrDefault(emptyList())
                override fun decodeBook(json: String): Book? = runCatching { parseBook(json) }.getOrNull()
                override fun decodeBookList(json: String): List<Book> = runCatching {
                    JsonParser.parseString(json).asJsonArray.mapNotNull { parseBook(it.toString()) }
                }.getOrDefault(emptyList())
                override fun decodeChapter(json: String): BookChapter? = runCatching { parseChapter(json) }.getOrNull()
                override fun decodeChapterList(json: String): List<BookChapter> = runCatching {
                    JsonParser.parseString(json).asJsonArray.mapNotNull { parseChapter(it.toString()) }
                }.getOrDefault(emptyList())
                override fun decodeHttpTts(json: String): HttpTTS? = runCatching { EngineCodec.parseHttpTts(json) }.getOrNull()
                override fun decodeHttpTtsList(json: String): List<HttpTTS> = runCatching {
                    JsonParser.parseString(json).asJsonArray.mapNotNull { runCatching { EngineCodec.parseHttpTts(it.toString()) }.getOrNull() }
                }.getOrDefault(emptyList())
                override fun decodeReplaceRules(json: String): List<ReplaceRule> = runCatching { parseReplaceRules(json) }.getOrDefault(emptyList())
            }
            io.legado.app.help.http.BackstageWebView.webJsSessionOpener = { sourceKey, baseUrl, content ->
                val ctx = RequestContext.current()
                val source = ctx?.activeSource
                    ?: sourceKey?.let { appDb.bookSourceDao.getBookSource(it) }
                    ?: BookSource(bookSourceUrl = sourceKey ?: "")
                WebJsSessionManager.open(
                    source = source,
                    book = ctx?.activeBook,
                    chapter = ctx?.activeChapter,
                    baseUrl = baseUrl ?: source.getKey(),
                    content = content
                ).id
            }
            io.legado.app.help.http.BackstageWebView.webJsSessionCloser = { sid ->
                WebJsSessionManager.close(sid)
            }
            RhinoScriptEngine
            RhinoWrapFactory.register(BookSource::class.java, NativeBaseSource.factory)
            RhinoWrapFactory.register(HttpTTS::class.java, NativeBaseSource.factory)
            RhinoWrapFactory.register(ExploreRule::class.java, ReadOnlyJavaObject.factory)
            RhinoWrapFactory.register(SearchRule::class.java, ReadOnlyJavaObject.factory)
            RhinoWrapFactory.register(BookInfoRule::class.java, ReadOnlyJavaObject.factory)
            RhinoWrapFactory.register(ContentRule::class.java, ReadOnlyJavaObject.factory)
            RhinoWrapFactory.register(TocRule::class.java, ReadOnlyJavaObject.factory)
            RhinoWrapFactory.register(ReviewRule::class.java, ReadOnlyJavaObject.factory)
            RhinoWrapFactory.register(BookChapter::class.java, ReadOnlyJavaObject.factory)
            RhinoWrapFactory.register(Book.ReadConfig::class.java, ReadOnlyJavaObject.factory)
            initialized = true
        }
    }

    @JvmStatic
    fun registerDefaultHost(hostHandle: Long) {
        if (hostHandle != 0L) {
            LegadoPlatformRegistry.registerDefaultHost(JniPlatformBridge(hostHandle))
        } else {
            LegadoPlatformRegistry.resetDefaultHost()
        }
    }

    @JvmStatic
    fun cancelTask(taskId: String?) {
        if (taskId.isNullOrEmpty()) return
        val now = System.currentTimeMillis()
        cancelledTaskIds[taskId] = now
        if (cancelledTaskIds.size > 256) {
            cancelledTaskIds.entries.removeIf { now - it.value > 60_000L }
        }
        TaskCancellationRegistry.cancelTask(taskId)
        BatchSearchService.cancelByTaskId(taskId)
        SourceDebugService.cancelByTaskId(taskId)
        activeJobs.remove(taskId)?.forEach { it.cancel(CancellationException("Cancelled by host")) }
    }

    @JvmStatic
    fun updateRuntimeConfig(configJson: String?) {
        if (configJson.isNullOrBlank()) return
        RuntimeConfigSnapshot.updateFromJson(configJson)
        runCatching {
            val obj = JsonParser.parseString(configJson).asJsonObject
            obj.get("debugRecording")?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.let {
                LegadoPlatformRegistry.debugRecordingEnabled = it.asBoolean
            }
            if (obj.get("resetProxy")?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asBoolean == true) {
                IosSystemProxySelector.resetAndEvict()
            }
            if (obj.get("clearRateLimit")?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asBoolean == true) {
                ConcurrentRateLimiter.concurrentRecordMap.clear()
            }
            obj.get("evictCacheKey")?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asString?.takeIf { it.isNotEmpty() }?.let {
                CacheManager.deleteMemory(it)
            }
            obj.get("evictCacheKeys")?.takeIf { it.isJsonArray }?.asJsonArray?.forEach { el ->
                el?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asString?.takeIf { it.isNotEmpty() }?.let {
                    CacheManager.deleteMemory(it)
                }
            }
            obj.get("evictCachePrefix")?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asString?.let {
                if (it.isEmpty()) CacheManager.clearMemory() else CacheManager.deleteMemoryByPrefix(it)
            }
            obj.get("evictCookieDomain")?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asString?.takeIf { it.isNotEmpty() }?.let { d ->
                CacheManager.deleteMemory("${d}_cookie")
                CacheManager.deleteMemory("${d}_session_cookie")
            }
            if (obj.get("evictAllCookieMemory")?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asBoolean == true) {
                CacheManager.deleteMemoryBySuffix("_cookie")
                CacheManager.deleteMemoryBySuffix("_session_cookie")
            }
        }
    }

    @JvmStatic
    fun trimMemory() {
        AppCacheManager.clearSourceVariables()
        clearAllExploreCaches()
        ConcurrentRateLimiter.concurrentRecordMap.clear()
        IosSystemProxySelector.invalidateCache()
        CacheManager.clearMemory()
        BatchSearchService.closeIdleSessions()
        WebJsSessionManager.pruneExpired()
        runCatching { io.legado.app.help.http.clearProxyClientCache() }
        runCatching { io.legado.app.help.http.okHttpClient.connectionPool.evictAll() }
        runCatching { io.legado.app.help.http.okHttpClientBatch.connectionPool.evictAll() }
        runCatching { io.legado.app.utils.ACache.clearExpiredAll() }
    }

    // ==================== 2. 12 Orthogonal Book-Source Actions ====================

    @JvmStatic
    fun invoke(action: String, payloadJson: String?, hostHandle: Long, taskId: String?): String =
        invoke(action, payloadJson, hostForHandle(hostHandle), taskId)

    fun invoke(action: String, payloadJson: String?, host: LegadoPlatformPort, taskId: String? = null): String {
        initialize(null)
        val req = parseReqObject(payloadJson)
        return LegadoPlatformRegistry.withHost(host, taskId = taskId) {
            when (action) {
                "book.search" -> WebBookService.handleSearch(req, host, taskId)
                "book.explore" -> WebBookService.handleExplore(req, host, taskId)
                "book.info" -> WebBookService.handleBookInfo(req, host, taskId)
                "book.toc" -> WebBookService.handleToc(req, host, taskId)
                "book.content" -> WebBookService.handleContent(req, host, taskId)
                "book.reviews" -> WebBookService.handleReviews(req, host, taskId)
                "book.action" -> WebBookService.handleAction(req, host, taskId)
                "content.process" -> ContentProcessService.handleContentProcess(req)
                "source.login" -> LoginService.handleLogin(req, host, taskId)
                "source.fetch" -> MediaTtsService.handleFetchJson(req, host, taskId)
                "source.debug" -> SourceDebugService.handleDebug(req, host, taskId)
                "webjs.session" -> WebJsSessionManager.handleRequest(req, host, taskId)
                else -> throw IllegalArgumentException("Unknown LegadoEngine action: $action")
            }
        }
    }

    @JvmStatic
    fun invokeBinary(
        action: String,
        payloadJson: String?,
        inputBytes: ByteArray?,
        hostHandle: Long,
        taskId: String?
    ): ByteArray = invokeBinary(action, payloadJson, inputBytes, hostForHandle(hostHandle), taskId)

    fun invokeBinary(
        action: String,
        payloadJson: String?,
        inputBytes: ByteArray?,
        host: LegadoPlatformPort,
        taskId: String? = null
    ): ByteArray {
        initialize(null)
        val req = parseReqObject(payloadJson)
        return LegadoPlatformRegistry.withHost(host, taskId = taskId) {
            when (action) {
                "source.fetch" -> MediaTtsService.handleFetchBinary(req, inputBytes, host, taskId)
                "tts.synthesize" -> MediaTtsService.handleTtsSynthesizeBinary(req, host, taskId)
                else -> throw IllegalArgumentException("Unknown LegadoEngine binary action: $action")
            }
        }
    }

    // ==================== 3. Nested-Safe Tracked Coroutine Runner ====================

    internal fun isTaskCancelled(taskId: String): Boolean = cancelledTaskIds.containsKey(taskId)

    internal fun <T> runTrackedBlocking(taskId: String?, block: suspend () -> T): T {
        if (!taskId.isNullOrEmpty() && cancelledTaskIds.containsKey(taskId)) {
            throw CancellationException("Cancelled before start")
        }
        return runBlocking(LegadoPlatformRegistry.coroutineContext()) {
            val job = coroutineContext[Job]
            val jobList = if (!taskId.isNullOrEmpty() && job != null) {
                val list = activeJobs.computeIfAbsent(taskId) { CopyOnWriteArrayList() }
                list.add(job)
                if (cancelledTaskIds.containsKey(taskId)) {
                    list.remove(job)
                    job.cancel(CancellationException("Cancelled by host"))
                    throw CancellationException("Cancelled by host")
                }
                list
            } else null
            try {
                block()
            } finally {
                if (jobList != null && job != null && !taskId.isNullOrEmpty()) {
                    jobList.remove(job)
                    if (jobList.isEmpty()) {
                        activeJobs.remove(taskId, jobList)
                    }
                }
            }
        }
    }

    private fun hostForHandle(hostHandle: Long): LegadoPlatformPort =
        if (hostHandle != 0L) JniPlatformBridge(hostHandle) else LegadoPlatformRegistry.defaultHost
}
