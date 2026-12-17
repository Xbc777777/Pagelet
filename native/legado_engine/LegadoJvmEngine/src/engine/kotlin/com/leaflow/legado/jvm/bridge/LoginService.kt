package com.leaflow.legado.jvm.bridge

import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.google.gson.Strictness
import com.google.gson.reflect.TypeToken
import com.google.gson.stream.JsonReader
import com.leaflow.legado.jvm.LegadoEngine
import com.leaflow.legado.jvm.LegadoPlatformPort
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.jvm.bridge.EngineCodec.LENIENT_GSON
import com.leaflow.legado.jvm.bridge.EngineCodec.OUT_GSON
import com.leaflow.legado.jvm.bridge.EngineCodec.bool
import com.leaflow.legado.jvm.bridge.EngineCodec.extractLoginJs
import com.leaflow.legado.jvm.bridge.EngineCodec.isJsNullOrUndefined
import com.leaflow.legado.jvm.bridge.EngineCodec.optStr
import com.leaflow.legado.jvm.bridge.EngineCodec.parseAnyBaseSource
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBook
import com.leaflow.legado.jvm.bridge.EngineCodec.parseChapter
import com.leaflow.legado.jvm.bridge.EngineCodec.parseStringMap
import com.leaflow.legado.jvm.bridge.EngineCodec.str
import com.leaflow.legado.jvm.bridge.EngineCodec.stringifyJsValue
import com.leaflow.legado.jvm.bridge.EngineCodec.stripTrailingCommas
import com.leaflow.legado.jvm.bridge.EngineCodec.unwrapJs
import com.script.rhino.runScriptWithContext
import io.legado.app.data.entities.BaseSource
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.rule.RowUi
import io.legado.app.help.http.CookieManager
import io.legado.app.help.http.CookieStore
import io.legado.app.model.analyzeRule.AnalyzeUrl
import io.legado.app.ui.login.SourceLoginJsExtensions
import io.legado.app.utils.NetworkUtils
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import java.io.StringReader
import java.util.Locale

internal object LoginService {

