package com.leaflow.legado.jvm.bridge

import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.leaflow.legado.jvm.LegadoEngine
import com.leaflow.legado.jvm.LegadoPlatformPort
import com.leaflow.legado.jvm.bridge.EngineCodec.OUT_GSON
import com.leaflow.legado.jvm.bridge.EngineCodec.bool
import com.leaflow.legado.jvm.bridge.EngineCodec.int
import com.leaflow.legado.jvm.bridge.EngineCodec.long
import com.leaflow.legado.jvm.bridge.EngineCodec.optStr
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBookSource
import com.leaflow.legado.jvm.bridge.EngineCodec.str
import com.leaflow.legado.spi.BatchProgressSink
import com.leaflow.legado.spi.RequestContext
import com.leaflow.legado.spi.RequestEntityOverlay
import com.leaflow.legado.spi.TaskCancellationRegistry
import io.legado.app.constant.AppConst
import io.legado.app.data.appDb
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.BookSourcePart
import io.legado.app.data.entities.SearchBook
import io.legado.app.help.book.releaseHtmlData
import io.legado.app.model.webBook.SearchModel
import io.legado.app.model.webBook.WebBook
import io.legado.app.ui.book.search.SearchScope
import io.legado.app.utils.mapParallel
import io.legado.app.utils.mapParallelSafe
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ConcurrentLinkedQueue
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

/**
 * Multi-source concurrency coordinator:
 * - Full search: drives upstream `io.legado.app.model.webBook.SearchModel` with lazy `BookSourcePart`
 *   loading and single-writer 200ms incremental delta frames (`isDelta=true`, `upsertedItems` + `rankedKeys`).
 * - ChangeSource: runs upstream `FlowExtensions.mapParallel` on bounded `Dispatchers.IO.limitedParallelism`
 *   with lazy per-source loading and 200ms single-writer batch frames.
 * - ChangeCover: runs upstream `FlowExtensions.mapParallelSafe` on bounded `Dispatchers.IO.limitedParallelism`
 *   with lazy per-source loading and 200ms single-writer batch frames.
 */
internal object BatchSearchService {

    private const val EMIT_INTERVAL_MS = 200L
    private const val IDLE_SESSION_TTL_MS = 30_000L

    @OptIn(ExperimentalCoroutinesApi::class)
    private val batchDispatcher = Dispatchers.IO.limitedParallelism(AppConst.MAX_THREAD)

    private val searchIdCounter = AtomicLong(1L)
    private val sessions = ConcurrentHashMap<String, ManagedSearchSession>()

    private data class PageOutcome(
        val isEmpty: Boolean,
        val hasMore: Boolean,
        val cancelled: Boolean = false,
        val error: String? = null
    )

