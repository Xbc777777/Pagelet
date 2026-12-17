package io.legado.app.ui.book.search

import io.legado.app.data.appDb
import io.legado.app.data.entities.BookSource
import io.legado.app.data.entities.BookSourcePart
import io.legado.app.utils.splitNotBlank

/**
 * Minimal stateless SearchScope adapter for verbatim upstream `SearchModel.kt` (zero Android LiveData).
 */
@Suppress("unused")
data class SearchScope(private var scope: String) {

    constructor(groups: List<String>) : this(groups.joinToString(","))

    constructor(source: BookSource) : this(
        "${source.bookSourceName.replace(":", "")}::${source.bookSourceUrl}"
    )

    constructor(source: BookSourcePart) : this(
        "${source.bookSourceName.replace(":", "")}::${source.bookSourceUrl}"
    )

    override fun toString(): String = scope

    fun isSource(): Boolean = scope.contains("::")

    fun isAll(): Boolean = scope.isEmpty()

    fun getBookSourceParts(): List<BookSourcePart> {
        val list = LinkedHashSet<BookSourcePart>()
        if (scope.isEmpty()) {
            list.addAll(appDb.bookSourceDao.allEnabledPart)
        } else if (scope.contains("::")) {
            val url = scope.substringAfter("::")
            appDb.bookSourceDao.getBookSourcePart(url)?.let { list.add(it) }
        } else {
            scope.splitNotBlank(",").forEach { group ->
                list.addAll(appDb.bookSourceDao.getEnabledPartByGroup(group))
            }
            if (list.isEmpty()) {
                list.addAll(appDb.bookSourceDao.allEnabledPart)
            }
        }
        return list.sortedBy { it.customOrder }
    }
}
