package com.leaflow.legado.jvm.bridge

import com.google.gson.GsonBuilder
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.google.gson.Strictness
import com.google.gson.TypeAdapter
import com.google.gson.reflect.TypeToken
import com.google.gson.stream.JsonReader
import com.google.gson.stream.JsonToken
import com.google.gson.stream.JsonWriter
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.spi.RequestContext
import com.script.ScriptBindings
import com.script.buildScriptBindings
import com.script.rhino.RhinoScriptEngine
import io.legado.app.data.entities.BaseSource
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.HttpTTS
import io.legado.app.data.entities.ReplaceRule
import io.legado.app.help.http.CookieManager
import io.legado.app.help.http.CookieStore
import io.legado.app.help.http.StrResponse
import io.legado.app.model.SharedJsScope
import io.legado.app.model.analyzeRule.AnalyzeRule
import io.legado.app.model.analyzeRule.AnalyzeRule.Companion.setCoroutineContext
import io.legado.app.model.analyzeRule.AnalyzeUrl
import io.legado.app.utils.GSON
import io.legado.app.utils.fromJsonObject
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeout
import org.mozilla.javascript.Function
import org.mozilla.javascript.NativeArray
import org.mozilla.javascript.NativeJavaObject
import org.mozilla.javascript.NativeObject
import org.mozilla.javascript.Scriptable
import org.mozilla.javascript.Undefined
import java.time.LocalDate
import java.util.Locale

internal object EngineCodec {

    private val LOCAL_DATE_ADAPTER = object : TypeAdapter<LocalDate>() {
        override fun write(out: JsonWriter, value: LocalDate?) {
            if (value == null) out.nullValue() else out.value(value.toString())
        }
        override fun read(reader: JsonReader): LocalDate? {
            if (reader.peek() == JsonToken.NULL) { reader.nextNull(); return null }
            return if (reader.peek() == JsonToken.STRING) {
                try { LocalDate.parse(reader.nextString()) } catch (_: Throwable) { null }
            } else { reader.skipValue(); null }
        }
    }

    private fun readLenientLongOrNull(reader: JsonReader): Long? = when (reader.peek()) {
        JsonToken.NULL -> { reader.nextNull(); null }
        JsonToken.NUMBER -> try { reader.nextLong() } catch (_: Throwable) { try { reader.nextDouble().toLong() } catch (_: Throwable) { null } }
        JsonToken.STRING -> {
            val s = reader.nextString().trim()
            if (s.isEmpty()) null else (s.toLongOrNull() ?: s.toDoubleOrNull()?.toLong())
        }
        JsonToken.BOOLEAN -> if (reader.nextBoolean()) 1L else 0L
        else -> { reader.skipValue(); null }
    }

    private fun readLenientIntOrNull(reader: JsonReader): Int? = when (reader.peek()) {
        JsonToken.NULL -> { reader.nextNull(); null }
        JsonToken.NUMBER -> try { reader.nextInt() } catch (_: Throwable) { try { reader.nextDouble().toInt() } catch (_: Throwable) { null } }
        JsonToken.STRING -> {
            val s = reader.nextString().trim()
            if (s.isEmpty()) null else (s.toIntOrNull() ?: s.toDoubleOrNull()?.toInt())
        }
        JsonToken.BOOLEAN -> if (reader.nextBoolean()) 1 else 0
        else -> { reader.skipValue(); null }
    }

    // Separate primitive vs boxed adapters so nullable `Long?`/`Int?` fields (e.g. BookChapter.start/end) preserve JSON null!
    private val PRIMITIVE_LONG_ADAPTER = object : TypeAdapter<Long>() {
        override fun write(out: JsonWriter, value: Long?) { if (value == null) out.nullValue() else out.value(value) }
        override fun read(reader: JsonReader): Long = readLenientLongOrNull(reader) ?: 0L
    }

    private val BOXED_LONG_ADAPTER = object : TypeAdapter<Long?>() {
        override fun write(out: JsonWriter, value: Long?) { if (value == null) out.nullValue() else out.value(value) }
        override fun read(reader: JsonReader): Long? = readLenientLongOrNull(reader)
    }

    private val PRIMITIVE_INT_ADAPTER = object : TypeAdapter<Int>() {
        override fun write(out: JsonWriter, value: Int?) { if (value == null) out.nullValue() else out.value(value) }
        override fun read(reader: JsonReader): Int = readLenientIntOrNull(reader) ?: 0
    }

