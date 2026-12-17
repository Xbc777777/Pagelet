package com.leaflow.legado.jvm

import com.google.gson.Gson
import com.google.gson.JsonParser
import com.sun.net.httpserver.HttpServer
import io.legado.app.help.CacheManager
import kotlinx.coroutines.CancellationException
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.net.InetSocketAddress
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicReference

/**
 * Parity verification for Clean Architecture v3 `source.debug` (1:1 upstream `Debug.kt` +
 * `CheckSourceService.kt` kernel) and batch `evictCacheKeys` runtime control.
 */
class SourceDebugAndCheckParityTest {
    private val gson = Gson()

    private class RecordingHost : LegadoPlatformPort {
        val events = CopyOnWriteArrayList<Pair<String, String?>>()

        override fun deviceInfo(): DeviceInfo = DeviceInfo(
            androidId = "debug-parity-id",
            userAgent = "LeaflowDebugTestUA/1.0"
        )

        override fun onDomainEvent(topic: String, payloadJson: String?) {
            events.add(topic to payloadJson)
        }

        fun debugEvents(): List<Triple<Int, Long, String>> = events
            .filter { it.first == "sourceDebug" && !it.second.isNullOrBlank() }
            .map {
                val obj = JsonParser.parseString(it.second).asJsonObject
                Triple(obj.get("state").asInt, obj.get("elapsedMs").asLong, obj.get("msg").asString)
            }

        fun checkMessages(): List<String> = events
            .filter { it.first == "sourceCheck" && !it.second.isNullOrBlank() }
            .map { JsonParser.parseString(it.second).asJsonObject.get("message").asString }
    }

    @Before
    fun setup() {
        val dir = Files.createTempDirectory("legado-source-debug-test").toFile()
        LegadoEngine.initialize(dir.absolutePath)
        LegadoEngine.trimMemory()
    }

    private fun startFixtureServer(
        slowPath: String? = null,
        slowDelayMs: Long = 0L,
        emptySearch: Boolean = false,
        emptyExplore: Boolean = false,
        emptyToc: Boolean = false,
        emptyContent: Boolean = false
    ): Pair<HttpServer, String> {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val baseUrl = "http://127.0.0.1:${server.address.port}"

        fun replyHtml(ex: com.sun.net.httpserver.HttpExchange, html: String) {
            val bytes = html.toByteArray(StandardCharsets.UTF_8)
            ex.responseHeaders.add("Content-Type", "text/html; charset=utf-8")
            ex.sendResponseHeaders(200, bytes.size.toLong())
            ex.responseBody.use { it.write(bytes) }
        }

        server.createContext("/search") { ex ->
            if (slowPath == "/search" && slowDelayMs > 0) Thread.sleep(slowDelayMs)
            val html = if (emptySearch) {
                "<html><body><div class='empty'>no hits</div></body></html>"
            } else {
                """<html><body><div class='item'><a href='/book/1'>测试小说</a><span class='author'>测试作者</span></div></body></html>"""
            }
            replyHtml(ex, html)
        }
        server.createContext("/explore") { ex ->
            if (slowPath == "/explore" && slowDelayMs > 0) Thread.sleep(slowDelayMs)
            val html = if (emptyExplore) {
                "<html><body><div class='empty'>no explore</div></body></html>"
            } else {
                """<html><body><div class='item'><a href='/book/1'>发现小说</a><span class='author'>发现作者</span></div></body></html>"""
            }
            replyHtml(ex, html)
        }
        server.createContext("/book/1") { ex ->
            replyHtml(ex, """<html><body><h1>测试小说</h1><div class='intro'>简介文本</div><a class='toc' href='/toc/1'>目录</a></body></html>""")
        }
        server.createContext("/toc/1") { ex ->
            val html = if (emptyToc) {
                "<html><body><ul class='chapters'></ul></body></html>"
            } else {
                """<html><body><ul class='chapters'><li><a href='/chap/1'>第一章 开篇</a></li><li><a href='/chap/2'>第二章 续篇</a></li></ul></body></html>"""
            }
            replyHtml(ex, html)
        }
        server.createContext("/chap/1") { ex ->
            val html = if (emptyContent) {
                "<html><body><div class='content'></div></body></html>"
            } else {
                """<html><body><div class='content'><p>这是第一章正文内容。</p></div></body></html>"""
            }
            replyHtml(ex, html)
        }
        server.executor = java.util.concurrent.Executors.newCachedThreadPool()
        server.start()
        return server to baseUrl
    }

