package com.leaflow.legado.jvm.bridge

import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.leaflow.legado.jvm.LegadoEngine
import com.leaflow.legado.jvm.LegadoPlatformPort
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.jvm.bridge.EngineCodec.OUT_GSON
import com.leaflow.legado.jvm.bridge.EngineCodec.bool
import com.leaflow.legado.jvm.bridge.EngineCodec.int
import com.leaflow.legado.jvm.bridge.EngineCodec.long
import com.leaflow.legado.jvm.bridge.EngineCodec.optStr
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBookSource
import com.leaflow.legado.jvm.bridge.EngineCodec.str
import com.leaflow.legado.spi.DebugSink
import com.leaflow.legado.spi.RequestContext
import com.leaflow.legado.spi.RequestEntityOverlay
import com.script.ScriptException
import io.legado.app.constant.AppConst
import io.legado.app.constant.AppPattern
import io.legado.app.constant.BookSourceType
import io.legado.app.data.appDb
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource
import io.legado.app.exception.ContentEmptyException
import io.legado.app.exception.NoStackTraceException
import io.legado.app.exception.TocEmptyException
import io.legado.app.help.book.isWebFile
import io.legado.app.help.source.exploreKinds
import io.legado.app.model.Debug
import io.legado.app.model.webBook.WebBook
import io.legado.app.utils.HtmlFormatter
import io.legado.app.utils.isAbsUrl
import io.legado.app.utils.onEachParallel
import kotlinx.coroutines.coroutineScope
import io.legado.app.utils.stackTraceStr
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.mozilla.javascript.WrappedException
import java.net.InetSocketAddress
import java.net.Socket
import java.net.URI
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicInteger

/**
 * 1:1 upstream Legado single-source debug (`Debug.kt`) & source verification (`CheckSourceService.kt`) kernel.
 *
 * - Streams real-time logs & raw stage sources (`state = 1/10/20/30/40/1000/-1`) directly through
 *   the per-call [RequestContext.debugSink] -> `host.onDomainEvent(...)` with zero global state.
 * - Mutates `BookSource` strictly via upstream `removeInvalidGroups()`, `removeErrorComment()`,
 *   `addGroup()`, `removeGroup()`, `addErrorComment()`, `getCheckKeyword()`, and `getInvalidGroupNames()`.
 */
internal object SourceDebugService {

    private const val BATCH_EMIT_INTERVAL_MS = 200L

    @OptIn(ExperimentalCoroutinesApi::class)
    private val checkBatchDispatcher = Dispatchers.IO.limitedParallelism(AppConst.MAX_THREAD)

    private val activeCheckPauseStates = ConcurrentHashMap<String, MutableStateFlow<Boolean>>()
    private val activeCheckJobs = ConcurrentHashMap<String, Job>()

