package ai.bb.bb_mobile

import android.Manifest
import android.app.Activity
import android.content.ActivityNotFoundException
import android.content.ContentValues
import android.content.Intent
import android.content.pm.PackageManager
import android.database.sqlite.SQLiteFullException
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.DocumentsContract
import android.provider.MediaStore
import android.provider.OpenableColumns
import android.system.ErrnoException
import android.system.OsConstants
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileNotFoundException
import java.io.IOException
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.concurrent.Executors

internal class MediaStorage(
    private val activity: Activity,
    private val channel: MethodChannel,
) {
    companion object {
        const val CHANNEL = "bb/media_gallery"
        private const val STORAGE_PERMISSION_REQUEST = 4711
        private const val CREATE_DOCUMENT_REQUEST = 5501
        private const val FILE_AUTHORITY_SUFFIX = ".attachments"
        private val writes = Executors.newSingleThreadExecutor()
        private val storageFullMessage = Regex("\\b(?:ENOSPC|EDQUOT) \\(")
        private val permissionMessage = Regex("\\b(?:EACCES|EPERM) \\(")
    }

    private enum class Destination(val directory: String) {
        IMAGE(Environment.DIRECTORY_PICTURES),
        VIDEO(Environment.DIRECTORY_MOVIES),
        DOWNLOAD(Environment.DIRECTORY_DOWNLOADS),
    }

    private data class Save(
        val source: File,
        val filename: String,
        val mimeType: String,
        val result: MethodChannel.Result,
    )

    private data class Saved(val location: String, val uri: Uri)

    private var pendingPermission: ((Boolean) -> Unit)? = null
    private var pendingSaveAs: Save? = null
    private val resolver get() = activity.contentResolver

    fun attach() {
        channel.setMethodCallHandler { call, result ->
            when (call.method) {
                "saveToGallery", "downloadAttachment", "saveAttachmentAs" -> {
                    val path = call.argument<String>("path")
                    val filename = call.argument<String>("filename")
                    if (path.isNullOrBlank() || filename.isNullOrBlank()) {
                        result.error("save_failed", null, null)
                        return@setMethodCallHandler
                    }
                    val source = File(path)
                    if (!source.isFile) {
                        result.error("file_missing", null, null)
                        return@setMethodCallHandler
                    }
                    val mimeType = call.argument<String>("mime_type")
                        ?.takeIf { it.isNotBlank() } ?: "application/octet-stream"
                    val save = Save(source, filename, mimeType, result)
                    when (call.method) {
                        "saveAttachmentAs" -> chooseLocation(save)
                        "saveToGallery" -> {
                            val destination = if (call.argument<Boolean>("is_video") == true) {
                                Destination.VIDEO
                            } else {
                                Destination.IMAGE
                            }
                            savePublic(save, destination, galleryReply = true)
                        }
                        else -> {
                            val destination = when (call.argument<String>("kind")) {
                                "image" -> Destination.IMAGE
                                "video" -> Destination.VIDEO
                                else -> Destination.DOWNLOAD
                            }
                            savePublic(save, destination, galleryReply = false)
                        }
                    }
                }
                "openAttachment" -> openAttachment(
                    call.argument<String>("uri"),
                    call.argument<String>("mime_type"),
                    result,
                )
                "saveToPhotos" -> result.error("unsupported", null, null)
                else -> result.notImplemented()
            }
        }
    }

    private fun chooseLocation(save: Save) {
        if (pendingSaveAs != null) {
            save.result.error("busy", null, null)
            return
        }
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = save.mimeType
            putExtra(Intent.EXTRA_TITLE, filename(save))
        }
        pendingSaveAs = save
        try {
            activity.startActivityForResult(intent, CREATE_DOCUMENT_REQUEST)
        } catch (error: Exception) {
            pendingSaveAs = null
            if (error is ActivityNotFoundException) {
                save.result.error("picker_unavailable", null, null)
            } else {
                reportWriteError(error, save.result)
            }
        }
    }

    fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode != CREATE_DOCUMENT_REQUEST) return
        val save = pendingSaveAs ?: return
        pendingSaveAs = null
        val uri = data?.data
        if (resultCode == Activity.RESULT_CANCELED) {
            save.result.success(null)
        } else if (resultCode != Activity.RESULT_OK || uri?.scheme != "content") {
            save.result.error("path_not_writable", null, null)
        } else {
            write(save.result) {
                try {
                    copyToUri(save.source, uri)
                } catch (error: Exception) {
                    // The picker created this new document. Remove the empty or partial copy.
                    runCatching { DocumentsContract.deleteDocument(resolver, uri) }
                    throw error
                }
                mapOf("location" to (runCatching { displayName(uri) }.getOrNull() ?: save.filename))
            }
        }
    }

    private fun savePublic(save: Save, destination: Destination, galleryReply: Boolean) {
        if (Build.VERSION.SDK_INT <= Build.VERSION_CODES.P &&
            activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) !=
                PackageManager.PERMISSION_GRANTED
        ) {
            if (pendingPermission != null) {
                save.result.error("busy", null, null)
                return
            }
            pendingPermission = { granted ->
                if (granted) publishPublic(save, destination, galleryReply)
                else save.result.error("permission_denied", null, null)
            }
            try {
                activity.requestPermissions(
                    arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE),
                    STORAGE_PERMISSION_REQUEST,
                )
            } catch (error: Exception) {
                pendingPermission = null
                reportWriteError(error, save.result)
            }
            return
        }
        publishPublic(save, destination, galleryReply)
    }

    private fun publishPublic(save: Save, destination: Destination, galleryReply: Boolean) {
        write(save.result) {
            val name = if (destination == Destination.DOWNLOAD) {
                filename(save)
            } else {
                val stamp = SimpleDateFormat("yyyyMMdd_HHmmss", Locale.US).format(Date())
                "bb_${stamp}_${filename(save, maxStem = 80)}"
            }
            val saved = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
                publishScoped(save, destination, name)
            } else {
                publishLegacy(save, destination, name)
            }
            if (galleryReply) saved.location
            else mapOf("location" to saved.location, "uri" to saved.uri.toString())
        }
    }

    fun onRequestPermissionsResult(requestCode: Int, grants: IntArray) {
        if (requestCode != STORAGE_PERMISSION_REQUEST) return
        val callback = pendingPermission
        pendingPermission = null
        callback?.invoke(grants.firstOrNull() == PackageManager.PERMISSION_GRANTED)
    }

    @android.annotation.TargetApi(Build.VERSION_CODES.Q)
    private fun publishScoped(save: Save, destination: Destination, name: String): Saved {
        val volume = MediaStore.VOLUME_EXTERNAL_PRIMARY
        val collection = when (destination) {
            Destination.IMAGE -> MediaStore.Images.Media.getContentUri(volume)
            Destination.VIDEO -> MediaStore.Video.Media.getContentUri(volume)
            Destination.DOWNLOAD -> MediaStore.Downloads.getContentUri(volume)
        }
        val directory = "${destination.directory}/BB/"
        val metadata = ContentValues().apply {
            put(MediaStore.MediaColumns.DISPLAY_NAME, name)
            put(MediaStore.MediaColumns.MIME_TYPE, save.mimeType)
            put(MediaStore.MediaColumns.RELATIVE_PATH, directory)
            put(MediaStore.MediaColumns.IS_PENDING, 1)
        }
        val uri = resolver.insert(collection, metadata) ?: throw IOException("insert failed")
        try {
            copyToUri(save.source, uri)
            val published = ContentValues().apply { put(MediaStore.MediaColumns.IS_PENDING, 0) }
            if (resolver.update(uri, published, null, null) != 1) {
                throw IOException("publish failed")
            }
            val actualName = displayName(uri) ?: throw IOException("missing display name")
            return Saved(directory + actualName, uri)
        } catch (error: Exception) {
            runCatching { resolver.delete(uri, null, null) }
            throw error
        }
    }

    @Suppress("DEPRECATION")
    private fun publishLegacy(save: Save, destination: Destination, name: String): Saved {
        val publicDir = Environment.getExternalStoragePublicDirectory(destination.directory)
        val directory = File(publicDir, "BB")
        if (!directory.isDirectory && !directory.mkdirs()) {
            throw IOException("cannot create public directory")
        }
        var target = File(directory, name)
        var suffix = 1
        while (!target.createNewFile()) {
            target = File(directory, addSuffix(name, suffix++))
        }
        try {
            openSource(save.source).use { input ->
                target.outputStream().use { output -> input.copyTo(output) }
            }
            val uri = if (destination == Destination.DOWNLOAD) {
                FileProvider.getUriForFile(activity, activity.packageName + FILE_AUTHORITY_SUFFIX, target)
            } else {
                val collection = if (destination == Destination.VIDEO) {
                    MediaStore.Video.Media.EXTERNAL_CONTENT_URI
                } else {
                    MediaStore.Images.Media.EXTERNAL_CONTENT_URI
                }
                val metadata = ContentValues().apply {
                    put(MediaStore.MediaColumns.DATA, target.absolutePath)
                    put(MediaStore.MediaColumns.DISPLAY_NAME, target.name)
                    put(MediaStore.MediaColumns.MIME_TYPE, save.mimeType)
                    put(MediaStore.MediaColumns.SIZE, target.length())
                }
                resolver.insert(collection, metadata) ?: throw IOException("insert failed")
            }
            return Saved("${destination.directory}/BB/${target.name}", uri)
        } catch (error: Exception) {
            runCatching { target.delete() }
            throw error
        }
    }

    private fun copyToUri(source: File, uri: Uri) {
        openSource(source).use { input ->
            val output = resolver.openOutputStream(uri, "wt")
                ?: throw IOException("cannot open destination")
            output.use { input.copyTo(it) }
        }
    }

    private class MissingSource(error: FileNotFoundException) : IOException(error)

    private fun openSource(file: File) = try {
        file.inputStream()
    } catch (error: FileNotFoundException) {
        if (file.isFile) throw error
        throw MissingSource(error)
    }

    private fun displayName(uri: Uri): String? = resolver.query(
        uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null,
    )?.use { cursor ->
        if (cursor.moveToFirst()) cursor.getString(0) else null
    }

    private fun write(result: MethodChannel.Result, operation: () -> Any) {
        writes.execute {
            try {
                result.success(operation())
            } catch (error: Exception) {
                reportWriteError(error, result)
            }
        }
    }

    private fun reportWriteError(error: Exception, result: MethodChannel.Result) {
        val causes = generateSequence<Throwable>(error) { it.cause }.toList()
        val code = when {
            error is MissingSource -> "file_missing"
            causes.any {
                it is SQLiteFullException ||
                    (it is ErrnoException && (it.errno == OsConstants.ENOSPC || it.errno == OsConstants.EDQUOT)) ||
                    it.message?.contains(storageFullMessage) == true
            } -> "storage_full"
            causes.any {
                it is SecurityException ||
                    (it is ErrnoException && (it.errno == OsConstants.EACCES || it.errno == OsConstants.EPERM)) ||
                    it.message?.contains(permissionMessage) == true
            } -> "permission_denied"
            else -> "path_not_writable"
        }
        result.error(code, null, null)
    }

    private fun openAttachment(uriString: String?, mimeType: String?, result: MethodChannel.Result) {
        val uri = uriString?.let(Uri::parse)
        if (uri?.scheme != "content") {
            result.error("open_failed", null, null)
            return
        }
        val intent = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mimeType ?: "application/octet-stream")
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        try {
            activity.startActivity(intent)
            result.success(null)
        } catch (_: ActivityNotFoundException) {
            result.error("no_viewer", null, null)
        } catch (_: Exception) {
            result.error("open_failed", null, null)
        }
    }

    private fun filename(save: Save, maxStem: Int = Int.MAX_VALUE): String {
        val cleaned = save.filename
            .replace(Regex("[\\\\/:*?\"<>|\\u0000-\\u001F]"), "_")
            .trim()
            .trimStart('.')
            .ifEmpty { "attachment" }
        val dot = cleaned.lastIndexOf('.')
        if (dot in 1 until cleaned.lastIndex) {
            return cleaned.substring(0, dot).take(maxStem) + cleaned.substring(dot)
        }
        val extension = MimeTypeMap.getSingleton().getExtensionFromMimeType(save.mimeType) ?: "bin"
        return "${cleaned.trimEnd('.').take(maxStem)}.$extension"
    }

    private fun addSuffix(name: String, suffix: Int): String {
        val dot = name.lastIndexOf('.')
        return "${name.substring(0, dot)} ($suffix)${name.substring(dot)}"
    }
}

class AttachmentFileProvider : FileProvider()
