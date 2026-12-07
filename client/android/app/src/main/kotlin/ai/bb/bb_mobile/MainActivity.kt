package ai.bb.bb_mobile

import android.content.ActivityNotFoundException
import android.content.ClipboardManager
import android.content.Context
import android.content.Intent
import android.graphics.Bitmap
import android.media.MediaMetadataRetriever
import android.net.Uri
import android.provider.OpenableColumns
import android.os.Build
import android.view.WindowManager
import android.webkit.MimeTypeMap
import androidx.core.content.FileProvider
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.ByteArrayOutputStream

class ChatAttachmentProvider : FileProvider()

class MainActivity : FlutterActivity() {
    companion object {
        private var retainedEngine: FlutterEngine? = null
    }

    private var notifications: AndroidNotifications? = null

    override fun provideFlutterEngine(context: Context): FlutterEngine? =
        retainedEngine.takeIf { BbNotificationService.retained }

    override fun shouldDestroyEngineWithHost(): Boolean = !BbNotificationService.retained

    @Suppress("DEPRECATION")
    internal fun showIncomingOverLockscreen(show: Boolean) {
        if (Build.VERSION.SDK_INT >= 27) {
            setShowWhenLocked(show)
            setTurnScreenOn(show)
        } else {
            val flags = WindowManager.LayoutParams.FLAG_SHOW_WHEN_LOCKED or
                WindowManager.LayoutParams.FLAG_TURN_SCREEN_ON
            if (show) window.addFlags(flags) else window.clearFlags(flags)
        }
    }

    override fun onStop() {
        showIncomingOverLockscreen(false)
        super.onStop()
    }

    override fun onResume() {
        super.onResume()
        AndroidNotifications.handOffCall()
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        notifications?.receive(intent)
    }

    override fun cleanUpFlutterEngine(flutterEngine: FlutterEngine) {
        notifications?.detachActivity()
        notifications = null
        if (!BbNotificationService.retained) {
            retainedEngine = null
            AndroidNotifications.resetChannel()
        }
        super.cleanUpFlutterEngine(flutterEngine)
    }

    private val channelName = "bb/media_clipboard"
    private val maxClipboardBytes = 32 * 1024 * 1024