    fun handleDebug(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String =
        when (val mode = req.optStr("mode") ?: "debug") {
            "debug" -> handleSingleDebug(req, host, taskId)
            "check" -> handleCheckSource(req, host, taskId)
            "checkBatch" -> handleCheckBatch(req, host, taskId)
            "checkControl" -> handleCheckControl(req)
            else -> throw IllegalArgumentException("Unknown source.debug mode: $mode")
        }

    fun cancelByTaskId(taskId: String) {
        activeCheckPauseStates.remove(taskId)?.value = true
        activeCheckJobs.remove(taskId)?.cancel(CancellationException("Batch check cancelled"))
    }

    private fun handleCheckControl(req: JsonObject): String {
        val sessionId = req.optStr("sessionId").orEmpty()
        val op = req.optStr("op").orEmpty()
        if (sessionId.isEmpty()) return """{"ok":false}"""
        val state = activeCheckPauseStates[sessionId]
        when (op) {
            "pause" -> state?.value = false
            "resume" -> state?.value = true
            "stop" -> {
                state?.value = true
                activeCheckJobs.remove(sessionId)?.cancel(CancellationException("Batch check stopped"))
            }
        }
        return """{"ok":true}"""
    }

    // ==================== 1. Single-Source Debug (1:1 Upstream Debug.kt) ====================

    private fun handleSingleDebug(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = parseBookSource(req.str("sourceJson"))
        val key = req.str("key").trim()
        val sourceUrl = source.bookSourceUrl
        val startTimeMs = System.currentTimeMillis()

        val sink = DebugSink { origin, state, msg, isHtml, showTime ->
            if (origin != null && origin != sourceUrl) return@DebugSink
            val formatted = if (isHtml) HtmlFormatter.format(msg) else msg
            val elapsedMs = (System.currentTimeMillis() - startTimeMs).coerceAtLeast(0L)
            host.onDomainEvent(
                "sourceDebug",
                OUT_GSON.toJson(
                    linkedMapOf<String, Any?>(
                        "state" to state,
                        "elapsedMs" to elapsedMs,
                        "showTime" to showTime,
                        "msg" to formatted
                    )
                )
            )
        }

        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId, activeSource = source, debugSink = sink
        ) {
            var ok = true
            try {
                LegadoEngine.runTrackedBlocking(taskId) {
                    runDebugPipeline(source, key)
                }
            } catch (e: CancellationException) {
                throw e
            } catch (t: Throwable) {
                ok = false
                Debug.log(sourceUrl, t.stackTraceStr, state = -1)
            }
            OUT_GSON.toJson(
                linkedMapOf(
                    "ok" to ok,
                    "elapsedMs" to (System.currentTimeMillis() - startTimeMs).coerceAtLeast(0L)
                )
            )
        }
    }

    private suspend fun runDebugPipeline(bookSource: BookSource, key: String) {
        val sourceUrl = bookSource.bookSourceUrl
        when {
            key.isAbsUrl() -> {
                val book = Book().apply {
                    origin = sourceUrl
                    bookUrl = key
                }
                Debug.log(sourceUrl, "⇒开始访问详情页:$key")
                infoDebug(bookSource, book)
            }

            key.contains("::") -> {
                val url = WebBookService.normalizeExploreUrl(key.substringAfter("::"))
                Debug.log(sourceUrl, "⇒开始访问发现页:$url")
                exploreDebug(bookSource, url)
            }

            key.startsWith("++") -> {
                val url = key.substring(2)
                val book = Book().apply {
                    origin = sourceUrl
                    tocUrl = url
                }
                Debug.log(sourceUrl, "⇒开始访目录页:$url")
                tocDebug(bookSource, book)
            }

            key.startsWith("--") -> {
                val url = key.substring(2)
                val book = Book().apply { origin = sourceUrl }
                val chapter = BookChapter().apply {
                    title = "调试"
                    this.url = url
                }
                Debug.log(sourceUrl, "⇒开始访正文页:$url")
                contentDebug(bookSource, book, chapter, null)
            }

            else -> {
                Debug.log(sourceUrl, "⇒开始搜索关键字:$key")
                searchDebug(bookSource, key)
            }
        }
    }

    private suspend fun exploreDebug(bookSource: BookSource, url: String) {
        val sourceUrl = bookSource.bookSourceUrl
        Debug.log(sourceUrl, "︾开始解析发现页")
        val exploreBooks = WebBook.exploreBookAwait(bookSource, url, 1)
        if (exploreBooks.isNotEmpty()) {
            Debug.log(sourceUrl, "︽发现页解析完成")
            Debug.log(sourceUrl, showTime = false)
            infoDebug(bookSource, exploreBooks[0].toBook())
        } else {
            Debug.log(sourceUrl, "︽未获取到书籍", state = -1)
        }
    }

    private suspend fun searchDebug(bookSource: BookSource, key: String) {
        val sourceUrl = bookSource.bookSourceUrl
        Debug.log(sourceUrl, "︾开始解析搜索页")
        val searchBooks = WebBook.searchBookAwait(bookSource, key, 1)
        if (searchBooks.isNotEmpty()) {
            Debug.log(sourceUrl, "︽搜索页解析完成")
            Debug.log(sourceUrl, showTime = false)
            infoDebug(bookSource, searchBooks[0].toBook())
        } else {
            Debug.log(sourceUrl, "︽未获取到书籍", state = -1)
        }
    }