    private val BOXED_INT_ADAPTER = object : TypeAdapter<Int?>() {
        override fun write(out: JsonWriter, value: Int?) { if (value == null) out.nullValue() else out.value(value) }
        override fun read(reader: JsonReader): Int? = readLenientIntOrNull(reader)
    }

    val OUT_GSON = GsonBuilder()
        .registerTypeAdapter(LocalDate::class.java, LOCAL_DATE_ADAPTER)
        .disableHtmlEscaping()
        .create()

    val SOURCE_GSON by lazy {
        GSON.newBuilder()
            .registerTypeAdapter(LocalDate::class.java, LOCAL_DATE_ADAPTER)
            .registerTypeAdapter(Long::class.javaPrimitiveType, PRIMITIVE_LONG_ADAPTER)
            .registerTypeAdapter(Long::class.javaObjectType, BOXED_LONG_ADAPTER)
            .registerTypeAdapter(Int::class.javaPrimitiveType, PRIMITIVE_INT_ADAPTER)
            .registerTypeAdapter(Int::class.javaObjectType, BOXED_INT_ADAPTER)
            .create()
    }

    val LENIENT_GSON = GsonBuilder()
        .registerTypeAdapter(LocalDate::class.java, LOCAL_DATE_ADAPTER)
        .setStrictness(Strictness.LENIENT)
        .disableHtmlEscaping()
        .create()

    val STRING_MAP_TYPE = object : TypeToken<Map<String, String>>() {}.type
    val ANY_MAP_TYPE = object : TypeToken<Map<String, Any?>>() {}.type

    fun parseReqObject(payloadJson: String?): JsonObject {
        if (payloadJson.isNullOrBlank()) return JsonObject()
        return try {
            val el = JsonParser.parseString(payloadJson)
            if (el.isJsonObject) el.asJsonObject else JsonObject()
        } catch (_: Throwable) { JsonObject() }
    }

    fun JsonObject.str(key: String): String = optStr(key) ?: ""
    fun JsonObject.optStr(key: String): String? = get(key)?.takeIf { !it.isJsonNull }?.asString
    fun JsonObject.int(key: String, def: Int): Int = get(key)?.takeIf { !it.isJsonNull }?.asInt ?: def
    fun JsonObject.long(key: String, def: Long): Long = get(key)?.takeIf { !it.isJsonNull }?.asLong ?: def
    fun JsonObject.bool(key: String, def: Boolean): Boolean = get(key)?.takeIf { !it.isJsonNull }?.asBoolean ?: def

    fun parseBookSource(json: String): BookSource {
        val trimmed = json.trim()
        if (trimmed.isEmpty()) return BookSource()
        return SOURCE_GSON.fromJsonObject<BookSource>(trimmed).getOrElse { err ->
            throw IllegalArgumentException("Failed to deserialize BookSource JSON: ${err.message}", err)
        }
    }

    fun parseHttpTts(json: String): HttpTTS {
        val trimmed = json.trim()
        if (trimmed.isEmpty()) return HttpTTS()
        return SOURCE_GSON.fromJsonObject<HttpTTS>(trimmed).getOrElse { err ->
            throw IllegalArgumentException("Failed to deserialize HttpTTS JSON: ${err.message}", err)
        }
    }

    fun parseAnyBaseSource(req: JsonObject): BaseSource {
        val sourceType = req.optStr("sourceType")?.trim()?.lowercase(Locale.ROOT) ?: "booksource"
        if (req.has("httpTtsJson") && !req.get("httpTtsJson").isJsonNull) {
            return parseHttpTts(req.str("httpTtsJson"))
        }
        val json = req.str("sourceJson")
        return when (sourceType) {
            "httptts", "http_tts", "tts" -> parseHttpTts(json)
            else -> parseBookSource(json)
        }
    }

