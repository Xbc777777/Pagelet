package com.leaflow.legado.jvm

import io.legado.app.help.http.ObsoleteUrlFactory
import io.legado.app.help.http.okHttpClient
import java.net.Proxy
import java.net.URL
import java.net.URLConnection
import java.net.URLStreamHandler
import java.net.URLStreamHandlerFactory
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Installs upstream `ObsoleteUrlFactory(okHttpClient)` as the JVM URLStreamHandlerFactory
 * (matching upstream Legado `app/src/main/java/io/legado/app/App.kt:95`), so ALL
 * `java.net.URL.openConnection()` / `Jsoup.connect()` / `java.get/post/head` calls run natively
 * through verbatim upstream OkHttp 5.3.2 (ZERO Swift HTTP fallback!).
 */
object PlatformURLStreamHandlerFactory : URLStreamHandlerFactory {
    private val installed = AtomicBoolean(false)
    private val upstreamFactory: ObsoleteUrlFactory by lazy { ObsoleteUrlFactory(okHttpClient) }

    fun installOnce() {
        if (!installed.compareAndSet(false, true)) return
        try {
            URL.setURLStreamHandlerFactory(this)
        } catch (_: Throwable) {
        }
    }

    override fun createURLStreamHandler(protocol: String?): URLStreamHandler? {
        if (!"http".equals(protocol, ignoreCase = true) && !"https".equals(protocol, ignoreCase = true)) {
            return null
        }
        return object : URLStreamHandler() {
            override fun openConnection(u: URL): URLConnection = upstreamFactory.open(u)

            override fun openConnection(u: URL, p: Proxy?): URLConnection =
                if (p != null) ObsoleteUrlFactory(okHttpClient.newBuilder().proxy(p).build()).open(u)
                else upstreamFactory.open(u)

            override fun getDefaultPort(): Int = if ("https".equals(protocol, true)) 443 else 80
        }
    }
}