    private fun fixtureSourceJson(
        baseUrl: String,
        name: String = "测试书源",
        group: String? = null,
        comment: String? = null,
        searchRuleName: String = "a@text",
        includeExplore: Boolean = true,
        logInRule: Boolean = false
    ): String {
        val nameRule = if (logInRule) "$searchRuleName\n@js:java.log('js-trace-marker'); result;" else searchRuleName
        val map = linkedMapOf<String, Any?>(
            "bookSourceUrl" to baseUrl,
            "bookSourceName" to name,
            "bookSourceType" to 0,
            "enabled" to true,
            "bookSourceGroup" to group,
            "bookSourceComment" to comment,
            "searchUrl" to "/search?q={{key}}",
            "exploreUrl" to if (includeExplore) "热门::/explore" else null,
            "ruleSearch" to mapOf(
                "bookList" to "div.item",
                "name" to nameRule,
                "author" to "span.author@text",
                "bookUrl" to "a@href"
            ),
            "ruleExplore" to mapOf(
                "bookList" to "div.item",
                "name" to "a@text",
                "author" to "span.author@text",
                "bookUrl" to "a@href"
            ),
            "ruleBookInfo" to mapOf(
                "name" to "h1@text",
                "intro" to "div.intro@text",
                "tocUrl" to "a.toc@href"
            ),
            "ruleToc" to mapOf(
                "chapterList" to "ul.chapters li a",
                "chapterName" to "text",
                "chapterUrl" to "href"
            ),
            "ruleContent" to mapOf(
                "content" to "div.content@html"
            )
        )
        return gson.toJson(map)
    }

