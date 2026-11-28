package com.jayanth.droidbridge.network

import android.content.ContentValues
import android.content.Context
import android.net.Uri
import android.os.Environment
import android.provider.MediaStore
import android.webkit.MimeTypeMap
import java.io.OutputStream

/**
 * Reassembles FILE frames from the Mac into the phone's Downloads folder.
 * Uses MediaStore, so no storage permission is required on Android 10+ and the
 * file is published only after the last chunk arrives.
 */
class FileReceiver(private val context: Context) {

    private class Session(
        val uri: Uri,
        val stream: OutputStream,
        var written: Long,
    )

    private val sessions = HashMap<String, Session>()

    /** Returns the file name when this chunk completed the transfer. */
    @Synchronized
    fun append(meta: FileChunkMeta, chunk: ByteArray): String? {
        val session = sessions[meta.id] ?: open(meta) ?: return null
        return try {
            session.stream.write(chunk)
            session.written += chunk.size
            if (session.written >= meta.size) {
                publish(session, meta)
                meta.name
            } else {
                null
            }
        } catch (error: Exception) {
            android.util.Log.w("DroidBridge", "Could not write ${meta.name}", error)
            abort(meta.id)
            null
        }
    }

    private fun publish(session: Session, meta: FileChunkMeta) {
        runCatching { session.stream.flush() }
        runCatching { session.stream.close() }
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.IS_PENDING, 0)
        }
        runCatching { context.contentResolver.update(session.uri, values, null, null) }
        sessions.remove(meta.id)
    }

    private fun abort(id: String) {
        val session = sessions.remove(id) ?: return
        runCatching { session.stream.close() }
        runCatching { context.contentResolver.delete(session.uri, null, null) }
    }

    private fun open(meta: FileChunkMeta): Session? = runCatching {
        val values = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, meta.name)
            put(MediaStore.MediaColumns.MIME_TYPE, mimeType(meta.name))
            put(MediaStore.MediaColumns.RELATIVE_PATH, Environment.DIRECTORY_DOWNLOADS)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val uri = context.contentResolver.insert(collection, values)
            ?: error("Could not create a Downloads entry")
        val stream = context.contentResolver.openOutputStream(uri)
            ?: error("Could not open the Downloads file")
        Session(uri, stream, 0).also { sessions[meta.id] = it }
    }.getOrNull()

    private fun mimeType(name: String): String {
        val extension = name.substringAfterLast('.', "").lowercase()
        return MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension)
            ?: "application/octet-stream"
    }
}
