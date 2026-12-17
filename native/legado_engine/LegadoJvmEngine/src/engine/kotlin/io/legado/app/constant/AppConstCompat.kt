@file:Suppress("unused", "UNUSED_PARAMETER")

package io.legado.app.constant

import com.leaflow.legado.jvm.LegadoPlatformRegistry
import java.text.SimpleDateFormat
import java.util.Locale

object AppConst {
    const val UA_NAME = "User-Agent"
    const val MAX_THREAD = 6
    const val DEFAULT_WEBDAV_ID = -1L

    val androidId: String
        get() {
            val raw = LegadoPlatformRegistry.activeHost().getAndroidId().trim()
            val base = if (raw.isEmpty()) "leaflow-ios-device" else raw
            return if (base.length >= 16) base else base.padEnd(16, '0')
        }

    val dateFormat: SimpleDateFormat
        get() = SimpleDateFormat("yyyy/MM/dd HH:mm", Locale.getDefault())

    val timeFormat: SimpleDateFormat
        get() = SimpleDateFormat("HH:mm", Locale.getDefault())

    val fileNameFormat: SimpleDateFormat
        get() = SimpleDateFormat("yy-MM-dd-HH-mm-ss", Locale.getDefault())

    val charsets = arrayOf("UTF-8", "GB2312", "GB18030", "GBK", "Unicode", "UTF-16", "UTF-16LE", "ASCII")

    val imagePathKey = "imagePath"

    val appInfo: AppInfo = AppInfo()

    data class AppInfo(
        val versionCode: Long = 3250000L,
        val versionName: String = "3.25.0",
        val appVariant: AppVariant = AppVariant.OFFICIAL
    )

    enum class AppVariant { OFFICIAL, BETA_RELEASE, BETA_RELEASEA, UNKNOWN }
}

object AppLog {
    fun put(message: String?, throwable: Throwable? = null, toast: Boolean = false) {
        if (!toast &&
            com.leaflow.legado.spi.RequestContext.current()?.isBatchMode == true &&
            !LegadoPlatformRegistry.debugRecordingEnabled
        ) {
            return
        }
        val msg = buildString {
            if (!message.isNullOrEmpty()) append(message)
            if (throwable != null) {
                if (isNotEmpty()) append(": ")
                append(throwable.message ?: throwable.javaClass.simpleName)
            }
        }
        if (msg.isNotEmpty()) {
            LegadoPlatformRegistry.activeHost().log(msg)
        }
        if (toast && !message.isNullOrEmpty()) {
            LegadoPlatformRegistry.activeHost().toast(message, false)
        }
    }

    fun putDebug(message: String?, throwable: Throwable? = null) {
        put(message, throwable, false)
    }
}

object PreferKey {
    const val precisionSearch = "precisionSearch"
}