    private class ManagedSearchSession(
        val sessionId: String,
        val searchId: Long,
        val keyword: String,
        val scopeSpec: String,
        val threadCount: Int,
        val precision: Boolean,
        val totalSources: Int,
        val overlay: RequestEntityOverlay,
        initialHost: LegadoPlatformPort,
        initialTaskId: String?
    ) {
        val currentHost = AtomicReference<LegadoPlatformPort>(initialHost)
        val activeTaskId = AtomicReference<String?>(initialTaskId)
        val searchedCount = AtomicInteger(0)
        val failedCount = AtomicInteger(0)
        val currentPage = AtomicInteger(1)
        val isClosed = AtomicBoolean(false)
        @Volatile
        var lastActivityMs: Long = System.currentTimeMillis()
        @Volatile
        var latestBooks: List<SearchBook> = emptyList()
        @Volatile
        var lastHasMore: Boolean = false
        @Volatile
        var pageDeferred: CompletableDeferred<PageOutcome>? = null
        @Volatile
        var activeEmitter: BatchFrameEmitter? = null

        private val emitStateLock = Any()
        private val sentSignatures = HashMap<String, Int>()
        private val emittedFirstBooks = AtomicBoolean(false)

        val progressSink = BatchProgressSink { succeeded ->
            searchedCount.incrementAndGet()
            if (!succeeded) failedCount.incrementAndGet()
            lastActivityMs = System.currentTimeMillis()
            activeEmitter?.markDirty(immediate = false)
        }

        val baseContext: RequestContext = RequestContext(
            taskId = initialTaskId ?: sessionId,
            isBatchMode = true,
            host = object : LegadoPlatformPort {
                override fun webViewLoad(requestJson: String) = currentHost.get().webViewLoad(requestJson)
                override fun presentUiPrompt(kind: String, metaJson: String?, binaryData: ByteArray?) =
                    currentHost.get().presentUiPrompt(kind, metaJson, binaryData)
                override fun webCookies(op: String, payloadJson: String?) =
                    currentHost.get().webCookies(op, payloadJson)
                override fun platformQuery(op: String, payloadJson: String?) =
                    currentHost.get().platformQuery(op, payloadJson)
                override fun onDomainEvent(topic: String, payloadJson: String?) =
                    currentHost.get().onDomainEvent(topic, payloadJson)
            },
            threadCount = threadCount,
            precisionSearch = precision,
            batchProgressSink = progressSink,
            entityOverlay = overlay
        )

        val coroutineScope: CoroutineScope = CoroutineScope(SupervisorJob() + batchDispatcher + baseContext)

        val callback = object : SearchModel.CallBack {
            override fun getSearchScope(): SearchScope = SearchScope(scopeSpec)

            override fun onSearchStart() {
                lastActivityMs = System.currentTimeMillis()
                activeEmitter?.markDirty(immediate = true)
            }

            override fun onSearchSuccess(searchBooks: List<SearchBook>) {
                val snap = ArrayList(searchBooks)
                latestBooks = snap
                lastActivityMs = System.currentTimeMillis()
                lastHasMore = true
                val firstPaint = snap.isNotEmpty() && emittedFirstBooks.compareAndSet(false, true)
                activeEmitter?.markDirty(immediate = firstPaint)
            }

            override fun onSearchFinish(isEmpty: Boolean, hasMore: Boolean) {
                lastHasMore = hasMore
                lastActivityMs = System.currentTimeMillis()
                pageDeferred?.complete(PageOutcome(isEmpty = isEmpty, hasMore = hasMore))
            }

            override fun onSearchCancel(exception: Throwable?) {
                lastActivityMs = System.currentTimeMillis()
                pageDeferred?.complete(
                    PageOutcome(
                        isEmpty = latestBooks.isEmpty(),
                        hasMore = false,
                        cancelled = true,
                        error = exception?.localizedMessage ?: exception?.message
                    )
                )
            }
        }

        // Instantiate SearchModel with session-scoped AppConfig.threadCount
        val searchModel: SearchModel = RequestContext.withContext(baseContext) {
            SearchModel(coroutineScope, callback)
        }

        fun emitDeltaFrame(isFinal: Boolean) {
            if (isClosed.get()) return
            val booksSnapshot = latestBooks
            val rankedKeys = ArrayList<String>(booksSnapshot.size)
            val upserted = ArrayList<Map<String, Any?>>()

            synchronized(emitStateLock) {
                for (primary in booksSnapshot) {
                    val groupKey = "${primary.name.trim().lowercase()}\u0000${primary.author.trim().lowercase()}"
                    rankedKeys.add(groupKey)
                    val bucket = overlay.searchBooksByKey[groupKey]?.values?.toList().orEmpty()
                    val candidates = if (bucket.isNotEmpty()) bucket else listOf(primary)
                    val originCount = maxOf(primary.origins.size, candidates.size)
                    val sig = computeBookSignature(primary, candidates, originCount)
                    if (sentSignatures[groupKey] != sig) {
                        sentSignatures[groupKey] = sig
                        upserted.add(
                            linkedMapOf(
                                "key" to groupKey,
                                "primary" to primary,
                                // Avoid duplicating primary when there is only 1 candidate source
                                "sources" to if (candidates.size <= 1) emptyList<SearchBook>() else candidates,
                                "originCount" to originCount
                            )
                        )
                    }
                }
            }

            val payload = linkedMapOf<String, Any?>(
                "sessionId" to sessionId,
                "page" to currentPage.get(),
                "searchedCount" to searchedCount.get().coerceAtMost(totalSources),
                "totalCount" to totalSources,
                "failedCount" to failedCount.get(),
                "hasMore" to lastHasMore,
                "isFinal" to isFinal,
                "isDelta" to true,
                "rankedKeys" to rankedKeys,
                "upsertedItems" to upserted
            )
            runCatching {
                currentHost.get().onDomainEvent("bookSearch", OUT_GSON.toJson(payload))
            }
        }

        private fun computeBookSignature(
            primary: SearchBook,
            candidates: List<SearchBook>,
            originCount: Int
        ): Int {
            var h = primary.bookUrl.hashCode()
            h = 31 * h + primary.origin.hashCode()
            h = 31 * h + (primary.latestChapterTitle?.hashCode() ?: 0)
            h = 31 * h + (primary.coverUrl?.hashCode() ?: 0)
            h = 31 * h + originCount
            var candidateMix = 0
            for (c in candidates) {
                candidateMix = candidateMix xor (c.origin.hashCode() * 31 + c.bookUrl.hashCode())
            }
            return 31 * h + candidateMix
        }

        fun close() {
            if (!isClosed.compareAndSet(false, true)) return
            pageDeferred?.complete(PageOutcome(isEmpty = latestBooks.isEmpty(), hasMore = false, cancelled = true))
            runCatching { TaskCancellationRegistry.cancelTask(baseContext.taskId) }
            activeTaskId.get()?.let { tid ->
                if (tid != baseContext.taskId) {
                    runCatching { TaskCancellationRegistry.cancelTask(tid) }
                }
            }
            runCatching { searchModel.close() }
            runCatching { coroutineScope.cancel(CancellationException("Search session closed")) }
            synchronized(emitStateLock) { sentSignatures.clear() }
            overlay.clear()
        }
    }

