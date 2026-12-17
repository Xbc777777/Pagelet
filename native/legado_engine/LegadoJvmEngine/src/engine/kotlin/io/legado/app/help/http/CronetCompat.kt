@file:Suppress("unused", "UNUSED_PARAMETER")

package io.legado.app.help.http

import com.leaflow.legado.jvm.LegadoPlatformRegistry
import okhttp3.Interceptor
import okhttp3.Request
import okhttp3.Response
import okhttp3.ResponseBody
import okhttp3.ResponseBody.Companion.asResponseBody
import okhttp3.internal.http.promisesBody
import okio.buffer
import okio.source
import org.brotli.dec.BrotliInputStream
import java.io.IOException
import java.io.InputStream
import java.io.PushbackInputStream
import java.util.zip.GZIPInputStream
import java.util.zip.Inflater
import java.util.zip.InflaterInputStream

/**
 * Pure native OkHttp 5.3.2 decompression interceptor (ZERO redirect hijacking, ZERO client cloning).
 *
 * Verbatim upstream `HttpHelper.kt` handles redirects and `enabledCookieJar` natively on every hop
 * via its own `addNetworkInterceptor` (preserving per-source proxy, dnsIp, callTimeout,
 * okHttpClientManga rate-limiter, `User-Agent: "null"`, and single headers).
 *
 * This interceptor ONLY provides:
 * - Default `Accept-Encoding: gzip, deflate, br` when absent (respecting `Range`).
 * - Transparent decompression of `br`, `gzip`, `x-gzip`, RFC 1950 zlib `deflate`, and RFC 1951 raw `deflate`.
 * - Opt-in debug raw response capture when `LegadoPlatformRegistry.debugRecordingEnabled` is enabled.
 */
object Cronet {
    interface LoaderInterface {
        fun install(): Boolean
        fun preDownload()
    }

    val loader: LoaderInterface = object : LoaderInterface {
        override fun install(): Boolean = true
        override fun preDownload() {}
    }

    private fun isZlibHeader(b0: Int, b1: Int): Boolean {
        if ((b0 and 0x0F) != 0x08) return false
        val cinfo = (b0 ushr 4) and 0x0F
        if (cinfo > 7) return false
        return (((b0 shl 8) or b1) % 31) == 0
    }

    /**
     * InflaterInputStream that deterministically releases its native zlib Inflater on close()
     * (JDK's InflaterInputStream(in, customInflater) sets usesDefaultInflater=false and never calls end()).
     */
    private class AutoClosingInflaterInputStream(
        input: InputStream,
        private val ownedInflater: Inflater
    ) : InflaterInputStream(input, ownedInflater) {
        private val ended = java.util.concurrent.atomic.AtomicBoolean(false)

        override fun close() {
            try {
                super.close()
            } finally {
                if (ended.compareAndSet(false, true)) {
                    ownedInflater.end()
                }
            }
        }
    }

    private val SUPPORTED_ENCODINGS = setOf("br", "gzip", "x-gzip", "deflate")

