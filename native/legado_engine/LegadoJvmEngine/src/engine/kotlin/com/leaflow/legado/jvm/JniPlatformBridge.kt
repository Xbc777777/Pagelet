package com.leaflow.legado.jvm

import com.google.gson.Gson
import com.google.gson.JsonParser
import com.google.gson.reflect.TypeToken
import com.leaflow.legado.spi.RequestContext

/**
 * Pure 5-primitive stateless JNI bridge implementing LegadoPlatformPort (Clean Architecture v3 Route B2).
 * Bound via JNI RegisterNatives in LegadoEngine.mm.
 */
class JniPlatformBridge(private val hostHandle: Long) : LegadoPlatformPort {

    companion object {
        private val GSON = Gson()
        private val STRING_MAP_TYPE = object : TypeToken<Map<String, String>>() {}.type
        private val MULTI_MAP_TYPE = object : TypeToken<Map<String, List<String>>>() {}.type

        @JvmStatic external fun nativeWebViewLoad(hostHandle: Long, requestJson: String): Array<Any?>?
        @JvmStatic external fun nativePresentUiPrompt(hostHandle: Long, kind: String, metaJson: String?, binaryData: ByteArray?): Array<Any?>?
        @JvmStatic external fun nativeWebCookies(hostHandle: Long, op: String, payloadJson: String?): String?
        @JvmStatic external fun nativePlatformQuery(hostHandle: Long, op: String, payloadJson: String?): String?
        @JvmStatic external fun nativeOnDomainEvent(hostHandle: Long, topic: String, payloadJson: String?)

        @Suppress("UNCHECKED_CAST")
        private fun unpackResponse(tuple: Array<Any?>?): RawPlatformResponse? {
            if (tuple == null || tuple.size < 7) return null
            val url = (tuple[0] as? String) ?: ""
            val body = (tuple[1] as? String) ?: ""
            val bodyBytes = tuple[2] as? ByteArray
            val statusCode = (tuple[3] as? Number)?.toInt() ?: 0
            val headersJson = tuple[4] as? String
            val multiHeadersJson = tuple[5] as? String
            val isRedirect = (tuple[6] as? Boolean) ?: false
            val cookieHeader = if (tuple.size >= 8) (tuple[7] as? String)?.takeIf { it.isNotEmpty() } else null
            val headers: Map<String, String> = if (!headersJson.isNullOrEmpty()) {
                try { GSON.fromJson(headersJson, STRING_MAP_TYPE) ?: emptyMap() } catch (_: Throwable) { emptyMap() }
            } else emptyMap()
            val multiHeaders: Map<String, List<String>>? = if (!multiHeadersJson.isNullOrEmpty()) {
                try { GSON.fromJson(multiHeadersJson, MULTI_MAP_TYPE) } catch (_: Throwable) { null }
            } else null
            return RawPlatformResponse(url, body, bodyBytes, statusCode, headers, multiHeaders, isRedirect, cookieHeader)
        }
        @Volatile
        private var sharedCachedDeviceInfo: DeviceInfo? = null
        @Volatile
        private var sharedCachedDeviceInfoAtMs: Long = 0L

        fun invalidateSharedDeviceInfoCache() {
            sharedCachedDeviceInfo = null
            sharedCachedDeviceInfoAtMs = 0L
        }
    }

    private fun injectTaskId(json: String?): String? {
        val taskId = RequestContext.current()?.effectiveCancelTaskId ?: return json
        return try {
            val obj = if (json.isNullOrBlank()) {
                com.google.gson.JsonObject()
            } else {
                val parsed = JsonParser.parseString(json)
                if (parsed.isJsonObject) parsed.asJsonObject else return json
            }
            if (!obj.has("_leaflowTaskId")) {
                obj.addProperty("_leaflowTaskId", taskId)
            }
            obj.toString()
        } catch (_: Throwable) {
            json
        }
    }

    override fun webViewLoad(requestJson: String): RawPlatformResponse? =
        unpackResponse(nativeWebViewLoad(hostHandle, injectTaskId(requestJson) ?: requestJson))

    override fun presentUiPrompt(kind: String, metaJson: String?, binaryData: ByteArray?): RawPlatformResponse? =
        unpackResponse(nativePresentUiPrompt(hostHandle, kind, injectTaskId(metaJson), binaryData))

    override fun webCookies(op: String, payloadJson: String?): String? =
        nativeWebCookies(hostHandle, op, payloadJson)

    override fun platformQuery(op: String, payloadJson: String?): String? =
        nativePlatformQuery(hostHandle, op, payloadJson)

    override fun onDomainEvent(topic: String, payloadJson: String?) {
        nativeOnDomainEvent(hostHandle, topic, payloadJson)
    }

    override fun invalidateDeviceInfoCache() {
        invalidateSharedDeviceInfoCache()
    }

    override fun deviceInfo(): DeviceInfo {
        val now = System.currentTimeMillis()
        val prev = sharedCachedDeviceInfo
        if (prev != null && now - sharedCachedDeviceInfoAtMs < 5_000L) return prev
        val parsed = LegadoPlatformPort.parseDeviceInfo(nativePlatformQuery(hostHandle, "deviceInfo", null))
        sharedCachedDeviceInfo = parsed
        sharedCachedDeviceInfoAtMs = now
        return parsed
    }
}
