package com.leaflow.legado.jvm

import com.google.gson.Gson
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import com.sun.net.httpserver.HttpServer
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.rule.BookInfoRule
import io.legado.app.data.entities.rule.ContentRule
import io.legado.app.data.entities.rule.SearchRule
import io.legado.app.data.entities.rule.TocRule
import kotlinx.coroutines.CancellationException
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.BeforeClass
import org.junit.Test
import java.net.InetSocketAddress
import java.util.Collections
import java.util.concurrent.Callable
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

class BatchSearchAndReuseParityTest {

    companion object {
        private val gson = Gson()

        @JvmStatic
        @BeforeClass
        fun setUpJvm() {
            LegadoEngine.initialize(null)
        }
    }

    private fun makeMockSource(
        baseUrl: String,
        name: String,
        searchPath: String = "/search?q={{key}}&p={{page}}",
        coverRule: String? = "img@src",
        group: String? = "测试分组",
        customOrder: Int = 0
    ): BookSource = BookSource(
        bookSourceUrl = baseUrl,
        bookSourceName = name,
        bookSourceGroup = group,
        customOrder = customOrder,
        enabled = true,
        searchUrl = "$baseUrl$searchPath",
        ruleSearch = SearchRule(
            bookList = ".book",
            name = ".name@text",
            author = ".author@text",
            kind = ".kind@text",
            bookUrl = "a@href",
            coverUrl = coverRule,
            lastChapter = ".latest@text"
        ),
        ruleBookInfo = BookInfoRule(
            name = "h1@text",
            author = ".author@text",
            tocUrl = ".toc@href"
        ),
        ruleToc = TocRule(
            chapterList = ".ch",
            chapterName = "a@text",
            chapterUrl = "a@href"
        ),
        ruleContent = ContentRule(
            content = "#content@text"
        )
    )

    private fun startTestServer(handler: (String) -> Pair<Int, String>): Pair<HttpServer, String> {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        server.createContext("/") { exchange ->
            val pathAndQuery = exchange.requestURI.rawPath + (exchange.requestURI.rawQuery?.let { "?$it" } ?: "")
            val (code, body) = handler(pathAndQuery)
            val bytes = body.toByteArray(Charsets.UTF_8)
            exchange.responseHeaders.add("Content-Type", "text/html; charset=utf-8")
            exchange.sendResponseHeaders(code, bytes.size.toLong())
            exchange.responseBody.use { it.write(bytes) }
        }
        server.start()
        return server to "http://127.0.0.1:${server.address.port}"
    }

