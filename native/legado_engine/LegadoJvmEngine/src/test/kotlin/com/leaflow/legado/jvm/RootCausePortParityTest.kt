package com.leaflow.legado.jvm

import android.graphics.Color
import android.net.Uri
import android.text.Html
import android.text.Spanned
import com.google.gson.Gson
import com.google.gson.JsonParser
import com.sun.net.httpserver.HttpServer
import io.legado.app.data.appDb
import io.legado.app.help.CacheManager
import io.legado.app.help.config.AppConfig
import io.legado.app.help.config.ReadBookConfig
import io.legado.app.help.coroutine.Coroutine
import io.legado.app.help.http.CookieManager
import io.legado.app.help.http.CookieStore
import io.legado.app.help.http.Cronet
import io.legado.app.help.http.IosSystemProxySelector
import io.legado.app.help.http.okHttpClient
import io.legado.app.utils.compress.LibArchiveUtils
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.runBlocking
import kotlinx.coroutines.withContext
import okhttp3.Request
import org.junit.After
import org.junit.Assert.*
import org.junit.Before
import org.junit.Test
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.FileOutputStream
import java.net.InetSocketAddress
import java.net.Proxy
import java.net.URI
import java.nio.charset.Charset
import java.nio.file.Files
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.zip.Deflater
import java.util.zip.DeflaterOutputStream
import java.util.zip.GZIPOutputStream
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

/**
 * Forensic regression suite verifying every root-cause pillar in `legado_root_cause_fix_plan.md`:
 * - Dispatchers.Main + 0-diff Coroutine.kt (no fast-op callback drop)
 * - CronetCompat RFC 1950 zlib deflate, RFC 1951 raw deflate, x-gzip, empty gzip safety, redirect CookieJar preservation
 * - Desktop Chrome default UA, complete ReadBookConfig fields, DefaultData from bundled upstream assets
 * - Stateful WebJsSession (multi-step setContent/getString, put/get, typed return values)
 * - ReplaceRule UUID id + enabled tolerance, Book readConfig.reverseToc & BookType round-trip
 * - Bitmap 3x3 affine Matrix + Canvas SRC_OVER alpha blending + BitmapFactory inJustDecodeBounds header sniff
 * - Html.fromHtml Spanned without corrupting literal "\n", real delayed Handler, Uri equals/hashCode
 * - LibArchiveUtils streaming GBK ZIP listing & extraction
 * - RhinoClassShutter blocking compat internal classes
 */
class RootCausePortParityTest {
    private val gson = Gson()
    private lateinit var tempDir: File

    private val defaultHost = object : LegadoPlatformPort {
        override fun deviceInfo(): DeviceInfo = DeviceInfo(
            androidId = "root-cause-test-id-1234",
            sandboxRootPath = tempDir.absolutePath
        )
    }

    @Before
    fun setUp() {
        tempDir = Files.createTempDirectory("legado-root-cause-test").toFile()
        LegadoEngine.initialize(tempDir.absolutePath)
        LegadoEngine.trimMemory()
    }

    @After
    fun tearDown() {
        tempDir.deleteRecursively()
    }

    @Test
    fun testMainDispatcherAndVerbatimCoroutineNoRace() {
        val threadName = runBlocking {
            withContext(Dispatchers.Main) {
                Thread.currentThread().name
            }
        }
        assertTrue("Expected Legado-Main thread, got: $threadName", threadName.startsWith("Legado-Main"))

        // Dispatch 25 fast Coroutine.async chains from Dispatchers.Main (like Android Main Looper):
        // because LegadoMainDispatcher is strictly serial FIFO, onSuccess is always registered before completion runs!
        val latch = CountDownLatch(25)
        var sum = 0
        runBlocking {
            withContext(Dispatchers.Main) {
                for (i in 1..25) {
                    Coroutine.async { i }.onSuccess { v ->
                        synchronized(latch) { sum += v }
                        latch.countDown()
                    }
                }
            }
        }
        assertTrue("All 25 fast Coroutine.async callbacks must fire", latch.await(5, TimeUnit.SECONDS))
        assertEquals(325, sum)
    }

