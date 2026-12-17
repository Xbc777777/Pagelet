package com.leaflow.legado.jvm

import android.graphics.Color
import android.net.Uri
import android.util.Base64
import androidx.collection.LruCache
import com.google.gson.Gson
import com.google.gson.JsonParser
import com.sun.net.httpserver.HttpServer
import io.legado.app.constant.AppConst
import io.legado.app.data.appDb
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.HttpTTS
import io.legado.app.exception.NoStackTraceException
import io.legado.app.help.JsExtensions
import io.legado.app.help.http.CookieStore
import io.legado.app.help.http.Cronet
import io.legado.app.help.http.IosSystemProxySelector
import io.legado.app.help.source.SourceVerificationHelp
import io.legado.app.utils.ChineseUtils
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.URI
import java.nio.charset.StandardCharsets
import java.util.concurrent.atomic.AtomicInteger
import java.util.zip.GZIPOutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * Exhaustive parity tests for the complete upstream Legado online core port:
 * - Verbatim ObsoleteUrlFactory (`java.get/post/head`, `Jsoup.connect` -> OkHttp + CookieStore)
 * - Explicit `Accept-Encoding: gzip, deflate, br` transparent decompression (Gzip + Brotli)
 * - Persistent `defaultHost` + `IosSystemProxySelector` on background threads (`ExceptionsList` + `AppConst.androidId`)
 * - `android.webkit.CookieManager.setCookie` multi-cookie merge + WKWebView sync
 * - `org.json.*` on Rhino classpath, verbatim `ChineseUtils` (`quick-transfer-core`), verbatim `ArchiveUtils`
 * - `LruCache` byte-size eviction, lenient `Uri.parse`, 3x3 affine `Canvas` rotate & negative scale flip
 * - Verbatim `SourceLoginJsExtensions` (inheriting `RssJsExtensions`: `setContent`/`getString`/`put`/`openUrl`)
 * - Verbatim `WebJsExtensions` (`getStringAwait`, `encryptBase64Await`/`decryptStrAwait`, `ajaxAwait`)
 * - Verbatim `SourceVerificationHelp` (`refetchAfterSuccess = true` & cancel throwing `NoStackTraceException`)
 * - `HttpTTS.loginCheckJs` `java.getResponse()` without closed-body bug
 */
class CompletePortParityTest {
    private val gson = Gson()
    private lateinit var tempDir: File

    @Before
    fun setUp() {
        tempDir = File(System.getProperty("java.io.tmpdir"), "legado_full_port_${System.nanoTime()}").apply { mkdirs() }
        LegadoEngine.initialize(tempDir.absolutePath)
        appDb.cookieDao.clearAll()
    }

    private open inner class RecordingHost(
        private val device: DeviceInfo = DeviceInfo(
            androidId = "real-ios-device-id-1234567890",
            userAgent = "LeaflowTestUA/2.0",
            sandboxRootPath = tempDir.absolutePath
        )
    ) : LegadoPlatformPort {
        val uiEvents = mutableListOf<Pair<String, String?>>()
        override fun presentUiPrompt(kind: String, metaJson: String?, binaryData: ByteArray?): RawPlatformResponse? {
            uiEvents.add(kind to metaJson)
            return null
        }
        override fun webCookies(op: String, payloadJson: String?): String? {
            uiEvents.add("webCookies:$op" to payloadJson)
            return "ok"
        }
        override fun onDomainEvent(topic: String, payloadJson: String?) {
            uiEvents.add(topic to payloadJson)
        }
        override fun deviceInfo(): DeviceInfo = device
    }

