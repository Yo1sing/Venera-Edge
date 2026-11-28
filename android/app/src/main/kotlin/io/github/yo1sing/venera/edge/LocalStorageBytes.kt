package io.github.yo1sing.venera.edge

import android.content.ContentResolver
import android.database.Cursor
import android.net.Uri
import android.provider.DocumentsContract
import android.provider.DocumentsContract.Document
import java.util.ArrayDeque
import java.io.IOException

internal fun Cursor.requireComplete() {
    if (extras.getBoolean(DocumentsContract.EXTRA_LOADING) ||
        extras.getCharSequence(DocumentsContract.EXTRA_ERROR) != null) {
        throw IOException("Document provider could not finish listing the directory")
    }
}

internal fun ContentResolver.requireLibraryDirectory(folder: Uri) {
    // Some providers return an empty children cursor for an unavailable directory.
    query(folder, arrayOf(Document.COLUMN_MIME_TYPE), null, null, null)?.use { cursor ->
        cursor.requireComplete()
        if (!cursor.moveToFirst() || cursor.getString(0) != Document.MIME_TYPE_DIR) {
            throw IOException("Directory unavailable: $folder")
        }
    } ?: throw IOException("Directory unavailable: $folder")
}

internal fun localStorageBytes(resolver: ContentResolver, directory: Uri): Long {
    val pending = ArrayDeque<Uri>()
    pending.add(directory)
    val visited = mutableSetOf(DocumentsContract.getDocumentId(directory))
    val columns = arrayOf(Document.COLUMN_DOCUMENT_ID, Document.COLUMN_MIME_TYPE, Document.COLUMN_SIZE)
    var total = 0L
    while (pending.isNotEmpty()) {
        val folder = pending.removeLast()
        resolver.requireLibraryDirectory(folder)
        val children = DocumentsContract.buildChildDocumentsUriUsingTree(folder, DocumentsContract.getDocumentId(folder))
        resolver.query(children, columns, null, null, null)?.use { cursor ->
            cursor.requireComplete()
            val idColumn = cursor.getColumnIndexOrThrow(Document.COLUMN_DOCUMENT_ID)
            val mimeColumn = cursor.getColumnIndexOrThrow(Document.COLUMN_MIME_TYPE)
            val sizeColumn = cursor.getColumnIndex(Document.COLUMN_SIZE)
            while (cursor.moveToNext()) {
                val id = cursor.getString(idColumn) ?: throw IOException("Document ID unavailable")
                if (!visited.add(id)) continue
                val uri = DocumentsContract.buildDocumentUriUsingTree(folder, id)
                val mime = cursor.getString(mimeColumn) ?: throw IOException("Document type unavailable: $uri")
                if (mime == Document.MIME_TYPE_DIR) {
                    pending.add(uri)
                    continue
                }
                val declared = if (sizeColumn >= 0 && !cursor.isNull(sizeColumn)) cursor.getLong(sizeColumn) else -1L
                val size = if (declared >= 0) declared else {
                    resolver.openAssetFileDescriptor(uri, "r")?.use { it.length } ?: -1L
                }
                if (size < 0) throw IOException("File size unavailable: $uri")
                total = Math.addExact(total, size)
            }
        } ?: throw IOException("Directory unavailable: $folder")
    }
    return total
}