    @Test
    fun testSingleSourceDebugAllFiveRoutesAndJavaLog() {
        val (server, baseUrl) = startFixtureServer()
        try {
            val sourceJson = fixtureSourceJson(baseUrl, logInRule = true)

            // 1. Keyword search -> info -> toc -> content + java.log()
            val host1 = RecordingHost()
            val out1 = LegadoEngine.invoke(
                "source.debug",
                gson.toJson(mapOf("mode" to "debug", "sourceJson" to sourceJson, "key" to "测试")),
                host1
            )
            assertTrue(JsonParser.parseString(out1).asJsonObject.get("ok").asBoolean)
            val ev1 = host1.debugEvents()
            assertTrue("Missing search raw source (state=10)", ev1.any { it.first == 10 && it.third.contains("测试小说") })
            assertTrue("Missing info raw source (state=20)", ev1.any { it.first == 20 && it.third.contains("简介文本") })
            assertTrue("Missing toc raw source (state=30)", ev1.any { it.first == 30 && it.third.contains("第一章 开篇") })
            assertTrue("Missing content raw source (state=40)", ev1.any { it.first == 40 && it.third.contains("第一章正文内容") })
            assertTrue("Missing terminal state=1000", ev1.any { it.first == 1000 })
            assertTrue("Missing java.log output inside debug stream", ev1.any { it.first == 1 && it.third.contains("js-trace-marker") })

            // 2. Explore route (::)
            val host2 = RecordingHost()
            LegadoEngine.invoke(
                "source.debug",
                gson.toJson(mapOf("mode" to "debug", "sourceJson" to sourceJson, "key" to "热门::/explore")),
                host2
            )
            val ev2 = host2.debugEvents()
            assertTrue(ev2.any { it.first == 1 && it.third.contains("开始访问发现页") })
            assertTrue(ev2.any { it.first == 10 && it.third.contains("发现小说") })
            assertTrue(ev2.any { it.first == 1000 })

            // 3. Book info URL route (http://...)
            val host3 = RecordingHost()
            LegadoEngine.invoke(
                "source.debug",
                gson.toJson(mapOf("mode" to "debug", "sourceJson" to sourceJson, "key" to "$baseUrl/book/1")),
                host3
            )
            val ev3 = host3.debugEvents()
            assertTrue(ev3.any { it.first == 1 && it.third.contains("开始访问详情页") })
            assertFalse("Book info route should not run search", ev3.any { it.first == 10 })
            assertTrue(ev3.any { it.first == 20 && it.third.contains("简介文本") })
            assertTrue(ev3.any { it.first == 1000 })

            // 4. Toc URL route (++)
            val host4 = RecordingHost()
            LegadoEngine.invoke(
                "source.debug",
                gson.toJson(mapOf("mode" to "debug", "sourceJson" to sourceJson, "key" to "++$baseUrl/toc/1")),
                host4
            )
            val ev4 = host4.debugEvents()
            assertTrue(ev4.any { it.first == 1 && it.third.contains("开始访目录页") })
            assertTrue(ev4.any { it.first == 30 && it.third.contains("第一章 开篇") })
            assertTrue(ev4.any { it.first == 40 && it.third.contains("第一章正文内容") })
            assertTrue(ev4.any { it.first == 1000 })

            // 5. Content URL route (--)
            val host5 = RecordingHost()
            LegadoEngine.invoke(
                "source.debug",
                gson.toJson(mapOf("mode" to "debug", "sourceJson" to sourceJson, "key" to "--$baseUrl/chap/1")),
                host5
            )
            val ev5 = host5.debugEvents()
            assertTrue(ev5.any { it.first == 1 && it.third.contains("开始访正文页") })
            assertTrue(ev5.any { it.first == 40 && it.third.contains("第一章正文内容") })
            assertTrue(ev5.any { it.first == 1000 })
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testConcurrentDebugSessionsStayStrictlyIsolated() {
        val (s1, url1) = startFixtureServer(slowPath = "/search", slowDelayMs = 120L)
        val (s2, url2) = startFixtureServer(slowPath = "/search", slowDelayMs = 120L)
        try {
            val host1 = RecordingHost()
            val host2 = RecordingHost()
            val src1 = fixtureSourceJson(url1, name = "源一")
            val src2 = fixtureSourceJson(url2, name = "源二")
            val err = AtomicReference<Throwable?>(null)
            val latch = CountDownLatch(2)

            val t1 = Thread {
                try {
                    LegadoEngine.invoke("source.debug", gson.toJson(mapOf("mode" to "debug", "sourceJson" to src1, "key" to "ALPHA")), host1)
                } catch (t: Throwable) { err.compareAndSet(null, t) } finally { latch.countDown() }
            }
            val t2 = Thread {
                try {
                    LegadoEngine.invoke("source.debug", gson.toJson(mapOf("mode" to "debug", "sourceJson" to src2, "key" to "BETA")), host2)
                } catch (t: Throwable) { err.compareAndSet(null, t) } finally { latch.countDown() }
            }
            t1.start(); t2.start()
            assertTrue(latch.await(15, TimeUnit.SECONDS))
            assertNull(err.get())

            val logs1 = host1.debugEvents().joinToString("\n") { it.third }
            val logs2 = host2.debugEvents().joinToString("\n") { it.third }
            assertTrue(logs1.contains("ALPHA"))
            assertFalse("Host1 leaked BETA log", logs1.contains("BETA"))
            assertTrue(logs2.contains("BETA"))
            assertFalse("Host2 leaked ALPHA log", logs2.contains("ALPHA"))
        } finally {
            s1.stop(0); s2.stop(0)
        }
    }

    @Test
    fun testCheckSourcePassCleansLegacyInvalidGroupsAndComment() {
        val (server, baseUrl) = startFixtureServer()
        try {
            val sourceJson = fixtureSourceJson(
                baseUrl,
                group = "精品,搜索失效,校验超时",
                comment = "// Error: old failure\n\n用户手写备注"
            )
            val host = RecordingHost()
            val out = LegadoEngine.invoke(
                "source.debug",
                gson.toJson(mapOf(
                    "mode" to "check",
                    "sourceJson" to sourceJson,
                    "keyword" to "我的",
                    "timeoutMs" to 15_000L,
                    "wSourceComment" to true,
                    "checkDomain" to true,
                    "checkSearch" to true,
                    "checkDiscovery" to true,
                    "checkInfo" to true,
                    "checkCategory" to true,
                    "checkContent" to true
                )),
                host
            )
            val obj = JsonParser.parseString(out).asJsonObject
            assertTrue(obj.get("valid").asBoolean)
            assertEquals("校验成功", obj.get("finalMessage").asString)
            assertTrue(obj.get("respondTime").asLong in 0 until 15_000L)
            assertEquals("精品", obj.get("bookSourceGroup").asString)
            assertEquals("用户手写备注", obj.get("bookSourceComment").asString)
            assertEquals(0, obj.get("invalidGroups").asJsonArray.size())
            assertTrue("Expected live sourceCheck progress events", host.checkMessages().any { it.contains("开始校验") })
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testCheckSourceFailureClassificationsMatchUpstreamLegado() {
        // 1. Empty search & empty discovery
        run {
            val (server, baseUrl) = startFixtureServer(emptySearch = true, emptyExplore = true)
            try {
                val out = LegadoEngine.invoke(
                    "source.debug",
                    gson.toJson(mapOf(
                        "mode" to "check",
                        "sourceJson" to fixtureSourceJson(baseUrl),
                        "timeoutMs" to 10_000L,
                        "wSourceComment" to true
                    )),
                    RecordingHost()
                )
                val obj = JsonParser.parseString(out).asJsonObject
                assertFalse(obj.get("valid").asBoolean)
                val groups = obj.get("invalidGroups").asJsonArray.map { it.asString }.toSet()
                assertTrue(groups.contains("搜索失效"))
                assertTrue(groups.contains("发现失效"))
                assertTrue(obj.get("bookSourceComment").asString.startsWith("// Error: "))
                assertTrue(obj.get("respondTime").asLong >= 10_000L)
            } finally {
                server.stop(0)
            }
        }

        // 2. Empty toc -> 搜索目录失效; empty content -> 搜索正文失效
        run {
            val (server, baseUrl) = startFixtureServer(emptyToc = true)
            try {
                val out = LegadoEngine.invoke(
                    "source.debug",
                    gson.toJson(mapOf(
                        "mode" to "check",
                        "sourceJson" to fixtureSourceJson(baseUrl, includeExplore = false),
                        "checkDiscovery" to false,
                        "wSourceComment" to false
                    )),
                    RecordingHost()
                )
                val obj = JsonParser.parseString(out).asJsonObject
                assertFalse(obj.get("valid").asBoolean)
                val groups = obj.get("invalidGroups").asJsonArray.map { it.asString }.toSet()
                assertTrue(groups.contains("搜索目录失效"))
                assertTrue(obj.get("bookSourceComment") == null || obj.get("bookSourceComment").isJsonNull)
            } finally {
                server.stop(0)
            }
        }

        run {
            val (server, baseUrl) = startFixtureServer(emptyContent = true)
            try {
                val out = LegadoEngine.invoke(
                    "source.debug",
                    gson.toJson(mapOf(
                        "mode" to "check",
                        "sourceJson" to fixtureSourceJson(baseUrl, includeExplore = false),
                        "checkDiscovery" to false
                    )),
                    RecordingHost()
                )
                val obj = JsonParser.parseString(out).asJsonObject
                assertFalse(obj.get("valid").asBoolean)
                val groups = obj.get("invalidGroups").asJsonArray.map { it.asString }.toSet()
                assertTrue(groups.contains("搜索正文失效"))
            } finally {
                server.stop(0)
            }
        }

        // 3. JS exception -> js失效
        run {
            val (server, baseUrl) = startFixtureServer()
            try {
                val out = LegadoEngine.invoke(
                    "source.debug",
                    gson.toJson(mapOf(
                        "mode" to "check",
                        "sourceJson" to fixtureSourceJson(baseUrl, searchRuleName = "@js:throw new Error('boom')", includeExplore = false),
                        "checkDiscovery" to false
                    )),
                    RecordingHost()
                )
                val obj = JsonParser.parseString(out).asJsonObject
                assertFalse(obj.get("valid").asBoolean)
                val groups = obj.get("invalidGroups").asJsonArray.map { it.asString }.toSet()
                assertTrue("Expected js失效, got $groups", groups.contains("js失效"))
            } finally {
                server.stop(0)
            }
        }

        // 4. Timeout -> 校验超时
        run {
            val (server, baseUrl) = startFixtureServer(slowPath = "/search", slowDelayMs = 2_500L)
            try {
                val out = LegadoEngine.invoke(
                    "source.debug",
                    gson.toJson(mapOf(
                        "mode" to "check",
                        "sourceJson" to fixtureSourceJson(baseUrl, includeExplore = false),
                        "timeoutMs" to 1_000L,
                        "checkDiscovery" to false
                    )),
                    RecordingHost()
                )
                val obj = JsonParser.parseString(out).asJsonObject
                assertFalse(obj.get("valid").asBoolean)
                val groups = obj.get("invalidGroups").asJsonArray.map { it.asString }.toSet()
                assertTrue("Expected 校验超时, got $groups", groups.contains("校验超时"))
            } finally {
                server.stop(0)
            }
        }

        // 5. Unreachable domain -> 域名失效
        run {
            val out = LegadoEngine.invoke(
                "source.debug",
                gson.toJson(mapOf(
                    "mode" to "check",
                    "sourceJson" to fixtureSourceJson("http://127.0.0.1:1", includeExplore = false),
                    "checkDomain" to true,
                    "checkSearch" to false,
                    "checkDiscovery" to false
                )),
                RecordingHost()
            )
            val obj = JsonParser.parseString(out).asJsonObject
            assertFalse(obj.get("valid").asBoolean)
            val groups = obj.get("invalidGroups").asJsonArray.map { it.asString }.toSet()
            assertTrue("Expected 域名失效, got $groups", groups.contains("域名失效"))
        }
    }

    @Test
    fun testDebugCancellationAndBatchEvictCacheKeys() {
        // Batch evictCacheKeys
        CacheManager.putMemory("batch_k1", "v1")
        CacheManager.putMemory("batch_k2", "v2")
        CacheManager.putMemory("batch_keep", "v3")
        LegadoEngine.updateRuntimeConfig(gson.toJson(mapOf("evictCacheKeys" to listOf("batch_k1", "batch_k2"))))
        assertNull(CacheManager.getFromMemory("batch_k1"))
        assertNull(CacheManager.getFromMemory("batch_k2"))
        assertEquals("v3", CacheManager.getFromMemory("batch_keep"))

        // Task cancellation on debug
        val (server, baseUrl) = startFixtureServer(slowPath = "/search", slowDelayMs = 3_000L)
        try {
            val taskId = "cancel-debug-test-1"
            val caught = AtomicReference<Throwable?>(null)
            val thread = Thread {
                try {
                    LegadoEngine.invoke(
                        "source.debug",
                        gson.toJson(mapOf("mode" to "debug", "sourceJson" to fixtureSourceJson(baseUrl), "key" to "测试")),
                        RecordingHost(),
                        taskId
                    )
                } catch (t: Throwable) {
                    caught.set(t)
                }
            }
            thread.start()
            Thread.sleep(150L)
            LegadoEngine.cancelTask(taskId)
            thread.join(5_000L)
            assertFalse("Debug thread did not cancel promptly", thread.isAlive)
            assertTrue("Expected CancellationException, got ${caught.get()}", caught.get() is CancellationException)
        } finally {
            server.stop(0)
        }
    }
}
