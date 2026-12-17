package com.leaflow.legado.jvm

import com.leaflow.legado.spi.RequestContext
import com.leaflow.legado.spi.TaskCancellationRegistry
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookSource
import io.legado.app.help.CacheManager
import io.legado.app.help.book.ContentProcessor
import io.legado.app.help.http.BackstageWebView
import io.legado.app.help.http.IosSystemProxySelector
import io.legado.app.help.http.newCallStrResponse
import io.legado.app.help.http.okHttpClient
import io.legado.app.help.http.okHttpClientBatch
import io.legado.app.help.source.SourceVerificationHelp
import io.legado.app.utils.ChineseUtils
import io.legado.app.utils.InfoMap
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.async
import kotlinx.coroutines.awaitAll
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.BeforeClass
import org.junit.Test
import java.io.IOException
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.URI
import java.util.concurrent.Callable
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

class ConcurrencyHardeningTest {

    companion object {
        @JvmStatic
        @BeforeClass
        fun setUpJvm() {
            LegadoEngine.initialize(null)
        }
    }

    private open class StubHost : LegadoPlatformPort {
        override fun webViewLoad(requestJson: String): RawPlatformResponse? = null
        override fun presentUiPrompt(kind: String, metaJson: String?, binaryData: ByteArray?): RawPlatformResponse? = null
        override fun webCookies(op: String, payloadJson: String?): String? = null
        override fun platformQuery(op: String, payloadJson: String?): String? = null
        override fun onDomainEvent(topic: String, payloadJson: String?) {}
    }

    @Test
    fun webJsSessionManagerFastAsyncBridgeCallsNeverHangOnCoroutineCallbackRace() {
        val source = BookSource(bookSourceUrl = "https://wjs-race.test", bookSourceName = "WjsRace")
        val openHost = StubHost()
        val liveHost = object : StubHost() {
            val cookieOps = AtomicInteger(0)
            override fun webCookies(op: String, payloadJson: String?): String? {
                cookieOps.incrementAndGet()
                return ""
            }
        }

        val session = LegadoPlatformRegistry.withHost(openHost, sourceKey = source.getKey()) {
            WebJsSessionManager.open(source, Book(), null, source.bookSourceUrl, "<html></html>")
        }
        try {
            // Hammer fast async op `encryptBase64Await` 100 times across multiple threads to catch Coroutine.async race.
            val pool = Executors.newFixedThreadPool(4)
            try {
                val futures = (0 until 100).map { i ->
                    pool.submit(Callable {
                        val plain = "payload-$i"
                        WebJsSessionManager.executeBridgeCall(
                            session = session,
                            funName = "encryptBase64Await",
                            args = arrayOf("AES/ECB/PKCS5Padding", "1234567890123456", null, plain),
                            script = null,
                            host = liveHost,
                            taskId = "wjs-fast-$i"
                        ) { _, _, _ -> null }
                    })
                }
                for (f in futures) {
                    val res = f.get(10, TimeUnit.SECONDS)
                    assertEquals("Expected fast async op to succeed without 60s hang: $res", true, res["ok"])
                    assertTrue((res["value"] as? String).orEmpty().isNotBlank())
                }
            } finally {
                pool.shutdownNow()
            }
        } finally {
            WebJsSessionManager.close(session.id)
        }
    }

    @Test
    fun contentProcessorAndInfoMapSurviveConcurrentStressWithoutCorruption() {
        val pool = Executors.newFixedThreadPool(8)
        val infoMap = InfoMap("https://concurrent-infomap.test")
        try {
            val tasks = (0 until 64).map { idx ->
                pool.submit(Callable {
                    val book = Book(name = "Book${idx % 6}", origin = "https://src-${idx % 4}.test")
                    val proc = ContentProcessor.get(book)
                    assertNotNull(proc)
                    if (idx % 5 == 0) {
                        ContentProcessor.upReplaceRules()
                    } else {
                        proc.getTitleReplaceRules()
                        proc.getContentReplaceRules()
                    }
                    infoMap["k${idx % 8}"] = "v$idx"
                    infoMap.get()
                    if (idx % 9 == 0) {
                        infoMap.save(60, true)
                        infoMap.saveNow()
                    }
                    true
                })
            }
            for (t in tasks) {
                assertTrue(t.get(10, TimeUnit.SECONDS))
            }
        } finally {
            pool.shutdownNow()
        }
    }

