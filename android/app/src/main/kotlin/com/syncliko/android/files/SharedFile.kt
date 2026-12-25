package com.syncliko.android.files

import android.annotation.SuppressLint
import android.content.ContentProviderClient
import android.content.ContentResolver
import android.content.Context
import android.content.res.AssetFileDescriptor
import android.net.Uri
import android.os.CancellationSignal
import android.os.ParcelFileDescriptor
import android.provider.OpenableColumns
import android.system.ErrnoException
import android.system.Os
import android.system.OsConstants
import android.util.Log
import android.webkit.MimeTypeMap
import com.syncliko.transport.FileSource
import com.syncliko.transport.FileTransfers
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.launch
import java.io.Closeable
import java.io.File
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.IOException
import java.util.UUID

/** An open file from another app. */
class SharedFile(
    private val descriptor: ParcelFileDescriptor,
    override val name: String,
    override val mime: String,
    /** Keeps the app running while it may have to answer reads. Null for a copy of our own. */
    private val provider: ContentProviderClient? = null,
) : FileSource {
    override val id = UUID.randomUUID().toString()
    override val size: Long = version().size

    override fun read(position: Long, buffer: ByteArray, offset: Int, length: Int): Int {
        val n = Os.pread(descriptor.fileDescriptor, buffer, offset, length, position)
        return if (n == 0 && length > 0) -1 else n
    }

    override fun version(): FileSource.Version {
        val stat = Os.fstat(descriptor.fileDescriptor)
        return FileSource.Version(stat.st_size, stat.st_mtim.tv_sec * 1_000_000_000 + stat.st_mtim.tv_nsec)
    }

    override fun close() {
        descriptor.close()
        provider?.close()
    }
}

/**
 * Files on their way from another app into the queue of a device. The right to read them ends with the activity that got them, so
 * all have to be open before it goes. [close] gives up on those nobody has taken.
 */
class FileIntake(private val context: Context, private val uris: List<Uri>) : Closeable {
    /** One for each: a signal reaches only the app that was asked with it last. */
    private val cancelled = List(uris.size) { CancellationSignal() }
    /**
     * Enough to not wait for a slow one, without storming the other app. Not shared with other intakes: an app that never answers
     * keeps its threads, and must not hold up the files of another one.
     */
    private val opening = Dispatchers.IO.limitedParallelism(6)
    private var opened = arrayOfNulls<SharedFile>(uris.size)
    private var isClosed = false

    /** How many couldn't be opened, and whether that was because the phone is full. */
    @Volatile var failures = 0
        private set
    @Volatile var noSpace = false
        private set

    /** Returns when it's clear about every file. That can take long: some apps download theirs first. */
    suspend fun open() = coroutineScope {
        uris.forEachIndexed { index, uri ->
            launch(opening) {
                try {
                    keep(index, open(uri, cancelled[index]))
                } catch (e: Exception) {
                    // Whatever the other app throws at us.
                    Log.w(TAG, "can't open a shared file: $e")
                    failed(e is NoSpaceException)
                }
            }
        }
    }

    /** The open files, in the order they were shared. They belong to the caller now. */
    @Synchronized
    fun take(): List<SharedFile> = opened.filterNotNull().also { opened = arrayOfNulls(uris.size) }

    @Synchronized
    override fun close() {
        isClosed = true
        cancelled.forEach { it.cancel() }
        take().forEach { it.close() }
    }

    @Synchronized
    private fun keep(index: Int, file: SharedFile) {
        if (isClosed) file.close() else opened[index] = file
    }

    @Synchronized
    private fun failed(forSpace: Boolean) {
        failures++
        if (forSpace) noSpace = true
    }

    private fun open(uri: Uri, cancelled: CancellationSignal): SharedFile {
        val resolver = context.contentResolver
        val (displayName, size) = resolver.nameAndSize(uri)
        val type = resolver.getType(uri)
        val mime = type ?: UNKNOWN_TYPE
        val name = sharedFileName(displayName, uri.lastPathSegment, type, MimeTypeMap.getSingleton()::getExtensionFromMimeType)
        val source = resolver.openAssetFileDescriptor(uri, "r", cancelled) ?: throw FileNotFoundException()
        source.use {
            if (!source.isWholeFile()) return SharedFile(spool(source, size, cancelled), name, mime)
            // The resolver's descriptor ties us to the other app: if that one dies, Android kills this one too. A copy is free of that.
            // But some apps answer every read themselves, and Android soon freezes one that nobody uses. An unstable client keeps it
            // running, and doesn't take us down either.
            return SharedFile(source.parcelFileDescriptor.dup(), name, mime, resolver.acquireUnstableContentProviderClient(uri))
        }
    }

    /** As opposed to a stream that can be read only once, or a part of something bigger. */
    private fun AssetFileDescriptor.isWholeFile(): Boolean {
        val size = parcelFileDescriptor.statSize
        if (size < 0 || startOffset != 0L || (declaredLength != AssetFileDescriptor.UNKNOWN_LENGTH && declaredLength != size)) return false
        return try {
            Os.lseek(fileDescriptor, 0, OsConstants.SEEK_CUR)
            true
        } catch (_: ErrnoException) {
            false
        }
    }

    /**
     * Copies a stream into a file of our own: a transfer may have to go back in it, long after the other app is gone. The file has
     * no name, so it disappears with its descriptor, whatever happens to us.
     */
    private fun spool(source: AssetFileDescriptor, size: Long?, cancelled: CancellationSignal): ParcelFileDescriptor {
        val dir = context.cacheDir
        @SuppressLint("UsableSpace") // what Android could free by clearing caches isn't free yet
        fun checkSpace(needed: Long) {
            if (dir.usableSpace - needed < FileTransfers.SPARE_BYTES) throw NoSpaceException()
        }
        checkSpace(size ?: 0)
        val file = File.createTempFile("shared", null, dir)
        val copy = try {
            ParcelFileDescriptor.open(file, ParcelFileDescriptor.MODE_READ_WRITE)
        } finally {
            file.delete()
        }
        try {
            val output = FileOutputStream(copy.fileDescriptor)
            var copied = 0L
            source.createInputStream().use { input ->
                val buffer = ByteArray(256 * 1024)
                while (true) {
                    cancelled.throwIfCanceled()
                    val n = input.read(buffer)
                    if (n < 0) break
                    output.write(buffer, 0, n)
                    copied += n
                    checkSpace(0)
                }
                // The end of a stream may also mean that the other app gave up. Some can say so; of the rest the size tells.
                val pipe = source.parcelFileDescriptor
                if (pipe.canDetectErrors()) pipe.checkError() else if (copied < (size ?: 0)) throw IOException("ends after $copied of $size bytes")
            }
            return copy
        } catch (e: Exception) {
            copy.close()
            throw e
        }
    }

    private class NoSpaceException : IOException("no space left")

    private companion object {
        const val TAG = "SynclikoFiles"
    }
}

/** What another app tells about a shared stream. Both may be missing. */
fun ContentResolver.nameAndSize(uri: Uri): Pair<String?, Long?> = runCatching {
    query(uri, arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE), null, null, null)?.use { cursor ->
        if (!cursor.moveToFirst()) return@use null
        val name = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME).takeIf { it >= 0 }?.let(cursor::getString)
        val size = cursor.getColumnIndex(OpenableColumns.SIZE).takeIf { it >= 0 && !cursor.isNull(it) }?.let(cursor::getLong)
        name to size?.takeIf { it > 0 } // 0 and -1 are how some say "no idea"
    }
}.getOrNull() ?: (null to null)
