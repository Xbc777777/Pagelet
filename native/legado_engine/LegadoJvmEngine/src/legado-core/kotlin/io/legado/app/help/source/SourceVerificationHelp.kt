package io.legado.app.help.source

import com.leaflow.legado.jvm.LegadoEngine
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.spi.RequestContext
import io.legado.app.data.entities.BaseSource
import io.legado.app.exception.NoStackTraceException
import io.legado.app.help.CacheManager
import io.legado.app.help.http.CookieStore
import io.legado.app.help.webView.WebJsExtensions
import io.legado.app.model.analyzeRule.AnalyzeUrl
import io.legado.app.utils.isMainThread
import kotlinx.coroutines.CancellationException
import java.util.concurrent.TimeUnit
import java.util.concurrent.locks.ReentrantLock

/**
 * 源验证 — LEAFLOW-SEAM: Direct synchronous bridge to LegadoPlatformPort (zero fake Activity/Intent/LockSupport.parkNanos).
 * Uses cancellable ReentrantLock polling instead of uninterruptible `@Synchronized` so cancelled tasks release LegadoIO permits immediately.
 */
object SourceVerificationHelp {

    private val verificationLock = ReentrantLock(true)

    private fun getVerificationResultKey(sourceKey: String) = "${sourceKey.ifBlank { "__default__" }}_verificationResult"

    private fun acquireCancellableLock(taskId: String?) {
        while (true) {
            if (Thread.currentThread().isInterrupted || (taskId != null && LegadoEngine.isTaskCancelled(taskId))) {
                throw CancellationException("Verification cancelled while waiting for lock")
            }
            try {
                if (verificationLock.tryLock(100, TimeUnit.MILLISECONDS)) {
                    if (Thread.currentThread().isInterrupted || (taskId != null && LegadoEngine.isTaskCancelled(taskId))) {
                        verificationLock.unlock()
                        throw CancellationException("Verification cancelled after acquiring lock")
                    }
                    return
                }
            } catch (ie: InterruptedException) {
                Thread.currentThread().interrupt()
                throw CancellationException("Verification interrupted while waiting for lock")
            }
        }
    }

    fun getVerificationResult(
        source: BaseSource?,
        url: String,
        title: String,
        useBrowser: Boolean,
        refetchAfterSuccess: Boolean = true,
        html: String? = null
    ): Pair<String, String> {
        source
            ?: throw NoStackTraceException("getVerificationResult parameter source cannot be null")
        require(url.length < 64 * 1024) { "getVerificationResult parameter url too long" }
        check(!isMainThread) { "getVerificationResult must be called on a background thread" }

        val taskId = RequestContext.current()?.taskId
        acquireCancellableLock(taskId)
        try {
            val sourceKey = source.getKey()
            clearResult(sourceKey)

            if (!useBrowser) {
                val code = try {
                    LegadoPlatformRegistry.activeHost().getVerificationCode(url).trim()
                } catch (ce: CancellationException) {
                    throw ce
                } catch (_: Throwable) {
                    ""
                }
                if (code.isEmpty()) throw NoStackTraceException("验证结果为空")
                return url to code
            }

            val resolved = runInteractiveBrowser(
                source = source,
                url = url,
                title = title,
                awaitResult = true,
                refetchAfterSuccess = refetchAfterSuccess,
                html = html
            )
            if (resolved.second.isEmpty()) throw NoStackTraceException("验证结果为空")
            return resolved
        } finally {
            verificationLock.unlock()
        }
    }

    fun startBrowser(
        source: BaseSource?,
        url: String,
        title: String,
        saveResult: Boolean? = false,
        refetchAfterSuccess: Boolean? = true,
        html: String? = null
    ) {
        source ?: throw NoStackTraceException("startBrowser parameter source cannot be null")
        require(url.length < 64 * 1024) { "startBrowser parameter url too long" }
        runInteractiveBrowser(
            source = source,
            url = url,
            title = title,
            awaitResult = saveResult == true,
            refetchAfterSuccess = refetchAfterSuccess != false,
            html = html
        )
    }