    @Test
    fun sourceVerificationLockIsCancellableWhenWaitingBehindActiveVerification() {
        val source = BookSource(bookSourceUrl = "https://verify-cancel.test", bookSourceName = "VerifyCancel")
        val firstEnteredUi = CountDownLatch(1)
        val releaseFirstUi = CountDownLatch(1)
        val blockingHost = object : StubHost() {
            override fun presentUiPrompt(kind: String, metaJson: String?, binaryData: ByteArray?): RawPlatformResponse {
                firstEnteredUi.countDown()
                releaseFirstUi.await(5, TimeUnit.SECONDS)
                return RawPlatformResponse(url = "https://verify-cancel.test", body = "ok", statusCode = 200)
            }
        }

        val pool = Executors.newFixedThreadPool(2)
        try {
            val firstFuture = pool.submit(Callable {
                LegadoPlatformRegistry.withHost(blockingHost, sourceKey = source.getKey(), taskId = "verify-first") {
                    SourceVerificationHelp.getVerificationResult(
                        source = source,
                        url = "https://verify-cancel.test/captcha",
                        title = "Verify",
                        useBrowser = false
                    )
                }
            })

            assertTrue("First verification should enter host UI prompt", firstEnteredUi.await(3, TimeUnit.SECONDS))

            val secondTaskId = "verify-second-cancelled"
            val secondError = AtomicReference<Throwable?>(null)
            val secondStarted = CountDownLatch(1)
            val secondFuture = pool.submit(Callable {
                secondStarted.countDown()
                try {
                    LegadoPlatformRegistry.withHost(blockingHost, sourceKey = source.getKey(), taskId = secondTaskId) {
                        SourceVerificationHelp.getVerificationResult(
                            source = source,
                            url = "https://verify-cancel.test/captcha",
                            title = "Verify2",
                            useBrowser = false
                        )
                    }
                } catch (t: Throwable) {
                    secondError.set(t)
                }
            })

            assertTrue(secondStarted.await(2, TimeUnit.SECONDS))
            Thread.sleep(150)
            LegadoEngine.cancelTask(secondTaskId)

            // Second waiter must abort quickly via CancellationException while first is STILL holding the lock!
            secondFuture.get(2, TimeUnit.SECONDS)
            assertTrue(
                "Cancelled waiter should throw CancellationException, got: ${secondError.get()}",
                secondError.get() is CancellationException
            )
            assertFalse("First verification should still be waiting", firstFuture.isDone)

            releaseFirstUi.countDown()
            val firstResult = firstFuture.get(3, TimeUnit.SECONDS)
            assertEquals("ok", firstResult.second)
        } finally {
            releaseFirstUi.countDown()
            pool.shutdownNow()
        }
    }

    @Test
    fun taskCancellationRegistryInterruptsBlockingHookImmediately() {
        val taskId = "cancel-hook-test-${System.nanoTime()}"
        val entered = CountDownLatch(1)
        val hookFired = AtomicBoolean(false)
        val blocked = CountDownLatch(1)

        val pool = Executors.newSingleThreadExecutor()
        try {
            val future = pool.submit(Callable {
                LegadoPlatformRegistry.withHost(StubHost(), taskId = taskId) {
                    TaskCancellationRegistry.withCurrentTaskCancelHook({
                        hookFired.set(true)
                        blocked.countDown()
                    }) {
                        entered.countDown()
                        blocked.await(5, TimeUnit.SECONDS)
                        TaskCancellationRegistry.checkCurrentTaskCancelled()
                    }
                }
            })

            assertTrue("Worker should enter cancel-hooked block", entered.await(2, TimeUnit.SECONDS))
            LegadoEngine.cancelTask(taskId)
            val err = runCatching { future.get(2, TimeUnit.SECONDS) }.exceptionOrNull()
            assertTrue("Cancel hook must be invoked immediately", hookFired.get())
            assertTrue(
                "Cancelled task should unwind with CancellationException, got: $err",
                err?.cause is CancellationException || err is CancellationException
            )
        } finally {
            blocked.countDown()
            pool.shutdownNow()
        }
    }

    @Test
    fun webviewResultIsIsolatedPerRequestContextAcrossConcurrentThreads() {
        val pool = Executors.newFixedThreadPool(4)
        val barrier = CountDownLatch(4)
        try {
            val futures = (0 until 4).map { idx ->
                pool.submit(Callable {
                    val expected = "webview-res-$idx"
                    LegadoPlatformRegistry.withHost(StubHost(), taskId = "wv-iso-$idx") {
                        RequestContext.current()?.webviewResult?.set(expected)
                        barrier.countDown()
                        assertTrue(barrier.await(3, TimeUnit.SECONDS))
                        val observed = CacheManager.getFromMemory("webview_result")
                        assertEquals(expected, observed)
                        true
                    }
                })
            }
            for (f in futures) {
                assertTrue(f.get(5, TimeUnit.SECONDS))
            }
        } finally {
            pool.shutdownNow()
        }
    }

