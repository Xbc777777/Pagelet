package com.leaflow.legado.jvm

import com.google.gson.Gson
import com.google.gson.JsonParser
import com.sun.net.httpserver.HttpServer
import io.legado.app.help.http.CookieStore
import io.legado.app.help.http.Cronet
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.net.InetSocketAddress
import java.nio.charset.StandardCharsets
import java.nio.file.Files
import java.util.concurrent.CopyOnWriteArrayList
import java.util.zip.GZIPOutputStream

/**
 * End-to-end verification of Decision 1 (verbatim upstream HttpHelper.kt + native OkHttp 5.3.2 sockets,
 * Cronet.testMockHttpEnabled == false), lenient BookSource deserialization, unified BaseSource Login
 * with SourceLoginJsExtensions, and ReplaceRuleDao scope/excludeScope/order parity.
 */
class NativeOkHttpAndLoginParityTest {
    private val gson = Gson()

    private class PurePlatformHost : LegadoPlatformPort {
        val prompts = CopyOnWriteArrayList<Pair<String, String?>>()
        val events = CopyOnWriteArrayList<Pair<String, String?>>()

        override fun deviceInfo(): DeviceInfo = DeviceInfo(
            androidId = "native-okhttp-parity-id",
            userAgent = "LeaflowTestUA/1.0 Safari/604.1"
        )

        override fun presentUiPrompt(kind: String, metaJson: String?, binaryData: ByteArray?): RawPlatformResponse? {
            prompts.add(kind to metaJson)
            return null
        }

        override fun onDomainEvent(topic: String, payloadJson: String?) {
            events.add(topic to payloadJson)
        }
    }

    @Before
    fun setup() {
        val dir = Files.createTempDirectory("legado-native-http-test").toFile()
        LegadoEngine.initialize(dir.absolutePath)
        LegadoEngine.trimMemory()
    }

    @Test
    fun testVerbatimNativeOkHttpDefaultUA_CookieJar_MultiSetCookieRedirect_AndGzip() {
        val observedHeaders = CopyOnWriteArrayList<Pair<String, Map<String, List<String>>>>()
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val port = server.address.port
        val baseUrl = "http://127.0.0.1:$port"

        server.createContext("/search") { ex ->
            observedHeaders.add("/search" to ex.requestHeaders.entries.associate { it.key.lowercase() to it.value.toList() })
            ex.responseHeaders.add("Location", "/results")
            ex.responseHeaders.add("Set-Cookie", "sid=alpha123; Path=/")
            ex.responseHeaders.add("Set-Cookie", "token=beta456; Path=/")
            ex.sendResponseHeaders(302, -1)
            ex.close()
        }

        server.createContext("/results") { ex ->
            observedHeaders.add("/results" to ex.requestHeaders.entries.associate { it.key.lowercase() to it.value.toList() })
            val html = """<html><body><div class="item"><a href="/book/1">原生通道成功</a><span class="author">测试作者</span></div></body></html>"""
            val gzOut = ByteArrayOutputStream()
            GZIPOutputStream(gzOut).use { it.write(html.toByteArray(StandardCharsets.UTF_8)) }
            val gzBytes = gzOut.toByteArray()
            ex.responseHeaders.add("Content-Type", "text/html; charset=utf-8")
            ex.responseHeaders.add("Content-Encoding", "gzip")
            ex.sendResponseHeaders(200, gzBytes.size.toLong())
            ex.responseBody.use { it.write(gzBytes) }
            ex.close()
        }

        server.start()
        try {
            val host = PurePlatformHost()
            // Pre-seed hop-0 cookie in JVM CookieStore
            CookieStore.setCookie(baseUrl, "pre=seed0")

            val sourceJson = """
                {
                  "bookSourceUrl": "$baseUrl",
                  "bookSourceName": "RealLoopbackSource",
                  "bookSourceType": 0,
                  "enabledCookieJar": true,
                  "lastUpdateTime": "",
                  "searchUrl": "/search?q={{key}}",
                  "ruleSearch": {
                    "bookList": ".item",
                    "name": "a@text",
                    "author": ".author@text",
                    "bookUrl": "a@href"
                  }
                }
            """.trimIndent()

            val searchJson = LegadoEngine.invoke(
                "book.search",
                gson.toJson(mapOf("sourceJson" to sourceJson, "key" to "test", "page" to 1)),
                host
            )
            val books = JsonParser.parseString(searchJson).asJsonObject.getAsJsonArray("books")
            assertEquals(1, books.size())
            assertEquals("原生通道成功", books[0].asJsonObject["name"].asString)

            // Verify hop 0: Default UA applied, CookieJar header stripped, pre-existing cookie sent!
            val hop0 = observedHeaders.first { it.first == "/search" }.second
            assertTrue("Default UA must be sent", hop0["user-agent"]?.firstOrNull()?.contains("LeaflowTestUA/1.0") == true)
            assertNull("CookieJar internal header must NOT leak to wire", hop0["cookiejar"])
            assertTrue("Hop 0 must carry pre-existing cookie", hop0["cookie"]?.joinToString("; ")?.contains("pre=seed0") == true)

            // Verify hop 1: Both Set-Cookie headers persisted and sent after 302 redirect!
            val hop1 = observedHeaders.first { it.first == "/results" }.second
            val hop1Cookie = hop1["cookie"]?.joinToString("; ").orEmpty()
            assertTrue("Hop 1 must carry sid=alpha123 (got: $hop1Cookie)", hop1Cookie.contains("sid=alpha123"))
            assertTrue("Hop 1 must carry token=beta456 (got: $hop1Cookie)", hop1Cookie.contains("token=beta456"))

            // Verify persisted CookieStore has all cookies
            val saved = CookieStore.getCookie(baseUrl)
            assertTrue(saved.contains("sid=alpha123"))
            assertTrue(saved.contains("token=beta456"))
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testLenientLastUpdateTimeAndLoudCorruptBookSourceError() {
        val host = PurePlatformHost()
        // Blank lastUpdateTime should parse cleanly (no longer fails Gson Long adapter!)
        val validBlankTime = """{"bookSourceUrl":"https://ok.test","bookSourceName":"OK","lastUpdateTime":""}"""
        val initRes = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf("mode" to "init", "sourceJson" to validBlankTime)), host)
        ).asJsonObject
        assertEquals("webView", initRes["mode"].asString)

