package dev.verdeai.core

import kotlinx.serialization.Serializable
import kotlinx.serialization.decodeFromString
import kotlinx.serialization.encodeToString
import java.io.File
import java.io.IOException
import java.io.RandomAccessFile

/**
 * One host's private partial files (core-api.md §13), one per `download_id`. Next to each lies which
 * version of the host's file its bytes belong to, so a download can go on after the process ended.
 * Never logged; the directory is app-private and excluded from backup.
 */
class DownloadFiles(private val dir: File) {
    @Serializable private data class Version(val total: Long, val validator: String? = null)
    private val writers = HashMap<String, Writer>()

    fun file(id: String) = File(dir, valid(id) + PART)
    private fun version(id: String) = File(dir, valid(id) + VERSION)
    private fun valid(id: String): String { require(id.matches(ID)) { "invalid_download_id" }; return id }

    /** What an earlier process saved, or null when it can't be continued. */
    @Synchronized fun resume(id: String): DownloadResume? {
        val saved = readVersion(id) ?: return null
        val received = file(id).length()
        if (received <= 0 || received > saved.total || saved.validator == null) return null
        return DownloadResume(received = received, total = saved.total, validator = saved.validator)
    }

    private fun readVersion(id: String): Version? =
        try { CoreJson.decodeFromString<Version>(version(id).readText()) } catch (_: Exception) { null }

    /**
     * Opens [id] for writing at [offset], cutting it there. An earlier writer loses the file first, so
     * a late attempt can never add bytes to a newer one's. Throws when the bytes before [offset] are
     * not the ones this version needs.
     */
    @Synchronized fun open(id: String, offset: Long, total: Long, validator: String?): Writer {
        writers.remove(id)?.close()
        val target = file(id)
        val next = Version(total, validator)
        if (offset > 0 && (target.length() < offset || readVersion(id) != next)) { target.delete(); throw StalePartial() }
        if (!dir.isDirectory && !dir.mkdirs()) throw IOException("download_directory")
        if (dir.usableSpace < total - offset) throw IOException("storage_full")
        val file = RandomAccessFile(target, "rw")
        try {
            // Cut before naming the new version: a crash in between leaves an empty file, never a mix.
            file.setLength(offset)
            file.seek(offset)
            if (offset == 0L) {
                val temporary = File(dir, "$id.tmp")
                temporary.writeText(CoreJson.encodeToString(next))
                if (!temporary.renameTo(version(id))) throw IOException("download_version")
            }
        } catch (error: Exception) { file.close(); throw error }
        return Writer(file).also { writers[id] = it }
    }

    @Synchronized fun delete(id: String) {
        writers.remove(id)?.close()
        file(id).delete()
        version(id).delete()
    }

    /** The partial file was changed by something else; its bytes are gone. */
    class StalePartial : IOException()

    /** Exclusive until closed; writing after that fails. */
    class Writer internal constructor(private val file: RandomAccessFile) {
        private var closed = false
        @Synchronized fun write(buffer: ByteArray, count: Int) {
            if (closed) throw IOException("download_replaced")
            file.write(buffer, 0, count)
        }
        @Synchronized fun close() { if (!closed) { closed = true; file.close() } }
    }

    internal companion object {
        const val PART = ".part"
        const val VERSION = ".version"
        val ID = Regex("[A-Za-z0-9_-]{1,64}")
    }
}
