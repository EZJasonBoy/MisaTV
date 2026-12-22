package com.kniephos.kniephos

import android.Manifest
import android.app.Activity
import android.content.ContentUris
import android.content.ContentValues
import android.content.pm.PackageManager
import android.media.MediaScannerConnection
import android.net.Uri
import android.os.Build
import android.os.Environment
import android.provider.MediaStore
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.io.IOException
import java.util.concurrent.Executor

/** TV 遥控器直接存取公共下载目录中的设置备份，不依赖系统文件选择器。 */
internal class TvBackupDownloads(
    private val activity: Activity,
    private val executor: Executor,
) : MethodChannel.MethodCallHandler {
    companion object {
        const val CHANNEL = "com.kniephos.kniephos/tv_backup"
        private const val STORAGE_REQUEST = 0x4B4F
        private const val FOLDER = "Download/MisaTV"
        private val exportName = Regex("""misatv-backup-\d{8}-\d{6}\.json""")
    }

    private var pending: Pair<MethodCall, MethodChannel.Result>? = null
    private val resolver get() = activity.contentResolver

    override fun onMethodCall(call: MethodCall, result: MethodChannel.Result) {
        if (call.method !in listOf("save", "list", "read")) {
            result.notImplemented()
            return
        }
        if (pending != null) {
            result.error("BUSY", "请先完成存储权限确认", null)
            return
        }
        // Android 10 上部分机型仍使用清单声明的旧存储模式。
        val legacy = Build.VERSION.SDK_INT < 29 ||
            (Build.VERSION.SDK_INT == 29 && Environment.isExternalStorageLegacy())
        if (legacy && activity.checkSelfPermission(Manifest.permission.WRITE_EXTERNAL_STORAGE) !=
            PackageManager.PERMISSION_GRANTED
        ) {
            pending = call to result
            try {
                activity.requestPermissions(arrayOf(Manifest.permission.WRITE_EXTERNAL_STORAGE), STORAGE_REQUEST)
            } catch (_: Exception) {
                cancelPending()
            }
            return
        }
        execute(call, result)
    }

    fun onPermissionResult(request: Int, grants: IntArray): Boolean {
        if (request != STORAGE_REQUEST) return false
        val (call, result) = pending ?: return false
        if (grants.firstOrNull() == PackageManager.PERMISSION_GRANTED) {
            pending = null
            execute(call, result)
        } else {
            cancelPending()
        }
        return true
    }

    fun cancelPending() {
        val request = pending ?: return
        pending = null
        request.second.error("DENIED", "请在系统设置中允许 MisaTV 访问存储空间后重试", null)
    }

    private fun execute(call: MethodCall, result: MethodChannel.Result) {
        // MethodChannel.Result 支持后台回调。不要把备份内容或异常原文写入日志。
        executor.execute {
            try {
                val name = call.argument<String>("name").orEmpty()
                val response = when (call.method) {
                    "save" -> {
                        require(exportName.matches(name))
                        val text = requireNotNull(call.argument<String>("text"))
                        if (Build.VERSION.SDK_INT >= 29) saveDownload(name, text)
                        else saveLegacy(name, text)
                    }
                    "list" -> if (Build.VERSION.SDK_INT >= 29) {
                        downloads().keys.toList()
                    } else {
                        legacyFiles().map { it.name }
                    }
                    "read" -> if (Build.VERSION.SDK_INT >= 29) {
                        val uri = downloads()[name] ?: throw IOException()
                        resolver.openInputStream(uri)?.bufferedReader()?.use { it.readText() }
                            ?: throw IOException()
                    } else {
                        legacyFiles().first { it.name == name }.readText()
                    }
                    else -> error("Unsupported backup operation")
                }
                result.success(response)
            } catch (_: Exception) {
                val message = if (call.method == "save") {
                    "无法写入 $FOLDER，请检查存储权限和剩余空间"
                } else {
                    "无法读取 $FOLDER 中的设置备份"
                }
                result.error("BACKUP_IO", message, null)
            }
        }
    }

    @android.annotation.TargetApi(29)
    private fun saveDownload(name: String, text: String): String {
        val values = ContentValues().apply {
            put(MediaStore.Downloads.DISPLAY_NAME, name)
            put(MediaStore.Downloads.MIME_TYPE, "application/json")
            put(MediaStore.Downloads.RELATIVE_PATH, "$FOLDER/")
            put(MediaStore.Downloads.IS_PENDING, 1)
        }
        val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val uri = resolver.insert(collection, values) ?: throw IOException()
        try {
            resolver.openOutputStream(uri)?.bufferedWriter()?.use { it.write(text) }
                ?: throw IOException()
            val done = ContentValues().apply { put(MediaStore.Downloads.IS_PENDING, 0) }
            if (resolver.update(uri, done, null, null) != 1) throw IOException()
        } catch (e: Exception) {
            runCatching { resolver.delete(uri, null, null) }
            throw e
        }
        // 同名文件可能被系统自动追加序号，提示中使用最终文件名。
        val saved = runCatching {
            resolver.query(uri, arrayOf(MediaStore.Downloads.DISPLAY_NAME), null, null, null)
                ?.use { if (it.moveToFirst()) it.getString(0) else null }
        }.getOrNull()
        return "$FOLDER/" + (saved ?: name)
    }

    @android.annotation.TargetApi(29)
    private fun downloads(): Map<String, Uri> {
        val collection = MediaStore.Downloads.getContentUri(MediaStore.VOLUME_EXTERNAL_PRIMARY)
        val names = linkedMapOf<String, Uri>()
        resolver.query(
            collection,
            arrayOf(MediaStore.Downloads._ID, MediaStore.Downloads.DISPLAY_NAME),
            "relative_path IN (?, ?) AND is_pending = 0 AND _display_name LIKE ?",
            arrayOf("$FOLDER/", FOLDER, "misatv-backup-%.json"),
            "date_modified DESC, _id DESC",
        )?.use { cursor ->
            while (cursor.moveToNext()) {
                names[cursor.getString(1)] = ContentUris.withAppendedId(collection, cursor.getLong(0))
            }
        } ?: throw IOException()
        return names
    }

    @Suppress("DEPRECATION")
    private fun legacyFolder() = File(
        Environment.getExternalStoragePublicDirectory(Environment.DIRECTORY_DOWNLOADS),
        "MisaTV",
    )

    private fun legacyFiles() = legacyFolder().listFiles().orEmpty()
        .filter { it.isFile && it.name.startsWith("misatv-backup-") && it.name.endsWith(".json") }
        .sortedByDescending { it.lastModified() }

    private fun saveLegacy(name: String, text: String): String {
        val target = writeNewBackup(legacyFolder(), name, text)
        // 部分电视没有媒体扫描服务。文件已经写入成功，扫描失败无需再次导出。
        runCatching {
            MediaScannerConnection.scanFile(activity, arrayOf(target.path), arrayOf("application/json"), null)
        }
        return target.absolutePath
    }
}

/// 旧版 Android 没有 MediaStore.Downloads，同名文件保留并自动追加序号。
internal fun writeNewBackup(dir: File, name: String, text: String): File {
    if (!dir.isDirectory && !dir.mkdirs()) throw IOException()
    var target = File(dir, name)
    var index = 1
    while (!target.createNewFile()) {
        target = File(dir, name.removeSuffix(".json") + " (" + index++ + ").json")
    }
    try {
        target.writeText(text)
    } catch (e: Exception) {
        target.delete()
        throw e
    }
    return target
}