    private suspend fun infoDebug(bookSource: BookSource, book: Book) {
        val sourceUrl = bookSource.bookSourceUrl
        if (book.tocUrl.isNotBlank()) {
            Debug.log(sourceUrl, "≡已获取目录链接,跳过详情页")
            Debug.log(sourceUrl, showTime = false)
            tocDebug(bookSource, book)
            return
        }
        Debug.log(sourceUrl, "︾开始解析详情页")
        WebBook.getBookInfoAwait(bookSource, book)
        Debug.log(sourceUrl, "︽详情页解析完成")
        Debug.log(sourceUrl, showTime = false)
        if (!book.isWebFile) {
            tocDebug(bookSource, book)
        } else {
            Debug.log(sourceUrl, "≡文件类书源跳过解析目录", state = 1000)
        }
    }

    private suspend fun tocDebug(bookSource: BookSource, book: Book) {
        val sourceUrl = bookSource.bookSourceUrl
        Debug.log(sourceUrl, "︾开始解析目录页")
        val chapters = WebBook.getChapterListAwait(bookSource, book).getOrThrow()
        Debug.log(sourceUrl, "︽目录页解析完成")
        Debug.log(sourceUrl, showTime = false)
        val toc = chapters.filter { !(it.isVolume && it.url.startsWith(it.title)) }
        if (toc.isEmpty()) {
            Debug.log(sourceUrl, "≡没有正文章节", state = 1000)
            return
        }
        val nextChapterUrl = toc.getOrNull(1)?.url ?: toc.first().url
        contentDebug(bookSource, book, toc.first(), nextChapterUrl)
    }

    private suspend fun contentDebug(
        bookSource: BookSource,
        book: Book,
        bookChapter: BookChapter,
        nextChapterUrl: String?
    ) {
        val sourceUrl = bookSource.bookSourceUrl
        Debug.log(sourceUrl, "︾开始解析正文页")
        WebBook.getContentAwait(
            bookSource = bookSource,
            book = book,
            bookChapter = bookChapter,
            nextChapterUrl = nextChapterUrl,
            needSave = false
        )
        Debug.log(sourceUrl, "︽正文页解析完成", state = 1000)
    }

    // ==================== 2. Single-Source Atomic Check (1:1 Upstream CheckSourceService.kt) ====================

    private data class CheckConfig(
        val keyword: String,
        val timeoutMs: Long,
        val wSourceComment: Boolean,
        val checkDomain: Boolean,
        val checkSearch: Boolean,
        val checkDiscovery: Boolean,
        val checkInfo: Boolean,
        val checkCategory: Boolean,
        val checkContent: Boolean
    )

