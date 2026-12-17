@file:Suppress("unused", "UNUSED_PARAMETER")

package io.legado.app.help.config

import android.graphics.Color
import com.google.gson.Gson
import com.google.gson.reflect.TypeToken
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.spi.RequestContext
import com.leaflow.legado.spi.RuntimeConfigSnapshot

object AppConfig {
    const val DEFAULT_DESKTOP_UA = RuntimeConfigSnapshot.DEFAULT_DESKTOP_UA

    @Volatile
    var cachedUserAgent: String = ""

    var userAgent: String
        get() {
            if (cachedUserAgent.isNotBlank()) return cachedUserAgent
            val snap = RuntimeConfigSnapshot.getCurrent()
            if (snap.pushedByHost && snap.userAgent.isNotBlank()) return snap.userAgent
            val active = LegadoPlatformRegistry.activeHostOrNull()?.getWebViewUserAgent()
            if (!active.isNullOrBlank()) return active
            val fallback = LegadoPlatformRegistry.defaultHost.getWebViewUserAgent()
            return if (fallback.isNotBlank()) fallback else DEFAULT_DESKTOP_UA
        }
        set(value) {
            cachedUserAgent = value.trim()
        }

    var addressCache: Map<String, List<java.net.InetAddress>> = emptyMap()
    @Volatile
    private var defaultThreadCount: Int = 16
    var threadCount: Int
        get() = RequestContext.current()?.threadCount
            ?: RuntimeConfigSnapshot.getCurrent().threadCount.takeIf { it > 0 }
            ?: defaultThreadCount
        set(value) { defaultThreadCount = value.coerceIn(1, 64) }
    var isCronet: Boolean = true
    var isGooglePlay: Boolean = false
    var recordLog: Boolean = false
    @Volatile
    private var defaultChineseConverterType: Int = 0
    var chineseConverterType: Int
        get() = RequestContext.current()?.chineseConverterType ?: defaultChineseConverterType
        set(value) { defaultChineseConverterType = value }
    @Volatile
    var replaceEnableDefault: Boolean = true
    var autoRefresh: Boolean = false
    var defaultToRead: Boolean = false
    var showRSS: Boolean = false
    var useDefaultCover: Boolean = false
    var isEInkMode: Boolean = false

    var isNightTheme: Boolean
        get() = RuntimeConfigSnapshot.getCurrent().isDark
        set(_) {}

    var isTransparentStatusBar: Boolean = true
    @Volatile
    var webDavBaseUrl: String = ""
    @Volatile
    var proxy: String? = null
    var readBodyToLH: Boolean = false
    @Volatile
    var checkSourceTimeout: Long = 180_000L
    var bitmapCacheSize: Int = 50
    var imageRetainNum: Int = 0
    @Volatile
    var preDownloadNum: Int = 10
    var sourceEditMaxLine: Int = Int.MAX_VALUE
    @Volatile
    private var defaultAdaptSpecialStyle: Boolean = true
    var adaptSpecialStyle: Boolean
        get() = RequestContext.current()?.adaptSpecialStyle ?: defaultAdaptSpecialStyle
        set(value) { defaultAdaptSpecialStyle = value }
    @Volatile
    var tocCountWords: Boolean = true

    var themeMode: String?
        get() = if (isNightTheme) "2" else "1"
        set(_) {}

    var defaultBookTreeUri: String? = null
    var importBookPath: String? = null
    var bookImportFileName: String? = null
    var bookExportFileName: String? = null
    var episodeExportFileName: String? = null
}

object ReadTipConfig {
    const val none = 0
    const val chapterTitle = 1
    const val time = 2
    const val battery = 3
    const val page = 4
    const val totalProgress = 5
    const val pageAndTotal = 6
    const val bookName = 7
    const val timeBattery = 8
    const val batteryPercentage = 9
    const val timeBatteryPercentage = 10
    const val totalProgress1 = 11
}

object ReadBookConfig {
    private val gson = Gson()
    private val mapType = object : TypeToken<Map<String, Any?>>() {}.type

