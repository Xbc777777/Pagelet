package com.leaflow.legado.jvm.bridge

import com.google.gson.JsonObject
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.jvm.bridge.EngineCodec.OUT_GSON
import com.leaflow.legado.jvm.bridge.EngineCodec.bool
import com.leaflow.legado.jvm.bridge.EngineCodec.int
import com.leaflow.legado.jvm.bridge.EngineCodec.long
import com.leaflow.legado.jvm.bridge.EngineCodec.optStr
import com.leaflow.legado.jvm.bridge.EngineCodec.parseBook
import com.leaflow.legado.jvm.bridge.EngineCodec.parseChapter
import com.leaflow.legado.jvm.bridge.EngineCodec.parseReplaceRules
import com.leaflow.legado.jvm.bridge.EngineCodec.str
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookChapter
import io.legado.app.help.book.ContentHelp
import io.legado.app.help.book.ContentProcessor
import io.legado.app.utils.replace
import java.util.regex.Pattern

/**
 * Single upstream content processing & replace-rule evaluation service (`content.process`).
 */
internal object ContentProcessService {

    private val contentProcessorLock = Any()

    fun handleContentProcess(req: JsonObject): String = when (val op = req.optStr("op") ?: "process") {
        "process" -> handleProcessContent(req)
        "testRule" -> handleTestReplaceRule(req)
        "validateRegex" -> {
            val pattern = req.optStr("pattern")
            val err = if (pattern == null) null else try {
                Pattern.compile(pattern)
                null
            } catch (t: Throwable) {
                t.message ?: t.toString()
            }
            OUT_GSON.toJson(mapOf("error" to err))
        }
        "reSegment" -> OUT_GSON.toJson(
            mapOf("text" to ContentHelp.reSegment(req.str("content"), req.optStr("chapterTitle") ?: ""))
        )
        else -> throw IllegalArgumentException("Unknown content.process op: $op")
    }

    private fun handleProcessContent(req: JsonObject): String {
        val book = parseBook(req.optStr("bookJson")) ?: Book()
        val chapter = parseChapter(req.optStr("chapterJson")) ?: BookChapter()
        val rules = parseReplaceRules(req.optStr("rulesJson"))
        val includeTitle = req.bool("includeTitle", true)
        val useReplace = req.bool("useReplace", true)
        val reSegment = req.bool("reSegment", false)
        val chineseConverterType = req.int("chineseConverterType", 0)
        val adaptSpecialStyle = req.bool("adaptSpecialStyle", false)
        val removeSameTitle = req.bool("removeSameTitle", true)

        synchronized(contentProcessorLock) {
            book.setUseReplaceRule(useReplace)
            book.setReSegment(reSegment)
            return LegadoPlatformRegistry.withHost(
                LegadoPlatformRegistry.activeHost(),
                activeBook = book,
                activeChapter = chapter,
                activeReplaceRules = rules,
                chineseConverterType = chineseConverterType,
                adaptSpecialStyle = adaptSpecialStyle
            ) {
                val processor = ContentProcessor.get(book)
                processor.upReplaceRules()
                val nrKey = chapter.getFileName("nr")
                if (removeSameTitle) processor.removeSameTitleCache.remove(nrKey)
                else processor.removeSameTitleCache.add(nrKey)

                val result = processor.getContent(
                    book = book,
                    chapter = chapter,
                    content = req.str("rawContent"),
                    includeTitle = includeTitle,
                    useReplace = useReplace,
                    chineseConvert = chineseConverterType != 0,
                    reSegment = reSegment
                )
                val displayTitle = chapter.getDisplayTitle(
                    processor.getTitleReplaceRules().takeIf { useReplace },
                    chineseConvert = chineseConverterType != 0,
                    replaceBook = book.toReplaceBook()
                )
                OUT_GSON.toJson(mapOf(
                    "sameTitleRemoved" to result.sameTitleRemoved,
                    "displayTitle" to displayTitle,
                    "content" to result.textList.joinToString("\n"),
                    "paragraphs" to result.textList
                ))
            }
        }
    }

    /** Delegates directly to upstream `RegexExtensions.replace` (with built-in interruptible DeadlineCharSequence). */
    private fun handleTestReplaceRule(req: JsonObject): String {
        val text = req.str("text")
        val pattern = req.str("pattern")
        val replacement = req.optStr("replacement") ?: ""
        val isRegex = req.bool("isRegex", true)
        val timeoutMs = req.long("timeoutMs", 3000L).let { if (it > 0) it else 3000L }
        val chapter = parseChapter(req.optStr("chapterJson"))
        val replaceBook = parseBook(req.optStr("bookJson"))?.toReplaceBook()
        return try {
            val out = if (!isRegex) {
                text.replace(pattern, replacement)
            } else {
                text.replace(
                    name = "test",
                    regex = Regex(pattern),
                    replacement = replacement,
                    timeout = timeoutMs,
                    chapter = chapter,
                    book = replaceBook
                )
            }
            OUT_GSON.toJson(mapOf("text" to out))
        } catch (t: Throwable) {
            OUT_GSON.toJson(mapOf("text" to text, "error" to (t.message ?: t.javaClass.simpleName)))
        }
    }
}
