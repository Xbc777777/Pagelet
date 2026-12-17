@file:Suppress("unused", "UNUSED_PARAMETER")

package io.legado.app.data

import com.google.gson.Gson
import com.google.gson.GsonBuilder
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.google.gson.reflect.TypeToken
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.spi.RequestContext
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.BookSourcePart
import io.legado.app.data.entities.Cache
import io.legado.app.data.entities.Cookie
import io.legado.app.data.entities.HttpTTS
import io.legado.app.data.entities.ReplaceRule
import io.legado.app.data.entities.SearchBook
import io.legado.app.help.CacheManager
import io.legado.app.constant.AppPattern
import io.legado.app.utils.splitNotBlank
import java.util.concurrent.ConcurrentHashMap

/**
 * 100% Diskless Stateless Engine Store (Clean Architecture v3).
 *
 * - Persistent state (Cookies + KV Cache / LoginInfo / SourceVariables):
 *   Delegated directly to the Swift host SQLite store (`LegadoStateStore.sqlite`) via
 *   `platformQuery("store.op", ...)`. ZERO JVM disk files (`cookies.json` / `kv_cache.json`).
 *   Headless JVM unit tests (whose mock hosts return `null` for `"store.op"`) automatically
 *   use a pure in-memory fallback with zero disk I/O.
 * - Domain entities (`Book`, `BookSource`, `BookChapter`, `ReplaceRule`, `HttpTTS`):
 *   Read from the current [RequestContext] first, then lazy read-only `platformQuery("entity.get")`.
 *   Any intra-call writes stay strictly inside `RequestContext.entityOverlay` (zero cross-request leakage).
 */
val appDb: EngineStore = EngineStore()

private val STORE_GSON: Gson = GsonBuilder().disableHtmlEscaping().create()
private val STRING_MAP_TYPE = object : TypeToken<Map<String, String>>() {}.type

interface HostEntityDecoder {
    fun decodeBookSource(json: String): BookSource?
    fun decodeBookSourceList(json: String): List<BookSource>
    fun decodeBook(json: String): Book?
    fun decodeBookList(json: String): List<Book>
    fun decodeChapter(json: String): BookChapter?
    fun decodeChapterList(json: String): List<BookChapter>
    fun decodeHttpTts(json: String): HttpTTS?
    fun decodeHttpTtsList(json: String): List<HttpTTS>
    fun decodeReplaceRules(json: String): List<ReplaceRule>
}

internal fun queryHostEntity(payload: Map<String, Any?>): String? = runCatching {
    LegadoPlatformRegistry.activeHost().platformQuery("entity.get", STORE_GSON.toJson(payload))
        ?.takeIf { it.isNotBlank() && it != "null" }
}.getOrNull()

internal fun queryHostStore(payload: Map<String, Any?>): JsonObject? {
    val raw = runCatching {
        LegadoPlatformRegistry.activeHost().platformQuery("store.op", STORE_GSON.toJson(payload))
    }.getOrNull() ?: return null
    if (raw.isBlank() || raw == "null") return null
    return runCatching { JsonParser.parseString(raw).asJsonObject }.getOrNull()
}

class EngineStore {
    @Volatile
    var entityDecoder: HostEntityDecoder? = null

    val cookieDao: CookieDao = CookieDao()
    val cacheDao: CacheDao = CacheDao()
    val replaceRuleDao: ReplaceRuleDao = ReplaceRuleDao(this)
    val bookDao: BookDao = BookDao(this)
    val bookSourceDao: BookSourceDao = BookSourceDao(this)
    val bookChapterDao: BookChapterDao = BookChapterDao(this)
    val httpTTSDao: HttpTTSDao = HttpTTSDao(this)
    val searchBookDao: SearchBookDao = SearchBookDao()

    fun resetMemoryFallbacks() {
        cookieDao.clearMemoryFallback()
        cacheDao.clearMemoryFallback()
        CacheManager.deleteMemoryBySuffix("_cookie")
        CacheManager.deleteMemoryBySuffix("_session_cookie")
    }
}

class CookieDao {
    private val memoryFallback = ConcurrentHashMap<String, String>()

