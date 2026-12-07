package com.osmium.osmium_mobile

import android.content.ContentValues
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.os.ParcelFileDescriptor
import android.provider.MediaStore
import android.provider.OpenableColumns
import io.flutter.plugin.common.EventChannel
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.nio.ByteBuffer
import java.security.MessageDigest
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.atomic.AtomicInteger

/**
 * Provides 64KB chunked content:// streaming, MediaStore Downloads export to
 * `/sdcard/Download/Osmium/`, and Android Share-to-PC (ACTION_SEND / ACTION_SEND_MULTIPLE)
 * intent bridging without loading full files into RAM.
 */
class OsmiumStorageBridge(private val context: Context) :
    MethodChannel.MethodCallHandler,
    EventChannel.StreamHandler {

    private data class OpenHandle(
        val pfd: ParcelFileDescriptor,
        val inputStream: FileInputStream,
        val stagedFile: File?,
        val size: Long,
        val name: String,
        val mtimeMs: Long,
    )

    private val nextHandleId = AtomicInteger(1)
    private val handles = ConcurrentHashMap<Int, OpenHandle>()
    private val pendingSharedUris = mutableListOf<String>()
    private var sharedEventSink: EventChannel.EventSink? = null

    fun handleIncomingShareIntent(intent: Intent?): Boolean {
        if (intent == null) return false
        val uris = mutableListOf<Uri>()
        when (intent.action) {
            Intent.ACTION_SEND -> {
                @Suppress("DEPRECATION")
                val u = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableExtra(Intent.EXTRA_STREAM)
                }
                if (u != null) uris.add(u)
            }
            Intent.ACTION_SEND_MULTIPLE -> {
                @Suppress("DEPRECATION")
                val list = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM, Uri::class.java)
                } else {
                    intent.getParcelableArrayListExtra(Intent.EXTRA_STREAM)
                }
                if (list != null) uris.addAll(list)
            }
            else -> return false
        }
        if (uris.isEmpty()) return false
        val uriStrings = uris.map { it.toString() }
        synchronized(pendingSharedUris) {
            val sink = sharedEventSink
            if (sink != null) {
                sink.success(uriStrings)
            } else {
                pendingSharedUris.addAll(uriStrings)
            }
        }
        return true
    }

    override fun onListen(arguments: Any?, events: EventChannel.EventSink?) {
        synchronized(pendingSharedUris) {
            sharedEventSink = events
            if (events != null && pendingSharedUris.isNotEmpty()) {
                val copy = pendingSharedUris.toList()
                pendingSharedUris.clear()
                events.success(copy)
            }
        }
    }

    override fun onCancel(arguments: Any?) {
        synchronized(pendingSharedUris) {
            sharedEventSink = null
        }
    }

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "consumePendingSharedUris" -> {
                val copy = synchronized(pendingSharedUris) {
                    val out = pendingSharedUris.toList()
                    pendingSharedUris.clear()
                    out
                }
                result.success(copy)
            }
            "openContentUri" -> {
                val uriStr = call.argument<String>("uri")
                if (uriStr.isNullOrBlank()) {
                    result.error("BAD_ARG", "Missing uri", null)
                    return
                }
                try {
                    val opened = openContentUri(Uri.parse(uriStr))
                    result.success(opened)
                } catch (e: Exception) {
                    result.error("OPEN_FAILED", e.message, null)
                }
            }
            "readContentChunk" -> {
                val handleId = call.argument<Int>("handleId") ?: -1
                val offset = call.argument<Number>("offset")?.toLong() ?: 0L
                val length = (call.argument<Int>("length") ?: 65536).coerceIn(1, 256 * 1024)
                try {
                    val bytes = readChunk(handleId, offset, length)
                    result.success(bytes)
                } catch (e: Exception) {
                    result.error("READ_FAILED", e.message, null)
                }
            }
            "closeContentHandle" -> {
                val handleId = call.argument<Int>("handleId") ?: -1
                closeHandle(handleId)
                result.success(null)
            }
            "saveToPublicDownloads" -> {
                val src = call.argument<String>("sourceFilePath")
                val name = call.argument<String>("fileName")
                if (src.isNullOrBlank() || name.isNullOrBlank()) {
                    result.error("BAD_ARG", "Missing sourceFilePath or fileName", null)
                    return
                }
                try {
                    val saved = saveToPublicDownloads(File(src), name)
                    result.success(saved)
                } catch (e: Exception) {
                    result.error("SAVE_FAILED", e.message, null)
                }
            }
            else -> result.notImplemented()
        }
    }

    private fun openContentUri(uri: Uri): Map<String, Any> {
        var displayName = "file.bin"
        var reportedSize = -1L
        context.contentResolver.query(
            uri,
            arrayOf(OpenableColumns.DISPLAY_NAME, OpenableColumns.SIZE),
            null,
            null,
            null,
        )?.use { cursor ->
            if (cursor.moveToFirst()) {
                val nameIdx = cursor.getColumnIndex(OpenableColumns.DISPLAY_NAME)
                val sizeIdx = cursor.getColumnIndex(OpenableColumns.SIZE)
                if (nameIdx >= 0) {
                    cursor.getString(nameIdx)?.takeIf { it.isNotBlank() }?.let { displayName = it }
                }
                if (sizeIdx >= 0 && !cursor.isNull(sizeIdx)) {
                    reportedSize = cursor.getLong(sizeIdx)
                }
            }
        }

        val pfd = context.contentResolver.openFileDescriptor(uri, "r")
            ?: throw IllegalStateException("ContentResolver returned null FD")

        // Verify seekability; non-seekable pipes (e.g. cloud docs / ACTION_SEND streams)
        // are streamed once into `.osmium-stage-<fp>.tmp` in cacheDir.
        val statSize = pfd.statSize
        var finalPfd = pfd
        var stagedFile: File? = null
        var finalSize = if (statSize >= 0) statSize else reportedSize

        val seekable = try {
            val fis = FileInputStream(pfd.fileDescriptor)
            val pos = fis.channel.position()
            fis.channel.position(pos)
            true
        } catch (_: Exception) {
            false
        }

        if (!seekable || finalSize < 0) {
            val fp = sha256Hex("${uri}|${System.nanoTime()}").take(16)
            val tmp = File(context.cacheDir, ".osmium-stage-$fp.tmp")
            FileInputStream(pfd.fileDescriptor).use { input ->
                FileOutputStream(tmp).use { output ->
                    val buf = ByteArray(64 * 1024)
                    var copied = 0L
                    while (true) {
                        val n = input.read(buf)
                        if (n <= 0) break
                        output.write(buf, 0, n)
                        copied += n
                    }
                    finalSize = copied
                }
            }
            pfd.close()
            finalPfd = ParcelFileDescriptor.open(tmp, ParcelFileDescriptor.MODE_READ_ONLY)
            stagedFile = tmp
        }

        val fis = FileInputStream(finalPfd.fileDescriptor)
        val id = nextHandleId.getAndIncrement()
        val mtimeMs = stagedFile?.lastModified() ?: System.currentTimeMillis()
        handles[id] = OpenHandle(finalPfd, fis, stagedFile, finalSize, displayName, mtimeMs)
        return mapOf(
            "handleId" to id,
            "name" to displayName,
            "size" to finalSize,
            "mtimeMs" to mtimeMs,
        )
    }

    private fun readChunk(handleId: Int, offset: Long, length: Int): ByteArray {
        val h = handles[handleId] ?: throw IllegalStateException("Handle not open")
        val remaining = (h.size - offset).coerceAtLeast(0L)
        val toRead = minOf(length.toLong(), remaining).toInt()
        if (toRead <= 0) return ByteArray(0)
        val buf = ByteBuffer.allocate(toRead)
        var pos = offset
        while (buf.hasRemaining()) {
            val n = h.inputStream.channel.read(buf, pos)
            if (n <= 0) break
            pos += n
        }
        val actual = buf.position()
        return if (actual == toRead) buf.array() else buf.array().copyOf(actual)
    }

    private fun closeHandle(handleId: Int) {
        val h = handles.remove(handleId) ?: return
        try { h.inputStream.close() } catch (_: Exception) {}
        try { h.pfd.close() } catch (_: Exception) {}
        try { h.stagedFile?.delete() } catch (_: Exception) {}
    }

    fun closeAll() {
        for (id in handles.keys.toList()) {
            closeHandle(id)
        }
    }

    private fun saveToPublicDownloads(sourceFile: File, fileName: String): String {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            val values = ContentValues().apply {
                put(MediaStore.Downloads.DISPLAY_NAME, fileName)
                put(MediaStore.Downloads.RELATIVE_PATH, "${Environment.DIRECTORY_DOWNLOADS}/Osmium Plus")
                put(MediaStore.Downloads.IS_PENDING, 1)
            }
            val resolver = context.contentResolver
            val uri = resolver.insert(MediaStore.Downloads.EXTERNAL_CONTENT_URI, values)
                ?: throw IllegalStateException("MediaStore insert failed")
            try {
                resolver.openOutputStream(uri)?.use { out ->
                    FileInputStream(sourceFile).use { input ->
                        val buf = ByteArray(64 * 1024)
                        while (true) {
                            val n = input.read(buf)
                            if (n <= 0) break
                            out.write(buf, 0, n)
                        }
                    }
                } ?: throw IllegalStateException("Unable to open MediaStore output stream")
                values.clear()
                values.put(MediaStore.Downloads.IS_PENDING, 0)
                resolver.update(uri, values, null, null)
                return "/sdcard/Download/Osmium Plus/$fileName"
            } catch (e: Exception) {
                resolver.delete(uri, null, null)
                throw e
            }
        } else {
            @Suppress("DEPRECATION")
            val downloads = Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS)
            val targetDir = File(downloads, "Osmium Plus").apply { mkdirs() }
            val dest = File(targetDir, fileName)
            FileInputStream(sourceFile).use { input ->
                FileOutputStream(dest).use { out ->
                    input.copyTo(out, 64 * 1024)
                }
            }
            return dest.absolutePath
        }
    }

    private fun sha256Hex(s: String): String =
        MessageDigest.getInstance("SHA-256")
            .digest(s.toByteArray())
            .joinToString("") { "%02x".format(it) }
}