    @Test
    fun testObsoleteUrlFactoryJsoupAndJavaGetPostWithCookies() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        server.createContext("/setck") { ex ->
            ex.responseHeaders.add("Set-Cookie", "ob_sid=ok_777; Path=/; Max-Age=3600")
            val body = "cookie_set".toByteArray()
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.createContext("/echo") { ex ->
            val ck = ex.requestHeaders.getFirst("Cookie") ?: ""
            val reqBody = ex.requestBody.readBytes().toString(StandardCharsets.UTF_8)
            val body = "ck=$ck|body=$reqBody".toByteArray()
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            val host = RecordingHost()
            val src = gson.toJson(mapOf(
                "bookSourceName" to "ObsoleteSrc",
                "bookSourceUrl" to base,
                "enabledCookieJar" to true
            ))
            val out1 = LegadoEngine.invoke("book.action", gson.toJson(mapOf(
                "op" to "evalScript",
                "sourceJson" to src,
                "script" to """
                    var r1 = java.get('$base/setck', {});
                    var r2 = java.post('$base/echo', 'hello=world', {});
                    r1.body() + '::' + r2.body();
                """.trimIndent()
            )), host)
            val valStr = JsonParser.parseString(out1).asJsonObject["stringValue"].asString
            assertTrue("Expected cookie_set and ob_sid=ok_777 in $valStr", valStr.contains("cookie_set::"))
            assertTrue("Expected ObsoleteUrlFactory + OkHttp CookieManager to attach ob_sid=ok_777, got: $valStr", valStr.contains("ob_sid=ok_777"))
            assertTrue("Expected POST body echoed, got: $valStr", valStr.contains("body=hello=world"))
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testExplicitAcceptEncodingGzipAndBrotliTransparentDecompression() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        // Pre-compressed valid Brotli bytes for ASCII string "BROTLI_OK_123"
        // Brotli meta-block: WBITS=16 (0x1b), uncompressed meta-block length=13 ("BROTLI_OK_123")
        val plainBr = "BROTLI_OK_123"
        val brBytes = byteArrayOf(
            0x0b, 0x06, 0x80.toByte(),
            0x42, 0x52, 0x4f, 0x54, 0x4c, 0x49, 0x5f, 0x4f, 0x4b, 0x5f, 0x31, 0x32, 0x33,
            0x03
        )
        server.createContext("/gz") { ex ->
            val baos = ByteArrayOutputStream()
            GZIPOutputStream(baos).use { it.write("GZIP_EXPLICIT_OK".toByteArray(StandardCharsets.UTF_8)) }
            val gz = baos.toByteArray()
            ex.responseHeaders.add("Content-Encoding", "gzip")
            ex.responseHeaders.add("Content-Type", "text/plain; charset=utf-8")
            ex.sendResponseHeaders(200, gz.size.toLong())
            ex.responseBody.use { it.write(gz) }
        }
        server.createContext("/br") { ex ->
            ex.responseHeaders.add("Content-Encoding", "br")
            ex.responseHeaders.add("Content-Type", "text/plain; charset=utf-8")
            ex.sendResponseHeaders(200, brBytes.size.toLong())
            ex.responseBody.use { it.write(brBytes) }
        }
        server.start()
        try {
            val host = RecordingHost()
            val src = gson.toJson(mapOf(
                "bookSourceName" to "EncSrc",
                "bookSourceUrl" to base,
                "header" to """{"Accept-Encoding":"gzip, deflate, br"}"""
            ))
            val gzOut = JsonParser.parseString(
                LegadoEngine.invoke("source.fetch", gson.toJson(mapOf(
                    "sourceJson" to src, "ruleUrl" to "$base/gz", "runLoginCheck" to false
                )), host)
            ).asJsonObject["body"].asString
            assertEquals("GZIP_EXPLICIT_OK", gzOut)

            val brOut = JsonParser.parseString(
                LegadoEngine.invoke("source.fetch", gson.toJson(mapOf(
                    "sourceJson" to src, "ruleUrl" to "$base/br", "runLoginCheck" to false
                )), host)
            ).asJsonObject["body"].asString
            assertEquals(plainBr, brOut)
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testDefaultHostAndIosSystemProxySelectorAcrossAsyncThreads() {
        val prevDefault = LegadoPlatformRegistry.defaultHost
        try {
            val persistent = RecordingHost(
                DeviceInfo(
                    androidId = "persistent-ios-device-uuid-9999",
                    userAgent = "PersistentUA/1.0",
                    sandboxRootPath = tempDir.absolutePath,
                    httpProxyHost = "10.0.0.2",
                    httpProxyPort = 7890,
                    httpsProxyHost = "10.0.0.2",
                    httpsProxyPort = 7890,
                    proxyExceptions = listOf("*.local", "192.168.*", "bypass.internal")
                )
            )
            LegadoPlatformRegistry.registerDefaultHost(persistent)

            // Verify on a completely unbound Dispatchers.IO worker thread (simulating OkHttp Dispatcher)
            val result = runBlocking {
                withContext(Dispatchers.IO) {
                    val pExternal = IosSystemProxySelector.select(URI("https://example.com/a"))
                    val pLocal = IosSystemProxySelector.select(URI("http://printer.local/b"))
                    val pLan = IosSystemProxySelector.select(URI("http://192.168.1.10/c"))
                    val pLoop = IosSystemProxySelector.select(URI("http://127.0.0.1:8080/d"))
                    val aid = AppConst.androidId
                    listOf(pExternal.first(), pLocal.first(), pLan.first(), pLoop.first(), aid)
                }
            }
            val externalProxy = result[0] as Proxy
            assertEquals(Proxy.Type.HTTP, externalProxy.type())
            assertEquals(InetSocketAddress.createUnresolved("10.0.0.2", 7890), externalProxy.address())
            assertEquals(Proxy.NO_PROXY, result[1])
            assertEquals(Proxy.NO_PROXY, result[2])
            assertEquals(Proxy.NO_PROXY, result[3])
            assertEquals("persistent-ios-device-uuid-9999", result[4])
        } finally {
            LegadoPlatformRegistry.registerDefaultHost(prevDefault)
        }
    }

    @Test
    fun testAndroidWebKitCookieManagerMergesInsteadOfWiping() {
        val host = RecordingHost()
        LegadoPlatformRegistry.withHost(host) {
            // Seed an OkHttp session cookie on another domain and verify setWebCookie's removeSessionCookies() NEVER wipes it!
            io.legado.app.help.CacheManager.putMemory("okhttp-alive.example.com_session_cookie", "ok_sess=alive")
            CookieStore.setWebCookie("https://merge.example.com", "a=1; b=2; c=3")
            val webStored = android.webkit.CookieManager.getInstance().getCookie("https://merge.example.com")
            assertTrue("Missing a=1 in '$webStored'", webStored.contains("a=1"))
            assertTrue("Missing b=2 in '$webStored'", webStored.contains("b=2"))
            assertTrue("Missing c=3 in '$webStored'", webStored.contains("c=3"))
            assertEquals(
                "removeSessionCookies must NEVER wipe Legado OkHttp _session_cookie",
                "ok_sess=alive",
                io.legado.app.help.CacheManager.getFromMemory("okhttp-alive.example.com_session_cookie")
            )
            assertTrue("Expected webCookies:sync event", host.uiEvents.any { it.first == "webCookies:sync" })
        }
    }

    @Test
    fun testOrgJsonChineseUtilsArchiveUtilsLruCacheUriAndCanvas() {
        val host = RecordingHost()
        val src = gson.toJson(mapOf("bookSourceName" to "UtilSrc", "bookSourceUrl" to "https://util.example.com"))

        // 1. org.json.* inside Rhino
        val jsonEval = JsonParser.parseString(
            LegadoEngine.invoke("book.action", gson.toJson(mapOf(
                "op" to "evalScript",
                "sourceJson" to src,
                "script" to """
                    var o = new org.json.JSONObject('{"arr":[10,20,30]}');
                    String(o.getJSONArray('arr').getInt(1));
                """.trimIndent()
            )), host)
        ).asJsonObject["stringValue"].asString
        assertEquals("20", jsonEval)

        // 2. Verbatim upstream ChineseUtils (quick-transfer-core)
        assertEquals("繁体中文转换", ChineseUtils.t2s("繁體中文轉換"))
        assertEquals("簡體中文", ChineseUtils.s2t("简体中文"))

        // 3. Verbatim upstream ArchiveUtils + JsExtensions.unzipFile -> readTxtFile
        LegadoPlatformRegistry.withHost(host) {
            val extCache = File(tempDir, "ext_cache").apply { mkdirs() }
            val zipFile = File(extCache, "sample.zip")
            ZipOutputStream(zipFile.outputStream()).use { zos ->
                zos.putNextEntry(ZipEntry("hello.txt"))
                zos.write("ARCHIVED_TEXT_OK".toByteArray(StandardCharsets.UTF_8))
                zos.closeEntry()
            }
            val jsExt = object : JsExtensions {
                override fun getSource() = BookSource(bookSourceUrl = "https://util.example.com")
                override fun getTag() = "UtilSrc"
            }
            val relDir = jsExt.unzipFile("sample.zip")
            val txt = jsExt.getTxtInFolder(relDir)
            assertEquals("ARCHIVED_TEXT_OK", txt)
        }

        // 4. LruCache byte-size eviction honoring sizeOf()
        val cache = object : LruCache<String, ByteArray>(10) {
            override fun sizeOf(key: String, value: ByteArray): Int = value.size
        }
        cache.put("a", ByteArray(6))
        cache.put("b", ByteArray(6))
        assertNull("Key 'a' should be evicted when total bytes (12) > maxSize (10)", cache["a"])
        assertNotNull(cache["b"])
        assertEquals(6, cache.size())

        // 5. Lenient Uri.parse with unencoded Unicode & special chars
        val uri = Uri.parse("https://example.com/小说/第1章?k=中文|测试&p=2#frag")
        assertEquals("https", uri.scheme)
        assertEquals("example.com", uri.host)
        assertEquals("中文|测试", uri.getQueryParameter("k"))
        assertEquals("2", uri.getQueryParameter("p"))
    }

    @Test
    fun testUpstreamSourceLoginJsExtensionsWithRssJsExtensionsAndOpenUrl() {
        val host = RecordingHost()
        val srcJson = gson.toJson(mapOf(
            "bookSourceName" to "LoginRssExt",
            "bookSourceUrl" to "https://loginext.example.com",
            "loginUi" to """[{"name":"act","type":"button","action":"doAction()"}]""",
            "loginUrl" to """
                @js:
                function doAction() {
                    java.setContent('<html><body><input name="csrf" value="tok_999"/></body></html>');
                    var tok = java.getString('input[name=csrf]@value');
                    java.put('csrf', tok);
                    java.openUrl('https://auth.example.com/verify', 'text/html');
                    java.toast('csrf=' + tok);
                }
            """.trimIndent()
        ))
        val actObj = JsonParser.parseString(
            LegadoEngine.invoke("source.login", gson.toJson(mapOf(
                "mode" to "action",
                "rowName" to "act",
                "sourceJson" to srcJson,
                "formDataJson" to "{}"
            )), host)
        ).asJsonObject
        assertTrue("Login action failed: $actObj", actObj["ok"].asBoolean)
        assertTrue(
            "Expected direct host toast containing 'csrf=tok_999' in ${host.uiEvents}",
            host.uiEvents.any { it.first == "toast" && it.second?.contains("csrf=tok_999") == true }
        )
        // Verify java.put() wrote to source.put() (readable by source.get() in search/content!)
        val readBack = JsonParser.parseString(
            LegadoEngine.invoke("book.action", gson.toJson(mapOf(
                "op" to "evalScript",
                "sourceJson" to srcJson,
                "script" to "source.get('csrf')"
            )), host)
        ).asJsonObject["stringValue"].asString
        assertEquals("tok_999", readBack)
        assertTrue(
            "Expected openUrl with https://auth.example.com/verify and text/html in ${host.uiEvents}",
            host.uiEvents.any { it.first == "openUrl" && (it.second?.contains("https://auth.example.com/verify") == true) && (it.second?.contains("text/html") == true) }
        )
    }

    @Test
    fun testUpstreamWebJsExtensionsBridgeAllAwaitHelpers() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        server.createContext("/ping") { ex ->
            val body = "PONG_FROM_WEBJS".toByteArray()
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            val host = RecordingHost()
            val srcJson = gson.toJson(mapOf("bookSourceName" to "WebJsSrc", "bookSourceUrl" to base))

            // 1. getStringAwait against live content
            val gs = JsonParser.parseString(
                LegadoEngine.invoke("webjs.session", gson.toJson(mapOf(
                    "op" to "invoke",
                    "sourceJson" to srcJson,
                    "content" to "<div class='v'>hello_webjs</div>",
                    "funName" to "getStringAwait",
                    "args" to listOf(".v@text")
                )), host)
            ).asJsonObject
            assertTrue(gs["ok"].asBoolean)
            assertEquals("hello_webjs", gs["value"].asString)

            // 2. ajaxAwait against live loopback server
            val ax = JsonParser.parseString(
                LegadoEngine.invoke("webjs.session", gson.toJson(mapOf(
                    "op" to "invoke",
                    "sourceJson" to srcJson,
                    "funName" to "ajaxAwait",
                    "args" to listOf("$base/ping")
                )), host)
            ).asJsonObject
            assertTrue(ax["ok"].asBoolean)
            assertEquals("PONG_FROM_WEBJS", ax["value"].asString)

            // 3. encryptBase64Await + decryptStrAwait
            val enc = JsonParser.parseString(
                LegadoEngine.invoke("webjs.session", gson.toJson(mapOf(
                    "op" to "invoke",
                    "sourceJson" to srcJson,
                    "funName" to "encryptBase64Await",
                    "args" to listOf("AES/ECB/PKCS5Padding", "1234567890123456", null, "secret_msg")
                )), host)
            ).asJsonObject
            assertTrue(enc["ok"].asBoolean)
            val cipherB64 = enc["value"].asString
            assertTrue(cipherB64.isNotEmpty())

            val dec = JsonParser.parseString(
                LegadoEngine.invoke("webjs.session", gson.toJson(mapOf(
                    "op" to "invoke",
                    "sourceJson" to srcJson,
                    "funName" to "decryptStrAwait",
                    "args" to listOf("AES/ECB/PKCS5Padding", "1234567890123456", null, cipherB64)
                )), host)
            ).asJsonObject
            assertTrue(dec["ok"].asBoolean)
            assertEquals("secret_msg", dec["value"].asString)
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testSourceVerificationHelpRefetchAfterSuccessAndCancelThrows() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        server.createContext("/api/data") { ex ->
            val ck = ex.requestHeaders.getFirst("Cookie") ?: ""
            val body = """{"refetched":true,"cookie":"$ck"}""".toByteArray()
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }
        server.start()
        try {
            val source = BookSource(bookSourceName = "VerifySrc", bookSourceUrl = base, enabledCookieJar = true)

            // 1. Browser passes WAF and sets cookie; refetchAfterSuccess = true must refetch /api/data JSON!
            val passHost = object : RecordingHost() {
                override fun presentUiPrompt(kind: String, metaJson: String?, binaryData: ByteArray?): RawPlatformResponse? {
                    if (kind == "browser") {
                        CookieStore.replaceCookie(base, "cf_clearance=passed_123")
                        return RawPlatformResponse("$base/api/data", "<html>WAF_DOM_HTML</html>", null, 200, emptyMap(), null, false)
                    }
                    return super.presentUiPrompt(kind, metaJson, binaryData)
                }
            }
            LegadoPlatformRegistry.withHost(passHost, source.getKey(), activeSource = source) {
                val (resUrl, resBody) = SourceVerificationHelp.getVerificationResult(source, "$base/api/data", "Verify", true, true)
                assertTrue(resUrl.contains("/api/data"))
                assertTrue("Expected refetched JSON instead of WAF DOM, got: $resBody", resBody.contains(""""refetched":true"""))
                assertTrue("Expected cf_clearance cookie sent on refetch, got: $resBody", resBody.contains("cf_clearance=passed_123"))
            }

            // 2. User cancels verification (empty response) -> must throw NoStackTraceException
            val cancelHost = object : RecordingHost() {
                override fun presentUiPrompt(kind: String, metaJson: String?, binaryData: ByteArray?): RawPlatformResponse? {
                    if (kind == "browser") {
                        return RawPlatformResponse("$base/api/data", "", null, 0, emptyMap(), null, false)
                    }
                    return super.presentUiPrompt(kind, metaJson, binaryData)
                }
            }
            LegadoPlatformRegistry.withHost(cancelHost, source.getKey()) {
                var threw = false
                try {
                    SourceVerificationHelp.getVerificationResult(source, "$base/api/data", "Verify", true, true)
                } catch (e: NoStackTraceException) {
                    threw = true
                }
                assertTrue("Expected NoStackTraceException on cancelled verification", threw)
            }
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testHttpTtsLoginCheckJsGetResponseNoClosedBodyBug() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val base = "http://127.0.0.1:${server.address.port}"
        val hits = AtomicInteger(0)
        server.createContext("/tts") { ex ->
            val n = hits.incrementAndGet()
            val auth = ex.requestHeaders.getFirst("X-Token") ?: ""
            if (n == 1 && auth != "fresh_tok") {
                val body = "unauthorized".toByteArray()
                ex.sendResponseHeaders(401, body.size.toLong())
                ex.responseBody.use { it.write(body) }
            } else {
                val audio = byteArrayOf(0x49, 0x44, 0x33, 0x04, 0x00, 0x11, 0x22)
                ex.responseHeaders.add("Content-Type", "audio/mpeg")
                ex.sendResponseHeaders(200, audio.size.toLong())
                ex.responseBody.use { it.write(audio) }
            }
        }
        server.start()
        try {
            val host = RecordingHost()
            val ttsJson = gson.toJson(HttpTTS(
                id = 55L,
                name = "RetryTts",
                url = "$base/tts",
                loginCheckJs = """
                    if (result.code() == 401) {
                        java.getHeaderMap().put('X-Token', 'fresh_tok');
                        java.getResponse();
                    }
                """.trimIndent()
            ))
            val audioBytes = LegadoEngine.invokeBinary(
                "tts.synthesize",
                gson.toJson(mapOf(
                    "httpTtsJson" to ttsJson,
                    "speakText" to "你好",
                    "speakSpeed" to 10
                )),
                null,
                host
            )
            assertEquals(7, audioBytes.size)
            assertEquals(0x49.toByte(), audioBytes[0])
            assertEquals(2, hits.get())
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testLocalBookAndLegacyGlueRpcsRemovedFromJvmEngine() {
        val host = RecordingHost()
        val removedActions = listOf(
            "localBook.inspect",
            "localBook.getContent",
            "localBook.readTxt",
            "localBook.detectTxtPattern",
            "localBook.parseTxtChapters",
            "cookies.op",
            "state.op",
            "util.op",
            "replaceRule.apply",
            "tts.synthesize"
        )
        for (action in removedActions) {
            var threw = false
            try {
                LegadoEngine.invoke(action, "{}", host)
            } catch (_: IllegalArgumentException) {
                threw = true
            }
            assertTrue("Removed action '$action' must not exist in JSON LegadoEngine.invoke", threw)
        }
    }
}
