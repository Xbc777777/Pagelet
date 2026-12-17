package com.leaflow.legado.spi

import com.leaflow.legado.jvm.LegadoPlatformPort
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import io.legado.app.data.entities.BaseSource
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.BookSourcePart
import io.legado.app.data.entities.HttpTTS
import io.legado.app.data.entities.ReplaceRule
import io.legado.app.data.entities.SearchBook
import kotlinx.coroutines.ThreadContextElement
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.atomic.AtomicReference
import kotlin.coroutines.CoroutineContext

/**
 * Strictly request-scoped in-call entity overlay.
 *
 * Prevents any cross-request global shadow state (`ephemeral`/`deleted` dual-brain) while still
 * allowing intra-call mutations (e.g. `BookChapterDao.upWordCount`, `ReplaceRuleDao` auto-disable,
 * or script `Book.save()`) to remain visible across coroutine hops within the same request.
 */
class RequestEntityOverlay {
    val books = ConcurrentHashMap<String, Book>()
    val deletedBookUrls: MutableSet<String> = ConcurrentHashMap.newKeySet()

    val bookSources = ConcurrentHashMap<String, BookSource>()
    val bookSourceParts = CopyOnWriteArrayList<BookSourcePart>()
    val deletedSourceKeys: MutableSet<String> = ConcurrentHashMap.newKeySet()
    @Volatile
    var authoritativeBookSources: Boolean = false

    val chapters = ConcurrentHashMap<String, ConcurrentHashMap<String, BookChapter>>()
    val deletedChapterBooks: MutableSet<String> = ConcurrentHashMap.newKeySet()

    val replaceRules = ConcurrentHashMap<Long, ReplaceRule>()
    val deletedReplaceRuleIds: MutableSet<Long> = ConcurrentHashMap.newKeySet()

    val httpTts = ConcurrentHashMap<Long, HttpTTS>()
    val deletedHttpTtsIds: MutableSet<Long> = ConcurrentHashMap.newKeySet()

    val searchBooksByKey = ConcurrentHashMap<String, ConcurrentHashMap<String, SearchBook>>()

    fun clear() {
        books.clear()
        deletedBookUrls.clear()
        bookSources.clear()
        bookSourceParts.clear()
        deletedSourceKeys.clear()
        authoritativeBookSources = false
        chapters.clear()
        deletedChapterBooks.clear()
        replaceRules.clear()
        deletedReplaceRuleIds.clear()
        httpTts.clear()
        deletedHttpTtsIds.clear()
        searchBooksByKey.clear()
    }
}

/**
 * Request-scoped debug log sink replacing global mutable `Debug.callback` / `HashMap`.
 * Propagated across coroutine hops via [RequestContext] so concurrent debug/check calls stay isolated.
 */
fun interface DebugSink {
    fun onLog(sourceUrl: String?, state: Int, msg: String, isHtml: Boolean, showTime: Boolean)
}

/**
 * Request-scoped progress sink invoked by `FlowExtensions.mapParallelSafe` so verbatim upstream
 * `SearchModel.kt` can report exact completed/failed source counts without modifying upstream code.
 */
fun interface BatchProgressSink {
    fun onItemFinished(succeeded: Boolean)
}

/**
 * Call-scoped execution context propagated explicitly across Kotlin coroutines
 * and dispatcher threads via [ThreadContextElement].
 *
 * Replaces scattered ThreadLocals (including `lastRawResponse`) and holds the current call's
 * entities so the stateless engine resolves source/book/chapter/replaceRules in O(1) without
 * global DB mirrors.
 */
data class RequestContext(
    val taskId: String? = null,
    val subTaskId: String? = null,
    val isBatchMode: Boolean = false,
    val sourceKey: String? = null,
    val host: LegadoPlatformPort = LegadoPlatformRegistry.defaultHost,
    val activeSource: BaseSource? = null,
    val activeBook: Book? = null,
    val activeChapter: BookChapter? = null,
    val activeReplaceRules: List<ReplaceRule>? = null,
    val chineseConverterType: Int? = null,
    val adaptSpecialStyle: Boolean? = null,
    val threadCount: Int? = null,
    val precisionSearch: Boolean? = null,
    val debugSink: DebugSink? = null,
    val batchProgressSink: BatchProgressSink? = null,
    val lastRawResponse: AtomicReference<String?> = AtomicReference(null),
    val webviewResult: AtomicReference<Any?> = AtomicReference(null),
    val entityOverlay: RequestEntityOverlay = RequestEntityOverlay()
) : ThreadContextElement<RequestContext?> {

    val effectiveCancelTaskId: String?
        get() = subTaskId?.takeIf { it.isNotEmpty() } ?: taskId?.takeIf { it.isNotEmpty() }

    companion object Key : CoroutineContext.Key<RequestContext> {
        private val currentLocal = ThreadLocal<RequestContext?>()

        @JvmStatic
        fun current(): RequestContext? = currentLocal.get()

        @JvmStatic
        fun <T> withContext(ctx: RequestContext, block: () -> T): T {
            val prev = currentLocal.get()
            currentLocal.set(ctx)
            return try {
                block()
            } finally {
                if (prev != null) currentLocal.set(prev) else currentLocal.remove()
            }
        }
    }

    override val key: CoroutineContext.Key<*> get() = Key

    override fun updateThreadContext(context: CoroutineContext): RequestContext? {
        val prev = currentLocal.get()
        currentLocal.set(this)
        return prev
    }

    override fun restoreThreadContext(context: CoroutineContext, oldState: RequestContext?) {
        if (oldState != null) currentLocal.set(oldState) else currentLocal.remove()
    }
}
