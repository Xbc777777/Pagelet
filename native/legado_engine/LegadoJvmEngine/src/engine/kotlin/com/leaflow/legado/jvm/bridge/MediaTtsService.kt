package com.leaflow.legado.jvm.bridge

import android.util.Base64
import com.google.gson.JsonObject
import com.leaflow.legado.bridge.ResponseCharsetDecoder
import com.leaflow.legado.jvm.LegadoEngine
import com.leaflow.legado.jvm.LegadoPlatformPort
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.jvm.bridge.EngineCodec.OUT_GSON
import com.leaflow.legado.jvm.bridge.EngineCodec.bool
import com.leaflow.legado.jvm.bridge.EngineCodec.buildRequestCookieHeader
import com.leaflow.legado.jvm.bridge.EngineCodec.headersToMap
import com.leaflow.legado.jvm.bridge.EngineCodec.int
import com.leaflow.legado.jvm.bridge.EngineCodec.optStr
import com.leaflow.legado.jvm.bridge.EngineCodec.parseAnyBaseSource
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBook
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBookSource
import com.leaflow.legado.jvm.bridge.EngineCodec.parseChapter
import com.leaflow.legado.jvm.bridge.EngineCodec.parseHttpTts
import com.leaflow.legado.jvm.bridge.EngineCodec.parseStringMap
import com.leaflow.legado.jvm.bridge.EngineCodec.str
import com.leaflow.legado.jvm.bridge.EngineCodec.toResolvedRequestMap
import com.leaflow.legado.jvm.bridge.EngineCodec.unwrapJs
import com.script.rhino.runScriptWithContext
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource
import io.legado.app.help.http.StrResponse
import io.legado.app.model.analyzeRule.AnalyzeUrl
import io.legado.app.utils.ImageUtils
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.runBlocking
import okhttp3.Response
import org.jsoup.Jsoup
import org.mozilla.javascript.NativeJavaObject
import java.io.InputStream
import java.nio.charset.StandardCharsets
import java.util.Locale
import java.util.regex.Pattern

internal object MediaTtsService {

    private class NonRetryableTtsException(cause: Throwable) : RuntimeException(cause)
    private val DIRECT_URL_PATTERN = Pattern.compile("(https?://[^\\s<>\"']+)", Pattern.CASE_INSENSITIVE)

    internal const val DEFAULT_MAX_IMAGE_BYTES = 32 * 1024 * 1024
    internal const val DEFAULT_MAX_RESOURCE_BYTES = 64 * 1024 * 1024
    internal const val DEFAULT_MAX_TTS_BYTES = 32 * 1024 * 1024

    internal fun readBoundedBytes(body: okhttp3.ResponseBody, maxBytes: Int): ByteArray {
        val limit = maxBytes.coerceAtLeast(1)
        val contentLength = body.contentLength()
        if (contentLength > limit.toLong()) {
            throw IllegalStateException("PAYLOAD_TOO_LARGE:$limit")
        }
        val out = java.io.ByteArrayOutputStream(if (contentLength in 1..limit.toLong()) contentLength.toInt() else 8192)
        val buf = ByteArray(16 * 1024)
        var total = 0
        com.leaflow.legado.spi.TaskCancellationRegistry.withCurrentTaskCancelHook({ runCatching { body.close() } }) {
            body.byteStream().use { input ->
                while (true) {
                    com.leaflow.legado.spi.TaskCancellationRegistry.checkCurrentTaskCancelled()
                    val n = input.read(buf)
                    if (n < 0) break
                    total += n
                    if (total > limit) {
                        throw IllegalStateException("PAYLOAD_TOO_LARGE:$limit")
                    }
                    out.write(buf, 0, n)
                }
            }
        }
        return out.toByteArray()
    }

    // ==================== 1. Unified source.fetch (JSON & Binary + resolveUrl + decodeImage) ====================