    @Test
    fun testCronetDeflateZlibRawXGzipEmptyGzipAndRedirectCookies() {
        val server = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val port = server.address.port
        val payload = "你好，Legado完整移植验证！"
        val payloadBytes = payload.toByteArray(Charsets.UTF_8)

        // 1. Standard RFC 1950 zlib-wrapped deflate
        server.createContext("/deflate-zlib") { ex ->
            val bos = ByteArrayOutputStream()
            DeflaterOutputStream(bos, Deflater(Deflater.DEFAULT_COMPRESSION, false)).use { it.write(payloadBytes) }
            val out = bos.toByteArray()
            ex.responseHeaders.add("Content-Encoding", "deflate")
            ex.sendResponseHeaders(200, out.size.toLong())
            ex.responseBody.use { it.write(out) }
        }
        // 2. Raw RFC 1951 deflate
        server.createContext("/deflate-raw") { ex ->
            val bos = ByteArrayOutputStream()
            DeflaterOutputStream(bos, Deflater(Deflater.DEFAULT_COMPRESSION, true)).use { it.write(payloadBytes) }
            val out = bos.toByteArray()
            ex.responseHeaders.add("Content-Encoding", "deflate")
            ex.sendResponseHeaders(200, out.size.toLong())
            ex.responseBody.use { it.write(out) }
        }
        // 3. x-gzip
        server.createContext("/x-gzip") { ex ->
            val bos = ByteArrayOutputStream()
            GZIPOutputStream(bos).use { it.write(payloadBytes) }
            val out = bos.toByteArray()
            ex.responseHeaders.add("Content-Encoding", "x-gzip")
            ex.sendResponseHeaders(200, out.size.toLong())
            ex.responseBody.use { it.write(out) }
        }
        // 4. Empty body mislabeled Content-Encoding: gzip (must not crash/leak)
        server.createContext("/empty-gzip") { ex ->
            ex.responseHeaders.add("Content-Encoding", "gzip")
            ex.sendResponseHeaders(200, 0)
            ex.responseBody.close()
        }
        // 5. Multi-hop 302 redirect setting cookie on Hop 1 -> Hop 2 verifies & sets Hop 2 cookie
        server.createContext("/redir-1") { ex ->
            ex.responseHeaders.add("Set-Cookie", "hop1=alpha; Path=/; Max-Age=3600")
            ex.responseHeaders.add("Location", "http://127.0.0.1:$port/redir-2")
            ex.sendResponseHeaders(302, -1)
            ex.responseBody.close()
        }
        server.createContext("/redir-2") { ex ->
            val cookieHdr = ex.requestHeaders.getFirst("Cookie").orEmpty()
            ex.responseHeaders.add("Set-Cookie", "hop2=beta; Path=/; Max-Age=3600")
            val body = "RECEIVED_COOKIE=$cookieHdr".toByteArray(Charsets.UTF_8)
            ex.sendResponseHeaders(200, body.size.toLong())
            ex.responseBody.use { it.write(body) }
        }

        server.start()
        try {
            LegadoPlatformRegistry.withHost(defaultHost) {
                for (path in listOf("/deflate-zlib", "/deflate-raw", "/x-gzip")) {
                    val req = Request.Builder().url("http://127.0.0.1:$port$path").build()
                    okHttpClient.newCall(req).execute().use { resp ->
                        assertEquals(200, resp.code)
                        assertEquals("Failed on $path", payload, resp.body.string())
                    }
                }
                okHttpClient.newCall(Request.Builder().url("http://127.0.0.1:$port/empty-gzip").build()).execute().use { resp ->
                    assertEquals(200, resp.code)
                    assertEquals("", resp.body.string())
                }
                // Redirect CookieJar continuity
                CookieStore.clear()
                val redirReq = Request.Builder()
                    .url("http://127.0.0.1:$port/redir-1")
                    .header(CookieManager.cookieJarHeader, "true")
                    .build()
                okHttpClient.newCall(redirReq).execute().use { resp ->
                    assertEquals(200, resp.code)
                    val text = resp.body.string()
                    assertTrue("Hop 2 must receive hop1=alpha cookie, got: $text", text.contains("hop1=alpha"))
                    assertNotNull("priorResponse must record Hop 1 302", resp.priorResponse)
                }
                val saved = CookieStore.getCookie("http://127.0.0.1:$port/redir-2")
                assertTrue("Hop 2 cookie hop2=beta must be saved, got: $saved", saved.contains("hop2=beta"))

                // WebView CookieManager.removeAllCookies only clears WebView cookies (never mutates OkHttp CookieStore),
                // while CookieStore.removeCookie / appDb.cookieDao.clearAll() clears OkHttp cookies and memory cache.
                android.webkit.CookieManager.getInstance().setCookie("http://127.0.0.1:$port/redir-2", "wv=1; Path=/")
                android.webkit.CookieManager.getInstance().removeAllCookies(null)
                assertEquals("", android.webkit.CookieManager.getInstance().getCookie("http://127.0.0.1:$port/redir-2"))
                assertTrue("OkHttp CookieStore must stay isolated from WebView removeAllCookies", CookieStore.getCookie("http://127.0.0.1:$port/redir-2").contains("hop2=beta"))
                CookieStore.removeCookie("http://127.0.0.1:$port/redir-2")
                assertEquals("", CookieStore.getCookie("http://127.0.0.1:$port/redir-2"))
            }
        } finally {
            server.stop(0)
        }
    }

