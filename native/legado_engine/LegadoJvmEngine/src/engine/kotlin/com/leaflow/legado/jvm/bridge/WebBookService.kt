package com.leaflow.legado.jvm.bridge

import com.google.gson.JsonObject
import com.leaflow.legado.jvm.LegadoEngine
import com.leaflow.legado.jvm.LegadoPlatformPort
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.jvm.bridge.EngineCodec.OUT_GSON
import com.leaflow.legado.jvm.bridge.EngineCodec.bool
import com.leaflow.legado.jvm.bridge.EngineCodec.detachRhinoValue
import com.leaflow.legado.jvm.bridge.EngineCodec.evalRhinoSuspended
import com.leaflow.legado.jvm.bridge.EngineCodec.int
import com.leaflow.legado.jvm.bridge.EngineCodec.isJsNullOrUndefined
import com.leaflow.legado.jvm.bridge.EngineCodec.long
import com.leaflow.legado.jvm.bridge.EngineCodec.optStr
import com.leaflow.legado.jvm.bridge.EngineCodec.parseAnyBaseSource
import com.leaflow.legado.jvm.bridge.EngineCodec.parseAnyMap
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBook
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBookSource
import com.leaflow.legado.jvm.bridge.EngineCodec.parseChapter
import com.leaflow.legado.jvm.bridge.EngineCodec.parseStringMap
import com.leaflow.legado.jvm.bridge.EngineCodec.str
import com.leaflow.legado.jvm.bridge.EngineCodec.stringifyJsValue
import com.leaflow.legado.jvm.bridge.EngineCodec.unwrapJs
import com.script.rhino.runScriptWithContext
import io.legado.app.data.appDb
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.rule.ExploreKind
import io.legado.app.help.CacheManager
import io.legado.app.help.book.addType
import io.legado.app.help.book.removeAllBookType
import io.legado.app.help.http.CookieStore
import io.legado.app.help.source.clearAllExploreCaches
import io.legado.app.help.source.clearExploreKindsCache
import io.legado.app.help.source.exploreInfoMapList
import io.legado.app.help.source.exploreKinds
import io.legado.app.help.source.getBookType
import io.legado.app.model.analyzeRule.AnalyzeRule
import io.legado.app.model.analyzeRule.AnalyzeRule.Companion.setChapter
import io.legado.app.model.analyzeRule.AnalyzeRule.Companion.setCoroutineContext
import io.legado.app.model.analyzeRule.AnalyzeUrl
import io.legado.app.model.webBook.WebBook
import io.legado.app.ui.login.SourceLoginJsExtensions
import io.legado.app.utils.InfoMap
import io.legado.app.utils.isAbsUrl
import io.legado.app.utils.isTrue
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.withTimeout
import java.util.Locale

internal object WebBookService {

    fun handleSearch(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        when (req.optStr("mode")) {
            "session.start" -> return BatchSearchService.handleSessionStart(req, host, taskId)
            "session.nextPage" -> return BatchSearchService.handleSessionNextPage(req, host, taskId)
            "session.control" -> return BatchSearchService.handleSessionControl(req)
            "changeSource" -> return BatchSearchService.handleChangeSource(req, host, taskId)
            "changeCover" -> return BatchSearchService.handleChangeCover(req, host, taskId)
        }
        val source = parseBookSource(req.str("sourceJson"))
        val key = req.str("key")
        val page = req.int("page", 1)
        val maxResults = req.int("maxResults", 0)
        return LegadoPlatformRegistry.withHost(host, source.getKey(), taskId = taskId, activeSource = source) {
            val books = LegadoEngine.runTrackedBlocking(taskId) {
                WebBook.searchBookAwait(
                    bookSource = source,
                    key = key,
                    page = page,
                    shouldBreak = if (maxResults > 0) { size -> size >= maxResults } else null
                )
            }
            val limited = if (maxResults > 0 && books.size > maxResults) books.subList(0, maxResults) else books
            OUT_GSON.toJson(mapOf("books" to limited, "lastRawResponse" to LegadoPlatformRegistry.consumeLastRawResponse()))
        }
    }