    fun handleFetchBinary(
        req: JsonObject,
        inputBytes: ByteArray?,
        host: LegadoPlatformPort,
        taskId: String?
    ): ByteArray {
        val op = req.optStr("op") ?: "fetch"
        val source = if (req.has("sourceJson") && !req.get("sourceJson").isJsonNull) parseBookSource(req.str("sourceJson")) else BookSource()
        val book = parseBook(req.optStr("bookJson"))
        val chapter = parseChapter(req.optStr("chapterJson"))

        if (op == "decodeImage") {
            val bytes = inputBytes ?: return ByteArray(0)
            return LegadoPlatformRegistry.withHost(
                host, source.getKey(), taskId = taskId,
                activeSource = source, activeBook = book, activeChapter = chapter
            ) {
                decodeImageBytes(source, book, chapter, req.str("imageUrl"), bytes, req.bool("isCover", false))
            }
        }

        val ruleUrl = req.str("ruleUrl")
        val baseUrl = req.optStr("baseUrl")?.ifEmpty { null } ?: source.bookSourceUrl
        val decodeImage = req.bool("decodeImage", false)
        val isCover = req.bool("isCover", false)
        val rejectTextContentType = req.bool("rejectTextContentType", false)
        val defaultMax = if (decodeImage) DEFAULT_MAX_IMAGE_BYTES else DEFAULT_MAX_RESOURCE_BYTES
        val maxBytes = req.int("maxBytes", defaultMax).takeIf { it > 0 } ?: defaultMax

        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId,
            activeSource = source, activeBook = book, activeChapter = chapter
        ) {
            var bytes = LegadoEngine.runTrackedBlocking(taskId) {
                val au = AnalyzeUrl(
                    mUrl = ruleUrl,
                    key = req.optStr("key"),
                    page = req.int("page", -1).takeIf { it >= 0 },
                    baseUrl = baseUrl,
                    source = source,
                    ruleData = book,
                    chapter = chapter,
                    infoMap = parseStringMap(req.optStr("infoMapJson"))?.toMutableMap(),
                    coroutineContext = currentCoroutineContext()
                )
                if (au.resolvedUseWebView) {
                    val strResp = au.getStrResponseAwait()
                    (strResp.body ?: "").toByteArray(StandardCharsets.UTF_8)
                } else {
                    au.getByteArrayIfDataUri() ?: au.getResponseAwait().use { resp ->
                        if (resp.code >= 400) throw IllegalStateException("HTTP_STATUS:${resp.code}")
                        if (rejectTextContentType) {
                            val ct = resp.header("Content-Type")?.substringBefore(';')?.trim()?.lowercase(Locale.ROOT).orEmpty()
                            if (ct.startsWith("text/") || ct == "application/json" || ct.contains("html")) {
                                throw IllegalStateException("INVALID_BINARY_CONTENT_TYPE:$ct")
                            }
                        }
                        readBoundedBytes(resp.body, maxBytes)
                    }
                }
            }
            if (decodeImage && bytes.isNotEmpty()) {
                bytes = decodeImageBytes(source, book, chapter, ruleUrl, bytes, isCover)
            }
            bytes
        }
    }

    fun handleFetchJson(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        if ((req.optStr("op") ?: "fetch") == "resolveUrl") {
            return handleResolveUrl(req, host, taskId)
        }
        val source = if (req.has("sourceJson") && !req.get("sourceJson").isJsonNull) parseBookSource(req.str("sourceJson")) else BookSource()
        val book = parseBook(req.optStr("bookJson"))
        val chapter = parseChapter(req.optStr("chapterJson"))
        val ruleUrl = req.str("ruleUrl")
        val baseUrl = req.optStr("baseUrl")?.ifEmpty { null } ?: source.bookSourceUrl
        val decodeImage = req.bool("decodeImage", false)
        val isCover = req.bool("isCover", false)
        val runLoginCheck = req.bool("runLoginCheck", !decodeImage)

        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId,
            activeSource = source, activeBook = book, activeChapter = chapter
        ) {
            val checkJs = if (runLoginCheck) source.loginCheckJs else null
            var respUrl = ""
            var bodyStr = ""
            var rawBytes = ByteArray(0)
            var statusCode = 200
            var respHeaders: Map<String, String> = emptyMap()
            var isRedirect = false
            var resolvedReq: Map<String, Any?> = emptyMap()

            LegadoEngine.runTrackedBlocking(taskId) {
                val au = AnalyzeUrl(
                    mUrl = ruleUrl,
                    key = req.optStr("key"),
                    page = req.int("page", -1).takeIf { it >= 0 },
                    baseUrl = baseUrl,
                    source = source,
                    ruleData = book,
                    chapter = chapter,
                    infoMap = parseStringMap(req.optStr("infoMapJson"))?.toMutableMap(),
                    coroutineContext = currentCoroutineContext()
                )
                resolvedReq = toResolvedRequestMap(au)

                if (au.resolvedUseWebView) {
                    val strResp = EngineCodec.executeWithLoginCheck(au, checkJs) { au.getStrResponseAwait() }
                    bodyStr = strResp.body ?: ""
                    rawBytes = bodyStr.toByteArray(StandardCharsets.UTF_8)
                    respUrl = strResp.url
                    respHeaders = headersToMap(strResp.headers())
                    statusCode = strResp.code()
                    isRedirect = strResp.raw.priorResponse != null
                } else {
                    val dataUriBytes = au.getByteArrayIfDataUri()
                    if (dataUriBytes != null) {
                        rawBytes = dataUriBytes
                        respUrl = au.url
                        bodyStr = if (!decodeImage) ResponseCharsetDecoder.decode(rawBytes, au.resolvedCharset, null) else ""
                    } else {
                        val rawResp = au.getResponseAwait()
                        val maxBytes = req.int("maxBytes", DEFAULT_MAX_IMAGE_BYTES).takeIf { it > 0 } ?: DEFAULT_MAX_IMAGE_BYTES
                        rawBytes = rawResp.use { readBoundedBytes(it.body, maxBytes) }
                        respUrl = rawResp.request.url.toString()
                        respHeaders = headersToMap(rawResp.headers)
                        statusCode = rawResp.code
                        isRedirect = rawResp.priorResponse != null
                        val ctHeader = respHeaders.entries.firstOrNull { it.key.equals("Content-Type", true) }?.value
                        bodyStr = if (!decodeImage) ResponseCharsetDecoder.decode(rawBytes, au.resolvedCharset, ctHeader) else ""
                        if (!checkJs.isNullOrBlank()) {
                            val checked = EngineCodec.executeWithLoginCheck(au, checkJs) { StrResponse(rawResp, bodyStr) }
                            val newBody = checked.body ?: ""
                            if (checked.raw !== rawResp || newBody != bodyStr) {
                                bodyStr = newBody
                                rawBytes = bodyStr.toByteArray(StandardCharsets.UTF_8)
                                respUrl = checked.url
                                respHeaders = headersToMap(checked.headers())
                                statusCode = checked.code()
                                isRedirect = checked.raw.priorResponse != null
                            }
                        }
                    }
                }
            }

            if (decodeImage && rawBytes.isNotEmpty()) {
                rawBytes = decodeImageBytes(source, book, chapter, ruleUrl, rawBytes, isCover)
            }
            val out = LinkedHashMap<String, Any?>()
            out["url"] = respUrl
            out["body"] = bodyStr
            if (rawBytes.isNotEmpty()) out["dataBase64"] = Base64.encodeToString(rawBytes, Base64.NO_WRAP)
            out["statusCode"] = statusCode
            out["headers"] = respHeaders
            out["redirect"] = isRedirect
            out["request"] = resolvedReq
            OUT_GSON.toJson(out)
        }
    }

    private fun handleResolveUrl(req: JsonObject, host: LegadoPlatformPort, taskId: String?): String {
        val source = parseAnyBaseSource(req)
        val book = parseBook(req.optStr("bookJson"))
        val chapter = parseChapter(req.optStr("chapterJson"))
        val isAudio = req.bool("isAudio", false)
        val rawRuleUrl = if (isAudio) extractAudioRuleUrl(req.str("rawContent")) else req.str("ruleUrl")
        if (rawRuleUrl.isEmpty()) return "{}"
        val effBase = req.optStr("baseUrl")?.ifEmpty { null }
            ?: chapter?.getAbsoluteURL()?.ifEmpty { null }
            ?: source.getKey()

        return LegadoPlatformRegistry.withHost(
            host, source.getKey(), taskId = taskId,
            activeSource = source, activeBook = book, activeChapter = chapter
        ) {
            val dto = LegadoEngine.runTrackedBlocking(taskId) {
                val au = AnalyzeUrl(
                    mUrl = rawRuleUrl,
                    key = req.optStr("key"),
                    page = req.int("page", -1).takeIf { it >= 0 },
                    speakText = req.optStr("speakText"),
                    speakSpeed = req.int("speakSpeed", -1).takeIf { it >= 0 },
                    baseUrl = effBase,
                    source = source,
                    ruleData = book,
                    chapter = chapter,
                    infoMap = parseStringMap(req.optStr("infoMapJson"))?.toMutableMap(),
                    coroutineContext = currentCoroutineContext()
                )
                toResolvedRequestMap(au)
            }
            @Suppress("UNCHECKED_CAST")
            val headers = (dto["headers"] as? MutableMap<String, String>) ?: LinkedHashMap()
            val existingKey = headers.keys.firstOrNull { it.equals("cookie", true) }
            val targetUrl = (dto["fullUrl"] as? String)?.ifEmpty { null } ?: (dto["url"] as? String) ?: ""
            val ck = buildRequestCookieHeader(source.getKey(), targetUrl, existingKey?.let { headers[it] })
            if (ck.isNotEmpty()) {
                if (existingKey != null && existingKey != "Cookie") headers.remove(existingKey)
                headers["Cookie"] = ck
            }
            dto["headers"] = headers
            OUT_GSON.toJson(dto)
        }
    }

    private fun extractAudioRuleUrl(rawContent: String?, depth: Int = 0): String {
        val trimmed = rawContent?.trim().orEmpty()
        if (trimmed.isEmpty() || depth > 3) return ""
        val lower = trimmed.lowercase(Locale.ROOT)
        if (lower.startsWith("http://") || lower.startsWith("https://")) return trimmed
        if (lower.startsWith("data:url;base64,") || lower.startsWith("data:text/plain;base64,")) {
            val comma = trimmed.indexOf(',')
            val decoded = runCatching {
                String(Base64.decode(trimmed.substring(comma + 1).trim(), Base64.DEFAULT), StandardCharsets.UTF_8).trim()
            }.getOrNull()
            if (!decoded.isNullOrEmpty()) return extractAudioRuleUrl(decoded, depth + 1)
            return ""
        }
        if (trimmed.contains('<')) {
            val doc = Jsoup.parseBodyFragment(trimmed)
            for (sel in listOf("audio[src]", "audio source[src]", "video[src]", "source[src]", "iframe[src]", "[data-src]", "a[href]")) {
                for (el in doc.select(sel)) {
                    val v = el.attr("src").ifBlank { el.attr("data-src") }.ifBlank { el.attr("href") }.trim()
                    if (v.startsWith("http://", true) || v.startsWith("https://", true)) return v
                    if (v.startsWith("data:", true)) {
                        val nested = extractAudioRuleUrl(v, depth + 1)
                        if (nested.isNotEmpty()) return nested
                    }
                }
            }
        }
        val m = DIRECT_URL_PATTERN.matcher(trimmed)
        if (m.find()) return m.group(1)
        if (trimmed.startsWith("@js:", true) || trimmed.startsWith("<js>", true) || trimmed.contains("{{")) return trimmed
        return ""
    }

    fun decodeImageBytes(
        source: BookSource,
        book: Book?,
        chapter: BookChapter?,
        imageUrl: String,
        imageBytes: ByteArray,
        isCover: Boolean
    ): ByteArray {
        if (ImageUtils.skipDecode(source, isCover)) return imageBytes
        val jsStr = if (isCover) source.coverDecodeJs else source.getContentRule().imageDecode
        if (jsStr.isNullOrBlank()) return imageBytes
        val trimmedJs = jsStr.trim()
        val hasJsWrapper = trimmedJs.startsWith("@js:", true) || trimmedJs.startsWith("<js>", true)
        val taskId = com.leaflow.legado.spi.RequestContext.current()?.taskId
        return LegadoEngine.runTrackedBlocking(taskId) {
            runScriptWithContext {
                if (chapter == null && !hasJsWrapper) {
                    ImageUtils.decode(imageUrl, imageBytes, isCover, source, book) ?: imageBytes
                } else {
                    val out = source.evalJS(unwrapJs(trimmedJs)) {
                        put("book", book)
                        put("chapter", chapter)
                        put("src", imageUrl)
                        put("bytes", imageBytes)
                        put("result", imageBytes)
                    }
                    val unwrapped = if (out is NativeJavaObject) out.unwrap() else out
                    when (unwrapped) {
                        is ByteArray -> unwrapped
                        is InputStream -> unwrapped.use { it.readBytes() }
                        else -> imageBytes
                    }
                }
            }
        }
    }

    // ==================== 2. Binary-Only HttpTTS Synthesis ====================

    fun handleTtsSynthesizeBinary(req: JsonObject, host: LegadoPlatformPort, taskId: String?): ByteArray {
        val tts = parseHttpTts(req.str("httpTtsJson"))
        val speakText = req.str("speakText")
        val speakSpeed = req.int("speakSpeed", 10)
        val maxAttempts = 3
        var lastError: Throwable? = null

        for (attempt in 1..maxAttempts) {
            try {
                return synthesizeOnce(tts, speakText, speakSpeed, host, taskId)
            } catch (e: CancellationException) {
                throw e
            } catch (e: NonRetryableTtsException) {
                throw e.cause ?: e
            } catch (t: Throwable) {
                val msg = t.message.orEmpty()
                val isRetryable = t is java.io.IOException || msg.startsWith("TTS_HTTP_STATUS:") || msg == "TTS_EMPTY_AUDIO"
                if (!isRetryable || attempt >= maxAttempts) throw t
                lastError = t
                LegadoEngine.runTrackedBlocking(taskId) { kotlinx.coroutines.delay(250L * attempt) }
            }
        }
        throw lastError ?: IllegalStateException("HTTP TTS synthesis failed")
    }

    private fun synthesizeOnce(
        tts: io.legado.app.data.entities.HttpTTS,
        speakText: String,
        speakSpeed: Int,
        host: LegadoPlatformPort,
        taskId: String?
    ): ByteArray = LegadoPlatformRegistry.withHost(host, tts.getKey(), taskId = taskId, activeSource = tts) {
        LoginService.ensureDefaultLoginInfo(tts)
        LegadoEngine.runTrackedBlocking(taskId) {
            val analyzeUrl = AnalyzeUrl(
                mUrl = tts.url,
                speakText = speakText,
                speakSpeed = speakSpeed,
                baseUrl = "",
                source = tts,
                readTimeout = 300_000L,
                coroutineContext = currentCoroutineContext()
            )
            val checkJs = tts.loginCheckJs
            val response: Response = kotlin.runCatching {
                analyzeUrl.getResponseAwait().let { resp ->
                    currentCoroutineContext().ensureActive()
                    if (!checkJs.isNullOrBlank()) {
                        val checked = analyzeUrl.evalJS(unwrapJs(checkJs), resp)
                        val unwrapped = if (checked is NativeJavaObject) checked.unwrap() else checked
                        val finalResp = (unwrapped as? Response) ?: resp
                        if (finalResp !== resp) runCatching { resp.close() }
                        finalResp
                    } else resp
                }
            }.getOrElse { throwable ->
                currentCoroutineContext().ensureActive()
                if (throwable is CancellationException) throw throwable
                if (!checkJs.isNullOrBlank()) {
                    val errResponse = analyzeUrl.getErrResponse(throwable)
                    val recovered = try {
                        val checked = analyzeUrl.evalJS(unwrapJs(checkJs), errResponse)
                        val unwrapped = if (checked is NativeJavaObject) checked.unwrap() else checked
                        unwrapped as? Response
                    } catch (_: Throwable) { null }
                    if (recovered != null && recovered !== errResponse) runCatching { errResponse.close() }
                    if (recovered != null && recovered.code != 500) {
                        recovered
                    } else {
                        runCatching { recovered?.close() }
                        runCatching { errResponse.close() }
                        throw throwable
                    }
                } else throw throwable
            }

            response.use { r ->
                val statusCode = r.code
                val rawBytes = try {
                    readBoundedBytes(r.body, DEFAULT_MAX_TTS_BYTES)
                } catch (e: IllegalStateException) {
                    if (e.message?.startsWith("PAYLOAD_TOO_LARGE:") == true) throw NonRetryableTtsException(e)
                    throw e
                }
                val rawCt = r.header("Content-Type").orEmpty()
                if (statusCode !in 200..299) {
                    val preview = ResponseCharsetDecoder.decode(rawBytes, null, rawCt).take(160)
                    val err = IllegalStateException("TTS_HTTP_STATUS:$statusCode${if (preview.isNotEmpty()) ":$preview" else ""}")
                    if (statusCode != 408 && statusCode != 429 && statusCode !in 500..599) throw NonRetryableTtsException(err)
                    throw err
                }
                if (rawBytes.isEmpty()) throw IllegalStateException("TTS_EMPTY_AUDIO")
                val actualCt = rawCt.substringBefore(';').trim()
                val lowerCt = actualCt.lowercase(Locale.ROOT)
                if (lowerCt == "application/json" || lowerCt.startsWith("text/")) {
                    throw NonRetryableTtsException(IllegalStateException("TTS_INVALID_CONTENT_TYPE:$actualCt"))
                }
                val expectedCt = tts.contentType?.trim().orEmpty()
                if (expectedCt.isNotEmpty()) {
                    val matched = runCatching {
                        Pattern.compile(expectedCt, Pattern.CASE_INSENSITIVE).matcher(actualCt).matches()
                    }.getOrDefault(false)
                    if (!matched) {
                        throw NonRetryableTtsException(IllegalStateException("TTS_INVALID_CONTENT_TYPE:$actualCt"))
                    }
                }
                rawBytes
            }
        }
    }
}