    // ==================== 1. SearchModel Session APIs ====================

    fun handleSessionStart(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        pruneIdleSessions()
        val sessionId = req.optStr("sessionId")?.takeIf { it.isNotBlank() }
            ?: taskId?.takeIf { it.isNotBlank() }
            ?: "search-${searchIdCounter.incrementAndGet()}"
        sessions.remove(sessionId)?.close()

        val keyword = req.str("key").trim()
        val scopeSpec = req.optStr("scope").orEmpty()
        val threadCount = req.int("threadCount", 8).coerceIn(1, 16)
        val precision = req.bool("precision", false)

        val overlay = RequestEntityOverlay()
        val totalSources = populateSearchPartsOverlay(req, scopeSpec, overlay)
        if (keyword.isEmpty() || totalSources == 0) {
            return OUT_GSON.toJson(
                linkedMapOf(
                    "sessionId" to sessionId,
                    "totalCount" to totalSources,
                    "searchedCount" to 0,
                    "failedCount" to 0,
                    "isEmpty" to true,
                    "hasMore" to false
                )
            )
        }

        val session = ManagedSearchSession(
            sessionId = sessionId,
            searchId = searchIdCounter.incrementAndGet(),
            keyword = keyword,
            scopeSpec = scopeSpec,
            threadCount = threadCount,
            precision = precision,
            totalSources = totalSources,
            overlay = overlay,
            initialHost = host,
            initialTaskId = taskId ?: sessionId
        )
        sessions[sessionId] = session

        return runSearchPage(session, host, taskId ?: sessionId, isNextPage = false)
    }

    fun handleSessionNextPage(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val sessionId = req.str("sessionId")
        val session = sessions[sessionId]
            ?: return OUT_GSON.toJson(
                linkedMapOf(
                    "sessionId" to sessionId,
                    "isEmpty" to true,
                    "hasMore" to false,
                    "expired" to true
                )
            )
        return runSearchPage(session, host, taskId ?: sessionId, isNextPage = true)
    }