    @Test
    fun iosSystemProxySelectorConnectFailedEvictsMatchingHostEntry() {
        val pacServer = com.sun.net.httpserver.HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        pacServer.createContext("/proxy.pac") { exchange ->
            val bytes = "function FindProxyForURL(u,h){return 'PROXY 127.0.0.1:8888';}".toByteArray()
            exchange.sendResponseHeaders(200, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
        pacServer.start()
        try {
            val pacUrl = "http://127.0.0.1:${pacServer.address.port}/proxy.pac"
            val proxyAddr = InetSocketAddress.createUnresolved("127.0.0.1", 8888)
            val proxy = Proxy(Proxy.Type.HTTP, proxyAddr)
            val host = object : StubHost() {
                val evalCount = AtomicInteger(0)
                override fun platformQuery(op: String, payloadJson: String?): String? {
                    return when (op) {
                        "deviceInfo" -> """{"pacUrl":"$pacUrl"}"""
                        "evalPac" -> {
                            evalCount.incrementAndGet()
                            """[{"type":"http","host":"127.0.0.1","port":8888}]"""
                        }
                        else -> null
                    }
                }
            }
            LegadoPlatformRegistry.withHost(host, taskId = "proxy-evict-test") {
                IosSystemProxySelector.invalidateCache()
                val uri = URI.create("https://proxy-evict.example.com/path")
                val first = IosSystemProxySelector.select(uri)
                assertEquals(listOf(proxy), first)
                val countAfterFirst = host.evalCount.get()
                assertEquals(1, countAfterFirst)

                // Cached lookup should not re-evaluate PAC
                assertEquals(listOf(proxy), IosSystemProxySelector.select(uri))
                assertEquals(countAfterFirst, host.evalCount.get())

                // connectFailed must match `|proxy-evict.example.com|` and evict pacHostCache entry
                IosSystemProxySelector.connectFailed(uri, proxyAddr, IOException("refused"))
                assertEquals(listOf(proxy), IosSystemProxySelector.select(uri))
                assertEquals(
                    "connectFailed should evict cached PAC proxy entry for host",
                    countAfterFirst + 1,
                    host.evalCount.get()
                )
            }
        } finally {
            pacServer.stop(0)
            IosSystemProxySelector.invalidateCache()
        }
    }

    @Test
    fun chineseUtilsConcurrentFirstAccessIsThreadSafe() {
        val pool = Executors.newFixedThreadPool(6)
        try {
            val futures = (0 until 24).map { idx ->
                pool.submit(Callable {
                    val out = if (idx % 2 == 0) ChineseUtils.t2s("繁體中文測試") else ChineseUtils.s2t("简体中文测试")
                    assertTrue(out.isNotEmpty())
                    true
                })
            }
            for (f in futures) {
                assertTrue(f.get(10, TimeUnit.SECONDS))
            }
        } finally {
            pool.shutdownNow()
        }
    }

    @Test
    fun batchHttpSaturationDoesNotStarveInteractiveOkHttpClient() {
        val server = com.sun.net.httpserver.HttpServer.create(InetSocketAddress("127.0.0.1", 0), 32)
        server.executor = Executors.newCachedThreadPool()
        val releaseSlow = CountDownLatch(1)
        val slowEntered = CountDownLatch(2)
        server.createContext("/slow") { exchange ->
            slowEntered.countDown()
            releaseSlow.await(5, TimeUnit.SECONDS)
            val bytes = "slow-ok".toByteArray()
            exchange.sendResponseHeaders(200, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
        server.createContext("/fast") { exchange ->
            val bytes = "interactive-ok".toByteArray()
            exchange.sendResponseHeaders(200, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
        server.start()
        val baseUrl = "http://127.0.0.1:${server.address.port}"
        try {
            runBlocking {
                // Saturate okHttpClientBatch with 16 concurrent slow requests
                val batchJobs = (0 until 16).map { i ->
                    launch(Dispatchers.IO) {
                        runCatching {
                            okHttpClientBatch.newCallStrResponse { url("$baseUrl/slow?i=$i") }
                        }
                    }
                }
                assertTrue("Expected batch requests to hit slow endpoint", slowEntered.await(3, TimeUnit.SECONDS))

                // Interactive client has a physically isolated Dispatcher and must complete immediately
                val t0 = System.nanoTime()
                val interactiveResp = okHttpClient.newCallStrResponse { url("$baseUrl/fast") }
                val elapsedMs = (System.nanoTime() - t0) / 1_000_000L
                assertEquals("interactive-ok", interactiveResp.body)
                assertTrue("Interactive HTTP must not be starved by batch saturation (took ${elapsedMs}ms)", elapsedMs < 1_000L)

                releaseSlow.countDown()
                batchJobs.forEach { it.cancel() }
            }
        } finally {
            releaseSlow.countDown()
            server.stop(0)
        }
    }

    @Test
    fun responseBodyTextCapsOversizedPayloadAndCancellationClosesSlowBody() {
        val server = com.sun.net.httpserver.HttpServer.create(InetSocketAddress("127.0.0.1", 0), 8)
        server.executor = Executors.newCachedThreadPool()
        val trickleStarted = CountDownLatch(1)
        server.createContext("/huge") { exchange ->
            val totalBytes = 10 * 1024 * 1024
            val chunk = ByteArray(64 * 1024) { 'A'.code.toByte() }
            exchange.responseHeaders.add("Content-Type", "text/plain; charset=utf-8")
            exchange.sendResponseHeaders(200, totalBytes.toLong())
            runCatching {
                exchange.responseBody.use { out ->
                    var written = 0
                    while (written < totalBytes) {
                        val n = minOf(chunk.size, totalBytes - written)
                        out.write(chunk, 0, n)
                        written += n
                    }
                }
            }
        }
        server.createContext("/trickle") { exchange ->
            exchange.responseHeaders.add("Content-Type", "text/plain; charset=utf-8")
            exchange.sendResponseHeaders(200, 0)
            trickleStarted.countDown()
            runCatching {
                exchange.responseBody.use { out ->
                    repeat(50) {
                        out.write("chunk\n".toByteArray())
                        out.flush()
                        Thread.sleep(200)
                    }
                }
            }
        }
        server.start()
        val baseUrl = "http://127.0.0.1:${server.address.port}"
        try {
            runBlocking {
                // 1. 10MB body must be rejected immediately with IOException before allocating > 8MB
                val hugeErr = runCatching {
                    okHttpClientBatch.newCallStrResponse { url("$baseUrl/huge") }
                }.exceptionOrNull()
                assertTrue(
                    "Expected IOException rejecting >8MB response body, got $hugeErr",
                    hugeErr is IOException && (hugeErr.message?.contains("too large") == true)
                )

                // 2. Cancelling a coroutine reading a slow trickle body must close response and unwind promptly
                val t0 = System.nanoTime()
                val job = launch(Dispatchers.IO) {
                    okHttpClientBatch.newCallStrResponse { url("$baseUrl/trickle") }
                }
                assertTrue("Trickle endpoint should start", trickleStarted.await(3, TimeUnit.SECONDS))
                delay(150)
                job.cancel()
                job.join()
                val cancelElapsedMs = (System.nanoTime() - t0) / 1_000_000L
                assertTrue("Slow trickle body cancellation must unwind promptly (took ${cancelElapsedMs}ms)", cancelElapsedMs < 2_000L)
            }
        } finally {
            server.stop(0)
        }
    }

    @OptIn(ExperimentalCoroutinesApi::class)
    @Test
    fun batchWebViewSemaphoreSerializesBatchWebViewWithoutStarvingHttpWorkers() {
        val activeWebViews = AtomicInteger(0)
        val maxObservedWebViews = AtomicInteger(0)
        val host = object : StubHost() {
            override fun webViewLoad(requestJson: String): RawPlatformResponse {
                val now = activeWebViews.incrementAndGet()
                maxObservedWebViews.accumulateAndGet(now, ::maxOf)
                try {
                    Thread.sleep(150)
                    return RawPlatformResponse(url = "https://wv.test", body = "<html>ok</html>", statusCode = 200)
                } finally {
                    activeWebViews.decrementAndGet()
                }
            }
        }
        val limited = Dispatchers.IO.limitedParallelism(6)
        runBlocking {
            val batchCtx = RequestContext(taskId = "batch-wv-sem", isBatchMode = true, host = host)
            withContext(limited + batchCtx) {
                // Launch 6 batch WebView calls simultaneously on a 6-worker dispatcher
                val webViewJobs = (0 until 6).map { idx ->
                    async {
                        BackstageWebView(url = "https://wv.test/$idx").getStrResponse()
                    }
                }
                // Immediately launch 2 non-WebView tasks on the SAME 6-worker dispatcher
                val fastStart = System.nanoTime()
                val fastResults = (0 until 2).map { idx ->
                    async {
                        delay(10)
                        "fast-$idx"
                    }
                }.awaitAll()
                val fastElapsedMs = (System.nanoTime() - fastStart) / 1_000_000L

                assertEquals(listOf("fast-0", "fast-1"), fastResults)
                assertTrue(
                    "Non-WebView work on shared 6-worker pool must not starve behind 6 batch WebViews (took ${fastElapsedMs}ms)",
                    fastElapsedMs < 400L
                )

                val responses = webViewJobs.awaitAll()
                assertEquals(6, responses.size)
                assertEquals("Batch WebView semaphore must serialize to max 1 concurrent JNI call", 1, maxObservedWebViews.get())
            }
        }
    }
}
