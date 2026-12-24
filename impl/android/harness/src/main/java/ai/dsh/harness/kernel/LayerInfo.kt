package ai.dsh.harness.kernel

import java.io.File
import java.io.FileOutputStream
import java.io.IOException

/**
 * `filesDir/layers/current.json` 的指针模型。
 *
 * 这是所有启动路径（首启、APK 升级、在线换层、离线导入、回滚）的唯一真源。
 * 不使用 symlink：dsh 的插件加载器从 `$DSH_HOME/profiles/<profile>/` 向上找
 * `node_modules`，symlink 的 realpath 会跳出层目录并集体 ERR_MODULE_NOT_FOUND。
 *
 * 解析/序列化刻意不依赖 org.json：纯 JVM 单元测试里 android.jar 的 JSONObject
 * 是 stub，无法用来验证原子读写。
 */
data class LayerInfo(
    val active: String,
    val previous: String? = null,
    val dshVersion: String? = null,
    val source: String = "asset",
    val updatedAt: Long = System.currentTimeMillis(),
) {
    fun toJson(): String = buildString {
        append("{\n")
        append("  \"active\": ").append(quote(active)).append(",\n")
        append("  \"previous\": ").append(if (previous == null) "null" else quote(previous)).append(",\n")
        append("  \"dshVersion\": ").append(if (dshVersion == null) "null" else quote(dshVersion)).append(",\n")
        append("  \"source\": ").append(quote(source)).append(",\n")
        append("  \"updatedAt\": ").append(updatedAt).append('\n')
        append("}\n")
    }

    companion object {
        const val FILE_NAME = "current.json"
        const val BACKUP_NAME = "current.json.bak"
        private const val TMP_SUFFIX = ".tmp"

        private val ACTIVE_RE = Regex("\"active\"\\s*:\\s*\"([^\"]+)\"")
        private val PREVIOUS_RE = Regex("\"previous\"\\s*:\\s*\"([^\"]+)\"")
        private val VERSION_RE = Regex("\"dshVersion\"\\s*:\\s*\"([^\"]+)\"")
        private val SOURCE_RE = Regex("\"source\"\\s*:\\s*\"([^\"]+)\"")
        private val UPDATED_RE = Regex("\"updatedAt\"\\s*:\\s*(\\d+)")

        /** 解析失败或缺少 active 返回 null，调用方按「无指针」处理。 */
        fun parse(text: String): LayerInfo? {
            val active = ACTIVE_RE.find(text)?.groupValues?.get(1) ?: return null
            if (active.contains('/') || active.contains('\\') || active == "." || active == "..") return null
            return LayerInfo(
                active = active,
                previous = PREVIOUS_RE.find(text)?.groupValues?.get(1),
                dshVersion = VERSION_RE.find(text)?.groupValues?.get(1),
                source = SOURCE_RE.find(text)?.groupValues?.get(1) ?: "asset",
                updatedAt = UPDATED_RE.find(text)?.groupValues?.get(1)?.toLongOrNull()
                    ?: System.currentTimeMillis(),
            )
        }

        fun read(file: File): LayerInfo? = try {
            if (file.isFile) parse(file.readText()) else null
        } catch (e: Exception) {
            null
        }

        /**
         * tmp + fsync + rename 原子写。
         *
         * 同目录 rename 在 Linux 上是原子替换；个别文件系统对已存在目标 rename 会
         * 失败，退化为 delete + rename（提交流程里已有 current.json.bak 兜底）。
         */
        @Throws(IOException::class)
        fun atomicWrite(file: File, info: LayerInfo) {
            val parent = file.parentFile ?: throw IOException("current.json has no parent dir")
            if (!parent.isDirectory && !parent.mkdirs()) {
                throw IOException("cannot create ${parent.absolutePath}")
            }
            val tmp = File(parent, file.name + TMP_SUFFIX)
            FileOutputStream(tmp).use { out ->
                out.write(info.toJson().toByteArray(Charsets.UTF_8))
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

        internal fun quote(value: String): String = buildString {
            append('"')
            for (ch in value) {
                when (ch) {
                    '"' -> append("\\\"")
                    '\\' -> append("\\\\")
                    '\n' -> append("\\n")
                    '\r' -> append("\\r")
                    '\t' -> append("\\t")
                    else -> append(ch)
                }
            }
            append('"')
        }
    }
}