    fun parseBook(json: String?): Book? {
        if (json.isNullOrBlank()) return null
        val obj = runCatching { JsonParser.parseString(json).asJsonObject }.getOrNull()
        val book = SOURCE_GSON.fromJsonObject<Book>(json).getOrNull() ?: return null
        if (obj != null) {
            if (book.name.isEmpty()) obj.optStr("title")?.let { book.name = it }
            if (book.origin.isEmpty()) obj.optStr("sourceUrl")?.let { book.origin = it }
            if (book.originName.isEmpty()) obj.optStr("sourceName")?.let { book.originName = it }
            if (book.latestChapterTitle.isNullOrEmpty()) {
                (obj.optStr("latestChapter") ?: obj.optStr("lastChapter"))?.let { book.latestChapterTitle = it }
            }
            if (book.totalChapterNum == 0) {
                val tc = obj.get("totalChapters") ?: obj.get("totalChapterCount")
                tc?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.let { prim ->
                    runCatching { prim.asInt }.getOrNull()?.let { book.totalChapterNum = it }
                }
            }
            if (obj.has("bookType") && !obj.get("bookType").isJsonNull && !obj.has("type")) {
                runCatching { obj.get("bookType").asInt }.getOrNull()?.takeIf { it > 0 }?.let { book.type = it }
            }
            if (obj.has("reverseToc") && !obj.get("reverseToc").isJsonNull) {
                val rev = runCatching { obj.get("reverseToc").asBoolean }.getOrDefault(false)
                if (rev && !book.getReverseToc()) book.setReverseToc(true)
            }
            if (obj.has("useReplaceRule") && !obj.get("useReplaceRule").isJsonNull) {
                val useRep = runCatching { obj.get("useReplaceRule").asBoolean }.getOrDefault(true)
                book.setUseReplaceRule(useRep)
            }
        }
        return book
    }

    fun parseChapter(json: String?): BookChapter? {
        if (json.isNullOrBlank()) return null
        val obj = runCatching { JsonParser.parseString(json).asJsonObject }.getOrNull()
        val chapter = SOURCE_GSON.fromJsonObject<BookChapter>(json).getOrNull() ?: return null
        if (obj != null) {
            if (chapter.title.isEmpty()) obj.optStr("name")?.let { chapter.title = it }
            if (chapter.tag.isNullOrEmpty()) obj.optStr("updateTime")?.let { chapter.tag = it }
        }
        return chapter
    }

    fun parseReplaceRules(json: String?): List<ReplaceRule> {
        if (json.isNullOrBlank()) return emptyList()
        val arr = runCatching { JsonParser.parseString(json).asJsonArray }.getOrNull() ?: return emptyList()
        val out = ArrayList<ReplaceRule>(arr.size())
        for (el in arr) {
            if (!el.isJsonObject) continue
            val obj = el.asJsonObject
            // Fast path: canonical upstream Legado schema (Int64 id + isEnabled), zero deepCopy.
            val idEl = obj.get("id")
            val hasStringId = idEl != null && idEl.isJsonPrimitive && idEl.asJsonPrimitive.isString
            val needsEnabledFallback = !obj.has("isEnabled") && obj.has("enabled") && !obj.get("enabled").isJsonNull
            val target = if (!hasStringId && !needsEnabledFallback) {
                obj
            } else {
                obj.deepCopy().also { copy ->
                    if (hasStringId) {
                        val rawId = idEl.asString.trim()
                        copy.addProperty("id", rawId.toLongOrNull() ?: rawId.hashCode().toLong())
                    }
                    if (needsEnabledFallback) {
                        copy.add("isEnabled", copy.get("enabled"))
                    }
                }
            }
            runCatching { SOURCE_GSON.fromJson(target, ReplaceRule::class.java) }.getOrNull()?.let { out.add(it) }
        }
        return out
    }

    fun parseStringMap(json: String?): Map<String, String>? =
        if (json.isNullOrBlank()) null else try { LENIENT_GSON.fromJson(json, STRING_MAP_TYPE) } catch (_: Throwable) { null }

    fun parseAnyMap(json: String?): Map<String, Any?>? =
        if (json.isNullOrBlank()) null else try { LENIENT_GSON.fromJson(json, ANY_MAP_TYPE) } catch (_: Throwable) { null }

    /**
     * Always includes stored cookies for both sourceUrl and requestUrl regardless of `enabledCookieJar`
     * (matching upstream AnalyzeUrl where `enabledCookieJar` controls OkHttp Set-Cookie capture, not reading login cookies).
     */
    fun buildRequestCookieHeader(sourceUrl: String?, requestUrl: String?, explicitCookie: String?): String {
        val reqCk = if (!requestUrl.isNullOrBlank()) CookieStore.getCookie(requestUrl) else ""
        val srcCk = if (!sourceUrl.isNullOrBlank()) CookieStore.getCookie(sourceUrl) else ""
        val stored = CookieManager.mergeCookies(srcCk, reqCk).orEmpty()
        return CookieManager.mergeCookies(stored, explicitCookie).orEmpty()
    }