    fun handleSessionControl(req: JsonObject): String {
        val sessionId = req.optStr("sessionId").orEmpty()
        val op = req.optStr("op").orEmpty()
        if (sessionId.isEmpty()) return """{"ok":false}"""
        val session = sessions[sessionId]
        when (op) {
            "pause" -> session?.searchModel?.pause()
            "resume" -> session?.searchModel?.resume()
            "close" -> sessions.remove(sessionId)?.close()
        }
        return """{"ok":true}"""
    }

    private fun runSearchPage(
        session: ManagedSearchSession,
        host: LegadoPlatformPort,
        taskId: String,
        isNextPage: Boolean
    ): String {
        session.currentHost.set(host)
        session.activeTaskId.set(taskId)
        session.searchedCount.set(0)
        session.failedCount.set(0)
        if (isNextPage) {
            session.currentPage.incrementAndGet()
        }
        val deferred = CompletableDeferred<PageOutcome>()
        session.pageDeferred = deferred

        val outcome = try {
            RequestContext.withContext(session.baseContext.copy(taskId = taskId)) {
                LegadoEngine.runTrackedBlocking(taskId) {
                    coroutineScope {
                        val emitter = BatchFrameEmitter(
                            scope = this,
                            intervalMs = EMIT_INTERVAL_MS,
                            onFlush = { isFinal -> session.emitDeltaFrame(isFinal) }
                        )
                        session.activeEmitter = emitter
                        var shouldEmitFinal = false
                        try {
                            session.searchModel.search(session.searchId, session.keyword)
                            val pageOutcome = deferred.await()
                            shouldEmitFinal = !pageOutcome.cancelled
                            pageOutcome
                        } finally {
                            session.activeEmitter = null
                            emitter.closeAndFlushFinal(emitFinal = shouldEmitFinal)
                        }
                    }
                }
            }
        } catch (e: CancellationException) {
            sessions.remove(session.sessionId)?.close()
            throw e
        } catch (t: Throwable) {
            sessions.remove(session.sessionId)?.close()
            throw t
        }

        if (outcome.cancelled || !outcome.hasMore) {
            sessions.remove(session.sessionId)?.close()
        }

        return OUT_GSON.toJson(
            linkedMapOf(
                "sessionId" to session.sessionId,
                "page" to session.currentPage.get(),
                "totalCount" to session.totalSources,
                "searchedCount" to session.searchedCount.get().coerceAtMost(session.totalSources),
                "failedCount" to session.failedCount.get(),
                "isEmpty" to outcome.isEmpty,
                "hasMore" to outcome.hasMore,
                "error" to outcome.error
            )
        )
    }

    // ==================== 2. Bounded ChangeSource Concurrent Flow ====================