    fun handleExplore(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        return when (req.optStr("mode") ?: "books") {
            "kinds" -> handleExploreKinds(req, host, taskId)
            "clearKindsCache" -> {
                val url = req.optStr("sourceUrl")
                val explicitExploreUrl = req.optStr("exploreUrl")
                if (url.isNullOrBlank()) {
                    clearAllExploreCaches()
                } else {
                    exploreInfoMapList.remove(url)
                    LegadoEngine.runTrackedBlocking(taskId) {
                        val existing = appDb.bookSourceDao.getBookSource(url)
                        existing?.clearExploreKindsCache()
                        if (!explicitExploreUrl.isNullOrBlank() && explicitExploreUrl != existing?.exploreUrl) {
                            BookSource(bookSourceUrl = url, exploreUrl = explicitExploreUrl).clearExploreKindsCache()
                        } else if (existing == null) {
                            BookSource(bookSourceUrl = url, exploreUrl = explicitExploreUrl).clearExploreKindsCache()
                        }
                    }
                }
                """{"ok":true}"""
            }
            "action" -> {
                val source = req.optStr("sourceJson")?.takeIf { it.isNotBlank() }?.let { parseBookSource(it) } ?: BookSource()
                LegadoPlatformRegistry.withHost(host, source.getKey(), taskId = taskId, activeSource = source) {
                    handleExploreAction(source, req, taskId)
                }
            }
            else -> {
                val source = parseBookSource(req.str("sourceJson"))
                val url = normalizeExploreUrl(req.str("url"))
                val page = req.int("page", 1)
                val maxResults = req.int("maxResults", 0)
                LegadoPlatformRegistry.withHost(host, source.getKey(), taskId = taskId, activeSource = source) {
                    ensureInfoMap(source.bookSourceUrl)
                    val books = LegadoEngine.runTrackedBlocking(taskId) {
                        WebBook.exploreBookAwait(bookSource = source, url = url, page = page)
                    }
                    val limited = if (maxResults > 0 && books.size > maxResults) books.subList(0, maxResults) else books
                    OUT_GSON.toJson(mapOf("books" to limited, "lastRawResponse" to LegadoPlatformRegistry.consumeLastRawResponse()))
                }
            }
        }
    }

    private fun handleExploreKinds(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = req.optStr("sourceJson")?.takeIf { it.isNotBlank() }?.let { parseBookSource(it) } ?: BookSource()
        return LegadoPlatformRegistry.withHost(host, source.getKey(), taskId = taskId, activeSource = source) {
            req.optStr("exploreUrl")?.takeIf { it.isNotBlank() }?.let { source.exploreUrl = it }
            val infoMap = ensureInfoMap(source.bookSourceUrl)
            val kinds = LegadoEngine.runTrackedBlocking(taskId) {
                if (req.bool("forceRefresh", false)) source.clearExploreKindsCache()
                source.exploreKinds()
            }
            var shouldSave = false
            if (infoMap.needSave) {
                infoMap.saveNow()
                shouldSave = true
            }
            val outcome = LinkedHashMap<String, Any?>()
            if (kinds.size == 1 && kinds[0].title.startsWith("ERROR:")) {
                outcome["kinds"] = emptyList<Any>()
                outcome["exception"] = kinds[0].title.removePrefix("ERROR:").trim()
            } else {
                outcome["kinds"] = kinds.map { exploreKindToDto(it) }
            }
            outcome["shouldSave"] = shouldSave
            outcome["infoMap"] = LinkedHashMap(infoMap.get())
            OUT_GSON.toJson(outcome)
        }
    }

    private fun ensureInfoMap(sourceUrl: String): InfoMap {
        if (sourceUrl.isBlank()) return InfoMap("")
        return exploreInfoMapList.computeIfAbsent(sourceUrl) { InfoMap(sourceUrl) }
    }