    fun unwrapJs(raw: String): String {
        val t = raw.trim()
        if (t.startsWith("@js:", true)) return t.substring(4)
        if (t.startsWith("<js>", true)) {
            val end = t.lowercase(Locale.ROOT).lastIndexOf("</js>")
            return if (end > 4) t.substring(4, end) else t.substring(4)
        }
        return raw
    }

    fun extractLoginJs(loginUrl: String?): String {
        val t = loginUrl?.trim().orEmpty()
        if (t.isEmpty()) return ""
        if (t.startsWith("@js:", true) || t.startsWith("<js>", true)) return unwrapJs(t)
        if (t.startsWith("http://", true) || t.startsWith("https://", true)) return ""
        return t
    }

    fun isJsNullOrUndefined(v: Any?): Boolean =
        v == null || v === Undefined.instance || v === Scriptable.NOT_FOUND

    fun stringifyJsValue(v: Any?): String {
        if (isJsNullOrUndefined(v)) return ""
        val u = if (v is NativeJavaObject) v.unwrap() else v
        if (isJsNullOrUndefined(u)) return ""
        if (u is String) return u
        if (u is Double && u.isFinite() && u == u.toLong().toDouble()) return u.toLong().toString()
        if (u is NativeArray || u is NativeObject) return OUT_GSON.toJson(detachRhinoValue(u))
        if (u is Map<*, *> || u is List<*>) return OUT_GSON.toJson(u)
        return u.toString()
    }

    private const val MAX_RHINO_ARRAY_LENGTH = 65_536

    fun detachRhinoValue(v: Any?): Any? =
        detachRhinoValueInternal(v, java.util.IdentityHashMap(), 0)

    private fun detachRhinoValueInternal(v: Any?, seen: java.util.IdentityHashMap<Any, Boolean>, depth: Int): Any? {
        if (isJsNullOrUndefined(v) || depth > 32) return null
        val u = if (v is NativeJavaObject) v.unwrap() else v
        return when (u) {
            null, Undefined.instance, Scriptable.NOT_FOUND -> null
            is Boolean, is Number, is String -> u
            is CharSequence -> u.toString()
            is NativeArray -> {
                if (seen.put(u, true) != null) return "[Circular]"
                try {
                    val len = u.length.coerceIn(0L, MAX_RHINO_ARRAY_LENGTH.toLong()).toInt()
                    (0 until len).map { detachRhinoValueInternal(u.get(it, u), seen, depth + 1) }
                } finally { seen.remove(u) }
            }
            is Scriptable -> {
                if (seen.put(u, true) != null) return "[Circular]"
                try {
                    val map = LinkedHashMap<String, Any?>()
                    for (id in u.ids) {
                        val key = id.toString()
                        val prop = if (id is Number) u.get(id.toInt(), u) else u.get(key, u)
                        if (prop !is Function) map[key] = detachRhinoValueInternal(prop, seen, depth + 1)
                    }
                    map
                } finally { seen.remove(u) }
            }
            is Map<*, *> -> {
                if (seen.put(u, true) != null) return "[Circular]"
                try {
                    val map = LinkedHashMap<String, Any?>()
                    for ((k, val0) in u.entries) {
                        if (k != null) map[k.toString()] = detachRhinoValueInternal(val0, seen, depth + 1)
                    }
                    map
                } finally { seen.remove(u) }
            }
            is Array<*> -> {
                if (seen.put(u, true) != null) return "[Circular]"
                try { u.map { detachRhinoValueInternal(it, seen, depth + 1) } } finally { seen.remove(u) }
            }
            is Iterable<*> -> {
                if (seen.put(u, true) != null) return "[Circular]"
                try { u.map { detachRhinoValueInternal(it, seen, depth + 1) } } finally { seen.remove(u) }
            }
            else -> u.toString()
        }
    }