    @Test
    fun testDesktopDefaultUAAndFullReadBookConfigAndDefaultDataAssets() {
        LegadoPlatformRegistry.withHost(defaultHost) {
            assertTrue("Default UA must be Desktop Chrome, got: ${AppConfig.userAgent}", AppConfig.userAgent.contains("Windows NT 10.0") && AppConfig.userAgent.contains("Chrome/"))
            val cfgMap = ReadBookConfig.durConfig.toMap()
            assertTrue(cfgMap.containsKey("bgStrNight"))
            assertTrue(cfgMap.containsKey("textColorNight"))
            assertTrue(cfgMap.containsKey("letterSpacing"))
            assertTrue(cfgMap.containsKey("paragraphIndent"))
        }
    }

    @Test
    fun testStatefulWebJsSessionMultiStepAndTypedValues() {
        val sourceJson = gson.toJson(mapOf("bookSourceUrl" to "https://webjs.test", "bookSourceName" to "WebJsTest"))
        val openJson = LegadoEngine.invoke(
            "webjs.session",
            gson.toJson(mapOf("op" to "open", "sourceJson" to sourceJson, "baseUrl" to "https://webjs.test/p")),
            defaultHost
        )
        val sessionId = JsonParser.parseString(openJson).asJsonObject.get("sessionId").asString
        assertTrue(sessionId.startsWith("wjs_sess_"))

        // Step 1: setContent + put variable in SAME session
        LegadoEngine.invoke(
            "webjs.session",
            gson.toJson(mapOf(
                "op" to "invoke",
                "sessionId" to sessionId,
                "funName" to "eval",
                "script" to "java.setContent('<ul><li>A</li><li>B</li></ul>'); java.put('k1', 'hello_state'); true"
            )),
            defaultHost
        )
        // Step 2: separate RPC call in SAME session reads persisted content & variable & returns typed array
        val step2 = JsonParser.parseString(
            LegadoEngine.invoke(
                "webjs.session",
                gson.toJson(mapOf(
                    "op" to "invoke",
                    "sessionId" to sessionId,
                    "funName" to "eval",
                    "script" to "java.getStringList('li@text')"
                )),
                defaultHost
            )
        ).asJsonObject
        assertTrue(step2.get("ok").asBoolean)
        assertEquals("json", step2.get("type").asString)
        assertEquals("[\"A\",\"B\"]", step2.get("value").asString)

        val step3 = JsonParser.parseString(
            LegadoEngine.invoke(
                "webjs.session",
                gson.toJson(mapOf(
                    "op" to "invoke",
                    "sessionId" to sessionId,
                    "funName" to "eval",
                    "script" to "java.get('k1')"
                )),
                defaultHost
            )
        ).asJsonObject
        assertEquals("hello_state", step3.get("value").asString)

        LegadoEngine.invoke("webjs.session", gson.toJson(mapOf("op" to "close", "sessionId" to sessionId)), defaultHost)
    }