    fun handleChangeSource(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val bookName = req.str("name").trim()
        val bookAuthor = req.optStr("author").orEmpty().trim()
        val checkAuthor = req.bool("checkAuthor", true)
        val loadInfo = req.bool("loadInfo", false)
        val loadToc = req.bool("loadToc", false)
        val threadCount = req.int("threadCount", 8).coerceIn(1, 16)
        val timeoutMs = req.long("timeoutMs", 20_000L).coerceIn(3_000L, 60_000L)
        val scopeSpec = req.optStr("scope").orEmpty()

        val overlay = RequestEntityOverlay()
        val sourceRefs = resolveBatchSourceRefs(req, scopeSpec, overlay)
        val total = sourceRefs.size
        if (bookName.isEmpty() || total == 0) {
            return OUT_GSON.toJson(
                linkedMapOf("totalCount" to total, "searchedCount" to 0, "matchedCount" to 0)
            )
        }

        val targetNameLower = bookName.lowercase()
        val targetAuthorLower = normalizeAuthor(bookAuthor)
        val searchedCount = AtomicInteger(0)
        val matchedMap = ConcurrentHashMap<String, SearchBook>()
        val pendingEmit = ConcurrentLinkedQueue<SearchBook>()

        val ctx = RequestContext(
            taskId = taskId,
            isBatchMode = true,
            host = host,
            threadCount = threadCount,
            entityOverlay = overlay
        )
        return RequestContext.withContext(ctx) {
            LegadoEngine.runTrackedBlocking(taskId) {
                coroutineScope {
                    val emitter = BatchFrameEmitter(
                        scope = this,
                        intervalMs = EMIT_INTERVAL_MS,
                        onFlush = { isFinal ->
                            val batch = ArrayList<SearchBook>()
                            while (true) {
                                val next = pendingEmit.poll() ?: break
                                batch.add(next)
                            }
                            val payload = linkedMapOf<String, Any?>(
                                "searchedCount" to searchedCount.get().coerceAtMost(total),
                                "totalCount" to total,
                                "isFinal" to isFinal,
                                "books" to batch
                            )
                            runCatching { host.onDomainEvent("changeSource", OUT_GSON.toJson(payload)) }
                        }
                    )
                    emitter.markDirty(immediate = true)
                    var completedNormally = false
                    try {
                        withContext(batchDispatcher) {
                            flow {
                                for (ref in sourceRefs) {
                                    currentCoroutineContext().ensureActive()
                                    val source = ref.resolve()
                                    if (source == null) {
                                        searchedCount.incrementAndGet()
                                        emitter.markDirty(immediate = false)
                                        continue
                                    }
                                    if (!isSearchable(source)) {
                                        searchedCount.incrementAndGet()
                                        emitter.markDirty(immediate = false)
                                        continue
                                    }
                                    emit(source)
                                }
                            }.mapParallel(threadCount) { source ->
                            val found = try {
                                withTimeout(timeoutMs) {
                                    val raw = WebBook.searchBookAwait(
                                        bookSource = source,
                                        key = bookName,
                                        page = 1,
                                        filter = { fName, fAuthor, _ ->
                                            if (!fName.trim().equals(targetNameLower, ignoreCase = true)) {
                                                false
                                            } else if (!checkAuthor || targetAuthorLower.isEmpty()) {
                                                true
                                            } else {
                                                val norm = normalizeAuthor(fAuthor)
                                                norm.isEmpty() || norm == targetAuthorLower ||
                                                    norm.contains(targetAuthorLower) || targetAuthorLower.contains(norm)
                                            }
                                        }
                                    )
                                    raw.map { sb ->
                                        sb.releaseHtmlData()
                                        if (loadInfo || loadToc) {
                                            val b = sb.toBook()
                                            if (b.tocUrl.isEmpty()) {
                                                runCatching { WebBook.getBookInfoAwait(source, b) }
                                            }
                                            if (loadToc) {
                                                runCatching { WebBook.getChapterListAwait(source, b).getOrThrow() }
                                            }
                                            b.releaseHtmlData()
                                            b.toSearchBook()
                                        } else {
                                            sb
                                        }
                                    }
                                }
                            } catch (_: Throwable) {
                                currentCoroutineContext().ensureActive()
                                emptyList()
                            }
                            found
                        }.collect { list ->
                            searchedCount.incrementAndGet()
                            var addedNew = false
                            for (sb in list) {
                                val dedupKey = sb.primaryStr()
                                if (dedupKey.isNotEmpty() && matchedMap.putIfAbsent(dedupKey, sb) == null) {
                                    pendingEmit.add(sb)
                                    addedNew = true
                                }
                            }
                            emitter.markDirty(immediate = addedNew && matchedMap.size <= 3)
                        }
                    }
                    completedNormally = true
                } finally {
                    emitter.closeAndFlushFinal(emitFinal = completedNormally)
                }
                }
            }
            OUT_GSON.toJson(
                linkedMapOf(
                    "totalCount" to total,
                    "searchedCount" to searchedCount.get().coerceAtMost(total),
                    "matchedCount" to matchedMap.size
                )
            )
        }
    }

    // ==================== 3. Bounded ChangeCover Concurrent Flow ====================