    @Test
    fun verbatimSearchModelRanks4TiersMergesOriginsAndPaginates() {
        val (server, baseUrl) = startTestServer { uri ->
            when {
                uri.startsWith("/s1") && uri.contains("p=1") -> 200 to """
                    <div class="book"><span class="name">斗破苍穹</span><span class="author">天蚕土豆</span><span class="kind">玄幻</span><a href="/s1/b1"></a><img src="/c1.jpg"/></div>
                    <div class="book"><span class="name">其他无关联书</span><span class="author">路人</span><span class="kind">都市</span><a href="/s1/b2"></a></div>
                """
                uri.startsWith("/s1") && uri.contains("p=2") -> 200 to """
                    <div class="book"><span class="name">斗破苍穹番外</span><span class="author">天蚕土豆</span><span class="kind">玄幻</span><a href="/s1/b3"></a></div>
                """
                uri.startsWith("/s2") && uri.contains("p=1") -> 200 to """
                    <div class="book"><span class="name">斗破苍穹</span><span class="author">天蚕土豆</span><span class="kind">玄幻</span><a href="/s2/b1"></a><img src="/c2.jpg"/></div>
                    <div class="book"><span class="name">大主宰</span><span class="author">天蚕土豆</span><span class="kind">斗破系列</span><a href="/s2/b4"></a></div>
                """
                uri.startsWith("/s2") && uri.contains("p=2") -> 200 to "<html></html>"
                uri.startsWith("/s3") -> 500 to "Internal Error"
                else -> 200 to "<html></html>"
            }
        }
        try {
            val sources = listOf(
                makeMockSource("$baseUrl/s1", "源1", searchPath = "?q={{key}}&p={{page}}", customOrder = 1),
                makeMockSource("$baseUrl/s2", "源2", searchPath = "?q={{key}}&p={{page}}", customOrder = 2),
                makeMockSource("https://broken.source.test", "坏源3", searchPath = "@js:throw 'boom'", customOrder = 3)
            )
            val events = Collections.synchronizedList(mutableListOf<JsonObject>())
            val host = object : LegadoPlatformPort {
                override fun onDomainEvent(topic: String, payloadJson: String?) {
                    if (topic == "bookSearch" && !payloadJson.isNullOrBlank()) {
                        events.add(JsonParser.parseString(payloadJson).asJsonObject)
                    }
                }
            }

            val startPayload = gson.toJson(
                mapOf(
                    "mode" to "session.start",
                    "sessionId" to "sess-1",
                    "key" to "斗破苍穹",
                    "precision" to false,
                    "threadCount" to 4,
                    "sourcesJson" to sources
                )
            )
            val p1Res = JsonParser.parseString(
                LegadoEngine.invoke("book.search", startPayload, host, taskId = "sess-1")
            ).asJsonObject
            assertEquals(3, p1Res.get("totalCount").asInt)
            assertEquals(3, p1Res.get("searchedCount").asInt)
            assertEquals(1, p1Res.get("failedCount").asInt)
            assertTrue(p1Res.get("hasMore").asBoolean)

            val finalP1 = events.last { it.get("isFinal").asBoolean }
            assertTrue("Expected delta frame format", finalP1.get("isDelta")?.asBoolean == true)
            val p1ByKey = LinkedHashMap<String, JsonObject>()
            var p1RankedKeys = emptyList<String>()
            for (ev in events.filter { it.get("page").asInt == 1 }) {
                ev.getAsJsonArray("upsertedItems")?.forEach { el ->
                    val obj = el.asJsonObject
                    p1ByKey[obj.get("key").asString] = obj
                }
                ev.getAsJsonArray("rankedKeys")?.let { arr ->
                    p1RankedKeys = arr.map { it.asString }
                }
            }
            assertTrue("Expected >= 3 merged items, got ${p1RankedKeys.size}", p1RankedKeys.size >= 3)
            val firstItem = p1ByKey[p1RankedKeys[0]]!!
            val firstPrimary = firstItem.getAsJsonObject("primary")
            assertEquals("斗破苍穹", firstPrimary.get("name").asString)
            assertEquals(2, firstItem.getAsJsonArray("sources").size())

            // Page 2 via same SearchModel session
            val p2Payload = gson.toJson(mapOf("mode" to "session.nextPage", "sessionId" to "sess-1"))
            val p2Res = JsonParser.parseString(
                LegadoEngine.invoke("book.search", p2Payload, host, taskId = "sess-1-p2")
            ).asJsonObject
            assertEquals(2, p2Res.get("page").asInt)
            val p2ByKey = LinkedHashMap(p1ByKey)
            var p2RankedKeys = p1RankedKeys
            for (ev in events.filter { it.get("page").asInt == 2 }) {
                ev.getAsJsonArray("upsertedItems")?.forEach { el ->
                    val obj = el.asJsonObject
                    p2ByKey[obj.get("key").asString] = obj
                }
                ev.getAsJsonArray("rankedKeys")?.let { arr ->
                    p2RankedKeys = arr.map { it.asString }
                }
            }
            val p2Names = p2RankedKeys.mapNotNull { p2ByKey[it]?.getAsJsonObject("primary")?.get("name")?.asString }
            assertTrue("Page 2 should merge 斗破苍穹番外 into results: $p2Names", "斗破苍穹番外" in p2Names)

            // Close session cleanly
            LegadoEngine.invoke("book.search", gson.toJson(mapOf("mode" to "session.control", "sessionId" to "sess-1", "op" to "close")), host)
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun changeSourceAndChangeCoverReuseUpstreamFlowConcurrency() {
        val (server, baseUrl) = startTestServer { uri ->
            when {
                uri.startsWith("/cs1") -> 200 to """
                    <div class="book"><span class="name">诡秘之主</span><span class="author">爱潜水的乌贼</span><a href="/cs1/b1"></a><img src="https://img.test/cover1.jpg"/></div>
                    <div class="book"><span class="name">诡秘之主同人</span><span class="author">别人</span><a href="/cs1/b2"></a><img src="https://img.test/wrong.jpg"/></div>
                """
                uri.startsWith("/cs2") -> 200 to """
                    <div class="book"><span class="name">诡秘之主</span><span class="author">爱潜水的乌贼</span><a href="/cs2/b1"></a><img src="https://img.test/cover1.jpg"/></div>
                """
                uri.startsWith("/cs3") -> 200 to """
                    <div class="book"><span class="name">诡秘之主</span><span class="author">爱潜水的乌贼</span><a href="/cs3/b1"></a><img src="https://img.test/cover2.jpg"/></div>
                """
                else -> 200 to "<html></html>"
            }
        }
        try {
            val sources = listOf(
                makeMockSource("$baseUrl/cs1", "源1", searchPath = "?q={{key}}", coverRule = "img@src"),
                makeMockSource("$baseUrl/cs2", "源2", searchPath = "?q={{key}}", coverRule = "img@src"),
                makeMockSource("$baseUrl/cs3", "源3", searchPath = "?q={{key}}", coverRule = null)
            )
            val changeSourceBooks = Collections.synchronizedList(mutableListOf<JsonObject>())
            val changeCoverBooks = Collections.synchronizedList(mutableListOf<JsonObject>())
            val host = object : LegadoPlatformPort {
                override fun onDomainEvent(topic: String, payloadJson: String?) {
                    if (payloadJson.isNullOrBlank()) return
                    val obj = JsonParser.parseString(payloadJson).asJsonObject
                    when (topic) {
                        "changeSource" -> obj.getAsJsonArray("books")?.forEach { changeSourceBooks.add(it.asJsonObject) }
                        "changeCover" -> obj.getAsJsonArray("books")?.forEach { changeCoverBooks.add(it.asJsonObject) }
                    }
                }
            }

            // 1. ChangeSource matches all 3 sources, filters out 同人
            val csPayload = gson.toJson(
                mapOf(
                    "mode" to "changeSource",
                    "name" to "诡秘之主",
                    "author" to "爱潜水的乌贼",
                    "checkAuthor" to true,
                    "threadCount" to 4,
                    "sourcesJson" to sources
                )
            )
            val csRes = JsonParser.parseString(LegadoEngine.invoke("book.search", csPayload, host, taskId = "cs-1")).asJsonObject
            assertEquals(3, csRes.get("totalCount").asInt)
            assertEquals(3, csRes.get("matchedCount").asInt)
            assertEquals(3, changeSourceBooks.size)

            // 2. ChangeCover skips source without coverUrl rule (cs3) and deduplicates identical cover1.jpg
            val ccPayload = gson.toJson(
                mapOf(
                    "mode" to "changeCover",
                    "name" to "诡秘之主",
                    "author" to "爱潜水的乌贼",
                    "threadCount" to 4,
                    "sourcesJson" to sources
                )
            )
            val ccRes = JsonParser.parseString(LegadoEngine.invoke("book.search", ccPayload, host, taskId = "cc-1")).asJsonObject
            assertEquals(2, ccRes.get("totalCount").asInt)
            assertEquals(1, ccRes.get("coverCount").asInt)
            assertEquals(1, changeCoverBooks.size)
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun checkBatchReusesUpstreamOnEachParallelAndSupportsCancellation() {
        val entered = CountDownLatch(1)
        val slowHits = AtomicInteger(0)
        val (server, baseUrl) = startTestServer { uri ->
            when {
                uri.startsWith("/ok/search") -> 200 to """<div class="book"><span class="name">测试书</span><span class="author">作者</span><a href="/ok/info"></a></div>"""
                uri.startsWith("/ok/info") -> 200 to """<h1>测试书</h1><span class="author">作者</span><a class="toc" href="/ok/toc"></a>"""
                uri.startsWith("/ok/toc") -> 200 to """<div class="ch"><a href="/ok/ch1">第一章</a></div>"""
                uri.startsWith("/ok/ch1") -> 200 to """<div id="content">这是正文内容</div>"""
                uri.startsWith("/slow") -> {
                    slowHits.incrementAndGet()
                    entered.countDown()
                    try { Thread.sleep(5_000) } catch (_: InterruptedException) {}
                    200 to "<html></html>"
                }
                else -> 404 to "Not Found"
            }
        }
        try {
            val good = makeMockSource("$baseUrl/ok", "正常源", searchPath = "/search?q={{key}}")
            val bad = makeMockSource("$baseUrl/bad", "失败源", searchPath = "/search?q={{key}}")
            val results = Collections.synchronizedMap(LinkedHashMap<String, JsonObject>())
            val host = object : LegadoPlatformPort {
                override fun onDomainEvent(topic: String, payloadJson: String?) {
                    if (topic == "sourceCheck" && !payloadJson.isNullOrBlank()) {
                        val obj = JsonParser.parseString(payloadJson).asJsonObject
                        when (obj.get("kind")?.asString) {
                            "batchFrame" -> {
                                obj.getAsJsonArray("results")?.forEach { el ->
                                    val item = el.asJsonObject
                                    results[item.get("sourceUrl").asString] = item
                                }
                            }
                            "result" -> {
                                results[obj.get("sourceUrl").asString] = obj
                            }
                        }
                    }
                }
            }

            val batchPayload = gson.toJson(
                mapOf(
                    "mode" to "checkBatch",
                    "sessionId" to "chk-1",
                    "threadCount" to 2,
                    "timeoutMs" to 5_000L,
                    "checkDiscovery" to false,
                    "sourcesJson" to listOf(good, bad)
                )
            )
            val res = JsonParser.parseString(LegadoEngine.invoke("source.debug", batchPayload, host, taskId = "chk-1")).asJsonObject
            assertEquals(2, res.get("completedCount").asInt)
            assertTrue(results["$baseUrl/ok"]?.get("valid")?.asBoolean == true)
            assertFalse(results["$baseUrl/bad"]?.get("valid")?.asBoolean == true)

            // Verify cancellation aborts slow batch promptly
            val slow = makeMockSource("$baseUrl/slow", "慢源", searchPath = "?q={{key}}")
            val exec = Executors.newSingleThreadExecutor()
            try {
                val future = exec.submit(Callable {
                    LegadoEngine.invoke(
                        "source.debug",
                        gson.toJson(mapOf("mode" to "checkBatch", "sessionId" to "chk-cancel", "threadCount" to 1, "checkDiscovery" to false, "sourcesJson" to listOf(slow))),
                        host,
                        taskId = "chk-cancel"
                    )
                })
                assertTrue(entered.await(3, TimeUnit.SECONDS))
                LegadoEngine.cancelTask("chk-cancel")
                val err = runCatching { future.get(3, TimeUnit.SECONDS) }.exceptionOrNull()
                assertTrue("Expected CancellationException, got $err", err?.cause is CancellationException || err is CancellationException)
            } finally {
                exec.shutdownNow()
            }
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun threeHundredSourceLazySearchCoalescesDeltaFramesWithBoundedThreads() {
        val (server, baseUrl) = startTestServer { uri ->
            val idMatch = Regex("/src(\\d+)").find(uri)?.groupValues?.get(1)?.toIntOrNull() ?: 0
            when {
                idMatch % 10 == 0 -> 500 to "Server Error"
                idMatch % 5 == 0 -> 200 to "<html><body>empty</body></html>"
                else -> 200 to """
                    <div class="book"><span class="name">三体</span><span class="author">刘慈欣</span><span class="kind">科幻</span><a href="/src$idMatch/b1"></a></div>
                    <div class="book"><span class="name">三体拓展$idMatch</span><span class="author">作者$idMatch</span><span class="kind">科幻</span><a href="/src$idMatch/b2"></a></div>
                """
            }
        }
        try {
            val sourceMap = LinkedHashMap<String, BookSource>(300)
            val sourceParts = ArrayList<Map<String, Any?>>(300)
            for (i in 1..300) {
                val url = "$baseUrl/src$i"
                sourceMap[url] = makeMockSource(url, "源$i", searchPath = "?q={{key}}&p={{page}}", customOrder = i)
                sourceParts.add(
                    mapOf(
                        "bookSourceUrl" to url,
                        "bookSourceName" to "源$i",
                        "bookSourceGroup" to "压测",
                        "customOrder" to i,
                        "enabled" to true
                    )
                )
            }

            val events = Collections.synchronizedList(mutableListOf<JsonObject>())
            val lazyFetchCount = AtomicInteger(0)
            val host = object : LegadoPlatformPort {
                override fun platformQuery(op: String, payloadJson: String?): String? {
                    if (op != "entity.get" || payloadJson.isNullOrBlank()) return null
                    val req = JsonParser.parseString(payloadJson).asJsonObject
                    if (req.get("kind")?.asString == "bookSource") {
                        val key = req.get("key")?.asString ?: return null
                        lazyFetchCount.incrementAndGet()
                        return sourceMap[key]?.let { gson.toJson(it) }
                    }
                    return null
                }

                override fun onDomainEvent(topic: String, payloadJson: String?) {
                    if (topic == "bookSearch" && !payloadJson.isNullOrBlank()) {
                        events.add(JsonParser.parseString(payloadJson).asJsonObject)
                    }
                }
            }

            val threadsBefore = Thread.activeCount()
            val payload = gson.toJson(
                mapOf(
                    "mode" to "session.start",
                    "sessionId" to "stress-300",
                    "key" to "三体",
                    "threadCount" to 16,
                    "sourceParts" to sourceParts
                )
            )
            val res = JsonParser.parseString(
                LegadoEngine.invoke("book.search", payload, host, taskId = "stress-300")
            ).asJsonObject
            val threadsAfter = Thread.activeCount()

            assertEquals(300, res.get("totalCount").asInt)
            assertEquals(300, res.get("searchedCount").asInt)
            assertEquals(300, lazyFetchCount.get())
            assertTrue("Expected coalesced frames << 300, got ${events.size}", events.size <= 100)
            assertTrue("Expected delta frames", events.all { it.get("isDelta")?.asBoolean == true })
            assertTrue("Live thread delta must stay bounded (before=$threadsBefore, after=$threadsAfter)", threadsAfter - threadsBefore <= 32)

            // Reconstruct final ranking from delta frames
            val booksByKey = LinkedHashMap<String, JsonObject>()
            var rankedKeys = emptyList<String>()
            for (ev in events) {
                ev.getAsJsonArray("upsertedItems")?.forEach { el ->
                    val obj = el.asJsonObject
                    booksByKey[obj.get("key").asString] = obj
                }
                ev.getAsJsonArray("rankedKeys")?.let { arr ->
                    rankedKeys = arr.map { it.asString }
                }
            }
            assertTrue("Expected > 200 deduplicated books, got ${rankedKeys.size}", rankedKeys.size > 200)
            val top = booksByKey[rankedKeys.first()]!!
            assertEquals("三体", top.getAsJsonObject("primary").get("name").asString)
            assertTrue("Merged 三体 should aggregate > 200 origins", top.get("originCount").asInt > 200)

            LegadoEngine.invoke("book.search", gson.toJson(mapOf("mode" to "session.control", "sessionId" to "stress-300", "op" to "close")), host)
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun threeHundredSourceLazyBatchCheckCoalescesFrames() {
        val (server, baseUrl) = startTestServer { uri ->
            when {
                uri.contains("/bad") -> 500 to "Broken"
                uri.endsWith("/info") -> 200 to """<h1>测试</h1><span class="author">作者</span><a class="toc" href="${uri.removeSuffix("/info")}/toc"></a>"""
                uri.endsWith("/toc") -> 200 to """<div class="ch"><a href="${uri.removeSuffix("/toc")}/ch1">第一章</a></div>"""
                uri.endsWith("/ch1") -> 200 to """<div id="content">有效正文内容</div>"""
                else -> {
                    val prefix = uri.substringBefore("/search")
                    200 to """<div class="book"><span class="name">测试</span><span class="author">作者</span><a href="$prefix/info"></a></div>"""
                }
            }
        }
        try {
            val sourceMap = LinkedHashMap<String, BookSource>(300)
            val sourceUrls = ArrayList<String>(300)
            for (i in 1..300) {
                val url = if (i % 3 == 0) "$baseUrl/bad$i" else "$baseUrl/ok$i"
                sourceMap[url] = makeMockSource(url, "校验源$i", searchPath = "/search?q={{key}}")
                sourceUrls.add(url)
            }
            val frameCount = AtomicInteger(0)
            val collected = Collections.synchronizedMap(LinkedHashMap<String, Boolean>())
            val host = object : LegadoPlatformPort {
                override fun platformQuery(op: String, payloadJson: String?): String? {
                    if (op != "entity.get" || payloadJson.isNullOrBlank()) return null
                    val req = JsonParser.parseString(payloadJson).asJsonObject
                    if (req.get("kind")?.asString == "bookSource") {
                        val key = req.get("key")?.asString ?: return null
                        return sourceMap[key]?.let { gson.toJson(it) }
                    }
                    return null
                }

                override fun onDomainEvent(topic: String, payloadJson: String?) {
                    if (topic == "sourceCheck" && !payloadJson.isNullOrBlank()) {
                        frameCount.incrementAndGet()
                        val obj = JsonParser.parseString(payloadJson).asJsonObject
                        obj.getAsJsonArray("results")?.forEach { el ->
                            val item = el.asJsonObject
                            collected[item.get("sourceUrl").asString] = item.get("valid").asBoolean
                        }
                    }
                }
            }

            val payload = gson.toJson(
                mapOf(
                    "mode" to "checkBatch",
                    "sessionId" to "chk-300",
                    "threadCount" to 16,
                    "timeoutMs" to 10_000L,
                    "checkDiscovery" to false,
                    "sourceUrls" to sourceUrls
                )
            )
            val res = JsonParser.parseString(
                LegadoEngine.invoke("source.debug", payload, host, taskId = "chk-300")
            ).asJsonObject

            assertEquals(300, res.get("totalCount").asInt)
            assertEquals(300, res.get("completedCount").asInt)
            assertEquals(300, collected.size)
            assertEquals(200, collected.values.count { it })
            assertEquals(100, collected.values.count { !it })
            assertTrue("Expected coalesced batchFrames << 300, got ${frameCount.get()}", frameCount.get() <= 100)
        } finally {
            server.stop(0)
        }
    }
}