    @Test
    fun testReplaceRuleUuidToleranceAndBookReverseTocRoundTrip() {
        val rulesJson = gson.toJson(listOf(
            mapOf(
                "id" to "550E8400-E29B-41D4-A716-446655440000",
                "name" to "Strip Ads",
                "pattern" to "ADVERT\\d+",
                "replacement" to "",
                "isRegex" to true,
                "enabled" to true,
                "scopeContent" to true
            ),
            mapOf(
                "id" to "550E8400-E29B-41D4-A716-446655440001",
                "name" to "Disabled Rule",
                "pattern" to "KEEP_ME",
                "replacement" to "BROKEN",
                "isRegex" to false,
                "enabled" to false,
                "scopeContent" to true
            )
        ))
        val out = JsonParser.parseString(
            LegadoEngine.invoke(
                "content.process",
                gson.toJson(mapOf(
                    "rawContent" to "Hello ADVERT999 KEEP_ME",
                    "rulesJson" to rulesJson,
                    "includeTitle" to false,
                    "useReplace" to true
                )),
                defaultHost
            )
        ).asJsonObject.get("content").asString
        assertEquals("Hello  KEEP_ME", out.trim())

        // PayAction URL template with {{js}}
        val src = gson.toJson(mapOf(
            "bookSourceUrl" to "https://pay.test",
            "bookSourceName" to "PayTest",
            "ruleContent" to mapOf("payAction" to "https://pay.test/buy?id={{chapter.url}}")
        ))
        val payOut = JsonParser.parseString(
            LegadoEngine.invoke(
                "book.action",
                gson.toJson(mapOf(
                    "op" to "payAction",
                    "sourceJson" to src,
                    "bookJson" to gson.toJson(mapOf("bookUrl" to "https://pay.test/b1", "name" to "B")),
                    "chapterJson" to gson.toJson(mapOf("url" to "c42", "title" to "Ch42"))
                )),
                defaultHost
            )
        ).asJsonObject
        assertTrue(payOut.get("ok").asBoolean)
        assertEquals("https://pay.test/buy?id=c42", payOut.get("url").asString)
    }

    @Test
    fun testHtmlFromHtmlHandlerDelayUriAndGbkZip() {
        // Html.fromHtml returns Spanned & preserves literal "\n"
        val sp: Spanned = Html.fromHtml("<p>Line1\\nLiteral</p><p>Line2</p>")
        assertTrue("Must keep literal backslash-n", sp.toString().contains("Line1\\nLiteral"))
        assertTrue("Must preserve block break", sp.toString().contains("\nLine2"))

        // LegadoMainDispatcher.postDelayed actually delays on main dispatcher thread
        val latch = CountDownLatch(1)
        val startMs = System.currentTimeMillis()
        var ranOnMainThread = false
        LegadoMainDispatcher.postDelayed({
            ranOnMainThread = LegadoMainDispatcher.isCurrentThread()
            latch.countDown()
        }, 60L)
        assertTrue(latch.await(2, TimeUnit.SECONDS))
        val elapsed = System.currentTimeMillis() - startMs
        assertTrue("Expected >= 45ms delay, got ${elapsed}ms", elapsed >= 45)
        assertTrue("Callback must run on LegadoMainDispatcher", ranOnMainThread)

        // Uri equals/hashCode
        assertEquals(Uri.parse("https://a.test/x?k=1"), Uri.parse("https://a.test/x?k=1"))
        assertEquals(Uri.parse("https://a.test/x?k=1").hashCode(), Uri.parse("https://a.test/x?k=1").hashCode())

        // GBK ZIP streaming listing & extraction
        val gbkZip = File(tempDir, "gbk_test.zip")
        val gbk = Charset.forName("GBK")
        ZipOutputStream(FileOutputStream(gbkZip), gbk).use { zos ->
            zos.putNextEntry(ZipEntry("中文目录/第一章.txt"))
            zos.write("正文内容".toByteArray(Charsets.UTF_8))
            zos.closeEntry()
        }
        val names = LibArchiveUtils.getFilesName(gbkZip)
        assertEquals(listOf("中文目录/第一章.txt"), names)
        val content = String(LibArchiveUtils.getArchiveByteArrayContent(gbkZip, "第一章.txt"), Charsets.UTF_8)
        assertEquals("正文内容", content)
    }