    fun handleChangeCover(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val bookName = req.str("name").trim()
        val bookAuthor = req.optStr("author").orEmpty().trim()
        val threadCount = req.int("threadCount", 8).coerceIn(1, 16)
        val timeoutMs = req.long("timeoutMs", 20_000L).coerceIn(3_000L, 60_000L)

        val overlay = RequestEntityOverlay()
        val sourceRefs = resolveBatchSourceRefs(req, "", overlay, requireCoverRule = true)
        val total = sourceRefs.size
        if (bookName.isEmpty() || total == 0) {
            return OUT_GSON.toJson(
                linkedMapOf("totalCount" to total, "searchedCount" to 0, "coverCount" to 0)
            )
        }

        val targetAuthorLower = normalizeAuthor(bookAuthor)
        val searchedCount = AtomicInteger(0)
        val seenCovers = ConcurrentHashMap.newKeySet<String>()
        val pendingCovers = ConcurrentLinkedQueue<SearchBook>()
        var activeEmitter: BatchFrameEmitter? = null

        val progressSink = BatchProgressSink { _ ->
            searchedCount.incrementAndGet()
            activeEmitter?.markDirty(immediate = false)
        }
        val ctx = RequestContext(
            taskId = taskId,
            isBatchMode = true,
            host = host,
            threadCount = threadCount,
            batchProgressSink = progressSink,
            entityOverlay = overlay
        )
        return RequestContext.withContext(ctx) {
            LegadoEngine.runTrackedBlocking(taskId) {
                coroutineScope {
                    val emitter = BatchFrameEmitter(
                        scope = this,
                        intervalMs = EMIT_INTERVAL_MS,
                        onFlush = { isFinal ->
                            val batch = ArrayList<SearchBook>()
                            while (true) {
                                val next = pendingCovers.poll() ?: break
                                batch.add(next)
                            }
                            val payload = linkedMapOf<String, Any?>(
                                "searchedCount" to searchedCount.get().coerceAtMost(total),
                                "totalCount" to total,
                                "isFinal" to isFinal,
                                "books" to batch
                            )
                            runCatching { host.onDomainEvent("changeCover", OUT_GSON.toJson(payload)) }
                        }
                    )
                    activeEmitter = emitter
                    emitter.markDirty(immediate = true)
                    var completedNormally = false
                    try {
                        withContext(batchDispatcher) {
                            flow {
                                for (ref in sourceRefs) {
                                    currentCoroutineContext().ensureActive()
                                    val source = ref.resolve()
                                    if (source == null) {
                                        searchedCount.incrementAndGet()
                                        emitter.markDirty(immediate = false)
                                        continue
                                    }
                                    if (!isSearchable(source) || source.getSearchRule().coverUrl.isNullOrBlank()) {
                                        searchedCount.incrementAndGet()
                                        emitter.markDirty(immediate = false)
                                        continue
                                    }
                                    emit(source)
                                }
                            }.mapParallelSafe(threadCount) { source ->
                            withTimeout(timeoutMs) {
                                val first = WebBook.searchBookAwait(
                                    bookSource = source,
                                    key = bookName,
                                    page = 1,
                                    shouldBreak = { it > 0 }
                                ).firstOrNull()
                                first?.releaseHtmlData()
                                first
                            }
                        }.collect { sb ->
                            if (sb == null) return@collect
                            val cover = sb.coverUrl?.trim().orEmpty()
                            if (cover.isEmpty()) return@collect
                            if (!sb.name.trim().equals(bookName, ignoreCase = true)) return@collect
                            if (targetAuthorLower.isNotEmpty()) {
                                val norm = normalizeAuthor(sb.author)
                                if (norm.isNotEmpty() && norm != targetAuthorLower &&
                                    !norm.contains(targetAuthorLower) && !targetAuthorLower.contains(norm)
                                ) return@collect
                            }
                            if (seenCovers.add(cover)) {
                                pendingCovers.add(sb)
                                emitter.markDirty(immediate = seenCovers.size <= 3)
                            }
                        }
                    }
                    completedNormally = true
                } finally {
                    activeEmitter = null
                    emitter.closeAndFlushFinal(emitFinal = completedNormally)
                }
                }
            }
            OUT_GSON.toJson(
                linkedMapOf(
                    "totalCount" to total,
                    "searchedCount" to searchedCount.get().coerceAtMost(total),
                    "coverCount" to seenCovers.size
                )
            )
        }
    }

