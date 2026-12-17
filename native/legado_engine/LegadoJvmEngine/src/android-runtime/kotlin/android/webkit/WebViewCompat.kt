@file:Suppress("unused", "UNUSED_PARAMETER")

package android.webkit

import android.content.Context

open class WebView(
    val context: Context? = null,
    private val jsEvaluator: ((String, ((String?) -> Unit)?) -> Unit)? = null
) {
    open fun evaluateJavascript(script: String, resultCallback: ValueCallback<String>?) {
        jsEvaluator?.invoke(script) { v -> resultCallback?.onReceiveValue(v) }
    }
}

fun interface ValueCallback<T> {
    fun onReceiveValue(value: T?)
}