    private var mediaStorage: MediaStorage? = null
    private var updateInstaller: UpdateInstaller? = null

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        retainedEngine = flutterEngine
        notifications = AndroidNotifications(
            this, MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "bb/os_notifications"),
        ).also { it.attach() }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "bb/notification_probe")
            .setMethodCallHandler { call, result ->
                if (call.method == "canUseFullScreen") {
                    result.success(BbNotificationService.canUseFullScreen(this))
                    return@setMethodCallHandler
                }
                if (call.method == "status") {
                    result.success(BbNotificationService.status(this))
                    return@setMethodCallHandler
                }
                if (call.method != "start" && call.method != "stop") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val generation = (call.argument<Number>("authGeneration"))?.toLong()
                if (generation == null || generation <= 0) {
                    result.error("invalid_generation", null, null)
                    return@setMethodCallHandler
                }
                try {
                    val accepted = if (call.method == "start") {
                        BbNotificationService.start(this, generation)
                    } else {
                        BbNotificationService.stop(this, generation)
                    }
                    result.success(accepted)
                } catch (error: RuntimeException) {
                    result.error("foreground_service_unavailable", error.javaClass.simpleName, null)
                }
            }
        // DEA-479 self-update: only the install hand-off lives on the Android
        // side; version selection, download and checksum live in the Dart
        // update contract. The channel is recreated with the engine, so a
        // hot-restart cannot leave a stale handler behind.
        updateInstaller = UpdateInstaller(
            this,
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, UpdateInstaller.CHANNEL),
        ).also { it.attach() }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "bb/chat_attachment")
            .setMethodCallHandler { call, result ->
                if (call.method != "openAttachment") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val file = call.argument<String>("path")?.let { File(it) }
                if (file == null || !file.isFile) {
                    result.error("file_missing", null, null)
                    return@setMethodCallHandler
                }
                try {
                    openAttachment(file, call.argument<String>("mimeType"))
                    result.success(null)
                } catch (_: ActivityNotFoundException) {
                    result.error("no_attachment_handler", null, null)
                } catch (_: Exception) {
                    result.error("open_failed", null, null)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, channelName)
            .setMethodCallHandler { call, result ->
                if (call.method != "readClipboardMedia") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                try {
                    result.success(readClipboardMedia())
                } catch (error: Exception) {
                    result.error("clipboard_error", error.message, null)
                }
            }
        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, "bb/video_cover")
            .setMethodCallHandler { call, result ->
                if (call.method != "extractVideoCover") {
                    result.notImplemented()
                    return@setMethodCallHandler
                }
                val path = call.argument<String>("path")
                if (path.isNullOrBlank()) {
                    result.error("video_cover_error", "missing path", null)
                    return@setMethodCallHandler
                }
                try {
                    result.success(extractVideoCover(path))
                } catch (error: Exception) {
                    result.error("video_cover_error", error.message ?: "cover failed", null)
                }
            }
        mediaStorage = MediaStorage(
            this,
            MethodChannel(flutterEngine.dartExecutor.binaryMessenger, MediaStorage.CHANNEL),
        ).also { it.attach() }
    }

    private fun openAttachment(file: File, declaredMime: String?) {
        val uri = FileProvider.getUriForFile(this, "$packageName.chat_attachments", file)
        val genericMime = "application/octet-stream"
        val declared = declaredMime?.substringBefore(';')?.trim()?.lowercase()
        // The server stores types outside its allowlist as octet-stream.
        val extension = file.extension.lowercase()
        val mime = if (declared.isNullOrEmpty() || declared == genericMime) {
            when (extension) {
                "md", "markdown" -> "text/markdown"
                else -> MimeTypeMap.getSingleton().getMimeTypeFromExtension(extension) ?: genericMime
            }
        } else {
            declared
        }
        val view = Intent(Intent.ACTION_VIEW).apply {
            setDataAndType(uri, mime)
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
        if (view.resolveActivity(packageManager) == null) {
            throw ActivityNotFoundException()
        }
        val chooser = Intent.createChooser(view, null).apply {
            putExtra(Intent.EXTRA_AUTO_LAUNCH_SINGLE_CHOICE, false)
        }
        startActivity(chooser)
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        super.onActivityResult(requestCode, resultCode, data)
        updateInstaller?.onActivityResult(requestCode, resultCode)
        mediaStorage?.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
        mediaStorage?.onRequestPermissionsResult(requestCode, grantResults)
    }

    /** Project-owned frame extraction, so no third-party Gradle plugin is needed. */
    private fun extractVideoCover(path: String): ByteArray? {
        val retriever = MediaMetadataRetriever()
        try {
            retriever.setDataSource(path)
            val frame = retriever.getFrameAtTime(
                0,
                MediaMetadataRetriever.OPTION_CLOSEST_SYNC,
            ) ?: return null
            val maxWidth = 720
            val scaled = if (frame.width > maxWidth) {
                Bitmap.createScaledBitmap(
                    frame,
                    maxWidth,
                    (frame.height * maxWidth) / frame.width,
                    true,
                )
            } else {
                frame
            }
            val output = ByteArrayOutputStream()
            scaled.compress(Bitmap.CompressFormat.PNG, 100, output)
            if (scaled !== frame) {
                scaled.recycle()
            }
            frame.recycle()
            return output.toByteArray()
        } finally {
            retriever.release()
        }
    }

    private fun readClipboardMedia(): Map<String, Any>? {
        val manager = getSystemService(Context.CLIPBOARD_SERVICE) as ClipboardManager
        val clip = manager.primaryClip ?: return null
        for (index in 0 until clip.itemCount) {
            val item = clip.getItemAt(index)
            val text = item.text?.toString()?.trim()
            var uri: Uri? = item.uri
            if (uri == null && !text.isNullOrEmpty()) {
                uri = runCatching { Uri.parse(text) }.getOrNull()
            }
            if (uri == null) {
                continue
            }
            val scheme = uri.scheme ?: continue
            if (scheme != "content" && scheme != "file") {
                continue
            }
            val mime = contentResolver.getType(uri) ?: guessMime(uri) ?: continue
            if (!mime.startsWith("image/") && !mime.startsWith("video/")) {
                continue
            }
            val bytes = contentResolver.openInputStream(uri)?.use { input ->
                val output = ByteArrayOutputStream()
                val buffer = ByteArray(64 * 1024)
                var total = 0
                while (true) {
                    val read = input.read(buffer)
                    if (read <= 0) {
                        break
                    }
                    total += read
                    if (total > maxClipboardBytes) {
                        throw IllegalStateException("clipboard media exceeds 32 MiB")
                    }
                    output.write(buffer, 0, read)
                }
                output.toByteArray()
            }
            if (bytes == null || bytes.isEmpty()) {
                continue
            }
            val filename = queryName(uri)
                ?: "clipboard-${System.currentTimeMillis()}.${extensionForMime(mime)}"
            return mapOf(
                "data" to bytes,
                "mime_type" to mime,
                "filename" to filename,
            )
        }
        return null
    }

    private fun queryName(uri: Uri): String? {
        if (uri.scheme == "file") {
            return uri.lastPathSegment
        }
        return contentResolver.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val column = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                if (column >= 0) cursor.getString(column) else null
            } else {
                null
            }
        }
    }

    private fun guessMime(uri: Uri): String? {
        return when (uri.lastPathSegment?.substringAfterLast('.', "")?.lowercase()) {
            "png" -> "image/png"
            "jpg", "jpeg" -> "image/jpeg"
            "webp" -> "image/webp"
            "mp4" -> "video/mp4"
            "webm" -> "video/webm"
            else -> null
        }
    }

    private fun extensionForMime(mime: String): String {
        return when (mime) {
            "image/png" -> "png"
            "image/jpeg" -> "jpg"
            "image/webp" -> "webp"
            "video/mp4" -> "mp4"
            "video/webm" -> "webm"
            else -> "bin"
        }
    }
}
