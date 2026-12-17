@file:Suppress("unused", "UNUSED_PARAMETER")

package io.legado.app.utils

import android.content.Context
import com.leaflow.legado.jvm.LegadoMainDispatcher
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import com.leaflow.legado.spi.RequestContext
import io.legado.app.constant.PreferKey
import org.json.JSONArray
import org.json.JSONObject
import java.io.File
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.util.concurrent.ConcurrentHashMap

class ACache private constructor(
    private val namespace: String,
    private val explicitDir: File?,
    private val maxSize: Long = 50_000_000L,
    private val maxCount: Int = Int.MAX_VALUE
) {
    private val ioLock = Any()

    companion object {
        const val TIME_HOUR = 60 * 60
        const val TIME_DAY = TIME_HOUR * 24

        private val instances = ConcurrentHashMap<String, ACache>()
        fun get(cacheDir: File, maxSize: Long = 50_000_000L, maxCount: Int = Int.MAX_VALUE): ACache {
            val safeDir = LegadoPlatformRegistry.resolveSafeSandboxFile(cacheDir)
            val ns = safeDir.name.ifBlank { "ACache" }
            val key = "${safeDir.path}:$maxSize:$maxCount"
            return instances.computeIfAbsent(key) { ACache(ns, safeDir, maxSize, maxCount) }
        }
        fun get(context: Context = splitties.init.appCtx, cacheName: String = "ACache"): ACache {
            val base = File(LegadoPlatformRegistry.dataDir, "acache")
            val candidate = File(base, cacheName)
            LegadoPlatformRegistry.resolveSafeSandboxFile(candidate)
            val canonBase = base.canonicalFile
            val canonCand = candidate.canonicalFile
            if (canonCand.path != canonBase.path && !canonCand.path.startsWith(canonBase.path + File.separator)) {
                throw SecurityException("Invalid ACache namespace: $cacheName")
            }
            return instances.computeIfAbsent("ns:$cacheName") { ACache(cacheName, null) }
        }
        fun get(cacheName: String): ACache = get(splitties.init.appCtx, cacheName)

        fun clearExpiredAll() {
            for (cache in instances.values) {
                cache.clearExpired()
            }
        }

        fun clearAllNamespaces() {
            for (cache in instances.values) {
                cache.clear()
            }
        }
    }

    private fun rootDir(): File {
        val raw = explicitDir ?: File(File(LegadoPlatformRegistry.dataDir, "acache"), namespace)
        val safe = LegadoPlatformRegistry.resolveSafeSandboxFile(raw)
        if (!safe.exists()) safe.mkdirs()
        return safe
    }

    private fun dataFile(key: String): File = File(rootDir(), "${MD5Utils.md5Encode(key)}.dat")
    private fun metaFile(key: String): File = File(rootDir(), "${MD5Utils.md5Encode(key)}.exp")

    private fun atomicWriteBytesLocked(target: File, bytes: ByteArray) {
        target.parentFile?.mkdirs()
        val tmp = File(target.parentFile, ".${target.name}.${System.nanoTime()}.tmp")
        tmp.writeBytes(bytes)
        try {
            Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING, StandardCopyOption.ATOMIC_MOVE)
        } catch (_: Throwable) {
            Files.move(tmp.toPath(), target.toPath(), StandardCopyOption.REPLACE_EXISTING)
        }
    }

    private fun isExpiredLocked(key: String): Boolean {
        val mf = metaFile(key)
        if (!mf.isFile) return false
        val deadline = runCatching { mf.readText(Charsets.UTF_8).trim().toLong() }.getOrNull()
        if (deadline == null || (deadline > 0L && System.currentTimeMillis() > deadline)) {
            removeLocked(key)
            return true
        }
        return false
    }

    private fun writeMetaLocked(key: String, saveTime: Int) {
        val mf = metaFile(key)
        if (saveTime > 0) {
            val deadline = System.currentTimeMillis() + saveTime * 1000L
            runCatching { atomicWriteBytesLocked(mf, deadline.toString().toByteArray(Charsets.UTF_8)) }
        } else {
            runCatching { mf.delete() }
        }
    }

    private fun removeLocked(key: String): Boolean {
        val d1 = runCatching { dataFile(key).delete() }.getOrDefault(false)
        runCatching { metaFile(key).delete() }
        return d1
    }

    private fun trimLruLocked() {
        if (maxSize <= 0L && maxCount == Int.MAX_VALUE) return
        val dir = rootDir()
        val dataFiles = dir.listFiles { _, name -> name.endsWith(".dat") } ?: return
        var totalSize = dataFiles.sumOf { it.length() }
        var totalCount = dataFiles.size
        if ((maxSize <= 0L || totalSize <= maxSize) && totalCount <= maxCount) return
        val sorted = dataFiles.sortedBy { it.lastModified() }
        for (f in sorted) {
            if ((maxSize <= 0L || totalSize <= maxSize) && totalCount <= maxCount) break
            val len = f.length()
            if (f.delete()) {
                totalSize -= len
                totalCount--
                File(dir, f.name.removeSuffix(".dat") + ".exp").delete()
            }
        }
    }

    fun put(key: String, value: String, saveTime: Int = 0) {
        synchronized(ioLock) {
            runCatching {
                atomicWriteBytesLocked(dataFile(key), value.toByteArray(Charsets.UTF_8))
                writeMetaLocked(key, saveTime)
                trimLruLocked()
            }
        }
    }

    fun put(key: String, value: ByteArray, saveTime: Int = 0) {
        synchronized(ioLock) {
            runCatching {
                atomicWriteBytesLocked(dataFile(key), value)
                writeMetaLocked(key, saveTime)
                trimLruLocked()
            }
        }
    }

    fun put(key: String, value: JSONObject, saveTime: Int = 0) = put(key, value.toString(), saveTime)
    fun put(key: String, value: JSONArray, saveTime: Int = 0) = put(key, value.toString(), saveTime)

    fun getAsString(key: String): String? = synchronized(ioLock) {
        if (isExpiredLocked(key)) return null
        val f = dataFile(key)
        if (!f.isFile) return null
        f.setLastModified(System.currentTimeMillis())
        runCatching { f.readText(Charsets.UTF_8) }.getOrNull()
    }

    fun getAsBinary(key: String): ByteArray? = synchronized(ioLock) {
        if (isExpiredLocked(key)) return null
        val f = dataFile(key)
        if (!f.isFile) return null
        f.setLastModified(System.currentTimeMillis())
        runCatching { f.readBytes() }.getOrNull()
    }

    fun getAsJSONObject(key: String): JSONObject? =
        getAsString(key)?.let { runCatching { JSONObject(it) }.getOrNull() }

    fun getAsJSONArray(key: String): JSONArray? =
        getAsString(key)?.let { runCatching { JSONArray(it) }.getOrNull() }

    fun file(key: String): File? = synchronized(ioLock) {
        if (isExpiredLocked(key)) return null
        val f = dataFile(key)
        if (f.isFile) f else null
    }

    fun remove(key: String): Boolean = synchronized(ioLock) {
        removeLocked(key)
    }

    fun clearExpired() = synchronized(ioLock) {
        val now = System.currentTimeMillis()
        runCatching {
            val dir = rootDir()
            dir.listFiles { _, name -> name.endsWith(".exp") }?.forEach { mf ->
                val deadline = runCatching { mf.readText(Charsets.UTF_8).trim().toLong() }.getOrNull()
                if (deadline == null || (deadline > 0L && now > deadline)) {
                    mf.delete()
                    File(dir, mf.name.removeSuffix(".exp") + ".dat").delete()
                }
            }
            trimLruLocked()
        }
    }

    fun clear() = synchronized(ioLock) {
        runCatching { rootDir().listFiles()?.forEach { it.delete() } }
    }
}