    private fun runInteractiveBrowser(
        source: BaseSource,
        url: String,
        title: String,
        awaitResult: Boolean,
        refetchAfterSuccess: Boolean,
        html: String?
    ): Pair<String, String> {
        val ctx = RequestContext.current()
        val sourceKey = source.getKey()
        val baseUrl = sourceKey.takeIf { it.startsWith("http", ignoreCase = true) } ?: ""
        var resolvedUrl = url
        var headers: Map<String, String>? = null
        var method: String? = null
        var body: String? = null
        if (url.isNotBlank()) {
            try {
                val au = AnalyzeUrl(
                    mUrl = url,
                    baseUrl = baseUrl,
                    source = source,
                    ruleData = ctx?.activeBook,
                    chapter = ctx?.activeChapter,
                    coroutineContext = LegadoPlatformRegistry.coroutineContext()
                )
                if (au.url.isNotBlank()) resolvedUrl = au.url
                if (au.headerMap.isNotEmpty()) headers = HashMap(au.headerMap)
                method = au.resolvedMethod.name
                body = au.resolvedBody
            } catch (_: Throwable) {
            }
        }
        val jsInjection = if (!html.isNullOrEmpty()) WebJsExtensions.JS_INJECTION2 else WebJsExtensions.JS_INJECTION
        val host = LegadoPlatformRegistry.activeHost()
        if (!awaitResult) {
            host.startBrowser(
                url = resolvedUrl,
                title = title,
                html = html,
                headers = headers,
                method = method,
                body = body,
                jsInjection = jsInjection
            )
            return resolvedUrl to ""
        }

        val resp = try {
            host.startBrowserAwait(
                url = resolvedUrl,
                title = title,
                refetchAfterSuccess = refetchAfterSuccess,
                html = html,
                headers = headers,
                method = method,
                body = body,
                jsInjection = jsInjection
            )
        } catch (ce: CancellationException) {
            throw ce
        } catch (_: Throwable) {
            null
        } ?: return resolvedUrl to ""

        val finalUrl = resp.url.ifBlank { resolvedUrl }
        val returnedCookies = resp.cookieHeader?.trim().orEmpty()
        if (returnedCookies.isNotEmpty()) {
            val cookieTarget = if (finalUrl.startsWith("http", ignoreCase = true)) finalUrl else sourceKey
            if (cookieTarget.isNotBlank()) {
                CookieStore.replaceCookie(cookieTarget, returnedCookies)
            }
        }

        var responseBody = resp.body
        if (responseBody.isEmpty() && returnedCookies.isEmpty() && resp.statusCode == 0) {
            return finalUrl to ""
        }
        if (refetchAfterSuccess && finalUrl.startsWith("http", ignoreCase = true)) {
            try {
                val refetched = LegadoEngine.runTrackedBlocking(ctx?.taskId) {
                    AnalyzeUrl(
                        mUrl = finalUrl,
                        baseUrl = baseUrl,
                        source = source,
                        ruleData = ctx?.activeBook,
                        chapter = ctx?.activeChapter,
                        coroutineContext = kotlin.coroutines.coroutineContext
                    ).getStrResponseAwait(useWebView = false)
                }.body
                if (!refetched.isNullOrEmpty()) responseBody = refetched
            } catch (ce: CancellationException) {
                throw ce
            } catch (_: Throwable) {
            }
        }
        return finalUrl to responseBody
    }

    fun checkResult(sourceKey: String) {}

    fun setResult(sourceKey: String, result: String, url: String = "") {
        CacheManager.putMemory(getVerificationResultKey(sourceKey), (url to result))
    }

    fun getResult(sourceKey: String): Pair<String, String>? {
        val pair = CacheManager.getFromMemory(getVerificationResultKey(sourceKey)) as? Pair<*, *>
            ?: return null
        if (pair.first is String && pair.second is String) {
            return pair.first as String to pair.second as String
        }
        return null
    }

    fun clearResult(sourceKey: String) {
        CacheManager.delete(getVerificationResultKey(sourceKey))
    }
}
