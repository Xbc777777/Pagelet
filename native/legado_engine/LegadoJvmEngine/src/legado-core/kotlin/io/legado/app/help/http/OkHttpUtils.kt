package io.legado.app.help.http

import io.legado.app.utils.EncodingDetect
import io.legado.app.utils.GSON
import io.legado.app.utils.Utf8BomUtils
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.suspendCancellableCoroutine
import okhttp3.Call
import okhttp3.Callback
import okhttp3.FormBody
import okhttp3.HttpUrl.Companion.toHttpUrl
import okhttp3.MediaType.Companion.toMediaType
import okhttp3.MultipartBody
import okhttp3.OkHttpClient
import okhttp3.Request
import okhttp3.RequestBody.Companion.asRequestBody
import okhttp3.RequestBody.Companion.toRequestBody
import okhttp3.Response
import okhttp3.ResponseBody
import okhttp3.internal.http.RealResponseBody
import okio.buffer
import okio.source
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.nio.charset.Charset
import java.util.zip.ZipInputStream
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

// LEAFLOW-SEAM: Cap text response body reads to protect the 256MB iOS JVM heap from runaway/binary responses.
private const val MAX_TEXT_RESPONSE_BYTES = 8 * 1024 * 1024

private suspend fun OkHttpClient.newCallWithResponse(
    retry: Int = 0,
    builder: Request.Builder.() -> Unit
): Pair<Call, Response> {
    val requestBuilder = Request.Builder()
    requestBuilder.apply(builder)
    var lastCall: Call? = null
    var response: Response? = null
    try {
        for (i in 0..retry) {
            val call = newCall(requestBuilder.build())
            val next = call.await()
            if (next.isSuccessful) {
                response?.close()
                return call to next
            }
            response?.close()
            lastCall = call
            response = next
        }
        return lastCall!! to response!!
    } catch (t: Throwable) {
        response?.close()
        throw t
    }
}

// LEAFLOW-SEAM: Close superseded retry responses & cancelled in-flight responses/bodies to prevent OkHttp socket leaks & 300s hangs.
suspend fun OkHttpClient.newCallResponse(
    retry: Int = 0,
    builder: Request.Builder.() -> Unit
): Response = newCallWithResponse(retry, builder).second

suspend fun OkHttpClient.newCallResponseBody(
    retry: Int = 0,
    builder: Request.Builder.() -> Unit
): ResponseBody {
    return newCallResponse(retry, builder).body
}

suspend fun OkHttpClient.newCallStrResponse(
    retry: Int = 0,
    builder: Request.Builder.() -> Unit
): StrResponse {
    val (call, response) = newCallWithResponse(retry, builder)
    // LEAFLOW-SEAM: Bind immediate coroutine Job cancellation (e.g. withTimeout / job.cancel()) directly
    // to call.cancel() + response.close() so slow/stalled body streams abort the underlying socket immediately.
    return com.leaflow.legado.spi.TaskCancellationRegistry.withImmediateCancelHook({
        runCatching { call.cancel() }
        runCatching { response.close() }
    }) {
        StrResponse(response, response.body.text())
    }
}

suspend fun Call.await(): Response = suspendCancellableCoroutine { block ->

    block.invokeOnCancellation {
        cancel()
    }

    enqueue(object : Callback {
        override fun onFailure(call: Call, e: IOException) {
            block.resumeWithException(e)
        }

        @OptIn(kotlinx.coroutines.ExperimentalCoroutinesApi::class)
        override fun onResponse(call: Call, response: Response) {
            if (!block.isActive) {
                response.close()
                return
            }
            block.resume(response) {
                response.close()
            }
        }
    })

}

