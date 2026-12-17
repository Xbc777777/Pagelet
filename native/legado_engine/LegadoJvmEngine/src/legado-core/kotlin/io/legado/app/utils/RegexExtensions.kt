package io.legado.app.utils

import com.script.ScriptBindings
import com.script.rhino.RhinoScriptEngine
import io.legado.app.data.entities.BookChapter
import io.legado.app.data.entities.ReplaceBook
import io.legado.app.exception.RegexTimeoutException
import io.legado.app.help.RegexJsExtensions
import java.util.regex.Pattern

/**
 * Interruptible CharSequence wrapper that aborts catastrophic regex backtracking (ReDoS)
 * directly inside `java.util.regex.Matcher.find()` with zero leaked threads.
 */
internal class DeadlineCharSequence(
    private val delegate: CharSequence,
    private val deadlineMillis: Long,
    private val ruleName: String
) : CharSequence {
    private var steps = 0

    override val length: Int get() = delegate.length

    override fun get(index: Int): Char {
        if ((++steps and 0x3FF) == 0) {
            if (System.currentTimeMillis() > deadlineMillis || Thread.currentThread().isInterrupted) {
                throw RegexTimeoutException("替换超时\n规则名称:$ruleName")
            }
        }
        return delegate[index]
    }

    override fun subSequence(startIndex: Int, endIndex: Int): CharSequence =
        DeadlineCharSequence(delegate.subSequence(startIndex, endIndex), deadlineMillis, ruleName)

    override fun toString(): String = delegate.toString()
}

/**
 * 带有真正可中断超时检测的正则替换
 * LEAFLOW-SEAM: Uses DeadlineCharSequence directly (zero leaked threads, zero CrashHandler/buildMainHandler/appCtx.restart).
 */
fun CharSequence.replace(
    name: String,
    regex: Regex,
    replacement: String,
    timeout: Long,
    chapter: BookChapter? = null,
    book: ReplaceBook? = null
): String {
    val effectiveTimeout = timeout.coerceAtLeast(100L)
    val deadline = System.currentTimeMillis() + effectiveTimeout
    val guarded = DeadlineCharSequence(this, deadline, name)
    val isJs = replacement.startsWith("@js:")
    val replacementBody = if (isJs) replacement.substring(4) else replacement
    val reJsExtensions by lazy { RegexJsExtensions(name) }
    val matcher = Pattern.compile(regex.pattern, regex.toPattern().flags()).matcher(guarded)
    val stringBuffer = StringBuffer()
    while (matcher.find()) {
        if (System.currentTimeMillis() > deadline || Thread.currentThread().isInterrupted) {
            throw RegexTimeoutException("替换超时\n规则名称:$name")
        }
        if (isJs) {
            val jsResult = RhinoScriptEngine.run {
                val bindings = ScriptBindings()
                bindings["result"] = matcher.group()
                bindings["chapter"] = chapter
                bindings["book"] = book
                bindings["java"] = reJsExtensions
                eval(replacementBody, bindings)
            }.toString()
            matcher.appendReplacement(stringBuffer, jsResult.quoteReplacementJs())
        } else {
            matcher.appendReplacement(stringBuffer, replacementBody)
        }
    }
    matcher.appendTail(stringBuffer)
    return stringBuffer.toString()
}
