package com.leaflow.legado.jvm

import com.google.gson.Gson
import com.google.gson.JsonParser
import com.sun.net.httpserver.HttpServer
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.File
import java.net.InetSocketAddress
import java.nio.charset.StandardCharsets
import java.nio.file.Files

class LegadoEngineTest {
    private val gson = Gson()
    private lateinit var tempDataDir: File

    private class TestHost : LegadoPlatformPort {
        val logs = mutableListOf<String>()
        override fun deviceInfo(): DeviceInfo = DeviceInfo(androidId = "unit-test-ios-device-id-123456")
        override fun onDomainEvent(topic: String, payloadJson: String?) {
            if (topic == "log" && payloadJson != null) logs.add(payloadJson)
        }
    }

    @Before
    fun setup() {
        tempDataDir = Files.createTempDirectory("legado-jvm-test").toFile()
        LegadoEngine.initialize(tempDataDir.absolutePath)
        LegadoEngine.trimMemory()
    }

    @Test
    fun testEndToEndSearchInfoTocContentWithCookiesAndPersistence() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        server.createContext("/search") { ex ->
            ex.responseHeaders.add("Location", "/search-results")
            ex.responseHeaders.add("Set-Cookie", "sid=xyz789; Path=/; Max-Age=3600")
            ex.sendResponseHeaders(302, -1)
            ex.close()
        }
        server.createContext("/search-results") { ex ->
            val ck = ex.requestHeaders.getFirst("Cookie") ?: ""
            assertTrue("Redirect hop must carry Set-Cookie (got: $ck)", ck.contains("sid=xyz789"))
            val body = """<html><body><div class="book-item"><a class="title" href="/book/101">雪中悍刀行</a><span class="author">烽火戏诸侯</span><p class="intro">江湖是一张珠帘</p></div></body></html>"""
                .toByteArray(StandardCharsets.UTF_8)
            ex.responseHeaders.add("Content-Type", "text/html; charset=utf-8")
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.createContext("/book/101/toc") { ex ->
            val body = """<html><body><ul id="chapters"><li><a href="/ch/1">第一章 小二上酒</a></li><li><a href="/ch/2">第二章 剑来</a></li></ul></body></html>"""
                .toByteArray(StandardCharsets.UTF_8)
            ex.responseHeaders.add("Content-Type", "text/html; charset=utf-8")
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.createContext("/book/101") { ex ->
            val body = """<html><body><h1>雪中悍刀行</h1><span class="meta-author">烽火戏诸侯</span><a class="toc" href="/book/101/toc">目录</a></body></html>"""
                .toByteArray(StandardCharsets.UTF_8)
            ex.responseHeaders.add("Content-Type", "text/html; charset=utf-8")
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.createContext("/ch/1") { ex ->
            val body = """<html><body><div id="article"><p>第一段内容AD_BANNER</p><p>第二段内容</p></div></body></html>"""
                .toByteArray(StandardCharsets.UTF_8)
            ex.responseHeaders.add("Content-Type", "text/html; charset=utf-8")
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            val sourceJson = """
                {
                  "bookSourceUrl": "$base",
                  "bookSourceName": "LoopbackSource",
                  "bookSourceType": 0,
                  "enabledCookieJar": true,
                  "searchUrl": "/search?q={{key}}&p={{page}}",
                  "ruleSearch": {
                    "bookList": ".book-item",
                    "name": "a.title@text",
                    "author": ".author@text",
                    "bookUrl": "a.title@href",
                    "intro": ".intro@text"
                  },
                  "ruleBookInfo": {
                    "name": "h1@text",
                    "author": ".meta-author@text",
                    "tocUrl": "a.toc@href"
                  },
                  "ruleToc": {
                    "chapterList": "#chapters li a",
                    "chapterName": "text",
                    "chapterUrl": "href"
                  },
                  "ruleContent": {
                    "content": "#article@html@js:result.replace('AD_BANNER', '')"
                  }
                }
            """.trimIndent()
            val host = TestHost()

            // 1. Search
            val searchObj = JsonParser.parseString(
                LegadoEngine.invoke("book.search", gson.toJson(mapOf("sourceJson" to sourceJson, "key" to "雪中", "page" to 1, "maxResults" to 10)), host)
            ).asJsonObject
            val firstBook = searchObj.getAsJsonArray("books")[0].asJsonObject
            assertEquals("雪中悍刀行", firstBook["name"].asString)

            // Verify cookies stored via diskless EngineStore (zero JVM disk files)
            assertFalse(File(tempDataDir, "cookies.json").exists())
            assertFalse(File(tempDataDir, "legado.db").exists())
            assertTrue(io.legado.app.help.http.CookieStore.getCookie(base).contains("sid=xyz789"))

            // 2. BookInfo
            val infoObj = JsonParser.parseString(
                LegadoEngine.invoke("book.info", gson.toJson(mapOf("sourceJson" to sourceJson, "bookJson" to firstBook.toString(), "canReName" to true)), host)
            ).asJsonObject
            val bookObj = infoObj.getAsJsonObject("book")
            assertEquals("$base/book/101/toc", bookObj["tocUrl"].asString)

            // 3. Toc
            val tocObj = JsonParser.parseString(
                LegadoEngine.invoke("book.toc", gson.toJson(mapOf("sourceJson" to sourceJson, "bookJson" to bookObj.toString())), host)
            ).asJsonObject
            val ch1 = tocObj.getAsJsonArray("chapters")[0].asJsonObject
            assertEquals("第一章 小二上酒", ch1["title"].asString)

            // 4. Content
            val contentObj = JsonParser.parseString(
                LegadoEngine.invoke("book.content", gson.toJson(mapOf("sourceJson" to sourceJson, "bookJson" to bookObj.toString(), "chapterJson" to ch1.toString())), host)
            ).asJsonObject
            val content = contentObj["content"].asString
            assertTrue(content.contains("第一段内容"))
            assertFalse(content.contains("AD_BANNER"))
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testLoginStateExploreKindsAndTtsSynthesisInJvm() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        server.createContext("/synth") { ex ->
            val wav = byteArrayOf(0x52, 0x49, 0x46, 0x46)
            ex.responseHeaders.add("Content-Type", "audio/wav")
            ex.sendResponseHeaders(200, wav.size.toLong())
            ex.responseBody.use { it.write(wav) }
        }
        server.start()
        try {
            val sourceJson = """
                {
                  "bookSourceUrl": "https://login.legado.test",
                  "bookSourceName": "LoginSource",
                  "loginUrl": "@js:function login() { source.setVariable('vip_ok'); source.putLoginHeader(JSON.stringify({Authorization: 'Bearer ' + result.token})); }",
                  "loginUi": "@js:JSON.stringify([{name:'token',type:'text',default:'abc123'}])",
                  "exploreUrl": "@js:infoMap.put('cat', 'fantasy'); infoMap.save(3600, true); JSON.stringify([{title:'玄幻', url:'/cat/' + infoMap.get('cat')}])"
                }
            """.trimIndent()
            val host = TestHost()

            val uiObj = JsonParser.parseString(
                LegadoEngine.invoke("source.login", gson.toJson(mapOf("mode" to "init", "sourceJson" to sourceJson)), host)
            ).asJsonObject
            assertEquals(1, uiObj.getAsJsonArray("rows").size())

            val loginObj = JsonParser.parseString(
                LegadoEngine.invoke("source.login", gson.toJson(mapOf("mode" to "submit", "sourceJson" to sourceJson, "formDataJson" to """{"token":"tok_999"}""")), host)
            ).asJsonObject
            assertTrue(loginObj["ok"].asBoolean)
            assertFalse(loginObj.has("exception"))

            val stateObj = JsonParser.parseString(
                LegadoEngine.invoke("source.login", gson.toJson(mapOf("mode" to "getState", "sourceJson" to sourceJson)), host)
            ).asJsonObject
            assertEquals("vip_ok", stateObj["sourceVariable"].asString)
            assertTrue(stateObj["rawLoginHeader"].asString.contains("Bearer tok_999"))
            assertFalse(File(tempDataDir, "kv_cache.json").exists())
            assertFalse(File(tempDataDir, "legado.db").exists())

            val expObj = JsonParser.parseString(
                LegadoEngine.invoke("book.explore", gson.toJson(mapOf("mode" to "kinds", "sourceJson" to sourceJson, "forceRefresh" to true)), host)
            ).asJsonObject
            assertTrue(expObj["shouldSave"].asBoolean)
            assertEquals("/cat/fantasy", expObj.getAsJsonArray("kinds")[0].asJsonObject["url"].asString)

            // Full HttpTTS binary synthesis inside JVM (ZERO double Base64)
            val ttsHttpJson = """{"id":2001,"name":"HttpWav","url":"$base/synth?t={{speakText}}&s={{speakSpeed}}","contentType":"audio/.*"}"""
            val audioBytes = LegadoEngine.invokeBinary(
                "tts.synthesize",
                gson.toJson(mapOf("httpTtsJson" to ttsHttpJson, "speakText" to "你好", "speakSpeed" to 10)),
                null,
                host
            )
            assertArrayEquals(byteArrayOf(0x52, 0x49, 0x46, 0x46), audioBytes)
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testContentProcessorAndUtilities() {
        val host = TestHost()
        val rulesJson = """[{"id":1,"name":"stripAd","pattern":"\\[广告\\]","replacement":"","isEnabled":true,"isRegex":true,"scopeContent":true,"scopeTitle":true}]"""
        val out = JsonParser.parseString(
            LegadoEngine.invoke("content.process", gson.toJson(mapOf(
                "bookJson" to """{"bookUrl":"https://b/1","name":"测试书","origin":"https://b"}""",
                "chapterJson" to """{"url":"https://b/1/1","bookUrl":"https://b/1","title":"第一章 序幕"}""",
                "rawContent" to "第一章 序幕\n正文内容[广告]你好",
                "rulesJson" to rulesJson,
                "includeTitle" to true,
                "useReplace" to true,
                "reSegment" to false,
                "chineseConverterType" to 0,
                "adaptSpecialStyle" to false,
                "removeSameTitle" to true
            )), host)
        ).asJsonObject
        assertTrue(out["sameTitleRemoved"].asBoolean)
        assertTrue(out["content"].asString.contains("正文内容你好"))
        assertFalse(out["content"].asString.contains("[广告]"))
    }
}