    fun handleLogin(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val mode = req.str("mode")
        val source = parseAnyBaseSource(req)
        val book = parseBook(req.optStr("bookJson"))
        val chapter = parseChapter(req.optStr("chapterJson"))

        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId,
            activeSource = source, activeBook = book, activeChapter = chapter
        ) {
            when (mode) {
                "dismiss" -> {
                    if (req.bool("hasChange", false)) saveLoginInfo(source, parseStringMap(req.optStr("formDataJson")).orEmpty())
                    """{"ok":true}"""
                }
                "authInfo" -> handleAuthInfo(source, req)
                "clearAuth" -> handleClearAuth(source, req)
                "getState" -> OUT_GSON.toJson(mapOf(
                    "loginInfo" to source.getLoginInfoMap(),
                    "loginHeader" to (source.getLoginHeaderMap() ?: emptyMap<String, String>()),
                    "rawLoginHeader" to (source.getLoginHeader() ?: ""),
                    "sourceVariable" to (source.getVariable() ?: "")
                ))
                else -> withLoginJsScope(source) { ctx ->
                    when (mode) {
                        "init" -> handleInit(source, book, chapter, ctx, taskId)
                        "action" -> handleAction(source, book, chapter, req, ctx, taskId)
                        "submit" -> handleSubmit(source, book, chapter, req, ctx, taskId)
                        else -> throw IllegalArgumentException("Unknown source.login mode: $mode")
                    }
                }
            }
        }
    }

    fun ensureDefaultLoginInfo(source: BaseSource) {
        if (source.loginUi.isNullOrBlank() || !source.getLoginInfo().isNullOrEmpty()) return
        val trimmed = source.loginUi!!.trim()
        val isJsUi = trimmed.startsWith("@js:", true) || trimmed.startsWith("<js>", true)
        val rows = withLoginJsScope(source) { parseLoginRows(source, null, null, it.loginJava, null) }
        if (rows.isEmpty()) {
            throw IllegalArgumentException(if (isJsUi) "loginUi JS 返回空结果" else "loginUi 不是有效的 JSON 数组")
        }
        val defaults = rows.filter { !it.type.equals("button", true) && it.name.isNotBlank() }
            .associate { it.name to (it.default ?: "") }
        if (defaults.isNotEmpty()) source.putLoginInfo(OUT_GSON.toJson(defaults))
    }

    private class LoginExecContext(
        val loginJava: SourceLoginJsExtensions,
        val buttonDisplayOverrides: LinkedHashMap<String, String>,
        var buttonNames: Set<String> = emptySet(),
        var upLoginDataCalled: Boolean = false,
        var clearedLoginInfo: Boolean = false,
        var reLoginViewRequested: Boolean = false
    )

    private inline fun <T> withLoginJsScope(source: BaseSource, block: (LoginExecContext) -> T): T {
        val scope = CoroutineScope(SupervisorJob() + Dispatchers.IO + LegadoPlatformRegistry.coroutineContext())
        val overrides = LinkedHashMap<String, String>()
        lateinit var ctx: LoginExecContext
        val callback = object : SourceLoginJsExtensions.Callback {
            override fun upUiData(data: Map<String, Any?>?) {
                ctx.upLoginDataCalled = true
                if (data == null) {
                    overrides.clear(); ctx.clearedLoginInfo = true; source.removeLoginInfo(); return
                }
                val current = source.getLoginInfoMap().toMutableMap()
                var changed = false
                for ((k, v) in data) {
                    val isButton = k in ctx.buttonNames
                    if (v == null) {
                        overrides.remove(k)
                        if (!isButton && current.remove(k) != null) changed = true
                    } else if (isButton) {
                        overrides[k] = v.toString()
                    } else {
                        current[k] = v.toString(); changed = true
                    }
                }
                if (changed) saveLoginInfo(source, current)
            }
            override fun reUiView(deltaUp: Boolean) { ctx.reLoginViewRequested = true }
        }
        ctx = LoginExecContext(SourceLoginJsExtensions(scope, source, 0, callback), overrides)
        return try { block(ctx) } finally { scope.cancel() }
    }

    private fun handleInit(source: BaseSource, book: Book?, chapter: BookChapter?, ctx: LoginExecContext, taskId: String?): String {
        val rawRows = parseLoginRows(source, book, chapter, ctx.loginJava, taskId)
        ctx.buttonNames = rawRows.filter { it.type.equals("button", true) }.map { it.name }.toSet()
        val (rows, formValues) = buildResolvedRows(source, book, chapter, ctx, taskId, rawRows)
        val uiMode = if (rows.isEmpty()) "webView" else "form"
        var webViewUrl: String? = null
        val webViewHeaders = LinkedHashMap<String, String>()
        if (uiMode == "webView") {
            val rawLoginUrl = source.loginUrl?.trim().orEmpty()
            if (rawLoginUrl.isNotEmpty()) {
                runCatching {
                    val au = AnalyzeUrl(mUrl = rawLoginUrl, baseUrl = source.getKey(), source = source)
                    webViewUrl = au.url.ifBlank { NetworkUtils.getAbsoluteURL(source.getKey(), rawLoginUrl) }
                    webViewHeaders.putAll(au.headerMap)
                }.onFailure {
                    webViewUrl = NetworkUtils.getAbsoluteURL(source.getKey(), rawLoginUrl)
                    webViewHeaders.putAll(source.getHeaderMap(true))
                }
            } else {
                webViewHeaders.putAll(source.getHeaderMap(true))
            }
            if (webViewHeaders.keys.none { it.equals("User-Agent", true) }) {
                source.getHeaderMap(true)["User-Agent"]?.let { webViewHeaders["User-Agent"] = it }
            }
        }
        return OUT_GSON.toJson(mapOf(
            "mode" to uiMode, "rows" to rows, "formValues" to formValues,
            "webViewUrl" to webViewUrl, "webViewHeaders" to webViewHeaders
        ))
    }

    private fun handleAction(source: BaseSource, book: Book?, chapter: BookChapter?, req: JsonObject, ctx: LoginExecContext, taskId: String?): String {
        val incomingForm = parseStringMap(req.optStr("formDataJson"))?.toMutableMap() ?: source.getLoginInfoMap().toMutableMap()
        if (incomingForm.isNotEmpty()) saveLoginInfo(source, incomingForm)

        val rawRows = parseLoginRows(source, book, chapter, ctx.loginJava, taskId)
        ctx.buttonNames = rawRows.filter { it.type.equals("button", true) }.map { it.name }.toSet()
        val rowName = req.optStr("rowName").orEmpty()
        val action = req.optStr("action")?.trim()?.ifEmpty { null }
            ?: rawRows.firstOrNull { it.name == rowName }?.action?.trim()?.ifEmpty { null }

        if (action != null && (action.startsWith("http://", true) || action.startsWith("https://", true))) {
            return OUT_GSON.toJson(mapOf("ok" to true, "openExternalUrl" to action, "formValues" to incomingForm))
        }

        var ok = true
        var exceptionMsg: String? = null
        if (!action.isNullOrEmpty()) {
            try {
                evalLoginScript(source, unwrapJs(action), ctx.loginJava, incomingForm, book, chapter, taskId, req.bool("isLongClick", false))
            } catch (e: CancellationException) {
                throw e
            } catch (t: Throwable) {
                ok = false; exceptionMsg = t.message ?: t.toString()
            }
        }

        val effectiveForm = if (ctx.upLoginDataCalled) (if (ctx.clearedLoginInfo) null else source.getLoginInfoMap()) else incomingForm
        val rowsForRebuild = if (ctx.reLoginViewRequested) parseLoginRows(source, book, chapter, ctx.loginJava, taskId) else rawRows
        val (updatedRows, finalForm) = buildResolvedRows(source, book, chapter, ctx, taskId, rowsForRebuild, effectiveForm)
        val out = linkedMapOf<String, Any?>("ok" to ok, "rows" to updatedRows, "formValues" to finalForm)
        if (exceptionMsg != null) out["exception"] = exceptionMsg
        return OUT_GSON.toJson(out)
    }

    private fun handleSubmit(source: BaseSource, book: Book?, chapter: BookChapter?, req: JsonObject, ctx: LoginExecContext, taskId: String?): String {
        val formData = parseStringMap(req.optStr("formDataJson"))?.toMutableMap() ?: mutableMapOf()
        saveLoginInfo(source, formData)
        val rawLoginUrl = source.loginUrl?.trim().orEmpty()
        val loginJs = extractLoginJs(rawLoginUrl)
        val out = LinkedHashMap<String, Any?>()
        try {
            if (loginJs.isNotEmpty()) {
                val body = "if (typeof login === 'function') { login.apply(this); } else { throw('Function login not implements!!!'); }"
                evalLoginScript(source, body, ctx.loginJava, formData, book, chapter, taskId, isLongClick = false)
                out["ok"] = true; out["shouldDismiss"] = true
            } else if (rawLoginUrl.startsWith("http://", true) || rawLoginUrl.startsWith("https://", true)) {
                val resp = LegadoEngine.runTrackedBlocking(taskId) {
                    AnalyzeUrl(mUrl = rawLoginUrl, baseUrl = source.getKey(), source = source).getStrResponseAwait()
                }
                out["ok"] = !resp.body.isNullOrEmpty(); out["shouldDismiss"] = false
            } else {
                out["ok"] = true; out["shouldDismiss"] = true
            }
        } catch (e: CancellationException) {
            throw e
        } catch (t: Throwable) {
            out["ok"] = false; out["shouldDismiss"] = false; out["exception"] = t.message ?: t.toString()
        }
        return OUT_GSON.toJson(out)
    }

    private fun handleAuthInfo(source: BaseSource, req: JsonObject): String {
        val headers = LinkedHashMap<String, String>()
        parseStringMap(req.optStr("extraHeadersJson"))?.let { headers.putAll(it) }
        source.getLoginHeaderMap()?.let { headers.putAll(it) }
        var mergedCookie = req.optStr("observedCookie")?.trim().orEmpty()
        for (url in authUrls(source, parseStringList(req.optStr("extraHostsJson")))) {
            val ck = CookieStore.getCookie(url)
            if (ck.isNotEmpty()) mergedCookie = CookieManager.mergeCookies(mergedCookie, ck).orEmpty()
        }
        if (mergedCookie.isNotEmpty()) headers["Cookie"] = mergedCookie
        return OUT_GSON.toJson(mapOf("rawLoginHeader" to source.getLoginHeader()?.trim().orEmpty(), "headers" to headers))
    }

    private fun handleClearAuth(source: BaseSource, req: JsonObject): String {
        val urls = authUrls(source, parseStringList(req.optStr("extraHostsJson")))
        source.removeLoginHeader()
        if (req.bool("clearLoginInfo", false)) source.removeLoginInfo()
        for (url in urls) CookieStore.removeCookie(url)
        return OUT_GSON.toJson(mapOf("ok" to true, "clearedHosts" to urls))
    }

    private fun evalLoginScript(
        source: BaseSource, scriptBody: String, loginJava: SourceLoginJsExtensions,
        formData: Map<String, String>, book: Book?, chapter: BookChapter?, taskId: String?, isLongClick: Boolean? = null
    ): Any? {
        val loginJs = extractLoginJs(source.loginUrl)
        val script = if (loginJs.isEmpty()) scriptBody else "$loginJs\n$scriptBody"
        return LegadoEngine.runTrackedBlocking(taskId) {
            runScriptWithContext {
                source.evalJS(script) {
                    put("java", loginJava)
                    put("result", formData)
                    put("book", book)
                    put("chapter", chapter)
                    if (isLongClick != null) put("isLongClick", isLongClick)
                }
            }
        }
    }

    private fun buildResolvedRows(
        source: BaseSource, book: Book?, chapter: BookChapter?, ctx: LoginExecContext,
        taskId: String?, rawRows: List<RowUi>, overrideFormData: Map<String, String>? = null
    ): Pair<List<Map<String, Any?>>, LinkedHashMap<String, String>> {
        val savedInfo = source.getLoginInfo()?.let { parseStringMap(it) }.orEmpty()
        val formValues = LinkedHashMap<String, String>()
        var defaultsAdded = false
        for (row in rawRows) {
            val type = row.type.trim().lowercase(Locale.ROOT).ifEmpty { "text" }
            if (type == "button" || row.name.isBlank()) continue
            val chars = row.chars?.filterNotNull().orEmpty()
            val resolvedDef = row.default ?: if (type == "select" || type == "toggle") chars.firstOrNull().orEmpty() else ""
            val current = overrideFormData?.get(row.name) ?: savedInfo[row.name]
            val finalVal = if (current.isNullOrEmpty() && (type == "select" || type == "toggle")) {
                if (resolvedDef.isNotEmpty() && savedInfo[row.name] != resolvedDef) defaultsAdded = true
                resolvedDef
            } else {
                current ?: resolvedDef
            }
            formValues[row.name] = finalVal
        }
        if (overrideFormData == null && defaultsAdded && formValues.isNotEmpty()) {
            source.putLoginInfo(OUT_GSON.toJson(formValues))
        }

        val resolvedRows = rawRows.map { row ->
            val type = row.type.trim().lowercase(Locale.ROOT).ifEmpty { "text" }
            val displayName = if (type == "button" && ctx.buttonDisplayOverrides.containsKey(row.name)) {
                ctx.buttonDisplayOverrides[row.name] ?: row.name
            } else {
                resolveViewName(source, ctx.loginJava, row.name, row.viewName, formValues, book, chapter, taskId)
            }
            linkedMapOf<String, Any?>(
                "name" to row.name, "type" to type, "displayName" to displayName,
                "default" to row.default, "chars" to row.chars?.filterNotNull(),
                "action" to row.action?.trim(), "style" to row.style
            )
        }
        return resolvedRows to formValues
    }

    private fun resolveViewName(
        source: BaseSource, loginJava: SourceLoginJsExtensions, rawName: String, rawViewName: String?,
        formData: Map<String, String>, book: Book?, chapter: BookChapter?, taskId: String?
    ): String {
        val expr = rawViewName?.trim()
        if (expr.isNullOrEmpty()) return rawName
        if (expr.length >= 2 && expr.first() == '\'' && expr.last() == '\'' && !expr.substring(1, expr.length - 1).contains('\'')) {
            return expr.substring(1, expr.length - 1)
        }
        return try {
            val r = evalLoginScript(source, expr, loginJava, formData, book, chapter, taskId)
            if (isJsNullOrUndefined(r)) "null" else stringifyJsValue(r).ifEmpty { "null" }
        } catch (e: CancellationException) {
            throw e
        } catch (_: Throwable) {
            "err"
        }
    }

    private fun parseLoginRows(source: BaseSource, book: Book?, chapter: BookChapter?, loginJava: SourceLoginJsExtensions, taskId: String?): List<RowUi> {
        val raw = source.loginUi?.trim().orEmpty()
        if (raw.isEmpty()) return emptyList()
        val uiJson = if (raw.startsWith("@js:", true) || raw.startsWith("<js>", true)) {
            val saved = source.getLoginInfo()?.let { parseStringMap(it) }.orEmpty()
            stringifyJsValue(evalLoginScript(source, unwrapJs(raw), loginJava, saved, book, chapter, taskId))
        } else {
            raw
        }
        if (uiJson.isBlank()) return emptyList()
        return runCatching {
            val reader = JsonReader(StringReader(stripTrailingCommas(uiJson.trim())))
            reader.strictness = Strictness.LENIENT
            val el = JsonParser.parseReader(reader)
            if (el == null || !el.isJsonArray) return emptyList()
            val arr = el.asJsonArray
            if (arr.any { it == null || it.isJsonNull || !it.isJsonObject }) return emptyList()
            LENIENT_GSON.fromJson<List<RowUi>>(arr, object : TypeToken<List<RowUi>>() {}.type).orEmpty()
        }.getOrDefault(emptyList())
    }

    private fun saveLoginInfo(source: BaseSource, formData: Map<String, String>) {
        if (formData.isEmpty()) source.removeLoginInfo() else source.putLoginInfo(OUT_GSON.toJson(formData))
    }

    private fun parseStringList(json: String?): List<String> =
        if (json.isNullOrBlank()) emptyList()
        else runCatching { LENIENT_GSON.fromJson<List<String>>(json, object : TypeToken<List<String>>() {}.type) }.getOrNull().orEmpty()

    private fun authUrls(source: BaseSource, extraHosts: List<String>): List<String> = buildList {
        source.getKey().trim().takeIf { it.isNotEmpty() }?.let { add(it) }
        source.loginUrl?.trim()?.takeIf { it.startsWith("http://", true) || it.startsWith("https://", true) }?.let { add(it) }
        extraHosts.map { it.trim() }.filter { it.isNotEmpty() }.forEach { add(it) }
    }.distinct()
}