    data class Config(
        var name: String = "默认",
        var bgStr: String = "#EEEEEE",
        var bgStrNight: String = "#000000",
        var bgStrEInk: String = "#FFFFFF",
        var bgAlpha: Int = 100,
        var bgType: Int = 0,
        var bgTypeNight: Int = 0,
        var bgTypeEInk: Int = 0,
        var darkStatusIcon: Boolean = true,
        var darkStatusIconNight: Boolean = false,
        var darkStatusIconEInk: Boolean = true,
        var textColor: String = "#3E3D3B",
        var textColorNight: String = "#ADADAD",
        var textColorEInk: String = "#000000",
        var textAccentColor: String = "#E53935",
        var textAccentColorNight: String = "#FE4D55",
        var textAccentColorEInk: String = "#000000",
        var pageAnim: Int = 0,
        var pageAnimEInk: Int = 4,
        var textFont: String = "",
        var textBold: Int = 0,
        var textSize: Int = 20,
        var letterSpacing: Float = 0.1f,
        var lineSpacingExtra: Int = 12,
        var paragraphSpacing: Int = 2,
        var titleMode: Int = 0,
        var titleSize: Int = 0,
        var titleTopSpacing: Int = 0,
        var titleBottomSpacing: Int = 0,
        var paragraphIndent: String = "　　",
        var underlineMode: Int = 0,
        var paddingBottom: Int = 6,
        var paddingLeft: Int = 16,
        var paddingRight: Int = 16,
        var paddingTop: Int = 6,
        var headerPaddingBottom: Int = 0,
        var headerPaddingLeft: Int = 16,
        var headerPaddingRight: Int = 16,
        var headerPaddingTop: Int = 0,
        var footerPaddingBottom: Int = 6,
        var footerPaddingLeft: Int = 16,
        var footerPaddingRight: Int = 16,
        var footerPaddingTop: Int = 6,
        var showHeaderLine: Boolean = false,
        var showFooterLine: Boolean = true,
        var tipHeaderLeft: Int = ReadTipConfig.time,
        var tipHeaderMiddle: Int = ReadTipConfig.none,
        var tipHeaderRight: Int = ReadTipConfig.battery,
        var tipFooterLeft: Int = ReadTipConfig.chapterTitle,
        var tipFooterMiddle: Int = ReadTipConfig.none,
        var tipFooterRight: Int = ReadTipConfig.pageAndTotal,
        var tipColor: Int = 0,
        var tipDividerColor: Int = -1,
        var headerMode: Int = 0,
        var footerMode: Int = 0
    ) {
        fun curBgStr(): String = when {
            AppConfig.isEInkMode -> bgStrEInk
            AppConfig.isNightTheme -> bgStrNight
            else -> bgStr
        }

        fun curBgType(): Int = when {
            AppConfig.isEInkMode -> bgTypeEInk
            AppConfig.isNightTheme -> bgTypeNight
            else -> bgType
        }

        fun curTextColor(): Int {
            val hex = when {
                AppConfig.isEInkMode -> textColorEInk
                AppConfig.isNightTheme -> textColorNight
                else -> textColor
            }
            return try { Color.parseColor(hex) } catch (_: Throwable) { Color.BLACK }
        }

        fun curTextAccentColor(): Int {
            val hex = when {
                AppConfig.isEInkMode -> textAccentColorEInk
                AppConfig.isNightTheme -> textAccentColorNight
                else -> textAccentColor
            }
            return try { Color.parseColor(hex) } catch (_: Throwable) { Color.RED }
        }

        fun curStatusIconDark(): Boolean = when {
            AppConfig.isEInkMode -> darkStatusIconEInk
            AppConfig.isNightTheme -> darkStatusIconNight
            else -> darkStatusIcon
        }

        fun curPageAnim(): Int = if (AppConfig.isEInkMode) pageAnimEInk else pageAnim

        fun toMap(): Map<String, Any> = linkedMapOf(
            "name" to name,
            "bgStr" to bgStr,
            "bgStrNight" to bgStrNight,
            "bgStrEInk" to bgStrEInk,
            "bgAlpha" to bgAlpha,
            "bgType" to bgType,
            "bgTypeNight" to bgTypeNight,
            "bgTypeEInk" to bgTypeEInk,
            "darkStatusIcon" to darkStatusIcon,
            "darkStatusIconNight" to darkStatusIconNight,
            "darkStatusIconEInk" to darkStatusIconEInk,
            "textColor" to textColor,
            "textColorNight" to textColorNight,
            "textColorEInk" to textColorEInk,
            "textAccentColor" to textAccentColor,
            "textAccentColorNight" to textAccentColorNight,
            "textAccentColorEInk" to textAccentColorEInk,
            "pageAnim" to pageAnim,
            "pageAnimEInk" to pageAnimEInk,
            "textFont" to textFont,
            "textBold" to textBold,
            "textSize" to textSize,
            "letterSpacing" to letterSpacing,
            "lineSpacingExtra" to lineSpacingExtra,
            "paragraphSpacing" to paragraphSpacing,
            "titleMode" to titleMode,
            "titleSize" to titleSize,
            "titleTopSpacing" to titleTopSpacing,
            "titleBottomSpacing" to titleBottomSpacing,
            "paragraphIndent" to paragraphIndent,
            "underlineMode" to underlineMode,
            "paddingBottom" to paddingBottom,
            "paddingLeft" to paddingLeft,
            "paddingRight" to paddingRight,
            "paddingTop" to paddingTop,
            "headerPaddingBottom" to headerPaddingBottom,
            "headerPaddingLeft" to headerPaddingLeft,
            "headerPaddingRight" to headerPaddingRight,
            "headerPaddingTop" to headerPaddingTop,
            "footerPaddingBottom" to footerPaddingBottom,
            "footerPaddingLeft" to footerPaddingLeft,
            "footerPaddingRight" to footerPaddingRight,
            "footerPaddingTop" to footerPaddingTop,
            "showHeaderLine" to showHeaderLine,
            "showFooterLine" to showFooterLine,
            "tipHeaderLeft" to tipHeaderLeft,
            "tipHeaderMiddle" to tipHeaderMiddle,
            "tipHeaderRight" to tipHeaderRight,
            "tipFooterLeft" to tipFooterLeft,
            "tipFooterMiddle" to tipFooterMiddle,
            "tipFooterRight" to tipFooterRight,
            "tipColor" to tipColor,
            "tipDividerColor" to tipDividerColor,
            "headerMode" to headerMode,
            "footerMode" to footerMode
        )
    }