    private fun handleExploreAction(source: BookSource, req: JsonObject, taskId: String?): String {
        val infoMap = ensureInfoMap(source.bookSourceUrl)
        val beforeMap = LinkedHashMap(infoMap.get())
        val title = req.optStr("title")?.trim().orEmpty()
        val value = req.optStr("value")
        val script = req.optStr("script")?.trim().orEmpty()
        val rawUrl = req.optStr("url")?.trim().orEmpty()

        if (title.isNotEmpty() && value != null) {
            infoMap.put(title, value)
            infoMap.saveNow()
        }

        val out = LinkedHashMap<String, Any?>()
        try {
            if (rawUrl.isNotEmpty()) {
                val normalized = normalizeExploreUrl(rawUrl)
                LegadoEngine.runTrackedBlocking(taskId) {
                    val au = AnalyzeUrl(
                        mUrl = normalized,
                        page = 1,
                        baseUrl = source.bookSourceUrl,
                        source = source,
                        infoMap = infoMap.get(),
                        coroutineContext = kotlinx.coroutines.currentCoroutineContext()
                    )
                    if (au.url.startsWith("http://", true) || au.url.startsWith("https://", true)) {
                        au.getStrResponseAwait()
                    }
                }
            } else if (script.isNotEmpty()) {
                LegadoEngine.runTrackedBlocking(taskId) {
                    val unwrapped = unwrapJs(script)
                    try {
                        runScriptWithContext {
                            source.evalJS(unwrapped) { put("infoMap", infoMap); put("result", "") }
                        }
                    } catch (e: Throwable) {
                        if (e is CancellationException) throw e
                        val msg = e.message.orEmpty()
                        if (msg.contains("invalid return", true) || msg.contains("return statement", true) || msg.contains("返回的值无效")) {
                            runScriptWithContext {
                                source.evalJS("(function(){\n$unwrapped\n})()") { put("infoMap", infoMap); put("result", "") }
                            }
                        } else throw e
                    }
                }
            }
            if (infoMap.needSave || infoMap.get() != beforeMap) {
                infoMap.saveNow()
            }
            out["infoMap"] = LinkedHashMap(infoMap.get())
        } catch (e: CancellationException) {
            throw e
        } catch (t: Throwable) {
            out["infoMap"] = LinkedHashMap(infoMap.get())
            out["exception"] = t.message ?: t.toString()
        }
        return OUT_GSON.toJson(out)
    }

    internal fun normalizeExploreUrl(raw: String): String =
        raw.replace("{\\{", "{{").replace("}\\}", "}}")

    private fun exploreKindToDto(kind: ExploreKind): Map<String, Any?> {
        val dto = LinkedHashMap<String, Any?>()
        val normalizedUrl = kind.url?.let { normalizeExploreUrl(it) }
        dto["title"] = kind.title
        dto["url"] = normalizedUrl
        kind.viewName?.let { dto["viewName"] = it }
        dto["isActionUrl"] = isExploreActionUrl(normalizedUrl)
        kind.style?.let { dto["style"] = it }
        if (kind.type.isNotEmpty()) dto["type"] = kind.type
        kind.chars?.let { arr -> dto["chars"] = arr.filterNotNull() }
        kind.default?.let { dto["default"] = it }
        kind.action?.let { dto["action"] = it }
        return dto
    }

    private fun isExploreActionUrl(url: String?): Boolean {
        val u = url?.trim()?.lowercase(Locale.ROOT) ?: return false
        if (u.isEmpty()) return false
        if (u.startsWith("@js:") || u.startsWith("<js>")) return true
        return u.contains("java.startbrowser(") || u.contains("java.open(") || u.contains("java.refreshexplore(")
    }

    fun handleBookInfo(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = parseBookSource(req.str("sourceJson"))
        val book = parseBook(req.optStr("bookJson")) ?: Book()
        book.origin = source.bookSourceUrl
        book.originName = source.bookSourceName
        return LegadoPlatformRegistry.withHost(host, source.getKey(), taskId = taskId, activeSource = source, activeBook = book) {
            val updated = LegadoEngine.runTrackedBlocking(taskId) {
                WebBook.getBookInfoAwait(source, book, req.bool("canReName", true))
            }
            OUT_GSON.toJson(mapOf("book" to updated, "lastRawResponse" to LegadoPlatformRegistry.consumeLastRawResponse()))
        }
    }