    // ==================== 4. Lifecycle & Cancellation ====================

    fun cancelByTaskId(taskId: String) {
        sessions.remove(taskId)?.close()
        val matching = sessions.values.filter { it.activeTaskId.get() == taskId }
        for (session in matching) {
            sessions.remove(session.sessionId)?.close()
        }
    }

    fun pruneIdleSessions() {
        val now = System.currentTimeMillis()
        for ((id, session) in sessions) {
            val active = session.pageDeferred?.isActive == true
            if (!active && (now - session.lastActivityMs) > IDLE_SESSION_TTL_MS) {
                sessions.remove(id)?.close()
            }
        }
    }

    fun closeIdleSessions() {
        for ((id, session) in sessions) {
            if (session.pageDeferred?.isActive != true) {
                sessions.remove(id)?.close()
            }
        }
    }

    // ==================== 5. Lazy Source Resolution Helpers ====================

    private class SourceRef(
        val url: String,
        private val preloaded: BookSource?
    ) {
        fun resolve(): BookSource? = preloaded ?: appDb.bookSourceDao.getBookSource(url)
    }

    private fun isSearchable(src: BookSource): Boolean =
        src.enabled && !src.searchUrl.isNullOrBlank() && src.searchUrl?.trim() != "#"

    private fun parseSourcePartsFromReq(req: JsonObject): List<BookSourcePart>? {
        val partsEl = req.get("sourceParts")?.takeIf { !it.isJsonNull }
        if (partsEl != null) {
            val arr = if (partsEl.isJsonArray) partsEl.asJsonArray
            else runCatching { JsonParser.parseString(partsEl.asString).asJsonArray }.getOrNull()
            if (arr != null) {
                val out = ArrayList<BookSourcePart>(arr.size())
                for ((idx, item) in arr.withIndex()) {
                    if (!item.isJsonObject) continue
                    val obj = item.asJsonObject
                    val url = obj.optStr("bookSourceUrl")?.trim().orEmpty()
                    if (url.isEmpty()) continue
                    out.add(
                        BookSourcePart(
                            bookSourceUrl = url,
                            bookSourceName = obj.optStr("bookSourceName") ?: url,
                            bookSourceGroup = obj.optStr("bookSourceGroup"),
                            customOrder = obj.int("customOrder", idx),
                            enabled = obj.bool("enabled", true)
                        )
                    )
                }
                return out
            }
        }
        val urlsEl = req.get("sourceUrls")?.takeIf { !it.isJsonNull } ?: return null
        val arr = if (urlsEl.isJsonArray) urlsEl.asJsonArray
        else runCatching { JsonParser.parseString(urlsEl.asString).asJsonArray }.getOrNull()
            ?: return null
        val out = ArrayList<BookSourcePart>(arr.size())
        for ((idx, item) in arr.withIndex()) {
            val url = item.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asString?.trim().orEmpty()
            if (url.isNotEmpty()) {
                out.add(BookSourcePart(bookSourceUrl = url, bookSourceName = url, customOrder = idx, enabled = true))
            }
        }
        return out
    }