    internal fun clearMemoryFallback() {
        memoryFallback.clear()
    }

    fun exportAllMap(): Map<String, String> {
        val resp = queryHostStore(mapOf("op" to "cookie.all"))
        if (resp != null) {
            val itemsEl = resp.get("items")
            if (itemsEl != null && itemsEl.isJsonObject) {
                return runCatching {
                    STORE_GSON.fromJson<Map<String, String>>(itemsEl, STRING_MAP_TYPE) ?: emptyMap()
                }.getOrDefault(emptyMap())
            }
            return emptyMap()
        }
        return LinkedHashMap(memoryFallback)
    }

    fun importAllMap(map: Map<String, String>) {
        val clean = LinkedHashMap<String, String>()
        map.forEach { (k, v) -> if (k.isNotEmpty() && v.isNotEmpty()) clean[k] = v }
        if (queryHostStore(mapOf("op" to "cookie.importAll", "items" to clean)) == null) {
            memoryFallback.clear()
            memoryFallback.putAll(clean)
        }
    }

    fun get(url: String): Cookie? {
        if (url.isEmpty()) return null
        val resp = queryHostStore(mapOf("op" to "cookie.get", "domain" to url))
        if (resp != null) {
            if (resp.get("found")?.asBoolean != true) return null
            val v = resp.get("value")?.takeIf { !it.isJsonNull }?.asString
            return if (!v.isNullOrEmpty()) Cookie(url, v) else null
        }
        val c = memoryFallback[url] ?: return null
        return if (c.isNotEmpty()) Cookie(url, c) else null
    }

    fun getOkHttpCookies(): List<Cookie> =
        exportAllMap().entries.mapNotNull { (k, v) ->
            if (k.contains('|') && v.isNotEmpty()) Cookie(k, v) else null
        }

    fun insert(vararg cookies: Cookie) {
        if (cookies.isEmpty()) return
        for (c in cookies) {
            if (c.url.isEmpty()) continue
            val op = if (c.cookie.isEmpty()) {
                mapOf("op" to "cookie.delete", "domain" to c.url)
            } else {
                mapOf("op" to "cookie.set", "domain" to c.url, "value" to c.cookie)
            }
            if (queryHostStore(op) == null) {
                if (c.cookie.isEmpty()) memoryFallback.remove(c.url) else memoryFallback[c.url] = c.cookie
            }
        }
    }

    fun delete(url: String) {
        if (url.isEmpty()) return
        if (queryHostStore(mapOf("op" to "cookie.delete", "domain" to url)) == null) {
            memoryFallback.remove(url)
        }
        LegadoPlatformRegistry.activeHost().webCookies("clear", url)
    }

    fun deleteOkHttp() {
        if (queryHostStore(mapOf("op" to "cookie.deleteOkHttp")) == null) {
            memoryFallback.keys.removeIf { it.contains('|') }
        }
    }

    fun clearAll() {
        if (queryHostStore(mapOf("op" to "cookie.clearAll")) == null) {
            memoryFallback.clear()
        }
        CacheManager.deleteMemoryBySuffix("_cookie")
        CacheManager.deleteMemoryBySuffix("_session_cookie")
        LegadoPlatformRegistry.activeHost().webCookies("clearAll", null)
    }
}

class CacheDao {
    private val memoryFallback = ConcurrentHashMap<String, Cache>()

    internal fun clearMemoryFallback() {
        memoryFallback.clear()
    }

    fun get(key: String, now: Long): String? {
        if (key.isEmpty()) return null
        val resp = queryHostStore(mapOf("op" to "kv.get", "key" to key, "now" to now))
        if (resp != null) {
            if (resp.get("found")?.asBoolean != true) return null
            return resp.get("value")?.takeIf { !it.isJsonNull }?.asString
        }
        val c = memoryFallback[key] ?: return null
        if (c.deadline != 0L && c.deadline <= now) {
            memoryFallback.remove(key)
            return null
        }
        return c.value
    }