    private fun handleCheckSource(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = parseBookSource(req.str("sourceJson"))
        val cfg = CheckConfig(
            keyword = req.optStr("keyword")?.takeIf { it.isNotBlank() } ?: "我的",
            timeoutMs = req.long("timeoutMs", 180_000L).coerceAtLeast(1_000L),
            wSourceComment = req.bool("wSourceComment", true),
            checkDomain = req.bool("checkDomain", false),
            checkSearch = req.bool("checkSearch", true),
            checkDiscovery = req.bool("checkDiscovery", true),
            checkInfo = req.bool("checkInfo", true),
            checkCategory = req.bool("checkCategory", true),
            checkContent = req.bool("checkContent", true)
        )
        val sourceUrl = source.bookSourceUrl
        val startTimeMs = System.currentTimeMillis()

        fun emitProgress(message: String) {
            val elapsedMs = (System.currentTimeMillis() - startTimeMs).coerceAtLeast(0L)
            host.onDomainEvent(
                "sourceCheck",
                OUT_GSON.toJson(
                    linkedMapOf<String, Any?>(
                        "sourceUrl" to sourceUrl,
                        "elapsedMs" to elapsedMs,
                        "message" to message
                    )
                )
            )
        }

        val sink = DebugSink { origin, state, msg, isHtml, _ ->
            if (state != 1 || (origin != null && origin != sourceUrl) || msg.length >= 30 || msg.isBlank()) return@DebugSink
            val clean = (if (isHtml) HtmlFormatter.format(msg) else msg)
                .replace(AppPattern.debugMessageSymbolRegex, "")
                .trim()
            if (clean.isNotEmpty()) emitProgress(clean)
        }

        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId, activeSource = source, debugSink = sink
        ) {
            emitProgress("开始校验")
            var valid = false
            var finalMessage = "校验成功"

            try {
                LegadoEngine.runTrackedBlocking(taskId) {
                    kotlin.runCatching {
                        withTimeout(cfg.timeoutMs) {
                            doCheckSource(source, cfg)
                        }
                    }.onSuccess {
                        valid = true
                        finalMessage = "校验成功"
                    }.onFailure { err ->
                        if (err is CancellationException && err !is TimeoutCancellationException) {
                            currentCoroutineContext().ensureActive()
                            throw err
                        }
                        when (err) {
                            is TimeoutCancellationException -> source.addGroup("校验超时")
                            is ScriptException, is WrappedException -> source.addGroup("js失效")
                            !is NoStackTraceException -> source.addGroup("网站失效")
                        }
                        if (cfg.wSourceComment) {
                            source.addErrorComment(err)
                        }
                        finalMessage = "校验失败:${err.localizedMessage ?: err.message ?: err.javaClass.simpleName}"
                    }
                }
            } catch (e: CancellationException) {
                throw e
            }

            val spendingTime = (System.currentTimeMillis() - startTimeMs).coerceAtLeast(0L)
            source.respondTime = if (valid) spendingTime else cfg.timeoutMs + spendingTime
            emitProgress(finalMessage)

            val invalidGroups = source.getInvalidGroupNames()
                .split(',')
                .map { it.trim() }
                .filter { it.isNotEmpty() }

            OUT_GSON.toJson(
                linkedMapOf<String, Any?>(
                    "valid" to valid,
                    "respondTime" to source.respondTime,
                    "bookSourceGroup" to source.bookSourceGroup,
                    "bookSourceComment" to source.bookSourceComment,
                    "invalidGroups" to invalidGroups,
                    "finalMessage" to finalMessage
                )
            )
        }
    }

    // ==================== 3. Batch Source Check (1:1 Upstream CheckSourceService.kt Flow) ====================

    private class CheckTargetRef(
        val url: String,
        private val preloaded: BookSource?
    ) {
        fun resolve(): BookSource? = preloaded ?: appDb.bookSourceDao.getBookSource(url)
    }

    private fun handleCheckBatch(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val sessionId = req.optStr("sessionId")?.takeIf { it.isNotBlank() }
            ?: taskId?.takeIf { it.isNotBlank() }
            ?: "check-${System.nanoTime()}"
        val cfg = CheckConfig(
            keyword = req.optStr("keyword")?.takeIf { it.isNotBlank() } ?: "我的",
            timeoutMs = req.long("timeoutMs", 180_000L).coerceAtLeast(1_000L),
            wSourceComment = req.bool("wSourceComment", true),
            checkDomain = req.bool("checkDomain", false),
            checkSearch = req.bool("checkSearch", true),
            checkDiscovery = req.bool("checkDiscovery", true),
            checkInfo = req.bool("checkInfo", true),
            checkCategory = req.bool("checkCategory", true),
            checkContent = req.bool("checkContent", true)
        )
        val threadCount = req.int("threadCount", 8).coerceIn(1, 16)

        val overlay = RequestEntityOverlay()
        val targets: List<CheckTargetRef> = run {
            val lazyUrls = req.get("sourceUrls")?.takeIf { !it.isJsonNull }?.let { el ->
                val arr = if (el.isJsonArray) el.asJsonArray
                else runCatching { JsonParser.parseString(el.asString).asJsonArray }.getOrNull()
                arr?.mapNotNull { it.takeIf { p -> !p.isJsonNull && p.isJsonPrimitive }?.asString?.trim()?.takeIf { s -> s.isNotEmpty() } }
            }
            if (lazyUrls != null) {
                lazyUrls.map { CheckTargetRef(url = it, preloaded = null) }
            } else {
                val explicit = req.get("sourcesJson")?.takeIf { !it.isJsonNull }?.let { el ->
                    val arr = if (el.isJsonArray) el.asJsonArray
                    else runCatching { JsonParser.parseString(el.asString).asJsonArray }.getOrNull()
                    arr?.mapNotNull { item -> runCatching { parseBookSource(item.toString()) }.getOrNull() }
                } ?: appDb.bookSourceDao.all
                for (src in explicit) {
                    if (src.bookSourceUrl.isNotEmpty()) overlay.bookSources[src.bookSourceUrl] = src
                }
                overlay.authoritativeBookSources = true
                explicit.map { CheckTargetRef(url = it.bookSourceUrl, preloaded = it) }
            }
        }

        val total = targets.size
        if (total == 0) {
            return OUT_GSON.toJson(linkedMapOf("sessionId" to sessionId, "totalCount" to 0, "completedCount" to 0))
        }

        val workingState = MutableStateFlow(true)
        activeCheckPauseStates[sessionId] = workingState
        if (!taskId.isNullOrBlank() && taskId != sessionId) {
            activeCheckPauseStates[taskId] = workingState
        }

        val completedCount = AtomicInteger(0)
        val pendingProgress = ConcurrentHashMap<String, String>()
        val pendingResults = ConcurrentLinkedQueue<Map<String, Any?>>()
        var activeEmitter: BatchFrameEmitter? = null

        val sink = DebugSink { origin, state, msg, isHtml, _ ->
            if (state != 1 || origin.isNullOrBlank() || msg.length >= 30 || msg.isBlank()) return@DebugSink
            val clean = (if (isHtml) HtmlFormatter.format(msg) else msg)
                .replace(AppPattern.debugMessageSymbolRegex, "")
                .trim()
            if (clean.isNotEmpty()) {
                pendingProgress[origin] = clean
                activeEmitter?.markDirty(immediate = false)
            }
        }

        val baseCtx = RequestContext(
            taskId = taskId ?: sessionId,
            isBatchMode = true,
            host = host,
            threadCount = threadCount,
            debugSink = sink,
            entityOverlay = overlay
        )

        return try {
            RequestContext.withContext(baseCtx) {
                LegadoEngine.runTrackedBlocking(taskId ?: sessionId) {
                    val rootJob = currentCoroutineContext()[Job]
                    if (rootJob != null) {
                        activeCheckJobs[sessionId] = rootJob
                        if (!taskId.isNullOrBlank() && taskId != sessionId) {
                            activeCheckJobs[taskId] = rootJob
                        }
                    }
                    coroutineScope {
                        val emitter = BatchFrameEmitter(
                            scope = this,
                            intervalMs = BATCH_EMIT_INTERVAL_MS,
                            onFlush = { isFinal ->
                                val progressSnap = LinkedHashMap<String, String>()
                                val iter = pendingProgress.entries.iterator()
                                while (iter.hasNext()) {
                                    val entry = iter.next()
                                    if (pendingProgress.remove(entry.key, entry.value)) {
                                        progressSnap[entry.key] = entry.value
                                    }
                                }
                                val resultSnap = ArrayList<Map<String, Any?>>()
                                while (true) {
                                    val item = pendingResults.poll() ?: break
                                    resultSnap.add(item)
                                }
                                if (!isFinal && progressSnap.isEmpty() && resultSnap.isEmpty()) return@BatchFrameEmitter
                                val frame = linkedMapOf<String, Any?>(
                                    "kind" to "batchFrame",
                                    "sessionId" to sessionId,
                                    "completedCount" to completedCount.get(),
                                    "totalCount" to total,
                                    "isFinal" to isFinal,
                                    "progress" to progressSnap,
                                    "results" to resultSnap
                                )
                                runCatching { host.onDomainEvent("sourceCheck", OUT_GSON.toJson(frame)) }
                            }
                        )
                        activeEmitter = emitter
                        var completedNormally = false
                        try {
                            withContext(checkBatchDispatcher) {
                                flow {
                                    for (ref in targets) {
                                        workingState.first { it }
                                        currentCoroutineContext().ensureActive()
                                        val src = ref.resolve()
                                        if (src == null) {
                                            val done = completedCount.incrementAndGet()
                                            pendingResults.add(
                                                linkedMapOf(
                                                    "sourceUrl" to ref.url,
                                                    "valid" to false,
                                                    "respondTime" to cfg.timeoutMs,
                                                    "bookSourceGroup" to null,
                                                    "bookSourceComment" to null,
                                                    "invalidGroups" to emptyList<String>(),
                                                    "finalMessage" to "校验失败:配置不存在"
                                                )
                                            )
                                            emitter.markDirty(immediate = done <= 3)
                                            continue
                                        }
                                        emit(src)
                                    }
                                }.onEachParallel(threadCount) { source ->
                                    val sourceUrl = source.bookSourceUrl
                                    val startTimeMs = System.currentTimeMillis()
                                    pendingProgress[sourceUrl] = "开始校验"
                                    emitter.markDirty(immediate = false)
                                    var valid = false
                                    var finalMessage = "校验成功"
                                    val curCtx = currentCoroutineContext()[RequestContext] ?: baseCtx
                                    val sourceCtx = curCtx.copy(sourceKey = source.getKey(), activeSource = source)
                                    withContext(sourceCtx) {
                                        kotlin.runCatching {
                                            withTimeout(cfg.timeoutMs) {
                                                doCheckSource(source, cfg)
                                            }
                                        }.onSuccess {
                                            valid = true
                                            finalMessage = "校验成功"
                                        }.onFailure { err ->
                                            if (err is CancellationException && err !is TimeoutCancellationException) {
                                                currentCoroutineContext().ensureActive()
                                                throw err
                                            }
                                            when (err) {
                                                is TimeoutCancellationException -> source.addGroup("校验超时")
                                                is ScriptException, is WrappedException -> source.addGroup("js失效")
                                                !is NoStackTraceException -> source.addGroup("网站失效")
                                            }
                                            if (cfg.wSourceComment) {
                                                source.addErrorComment(err)
                                            }
                                            finalMessage = "校验失败:${err.localizedMessage ?: err.message ?: err.javaClass.simpleName}"
                                        }
                                    }
                                    val spendingTime = (System.currentTimeMillis() - startTimeMs).coerceAtLeast(0L)
                                    source.respondTime = if (valid) spendingTime else cfg.timeoutMs + spendingTime
                                    val invalidGroups = source.getInvalidGroupNames()
                                        .split(',')
                                        .map { it.trim() }
                                        .filter { it.isNotEmpty() }
                                    val done = completedCount.incrementAndGet()
                                    pendingProgress.remove(sourceUrl)
                                    pendingResults.add(
                                        linkedMapOf(
                                            "sourceUrl" to sourceUrl,
                                            "valid" to valid,
                                            "respondTime" to source.respondTime,
                                            "bookSourceGroup" to source.bookSourceGroup,
                                            "bookSourceComment" to source.bookSourceComment,
                                            "invalidGroups" to invalidGroups,
                                            "finalMessage" to finalMessage
                                        )
                                    )
                                    emitter.markDirty(immediate = done <= 3)
                                }.collect()
                            }
                            completedNormally = true
                        } finally {
                            activeEmitter = null
                            emitter.closeAndFlushFinal(emitFinal = completedNormally)
                        }
                    }
                }
            }
            OUT_GSON.toJson(
                linkedMapOf(
                    "sessionId" to sessionId,
                    "totalCount" to total,
                    "completedCount" to completedCount.get()
                )
            )
        } finally {
            activeCheckPauseStates.remove(sessionId)
            activeCheckJobs.remove(sessionId)
            if (!taskId.isNullOrBlank()) {
                activeCheckPauseStates.remove(taskId)
                activeCheckJobs.remove(taskId)
            }
        }
    }

    private suspend fun isDomainReachable(domain: String): Boolean = kotlin.runCatching {
        withTimeout(2_000L) {
            val uri = URI(domain.substringBefore("#").trim())
            val host = uri.host?.takeIf { it.isNotBlank() } ?: return@withTimeout false
            val port = uri.port.takeIf { it > 0 }
                ?: if (uri.scheme.equals("https", ignoreCase = true)) 443 else 80
            Socket().use { socket ->
                com.leaflow.legado.spi.TaskCancellationRegistry.withImmediateCancelHook({
                    runCatching { socket.close() }
                }) {
                    socket.connect(InetSocketAddress(host, port), 1_600)
                    true
                }
            }
        }
    }.getOrDefault(false)

    private suspend fun doCheckSource(source: BookSource, cfg: CheckConfig) {
        source.removeInvalidGroups()
        if (cfg.wSourceComment) {
            source.removeErrorComment()
        }
        // 1. 域名可访问性校验
        if (cfg.checkDomain) {
            val domain = source.bookSourceUrl
            if (!domain.startsWith("http", ignoreCase = true)) {
                throw NoStackTraceException("源地址不是http链接")
            } else if (isDomainReachable(domain)) {
                source.removeGroup("域名失效")
            } else {
                source.addGroup("域名失效")
                throw NoStackTraceException("源地址不可访问")
            }
        }
        // 2. 搜索校验
        if (cfg.checkSearch) {
            val searchWord = source.getCheckKeyword(cfg.keyword)
            if (!source.searchUrl.isNullOrBlank()) {
                source.removeGroup("搜索链接规则为空")
                val searchBooks = WebBook.searchBookAwait(source, searchWord)
                if (searchBooks.isEmpty()) {
                    source.addGroup("搜索失效")
                } else {
                    source.removeGroup("搜索失效")
                    checkBook(searchBooks.first().toBook(), source, cfg, isSearchBook = true)
                }
            } else {
                source.addGroup("搜索链接规则为空")
            }
        }
        // 3. 发现校验
        if (cfg.checkDiscovery && !source.exploreUrl.isNullOrBlank()) {
            val url = source.exploreKinds().firstOrNull { !it.url.isNullOrBlank() }?.url
            if (url.isNullOrBlank()) {
                source.addGroup("发现规则为空")
            } else {
                source.removeGroup("发现规则为空")
                val exploreBooks = WebBook.exploreBookAwait(source, WebBookService.normalizeExploreUrl(url))
                if (exploreBooks.isEmpty()) {
                    source.addGroup("发现失效")
                } else {
                    source.removeGroup("发现失效")
                    checkBook(exploreBooks.first().toBook(), source, cfg, isSearchBook = false)
                }
            }
        }
        val finalCheckMessage = source.getInvalidGroupNames()
        if (finalCheckMessage.isNotBlank()) {
            throw NoStackTraceException(finalCheckMessage)
        }
    }

    private suspend fun checkBook(book: Book, source: BookSource, cfg: CheckConfig, isSearchBook: Boolean) {
        val bookType = if (isSearchBook) "搜索" else "发现"
        kotlin.runCatching {
            if (!cfg.checkInfo) return
            if (book.tocUrl.isBlank()) {
                WebBook.getBookInfoAwait(source, book)
            }
            if (!cfg.checkCategory || source.bookSourceType == BookSourceType.file) return
            val toc = WebBook.getChapterListAwait(source, book).getOrThrow().asSequence()
                .filter { !(it.isVolume && it.url.startsWith(it.title)) }
                .take(2)
                .toList()
            if (toc.isEmpty()) {
                throw TocEmptyException("目录为空")
            }
            val nextChapterUrl = toc.getOrNull(1)?.url ?: toc.first().url
            if (!cfg.checkContent) return
            WebBook.getContentAwait(
                bookSource = source,
                book = book,
                bookChapter = toc.first(),
                nextChapterUrl = nextChapterUrl,
                needSave = false
            )
        }.onFailure { err ->
            when (err) {
                is ContentEmptyException -> source.addGroup("${bookType}正文失效")
                is TocEmptyException -> source.addGroup("${bookType}目录失效")
                else -> throw err
            }
        }.onSuccess {
            source.removeGroup("${bookType}目录失效")
            source.removeGroup("${bookType}正文失效")
        }
    }
}
