package com.syncliko.android.files

import android.annotation.SuppressLint
import android.content.ContentResolver
import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Bundle
import android.os.Environment
import android.os.storage.StorageManager
import android.provider.MediaStore
import android.util.Log
import android.webkit.MimeTypeMap
import androidx.core.net.toUri
import com.syncliko.protocol.FileOffer
import com.syncliko.transport.FileSink
import com.syncliko.transport.FileSinks
import java.io.FileNotFoundException
import java.io.FileOutputStream
import java.io.IOException
import java.time.LocalDateTime

private val FOLDER = "${Environment.DIRECTORY_DOWNLOADS}/Syncliko/"

/** Puts received files into Download/Syncliko. Until one is complete it's "pending", and no other app gets to see it. */
class MediaStoreSinks(context: Context) : FileSinks {
    private val resolver = context.contentResolver
    private val packageName = context.packageName
    private val storage = context.getSystemService(StorageManager::class.java)
    private val downloads = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)

    /** Deletes what an earlier process left unfinished. Once, before the first file of this one: later the pending ones are ours. */
    private val leftovers by lazy {
        val extras = Bundle().apply {
            putInt(MediaStore.QUERY_ARG_MATCH_PENDING, MediaStore.MATCH_ONLY)
            putString(
                ContentResolver.QUERY_ARG_SQL_SELECTION,
                "${MediaStore.MediaColumns.OWNER_PACKAGE_NAME} = ? AND ${MediaStore.MediaColumns.RELATIVE_PATH} = ?",
            )
            putStringArray(ContentResolver.QUERY_ARG_SQL_SELECTION_ARGS, arrayOf(packageName, FOLDER))
        }
        runCatching { resolver.delete(downloads, extras) }.onFailure { Log.w(TAG, "can't delete unfinished files", it) }.getOrDefault(0)
    }

    @SuppressLint("UsableSpace") // what Android could free by clearing caches isn't free yet
    override fun freeBytes(): Long = storage.primaryStorageVolume.directory?.usableSpace ?: Long.MAX_VALUE

    override fun create(offer: FileOffer): FileSink {
        if (leftovers > 0) Log.i(TAG, "deleted $leftovers unfinished files")
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, offer.name)
            put(MediaStore.MediaColumns.MIME_TYPE, typeByName(offer.name, MimeTypeMap.getSingleton()::getMimeTypeFromExtension))
            put(MediaStore.MediaColumns.RELATIVE_PATH, FOLDER)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(downloads, values) ?: throw IOException("no place for the file")
        return try {
            MediaStoreSink(resolver, uri, offer.name)
        } catch (e: Exception) {
            resolver.delete(uri, null)
            throw e
        }
    }

    /** What a finished file is called, or null if it's gone. */
    fun nameOf(location: String): String? = resolver.nameAndSize(location.toUri()).first

    private companion object {
        const val TAG = "SynclikoFiles"
    }
}

private class MediaStoreSink(private val resolver: ContentResolver, private val uri: Uri, private val name: String) : FileSink {
    /** A copy, so that we don't go down with the media provider (see [FileIntake]). */
    private val descriptor = (resolver.openFileDescriptor(uri, "w") ?: throw FileNotFoundException()).use { it.dup() }
    private val output = FileOutputStream(descriptor.fileDescriptor)

    override fun write(data: ByteArray) = output.write(data)

    override fun commit(): String {
        descriptor.close()
        try {
            publish(ContentValues())
        } catch (_: IllegalStateException) {
            // Android tries "name (1)" to "name (31)" and then gives up.
            publish(ContentValues().apply { put(MediaStore.MediaColumns.DISPLAY_NAME, timestampedName(name, LocalDateTime.now())) })
        }
        return uri.toString()
    }

    /** The file gets its real name, and everybody can see it. */
    private fun publish(values: ContentValues) {
        values.put(MediaStore.MediaColumns.IS_PENDING, 0)
        if (resolver.update(uri, values, null) == 0) throw IOException("the file is gone")
    }

    override fun discard() {
        descriptor.close()
        resolver.delete(uri, null)
    }
}
