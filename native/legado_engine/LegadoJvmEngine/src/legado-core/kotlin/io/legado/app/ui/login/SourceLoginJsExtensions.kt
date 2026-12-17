package io.legado.app.ui.login

import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.spi.RequestContext
import io.legado.app.R
import io.legado.app.constant.EventBus
import io.legado.app.data.entities.BaseSource
import io.legado.app.data.entities.HttpTTS
import io.legado.app.help.JsExtensions
import io.legado.app.help.config.ReadBookConfig
import io.legado.app.model.ReadAloud
import io.legado.app.model.ReadBook
import io.legado.app.model.analyzeRule.AnalyzeRule
import io.legado.app.utils.FileUtils
import io.legado.app.utils.GSON
import io.legado.app.utils.postEvent
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import splitties.init.appCtx
import java.io.File
import java.lang.ref.WeakReference

/**
 * LEAFLOW-SEAM: Headless Book-Source JS extensions base replacing Android RssJsExtensions + AppCompatActivity.
 */
@Suppress("unused")
open class BookSourceHostJsExtensions(
    val scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    private val source: BaseSource?,
    val bookType: Int = 0
) : JsExtensions {

    override fun getSource(): BaseSource? = source
    override fun getTag(): String? = source?.getTag()

    val analyzeRule: AnalyzeRule by lazy {
        AnalyzeRule(RequestContext.current()?.activeBook ?: ReadBook.book, source)
    }

    @JvmOverloads
    fun setContent(content: Any?, baseUrl: String? = null): AnalyzeRule {
        return analyzeRule.setContent(content, baseUrl)
    }

    fun put(key: String, value: String): String = analyzeRule.put(key, value)

    fun get(key: String): String = analyzeRule.get(key)

    fun getElements(ruleStr: String): List<Any> = analyzeRule.getElements(ruleStr)

    @JvmOverloads
    open fun getStringList(rule: String?, mContent: String? = null, isUrl: Boolean = false): List<String>? {
        return analyzeRule.getStringList(rule, mContent, isUrl)
    }

    @JvmOverloads
    open fun getString(ruleStr: String?, mContent: String? = null, isUrl: Boolean = false): String {
        return analyzeRule.getString(ruleStr, mContent, isUrl)
    }

    @JvmOverloads
    fun searchBook(key: String, searchScope: String? = null) {
        LegadoPlatformRegistry.activeHost().onDomainEvent(
            "searchBook",
            GSON.toJson(mapOf("key" to key, "searchScope" to searchScope))
        )
    }

    fun addBook(bookUrl: String) {
        LegadoPlatformRegistry.activeHost().onDomainEvent(
            "addBook",
            GSON.toJson(mapOf("bookUrl" to bookUrl, "sourceKey" to (source?.getKey() ?: "")))
        )
    }

    @JvmOverloads
    fun open(name: String, url: String? = null, title: String? = null) {
        LegadoPlatformRegistry.activeHost().openRoute(
            name = name,
            url = url,
            title = title ?: source?.getTag(),
            origin = source?.getKey()
        )
    }

    fun showPhoto(src: String) {
        LegadoPlatformRegistry.activeHost().onDomainEvent(
            "showPhoto",
            GSON.toJson(mapOf("src" to src, "sourceKey" to (source?.getKey() ?: "")))
        )
    }

    fun getReadConfig(): Map<String, Any> = ReadBookConfig.durConfig.toMap()
    fun isNight(): Boolean = io.legado.app.help.config.AppConfig.isNightTheme
}

@Suppress("unused")
class SourceLoginJsExtensions(
    scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    source: BaseSource?,
    bookType: Int = 0,
    callback: Callback? = null
) : BookSourceHostJsExtensions(scope, source, bookType) {

    private val callbackRef: WeakReference<Callback> = WeakReference(callback)

    interface Callback {
        fun upUiData(data: Map<String, Any?>?)
        fun reUiView(deltaUp: Boolean = false)
    }

    fun upLoginData(data: Map<String, Any?>?) {
        callbackRef.get()?.upUiData(data)
    }

    @JvmOverloads
    fun reLoginView(deltaUp: Boolean = false) {
        callbackRef.get()?.reUiView(deltaUp)
    }

    fun refreshExplore() {
        callbackRef.get()?.reUiView()
    }

    fun refreshBookInfo() {
        postEvent(EventBus.REFRESH_BOOK_INFO, true)
    }

    fun refreshBookToc() {
        postEvent(EventBus.REFRESH_BOOK_TOC, true)
    }

    fun refreshContent() {
        postEvent(EventBus.REFRESH_BOOK_CONTENT, true)
    }

    fun copyText(text: String) {
        LegadoPlatformRegistry.activeHost().copyText(text)
    }

    fun clearTtsCache() {
        if (getSource() !is HttpTTS) return
        scope.launch(Dispatchers.IO + LegadoPlatformRegistry.coroutineContext()) {
            ReadAloud.upReadAloudClass()
            val ttsFolderPath = "${appCtx.cacheDir.absolutePath}${File.separator}httpTTS${File.separator}"
            FileUtils.listDirsAndFiles(ttsFolderPath)?.forEach {
                FileUtils.delete(it.absolutePath)
            }
            LegadoPlatformRegistry.activeHost().toast(appCtx.getString(R.string.clear_cache_success), false)
        }
    }

    @JvmOverloads
    fun showBrowser(url: String, html: String? = null, preloadJs: String? = null, config: String? = null) {
        val src = getSource() ?: return
        LegadoPlatformRegistry.activeHost().startBrowser(
            url = url,
            title = src.getTag(),
            html = html,
            headers = null,
            jsInjection = preloadJs
        )
    }
}
