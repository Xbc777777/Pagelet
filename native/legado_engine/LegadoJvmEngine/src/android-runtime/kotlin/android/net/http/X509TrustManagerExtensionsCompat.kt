@file:Suppress("unused", "UNUSED_PARAMETER")

package android.net.http

import java.security.cert.X509Certificate
import javax.net.ssl.X509TrustManager

class X509TrustManagerExtensions(private val tm: X509TrustManager) {
    fun checkServerTrusted(chain: Array<X509Certificate>, authType: String, host: String): List<X509Certificate> {
        tm.checkServerTrusted(chain, authType)
        return chain.toList()
    }
}
