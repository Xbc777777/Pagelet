package io.legado.app.model.webBook

import io.legado.app.constant.AppConst
import io.legado.app.constant.AppLog
import io.legado.app.constant.PreferKey
import io.legado.app.data.appDb
import io.legado.app.data.entities.BookSourcePart
import io.legado.app.data.entities.SearchBook
import io.legado.app.exception.NoStackTraceException
import io.legado.app.help.config.AppConfig
import io.legado.app.ui.book.search.SearchScope
import io.legado.app.utils.getPrefBoolean
import io.legado.app.utils.mapParallelSafe
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.ensureActive
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.catch
import kotlinx.coroutines.flow.collect
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.flow.flow
import kotlinx.coroutines.flow.onCompletion
import kotlinx.coroutines.flow.onEach
import kotlinx.coroutines.flow.onStart
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import splitties.init.appCtx
import kotlin.math.min

class SearchModel(private val scope: CoroutineScope, private val callBack: CallBack) {
    val threadCount = AppConfig.threadCount
    // LEAFLOW-SEAM: Reuse shared bounded daemon Dispatchers.IO.limitedParallelism instead of spawning
    // per-search non-daemon FixedThreadPools that leak on blocking DNS/socket teardown.
    private var searchPool: CoroutineDispatcher? = null
    private var mSearchId = 0L
    private var searchPage = 1
    private var searchKey: String = ""
    private var bookSourceParts = emptyList<BookSourcePart>()
    private var searchBooks = arrayListOf<SearchBook>()
    private var searchJob: Job? = null
    private var workingState = MutableStateFlow(true)


    @OptIn(ExperimentalCoroutinesApi::class)
    private fun initSearchPool() {
        searchPool = Dispatchers.IO.limitedParallelism(min(threadCount, AppConst.MAX_THREAD).coerceAtLeast(1))
    }

    fun search(searchId: Long, key: String) {
        if (searchId != mSearchId) {
            if (key.isEmpty()) {
                return
            }
            searchKey = key
            if (mSearchId != 0L) {
                close()
            }
            searchBooks.clear()
            bookSourceParts = callBack.getSearchScope().getBookSourceParts()
            if (bookSourceParts.isEmpty()) {
                callBack.onSearchCancel(NoStackTraceException("启用书源为空"))
                return
            }
            mSearchId = searchId
            searchPage = 1
            initSearchPool()
        } else {
            searchPage++
        }
        startSearch()
    }

    private fun startSearch() {
        val precision = appCtx.getPrefBoolean(PreferKey.precisionSearch)
        var hasMore = false
        searchJob = scope.launch(searchPool!!) {
            flow {
                for (bs in bookSourceParts) {
                    bs.getBookSource()?.let {
                        emit(it)
                    }
                    workingState.first { it }
                }
            }.onStart {
                callBack.onSearchStart()
            }.mapParallelSafe(threadCount) {
                withTimeout(30000L) {
                    WebBook.searchBookAwait(
                        it, searchKey, searchPage,
                        filter = { name, author, kind ->
                            !precision || name.contains(searchKey) ||
                                    author.contains(searchKey) ||
                                    kind?.contains(searchKey) == true
                        })
                }
            }.onEach { items ->
                for (book in items) {
                    book.releaseHtmlData()
                }
                hasMore = hasMore || items.isNotEmpty()
                appDb.searchBookDao.insert(*items.toTypedArray())
                mergeItems(items, precision)
                currentCoroutineContext().ensureActive()
                callBack.onSearchSuccess(searchBooks)
            }.onCompletion {
                if (it == null) callBack.onSearchFinish(searchBooks.isEmpty(), hasMore)
            }.catch {
                AppLog.put("书源搜索出错\n${it.localizedMessage}", it)
            }.collect()
        }
    }

    // LEAFLOW-SEAM: O(1) LinkedHashMap deduplication per tier preserving 100% upstream 4-tier ranking & otherData order
    private suspend fun mergeItems(newDataS: List<SearchBook>, precision: Boolean) {
        if (newDataS.isNotEmpty()) {
            val equalMap = LinkedHashMap<String, SearchBook>()
            val tagsMap = LinkedHashMap<String, SearchBook>()
            val containsMap = LinkedHashMap<String, SearchBook>()
            val otherMap = LinkedHashMap<String, SearchBook>()
            fun bookKey(book: SearchBook): String = "${book.name}\u0000${book.author}"

            for (it in searchBooks) {
                currentCoroutineContext().ensureActive()
                val k = bookKey(it)
                when {
                    it.name == searchKey || it.author == searchKey -> equalMap.putIfAbsent(k, it)
                    it.kind?.contains(searchKey) == true -> tagsMap.putIfAbsent(k, it)
                    it.name.contains(searchKey) || it.author.contains(searchKey) -> containsMap.putIfAbsent(k, it)
                    else -> otherMap.putIfAbsent(k, it)
                }
            }
            for (nBook in newDataS) {
                currentCoroutineContext().ensureActive()
                val k = bookKey(nBook)
                val targetMap = when {
                    nBook.name == searchKey || nBook.author == searchKey -> equalMap
                    nBook.kind?.contains(searchKey) == true -> tagsMap
                    nBook.name.contains(searchKey) || nBook.author.contains(searchKey) -> containsMap
                    !precision -> otherMap
                    else -> null
                } ?: continue
                val existing = targetMap[k]
                if (existing != null) {
                    existing.addOrigin(nBook.origin)
                } else {
                    targetMap[k] = nBook
                }
            }
            currentCoroutineContext().ensureActive()
            val equalData = ArrayList<SearchBook>(equalMap.size + tagsMap.size + containsMap.size + if (precision) 0 else otherMap.size)
            val sortedEqual = ArrayList(equalMap.values).apply { sortByDescending { it.origins.size } }
            val sortedTags = ArrayList(tagsMap.values).apply { sortByDescending { it.origins.size } }
            val sortedContains = ArrayList(containsMap.values).apply { sortByDescending { it.origins.size } }
            equalData.addAll(sortedEqual)
            equalData.addAll(sortedTags)
            equalData.addAll(sortedContains)
            if (!precision) {
                equalData.addAll(otherMap.values)
            }
            currentCoroutineContext().ensureActive()
            searchBooks = equalData
        }
    }

    fun pause() {
        workingState.value = false
    }

    fun resume() {
        workingState.value = true
    }

    fun cancelSearch() {
        close()
        callBack.onSearchCancel()
    }

    fun close() {
        searchJob?.cancel()
        searchPool = null
        mSearchId = 0L
    }

    interface CallBack {
        fun getSearchScope(): SearchScope
        fun onSearchStart()
        fun onSearchSuccess(searchBooks: List<SearchBook>)
        fun onSearchFinish(isEmpty: Boolean, hasMore: Boolean)
        fun onSearchCancel(exception: Throwable? = null)
    }

}