        // Corrupt JSON must throw loudly instead of silently becoming empty BookSource()
        var threw = false
        try {
            LegadoEngine.invoke("source.login", gson.toJson(mapOf("mode" to "init", "sourceJson" to "{broken_json")), host)
        } catch (e: IllegalArgumentException) {
            threw = true
        }
        assertTrue("Corrupt BookSource JSON must throw IllegalArgumentException", threw)
    }

    @Test
    fun testUnifiedLoginEngineWithSourceLoginJsExtensionsForBookSourceAndHttpTts() {
        val host = PurePlatformHost()
        val bookSourceJson = """
            {
              "bookSourceUrl": "https://login-ext.test",
              "bookSourceName": "LoginExtSource",
              "loginUrl": "@js:function login() { source.putLoginHeader(JSON.stringify({Token: result.user})); } function fillDemo() { java.put('k1', 'v1'); java.copyText('copied_val'); java.upLoginData({user: 'demo_' + java.get('k1')}); java.toast('filled'); }",
              "loginUi": "[{name:'user',type:'text',default:'init'},{name:'mode',type:'toggle',chars:['A','B'],default:'A'},{name:'fill',type:'button',viewName:\"'填充:' + result.user\",action:'fillDemo()'}]"
            }
        """.trimIndent()

        // 1. init
        val initObj = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf("mode" to "init", "sourceJson" to bookSourceJson)), host)
        ).asJsonObject
        assertEquals("form", initObj["mode"].asString)
        val rows = initObj.getAsJsonArray("rows")
        assertEquals(3, rows.size())
        assertEquals("填充:init", rows[2].asJsonObject["displayName"].asString)

        // 2. form update persists toggle change without JVM trigger branching
        val toggleObj = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf(
                "mode" to "action",
                "rowName" to "mode",
                "sourceJson" to bookSourceJson,
                "formDataJson" to """{"user":"init","mode":"B"}"""
            )), host)
        ).asJsonObject
        assertTrue(toggleObj["ok"].asBoolean)
        assertEquals("B", toggleObj.getAsJsonObject("formValues")["mode"].asString)

        // 3. button action invokes SourceLoginJsExtensions (java.put/get/copyText/upLoginData/toast directly to host)
        val btnObj = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf(
                "mode" to "action",
                "rowName" to "fill",
                "sourceJson" to bookSourceJson,
                "formDataJson" to """{"user":"init","mode":"B"}"""
            )), host)
        ).asJsonObject
        assertTrue(btnObj["ok"].asBoolean)
        assertEquals("demo_v1", btnObj.getAsJsonObject("formValues")["user"].asString)
        assertTrue("Expected direct host toast containing 'filled' in ${host.prompts}", host.prompts.any { it.first == "toast" && it.second?.contains("filled") == true })
        assertEquals("填充:demo_v1", btnObj.getAsJsonArray("rows")[2].asJsonObject["displayName"].asString)
        assertTrue(host.prompts.any { it.first == "copyText" && it.second?.contains("copied_val") == true })

        // 4. submit + authInfo + clearAuth
        val submitObj = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf(
                "mode" to "submit",
                "sourceJson" to bookSourceJson,
                "formDataJson" to """{"user":"demo_v1","mode":"B"}"""
            )), host)
        ).asJsonObject
        assertTrue(submitObj["ok"].asBoolean)

        val authInfo = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf("mode" to "authInfo", "sourceJson" to bookSourceJson)), host)
        ).asJsonObject
        assertTrue(authInfo["rawLoginHeader"].asString.contains("demo_v1"))
        assertEquals("demo_v1", authInfo.getAsJsonObject("headers")["Token"].asString)

        // 5. Same unified login works for HttpTTS (sourceType = "httpTts")
        val ttsJson = """
            {
              "id": 9001,
              "name": "UnifiedTts",
              "url": "https://tts.test/speak",
              "loginUrl": "@js:function clearIt(){ java.clearTtsCache(); java.toast('cleared'); }",
              "loginUi": "[{name:'voice',type:'select',chars:['v1','v2'],default:'v1'},{name:'clr',type:'button',action:'clearIt()'}]"
            }
        """.trimIndent()
        val ttsBtn = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf(
                "sourceType" to "httpTts",
                "mode" to "action",
                "rowName" to "clr",
                "sourceJson" to ttsJson,
                "formDataJson" to """{"voice":"v2"}"""
            )), host)
        ).asJsonObject
        assertTrue(ttsBtn["ok"].asBoolean)
        assertTrue("Expected direct host toast containing 'cleared' in ${host.prompts}", host.prompts.any { it.first == "toast" && it.second?.contains("cleared") == true })
        val deadline = System.currentTimeMillis() + 1000L
        while (System.currentTimeMillis() < deadline && host.events.none { it.first == "readAloud" && it.second?.contains("clearTtsCache") == true }) {
            Thread.sleep(20)
        }
        assertTrue(host.events.any { it.first == "readAloud" && it.second?.contains("clearTtsCache") == true })
    }

    @Test
    fun testReplaceRuleDaoScopeExcludeScopeAndOrderParity() {
        val host = PurePlatformHost()
        val rulesJson = """
            [
              {"id":1,"name":"second","pattern":"A","replacement":"C","isEnabled":true,"isRegex":false,"scope":"目标书","scopeContent":true,"scopeTitle":false,"order":2},
              {"id":2,"name":"first","pattern":"A","replacement":"B","isEnabled":true,"isRegex":false,"scope":"目标书","scopeContent":true,"scopeTitle":false,"order":1},
              {"id":3,"name":"excluded","pattern":"B","replacement":"BAD","isEnabled":true,"isRegex":false,"scope":"","excludeScope":"https://excluded.origin","scopeContent":true,"scopeTitle":false,"order":3},
              {"id":4,"name":"otherBook","pattern":"B","replacement":"WRONG","isEnabled":true,"isRegex":false,"scope":"别的书","scopeContent":true,"scopeTitle":false,"order":4}
            ]
        """.trimIndent()
        val out = JsonParser.parseString(
            LegadoEngine.invoke("content.process", gson.toJson(mapOf(
                "bookJson" to """{"bookUrl":"https://excluded.origin/b/1","name":"目标书","origin":"https://excluded.origin"}""",
                "chapterJson" to """{"url":"https://excluded.origin/b/1/1","bookUrl":"https://excluded.origin/b/1","title":"第一章"}""",
                "rawContent" to "A",
                "rulesJson" to rulesJson,
                "includeTitle" to false,
                "useReplace" to true
            )), host)
        ).asJsonObject
        // Rule #2 (order=1: A->B) runs before Rule #1 (order=2: A->C); Rules #3 (excluded origin) & #4 (otherBook) skipped!
        assertEquals("B", out["content"].asString.trim())
    }
}
