@file:Suppress("unused", "UNUSED_PARAMETER")

package io.legado.app.model

import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.spi.RequestContext
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource

object Debug {
    @Volatile
    var callback: Any? = null
    @Volatile
    var debugSource: String? = null
    @Volatile
    var isChecking: Boolean = false

    fun log(msg: String?) {
        log(sourceUrl = null, msg = msg ?: "")
    }

    fun log(
        sourceUrl: String? = null,
        msg: String = "",
        print: Boolean = true,
        isHtml: Boolean = false,
        showTime: Boolean = true,
        state: Int = 1
    ) {
        val sink = RequestContext.current()?.debugSink
        if (sink != null) {
            if (print) sink.onLog(sourceUrl, state, msg, isHtml, showTime)
            return
        }
        if (!print || msg.isEmpty()) return
        if (!LegadoPlatformRegistry.debugRecordingEnabled && callback == null) return
        LegadoPlatformRegistry.activeHost().log(msg)
    }
}

object ReadBook {
    private var fallbackBook: Book? = null
    private var fallbackBookSource: BookSource? = null
    private var fallbackChapterIndex: Int = 0

    var book: Book?
        get() = RequestContext.current()?.activeBook ?: fallbackBook
        set(value) { fallbackBook = value }

    var bookSource: BookSource?
        get() = (RequestContext.current()?.activeSource as? BookSource) ?: fallbackBookSource
        set(value) { fallbackBookSource = value }

    var durChapterIndex: Int
        get() = RequestContext.current()?.activeChapter?.index ?: fallbackChapterIndex
        set(value) { fallbackChapterIndex = value }

    var durChapterPos: Int = 0
    var chapterSize: Int = 0
    fun curTextChapter(): Any? = null
    fun loadContent(resetPageOffset: Boolean = false) {}
    fun uploadProgress() {}
}

object AudioPlay {
    private var fallbackBook: Book? = null
    private var fallbackBookSource: BookSource? = null
    private var fallbackChapter: BookChapter? = null

    var book: Book?
        get() = RequestContext.current()?.activeBook ?: fallbackBook
        set(value) { fallbackBook = value }
    var bookSource: BookSource?
        get() = (RequestContext.current()?.activeSource as? BookSource) ?: fallbackBookSource
        set(value) { fallbackBookSource = value }
    var durChapter: BookChapter?
        get() = RequestContext.current()?.activeChapter ?: fallbackChapter
        set(value) { fallbackChapter = value }
    fun stop() {}
}

object VideoPlay {
    private var fallbackBook: Book? = null
    private var fallbackChapter: BookChapter? = null

    var book: Book?
        get() = RequestContext.current()?.activeBook ?: fallbackBook
        set(value) { fallbackBook = value }
    var chapter: BookChapter?
        get() = RequestContext.current()?.activeChapter ?: fallbackChapter
        set(value) { fallbackChapter = value }
}

object ReadAloud {
    fun upReadAloudClass() {
        LegadoPlatformRegistry.emitDomainEvent("readAloud", mapOf("op" to "clearTtsCache"))
    }
}

object ReadManga {
    var rateLimiter: io.legado.app.help.ConcurrentRateLimiter = io.legado.app.help.ConcurrentRateLimiter(null)
}