    internal fun wrapDecompressStream(raw: InputStream, encodingHeader: String): InputStream? {
        val encodings = encodingHeader.split(',')
            .map { it.trim().lowercase() }
            .filter { it.isNotEmpty() && it != "identity" }
        if (encodings.isEmpty()) return null
        if (encodings.any { it !in SUPPORTED_ENCODINGS }) return null

        val ownedInflaters = mutableListOf<Inflater>()
        var current: InputStream = raw
        var wrapped = false
        try {
            for ((idx, enc) in encodings.asReversed().withIndex()) {
                when (enc) {
                    "br" -> {
                        val pb = PushbackInputStream(current, 1)
                        val first = pb.read()
                        if (first == -1) {
                            pb.close()
                            ownedInflaters.forEach { runCatching { it.end() } }
                            return java.io.ByteArrayInputStream(ByteArray(0))
                        }
                        pb.unread(first)
                        current = BrotliInputStream(pb)
                        wrapped = true
                    }
                    "gzip", "x-gzip" -> {
                        val pb = PushbackInputStream(current, 2)
                        val b0 = pb.read()
                        if (b0 == -1) {
                            pb.close()
                            ownedInflaters.forEach { runCatching { it.end() } }
                            return java.io.ByteArrayInputStream(ByteArray(0))
                        }
                        val b1 = pb.read()
                        if (b1 != -1) pb.unread(b1)
                        pb.unread(b0)
                        if (b0 == 0x1F && b1 == 0x8B) {
                            current = GZIPInputStream(pb)
                            wrapped = true
                        } else if (encodings.size == 1 && idx == 0) {
                            return pb
                        } else {
                            current = pb
                        }
                    }
                    "deflate" -> {
                        val pb = PushbackInputStream(current, 2)
                        val b0 = pb.read()
                        if (b0 == -1) {
                            pb.close()
                            ownedInflaters.forEach { runCatching { it.end() } }
                            return java.io.ByteArrayInputStream(ByteArray(0))
                        }
                        val b1 = pb.read()
                        if (b1 != -1) pb.unread(b1)
                        pb.unread(b0)
                        val nowrap = !(b1 != -1 && isZlibHeader(b0, b1))
                        val inf = Inflater(nowrap)
                        ownedInflaters.add(inf)
                        current = AutoClosingInflaterInputStream(pb, inf)
                        wrapped = true
                    }
                }
            }
            return if (wrapped) current else null
        } catch (t: Throwable) {
            ownedInflaters.forEach { runCatching { it.end() } }
            throw t
        }
    }

    internal fun maybeDecompressResponse(request: Request, response: Response, transparentDecompress: Boolean = true): Response {
        if (!transparentDecompress || request.header("Range") != null) return response
        val body = response.body
        if (!response.promisesBody() || body == ResponseBody.EMPTY) return response
        val encoding = response.header("Content-Encoding")?.trim()
        if (encoding.isNullOrEmpty() || encoding.equals("identity", ignoreCase = true)) return response

        val decodedStream = try {
            wrapDecompressStream(body.byteStream(), encoding) ?: return response
        } catch (e: Throwable) {
            runCatching { body.close() }
            throw IOException("Failed to initialize $encoding decoder: ${e.message}", e)
        }

        return response.newBuilder()
            .removeHeader("Content-Encoding")
            .removeHeader("Content-Length")
            .body(decodedStream.source().buffer().asResponseBody(body.contentType(), -1L))
            .build()
    }

    val interceptor: Interceptor = Interceptor { chain ->
        val req = chain.request()
        // Defensively drain AnalyzeUrl.customIp in case any caller flipped AppConfig.isCronet
        io.legado.app.model.analyzeRule.AnalyzeUrl.customIp.remove(req.url.toString().substringBefore('?'))
        val callerAcceptEnc = req.header("Accept-Encoding")?.trim()
        val effectiveReq = if (callerAcceptEnc == null && req.header("Range") == null) {
            req.newBuilder().header("Accept-Encoding", "gzip, deflate, br").build()
        } else {
            req
        }
        val shouldDecompress = req.header("Range") == null && !callerAcceptEnc.equals("identity", ignoreCase = true)
        val resp = maybeDecompressResponse(effectiveReq, chain.proceed(effectiveReq), shouldDecompress)
        if (LegadoPlatformRegistry.debugRecordingEnabled) {
            runCatching {
                val ct = resp.header("Content-Type")?.lowercase().orEmpty()
                val isTextLike = ct.isEmpty() || ct.contains("text") || ct.contains("json") || ct.contains("xml") || ct.contains("javascript")
                if (isTextLike && resp.promisesBody()) {
                    val peekedBytes = resp.peekBody(512 * 1024).bytes()
                    val decoded = com.leaflow.legado.bridge.ResponseCharsetDecoder.decode(
                        peekedBytes,
                        null,
                        resp.header("Content-Type")
                    )
                    LegadoPlatformRegistry.recordLastRawResponse(decoded)
                }
            }
        }
        resp
    }
}
