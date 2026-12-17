package io.legado.app.utils

import io.legado.app.constant.AppLog
import io.legado.app.data.entities.BaseSource
import io.legado.app.data.entities.Book
import io.legado.app.data.entities.BookSource
import java.io.ByteArrayInputStream
import java.io.File
import java.io.InputStream

/**
 * 加密图片解密工具
 */
object ImageUtils {

    /**
     * @param isCover 根据这个执行书源中不同的解密规则
     * @return 解密失败返回Null 解密规则为空不处理
     */
    fun decode(
        src: String, bytes: ByteArray, isCover: Boolean,
        source: BaseSource?, book: Book? = null
    ): ByteArray? {
        val ruleJs = getRuleJs(source, isCover)
        if (ruleJs.isNullOrBlank()) return bytes
        //解密库hutool.crypto ByteArray|InputStream -> ByteArray
        return kotlin.runCatching {
            source?.evalJS(ruleJs) {
                put("book", book)
                put("result", bytes)
                put("src", src)
            } as ByteArray
        }.onFailure {
            AppLog.putDebug("${src}解密错误", it)
        }.getOrNull()
    }

    fun decode(
        src: String, inputStream: InputStream, isCover: Boolean,
        source: BaseSource?, book: Book? = null
    ): InputStream? {
        val ruleJs = getRuleJs(source, isCover)
        if (ruleJs.isNullOrBlank()) return inputStream
        //解密库hutool.crypto ByteArray|InputStream -> ByteArray
        return kotlin.runCatching {
            val bytes = source?.evalJS(ruleJs) {
                put("book", book)
                put("result", inputStream)
                put("src", src)
            } as ByteArray
            ByteArrayInputStream(bytes)
        }.onFailure {
            AppLog.putDebug("${src}解密错误", it)
        }.getOrNull()
    }

    fun skipDecode(source: BaseSource?, isCover: Boolean): Boolean {
        return getRuleJs(source, isCover).isNullOrBlank()
    }

    // LEAFLOW-SEAM: Pure magic-byte image header check (replaces BitmapFactory.inJustDecodeBounds)
    fun isImageHeader(bytes: ByteArray?): Boolean {
        if (bytes == null || bytes.size < 4) return false
        val b0 = bytes[0].toInt() and 0xFF
        val b1 = bytes[1].toInt() and 0xFF
        val b2 = bytes[2].toInt() and 0xFF
        val b3 = bytes[3].toInt() and 0xFF
        // PNG
        if (bytes.size >= 24 && b0 == 0x89 && b1 == 0x50 && b2 == 0x4E && b3 == 0x47) return true
        // JPEG
        if (b0 == 0xFF && b1 == 0xD8 && b2 == 0xFF) return true
        // GIF
        if (bytes.size >= 10 && b0 == 0x47 && b1 == 0x49 && b2 == 0x46 && b3 == 0x38) return true
        // WebP (RIFF....WEBP)
        if (bytes.size >= 12 && b0 == 0x52 && b1 == 0x49 && b2 == 0x46 && b3 == 0x46 &&
            bytes[8].toInt() == 'W'.code && bytes[9].toInt() == 'E'.code &&
            bytes[10].toInt() == 'B'.code && bytes[11].toInt() == 'P'.code
        ) return true
        // BMP
        if (bytes.size >= 26 && b0 == 0x42 && b1 == 0x4D) return true
        // ICO / CUR
        if (b0 == 0x00 && b1 == 0x00 && (b2 == 0x01 || b2 == 0x02) && b3 == 0x00) return true
        // TIFF (little-endian II*\0 or big-endian MM\0*)
        if ((b0 == 0x49 && b1 == 0x49 && b2 == 0x2A && b3 == 0x00) ||
            (b0 == 0x4D && b1 == 0x4D && b2 == 0x00 && b3 == 0x2A)
        ) return true
        // HEIF / HEIC / AVIF (ISO BMFF `....ftyp<brand>`)
        if (bytes.size >= 12 &&
            bytes[4].toInt() == 'f'.code && bytes[5].toInt() == 't'.code &&
            bytes[6].toInt() == 'y'.code && bytes[7].toInt() == 'p'.code
        ) {
            val brand = String(bytes, 8, 4, Charsets.US_ASCII)
            if (brand == "heic" || brand == "heix" || brand == "hevc" || brand == "hevx" ||
                brand == "mif1" || brand == "msf1" || brand == "avif" || brand == "avis"
            ) return true
        }
        // SVG
        return SvgUtils.getSize(ByteArrayInputStream(bytes)) != null
    }

    fun isImageFile(file: File): Boolean {
        if (!file.isFile || file.length() < 4L) return false
        val header = runCatching {
            file.inputStream().use { input ->
                val buf = ByteArray(16384)
                val n = input.readNBytes(buf, 0, buf.size)
                if (n <= 0) ByteArray(0) else buf.copyOf(n)
            }
        }.getOrNull() ?: return false
        return isImageHeader(header)
    }

    // LEAFLOW-SEAM: Book-source engine only (removed RssSource)
    private fun getRuleJs(
        source: BaseSource?, isCover: Boolean
    ): String? {
        return when (source) {
            is BookSource ->
                if (isCover) source.coverDecodeJs
                else source.getContentRule().imageDecode
            else -> null
        }
    }

}