    suspend fun executeWithLoginCheck(
        au: AnalyzeUrl,
        checkJs: String?,
        fetch: suspend () -> StrResponse
    ): StrResponse {
        val effectiveCheck = checkJs?.takeIf { it.isNotBlank() }
        return kotlin.runCatching {
            val resp = fetch()
            if (effectiveCheck != null) {
                val rawChecked = au.evalJS(effectiveCheck, resp)
                val checked = if (rawChecked is NativeJavaObject) rawChecked.unwrap() else rawChecked
                when (checked) {
                    is StrResponse -> checked
                    is String -> if (checked.isNotEmpty()) StrResponse(resp.raw, checked) else resp
                    false -> throw RuntimeException("loginCheckJs returned false")
                    else -> resp
                }
            } else {
                resp
            }
        }.getOrElse { throwable ->
            if (throwable is CancellationException) throw throwable
            if (effectiveCheck != null) {
                val recovered = try {
                    val raw = au.evalJS(effectiveCheck, au.getErrStrResponse(throwable))
                    val u = if (raw is NativeJavaObject) raw.unwrap() else raw
                    u as? StrResponse
                } catch (_: Throwable) { null }
                if (recovered != null && recovered.code() != 500) {
                    return@getOrElse recovered
                }
            }
            throw throwable
        }
    }

    fun headersToMap(headers: okhttp3.Headers): Map<String, String> {
        val map = LinkedHashMap<String, String>()
        for (i in 0 until headers.size) map[headers.name(i)] = headers.value(i)
        return map
    }

    fun toResolvedRequestMap(au: AnalyzeUrl): LinkedHashMap<String, Any?> {
        val m = LinkedHashMap<String, Any?>()
        val encodedQuery = au.resolvedEncodedQuery
        val fullUrl = when {
            !encodedQuery.isNullOrEmpty() && !au.urlNoQuery.contains('?') -> "${au.urlNoQuery}?$encodedQuery"
            !encodedQuery.isNullOrEmpty() -> "${au.urlNoQuery}&$encodedQuery"
            else -> au.url
        }
        m["ruleUrl"] = au.ruleUrl
        m["url"] = au.url
        m["fullUrl"] = fullUrl
        m["urlNoQuery"] = au.urlNoQuery
        m["method"] = au.resolvedMethod.name
        m["headers"] = LinkedHashMap(au.headerMap)
        m["body"] = au.resolvedBody
        m["encodedForm"] = au.resolvedEncodedForm
        m["encodedQuery"] = encodedQuery
        m["charset"] = au.resolvedCharset
        m["type"] = au.type
        m["proxy"] = au.resolvedProxy
        m["dnsIp"] = au.resolvedDnsIp
        m["retry"] = au.resolvedRetry
        m["useWebView"] = au.resolvedUseWebView
        m["webJs"] = au.resolvedWebJs
        m["webViewDelayTime"] = au.resolvedWebViewDelayTime
        return m
    }

    /** Strips JSON5 trailing commas before both `}` and `]` outside quoted strings. */
    fun stripTrailingCommas(input: String): String {
        val sb = StringBuilder(input.length)
        val n = input.length
        var inQuote = 0.toChar()
        var escaped = false
        for (i in 0 until n) {
            val c = input[i]
            if (inQuote.code != 0) {
                sb.append(c)
                if (escaped) escaped = false
                else if (c == '\\') escaped = true
                else if (c == inQuote) inQuote = 0.toChar()
                continue
            }
            if (c == '"' || c == '\'') { inQuote = c; sb.append(c); continue }
            if (c == ',') {
                var j = i + 1
                while (j < n && input[j].isWhitespace()) j++
                if (j < n && (input[j] == '}' || input[j] == ']')) continue
            }
            sb.append(c)
        }
        return sb.toString()
    }

    suspend fun evalRhinoSuspended(
        script: String,
        jsLib: String?,
        timeoutMs: Long = 0L,
        analyzeRule: AnalyzeRule? = null,
        bindingsConfig: ScriptBindings.() -> Unit
    ): Any? {
        val runEval: (kotlin.coroutines.CoroutineContext) -> Any? = { ctx ->
            analyzeRule?.setCoroutineContext(ctx)
            val bindings = buildScriptBindings { b -> b.apply(bindingsConfig) }
            val sharedScope = SharedJsScope.getScope(jsLib, ctx)
            val scope: Scriptable = if (sharedScope == null) {
                RhinoScriptEngine.getRuntimeScope(bindings)
            } else {
                bindings.apply { prototype = sharedScope }
            }
            RhinoScriptEngine.eval(script, scope, ctx)
        }
        return if (timeoutMs > 0L) {
            val capturedCtx = RequestContext.current() ?: RequestContext()
            withTimeout(timeoutMs) {
                withContext(Dispatchers.Default + capturedCtx) {
                    runEval(kotlin.coroutines.coroutineContext)
                }
            }
        } else {
            runEval(kotlin.coroutines.coroutineContext)
        }
    }
}
