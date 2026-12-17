package com.leaflow.legado.jvm

import com.google.gson.Gson
import com.google.gson.JsonParser
import io.legado.app.data.appDb
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.HttpTTS
import io.legado.app.data.entities.ReplaceRule
import io.legado.app.help.config.AppConfig
import io.legado.app.help.http.BackstageWebView
import kotlinx.coroutines.runBlocking
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.nio.charset.StandardCharsets
import java.nio.file.Files

class Phase1SqliteAndJniV3Test {
    private val gson = Gson()
    private lateinit var tempDir: File

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("legado-phase1-sqlite").toFile()
        LegadoEngine.initialize(tempDir.absolutePath)
    }

    @Test
    fun testDisklessEngineStoreAndRequestScopedDaos() {
        val source = BookSource(bookSourceUrl = "https://mem.test", bookSourceName = "内存测试源", enabled = true)
        val book = Book(bookUrl = "https://mem.test/b/1", origin = "https://mem.test", name = "三体📖", author = "刘慈欣")
        val ch = BookChapter(url = "https://mem.test/b/1/c1", title = "第一章 科学边界", bookUrl = "https://mem.test/b/1", index = 0)
        val rule = ReplaceRule(id = 42L, name = "去广告", pattern = "AD", replacement = "", isEnabled = true, isRegex = false)
        val tts = HttpTTS(id = 77L, name = "测试TTS", url = "https://tts.test/s")

        // Inside a request context, intra-call mutations are visible
        LegadoPlatformRegistry.withHost(object : LegadoPlatformPort {}) {
            appDb.bookSourceDao.insert(source)
            appDb.bookDao.insert(book)
            appDb.bookChapterDao.insert(ch)
            appDb.replaceRuleDao.insert(rule)
            appDb.httpTTSDao.insert(tts)
            appDb.cookieDao.insert(io.legado.app.data.entities.Cookie("mem.test", "sid=persist123"))
            appDb.cacheDao.insert(io.legado.app.data.entities.Cache("sourceVariable_https://mem.test", "v_ok", 0L))

            assertEquals("https://mem.test/b/1", appDb.bookDao.getBookByOrigin("三体📖", "https://mem.test")?.bookUrl)
            assertEquals("sid=persist123", appDb.cookieDao.get("mem.test")?.cookie)
            assertEquals("v_ok", appDb.cacheDao.get("sourceVariable_https://mem.test")?.value)
            assertEquals("内存测试源", appDb.bookSourceDao.getBookSource("https://mem.test")?.bookSourceName)
            assertEquals("第一章 科学边界", appDb.bookChapterDao.getChapter("https://mem.test/b/1", 0)?.title)
            assertEquals("去广告", appDb.replaceRuleDao.getById(42L)?.name)
            assertEquals("测试TTS", appDb.httpTTSDao.get(77L)?.name)
        }

        // Across a separate top-level request context, zero global entity leakage occurs and ZERO JVM JSON files are written
        LegadoPlatformRegistry.withHost(object : LegadoPlatformPort {}) {
            assertNull("Book must not leak across requests", appDb.bookDao.getBook("https://mem.test/b/1"))
            assertNull("BookSource must not leak across requests", appDb.bookSourceDao.getBookSource("https://mem.test"))
        }
        assertFalse("JVM must never write cookies.json", File(tempDir, "cookies.json").exists())
        assertFalse("JVM must never write kv_cache.json", File(tempDir, "kv_cache.json").exists())
    }

    @Test
    fun testHostStoreOpDelegationForCookiesAndKv() {
        val hostCookies = linkedMapOf<String, String>()
        val hostKv = linkedMapOf<String, Pair<String, Long>>()
        val storeHost = object : LegadoPlatformPort {
            override fun platformQuery(op: String, payloadJson: String?): String? {
                if (op != "store.op" || payloadJson == null) return null
                val req = JsonParser.parseString(payloadJson).asJsonObject
                return when (req.get("op")?.asString) {
                    "cookie.set" -> {
                        hostCookies[req.get("domain").asString] = req.get("value").asString
                        """{"ok":true}"""
                    }
                    "cookie.get" -> {
                        val v = hostCookies[req.get("domain").asString]
                        if (v != null) gson.toJson(mapOf("found" to true, "value" to v)) else """{"found":false}"""
                    }
                    "kv.set" -> {
                        hostKv[req.get("key").asString] = req.get("value").asString to req.get("deadline").asLong
                        """{"ok":true}"""
                    }
                    "kv.get" -> {
                        val hit = hostKv[req.get("key").asString]
                        if (hit != null) gson.toJson(mapOf("found" to true, "value" to hit.first, "deadline" to hit.second))
                        else """{"found":false}"""
                    }
                    else -> """{"ok":true}"""
                }
            }
        }
        LegadoPlatformRegistry.withHost(storeHost) {
            appDb.cookieDao.insert(io.legado.app.data.entities.Cookie("https://mig.test", "k=v123"))
            appDb.cacheDao.insert(io.legado.app.data.entities.Cache("sourceVariable_https://mig.test", "var_ok", 0L))
            assertEquals("k=v123", appDb.cookieDao.get("https://mig.test")?.cookie)
            assertEquals("var_ok", appDb.cacheDao.get("sourceVariable_https://mig.test")?.value)
        }
        assertEquals("k=v123", hostCookies["https://mig.test"])
        assertEquals("var_ok", hostKv["sourceVariable_https://mig.test"]?.first)
    }

    @Test
    fun testEngineCodecPreservesNullableBoxedLongAndStripsArrayTrailingCommas() {
        val ch = com.leaflow.legado.jvm.bridge.EngineCodec.parseChapter("""{"url":"https://b/1","title":"Ch1","start":null,"end":null}""")
        assertNotNull(ch)
        assertNull("Boxed Long? start must stay null instead of becoming 0L", ch!!.start)
        assertNull("Boxed Long? end must stay null instead of becoming 0L", ch.end)

        val cleaned = com.leaflow.legado.jvm.bridge.EngineCodec.stripTrailingCommas("""[{"name":"a",},{"name":"b",},]""")
        val arr = JsonParser.parseString(cleaned).asJsonArray
        assertEquals(2, arr.size())
    }

    @Test
    fun testDebugRecordingGateAndCleanBackstageWebViewEnvelope() {
        // Default OFF: recordLastRawResponse must not retain multi-MB HTML
        assertFalse(LegadoPlatformRegistry.debugRecordingEnabled)
        LegadoPlatformRegistry.recordLastRawResponse("<html>huge</html>")
        assertNull(LegadoPlatformRegistry.consumeLastRawResponse())

        // Clean JSON envelope for BackstageWebView without X-Legado-WebJs-* fake headers
        var capturedReqJson: String? = null
        val host = object : LegadoPlatformPort {
            override fun webViewLoad(requestJson: String): RawPlatformResponse {
                capturedReqJson = requestJson
                return RawPlatformResponse(url = "https://wv.test", body = "<html>ok</html>", statusCode = 200)
            }
        }
        LegadoPlatformRegistry.withHost(host, "https://wv.test") {
            runBlocking {
                val resp = BackstageWebView(
                    url = "https://wv.test",
                    javaScript = "1+1",
                    sourceRegex = ".*\\.m3u8",
                    isRule = true,
                    result = "seed"
                ).getStrResponse()
                assertEquals("<html>ok</html>", resp.body)
            }
        }
        val reqObj = JsonParser.parseString(capturedReqJson!!).asJsonObject
        assertEquals("https://wv.test", reqObj["url"].asString)
        assertEquals(".*\\.m3u8", reqObj["sourceRegex"].asString)
        assertTrue(reqObj["isRule"].asBoolean)
        assertFalse(reqObj["sessionId"].asString.isEmpty())
        val headersObj = reqObj.getAsJsonObject("headers")
        assertFalse("Must NOT tunnel X-Legado-WebJs-* inside HTTP headers", headersObj.keySet().any { it.startsWith("X-Legado-WebJs-") })
    }
}