    fun get(key: String): Cache? {
        if (key.isEmpty()) return null
        val now = System.currentTimeMillis()
        val resp = queryHostStore(mapOf("op" to "kv.get", "key" to key, "now" to now))
        if (resp != null) {
            if (resp.get("found")?.asBoolean != true) return null
            val v = resp.get("value")?.takeIf { !it.isJsonNull }?.asString
            val deadline = resp.get("deadline")?.takeIf { !it.isJsonNull }?.asLong ?: 0L
            return Cache(key, v, deadline)
        }
        val c = memoryFallback[key] ?: return null
        if (c.deadline != 0L && c.deadline <= now) {
            memoryFallback.remove(key)
            return null
        }
        return c
    }

    fun insert(vararg caches: Cache) {
        if (caches.isEmpty()) return
        for (c in caches) {
            if (c.key.isEmpty()) continue
            val value = c.value
            val op = if (value == null) {
                mapOf("op" to "kv.delete", "key" to c.key)
            } else {
                mapOf("op" to "kv.set", "key" to c.key, "value" to value, "deadline" to c.deadline)
            }
            if (queryHostStore(op) == null) {
                if (value == null) memoryFallback.remove(c.key) else memoryFallback[c.key] = c
            }
        }
    }

    fun delete(key: String) {
        if (key.isEmpty()) return
        if (queryHostStore(mapOf("op" to "kv.delete", "key" to key)) == null) {
            memoryFallback.remove(key)
        }
    }

    fun deleteByPrefix(prefix: String) {
        if (queryHostStore(mapOf("op" to "kv.deletePrefix", "prefix" to prefix)) == null) {
            if (prefix.isEmpty()) memoryFallback.clear() else memoryFallback.keys.removeIf { it.startsWith(prefix) }
        }
    }

    fun clearDeadline(now: Long) {
        if (queryHostStore(mapOf("op" to "kv.clearExpired", "now" to now)) == null) {
            memoryFallback.entries.removeIf { it.value.deadline != 0L && it.value.deadline <= now }
        }
    }

    fun deleteSourceVariables(key: String) {
        if (key.isEmpty()) return
        if (queryHostStore(mapOf("op" to "kv.clearSourceVariables", "sourceKey" to key)) == null) {
            memoryFallback.keys.removeIf { it.startsWith("v_${key}_") }
            memoryFallback.remove("sourceVariable_$key")
            memoryFallback.remove("loginInfo_$key")
            memoryFallback.remove("loginHeader_$key")
            memoryFallback.remove("userInfo_$key")
        }
    }
}

class ReplaceRuleDao(private val db: EngineStore) {
    companion object {
        fun matchesScope(rule: ReplaceRule, name: String, origin: String): Boolean {
            val scope = rule.scope?.trim().orEmpty()
            if (scope.isNotEmpty()) {
                val matchName = name.isNotEmpty() && scope.contains(name, ignoreCase = true)
                val matchOrigin = origin.isNotEmpty() && scope.contains(origin, ignoreCase = true)
                if (!matchName && !matchOrigin) return false
            }
            val exclude = rule.excludeScope?.trim().orEmpty()
            if (exclude.isNotEmpty()) {
                if (name.isNotEmpty() && exclude.contains(name, ignoreCase = true)) return false
                if (origin.isNotEmpty() && exclude.contains(origin, ignoreCase = true)) return false
            }
            return true
        }
    }

    private fun currentRules(): List<ReplaceRule> {
        val ctx = RequestContext.current()
        val overlay = ctx?.entityOverlay
        val deleted = overlay?.deletedReplaceRuleIds ?: emptySet()
        val base = ctx?.activeReplaceRules ?: run {
            val raw = queryHostEntity(mapOf("kind" to "replaceRules"))
            if (raw != null) db.entityDecoder?.decodeReplaceRules(raw).orEmpty() else emptyList()
        }
        val byKey = LinkedHashMap<Long, ReplaceRule>()
        base.forEachIndexed { idx, r ->
            if (r.id == 0L || r.id !in deleted) {
                val key = if (r.id != 0L) r.id else -(idx + 1L)
                byKey[key] = r
            }
        }
        overlay?.replaceRules?.forEach { (id, r) ->
            if (id !in deleted) byKey[id] = r
        }
        return byKey.values.sortedBy { it.order }
    }

