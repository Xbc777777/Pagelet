@file:Suppress("unused", "UNUSED_PARAMETER")

package io.legado.app.help.http

import com.google.gson.GsonBuilder
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.spi.RequestContext
import io.legado.app.help.CacheManager
import io.legado.app.help.webView.WebJsExtensions
import io.legado.app.utils.NetworkUtils
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.sync.Semaphore
import kotlinx.coroutines.sync.withPermit
import kotlinx.coroutines.withTimeout
import okhttp3.Headers
import okhttp3.MediaType.Companion.toMediaTypeOrNull
import okhttp3.Protocol
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody.Companion.toResponseBody
import java.io.IOException

private val WEBVIEW_GSON = GsonBuilder().disableHtmlEscaping().create()

/**
 * Pure stateless headless WKWebView bridge delegating to LegadoPlatformPort.webViewLoad(requestJson).
 *
 * - JVM manages WebJsSession lifecycle itself (zero Swift-side openWebJsSession/closeWebJsSession re-entrant JNI).
 * - Passes a clean typed JSON request envelope (zero X-Legado-WebJs-* fake HTTP header tunneling).
 */
class BackstageWebView(
    private val url: String? = null,
    private val html: String? = null,
    private val encode: String? = null,
    private val tag: String? = null,
    private val headerMap: Map<String, String>? = null,
    private val sourceRegex: String? = null,
    private val overrideUrlRegex: String? = null,
    private val javaScript: String? = null,
    private val delayTime: Long = 0,
    private val cacheFirst: Boolean = false,
    private val timeout: Long? = null,
    private val result: Any? = null,
    private val isRule: Boolean = false
) {
    companion object {
        private const val BATCH_MAX_TIMEOUT_MS = 12_000L

        // Non-blocking JVM suspending gate for batch WebView loads: waiting coroutines suspend
        // without occupying OS threads so pure-HTTP batch sources continue at full speed.
        private val batchWebViewSemaphore = Semaphore(permits = 1)

        // Hook wired by LegadoEngine facade so compat layer stays decoupled from facade package
        @Volatile
        var webJsSessionOpener: ((sourceKey: String?, baseUrl: String?, content: String?) -> String?)? = null
        @Volatile
        var webJsSessionCloser: ((sessionId: String) -> Unit)? = null
    }

    private fun safeRequest(candidate: String): Request =
        try {
            Request.Builder().url(candidate).build()
        } catch (_: Throwable) {
            Request.Builder().url("http://localhost/").build()
        }

    suspend fun getStrResponse(): StrResponse {
        currentCoroutineContext().ensureActive()
        val host = LegadoPlatformRegistry.activeHost()
        val effectiveHeaders = LinkedHashMap<String, String>()
        if (headerMap != null) effectiveHeaders.putAll(headerMap)

        val sourceKey = tag?.takeIf { it.isNotBlank() } ?: LegadoPlatformRegistry.activeSourceKey()
        val targetHttpUrl = url?.takeIf { it.startsWith("http", ignoreCase = true) }
        var storedCookie = ""
        if (!sourceKey.isNullOrBlank()) {
            val srcCk = CookieStore.getCookie(sourceKey)
            if (srcCk.isNotEmpty()) storedCookie = srcCk
        }
        if (targetHttpUrl != null) {
            val urlCk = CookieStore.getCookie(targetHttpUrl)
            if (urlCk.isNotEmpty()) {
                storedCookie = CookieManager.mergeCookies(storedCookie, urlCk).orEmpty()
            }
        }
        if (storedCookie.isNotEmpty()) {
            val existingKey = effectiveHeaders.keys.firstOrNull { it.equals("Cookie", ignoreCase = true) }
            if (existingKey == null) {
                effectiveHeaders["Cookie"] = storedCookie
            } else {
                effectiveHeaders[existingKey] = CookieManager.mergeCookies(storedCookie, effectiveHeaders[existingKey]).orEmpty()
            }
        }

        val ruleResultStr = result?.toString()
        val sessionContent = html?.takeIf { it.isNotEmpty() } ?: ruleResultStr
        val sessionId = if (isRule) {
            webJsSessionOpener?.invoke(sourceKey, url, sessionContent)
        } else null

        val reqCtx = RequestContext.current()
        val isBatch = reqCtx?.isBatchMode == true
        val effectiveTaskId = reqCtx?.effectiveCancelTaskId
        val effectiveDelayMs = if (javaScript == null && delayTime == 0L) 900L else delayTime
        val requestedTimeoutMs = timeout?.takeIf { it > 0 } ?: 60_000L
        val effectiveTimeoutMs = if (isBatch) minOf(requestedTimeoutMs, BATCH_MAX_TIMEOUT_MS) else requestedTimeoutMs

        val reqObj = LinkedHashMap<String, Any?>()
        reqObj["url"] = url
        reqObj["html"] = html
        reqObj["encode"] = encode
        reqObj["headers"] = effectiveHeaders
        reqObj["webJs"] = javaScript
        reqObj["sourceRegex"] = sourceRegex
        reqObj["overrideUrlRegex"] = overrideUrlRegex
        reqObj["delayMs"] = effectiveDelayMs
        reqObj["timeoutMs"] = effectiveTimeoutMs
        reqObj["cacheFirst"] = cacheFirst
        reqObj["sourceKey"] = sourceKey
        reqObj["isRule"] = isRule
        reqObj["isBatch"] = isBatch
        if (!effectiveTaskId.isNullOrEmpty()) {
            reqObj["_leaflowTaskId"] = effectiveTaskId
        }
        if (isRule) {
            reqObj["sessionId"] = sessionId
            reqObj["ruleResult"] = ruleResultStr ?: ""
            reqObj["ruleResultJson"] = WEBVIEW_GSON.toJson(ruleResultStr ?: "")
            reqObj["webJsConfig"] = mapOf(
                "upstreamInjection" to WebJsExtensions.JS_INJECTION,
                "nameJava" to WebJsExtensions.nameJava,
                "nameSource" to WebJsExtensions.nameSource,
                "nameCache" to WebJsExtensions.nameCache,
                "resultFn" to WebJsExtensions.JSBridgeResult
            )
        }

        val prevWebviewResult = reqCtx?.webviewResult?.get()
        if (isRule && result != null) {
            // Request-scoped storage (checked first by CacheManager.getFromMemory("webview_result"))
            // so concurrent `<webjs>` loads NEVER overwrite each other's `"webview_result"`.
            if (reqCtx != null) {
                reqCtx.webviewResult.set(result)
            } else {
                CacheManager.putMemory("webview_result", result)
            }
        }
        val requestJson = WEBVIEW_GSON.toJson(reqObj)
        val invokeBlockingLoad: suspend () -> com.leaflow.legado.jvm.RawPlatformResponse? = {
            withTimeout(effectiveTimeoutMs + 5_000L) {
                com.leaflow.legado.spi.TaskCancellationRegistry.withImmediateCancelHook({
                    if (!effectiveTaskId.isNullOrEmpty()) {
                        runCatching { host.onDomainEvent("cancelSubTask", effectiveTaskId) }
                    }
                }) {
                    host.webViewLoad(requestJson)
                }
            }
        }
        val raw = try {
            if (isBatch) {
                batchWebViewSemaphore.withPermit {
                    currentCoroutineContext().ensureActive()
                    invokeBlockingLoad()
                }
            } else {
                invokeBlockingLoad()
            }
        } finally {
            if (isRule && result != null) {
                RequestContext.current()?.webviewResult?.set(prevWebviewResult)
            }
            if (!sessionId.isNullOrEmpty()) {
                webJsSessionCloser?.invoke(sessionId)
            }
        }
        currentCoroutineContext().ensureActive()
        if (raw == null) {
            throw IOException("WebView load failed or timed out for ${url ?: "localHtml"}")
        }

        val finalUrl = raw.url.ifEmpty { url ?: "" }
        val bodyStr = raw.body
        val wbCookie = raw.cookieHeader?.trim().orEmpty()
        if (wbCookie.isNotEmpty()) {
            val targetDomain = NetworkUtils.getSubDomainOrNull(finalUrl) ?: finalUrl
            if (targetDomain.isNotEmpty()) {
                CookieStore.replaceCookie(targetDomain, wbCookie)
            }
            if (!tag.isNullOrEmpty()) {
                CookieStore.replaceCookie(tag, wbCookie)
            }
        }
        LegadoPlatformRegistry.recordLastRawResponse(bodyStr)

        val origUrl = if (!url.isNullOrEmpty() && url.startsWith("http", true)) url else "https://legado.local/"
        val reqUrl = if (finalUrl.startsWith("http", true)) finalUrl else origUrl
        val req = safeRequest(reqUrl)

        val respHeadersBuilder = Headers.Builder()
        raw.headers.forEach { (k, v) ->
            try { respHeadersBuilder.addUnsafeNonAscii(k, v) } catch (_: Throwable) {}
        }

        val prior = if (raw.isRedirect && origUrl != reqUrl) {
            Response.Builder()
                .request(safeRequest(origUrl))
                .protocol(Protocol.HTTP_1_1)
                .code(302)
                .message("Found")
                .build()
        } else null

        val resp = Response.Builder()
            .request(req)
            .protocol(Protocol.HTTP_1_1)
            .code(raw.statusCode.takeIf { it > 0 } ?: 200)
            .message("OK")
            .headers(respHeadersBuilder.build())
            .body(bodyStr.toResponseBody("text/html; charset=utf-8".toMediaTypeOrNull()))
            .priorResponse(prior)
            .build()
        return StrResponse(resp, bodyStr)
    }
}
