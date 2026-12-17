package com.leaflow.legado.spi

import com.google.gson.JsonParser
import com.leaflow.legado.jvm.DeviceInfo

/**
 * Push-based immutable runtime configuration snapshot updated by the Swift host
 * on startup and appearance/settings changes.
 *
 * All hot-path config reads (AppConfig, ReadBookConfig, ThemeConfig, WebSettings)
 * read from memory in O(1) with ZERO pull-based JNI callbacks.
 */
data class RuntimeConfigSnapshot(
    val androidId: String = "leaflow-ios-device",
    val userAgent: String = DEFAULT_DESKTOP_UA,
    val sandboxRootPath: String = System.getProperty("java.io.tmpdir", "/tmp"),
    val isDark: Boolean = false,
    val bgStr: String = "#F7F3E9",
    val bgStrNight: String = "#1C1C1E",
    val textColor: String = "#3E3D3B",
    val textColorNight: String = "#ADADAD",
    val accentColor: String = "#4A90E2",
    val textSize: Int = 18,
    val lineSpacingExtra: Int = 12,
    val paragraphSpacing: Int = 2,
    val letterSpacing: Float = 0.1f,
    val paragraphIndent: String = "　　",
    val threadCount: Int = 16,
    val pushedByHost: Boolean = false
) {
    companion object {
        const val DEFAULT_DESKTOP_UA =
            "Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36"

        private val snapshotLock = Any()

        @Volatile
        private var currentSnapshot: RuntimeConfigSnapshot = RuntimeConfigSnapshot()

        @JvmStatic
        fun getCurrent(): RuntimeConfigSnapshot = currentSnapshot

        @JvmStatic
        fun resetForTest() {
            synchronized(snapshotLock) {
                currentSnapshot = RuntimeConfigSnapshot()
            }
        }

        @JvmStatic
        fun updateFromJson(json: String?) {
            if (json.isNullOrBlank()) return
            runCatching {
                val obj = JsonParser.parseString(json).asJsonObject
                fun optStr(k: String): String? = runCatching {
                    obj.get(k)?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asString?.trim()?.takeIf { it.isNotEmpty() }
                }.getOrNull()
                fun optRawStr(k: String): String? = runCatching {
                    obj.get(k)?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asString
                }.getOrNull()
                fun optBool(k: String): Boolean? = runCatching {
                    obj.get(k)?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asBoolean
                }.getOrNull()
                fun optInt(k: String): Int? = runCatching {
                    obj.get(k)?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asInt
                }.getOrNull()
                fun optFloat(k: String): Float? = runCatching {
                    obj.get(k)?.takeIf { !it.isJsonNull && it.isJsonPrimitive }?.asFloat
                }.getOrNull()

                synchronized(snapshotLock) {
                    val prev = currentSnapshot
                    val isDark = optBool("isDark") ?: prev.isDark
                    currentSnapshot = prev.copy(
                        androidId = optStr("androidId") ?: prev.androidId,
                        userAgent = optStr("userAgent") ?: prev.userAgent,
                        sandboxRootPath = optStr("sandboxRootPath") ?: prev.sandboxRootPath,
                        isDark = isDark,
                        bgStr = optStr("bgStr") ?: prev.bgStr,
                        bgStrNight = optStr("bgStrNight") ?: prev.bgStrNight,
                        textColor = optStr("textColor") ?: prev.textColor,
                        textColorNight = optStr("textColorNight") ?: prev.textColorNight,
                        accentColor = optStr("accentColor") ?: prev.accentColor,
                        textSize = optInt("textSize")?.takeIf { it > 0 } ?: prev.textSize,
                        lineSpacingExtra = optInt("lineSpacingExtra") ?: prev.lineSpacingExtra,
                        paragraphSpacing = optInt("paragraphSpacing") ?: prev.paragraphSpacing,
                        letterSpacing = optFloat("letterSpacing") ?: prev.letterSpacing,
                        paragraphIndent = optRawStr("paragraphIndent") ?: prev.paragraphIndent,
                        threadCount = optInt("threadCount")?.coerceIn(1, 64) ?: prev.threadCount,
                        pushedByHost = true
                    )
                }
            }
        }

        @JvmStatic
        fun mergeDeviceInfo(info: DeviceInfo) {
            synchronized(snapshotLock) {
                val prev = currentSnapshot
                currentSnapshot = prev.copy(
                    androidId = info.androidId.ifBlank { prev.androidId },
                    userAgent = info.userAgent.ifBlank { prev.userAgent },
                    sandboxRootPath = info.sandboxRootPath.ifBlank { prev.sandboxRootPath }
                )
            }
        }
    }
}
