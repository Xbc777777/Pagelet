package com.leaflow.legado.jvm

import android.graphics.Color
import android.net.Uri
import android.os.Build
import android.text.TextUtils
import android.webkit.MimeTypeMap
import com.google.gson.Gson
import com.google.gson.JsonParser
import com.sun.net.httpserver.HttpServer
import io.legado.app.data.appDb
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.HttpTTS
import io.legado.app.help.CacheManager
import io.legado.app.help.http.CookieManager
import io.legado.app.help.http.CookieStore
import io.legado.app.help.http.okHttpClient
import io.legado.app.utils.ImageUtils
import io.legado.app.utils.SvgUtils
import okhttp3.Request
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.InetSocketAddress
import java.nio.charset.StandardCharsets
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/**
 * Engine-Level Conformance Suite verifying all 12 Legado JVM + Android OS Runtime Shim contracts.
 */
class EngineConformanceTest {
    private val gson = Gson()
    private lateinit var tempDir: File

    @Before
    fun setUp() {
        tempDir = File(System.getProperty("java.io.tmpdir"), "legado_conformance_${System.nanoTime()}").apply { mkdirs() }
        LegadoEngine.initialize(tempDir.absolutePath)
        appDb.cookieDao.clearAll()
        appDb.cacheDao.deleteByPrefix("")
    }

    private fun testHost(): LegadoPlatformPort = object : LegadoPlatformPort {
        override fun deviceInfo(): DeviceInfo = DeviceInfo(
            androidId = "conformance-ios-id",
            sandboxRootPath = File(tempDir, "sandbox").apply { mkdirs() }.absolutePath
        )
    }