    val all: List<ReplaceRule> get() = currentRules()

    fun getById(id: Long): ReplaceRule? {
        val overlay = RequestContext.current()?.entityOverlay
        if (overlay != null && id in overlay.deletedReplaceRuleIds) return null
        return overlay?.replaceRules?.get(id) ?: currentRules().firstOrNull { it.id == id }
    }

    fun insert(vararg items: ReplaceRule) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        items.forEach {
            overlay.deletedReplaceRuleIds.remove(it.id)
            overlay.replaceRules[it.id] = it
        }
    }

    fun update(vararg items: ReplaceRule) = insert(*items)

    fun delete(vararg items: ReplaceRule) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        items.forEach {
            overlay.replaceRules.remove(it.id)
            overlay.deletedReplaceRuleIds.add(it.id)
        }
    }

    fun findEnabledByTitleScope(name: String, origin: String): List<ReplaceRule> =
        all.filter { it.isEnabled && it.scopeTitle && matchesScope(it, name, origin) }

    fun findEnabledByContentScope(name: String, origin: String): List<ReplaceRule> =
        all.filter { it.isEnabled && it.scopeContent && matchesScope(it, name, origin) }

    fun allEnabled(): List<ReplaceRule> = all.filter { it.isEnabled }
}

class BookDao(private val db: EngineStore) {
    private fun hostBooks(): List<Book> {
        val raw = queryHostEntity(mapOf("kind" to "books")) ?: return emptyList()
        return db.entityDecoder?.decodeBookList(raw).orEmpty()
    }

    val all: List<Book>
        get() {
            val ctx = RequestContext.current()
            val overlay = ctx?.entityOverlay
            val deleted = overlay?.deletedBookUrls ?: emptySet()
            val map = LinkedHashMap<String, Book>()
            hostBooks().forEach { if (it.bookUrl.isNotEmpty() && it.bookUrl !in deleted) map[it.bookUrl] = it }
            overlay?.books?.forEach { (k, v) -> if (k !in deleted) map[k] = v }
            ctx?.activeBook?.takeIf { it.bookUrl.isNotEmpty() && it.bookUrl !in deleted }?.let { map[it.bookUrl] = it }
            return map.values.sortedWith(compareBy<Book> { it.order }.thenByDescending { it.durChapterTime })
        }

    val minOrder: Int get() = all.minOfOrNull { it.order } ?: 0

    fun getBook(bookUrl: String): Book? {
        if (bookUrl.isEmpty()) return null
        val ctx = RequestContext.current()
        val overlay = ctx?.entityOverlay
        if (overlay != null && bookUrl in overlay.deletedBookUrls) return null
        ctx?.activeBook?.takeIf { it.bookUrl == bookUrl }?.let { return it }
        overlay?.books?.get(bookUrl)?.let { return it }
        val raw = queryHostEntity(mapOf("kind" to "book", "bookUrl" to bookUrl)) ?: return null
        return db.entityDecoder?.decodeBook(raw)
    }

    fun getBook(name: String, author: String): Book? {
        val ctx = RequestContext.current()
        val overlay = ctx?.entityOverlay
        val deleted = overlay?.deletedBookUrls ?: emptySet()
        ctx?.activeBook?.takeIf { it.name == name && it.author == author && it.bookUrl !in deleted }?.let { return it }
        overlay?.books?.values?.firstOrNull { it.name == name && it.author == author && it.bookUrl !in deleted }?.let { return it }
        val raw = queryHostEntity(mapOf("kind" to "bookByNameAuthor", "name" to name, "author" to author)) ?: return null
        return db.entityDecoder?.decodeBook(raw)?.takeIf { it.bookUrl !in deleted }
    }

    fun has(bookUrl: String): Boolean = getBook(bookUrl) != null
    fun has(name: String, author: String): Boolean = getBook(name, author) != null
    fun hasFile(fileName: String): Boolean = all.any { it.originName == fileName }