    var pageAnim: Int = 0
    @Volatile
    private var paragraphIndentOverride: String? = null
    var paragraphIndent: String
        get() = paragraphIndentOverride ?: RuntimeConfigSnapshot.getCurrent().paragraphIndent
        set(value) { paragraphIndentOverride = value }

    val durConfig: Config
        get() {
            val snap = RuntimeConfigSnapshot.getCurrent()
            return Config(
                bgStr = snap.bgStr,
                bgStrNight = snap.bgStrNight,
                textColor = snap.textColor,
                textColorNight = snap.textColorNight,
                textSize = snap.textSize,
                lineSpacingExtra = snap.lineSpacingExtra,
                paragraphSpacing = snap.paragraphSpacing,
                letterSpacing = snap.letterSpacing,
                paragraphIndent = snap.paragraphIndent
            )
        }

    val textSize: Int get() = durConfig.textSize
    val bgStr: String get() = durConfig.curBgStr()
    val textColor: Int get() = durConfig.curTextColor()
    val shareLayout: Boolean = true
}

object ThemeConfig {
    data class Config(
        var themeName: String = "默认",
        var isNightTheme: Boolean = false,
        var primaryColor: String = "#4A90E2",
        var accentColor: String = "#4A90E2",
        var backgroundColor: String = "#FFFFFF",
        var bottomBackground: String = "#FFFFFF",
        var transparentNavBar: Boolean = false,
        var backgroundImgPath: String? = null,
        var backgroundImgBlur: Int = 0
    ) {
        fun toMap(): Map<String, Any?> = mapOf(
            "themeName" to themeName,
            "isNightTheme" to isNightTheme,
            "primaryColor" to primaryColor,
            "accentColor" to accentColor,
            "backgroundColor" to backgroundColor,
            "bottomBackground" to bottomBackground,
            "transparentNavBar" to transparentNavBar,
            "backgroundImgPath" to backgroundImgPath,
            "backgroundImgBlur" to backgroundImgBlur
        )
    }

    val isDark: Boolean get() = AppConfig.isNightTheme

    fun getDurConfig(context: android.content.Context = splitties.init.appCtx): Config {
        val snap = RuntimeConfigSnapshot.getCurrent()
        val dark = snap.isDark
        return Config(
            themeName = if (dark) "深色" else "浅色",
            isNightTheme = dark,
            primaryColor = snap.accentColor,
            accentColor = snap.accentColor,
            backgroundColor = if (dark) snap.bgStrNight else snap.bgStr,
            bottomBackground = if (dark) snap.bgStrNight else snap.bgStr
        )
    }
}
