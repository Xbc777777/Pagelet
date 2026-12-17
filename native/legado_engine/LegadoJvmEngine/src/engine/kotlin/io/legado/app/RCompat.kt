@file:Suppress("unused", "UNUSED_PARAMETER")

package io.legado.app

object R {
    object string {
        const val error_get_web_content = 1
        const val error_get_toc = 2
        const val error_get_book_info = 3
        const val error_load_toc = 4
        const val error_get_content = 5
        const val content_empty = 6
        const val toc_empty = 7
        const val book_name_empty = 8
        const val book_url_empty = 9
        const val no_next_url = 10
        const val download_url_empty = 11
        const val chapter_url_empty = 12
        const val verify_code = 13
        const val verification_code = 14
        const val network_connection_unavailable = 15
        const val timeout = 16
        const val rule_empty = 17
        const val replace_rule_invalid = 18
        const val intro_show_null = 19
        const val intro_show = 20
        const val chapter_list_empty = 21
        const val clear_cache_success = 22
        const val no_books_dir = 23
        const val unsupport_archivefile_entry = 24
    }

    fun resolveString(resId: Int): String = when (resId) {
        string.error_get_web_content -> "获取网页内容失败: %s"
        string.error_get_toc -> "获取目录失败"
        string.error_get_book_info -> "获取书籍信息失败"
        string.error_load_toc -> "加载目录失败"
        string.error_get_content -> "获取正文失败"
        string.content_empty -> "正文内容为空"
        string.toc_empty -> "目录为空"
        string.book_name_empty -> "书名为空"
        string.book_url_empty -> "书籍链接为空"
        string.no_next_url -> "没有下一页"
        string.download_url_empty -> "下载链接为空"
        string.chapter_url_empty -> "章节链接为空"
        string.verify_code, string.verification_code -> "验证码"
        string.network_connection_unavailable -> "网络不可用"
        string.timeout -> "请求超时"
        string.rule_empty -> "规则为空"
        string.replace_rule_invalid -> "替换规则无效"
        string.intro_show_null -> "简介：无"
        string.intro_show -> "简介：%s"
        string.chapter_list_empty -> "目录列表为空"
        string.clear_cache_success -> "清除缓存成功"
        string.no_books_dir -> "未设置本地书籍目录"
        string.unsupport_archivefile_entry -> "不支持的压缩包内书籍格式"
        else -> "Error($resId)"
    }
}