    fun insert(vararg items: Book) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        items.forEach {
            if (it.bookUrl.isNotEmpty()) {
                overlay.deletedBookUrls.remove(it.bookUrl)
                overlay.books[it.bookUrl] = it
            }
        }
    }

    fun update(vararg items: Book) = insert(*items)

    fun delete(vararg items: Book) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        items.forEach {
            if (it.bookUrl.isNotEmpty()) {
                overlay.books.remove(it.bookUrl)
                overlay.deletedBookUrls.add(it.bookUrl)
                db.bookChapterDao.delByBook(it.bookUrl)
            }
        }
    }

    fun getBookByOrigin(origin: String): List<Book> = all.filter { it.origin == origin }

    fun getBookByOrigin(name: String, origin: String): Book? {
        val ctx = RequestContext.current()
        val overlay = ctx?.entityOverlay
        val deleted = overlay?.deletedBookUrls ?: emptySet()
        ctx?.activeBook?.takeIf { it.name == name && it.origin == origin && it.bookUrl !in deleted }?.let { return it }
        overlay?.books?.values?.firstOrNull { it.name == name && it.origin == origin && it.bookUrl !in deleted }?.let { return it }
        val raw = queryHostEntity(mapOf("kind" to "bookByOrigin", "name" to name, "origin" to origin)) ?: return null
        return db.entityDecoder?.decodeBook(raw)?.takeIf { it.bookUrl !in deleted }
    }
}

class BookSourceDao(private val db: EngineStore) {
    val all: List<BookSource>
        get() {
            val ctx = RequestContext.current()
            val overlay = ctx?.entityOverlay
            val deleted = overlay?.deletedSourceKeys ?: emptySet()
            val map = LinkedHashMap<String, BookSource>()
            if (overlay?.authoritativeBookSources != true) {
                queryHostEntity(mapOf("kind" to "bookSources"))?.let { raw ->
                    db.entityDecoder?.decodeBookSourceList(raw)?.forEach {
                        if (it.bookSourceUrl.isNotEmpty() && it.bookSourceUrl !in deleted) map[it.bookSourceUrl] = it
                    }
                }
            }
            overlay?.bookSources?.forEach { (k, v) -> if (k !in deleted) map[k] = v }
            (ctx?.activeSource as? BookSource)
                ?.takeIf { it.bookSourceUrl.isNotEmpty() && it.bookSourceUrl !in deleted }
                ?.let { map[it.bookSourceUrl] = it }
            return map.values.sortedBy { it.customOrder }
        }

    val allEnabled: List<BookSource> get() = all.filter { it.enabled }

    val allEnabledPart: List<BookSourcePart>
        get() {
            val ctx = RequestContext.current()
            val overlay = ctx?.entityOverlay
            if (overlay != null && overlay.bookSourceParts.isNotEmpty()) {
                val deleted = overlay.deletedSourceKeys
                return overlay.bookSourceParts
                    .filter { it.enabled && it.bookSourceUrl.isNotEmpty() && it.bookSourceUrl !in deleted }
                    .sortedBy { it.customOrder }
            }
            return allEnabled.map { it.toBookSourcePart() }
        }

    fun getBookSourcePart(key: String): BookSourcePart? {
        if (key.isEmpty()) return null
        val overlay = RequestContext.current()?.entityOverlay
        if (overlay != null) {
            if (key in overlay.deletedSourceKeys) return null
            overlay.bookSourceParts.firstOrNull { it.bookSourceUrl == key }?.let { return it }
        }
        return getBookSource(key)?.toBookSourcePart()
    }

    fun getEnabledPartByGroup(group: String): List<BookSourcePart> {
        val target = group.trim()
        if (target.isEmpty()) return allEnabledPart
        val overlay = RequestContext.current()?.entityOverlay
        if (overlay != null && overlay.bookSourceParts.isNotEmpty()) {
            val deleted = overlay.deletedSourceKeys
            return overlay.bookSourceParts.filter { part ->
                if (!part.enabled || part.bookSourceUrl.isEmpty() || part.bookSourceUrl in deleted) return@filter false
                val rawGroup = part.bookSourceGroup?.trim().orEmpty()
                if (target == "未分组") {
                    rawGroup.isEmpty()
                } else {
                    rawGroup.splitNotBlank(AppPattern.splitGroupRegex).any { it == target }
                }
            }.sortedBy { it.customOrder }
        }
        return allEnabled.filter { src ->
            val rawGroup = src.bookSourceGroup?.trim().orEmpty()
            if (target == "未分组") {
                rawGroup.isEmpty()
            } else {
                rawGroup.splitNotBlank(AppPattern.splitGroupRegex).any { it == target }
            }
        }.map { it.toBookSourcePart() }
    }