    private fun populateSearchPartsOverlay(
        req: JsonObject,
        scopeSpec: String,
        overlay: RequestEntityOverlay
    ): Int {
        // 1. Preferred zero-bloat lazy path: lightweight sourceParts / sourceUrls (~25-50KB)
        val lazyParts = parseSourcePartsFromReq(req)
        if (lazyParts != null) {
            overlay.bookSourceParts.clear()
            overlay.bookSourceParts.addAll(lazyParts)
            overlay.authoritativeBookSources = true
            val scoped = RequestContext.withContext(RequestContext(entityOverlay = overlay)) {
                SearchScope(scopeSpec).getBookSourceParts()
            }
            overlay.bookSourceParts.clear()
            overlay.bookSourceParts.addAll(scoped)
            return scoped.size
        }

        // 2. Fallback for explicit sourcesJson (e.g. unit tests without Swift entity store)
        val explicitSources = req.get("sourcesJson")?.takeIf { !it.isJsonNull }?.let { el ->
            val arr = if (el.isJsonArray) el.asJsonArray
            else runCatching { JsonParser.parseString(el.asString).asJsonArray }.getOrNull()
            arr?.mapNotNull { item -> runCatching { parseBookSource(item.toString()) }.getOrNull() }
        }
        val rawSources = explicitSources ?: appDb.bookSourceDao.allEnabled
        val searchable = rawSources.filter(::isSearchable)
        overlay.bookSources.clear()
        overlay.bookSourceParts.clear()
        for (src in searchable) {
            if (src.bookSourceUrl.isNotEmpty()) {
                overlay.bookSources[src.bookSourceUrl] = src
                overlay.bookSourceParts.add(
                    BookSourcePart(
                        bookSourceUrl = src.bookSourceUrl,
                        bookSourceName = src.bookSourceName,
                        bookSourceGroup = src.bookSourceGroup,
                        customOrder = src.customOrder,
                        enabled = src.enabled
                    )
                )
            }
        }
        overlay.authoritativeBookSources = true
        if (scopeSpec.isBlank()) return overlay.bookSourceParts.size
        val scoped = RequestContext.withContext(RequestContext(entityOverlay = overlay)) {
            SearchScope(scopeSpec).getBookSourceParts()
        }
        overlay.bookSourceParts.clear()
        overlay.bookSourceParts.addAll(scoped)
        return scoped.size
    }

    private fun resolveBatchSourceRefs(
        req: JsonObject,
        scopeSpec: String,
        overlay: RequestEntityOverlay,
        requireCoverRule: Boolean = false
    ): List<SourceRef> {
        // 1. Preferred lazy sourceUrls / sourceParts path (~25KB)
        val lazyParts = parseSourcePartsFromReq(req)
        if (lazyParts != null) {
            overlay.bookSourceParts.clear()
            overlay.bookSourceParts.addAll(lazyParts)
            overlay.authoritativeBookSources = true
            val scoped = if (scopeSpec.isBlank()) {
                lazyParts.sortedBy { it.customOrder }
            } else {
                RequestContext.withContext(RequestContext(entityOverlay = overlay)) {
                    SearchScope(scopeSpec).getBookSourceParts()
                }
            }
            return scoped.map { SourceRef(url = it.bookSourceUrl, preloaded = null) }
        }

        // 2. Fallback for explicit sourcesJson / host store
        val explicitSources = req.get("sourcesJson")?.takeIf { !it.isJsonNull }?.let { el ->
            val arr = if (el.isJsonArray) el.asJsonArray
            else runCatching { JsonParser.parseString(el.asString).asJsonArray }.getOrNull()
            arr?.mapNotNull { item -> runCatching { parseBookSource(item.toString()) }.getOrNull() }
        }
        val rawSources = explicitSources ?: appDb.bookSourceDao.allEnabled
        val searchable = rawSources.filter { src ->
            isSearchable(src) && (!requireCoverRule || !src.getSearchRule().coverUrl.isNullOrBlank())
        }
        overlay.bookSources.clear()
        for (src in searchable) {
            if (src.bookSourceUrl.isNotEmpty()) overlay.bookSources[src.bookSourceUrl] = src
        }
        overlay.authoritativeBookSources = true
        val ordered = if (scopeSpec.isBlank()) {
            searchable.sortedBy { it.customOrder }
        } else {
            val scopedUrls = RequestContext.withContext(RequestContext(entityOverlay = overlay)) {
                SearchScope(scopeSpec).getBookSourceParts().map { it.bookSourceUrl }.toHashSet()
            }
            searchable.filter { it.bookSourceUrl in scopedUrls }.sortedBy { it.customOrder }
        }
        return ordered.map { SourceRef(url = it.bookSourceUrl, preloaded = it) }
    }

    private fun normalizeAuthor(raw: String): String {
        val trimmed = raw.trim().lowercase()
        if (trimmed.isEmpty()) return ""
        return trimmed
            .replace("作者：", "")
            .replace("作者:", "")
            .replace("著", "")
            .trim()
    }
}