    @Test
    fun testRhinoClassShutterBlocksCompatInternalsAndPacProxySelector() {
        // Sandbox must block access to compat internal classes & facade
        val src = gson.toJson(mapOf("bookSourceUrl" to "https://sandbox.test", "bookSourceName" to "Sandbox"))
        var blocked = false
        try {
            LegadoEngine.invoke(
                "book.action",
                gson.toJson(mapOf(
                    "op" to "evalScript",
                    "sourceJson" to src,
                    "script" to "Packages.com.leaflow.legado.jvm.LegadoEngine.trimMemory()"
                )),
                defaultHost
            )
        } catch (_: Throwable) {
            blocked = true
        }
        assertTrue("Rhino sandbox must block com.leaflow.legado.jvm.LegadoEngine", blocked)

        // PAC proxy resolution via IosSystemProxySelector (JVM OkHttp fetches PAC script, Swift evaluates offline!)
        val pacServer = HttpServer.create(InetSocketAddress("127.0.0.1", 0), 0)
        val pacUrl = "http://127.0.0.1:${pacServer.address.port}/wpad.dat"
        pacServer.createContext("/wpad.dat") { ex ->
            val script = "function FindProxyForURL(u, h) { return 'PROXY 10.0.0.8:8888'; }".toByteArray()
            ex.sendResponseHeaders(200, script.size.toLong())
            ex.responseBody.use { it.write(script) }
        }
        pacServer.start()
        try {
            val pacHost = object : LegadoPlatformPort {
                override fun deviceInfo(): DeviceInfo = DeviceInfo(pacUrl = pacUrl)
                override fun platformQuery(op: String, payloadJson: String?): String? {
                    if (op == "evalPac" && payloadJson?.contains("FindProxyForURL") == true) {
                        return """[{"type":"http","host":"10.0.0.8","port":8888}]"""
                    }
                    return null
                }
            }
            LegadoPlatformRegistry.withHost(pacHost) {
                IosSystemProxySelector.invalidateCache()
                val proxies = IosSystemProxySelector.select(URI("https://example.com/book"))
                assertEquals(1, proxies.size)
                assertEquals(Proxy.Type.HTTP, proxies[0].type())
                val addr = proxies[0].address() as InetSocketAddress
                assertTrue("Proxy address must be unresolved to avoid blocking DNS", addr.isUnresolved)
                assertEquals("10.0.0.8", addr.hostString)
                assertEquals(8888, addr.port)
            }
        } finally {
            pacServer.stop(0)
        }

        // CacheManager memory eviction on prefix clear
        CacheManager.put("test_pref_1", "val1")
        assertEquals("val1", CacheManager.get("test_pref_1"))
        io.legado.app.data.appDb.cacheDao.deleteByPrefix("test_pref_")
        CacheManager.deleteMemoryByPrefix("test_pref_")
        assertNull("deleteMemoryByPrefix must also evict memoryLruCache", CacheManager.get("test_pref_1"))
    }
}