    private fun BookSource.toBookSourcePart(): BookSourcePart = BookSourcePart(
        bookSourceUrl = bookSourceUrl,
        bookSourceName = bookSourceName,
        bookSourceGroup = bookSourceGroup,
        customOrder = customOrder,
        enabled = enabled,
        enabledExplore = enabledExplore,
        hasLoginUrl = !loginUrl.isNullOrBlank(),
        lastUpdateTime = lastUpdateTime,
        respondTime = respondTime,
        weight = weight,
        hasExploreUrl = !exploreUrl.isNullOrBlank(),
        eventListener = eventListener,
        bookSourceType = bookSourceType
    )

    fun getBookSource(key: String): BookSource? {
        if (key.isEmpty()) return null
        val ctx = RequestContext.current()
        val overlay = ctx?.entityOverlay
        if (overlay != null && key in overlay.deletedSourceKeys) return null
        (ctx?.activeSource as? BookSource)?.takeIf { it.bookSourceUrl == key }?.let { return it }
        overlay?.bookSources?.get(key)?.let { return it }
        val raw = queryHostEntity(mapOf("kind" to "bookSource", "key" to key)) ?: return null
        return db.entityDecoder?.decodeBookSource(raw)
    }

    fun has(key: String): Boolean = getBookSource(key) != null

    fun insert(vararg items: BookSource) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        items.forEach {
            if (it.bookSourceUrl.isNotEmpty()) {
                overlay.deletedSourceKeys.remove(it.bookSourceUrl)
                overlay.bookSources[it.bookSourceUrl] = it
            }
        }
    }

    fun update(vararg items: BookSource) = insert(*items)

    fun delete(key: String) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        overlay.bookSources.remove(key)
        if (key.isNotEmpty()) overlay.deletedSourceKeys.add(key)
    }
}

class BookChapterDao(private val db: EngineStore) {
    fun getChapterList(bookUrl: String): List<BookChapter> {
        if (bookUrl.isEmpty()) return emptyList()
        val overlay = RequestContext.current()?.entityOverlay
        if (overlay != null && bookUrl in overlay.deletedChapterBooks) return emptyList()
        val merged = LinkedHashMap<String, BookChapter>()
        val raw = queryHostEntity(mapOf("kind" to "chapters", "bookUrl" to bookUrl))
        if (raw != null) {
            db.entityDecoder?.decodeChapterList(raw).orEmpty().forEach { ch ->
                if (ch.bookUrl.isEmpty()) ch.bookUrl = bookUrl
                merged[ch.url] = ch
            }
        }
        overlay?.chapters?.get(bookUrl)?.forEach { (url, ch) -> merged[url] = ch }
        return merged.values.sortedBy { it.index }
    }

    fun getChapterList(bookUrl: String, start: Int, end: Int): List<BookChapter> =
        getChapterList(bookUrl).filter { it.index in start..end }

    fun getChapter(bookUrl: String, index: Int): BookChapter? {
        if (bookUrl.isEmpty()) return null
        val ctx = RequestContext.current()
        val overlay = ctx?.entityOverlay
        if (overlay != null && bookUrl in overlay.deletedChapterBooks) return null
        ctx?.activeChapter?.takeIf { it.bookUrl == bookUrl && it.index == index }?.let { return it }
        overlay?.chapters?.get(bookUrl)?.values?.firstOrNull { it.index == index }?.let { return it }
        val raw = queryHostEntity(mapOf("kind" to "chapter", "bookUrl" to bookUrl, "index" to index)) ?: return null
        return db.entityDecoder?.decodeChapter(raw)?.also { ch ->
            if (ch.bookUrl.isEmpty()) ch.bookUrl = bookUrl
        }
    }

