package io.legado.app.utils

import android.net.Uri
import com.leaflow.legado.jvm.LegadoPlatformRegistry
import io.legado.app.constant.AppPattern.archiveFileRegex
import io.legado.app.utils.compress.LibArchiveUtils
import splitties.init.appCtx
import java.io.File

/* 自动判断压缩文件后缀 然后再调用具体的实现 — LEAFLOW-SEAM: Pure File API (no Android DocumentFile/ParcelFileDescriptor/FileDoc) */
@Suppress("unused", "MemberVisibilityCanBePrivate")
object ArchiveUtils {

    const val TEMP_FOLDER_NAME = "ArchiveTemp"

    val TEMP_PATH: String
        get() = appCtx.externalCache.getFile(TEMP_FOLDER_NAME).createFolderIfNotExist().absolutePath

    private fun resolveUriToFile(uri: Uri): File {
        val raw = uri.path?.takeIf { it.isNotBlank() } ?: uri.toString()
        return LegadoPlatformRegistry.resolveSafeSandboxFile(File(raw))
    }

    fun deCompress(
        archiveUri: Uri,
        path: String = TEMP_PATH,
        filter: ((String) -> Boolean)? = null
    ): List<File> = deCompress(resolveUriToFile(archiveUri), path, filter)

    fun deCompress(
        archivePath: String,
        path: String = TEMP_PATH,
        filter: ((String) -> Boolean)? = null
    ): List<File> = deCompress(File(archivePath), path, filter)

    fun deCompress(
        archiveFile: File,
        path: String = TEMP_PATH,
        filter: ((String) -> Boolean)? = null
    ): List<File> {
        val safeArchive = LegadoPlatformRegistry.resolveSafeSandboxFile(archiveFile)
        if (safeArchive.isDirectory) throw IllegalArgumentException("Unexpected Folder input")
        val name = safeArchive.name
        checkAchieve(name)
        val workDir = LegadoPlatformRegistry.resolveSafeSandboxFile(
            File(File(path), MD5Utils.md5Encode16(name))
        ).apply { mkdirs() }
        return LibArchiveUtils.unArchive(safeArchive, workDir, filter)
    }

    fun getArchiveFilesName(fileUri: Uri, filter: ((String) -> Boolean)? = null): List<String> =
        getArchiveFilesName(resolveUriToFile(fileUri), filter)

    fun getArchiveFilesName(
        archiveFile: File,
        filter: ((String) -> Boolean)? = null
    ): List<String> {
        val safeArchive = LegadoPlatformRegistry.resolveSafeSandboxFile(archiveFile)
        checkAchieve(safeArchive.name)
        return try {
            LibArchiveUtils.getFilesName(safeArchive, filter)
        } catch (_: Exception) {
            emptyList()
        }
    }

    fun isArchive(name: String): Boolean {
        return archiveFileRegex.matches(name)
    }

    private fun checkAchieve(name: String) {
        if (!isArchive(name)) {
            throw IllegalArgumentException("Unexpected file suffix: Only 7z rar zip Accepted")
        }
    }
}
