package ai.dsh.harness.kernel

import java.io.File
import java.io.FileOutputStream
import java.io.IOException

/** 更新阶段枚举；wire 名与 Node 侧 updater.js 的 status.json 逐字一致。 */
enum class KernelPhase {
    IDLE, PROBING, RESOLVING, DOWNLOADING, EXTRACTING, PACKING,
    VERIFYING, SWITCHING, BOOTING, DONE, FAILED, CANCELLED;

    val wire: String get() = name.lowercase()

    companion object {
        fun from(value: String?): KernelPhase = entries.firstOrNull {
            it.wire == value?.lowercase()
        } ?: IDLE
    }
}

/**
 * Dart 600ms 轮询的唯一状态源：`filesDir/kernel-update-status.json`。
 *
 * 字段见设计文档 §6.1。Node 与 Kotlin 两侧都往同一个文件原子写，读取方用
 * 纯正则解析（与 [LayerInfo] 同理：不依赖 org.json 以便纯 JVM 单测）。
 */
data class KernelUpdateStatus(
    val available: Boolean = true,
    val jobId: String? = null,
    val phase: KernelPhase = KernelPhase.IDLE,
    val progress: Int = 0,
    val message: String = "",
    val currentVersion: String? = null,
    val currentBuildId: String? = null,
    val targetVersion: String? = null,
    val targetBuildId: String? = null,
    val mirror: String? = null,
    val bytesDownloaded: Long = 0,
    val bytesTotal: Long = 0,
    val logTail: List<String> = emptyList(),
    val error: String? = null,
    val canRollback: Boolean = false,
    /** 当前激活层目录字节数；目录缺失时为 0。 */
    val activeBytes: Long = 0,
    /** 上一版本备份目录字节数；无备份时为 0。 */
    val previousBytes: Long = 0,
    /** filesDir 所在分区可用字节数；读取失败时为 0。 */
    val freeBytes: Long = 0,
    val updatedAt: Long = System.currentTimeMillis(),
) {
    fun toMap(): Map<String, Any?> = linkedMapOf(
        "available" to available,
        "jobId" to jobId,
        "phase" to phase.wire,
        "progress" to progress,
        "message" to message,
        "currentVersion" to currentVersion,
        "currentBuildId" to currentBuildId,
        "targetVersion" to targetVersion,
        "targetBuildId" to targetBuildId,
        "mirror" to mirror,
        "bytesDownloaded" to bytesDownloaded,
        "bytesTotal" to bytesTotal,
        "logTail" to logTail,
        "error" to error,
        "canRollback" to canRollback,
        "activeBytes" to activeBytes,
        "previousBytes" to previousBytes,
        "freeBytes" to freeBytes,
        "updatedAt" to updatedAt,
    )

    fun toJson(): String = buildString {
        append("{\n")
        append("  \"available\": ").append(available).append(",\n")
        append("  \"jobId\": ").append(nullableString(jobId)).append(",\n")
        append("  \"phase\": ").append(LayerInfo.quote(phase.wire)).append(",\n")
        append("  \"progress\": ").append(progress).append(",\n")
        append("  \"message\": ").append(LayerInfo.quote(message)).append(",\n")
        append("  \"currentVersion\": ").append(nullableString(currentVersion)).append(",\n")
        append("  \"currentBuildId\": ").append(nullableString(currentBuildId)).append(",\n")
        append("  \"targetVersion\": ").append(nullableString(targetVersion)).append(",\n")
        append("  \"targetBuildId\": ").append(nullableString(targetBuildId)).append(",\n")
        append("  \"mirror\": ").append(nullableString(mirror)).append(",\n")
        append("  \"bytesDownloaded\": ").append(bytesDownloaded).append(",\n")
        append("  \"bytesTotal\": ").append(bytesTotal).append(",\n")
        append("  \"logTail\": [").append(logTail.joinToString(",") { LayerInfo.quote(it) }).append("],\n")
        append("  \"error\": ").append(nullableString(error)).append(",\n")
        append("  \"canRollback\": ").append(canRollback).append(",\n")
        append("  \"activeBytes\": ").append(activeBytes).append(",\n")
        append("  \"previousBytes\": ").append(previousBytes).append(",\n")
        append("  \"freeBytes\": ").append(freeBytes).append(",\n")
        append("  \"updatedAt\": ").append(updatedAt).append('\n')
        append("}\n")
    }

    companion object {
        const val FILE_NAME = "kernel-update-status.json"
        const val LOG_NAME = "kernel-update.log"
        const val MAX_LOG_BYTES = 256 * 1024
        const val MAX_LOG_TAIL = 40
        private const val TMP_SUFFIX = ".tmp"

        private fun nullableString(value: String?): String =
            if (value == null) "null" else LayerInfo.quote(value)

        private fun str(text: String, key: String): String? =
            Regex("\"$key\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"").find(text)?.groupValues?.get(1)?.let(::unescape)

        private fun num(text: String, key: String): Long? =
            Regex("\"$key\"\\s*:\\s*(-?\\d+)").find(text)?.groupValues?.get(1)?.toLongOrNull()

        private fun bool(text: String, key: String): Boolean? =
            Regex("\"$key\"\\s*:\\s*(true|false)").find(text)?.groupValues?.get(1)?.toBooleanStrictOrNull()

        private fun unescape(value: String): String = buildString {
            var i = 0
            while (i < value.length) {
                val ch = value[i]
                if (ch == '\\' && i + 1 < value.length) {
                    when (value[i + 1]) {
                        'n' -> append('\n')
                        'r' -> append('\r')
                        't' -> append('\t')
                        '"' -> append('"')
                        '\\' -> append('\\')
                        else -> append(value[i + 1])
                    }
                    i += 2
                } else {
                    append(ch)
                    i++
                }
            }
        }

        /** 解析 Node 或 Kotlin 写出的状态文件；任何损坏都回落成 idle 而不是抛给 UI。 */
        fun parse(text: String): KernelUpdateStatus {
            val tailBlock = Regex("\"logTail\"\\s*:\\s*\\[([\\s\\S]*?)\\]").find(text)?.groupValues?.get(1)
            val tail = if (tailBlock.isNullOrBlank()) emptyList() else
                Regex("\"((?:[^\"\\\\]|\\\\.)*)\"").findAll(tailBlock)
                    .map { unescape(it.groupValues[1]) }.toList().takeLast(MAX_LOG_TAIL)
            return KernelUpdateStatus(
                available = bool(text, "available") ?: true,
                jobId = str(text, "jobId"),
                phase = KernelPhase.from(str(text, "phase")),
                progress = num(text, "progress")?.toInt() ?: 0,
                message = str(text, "message") ?: "",
                currentVersion = str(text, "currentVersion"),
                currentBuildId = str(text, "currentBuildId"),
                targetVersion = str(text, "targetVersion"),
                targetBuildId = str(text, "targetBuildId"),
                mirror = str(text, "mirror"),
                bytesDownloaded = num(text, "bytesDownloaded") ?: 0,
                bytesTotal = num(text, "bytesTotal") ?: 0,
                logTail = tail,
                error = str(text, "error"),
                canRollback = bool(text, "canRollback") ?: false,
                activeBytes = num(text, "activeBytes") ?: 0,
                previousBytes = num(text, "previousBytes") ?: 0,
                freeBytes = num(text, "freeBytes") ?: 0,
                updatedAt = num(text, "updatedAt") ?: System.currentTimeMillis(),
            )
        }

        fun read(file: File): KernelUpdateStatus = try {
            if (file.isFile) parse(file.readText()) else KernelUpdateStatus()
        } catch (e: Exception) {
            KernelUpdateStatus()
        }

        @Throws(IOException::class)
        fun atomicWrite(file: File, status: KernelUpdateStatus) {
            val parent = file.parentFile ?: throw IOException("status file has no parent dir")
            if (!parent.isDirectory && !parent.mkdirs()) {
                throw IOException("cannot create ${parent.absolutePath}")
            }
            val tmp = File(parent, file.name + TMP_SUFFIX)
            FileOutputStream(tmp).use { out ->
                out.write(status.toJson().toByteArray(Charsets.UTF_8))
                out.flush()
                out.fd.sync()
            }
            if (!tmp.renameTo(file)) {
                file.delete()
                if (!tmp.renameTo(file)) {
                    tmp.delete()
                    throw IOException("cannot atomically replace ${file.absolutePath}")
                }
            }
        }

        /** 追加一行日志并滚动截断到 256 KB；返回最近 40 行供 status.logTail 用。 */
        @Synchronized
        fun appendLog(logFile: File, line: String): List<String> {
            logFile.parentFile?.mkdirs()
            val clean = line.replace('\u0000', ' ').take(4000)
            logFile.appendText(clean + "\n")
            val bytes = logFile.readBytes()
            if (bytes.size > MAX_LOG_BYTES) {
                logFile.writeBytes(bytes.copyOfRange(bytes.size - MAX_LOG_BYTES + 1024, bytes.size))
            }
            return logFile.readLines().takeLast(MAX_LOG_TAIL)
        }
    }
}