    @Test
    fun test01_NativeOkHttpSingleHeaderAndRedirectCookieJarAndUaNull() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        var hop2HeaderCount = 0
        var hop2Cookie = ""
        server.createContext("/step1") { ex ->
            ex.responseHeaders.add("Set-Cookie", "sid=tok123; Path=/; HttpOnly")
            ex.responseHeaders.add("Location", "$base/step2")
            ex.sendResponseHeaders(302, -1)
            ex.close()
        }
        server.createContext("/step2") { ex ->
            hop2HeaderCount = ex.requestHeaders["X-Custom"]?.size ?: 0
            hop2Cookie = ex.requestHeaders.getFirst("Cookie") ?: ""
            val body = "ok:$hop2Cookie".toByteArray()
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            LegadoPlatformRegistry.withHost(testHost()) {
                val req = Request.Builder()
                    .url("$base/step1")
                    .header("X-Custom", "once")
                    .header(CookieManager.cookieJarHeader, "true")
                    .build()
                okHttpClient.newCall(req).execute().use { resp ->
                    assertEquals(200, resp.code)
                    assertNotNull(resp.priorResponse)
                    assertTrue(resp.body.string().contains("sid=tok123"))
                }
                assertEquals("Custom header must not be duplicated across redirects", 1, hop2HeaderCount)
                assertTrue(hop2Cookie.contains("sid=tok123"))
            }
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun test02_CookieIsolationAndRfc6265AttributeStripping() {
        val synced = mutableListOf<String>()
        val host = object : LegadoPlatformPort {
            override fun webCookies(op: String, payloadJson: String?): String? {
                if (op == "sync" && payloadJson != null) synced.add(payloadJson)
                return "ok"
            }
        }
        LegadoPlatformRegistry.withHost(host) {
            val url = "https://iso.example.com/book"
            CookieStore.setCookie(url, "auth=keep_me")
            CacheManager.putMemory("iso.example.com_session_cookie", "sess=alive")

            val cm = android.webkit.CookieManager.getInstance()
            cm.setCookie(url, "wv_tok=abc; Path=/; Domain=.example.com; Max-Age=3600; HttpOnly; Secure; SameSite=Lax")
            val wvGot = cm.getCookie(url)
            assertTrue("WebView cookie must contain wv_tok=abc, got: $wvGot", wvGot.contains("wv_tok=abc"))
            assertFalse("RFC 6265 attributes must be stripped, got: $wvGot", wvGot.contains("Max-Age", true) || wvGot.contains("HttpOnly", true))
            assertFalse("WebView setCookie must NOT pollute OkHttp CookieStore", CookieStore.getCookie(url).contains("wv_tok"))

            cm.removeSessionCookies(null)
            assertEquals("OkHttp session cookie must survive WebView removeSessionCookies", "sess=alive", CacheManager.getFromMemory("iso.example.com_session_cookie"))
            assertTrue(CookieStore.getCookie(url).contains("auth=keep_me"))
        }
    }

    @Test
    fun test03_ImageHeaderSniffByteLevelDecodeAndOfficialAndroidxLruCache() {
        // 1. Pure header-magic image check (replaces BitmapFactory pixel stack)
        val fakePng = ByteArray(24).apply {
            this[0] = 0x89.toByte(); this[1] = 0x50; this[2] = 0x4E; this[3] = 0x47
        }
        val fakeJpeg = byteArrayOf(0xFF.toByte(), 0xD8.toByte(), 0xFF.toByte(), 0xE0.toByte())
        val fakeGif = "GIF89a\u0001\u0000\u0001\u0000".toByteArray(StandardCharsets.US_ASCII)
        val fakeWebp = "RIFF\u0000\u0000\u0000\u0000WEBP".toByteArray(StandardCharsets.US_ASCII)
        val fakeSvg = """<svg width="24" height="24"></svg>""".toByteArray(StandardCharsets.UTF_8)
        assertTrue(ImageUtils.isImageHeader(fakePng))
        assertTrue(ImageUtils.isImageHeader(fakeJpeg))
        assertTrue(ImageUtils.isImageHeader(fakeGif))
        assertTrue(ImageUtils.isImageHeader(fakeWebp))
        assertTrue(ImageUtils.isImageHeader(fakeSvg))
        assertFalse(ImageUtils.isImageHeader("plain-not-image".toByteArray()))
        assertFalse(ImageUtils.isImageHeader(ByteArray(2)))

        // 2. Byte-level imageDecode XOR decryption still works 100% without android.graphics.Canvas
        val xorSource = BookSource(
            bookSourceUrl = "https://xor-img.test",
            bookSourceName = "XorImg",
            ruleContent = io.legado.app.data.entities.rule.ContentRule(
                imageDecode = """
                    var bos = new Packages.java.io.ByteArrayOutputStream(result.length);
                    for (var i = 0; i < result.length; i++) { bos.write((result[i] & 0xFF) ^ 0x5A); }
                    bos.toByteArray();
                """.trimIndent()
            )
        )
        val encrypted = ByteArray(fakeJpeg.size) { i -> (fakeJpeg[i].toInt() xor 0x5A).toByte() }
        LegadoPlatformRegistry.withHost(testHost()) {
            val decrypted = ImageUtils.decode("https://xor-img.test/1.jpg", encrypted, isCover = false, source = xorSource)
            assertArrayEquals(fakeJpeg, decrypted)
        }

        // 3. android.util.LruCache inherits official Google androidx.collection.LruCache
        val androidCache = android.util.LruCache<String, Int>(2)
        assertTrue(androidCache is androidx.collection.LruCache<*, *>)
        androidCache.put("a", 1)
        androidCache.put("b", 2)
        androidCache.put("c", 3)
        assertNull(androidCache.get("a"))
        assertEquals(3, androidCache.get("c"))
    }

    @Test
    fun test04_AndroidUriContractDecodeQueryPlusAndBuildUpon() {
        // Real AOSP Android 14 UriCodec decodes valid escapes and replaces malformed %ZZ without throwing
        assertEquals("100% ok", Uri.decode("100%25%20ok"))
        assertTrue(Uri.decode("100%25%20ok%20%ZZ").startsWith("100% ok \uFFFD"))
        val uri = Uri.parse("https://example.com:8080/a%20b?q=hello+world&k=a%2Bb#frag%201")
        assertEquals("hello world", uri.getQueryParameter("q"))
        assertEquals("a+b", uri.getQueryParameter("k"))
        val rebuilt = uri.buildUpon().appendQueryParameter("p", "2").build()
        assertTrue(rebuilt.toString().contains("/a%20b?"))
        assertTrue(rebuilt.toString().contains("p=2"))
        assertTrue(rebuilt.toString().endsWith("#frag%201"))
    }

    @Test
    fun test05_MainDispatcherConcurrencyNoCrash() {
        val count = 100
        val latch = CountDownLatch(count)
        val errors = AtomicInteger(0)
        for (i in 0 until count) {
            try {
                LegadoMainDispatcher.post { latch.countDown() }
            } catch (_: Throwable) {
                errors.incrementAndGet()
                latch.countDown()
            }
        }
        assertTrue(latch.await(10, TimeUnit.SECONDS))
        assertEquals("LegadoMainDispatcher.post must never throw", 0, errors.get())
    }

    @Test
    fun test06_HttpTtsRealOkHttpResponseAndErrorRecoveryInLoginCheckJs() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        val hits = AtomicInteger(0)
        server.createContext("/tts") { ex ->
            val n = hits.incrementAndGet()
            if (n == 1) {
                val msg = "token expired".toByteArray()
                ex.responseHeaders.add("Content-Type", "text/plain")
                ex.sendResponseHeaders(403, msg.size.toLong())
                ex.responseBody.use { it.write(msg) }
            } else {
                val audio = byteArrayOf(0x52, 0x49, 0x46, 0x46, 0x24, 0x00, 0x00, 0x00)
                ex.responseHeaders.add("Content-Type", "audio/wav")
                ex.sendResponseHeaders(200, audio.size.toLong())
                ex.responseBody.use { it.write(audio) }
            }
        }
        server.start()
        try {
            val tts = HttpTTS(
                id = 88L,
                name = "RealResponseTts",
                url = "$base/tts",
                loginCheckJs = """
                    if (result.code() == 403 && result.header('Content-Type') == 'text/plain') {
                        java.getResponse();
                    } else {
                        result;
                    }
                """.trimIndent()
            )
            val audio = LegadoEngine.invokeBinary(
                "tts.synthesize",
                gson.toJson(mapOf("httpTtsJson" to gson.toJson(tts), "speakText" to "hi", "speakSpeed" to 10)),
                null,
                testHost()
            )
            assertEquals(8, audio.size)
            assertEquals(2, hits.get())
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun test07_ReplaceRuleJsWithChapterBookViaSingleContentProcessor() {
        val rulesJson = """[{"id":1,"name":"jsRule","pattern":"\\[TAG\\]","replacement":"@js:chapter.title + ':' + book.name","isEnabled":true,"isRegex":true,"scopeContent":true,"scopeTitle":false}]"""
        val out = JsonParser.parseString(
            LegadoEngine.invoke("content.process", gson.toJson(mapOf(
                "rawContent" to "第一段\n前[TAG]后",
                "rulesJson" to rulesJson,
                "includeTitle" to false,
                "useReplace" to true,
                "bookJson" to """{"bookUrl":"https://b/1","name":"剑来","origin":"https://b"}""",
                "chapterJson" to """{"url":"https://b/1/1","bookUrl":"https://b/1","title":"第一章"}"""
            )), testHost())
        ).asJsonObject["content"].asString
        assertTrue("Expected chapter+book JS replace output, got: $out", out.contains("前第一章:剑来后"))
    }

    @Test
    fun test08_BookContentReturnsVerbatimImgTagsWithoutZwspOrCommentExtraction() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        server.createContext("/ch1") { ex ->
            val html = """<html><body><div id="c">正文一段</div></body></html>""".toByteArray()
            ex.responseHeaders.add("Content-Type", "text/html; charset=utf-8")
            ex.sendResponseHeaders(200, html.size.toLong())
            ex.responseBody.use { it.write(html) }
        }
        server.start()
        try {
            val src = gson.toJson(mapOf(
                "bookSourceUrl" to base,
                "bookSourceName" to "VerbatimImgTest",
                "ruleContent" to mapOf(
                    "content" to """@js:result; '正文一段<img src="https://cdn.test/1.jpg,{"headers":{"Referer":"https://manga.test/"}}"><img src="https://cdn.test/c.png,{"click":"alert(1)"}">'"""
                )
            ))
            val res = JsonParser.parseString(
                LegadoEngine.invoke("book.content", gson.toJson(mapOf(
                    "sourceJson" to src,
                    "bookJson" to gson.toJson(mapOf("bookUrl" to "$base/b1", "name" to "B")),
                    "chapterJson" to gson.toJson(mapOf("url" to "$base/ch1", "title" to "Ch1"))
                )), testHost())
            ).asJsonObject
            val content = res["content"].asString
            assertFalse("JVM book.content must NOT inject ZWSP markers", content.contains("\u200B"))
            assertFalse("JVM book.content must NOT emit comments DTO", res.has("comments"))
            assertTrue("JVM book.content must preserve verbatim <img> with click option", content.contains(""""click":"alert(1)""""))
            assertTrue("JVM book.content must preserve verbatim <img> with headers option", content.contains(""""Referer":"https://manga.test/""""))
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun test09_WebJsSessionConcurrentPromiseAllAndTypedArgs() {
        val src = BookSource(bookSourceUrl = "https://wjs.test", bookSourceName = "WjsTest")
        val host = testHost()
        val open = JsonParser.parseString(
            LegadoEngine.invoke("webjs.session", gson.toJson(mapOf("op" to "open", "sourceJson" to gson.toJson(src), "baseUrl" to "https://wjs.test")), host)
        ).asJsonObject
        val sid = open["sessionId"].asString
        try {
            // Concurrent async `run` calls must not clobber each other
            val pool = Executors.newFixedThreadPool(4)
            val results = (1..4).map { idx ->
                pool.submit<String> {
                    val out = JsonParser.parseString(
                        LegadoEngine.invoke("webjs.session", gson.toJson(mapOf(
                            "op" to "invoke",
                            "sessionId" to sid,
                            "funName" to "run",
                            "args" to listOf("java.base64Encode('item_$idx')")
                        )), host)
                    ).asJsonObject
                    out["value"].asString
                }
            }.map { it.get(10, TimeUnit.SECONDS) }
            pool.shutdown()
            assertEquals(4, results.distinct().size)

            // Typed JSON args (boolean/number/null) preserved in buildInvocationScript
            val typedOut = JsonParser.parseString(
                LegadoEngine.invoke("webjs.session", gson.toJson(mapOf(
                    "op" to "invoke",
                    "sessionId" to sid,
                    "funName" to "put",
                    "args" to listOf("flag", "yes")
                )), host)
            ).asJsonObject
            assertTrue(typedOut["ok"].asBoolean)
        } finally {
            LegadoEngine.invoke("webjs.session", gson.toJson(mapOf("op" to "close", "sessionId" to sid)), host)
        }
    }

    @Test
    fun test10_InfoMapNonDestructiveMergeAndPureInMemoryParseBookSource() {
        val host = testHost()
        val srcJson = """
            {
              "bookSourceUrl": "https://info.test",
              "bookSourceName": "InfoTest",
              "exploreUrl": "@js:JSON.stringify([{title: infoMap.get('savedKey') || 'MISSING', url: '/list'}])"
            }
        """.trimIndent()
        // Pre-seed persisted InfoMap in CacheManager
        CacheManager.put("infoMap_https://info.test", """{"savedKey":"PERSISTED_VAL"}""")
        // Passing empty "{}" infoMapJson MUST NOT wipe persisted InfoMap!
        val out = JsonParser.parseString(
            LegadoEngine.invoke("book.explore", gson.toJson(mapOf(
                "mode" to "kinds",
                "sourceJson" to srcJson,
                "infoMapJson" to "{}",
                "forceRefresh" to true
            )), host)
        ).asJsonObject
        assertEquals("PERSISTED_VAL", out.getAsJsonArray("kinds")[0].asJsonObject["title"].asString)
        // parseBookSource must be pure in-memory (must NOT auto-insert into bookSourceDao)
        assertNull(appDb.bookSourceDao.getBookSource("https://info.test"))
    }

    @Test
    fun test11_LoginViewNameCompoundJsAndButtonUpLoginDataAndPayAction() {
        val host = testHost()
        val srcJson = """
            {
              "bookSourceUrl": "https://paylogin.test",
              "bookSourceName": "PayLogin",
              "loginUrl": "@js:function toggleBtn(){ java.upLoginData({btn1: '已签到'}); }",
              "loginUi": "[{name:'field1',type:'text',viewName:\"'状态:' + '就绪'\"},{name:'btn1',type:'button',action:'toggleBtn()'}]",
              "ruleContent": {
                "payAction": "@js:title === 'VIP章' && src === null && typeof java.toast === 'function' ? 'true' : 'false'"
              }
            }
        """.trimIndent()
        val initObj = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf("mode" to "init", "sourceJson" to srcJson)), host)
        ).asJsonObject
        assertEquals("状态:就绪", initObj.getAsJsonArray("rows")[0].asJsonObject["displayName"].asString)

        val actObj = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf(
                "mode" to "action", "rowName" to "btn1", "sourceJson" to srcJson, "formDataJson" to "{}"
            )), host)
        ).asJsonObject
        assertEquals("已签到", actObj.getAsJsonArray("rows")[1].asJsonObject["displayName"].asString)
        // Button display override must NOT pollute persisted loginInfo!
        val stateObj = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf("mode" to "getState", "sourceJson" to srcJson)), host)
        ).asJsonObject
        assertFalse("Button display override must not pollute loginInfo", stateObj.getAsJsonObject("loginInfo").has("btn1"))

        val payObj = JsonParser.parseString(
            LegadoEngine.invoke("book.action", gson.toJson(mapOf(
                "op" to "payAction",
                "sourceJson" to srcJson,
                "bookJson" to """{"bookUrl":"https://paylogin.test/b1","name":"B","durChapterPos":12.75}""",
                "chapterJson" to """{"url":"https://paylogin.test/b1/1","title":"VIP章"}"""
            )), host)
        ).asJsonObject
        assertTrue(payObj["paid"].asBoolean)
    }

    @Test
    fun test12_SvgUtilsTextUtilsBuildMimeTypeAndSandboxDataDir() {
        val svg = """<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 320 240"></svg>"""
        assertEquals(320 to 240, SvgUtils.getSize(ByteArrayInputStream(svg.toByteArray(StandardCharsets.UTF_8))))
        assertTrue(TextUtils.isDigitsOnly("123456"))
        assertFalse(TextUtils.isDigitsOnly("12a"))
        assertArrayEquals(arrayOf("a", "b", ""), TextUtils.split("a,b,", ","))
        assertTrue(Build.FINGERPRINT.isNotEmpty())
        // Official AOSP debian.mime.types + android.mime.types mappings
        assertEquals("audio/mpeg", MimeTypeMap.getSingleton().getMimeTypeFromExtension("m4a"))
        assertEquals("image/svg+xml", MimeTypeMap.getSingleton().getMimeTypeFromExtension("svg"))
        assertEquals("application/epub+zip", MimeTypeMap.getSingleton().getMimeTypeFromExtension("epub"))
        assertEquals("image/webp", MimeTypeMap.getSingleton().getMimeTypeFromExtension("webp"))

        LegadoPlatformRegistry.withHost(testHost()) {
            // Dedicated dataDir subdirectories (cache/files/ext_cache/acache) and sandboxRootDir must be allowed
            val inDataCache = File(tempDir, "cache/test_ok.txt")
            assertEquals(inDataCache.canonicalFile, LegadoPlatformRegistry.resolveSafeSandboxFile(inDataCache))
            val inSandbox = File(LegadoPlatformRegistry.sandboxRootDir(), "sub.txt")
            assertEquals(inSandbox.canonicalFile, LegadoPlatformRegistry.resolveSafeSandboxFile(inSandbox))
            // Sensitive root files in dataDir (.android_id, cookies.json) must be rejected
            val rootSensitive = runCatching {
                LegadoPlatformRegistry.resolveSafeSandboxFile(File(tempDir, ".android_id"))
            }.exceptionOrNull()
            assertTrue("Root .android_id in dataDir must be blocked", rootSensitive is SecurityException)
        }
    }

    @Test
    fun test13_RequestContextPropagatesAcrossDispatchersAndEntityHostQuery() {
        val hostQueries = AtomicInteger(0)
        val host = object : LegadoPlatformPort {
            override fun platformQuery(op: String, payloadJson: String?): String? {
                if (op == "entity.get" && payloadJson != null) {
                    hostQueries.incrementAndGet()
                    val req = JsonParser.parseString(payloadJson).asJsonObject
                    if (req["kind"].asString == "bookSource" && req["key"].asString == "https://remote.host.test") {
                        return """{"bookSourceUrl":"https://remote.host.test","bookSourceName":"RemoteHostSrc"}"""
                    }
                    if (req["kind"].asString == "book" && req["bookUrl"].asString == "https://remote.host.test/b1") {
                        return """{"bookUrl":"https://remote.host.test/b1","name":"RemoteBook","origin":"https://remote.host.test"}"""
                    }
                }
                return null
            }
        }
        val activeSrc = BookSource(bookSourceUrl = "https://active.ctx.test", bookSourceName = "ActiveCtx")
        val latch = CountDownLatch(1)
        var seenKeyOnMain: String? = null
        var resolvedActiveOnMain: String? = null
        var resolvedRemoteOnMain: String? = null

        LegadoPlatformRegistry.withHost(host, sourceKey = activeSrc.bookSourceUrl, activeSource = activeSrc) {
            LegadoMainDispatcher.post {
                seenKeyOnMain = LegadoPlatformRegistry.activeSourceKey()
                // Active source hits RequestContext in O(1) with ZERO host query
                resolvedActiveOnMain = appDb.bookSourceDao.getBookSource("https://active.ctx.test")?.bookSourceName
                // Non-active source lazily queries Swift host via entity.get
                resolvedRemoteOnMain = appDb.bookSourceDao.getBookSource("https://remote.host.test")?.bookSourceName
                latch.countDown()
            }
        }
        assertTrue(latch.await(5, TimeUnit.SECONDS))
        assertEquals("https://active.ctx.test", seenKeyOnMain)
        assertEquals("ActiveCtx", resolvedActiveOnMain)
        assertEquals("RemoteHostSrc", resolvedRemoteOnMain)
        assertEquals("Only non-active entity lookup should invoke host entity.get", 1, hostQueries.get())
    }

    @Test
    fun test14_PushRuntimeConfigZeroPullAndDisklessHostStore() {
        val pullCalls = AtomicInteger(0)
        val storeOps = mutableListOf<String>()
        val host = object : LegadoPlatformPort {
            override fun platformQuery(op: String, payloadJson: String?): String? {
                if (op == "uiAppearance" || op == "deviceInfo") pullCalls.incrementAndGet()
                if (op == "store.op" && payloadJson != null) {
                    storeOps.add(payloadJson)
                    return """{"ok":true}"""
                }
                return null
            }
        }
        try {
            LegadoEngine.updateRuntimeConfig(
                """{"androidId":"pushed-id","userAgent":"PushedUA/2.0","isDark":false,"bgStr":"#F7F3E9","bgStrNight":"#111111","textColor":"#222222","textColorNight":"#EEEEEE","textSize":22}"""
            )
            // Partial dark-mode toggle must preserve night colors instead of overwriting with light colors
            LegadoEngine.updateRuntimeConfig("""{"isDark":true}""")
            LegadoPlatformRegistry.withHost(host) {
                assertEquals("PushedUA/2.0", io.legado.app.help.config.AppConfig.userAgent)
                assertEquals("PushedUA/2.0", android.webkit.WebSettings.getDefaultUserAgent(null))
                assertTrue(io.legado.app.help.config.AppConfig.isNightTheme)
                assertEquals("#111111", io.legado.app.help.config.ReadBookConfig.durConfig.bgStrNight)
                assertEquals("#EEEEEE", io.legado.app.help.config.ReadBookConfig.durConfig.textColorNight)
                assertEquals(22, io.legado.app.help.config.ReadBookConfig.durConfig.textSize)
                assertEquals(22, io.legado.app.help.config.ReadBookConfig.durConfig.toMap()["textSize"])
                assertEquals("pushed-id", host.getAndroidId())

                CookieStore.setCookie("https://flush.example.com", "k=persisted")
                CacheManager.put("flush_key", "flush_val")
            }
            assertEquals("Push config must serve all hot-path reads with ZERO pull JNI", 0, pullCalls.get())
            assertTrue("Cookie writes must delegate to Swift store.op", storeOps.any { it.contains("cookie.set") && it.contains("persisted") })
            assertTrue("KV writes must delegate to Swift store.op", storeOps.any { it.contains("kv.set") && it.contains("flush_val") })
            assertFalse("Diskless JVM must not create cookies.json", File(tempDir, "cookies.json").exists())
            assertFalse("Diskless JVM must not create kv_cache.json", File(tempDir, "kv_cache.json").exists())
        } finally {
            com.leaflow.legado.spi.RuntimeConfigSnapshot.resetForTest()
        }
    }

    @Test
    fun test15_WebViewActivityForwardsJsInjectionAndCapturesReturnedCookies() {
        var capturedJsInjection: String? = null
        val host = object : LegadoPlatformPort {
            override fun presentUiPrompt(kind: String, metaJson: String?, binaryData: ByteArray?): RawPlatformResponse? {
                if (kind == "browser" && metaJson != null) {
                    val obj = JsonParser.parseString(metaJson).asJsonObject
                    capturedJsInjection = obj.get("jsInjection")?.takeIf { !it.isJsonNull }?.asString
                    return RawPlatformResponse(
                        url = "https://verify.example.com/done",
                        body = "<html>verified</html>",
                        statusCode = 200,
                        cookieHeader = "cf_clearance=ok999"
                    )
                }
                return null
            }
        }
        val src = BookSource(bookSourceUrl = "https://verify.example.com", bookSourceName = "VerifySrc")
        LegadoPlatformRegistry.withHost(host, sourceKey = src.bookSourceUrl, activeSource = src) {
            val res = io.legado.app.help.source.SourceVerificationHelp.getVerificationResult(
                source = src,
                url = "https://verify.example.com/check",
                title = "Verify",
                useBrowser = true,
                refetchAfterSuccess = false,
                html = "<html><body>check</body></html>"
            )
            assertEquals("<html>verified</html>", res.second)
            assertFalse("Local HTML verification must forward JS_INJECTION2", capturedJsInjection.isNullOrBlank())
            assertTrue("Returned RawPlatformResponse.cookieHeader must be saved to CookieStore",
                CookieStore.getCookie("https://verify.example.com").contains("cf_clearance=ok999"))
        }
    }

    @Test
    fun test16_RhinoSandboxBlocksCompanionJniAndFileSandboxBlocksEscape() {
        assertFalse(
            "RhinoClassShutter must block JniPlatformBridge\$Companion via com.leaflow package prefix",
            com.script.rhino.RhinoClassShutter.visibleToScripts("com.leaflow.legado.jvm.JniPlatformBridge\$Companion")
        )
        assertFalse(
            "RhinoClassShutter must block LegadoEngine",
            com.script.rhino.RhinoClassShutter.visibleToScripts("com.leaflow.legado.jvm.LegadoEngine")
        )
        assertFalse(
            "RhinoClassShutter must block LegadoMediaAndRuleUtils",
            com.script.rhino.RhinoClassShutter.visibleToScripts("com.leaflow.legado.jvm.LegadoMediaAndRuleUtils")
        )

        assertFalse(
            "RhinoClassShutter must block ACache",
            com.script.rhino.RhinoClassShutter.visibleToScripts("io.legado.app.utils.ACache")
        )
        assertFalse(
            "RhinoClassShutter must block SvgUtils",
            com.script.rhino.RhinoClassShutter.visibleToScripts("io.legado.app.utils.SvgUtils")
        )
        assertFalse(
            "RhinoClassShutter must block BackstageWebView",
            com.script.rhino.RhinoClassShutter.visibleToScripts("io.legado.app.help.http.BackstageWebView")
        )

        LegadoPlatformRegistry.withHost(testHost()) {
            var escaped = false
            try {
                LegadoPlatformRegistry.resolveSafeSandboxFile(File("/etc/hosts"))
            } catch (_: SecurityException) {
                escaped = true
            }
            assertTrue("resolveSafeSandboxFile must reject paths outside sandbox", escaped)
            assertNull("SvgUtils.getSize must reject paths outside sandbox", io.legado.app.utils.SvgUtils.getSize("/etc/hosts"))
        }
    }

    @Test
    fun test17_ResponseCharsetDecoderUpstreamPriorityAndCronetNoLeak() {
        val gbkText = "中文书源显式编码优先"
        val gbkBytes = gbkText.toByteArray(java.nio.charset.Charset.forName("GB18030"))
        // Even if server sends wrong Content-Type ISO-8859-1, explicit book-source charset ("gbk") MUST win (1:1 OkHttpUtils.kt:83-85)
        val decodedExplicit = com.leaflow.legado.bridge.ResponseCharsetDecoder.decode(gbkBytes, "gbk", "text/html; charset=ISO-8859-1")
        assertEquals(gbkText, decodedExplicit)

        // Without explicit charset, <meta charset="gbk"> via upstream EncodingDetect + Jsoup must decode cleanly
        val metaHtml = "<html><head><meta charset=\"gbk\"></head><body>$gbkText</body></html>".toByteArray(java.nio.charset.Charset.forName("GB18030"))
        assertTrue(com.leaflow.legado.bridge.ResponseCharsetDecoder.decode(metaHtml, null, "text/html").contains(gbkText))

        // AppConfig.isCronet must be false after initialize() so upstream AnalyzeUrl.customIp is never leaked
        assertFalse("AppConfig.isCronet must stay false at runtime", io.legado.app.help.config.AppConfig.isCronet)
    }

    @Test
    fun test18_ReplaceRuleReDoSInterruptibleTimeoutAndHonestTestError() {
        val evilText = "a".repeat(32) + "X"
        val start = System.currentTimeMillis()
        val resObj = JsonParser.parseString(
            LegadoEngine.invoke("content.process", gson.toJson(mapOf(
                "op" to "testRule",
                "text" to evilText,
                "pattern" to "^(.*a){28}!$",
                "replacement" to "X",
                "isRegex" to true,
                "timeoutMs" to 150L
            )), testHost())
        ).asJsonObject
        val elapsed = System.currentTimeMillis() - start
        assertTrue("ReDoS backtracking must abort promptly (< 2000ms), took ${elapsed}ms", elapsed < 2000L)
        assertTrue("content.process(testRule) must surface timeout error instead of silently swallowing: $resObj", resObj.has("error"))

        val syntaxErrObj = JsonParser.parseString(
            LegadoEngine.invoke("content.process", gson.toJson(mapOf(
                "op" to "testRule",
                "text" to "abc",
                "pattern" to "[unclosed",
                "replacement" to "X",
                "isRegex" to true
            )), testHost())
        ).asJsonObject
        assertTrue("content.process(testRule) must surface invalid regex syntax error", syntaxErrObj.has("error"))
    }

    @Test
    fun test19_CookieManagerMaxAgeZeroDeletes() {
        val cm = android.webkit.CookieManager.getInstance()
        cm.removeAllCookies(null)
        val url = "https://del.example.com/page"
        cm.setCookie(url, "tok=alive; Max-Age=3600; Path=/")
        assertTrue(cm.getCookie(url).contains("tok=alive"))

        // Max-Age=0 MUST delete the cookie instead of persisting it!
        cm.setCookie(url, "tok=; Max-Age=0; Path=/")
        assertFalse("Max-Age=0 must delete cookie, got: ${cm.getCookie(url)}", cm.getCookie(url).contains("tok="))

        // Past Expires MUST also delete the cookie
        cm.setCookie(url, "tok2=v2; Max-Age=3600")
        assertTrue(cm.getCookie(url).contains("tok2=v2"))
        cm.setCookie(url, "tok2=; Expires=Thu, 01 Jan 1970 00:00:00 GMT")
        assertFalse("Past Expires must delete cookie, got: ${cm.getCookie(url)}", cm.getCookie(url).contains("tok2="))
    }

    @Test
    fun test20_BrokenWiringFixed_ParagraphIndent_RefreshExplore_ChapterOverlay_ReplaceScope() {
        try {
            // 1. ReadBookConfig.paragraphIndent reads directly from RuntimeConfigSnapshot
            LegadoEngine.updateRuntimeConfig("""{"paragraphIndent":"    "}""")
            assertEquals("    ", io.legado.app.help.config.ReadBookConfig.paragraphIndent)

            // 2. ReplaceRuleDao.matchesScope is ASCII case-insensitive (SQLite LIKE '%' || :origin || '%' parity)
            val rule = io.legado.app.data.entities.ReplaceRule(id = 77L, name = "ci", scope = "ExampleBook", excludeScope = "https://BlockedOrigin.test")
            assertTrue(io.legado.app.data.ReplaceRuleDao.matchesScope(rule, "examplebook", "https://other.test"))
            assertFalse(io.legado.app.data.ReplaceRuleDao.matchesScope(rule, "examplebook", "https://blockedorigin.test"))

            // 3. Single-chapter update in BookChapterDao must NOT shadow full host TOC, and delete tombstone prevents resurrection
            val hostChaptersJson = gson.toJson(listOf(
                mapOf("url" to "https://b/c1", "title" to "Ch1", "index" to 0, "bookUrl" to "https://b"),
                mapOf("url" to "https://b/c2", "title" to "Ch2", "index" to 1, "bookUrl" to "https://b")
            ))
            val host = object : LegadoPlatformPort {
                override fun platformQuery(op: String, payloadJson: String?): String? {
                    if (op == "entity.get" && payloadJson != null && payloadJson.contains("\"chapters\"")) {
                        return hostChaptersJson
                    }
                    return null
                }
            }
            LegadoPlatformRegistry.withHost(host) {
                val updatedCh1 = io.legado.app.data.entities.BookChapter(url = "https://b/c1", title = "Ch1-Edited", index = 0, bookUrl = "https://b")
                appDb.bookChapterDao.update(updatedCh1)
                val toc = appDb.bookChapterDao.getChapterList("https://b")
                assertEquals("Updating 1 chapter must preserve full host TOC", 2, toc.size)
                assertEquals("Ch1-Edited", toc[0].title)
                assertEquals("Ch2", toc[1].title)

                // Delete tombstone prevents immediate resurrection within this request
                appDb.bookChapterDao.delByBook("https://b")
                assertTrue("Deleted book chapters must not resurrect", appDb.bookChapterDao.getChapterList("https://b").isEmpty())
            }
            // Fresh request sees clean host TOC with zero cross-request tombstone leakage
            LegadoPlatformRegistry.withHost(host) {
                assertEquals(2, appDb.bookChapterDao.getChapterList("https://b").size)
            }
        } finally {
            com.leaflow.legado.spi.RuntimeConfigSnapshot.resetForTest()
        }
    }

    @Test
    fun test21_AndroidShimContracts_Color_Uri_Mime_Html_UrlUtil_ACache_SparseArray() {
        // 1. Color.parseColor & RGB helpers
        assertEquals(Color.RED, Color.parseColor("#FF0000"))
        assertEquals(0x80, Color.alpha(Color.argb(0x80, 10, 20, 30)))

        // 2. Uri surrogate pair, fromFile file:///, %2F path segment, buildUpon
        val emojiUri = Uri.parse("https://example.com/😀?q=1")
        assertFalse("UTF-16 surrogate pair must not corrupt to replacement char", emojiUri.toString().contains("%EF%BF%BD"))
        assertTrue(Uri.fromFile(File("/tmp/demo.txt")).toString().startsWith("file:///"))
        assertEquals("file:///a/b", Uri.parse("file:///a/b").buildUpon().build().toString())
        assertEquals(listOf("a/b", "c"), Uri.parse("https://example.com/a%2Fb/c").pathSegments)

        // 3. Official AOSP MimeTypeMap + Debian/Android MIME database
        assertEquals("", MimeTypeMap.getFileExtensionFromUrl("https://example.com/"))
        assertEquals("epub", MimeTypeMap.getFileExtensionFromUrl("https://example.com/books/test.epub?dl=1"))
        assertEquals("application/xhtml+xml", MimeTypeMap.getSingleton().getMimeTypeFromExtension("xhtml"))
        assertEquals("epub", MimeTypeMap.getSingleton().getExtensionFromMimeType("application/epub+zip"))

        // 4. Html.fromHtml block separation
        val htmlText = android.text.Html.fromHtml("<p>hello</p>world", android.text.Html.FROM_HTML_MODE_COMPACT).toString()
        assertTrue("Closing </p> must separate from trailing text, got: $htmlText", htmlText.contains("hello\nworld"))

        // 5. URLUtil.guessFileName respects Content-Disposition & mimeType
        assertEquals("chapter1.epub", android.webkit.URLUtil.guessFileName("https://a.com/dl?id=1", "attachment; filename=\"chapter1.epub\"", "application/epub+zip"))
        assertEquals("dl.epub", android.webkit.URLUtil.guessFileName("https://a.com/dl#frag", null, "application/epub+zip"))

        // 6. LibArchiveUtils rejects corrupt/unrecognized formats honestly (no blind Format.TAR guess)
        val corruptFile = File(tempDir, "not_an_archive.bin").apply { writeBytes("plain garbage bytes".toByteArray()) }
        var rejectedCorrupt = false
        try {
            io.legado.app.utils.compress.LibArchiveUtils.getFilesName(corruptFile)
        } catch (_: java.io.IOException) {
            rejectedCorrupt = true
        }
        assertTrue("LibArchiveUtils must reject unrecognized archive formats", rejectedCorrupt)

        // 7. ACache enforces maxCount LRU eviction inside sandbox
        val cacheDir = File(tempDir, "acache/acache_lru").apply { mkdirs() }
        val ac = io.legado.app.utils.ACache.get(cacheDir, maxSize = 10_000L, maxCount = 2)
        ac.put("k1", "v1"); Thread.sleep(15)
        ac.put("k2", "v2"); Thread.sleep(15)
        ac.put("k3", "v3")
        assertNull("Oldest ACache entry must be evicted when exceeding maxCount", ac.getAsString("k1"))
        assertEquals("v3", ac.getAsString("k3"))

        // 8. SparseArray.clone() deep copy
        val sa1 = android.util.SparseArray<String>()
        sa1.put(1, "one")
        val sa2 = sa1.clone()
        sa2.put(1, "changed")
        assertEquals("SparseArray.clone must not alias backing map", "one", sa1.get(1))
    }

    @Test
    fun test22_Phase5AndroidRuntimeHardeningContracts() {
        // 1. CookieManager preserves cookies literally named path/domain/priority/expires/max-age at segment 0
        val recordedCookies = LinkedHashMap<String, String>()
        val removedKeys = mutableListOf<String>()
        android.webkit.CookieManager.installBridge(object : android.webkit.CookieManager.Bridge {
            override fun getCookie(url: String): String = recordedCookies[url].orEmpty()
            override fun hasCookies(): Boolean = recordedCookies.isNotEmpty()
            override fun setCookie(url: String, kvCookie: String, isPersistent: Boolean) {
                recordedCookies[url] = kvCookie
            }
            override fun removeCookieKey(url: String, cookieName: String) {
                removedKeys.add(cookieName)
            }
            override fun removeAllCookies() { recordedCookies.clear() }
            override fun removeSessionCookies() {}
        })
        try {
            val cm = android.webkit.CookieManager.getInstance()
            cm.setCookie("https://c.test", "path=myPathVal; Path=/; HttpOnly; Secure")
            assertEquals("path=myPathVal", recordedCookies["https://c.test"])
            cm.setCookie("https://c.test", "domain=myDom; Domain=.c.test; Max-Age=3600")
            assertEquals("domain=myDom", recordedCookies["https://c.test"])
            cm.setCookie("https://c.test", "priority=high; Priority=High")
            assertEquals("priority=high", recordedCookies["https://c.test"])
            cm.setCookie("https://c.test", "max-age=7; Max-Age=0")
            assertTrue("Expired cookie named max-age must still remove key 'max-age'", removedKeys.contains("max-age"))
        } finally {
            com.leaflow.legado.spi.LegadoCookieManagerBridge.install()
        }

        // 2. Html.fromHtml whitespace collapse, FROM_HTML_SEPARATOR_LINE_BREAK_* flags, and preserved explicit <br>
        assertEquals("hello world", android.text.Html.fromHtml("hello   \n\t  world", android.text.Html.FROM_HTML_MODE_COMPACT).toString())
        assertEquals("A\nB", android.text.Html.fromHtml("<p>A</p><p>B</p>", android.text.Html.FROM_HTML_SEPARATOR_LINE_BREAK_PARAGRAPH).toString())
        assertEquals("A\n\nB", android.text.Html.fromHtml("<p>A</p><p>B</p>", android.text.Html.FROM_HTML_MODE_LEGACY).toString())
        assertEquals("\nExplicit\n", android.text.Html.fromHtml("<br>Explicit<br>", android.text.Html.FROM_HTML_MODE_COMPACT).toString())

        // 9. Uri.encode non-ASCII allow + opaque URI preservation across buildUpon()
        assertEquals("中%E6%96%87", Uri.encode("中文", "中"))
        val mailto = Uri.parse("mailto:reader@example.com#sig")
        assertTrue(mailto.isOpaque)
        assertEquals("mailto:reader@example.com#sig", mailto.buildUpon().build().toString())

        // 10. URLUtil.guessFileName preserves %23/%3F in filename + decodes RFC 5987 filename*
        assertEquals(
            "a#b?c.txt",
            android.webkit.URLUtil.guessFileName("https://cdn.test/files/a%23b%3Fc.txt?token=1#top", null, "text/plain")
        )
        assertEquals(
            "中文报告.pdf",
            android.webkit.URLUtil.guessFileName("https://cdn.test/dl", "attachment; filename*=UTF-8''%E4%B8%AD%E6%96%87%E6%8A%A5%E5%91%8A.pdf", "application/pdf")
        )

        // 11. Official AOSP Base64 round-trip (URL_SAFE, NO_WRAP, NO_PADDING) + lenient non-alphabet skipping
        val sampleBytes = byteArrayOf(0xFB.toByte(), 0xEF.toByte(), 0xBE.toByte(), 0xFF.toByte())
        val urlSafeEnc = android.util.Base64.encodeToString(sampleBytes, android.util.Base64.URL_SAFE or android.util.Base64.NO_WRAP or android.util.Base64.NO_PADDING)
        assertFalse(urlSafeEnc.contains('+') || urlSafeEnc.contains('/') || urlSafeEnc.contains('='))
        assertArrayEquals(sampleBytes, android.util.Base64.decode(urlSafeEnc, android.util.Base64.URL_SAFE))
        val stdEnc = android.util.Base64.encodeToString(sampleBytes, android.util.Base64.NO_WRAP)
        assertArrayEquals(sampleBytes, android.util.Base64.decode(stdEnc, android.util.Base64.DEFAULT))
        // AOSP Base64 rejects truncated 1-char tail (rem == 1) with IllegalArgumentException
        assertTrue(runCatching { android.util.Base64.decode("A", android.util.Base64.DEFAULT) }.exceptionOrNull() is IllegalArgumentException)

        // 11b. Official androidx.collection.SparseArrayCompat inheritance + AOSP 17 named colors + Rhino libcore block
        val saCompat = android.util.SparseArray<String>()
        assertTrue("android.util.SparseArray must subclass androidx.collection.SparseArrayCompat", saCompat is androidx.collection.SparseArrayCompat<*>)
        saCompat.set(7, "seven")
        assertTrue(saCompat.contains(7))
        assertEquals("seven", saCompat.get(7))
        assertEquals(0xFF008080.toInt(), Color.parseColor("teal"))
        assertEquals(0xFF800080.toInt(), Color.parseColor("purple"))
        assertFalse("libcore.content.type.MimeMap must stay blocked in Rhino sandbox", com.script.rhino.RhinoClassShutter.visibleToScripts("libcore.content.type.MimeMap"))
        assertTrue("android.webkit.MimeTypeMap must stay visible to book-source JS", com.script.rhino.RhinoClassShutter.visibleToScripts("android.webkit.MimeTypeMap"))

        // 12. android.util.Log.w / Log.e forwards diagnostics to active platform host
        val capturedLogs = mutableListOf<String>()
        val logHost = object : LegadoPlatformPort by testHost() {
            override fun log(message: String) {
                capturedLogs.add(message)
            }
        }
        LegadoPlatformRegistry.withHost(logHost) {
            android.util.Log.w("ShimTag", "warn-msg")
            android.util.Log.e("ShimTag", "err-msg", IllegalStateException("boom"))
        }
        assertTrue(capturedLogs.any { it.contains("[W/ShimTag] warn-msg") })
        assertTrue(capturedLogs.any { it.contains("[E/ShimTag] err-msg") && it.contains("boom") })
    }

    @Test
    fun test21_CleanArchV3HardeningRegressions() {
        // 1. Html.fromHtml Jsoup NodeTraversor: <pre> whitespace, <script>/<style> stripping, private-use Unicode preserved
        val preOut = android.text.Html.fromHtml("<pre>a   b\n  c</pre>", android.text.Html.FROM_HTML_MODE_COMPACT).toString()
        assertEquals("a   b\n  c", preOut)
        val strippedScript = android.text.Html.fromHtml("<style>body{}</style><script>alert(1)</script><p>Safe</p>", android.text.Html.FROM_HTML_MODE_COMPACT).toString()
        assertEquals("Safe", strippedScript)
        val puaText = "\uE000LEGADO_EBR\uE001"
        assertEquals(puaText, android.text.Html.fromHtml("<p>$puaText</p>", android.text.Html.FROM_HTML_MODE_COMPACT).toString())

        // 2. SvgUtils Jsoup XML parser & ImageUtils extended magic headers (HEIC/AVIF/ICO/TIFF)
        val vbSvg = "<svg xmlns=\"http://www.w3.org/2000/svg\" viewBox=\"0 0 640 480\"><rect/></svg>"
        assertEquals(640 to 480, SvgUtils.getSize(ByteArrayInputStream(vbSvg.toByteArray(StandardCharsets.UTF_8))))
        val heic = byteArrayOf(0, 0, 0, 0x18, 'f'.code.toByte(), 't'.code.toByte(), 'y'.code.toByte(), 'p'.code.toByte(), 'h'.code.toByte(), 'e'.code.toByte(), 'i'.code.toByte(), 'c'.code.toByte())
        val avif = byteArrayOf(0, 0, 0, 0x18, 'f'.code.toByte(), 't'.code.toByte(), 'y'.code.toByte(), 'p'.code.toByte(), 'a'.code.toByte(), 'v'.code.toByte(), 'i'.code.toByte(), 'f'.code.toByte())
        val ico = byteArrayOf(0x00, 0x00, 0x01, 0x00, 0x01, 0x00)
        val tiff = byteArrayOf(0x49, 0x49, 0x2A, 0x00, 0x08, 0x00)
        assertTrue(ImageUtils.isImageHeader(heic))
        assertTrue(ImageUtils.isImageHeader(avif))
        assertTrue(ImageUtils.isImageHeader(ico))
        assertTrue(ImageUtils.isImageHeader(tiff))

        // 3. ContentProcessService isolates chineseConverterType per RequestContext without mutating global AppConfig
        val beforeConv = io.legado.app.help.config.AppConfig.chineseConverterType
        val t2sReq = """{"op":"process","rawContent":"閱讀測試","chineseConverterType":1,"useReplace":false,"includeTitle":false,"removeSameTitle":false}"""
        val s2tReq = """{"op":"process","rawContent":"阅读测试","chineseConverterType":2,"useReplace":false,"includeTitle":false,"removeSameTitle":false}"""
        val t2sOut = JsonParser.parseString(LegadoEngine.invoke("content.process", t2sReq, testHost())).asJsonObject.get("content").asString
        val s2tOut = JsonParser.parseString(LegadoEngine.invoke("content.process", s2tReq, testHost())).asJsonObject.get("content").asString
        assertEquals("阅读测试", t2sOut.trim())
        assertEquals("閱讀測試", s2tOut.trim())
        assertEquals("Global AppConfig.chineseConverterType must remain untouched", beforeConv, io.legado.app.help.config.AppConfig.chineseConverterType)

        // 4. WebJsSessionManager typed asyncResultHook callback (zero JS string scraping)
        val srcJson = """{"bookSourceUrl":"https://webjs-hook.test","bookSourceName":"WebJsHook"}"""
        val openPayload = com.google.gson.Gson().toJson(mapOf(
            "op" to "open",
            "sourceJson" to srcJson,
            "baseUrl" to "https://webjs-hook.test"
        ))
        val openJson = LegadoEngine.invoke("webjs.session", openPayload, testHost())
        val sid = JsonParser.parseString(openJson).asJsonObject.get("sessionId").asString
        try {
            val runOut = LegadoEngine.invoke(
                "webjs.session",
                """{"op":"invoke","sessionId":"$sid","funName":"run","args":["'typed-' + (20 + 22)"]}""",
                testHost()
            )
            val runObj = JsonParser.parseString(runOut).asJsonObject
            assertTrue(runObj.get("ok").asBoolean)
            assertEquals("typed-42", runObj.get("value").asString)
        } finally {
            LegadoEngine.invoke("webjs.session", """{"op":"close","sessionId":"$sid"}""", testHost())
        }

        // 5. MediaTtsService.readBoundedBytes enforces strict byte limit (both known Content-Length and unknown stream)
        val okBody = ByteArray(16) { 1 }.let { bytes ->
            object : okhttp3.ResponseBody() {
                override fun contentType(): okhttp3.MediaType? = null
                override fun contentLength(): Long = bytes.size.toLong()
                override fun source(): okio.BufferedSource = okio.Buffer().write(bytes)
            }
        }
        assertEquals(16, com.leaflow.legado.jvm.bridge.MediaTtsService.readBoundedBytes(okBody, 16).size)
        val oversizedKnown = ByteArray(32) { 2 }.let { bytes ->
            object : okhttp3.ResponseBody() {
                override fun contentType(): okhttp3.MediaType? = null
                override fun contentLength(): Long = bytes.size.toLong()
                override fun source(): okio.BufferedSource = okio.Buffer().write(bytes)
            }
        }
        val knownErr = runCatching {
            com.leaflow.legado.jvm.bridge.MediaTtsService.readBoundedBytes(oversizedKnown, 16)
        }.exceptionOrNull()
        assertTrue(knownErr?.message?.startsWith("PAYLOAD_TOO_LARGE:") == true)
        val oversizedStream = object : okhttp3.ResponseBody() {
            override fun contentType(): okhttp3.MediaType? = null
            override fun contentLength(): Long = -1L
            override fun source(): okio.BufferedSource = okio.Buffer().write(ByteArray(64) { 3 })
        }
        val streamErr = runCatching {
            com.leaflow.legado.jvm.bridge.MediaTtsService.readBoundedBytes(oversizedStream, 16)
        }.exceptionOrNull()
        assertTrue(streamErr?.message?.startsWith("PAYLOAD_TOO_LARGE:") == true)

        // 6. BackstageWebView persists RawPlatformResponse.cookieHeader without X-Legado-WebView-Cookies
        val wvHost = object : LegadoPlatformPort by testHost() {
            override fun webViewLoad(requestJson: String): RawPlatformResponse = RawPlatformResponse(
                url = "https://wv-cookie.example.com/page",
                body = "<html>ok</html>",
                statusCode = 200,
                cookieHeader = "sid=typed_cookie_777"
            )
        }
        LegadoPlatformRegistry.withHost(wvHost, sourceKey = "https://wv-cookie.example.com") {
            val resp = kotlinx.coroutines.runBlocking(LegadoPlatformRegistry.coroutineContext()) {
                io.legado.app.help.http.BackstageWebView(
                    url = "https://wv-cookie.example.com/page",
                    tag = "https://wv-cookie.example.com"
                ).getStrResponse()
            }
            assertEquals("<html>ok</html>", resp.body)
            assertTrue(CookieStore.getCookie("https://wv-cookie.example.com").contains("sid=typed_cookie_777"))
        }

        // 7. LegadoEngine.trimMemory() cleanly runs with OkHttp connectionPool + ACache expired cleanup
        LegadoEngine.trimMemory()
    }

    @Test
    fun test22_ExploreZeroGlueBridgeNormalizationErrorSeparationAndActionState() {
        val host = testHost()
        val srcUrl = "https://explore-thin.test"
        val srcJson = gson.toJson(mapOf(
            "bookSourceUrl" to srcUrl,
            "bookSourceName" to "ExploreThinTest",
            "exploreUrl" to "@js:var sort = infoMap.get('排序') || '默认'; JSON.stringify([" +
                "{title:'排序',type:'select',chars:['默认','热门'],default:'默认',url:''}," +
                "{title:sort + '榜',url:'https://explore-thin.test/rank?s=' + sort + '&p={\\{page}\\}',style:{layout_flexGrow:1,layout_flexBasisPercent:0.5}}" +
                "])"
        ))

        // 1. Initial kinds load normalizes {\{page}\} -> {{page}} and preserves style
        val initOut = JsonParser.parseString(
            LegadoEngine.invoke("book.explore", gson.toJson(mapOf(
                "mode" to "kinds",
                "sourceJson" to srcJson,
                "forceRefresh" to true
            )), host)
        ).asJsonObject
        val initKinds = initOut.getAsJsonArray("kinds")
        assertEquals(2, initKinds.size())
        val cat = initKinds[1].asJsonObject
        assertEquals("默认榜", cat["title"].asString)
        assertEquals("https://explore-thin.test/rank?s=默认&p={{page}}", cat["url"].asString)
        assertEquals(1.0f, cat.getAsJsonObject("style")["layout_flexGrow"].asFloat)

        // 2. Action updates & persists JVM InfoMap directly (no infoMapJson passed from Swift) and runs JS script
        val actOut = JsonParser.parseString(
            LegadoEngine.invoke("book.explore", gson.toJson(mapOf(
                "mode" to "action",
                "sourceJson" to srcJson,
                "title" to "排序",
                "value" to "热门",
                "script" to "infoMap.put('extra', 'yes'); return 'ok';"
            )), host)
        ).asJsonObject
        assertFalse("unexpected exception: $actOut", actOut.has("exception"))
        assertEquals("热门", actOut.getAsJsonObject("infoMap")["排序"].asString)
        assertEquals("yes", actOut.getAsJsonObject("infoMap")["extra"].asString)

        // 3. Clearing cache with explicit exploreUrl + reloading kinds reflects persisted InfoMap without passing infoMapJson
        LegadoEngine.invoke("book.explore", gson.toJson(mapOf(
            "mode" to "clearKindsCache",
            "sourceUrl" to srcUrl,
            "exploreUrl" to JsonParser.parseString(srcJson).asJsonObject["exploreUrl"].asString
        )), host)
        val reloadOut = JsonParser.parseString(
            LegadoEngine.invoke("book.explore", gson.toJson(mapOf(
                "mode" to "kinds",
                "sourceJson" to srcJson,
                "forceRefresh" to false
            )), host)
        ).asJsonObject
        assertEquals("热门榜", reloadOut.getAsJsonArray("kinds")[1].asJsonObject["title"].asString)
        assertEquals("热门", reloadOut.getAsJsonObject("infoMap")["排序"].asString)

        // 4. Upstream ERROR: sentinel is separated into exception + empty kinds
        val brokenSrcJson = gson.toJson(mapOf(
            "bookSourceUrl" to "https://explore-broken.test",
            "bookSourceName" to "BrokenExplore",
            "exploreUrl" to "@js:throw new Error('boom explore')"
        ))
        val errOut = JsonParser.parseString(
            LegadoEngine.invoke("book.explore", gson.toJson(mapOf(
                "mode" to "kinds",
                "sourceJson" to brokenSrcJson,
                "forceRefresh" to true
            )), host)
        ).asJsonObject
        assertEquals(0, errOut.getAsJsonArray("kinds").size())
        assertTrue(errOut["exception"].asString.contains("boom explore"))
    }
}