private fun ResponseBody.readBoundedTextBytes(maxBytes: Int = MAX_TEXT_RESPONSE_BYTES): ByteArray {
    val declaredLength = contentLength()
    if (declaredLength > maxBytes) {
        close()
        throw IOException("Response body too large ($declaredLength bytes > $maxBytes limit)")
    }
    use { body ->
        val input = body.byteStream()
        val initialCap = if (declaredLength in 1..65_536) declaredLength.toInt() else 8_192
        val out = ByteArrayOutputStream(initialCap)
        val buf = ByteArray(16_384)
        var total = 0
        while (true) {
            val n = input.read(buf)
            if (n < 0) break
            total += n
            if (total > maxBytes) {
                throw IOException("Response body exceeds $maxBytes byte limit")
            }
            out.write(buf, 0, n)
        }
        return out.toByteArray()
    }
}

fun ResponseBody.text(encode: String? = null): String {
    val responseBytes = com.leaflow.legado.spi.TaskCancellationRegistry.withCurrentTaskCancelHook({ runCatching { close() } }) {
        Utf8BomUtils.removeUTF8BOM(readBoundedTextBytes())
    }
    var charsetName: String? = encode

    charsetName?.let {
        return String(responseBytes, Charset.forName(charsetName))
    }

    //根据http头判断
    contentType()?.charset()?.let { charset ->
        return String(responseBytes, charset)
    }

    //根据内容判断
    charsetName = EncodingDetect.getHtmlEncode(responseBytes)
    return String(responseBytes, Charset.forName(charsetName))
}

fun ResponseBody.decompressed(): ResponseBody {
    val contentType = contentType()?.toString()
    if (contentType != "application/zip") {
        return this
    }
    val source = ZipInputStream(byteStream()).apply {
        try {
            nextEntry
        } catch (e: Exception) {
            close()
            throw e
        }
    }.source().buffer()
    return RealResponseBody(null, -1, source)
}

fun Request.Builder.addHeaders(headers: Map<String, String>) {
    headers.forEach {
        addHeader(it.key, it.value)
    }
}

fun Request.Builder.get(url: String, queryMap: Map<String, String>, encoded: Boolean = false) {
    val httpBuilder = url.toHttpUrl().newBuilder()
    queryMap.forEach {
        if (encoded) {
            httpBuilder.addEncodedQueryParameter(it.key, it.value)
        } else {
            httpBuilder.addQueryParameter(it.key, it.value)
        }
    }
    url(httpBuilder.build())
}

fun Request.Builder.get(url: String, encodedQuery: String?) {
    val httpBuilder = url.toHttpUrl().newBuilder()
    httpBuilder.encodedQuery(encodedQuery)
    url(httpBuilder.build())
}

private val formContentType = "application/x-www-form-urlencoded".toMediaType()

fun Request.Builder.postForm(encodedForm: String) {
    post(encodedForm.toRequestBody(formContentType))
}

@Suppress("unused")
fun Request.Builder.postForm(form: Map<String, String>, encoded: Boolean = false) {
    val formBody = FormBody.Builder()
    form.forEach {
        if (encoded) {
            formBody.addEncoded(it.key, it.value)
        } else {
            formBody.add(it.key, it.value)
        }
    }
    post(formBody.build())
}

fun Request.Builder.postMultipart(type: String?, form: Map<String, Any>) {
    val multipartBody = MultipartBody.Builder()
    type?.let {
        multipartBody.setType(type.toMediaType())
    }
    form.forEach {
        when (val value = it.value) {
            is Map<*, *> -> {
                val fileName = value["fileName"] as String
                val file = value["file"]
                val mediaType = (value["contentType"] as? String)?.toMediaType()
                val requestBody = when (file) {
                    is File -> {
                        file.asRequestBody(mediaType)
                    }

                    is ByteArray -> {
                        file.toRequestBody(mediaType)
                    }

                    is String -> {
                        file.toRequestBody(mediaType)
                    }

                    else -> {
                        GSON.toJson(file).toRequestBody(mediaType)
                    }
                }
                multipartBody.addFormDataPart(it.key, fileName, requestBody)
            }

            else -> multipartBody.addFormDataPart(it.key, it.value.toString())
        }
    }
    post(multipartBody.build())
}

fun Request.Builder.postJson(json: String?) {
    json?.let {
        val requestBody = json.toRequestBody("application/json; charset=UTF-8".toMediaType())
        post(requestBody)
    }
}