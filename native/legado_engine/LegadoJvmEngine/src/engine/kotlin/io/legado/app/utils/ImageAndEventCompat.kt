@file:Suppress("unused", "UNUSED_PARAMETER")

package io.legado.app.utils

import android.content.Context
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import io.legado.app.constant.EventBus
import org.jsoup.Jsoup
import org.jsoup.parser.Parser
import java.io.File
import java.io.InputStream

fun postEvent(tag: String, value: Any) {
    when (tag) {
        EventBus.REFRESH_BOOK_INFO -> LegadoPlatformRegistry.emitDomainEvent("reader", mapOf("op" to "refreshBookInfo"))
        EventBus.REFRESH_BOOK_TOC -> LegadoPlatformRegistry.emitDomainEvent("reader", mapOf("op" to "refreshBookToc"))
        EventBus.REFRESH_BOOK_CONTENT -> LegadoPlatformRegistry.emitDomainEvent("reader", mapOf("op" to "refreshContent"))
        else -> {}
    }
}

fun Context.openUrl(url: String, mimeType: String? = null) {
    LegadoPlatformRegistry.activeHost().openUrl(url, mimeType)
}

object SvgUtils {
    private fun parseSvgLength(raw: String?): Int? {
        if (raw.isNullOrBlank()) return null
        val cleaned = raw.trim().lowercase()
            .removeSuffix("px")
            .removeSuffix("pt")
            .removeSuffix("em")
            .removeSuffix("rem")
            .removeSuffix("cm")
            .removeSuffix("mm")
            .removeSuffix("in")
            .trim()
        return cleaned.toDoubleOrNull()?.toInt()?.takeIf { it > 0 }
    }

    private fun parseSvgTextSize(text: String): Pair<Int, Int>? {
        if (!text.contains("<svg", ignoreCase = true)) return null
        val svgEl = runCatching {
            Jsoup.parse(text, "", Parser.xmlParser()).selectFirst("svg")
        }.getOrNull() ?: return null

        val w = parseSvgLength(svgEl.attr("width"))
        val h = parseSvgLength(svgEl.attr("height"))
        if (w != null && h != null) return w to h

        val vb = svgEl.attr("viewBox").ifBlank { svgEl.attr("viewbox") }.trim()
        if (vb.isNotEmpty()) {
            val parts = vb.split(',', ' ', '\t', '\r', '\n').filter { it.isNotEmpty() }
            if (parts.size >= 4) {
                val vw = parts[2].toDoubleOrNull()?.toInt()
                val vh = parts[3].toDoubleOrNull()?.toInt()
                if (vw != null && vh != null && vw > 0 && vh > 0) return vw to vh
            }
        }
        return null
    }

    fun getSize(inputStream: InputStream): Pair<Int, Int>? = runCatching {
        val buf = ByteArray(16384)
        var total = 0
        while (total < buf.size) {
            val n = inputStream.read(buf, total, buf.size - total)
            if (n < 0) break
            total += n
        }
        if (total <= 0) null else parseSvgTextSize(String(buf, 0, total, Charsets.UTF_8))
    }.getOrNull()

    fun getSize(file: File): Pair<Int, Int>? = runCatching {
        val safe = LegadoPlatformRegistry.resolveSafeSandboxFile(file)
        if (!safe.isFile) return null
        safe.inputStream().use { getSize(it) }
    }.getOrNull()

    fun getSize(path: String): Pair<Int, Int>? = getSize(File(path))
    fun createDrawable(inputStream: InputStream): Any? = null
}