    fun handleToc(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = parseBookSource(req.str("sourceJson"))
        val book = parseBook(req.optStr("bookJson")) ?: Book()
        book.origin = source.bookSourceUrl
        book.originName = source.bookSourceName
        if (book.tocUrl.isEmpty()) book.tocUrl = book.bookUrl
        source.ruleToc?.preUpdateJs?.let { raw ->
            val trimmed = raw.trim()
            if (trimmed.startsWith("@js:", true) || trimmed.startsWith("<js>", true)) {
                source.ruleToc?.preUpdateJs = unwrapJs(trimmed)
            }
        }
        return LegadoPlatformRegistry.withHost(host, source.getKey(), taskId = taskId, activeSource = source, activeBook = book) {
            val chapters = LegadoEngine.runTrackedBlocking(taskId) {
                WebBook.getChapterListAwait(
                    bookSource = source,
                    book = book,
                    runPerJs = req.bool("runPreUpdateJs", true),
                    isFromBookInfo = req.bool("isFromBookInfo", false)
                ).getOrThrow()
            }
            OUT_GSON.toJson(mapOf(
                "chapters" to chapters,
                "book" to book,
                "lastRawResponse" to LegadoPlatformRegistry.consumeLastRawResponse()
            ))
        }
    }

    /**
     * Single source of truth for chapter content: returns verbatim upstream `WebBook.getContentAwait`
     * text with raw `<img>` tags (ZERO `\u200B` rewriting, ZERO `ParagraphComment` extraction in JVM).
     */
    fun handleContent(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = parseBookSource(req.str("sourceJson"))
        val book = parseBook(req.optStr("bookJson")) ?: Book()
        book.origin = source.bookSourceUrl
        book.originName = source.bookSourceName
        book.removeAllBookType()
        book.addType(source.getBookType())
        val chapter = parseChapter(req.optStr("chapterJson")) ?: BookChapter()
        if (chapter.bookUrl.isEmpty()) chapter.bookUrl = book.bookUrl
        if (chapter.baseUrl.isEmpty()) chapter.baseUrl = book.tocUrl.ifEmpty { book.bookUrl }
        val nextChapterUrl = req.optStr("nextChapterUrl")
        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId,
            activeSource = source, activeBook = book, activeChapter = chapter
        ) {
            val rawContent = LegadoEngine.runTrackedBlocking(taskId) {
                WebBook.getContentAwait(
                    bookSource = source,
                    book = book,
                    bookChapter = chapter,
                    nextChapterUrl = nextChapterUrl,
                    needSave = false
                )
            }
            OUT_GSON.toJson(linkedMapOf(
                "content" to rawContent,
                "chapterTitle" to chapter.title,
                "readerAccessUrl" to chapter.getAbsoluteURL(),
                "book" to book,
                "chapter" to chapter,
                "lastRawResponse" to LegadoPlatformRegistry.consumeLastRawResponse()
            ))
        }
    }

    fun handleReviews(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = parseBookSource(req.str("sourceJson"))
        val reviewRule = source.ruleReview ?: return "[]"
        val reviewUrl = reviewRule.reviewUrl?.takeIf { it.isNotBlank() } ?: return "[]"
        val book = parseBook(req.optStr("bookJson")) ?: Book()
        val chapter = parseChapter(req.optStr("chapterJson"))
        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId,
            activeSource = source, activeBook = book, activeChapter = chapter
        ) {
            val resp = LegadoEngine.runTrackedBlocking(taskId) {
                val au = AnalyzeUrl(
                    mUrl = reviewUrl,
                    page = req.int("page", 1),
                    baseUrl = chapter?.getAbsoluteURL()?.takeIf { it.isNotBlank() } ?: book.bookUrl.ifEmpty { source.bookSourceUrl },
                    source = source,
                    ruleData = book,
                    chapter = chapter,
                    coroutineContext = kotlin.coroutines.coroutineContext
                )
                EngineCodec.executeWithLoginCheck(au, source.loginCheckJs) { au.getStrResponseAwait() }
            }
            val body = resp.body ?: return@withHost "[]"
            val out = LegadoEngine.runTrackedBlocking(taskId) {
                val analyzeRule = AnalyzeRule(book, source)
                    .setCoroutineContext(kotlin.coroutines.coroutineContext)
                    .setContent(body, resp.url)
                    .setChapter(chapter)
                val contents = analyzeRule.getStringList(reviewRule.contentRule) ?: emptyList()
                val avatars = analyzeRule.getStringList(reviewRule.avatarRule, isUrl = true) ?: emptyList()
                val postTimes = analyzeRule.getStringList(reviewRule.postTimeRule) ?: emptyList()
                contents.indices.mapNotNull { i ->
                    val c = contents[i].trim()
                    if (c.isEmpty()) null else mapOf(
                        "avatar" to (avatars.getOrNull(i) ?: ""),
                        "content" to c,
                        "postTime" to (postTimes.getOrNull(i) ?: "")
                    )
                }
            }
            OUT_GSON.toJson(out)
        }
    }

    fun handleAction(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String = when (val op = req.str("op")) {
        "payAction" -> handlePayAction(req, host, taskId)
        "callback" -> handleCallback(req, host, taskId)
        "evalScript" -> handleEvalScript(req, host, taskId)
        else -> throw IllegalArgumentException("Unknown book.action op: $op")
    }

    private fun handleCallback(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = parseBookSource(req.str("sourceJson"))
        val book = parseBook(req.optStr("bookJson"))
        val chapter = parseChapter(req.optStr("chapterJson"))
        val out = LinkedHashMap<String, Any?>()
        out["intercepted"] = false
        out["book"] = book
        out["chapter"] = chapter
        if (!source.eventListener) return OUT_GSON.toJson(out)
        val jsStr = source.getContentRule().callBackJs
        if (jsStr.isNullOrBlank()) return OUT_GSON.toJson(out)
        val timeoutMs = req.long("timeoutMs", 15_000L).coerceAtLeast(500L)
        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId,
            activeSource = source, activeBook = book, activeChapter = chapter
        ) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO + LegadoPlatformRegistry.coroutineContext())
            try {
                val loginJava = SourceLoginJsExtensions(scope, source, source.getBookType())
                val evalRes = LegadoEngine.runTrackedBlocking(taskId) {
                    withTimeout(timeoutMs) {
                        runScriptWithContext {
                            source.evalJS(unwrapJs(jsStr)) {
                                put("event", req.str("event"))
                                put("java", loginJava)
                                put("result", req.optStr("result"))
                                put("book", book)
                                put("chapter", chapter)
                            }
                        }
                    }
                }
                val str = if (isJsNullOrUndefined(evalRes)) "" else stringifyJsValue(evalRes)
                out["result"] = str
                out["intercepted"] = str.isTrue()
                out["book"] = book
                out["chapter"] = chapter
                OUT_GSON.toJson(out)
            } finally {
                scope.cancel()
            }
        }
    }

    /**
     * 1:1 upstream ReadBookActivity.payAction:
     * - Plain absolute URL -> return directly (or evaluate `{{...}}` via upstream AnalyzeRule)
     * - Otherwise -> evaluate JS with `SourceLoginJsExtensions` bound as `java`.
     */
    private fun handlePayAction(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = parseBookSource(req.str("sourceJson"))
        val book = parseBook(req.optStr("bookJson")) ?: Book()
        book.origin = source.bookSourceUrl
        book.originName = source.bookSourceName
        val chapter = parseChapter(req.optStr("chapterJson")) ?: BookChapter()
        if (chapter.bookUrl.isEmpty()) chapter.bookUrl = book.bookUrl
        if (chapter.baseUrl.isEmpty()) chapter.baseUrl = book.tocUrl.ifEmpty { book.bookUrl }
        val payAction = req.optStr("payAction")?.trim()?.ifEmpty { null }
            ?: source.getContentRule().payAction?.trim().orEmpty()
        if (payAction.isEmpty()) {
            return OUT_GSON.toJson(mapOf("ok" to false, "paid" to false, "url" to null))
        }
        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId,
            activeSource = source, activeBook = book, activeChapter = chapter
        ) {
            val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO + LegadoPlatformRegistry.coroutineContext())
            try {
                val loginJava = SourceLoginJsExtensions(scope, source, source.getBookType())
                val resultStr: String = LegadoEngine.runTrackedBlocking(taskId) {
                    if (payAction.isAbsUrl()) {
                        if (payAction.contains("{{")) {
                            AnalyzeRule(book, source)
                                .setCoroutineContext(kotlin.coroutines.coroutineContext)
                                .setContent("", chapter.url)
                                .setChapter(chapter)
                                .getString(payAction)
                                .trim()
                        } else {
                            payAction
                        }
                    } else {
                        val out = runScriptWithContext {
                            source.evalJS(unwrapJs(payAction)) {
                                put("java", loginJava)
                                put("book", book)
                                put("chapter", chapter)
                                put("title", chapter.title)
                                put("baseUrl", chapter.url)
                                put("result", null)
                                put("src", null)
                            }
                        }
                        if (isJsNullOrUndefined(out)) "" else stringifyJsValue(out).trim()
                    }
                }
                val isUrl = resultStr.isAbsUrl()
                val paid = !isUrl && resultStr.isTrue()
                if (paid) chapter.isPay = true
                OUT_GSON.toJson(mapOf(
                    "ok" to (paid || isUrl),
                    "paid" to paid,
                    "url" to if (isUrl) resultStr else null,
                    "result" to resultStr,
                    "book" to book,
                    "chapter" to chapter
                ))
            } finally {
                scope.cancel()
            }
        }
    }

    private fun handleEvalScript(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = parseAnyBaseSource(req)
        val book = parseBook(req.optStr("bookJson"))
        val chapter = parseChapter(req.optStr("chapterJson"))
        val extraBindings = parseAnyMap(req.optStr("extraBindingsJson"))
        val baseUrl = req.optStr("baseUrl")?.ifEmpty { null } ?: source.getKey()
        val key = req.optStr("key")
        val page = req.int("page", -1)
        val resultInput = req.optStr("resultInput") ?: ""
        val timeoutMs = req.long("timeoutMs", 15_000L)
        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId,
            activeSource = source, activeBook = book, activeChapter = chapter
        ) {
            val rule = AnalyzeRule(book, source).setBaseUrl(baseUrl).setChapter(chapter)
            val res = LegadoEngine.runTrackedBlocking(taskId) {
                evalRhinoSuspended(unwrapJs(req.str("script")), source.jsLib, timeoutMs, analyzeRule = rule) {
                    put("java", rule)
                    put("cookie", CookieStore)
                    put("cache", CacheManager)
                    put("source", source)
                    put("book", book)
                    put("chapter", chapter)
                    put("result", resultInput)
                    put("baseUrl", baseUrl)
                    if (key != null) put("key", key)
                    if (page >= 0) put("page", page)
                    extraBindings?.forEach { (k, v) -> put(k, v) }
                }
            }
            val isNull = isJsNullOrUndefined(res)
            val detached = detachRhinoValue(res)
            val mergedVars = LinkedHashMap<String, String>()
            book?.variableMap?.let { mergedVars.putAll(it) }
            chapter?.variableMap?.let { mergedVars.putAll(it) }
            val dto = LinkedHashMap<String, Any?>()
            dto["isNullOrUndefined"] = isNull
            dto["stringValue"] = if (isNull) null else stringifyJsValue(res)
            dto["jsonString"] = if (!isNull && (detached is Map<*, *> || detached is List<*>)) OUT_GSON.toJson(detached) else null
            dto["isBool"] = (res is Boolean)
            dto["boolValue"] = (res as? Boolean) ?: false
            dto["javaVars"] = mergedVars
            if (book != null) dto["bookJson"] = OUT_GSON.toJson(book)
            if (chapter != null) dto["chapterJson"] = OUT_GSON.toJson(chapter)
            OUT_GSON.toJson(dto)
        }
    }
}