    fun upWordCount(bookUrl: String, url: String, wordCount: String) {
        val ctx = RequestContext.current() ?: return
        if (ctx.activeChapter?.bookUrl == bookUrl && ctx.activeChapter.url == url) {
            ctx.activeChapter.wordCount = wordCount
        }
        ctx.entityOverlay.chapters[bookUrl]?.get(url)?.let { it.wordCount = wordCount }
    }

    fun update(vararg items: BookChapter) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        for (c in items) {
            if (c.bookUrl.isEmpty()) continue
            overlay.deletedChapterBooks.remove(c.bookUrl)
            val map = overlay.chapters.computeIfAbsent(c.bookUrl) { ConcurrentHashMap() }
            map[c.url] = c
        }
    }

    fun insert(vararg items: BookChapter) = update(*items)

    fun delByBook(bookUrl: String) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        overlay.chapters.remove(bookUrl)
        if (bookUrl.isNotEmpty()) overlay.deletedChapterBooks.add(bookUrl)
    }
}

class HttpTTSDao(private val db: EngineStore) {
    val all: List<HttpTTS>
        get() {
            val ctx = RequestContext.current()
            val overlay = ctx?.entityOverlay
            val deleted = overlay?.deletedHttpTtsIds ?: emptySet()
            val map = LinkedHashMap<Long, HttpTTS>()
            queryHostEntity(mapOf("kind" to "httpTtsList"))?.let { raw ->
                db.entityDecoder?.decodeHttpTtsList(raw)?.forEach { if (it.id !in deleted) map[it.id] = it }
            }
            overlay?.httpTts?.forEach { (k, v) -> if (k !in deleted) map[k] = v }
            (ctx?.activeSource as? HttpTTS)?.takeIf { it.id !in deleted }?.let { map[it.id] = it }
            return map.values.sortedBy { it.id }
        }

    fun get(id: Long): HttpTTS? {
        val ctx = RequestContext.current()
        val overlay = ctx?.entityOverlay
        if (overlay != null && id in overlay.deletedHttpTtsIds) return null
        (ctx?.activeSource as? HttpTTS)?.takeIf { it.id == id }?.let { return it }
        overlay?.httpTts?.get(id)?.let { return it }
        val raw = queryHostEntity(mapOf("kind" to "httpTts", "id" to id)) ?: return null
        return db.entityDecoder?.decodeHttpTts(raw)
    }

    fun insert(vararg list: HttpTTS) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        list.forEach {
            overlay.deletedHttpTtsIds.remove(it.id)
            overlay.httpTts[it.id] = it
        }
    }

    fun delete(id: Long) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        overlay.httpTts.remove(id)
        overlay.deletedHttpTtsIds.add(id)
    }
}

class SearchBookDao {
    fun insert(vararg items: SearchBook) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        for (item in items) {
            val primary = item.primaryStr()
            if (primary.isEmpty()) continue
            val groupKey = "${item.name.trim().lowercase()}\u0000${item.author.trim().lowercase()}"
            val bucket = overlay.searchBooksByKey.computeIfAbsent(groupKey) { ConcurrentHashMap() }
            bucket[item.origin.ifEmpty { primary }] = item
        }
    }

    fun candidatesFor(name: String, author: String): List<SearchBook> {
        val overlay = RequestContext.current()?.entityOverlay ?: return emptyList()
        val groupKey = "${name.trim().lowercase()}\u0000${author.trim().lowercase()}"
        return overlay.searchBooksByKey[groupKey]?.values?.toList().orEmpty()
    }

    fun allInCurrentSession(): List<SearchBook> =
        RequestContext.current()?.entityOverlay?.searchBooksByKey?.values
            ?.flatMap { it.values }
            .orEmpty()

    fun delete(vararg items: SearchBook) {
        val overlay = RequestContext.current()?.entityOverlay ?: return
        for (item in items) {
            val primary = item.primaryStr()
            val groupKey = "${item.name.trim().lowercase()}\u0000${item.author.trim().lowercase()}"
            overlay.searchBooksByKey[groupKey]?.remove(item.origin.ifEmpty { primary })
        }
    }
}