val Context.externalCache: File
    get() = externalCacheDir ?: cacheDir

val Context.externalFiles: File
    get() = getExternalFilesDir(null) ?: filesDir

val isMainThread: Boolean
    get() = LegadoMainDispatcher.isCurrentThread()

fun Throwable.printOnDebug() {}

fun Context.toastOnUi(message: CharSequence?) {
    if (!message.isNullOrEmpty()) LegadoPlatformRegistry.activeHost().toast(message.toString(), false)
}

fun Context.toastOnUi(message: Int) {
    toastOnUi(getString(message))
}

fun Context.longToastOnUi(message: CharSequence?) {
    if (!message.isNullOrEmpty()) LegadoPlatformRegistry.activeHost().toast(message.toString(), true)
}

fun Context.longToastOnUi(message: Int) {
    longToastOnUi(getString(message))
}

fun Context.sendToClip(text: String) {
    LegadoPlatformRegistry.activeHost().copyText(text)
}

fun Context.memorySize(): Long = Runtime.getRuntime().maxMemory()

fun Context.getPrefBoolean(key: String, defValue: Boolean = false): Boolean {
    if (key == PreferKey.precisionSearch) {
        return RequestContext.current()?.precisionSearch ?: defValue
    }
    return defValue
}

fun android.webkit.CookieManager.removeCookie(url: String) {
    val subDomain = NetworkUtils.getSubDomain(url)
    val domain = NetworkUtils.getDomain(url)
    if (subDomain.isNotEmpty()) {
        com.leaflow.legado.spi.LegadoCookieManagerBridge.removeCookieForUrl(subDomain)
        LegadoPlatformRegistry.activeHost().webCookies("clear", subDomain)
    }
    if (domain.isNotEmpty() && domain != subDomain) {
        com.leaflow.legado.spi.LegadoCookieManagerBridge.removeCookieForUrl(domain)
        LegadoPlatformRegistry.activeHost().webCookies("clear", domain)
    }
}

fun android.net.Uri.toRequestBody(contentType: okhttp3.MediaType? = null): okhttp3.RequestBody {
    val file = LegadoPlatformRegistry.resolveSafeSandboxFile(File(this.path ?: this.toString()))
    return object : okhttp3.RequestBody() {
        override fun contentType(): okhttp3.MediaType? = contentType
        override fun contentLength(): Long = if (file.isFile) file.length() else -1L
        override fun writeTo(sink: okio.BufferedSink) {
            file.inputStream().use { input ->
                val buf = ByteArray(8192)
                while (true) {
                    val n = input.read(buf)
                    if (n < 0) break
                    sink.write(buf, 0, n)
                }
            }
        }
    }
}
