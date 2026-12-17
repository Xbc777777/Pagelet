package com.leaflow.poc

import cn.hutool.crypto.Mode
import cn.hutool.crypto.Padding
import cn.hutool.crypto.symmetric.AES
import com.jayway.jsonpath.JsonPath
import kotlinx.coroutines.*
import org.bouncycastle.jce.provider.BouncyCastleProvider
import org.jsoup.Jsoup
import org.mozilla.javascript.Context
import org.mozilla.javascript.ImporterTopLevel
import org.mozilla.javascript.ScriptableObject
import org.seimicrawler.xpath.JXDocument
import java.nio.charset.Charset
import java.security.Security

object OpenJdkPocBench {

    @JvmStatic
    fun runFullBenchmark(iterations: Int): String {
        val t0 = System.nanoTime()
        if (Security.getProvider(BouncyCastleProvider.PROVIDER_NAME) == null) {
            Security.insertProviderAt(BouncyCastleProvider(), 1)
        }

        // 1. Test GB18030 / GBK charset (requires jdk.charsets module)
        val gbk = Charset.forName("GB18030")
        val gbkBytes = "起点中文网测试正文".toByteArray(gbk)
        val gbkDecoded = String(gbkBytes, gbk)
        check(gbkDecoded == "起点中文网测试正文") { "GB18030 roundtrip failed: $gbkDecoded" }

        // 2. Test Kotlin Coroutines structured concurrency + cancellation
        val coroutineResult = runBlocking {
            val deferreds = (1..4).map { idx ->
                async(Dispatchers.Default) {
                    "ch$idx"
                }
            }
            deferreds.awaitAll().joinToString(",")
        }
        check(coroutineResult == "ch1,ch2,ch3,ch4") { "Coroutine result mismatch: $coroutineResult" }

        // 3. Test AES-CBC via Hutool + BouncyCastle
        val aes = AES(Mode.CBC, Padding.PKCS5Padding, "1234567890123456".toByteArray(), "1234567890123456".toByteArray())
        val cipherB64 = aes.encryptBase64("Hello Legado OpenJDK Mobile")
        val plain = aes.decryptStr(cipherB64)
        check(plain == "Hello Legado OpenJDK Mobile") { "AES decrypt mismatch: $plain" }

        val tWarmupDone = System.nanoTime()

        // 4. Test Rhino 1.8.1 interpreted mode + Packages.* Java reflection + Jsoup + XPath + JsonPath
        val sampleHtml = buildString {
            append("<html><body><ul class='books'>")
            for (i in 1..20) {
                append("<li data-id='$i'><a href='/book/$i'>第${i}本书：修仙录</a><span class='author'>作者$i</span></li>")
            }
            append("</ul></body></html>")
        }
        val sampleJson = """{"code":0,"data":{"list":[{"id":1,"title":"玄幻大作","cipher":"$cipherB64"}]}}"""

        val cx = Context.enter()
        var lastOutput = ""
        try {
            cx.languageVersion = Context.VERSION_ES6
            cx.isInterpretedMode = true
            val top = ImporterTopLevel(cx)
            val scriptSource = """
                var doc = Packages.org.jsoup.Jsoup.parse(htmlInput);
                var links = doc.select("ul.books li a");
                var titles = [];
                for (var i = 0; i < links.size(); i++) {
                    titles.push(String(links.get(i).text()));
                }
                var obj = JSON.parse(jsonInput);
                var aes = new Packages.cn.hutool.crypto.symmetric.AES(
                    Packages.cn.hutool.crypto.Mode.CBC,
                    Packages.cn.hutool.crypto.Padding.PKCS5Padding,
                    new Packages.java.lang.String("1234567890123456").getBytes("UTF-8"),
                    new Packages.java.lang.String("1234567890123456").getBytes("UTF-8")
                );
                var decrypted = String(aes.decryptStr(obj.data.list[0].cipher));
                JSON.stringify({count: titles.length, first: titles[0], decrypted: decrypted});
            """.trimIndent()
            val compiled = cx.compileString(scriptSource, "<poc>", 1, null)

            // Warm 1 iteration
            run {
                val scope = cx.newObject(top)
                scope.prototype = top
                scope.parentScope = null
                ScriptableObject.putProperty(scope, "htmlInput", sampleHtml)
                ScriptableObject.putProperty(scope, "jsonInput", sampleJson)
                lastOutput = Context.toString(compiled.exec(cx, scope))
            }

            // Benchmark N iterations
            val tBenchStart = System.nanoTime()
            for (iter in 0 until iterations) {
                val scope = cx.newObject(top)
                scope.prototype = top
                scope.parentScope = null
                ScriptableObject.putProperty(scope, "htmlInput", sampleHtml)
                ScriptableObject.putProperty(scope, "jsonInput", sampleJson)
                lastOutput = Context.toString(compiled.exec(cx, scope))
            }
            val tBenchEnd = System.nanoTime()

            // Also verify JsoupXpath + Jayway JsonPath directly
            val xpathFirst = JXDocument.create(Jsoup.parse(sampleHtml)).selNOne("//ul[@class='books']/li[1]/a/text()").asString()
            val jsonTitle: String = JsonPath.read(sampleJson, "$.data.list[0].title")

            val initMs = (tWarmupDone - t0) / 1_000_000.0
            val benchTotalMs = (tBenchEnd - tBenchStart) / 1_000_000.0
            val benchPerIterMs = benchTotalMs / iterations.coerceAtLeast(1)
            val rt = Runtime.getRuntime()
            val usedHeapMb = (rt.totalMemory() - rt.freeMemory()) / (1024.0 * 1024.0)
            val totalHeapMb = rt.totalMemory() / (1024.0 * 1024.0)

            return buildString {
                append("OK | ")
                append("java=").append(System.getProperty("java.version")).append(" ")
                append("vm=").append(System.getProperty("java.vm.name")).append(" | ")
                append("initMs=").append(String.format("%.1f", initMs)).append(" | ")
                append("iters=").append(iterations).append(" ")
                append("totalMs=").append(String.format("%.1f", benchTotalMs)).append(" ")
                append("perIterMs=").append(String.format("%.2f", benchPerIterMs)).append(" | ")
                append("heapMB=").append(String.format("%.1f/%.1f", usedHeapMb, totalHeapMb)).append(" | ")
                append("xpath=").append(xpathFirst).append(" | ")
                append("jsonPath=").append(jsonTitle).append(" | ")
                append("rhinoOut=").append(lastOutput)
            }
        } finally {
            Context.exit()
        }
    }

    @JvmStatic
    fun main(args: Array<String>) {
        val iters = args.firstOrNull()?.toIntOrNull() ?: 20
        println(runFullBenchmark(iters))
    }
}
