package ai.dsh.harness.kernel

import ai.dsh.harness.RuntimeUnpacker
import android.content.Context
import java.io.File
import java.io.IOException

/**
 * 不可变内核层管理与原子切换（设计文档 §4）。
 *
 * 目录布局：
 * ```
 * filesDir/layers/
 *   current.json           # 唯一激活指针
 *   current.json.bak       # 提交前备份，回滚用
 *   <buildId>/             # 激活层（不可变）
 *   previous/dsh/          # 单份旧层备份
 *   staging/<jobId>/       # 在线/离线/解包暂存
 * ```
 *
 * 所有纯文件逻辑（assertLayout、current.json、用户数据迁移、commit 回滚、孤儿清理）
 * 都不碰 Android framework，通过 [CommitHost] 注入空间检查与 harness 启停，
 * 因此可以在纯 JVM 单测里完整验证失败回滚路径。
 */
class KernelLayerManager(
    private val filesDir: File,
    private val host: CommitHost,
) {
    /** 宿主侧动作：真机上由 `:kernel_updater` 用 StatFs / HarnessService 实现。 */
    interface CommitHost {
        fun availableBytes(): Long
        fun stopHarness()
        fun startHarness(runtimeDir: File)
        fun bootCheck(stagingLayer: File, timeoutMs: Long): Boolean
        fun log(line: String) {}
    }

    data class CommitResult(
        val ok: Boolean,
        val buildId: String? = null,
        val previousBuildId: String? = null,
        val rolledBack: Boolean = false,
        val error: String? = null,
    )

    data class Paths(val root: File) {
        val layers: File get() = File(root, LAYERS_DIR)
        val current: File get() = File(layers, LayerInfo.FILE_NAME)
        val currentBak: File get() = File(layers, LayerInfo.BACKUP_NAME)
        val previous: File get() = File(File(layers, "previous"), "dsh")
        val staging: File get() = File(layers, "staging")
        val updater: File get() = File(root, UPDATER_DIR)
        val status: File get() = File(root, KernelUpdateStatus.FILE_NAME)
        val log: File get() = File(root, KernelUpdateStatus.LOG_NAME)
        val legacyRuntime: File get() = File(root, HarnessDirCompat.RUNTIME_DIR_NAME)
        val runtimeJsonCopy: File get() = File(root, RuntimeUnpacker.MANIFEST_NAME)
    }

    val paths = Paths(filesDir)

    companion object {
        const val LAYERS_DIR = "layers"
        const val UPDATER_DIR = "updater"
        const val MIN_FREE_BYTES = 1_500L * 1024 * 1024
        const val MIN_COMMIT_BYTES = 420L * 1024 * 1024
        const val BOOT_CHECK_TIMEOUT_MS = 35_000L
        const val POST_COMMIT_WATCH_MS = 30_000L

        /** boot gate 的专用 endpoint/status/socket，避免干扰正在服务的正式会话。 */
        const val BOOT_CHECK_STATUS_NAME = "harness.boot-check.status.json"
        const val BOOT_CHECK_ENDPOINT_NAME = "harness.boot-check.endpoint.json"
        const val BOOT_CHECK_SOCKET_NAME = "harness.boot-check.sock"

        /** 设计文档 §10.1 的层布局硬校验；返回 buildId，缺项直接抛 IOException。 */
        @Throws(IOException::class)
        fun assertLayout(root: File): String {
            val required = listOf(
                "runtime.json",
                "harness.js",
                "node/host/bridge-server.mjs",
                "node_modules/@deepseek-ai/dsh/",
                "node_modules/@deepseek-ai/dsh-client-connection/",
                "profile/cordis.yml",
                "profile/cordis.patch.yml",
                "profile/package.json",
            )
            for (rel in required) {
                val target = File(root, rel)
                val ok = if (rel.endsWith("/")) target.isDirectory else target.isFile
                if (!ok) {
                    throw IOException(
                        "层布局不完整：缺少 ${target.absolutePath}（buildId 或解包被截断，" +
                            "禁止激活这一层）"
                    )
                }
            }
            val manifest = File(root, "runtime.json").readText()
            val schema = Regex("\"schema\"\\s*:\\s*(\\d+)").find(manifest)?.groupValues?.get(1)?.toIntOrNull()
            if (schema != 1) throw IOException("runtime.json schema=$schema，只支持 1")
            val buildId = Regex("\"buildId\"\\s*:\\s*\"([^\"]+)\"").find(manifest)?.groupValues?.get(1)
                ?: throw IOException("runtime.json 缺少 buildId")
            if (buildId.contains('/') || buildId.contains('\\') || buildId == "..") {
                throw IOException("非法 buildId：$buildId")
            }
            return buildId
        }

        /** 所有启动路径的唯一真源；无 current.json 时兼容旧版单树安装。 */
        fun activeRuntimeDir(context: Context): File = activeRuntimeDir(context.filesDir)

        fun activeRuntimeDir(filesDir: File): File {
            val p = Paths(filesDir)
            val info = LayerInfo.read(p.current)
            if (info != null) return File(p.layers, info.active)
            // 老版本升级上来：filesDir/runtime 还在，但 current.json 尚未建立。
            // 此时先返回旧目录，等 prepareFromAsset 把它迁进 layers/<buildId>。
            return if (File(p.legacyRuntime, RuntimeUnpacker.MANIFEST_NAME).isFile) {
                p.legacyRuntime
            } else {
                File(p.layers, "runtime")
            }
        }

        /** 从 APK 资产准备首启/升级层：解到 staging → 迁移 dsh-home → 原子写 current.json。 */
        @Throws(IOException::class)
        internal fun prepareFromAsset(
            filesDir: File,
            source: RuntimeUnpacker.ZipSource,
            onProgress: (done: Int, total: Int) -> Unit = { _, _ -> },
            onNote: (String) -> Unit = {},
        ): File {
            val p = Paths(filesDir)
            p.layers.mkdirs()
            p.staging.mkdirs()
            val staging = File(p.staging, "asset")
            if (staging.exists()) staging.deleteRecursively()
            val oldInfo = LayerInfo.read(p.current)
            val oldActive = oldInfo?.active?.let { File(p.layers, it) } ?: p.legacyRuntime

            val result = RuntimeUnpacker.ensureFromZip(source, staging, onProgress, onNote)
            val buildId = assertLayout(staging)
            if (result.buildId != buildId) {
                throw IOException("runtime.json buildId 不一致：${result.buildId} vs $buildId")
            }
            // T01 的 dsh-home 用户数据迁移逻辑复用：凭据/会话全保留，
            // profiles/android 三个配置文件由新运行时自带，不覆盖。
            if (oldActive.isDirectory) {
                RuntimeUnpacker.migrateUserHome(oldActive, staging, onNote)
            }
            val target = File(p.layers, buildId)
            if (target.isDirectory && runCatching { assertLayout(target) == buildId }.getOrDefault(false)) {
                staging.deleteRecursively()
            } else {
                if (target.exists()) target.deleteRecursively()
                if (!staging.renameTo(target)) {
                    throw IOException("cannot rename ${staging.absolutePath} -> ${target.absolutePath}")
                }
            }
            val info = LayerInfo(
                active = buildId,
                previous = null,
                dshVersion = runtimeJsonVersion(target),
                source = "asset",
            )
            LayerInfo.atomicWrite(p.current, info)
            File(target, RuntimeUnpacker.MANIFEST_NAME).copyTo(p.runtimeJsonCopy, overwrite = true)
            // 旧单树已迁完，删掉腾出 ~143 MB；失败不影响新层可用。
            if (oldActive == p.legacyRuntime && p.legacyRuntime.isDirectory) {
                p.legacyRuntime.deleteRecursively()
            }
            return target
        }

        fun runtimeJsonBytes(root: File): Long =
            Regex("\"bytes\"\\s*:\\s*(\\d+)").find(File(root, "runtime.json").readText())
                ?.groupValues?.get(1)?.toLongOrNull() ?: 0L

        fun runtimeJsonVersion(root: File): String? =
            Regex("\"dshVersion\"\\s*:\\s*\"([^\"]+)\"").find(File(root, "runtime.json").readText())
                ?.groupValues?.get(1)

        /** 提交成功后只清构建中间产物，保留 staging/layer（已 rename 成 active）。 */
        fun cleanupBuildArtifacts(stagingJobDir: File?) {
            if (stagingJobDir == null || !stagingJobDir.isDirectory) return
            for (name in listOf("tarballs", "modules", "layer.zip")) {
                File(stagingJobDir, name).deleteRecursively()
            }
        }

        fun treeBytes(root: File): Long = root.walkTopDown()
            .filter { it.isFile && !java.nio.file.Files.isSymbolicLink(it.toPath()) }
            .sumOf { it.length() }
    }

    /** 按设计 §4.2 预检 → 真机 boot gate → 原子提交；任一步失败逆序回滚。 */
    fun commit(stagingLayer: File, targetVersion: String, source: String): CommitResult {
        return try {
            val newBuildId = assertLayout(stagingLayer)
            val current = LayerInfo.read(paths.current)
                ?: throw IOException("current.json 缺失或损坏，拒绝换层")
            val active = File(paths.layers, current.active)
            assertLayout(active)

            val uncompressed = runtimeJsonBytes(stagingLayer)
            val required = maxOf(MIN_COMMIT_BYTES, (uncompressed * 1.35).toLong())
            val free = host.availableBytes()
            if (free < required) {
                throw IOException(
                    "可用空间不足：需要 ${required / 1024 / 1024} MB，当前仅 ${free / 1024 / 1024} MB，" +
                        "请先清理旧版本备份"
                )
            }
            if (!host.bootCheck(stagingLayer, BOOT_CHECK_TIMEOUT_MS)) {
                throw IOException("新内核真机启动校验未通过，已保留当前版本（${current.dshVersion ?: current.active}）")
            }

            host.stopHarness()
            host.log("[kernel] commit $newBuildId (previous=${current.active})")
            var step = 0
            try {
                // 1) 备份 current.json
                paths.current.copyTo(paths.currentBak, overwrite = true)
                // 2) 删除旧 previous/dsh，把当前 active 挪成唯一一份 previous
                paths.previous.parentFile?.mkdirs()
                paths.previous.deleteRecursively()
                if (!active.renameTo(paths.previous)) {
                    throw IOException("cannot move $active -> ${paths.previous}")
                }
                step = 1
                // 3) 迁移旧 dsh-home 的用户数据（凭据/会话保留，三个配置不覆盖）
                RuntimeUnpacker.migrateUserHome(paths.previous, stagingLayer) { host.log(it) }
                step = 2
                // 4) 落新层
                val newLayer = File(paths.layers, newBuildId)
                if (newLayer.exists()) newLayer.deleteRecursively()
                if (!stagingLayer.renameTo(newLayer)) {
                    throw IOException("cannot move ${stagingLayer.absolutePath} -> ${newLayer.absolutePath}")
                }
                step = 3
                // 5) 原子写指针 + 旧路径 runtime.json 兼容副本
                LayerInfo.atomicWrite(
                    paths.current,
                    LayerInfo(
                        active = newBuildId,
                        previous = current.active,
                        dshVersion = targetVersion,
                        source = source,
                    ),
                )
                File(newLayer, RuntimeUnpacker.MANIFEST_NAME).copyTo(paths.runtimeJsonCopy, overwrite = true)
                // 6) 正式启动
                host.startHarness(newLayer)
                cleanupBuildArtifacts(stagingLayer.parentFile)
                return CommitResult(ok = true, buildId = newBuildId, previousBuildId = current.active)
            } catch (e: Throwable) {
                rollbackInternal(current, active, step, newBuildId, e)
                return CommitResult(
                    ok = false,
                    rolledBack = true,
                    previousBuildId = current.active,
                    error = "换层失败，已自动回退到旧版本：${e.message ?: e.javaClass.simpleName}",
                )
            }
        } catch (e: Throwable) {
            // 预检/boot gate 阶段失败：current.json 未动，无需回滚。
            return CommitResult(ok = false, error = e.message ?: e.javaClass.simpleName)
        }
    }

    private fun rollbackInternal(
        current: LayerInfo,
        active: File,
        step: Int,
        newBuildId: String,
        cause: Throwable,
    ) {
        host.log("[kernel] rollback after failure: ${cause.message ?: cause.javaClass.simpleName}")
        try {
            if (step >= 3) {
                val newLayer = File(paths.layers, newBuildId)
                if (newLayer.isDirectory) newLayer.deleteRecursively()
            }
            if (step >= 1) {
                if (!active.exists() && paths.previous.isDirectory) {
                    if (!paths.previous.renameTo(active)) {
                        paths.previous.copyRecursively(active, overwrite = true)
                        paths.previous.deleteRecursively()
                    }
                }
                val backup = LayerInfo.read(paths.currentBak) ?: current
                LayerInfo.atomicWrite(paths.current, backup)
            }
            host.startHarness(active)
        } catch (e: Throwable) {
            host.log("[kernel] rollback failed: ${e.message ?: e.javaClass.simpleName}")
        }
    }

    /** 手动回退 / 启动后 30s 内失败自动回退：previous/dsh ↔ active 后重启。 */
    fun rollback(): Boolean {
        val current = LayerInfo.read(paths.current) ?: return false
        val previousId = current.previous ?: return false
        if (!paths.previous.isDirectory) return false
        val restored = File(paths.layers, previousId)
        host.stopHarness()
        return try {
            if (restored.exists()) restored.deleteRecursively()
            if (!paths.previous.renameTo(restored)) {
                paths.previous.copyRecursively(restored, overwrite = true)
                paths.previous.deleteRecursively()
            }
            assertLayout(restored)
            LayerInfo.atomicWrite(
                paths.current,
                LayerInfo(
                    active = previousId,
                    previous = null,
                    dshVersion = current.dshVersion,
                    source = "rollback",
                ),
            )
            File(restored, RuntimeUnpacker.MANIFEST_NAME).copyTo(paths.runtimeJsonCopy, overwrite = true)
            host.startHarness(restored)
            host.log("[kernel] 已自动回退到 $previousId")
            true
        } catch (e: Throwable) {
            host.log("[kernel] 回退失败：${e.message ?: e.javaClass.simpleName}")
            host.startHarness(File(paths.layers, current.active))
            false
        }
    }

    /** 启动后 30s 内若 harness.status.json 为 failed，自动回滚一次。 */
    fun autoRollbackIfFailed(harnessStatusFile: File): Boolean {
        val text = try {
            if (harnessStatusFile.isFile) harnessStatusFile.readText() else return false
        } catch (e: Exception) {
            return false
        }
        val state = Regex("\"state\"\\s*:\\s*\"([^\"]+)\"").find(text)?.groupValues?.get(1)
        return state == "failed" && rollback()
    }

    /** 启动时清孤儿 staging 与未被 current.json/previous 引用的 layers/<id>。 */
    fun cleanupOrphans(): Long {
        var freed = 0L
        val info = LayerInfo.read(paths.current)
        val keep = setOfNotNull(info?.active, info?.previous)
        if (paths.staging.isDirectory) {
            for (child in paths.staging.listFiles() ?: emptyArray()) {
                freed += treeBytes(child)
                child.deleteRecursively()
            }
        }
        val parent = paths.previous.parentFile
        if (parent?.isDirectory == true) {
            for (child in parent.listFiles() ?: emptyArray()) {
                if (child.name == "dsh") continue
                freed += treeBytes(child)
                child.deleteRecursively()
            }
        }
        if (paths.layers.isDirectory) {
            for (child in paths.layers.listFiles() ?: emptyArray()) {
                if (!child.isDirectory) continue
                if (child.name == "staging" || child.name == "previous" || child.name in keep) continue
                freed += treeBytes(child)
                child.deleteRecursively()
            }
        }
        return freed
    }

    /** 手动清理上一版本备份，返回释放字节数。 */
    fun cleanupPrevious(): Long {
        if (!paths.previous.isDirectory) return 0L
        val freed = treeBytes(paths.previous)
        paths.previous.deleteRecursively()
        val info = LayerInfo.read(paths.current)
        if (info != null && info.previous != null) {
            LayerInfo.atomicWrite(paths.current, info.copy(previous = null))
        }
        return freed
    }
}

/** 旧版单树目录名，单独放一个常量对象避免 KernelLayerManager 依赖 Service 类。 */
internal object HarnessDirCompat {
    const val RUNTIME_DIR_NAME = "runtime"
}
