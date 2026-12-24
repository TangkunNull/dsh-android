package ai.dsh.harness.kernel

import ai.dsh.harness.HarnessService
import ai.dsh.harness.RuntimeUnpacker
import ai.dsh.runtime.NodeRuntime
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.content.ComponentName
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.os.Handler
import android.os.Looper
import android.os.Process
import android.util.Log
import java.io.File
import java.io.IOException
import java.util.concurrent.Executors

/**
 * 设备端内核更新器（独立 `:kernel_updater` 进程，零 execve）。
 *
 * 在进程内用 [NodeRuntime.start] 加载 `filesDir/updater/updater.js`，注入设计 §3.1
 * 的全部 `DSH_UPDATER_*` 环境变量。Node 的每行输出追加到 `kernel-update.log`，
 * 并把状态（合并当前版本/canRollback 等宿主字段）原子写进
 * `filesDir/kernel-update-status.json` 供 Dart 600ms 轮询。
 *
 * 取消 = ACTION_CANCEL 设 abort 标记并 `Process.killProcess(myPid)`；
 * 外层 HostChannel 负责清 `staging/<jobId>`，current.json 始终不动。
 */
class KernelUpdaterService : Service() {

    companion object {
        private const val TAG = "DshKernelUpdater"
        private const val CHANNEL_ID = "dsh.kernel_updater.v1"
        private const val NOTIFICATION_ID = 0x4B55
        const val ACTION_START = "ai.dsh.kernel_updater.START"
        const val ACTION_CANCEL = "ai.dsh.kernel_updater.CANCEL"

        const val EXTRA_JOB_ID = "jobId"
        const val EXTRA_MODE = "mode"
        const val EXTRA_VERSION = "version"
        const val EXTRA_MIRROR = "mirror"
        const val EXTRA_OFFLINE_FILE = "offlineFile"
        const val EXTRA_CONFIRM_DOWNGRADE = "confirmDowngrade"

        private const val JOB_FILE_PREFIX = "job-"
        private const val RESULT_NAME = "result.json"
        private const val NODE_STATUS_NAME = "node-status.json"

        /** 把当前激活层里随包发布的 updater bootstrap 拷到 filesDir/updater（与层解耦）。 */
        @Synchronized
        fun bootstrap(context: Context): File {
            val p = KernelLayerManager.Paths(context.filesDir)
            val dest = p.updater
            val source = File(KernelLayerManager.activeRuntimeDir(context), UPDATER_SUBDIR)
            val marker = File(dest, ".bootstrap-source")
            val activeId = KernelLayerManager.activeRuntimeDir(context).name
            if (dest.isDirectory && File(dest, "updater.js").isFile &&
                marker.isFile && marker.readText().trim() == activeId
            ) {
                return dest
            }
            if (!source.isDirectory) {
                throw IOException("激活层缺少 updater bootstrap：${source.absolutePath}")
            }
            dest.mkdirs()
            source.copyRecursively(dest, overwrite = true)
            marker.writeText(activeId)
            return dest
        }

        fun start(
            context: Context,
            jobId: String,
            mode: String,
            version: String? = null,
            mirror: String? = null,
            offlineFile: String? = null,
        ) {
            val intent = Intent(context, KernelUpdaterService::class.java).setAction(ACTION_START)
                .putExtra(EXTRA_JOB_ID, jobId)
                .putExtra(EXTRA_MODE, mode)
                .putExtra(EXTRA_VERSION, version)
                .putExtra(EXTRA_MIRROR, mirror)
                .putExtra(EXTRA_OFFLINE_FILE, offlineFile)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }

        fun cancel(context: Context) {
            context.startService(Intent(context, KernelUpdaterService::class.java).setAction(ACTION_CANCEL))
        }

        /**
         * 等待 probe 结果，最多 [timeoutMs]。仅用于 HostChannel.kernelProbe。
         * 返回值是 result.json 的原样文本，超时/失败返回 null。
         */
        fun awaitResult(resultFile: File, timeoutMs: Long): String? {
            val deadline = System.currentTimeMillis() + timeoutMs
            while (System.currentTimeMillis() < deadline) {
                if (resultFile.isFile) return try {
                    resultFile.readText()
                } catch (e: Exception) {
                    null
                }
                Thread.sleep(100)
            }
            return null
        }

        private const val UPDATER_SUBDIR = "node/updater"
    }

    @Volatile
    private var cancelled = false
    @Volatile
    private var activeJobId: String? = null

    private val worker = Executors.newSingleThreadExecutor { r ->
        Thread(r, "dsh-kernel-updater-finish").apply { isDaemon = true }
    }
    private val main = Handler(Looper.getMainLooper())

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        when (intent?.action) {
            ACTION_CANCEL -> {
                cancelled = true
                activeJobId?.let { jobId ->
                    val p = KernelLayerManager.Paths(filesDir)
                    writeMergedStatus(
                        p,
                        KernelUpdateStatus.read(p.status).copy(
                            jobId = jobId,
                            phase = KernelPhase.CANCELLED,
                            message = "已取消更新",
                            error = null,
                        ),
                    )
                }
                // 无子进程，也没有可中断的 libnode event loop；杀自己等价于
                // DSHBox 的进程树 SIGKILL，在途 HTTP socket 随进程立即消失。
                Process.killProcess(Process.myPid())
                return START_NOT_STICKY
            }
            ACTION_START -> {
                goForeground("正在准备内核更新")
                worker.execute { runJob(intent) }
                return START_NOT_STICKY
            }
            else -> {
                stopSelf()
                return START_NOT_STICKY
            }
        }
    }

    private fun runJob(intent: Intent) {
        val jobId = intent.getStringExtra(EXTRA_JOB_ID) ?: "u-${System.currentTimeMillis()}"
        val mode = intent.getStringExtra(EXTRA_MODE) ?: "online"
        val version = intent.getStringExtra(EXTRA_VERSION)
        val mirror = intent.getStringExtra(EXTRA_MIRROR)
        val offlineFile = intent.getStringExtra(EXTRA_OFFLINE_FILE)
        val p = KernelLayerManager.Paths(filesDir)
        val stagingJob = File(p.staging, jobId)
        val resultFile = File(stagingJob, RESULT_NAME)
        val nodeStatusFile = File(stagingJob, NODE_STATUS_NAME)

        activeJobId = jobId
        try {
            val updaterDir = bootstrap(this)
            stagingJob.mkdirs()
            val currentInfo = LayerInfo.read(p.current)
            val currentDir = KernelLayerManager.activeRuntimeDir(this)
            val currentBuildId = currentInfo?.active ?: runCatching {
                KernelLayerManager.assertLayout(currentDir)
            }.getOrDefault("")

            val job = LinkedHashMap<String, Any?>()
            job["schema"] = 1
            job["jobId"] = jobId
            job["mode"] = mode
            job["targetVersion"] = version
            job["mirror"] = mirror
            job["offlineFile"] = offlineFile
            job["stagingDir"] = stagingJob.absolutePath
            job["statusFile"] = nodeStatusFile.absolutePath
            job["resultFile"] = resultFile.absolutePath
            job["catalogFile"] = File(updaterDir, "compat.json").absolutePath
            job["shimsDir"] = File(updaterDir, "shims").absolutePath
            job["harnessDir"] = File(filesDir, "runtime-src").absolutePath
            if (version != null) {
                job["profileDir"] = File(updaterDir, "profiles/$version").absolutePath
            }
            job["targetOs"] = "android"
            job["targetCpu"] = "arm64"
            val jobFile = File(updaterDir, "$JOB_FILE_PREFIX$jobId.json")
            jobFile.writeText(toJson(job))

            writeMergedStatus(
                p,
                KernelUpdateStatus(
                    jobId = jobId,
                    phase = when (mode) {
                        "probe" -> KernelPhase.PROBING
                        "offline" -> KernelPhase.EXTRACTING
                        else -> KernelPhase.RESOLVING
                    },
                    message = "正在启动更新器…",
                    currentVersion = currentInfo?.dshVersion,
                    currentBuildId = currentBuildId,
                    targetVersion = version,
                    mirror = mirror,
                    canRollback = currentInfo?.previous != null,
                ),
            )

            val env = arrayOf(
                "DSH_UPDATER_JOB=${jobFile.absolutePath}",
                "DSH_UPDATER_STATUS=${nodeStatusFile.absolutePath}",
                "DSH_UPDATER_STAGING=${stagingJob.absolutePath}",
                "DSH_UPDATER_SHIMS=${File(updaterDir, "shims").absolutePath}",
                "DSH_UPDATER_CATALOG=${File(updaterDir, "compat.json").absolutePath}",
                "DSH_UPDATER_RESULT=${resultFile.absolutePath}",
                "DSH_UPDATER_HARNESS_DIR=${File(filesDir, "runtime-src").absolutePath}",
                "TMPDIR=${File(filesDir, "tmp").absolutePath}",
            )
            File(filesDir, "tmp").mkdirs()
            val ok = NodeRuntime.start(
                entryPath = File(updaterDir, "updater.js").absolutePath,
                workDir = updaterDir.absolutePath,
                extraEnv = env,
                callback = object : NodeRuntime.Callback {
                    override fun onOutput(line: String, isStderr: Boolean) {
                        if (cancelled) return
                        val tail = KernelUpdateStatus.appendLog(p.log, (if (isStderr) "E " else "I ") + line)
                        mergeNodeStatus(p, nodeStatusFile, jobId, version, mirror, currentInfo, currentBuildId, tail)
                    }

                    override fun onExit(code: Int) {
                        KernelUpdateStatus.appendLog(p.log, "[kernel-updater] node exited with $code")
                        worker.execute { finishJob(jobId, mode, version, mirror, resultFile, p) }
                    }
                },
            )
            if (!ok) {
                throw IOException("无法在进程内启动 libnode 更新器")
            }
        } catch (e: Throwable) {
            Log.e(TAG, "update failed", e)
            val base = KernelUpdateStatus.read(p.status)
            writeMergedStatus(
                p,
                base.copy(
                    jobId = jobId,
                    phase = KernelPhase.FAILED,
                    message = "更新失败：${e.message ?: e.javaClass.simpleName}",
                    error = e.message ?: e.javaClass.simpleName,
                ),
            )
            stopSelf()
        }
    }

    private fun finishJob(
        jobId: String,
        mode: String,
        version: String?,
        mirror: String?,
        resultFile: File,
        p: KernelLayerManager.Paths,
    ) {
        try {
            val text = if (resultFile.isFile) resultFile.readText() else ""
            val ok = Regex("\"ok\"\\s*:\\s*true").containsMatchIn(text)
            val error = Regex("\"error\"\\s*:\\s*\"((?:[^\"\\\\]|\\\\.)*)\"").find(text)?.groupValues?.get(1)
            val layerDir = Regex("\"layerDir\"\\s*:\\s*\"([^\"]+)\"").find(text)?.groupValues?.get(1)
            val buildId = Regex("\"buildId\"\\s*:\\s*\"([^\"]+)\"").find(text)?.groupValues?.get(1)
            val base = KernelUpdateStatus.read(p.status)
            if (!ok) {
                writeMergedStatus(
                    p,
                    base.copy(
                        jobId = jobId,
                        phase = KernelPhase.FAILED,
                        message = "更新失败：${error ?: "更新器未产出结果"}",
                        error = error ?: "更新器未产出结果",
                    ),
                )
                stopSelf()
                return
            }
            if (mode == "probe") {
                writeMergedStatus(
                    p,
                    base.copy(jobId = jobId, phase = KernelPhase.DONE, message = "镜像探测完成", error = null),
                )
                stopSelf()
                return
            }
            val stagingLayer = layerDir?.let(::File)
                ?: throw IOException("result.json 缺少 layerDir")
            val host = AndroidCommitHost()
            val manager = KernelLayerManager(filesDir, host)
            writeMergedStatus(
                p,
                base.copy(
                    jobId = jobId,
                    phase = KernelPhase.SWITCHING,
                    progress = 90,
                    message = "正在校验并切换内核层…",
                    targetBuildId = buildId,
                    error = null,
                ),
            )
            val commit = manager.commit(
                stagingLayer,
                version ?: KernelLayerManager.runtimeJsonVersion(stagingLayer) ?: "",
                if (mode == "offline") "offline" else "online:${mirror ?: "auto"}",
            )
            if (!commit.ok) {
                writeMergedStatus(
                    p,
                    KernelUpdateStatus.read(p.status).copy(
                        jobId = jobId,
                        phase = KernelPhase.FAILED,
                        message = commit.error ?: "切换失败",
                        error = commit.error,
                    ),
                )
                stopSelf()
                return
            }
            val finalStatus = KernelUpdateStatus.read(p.status).copy(
                jobId = jobId,
                phase = KernelPhase.DONE,
                progress = 100,
                message = "已切换到 ${version ?: commit.buildId}",
                targetBuildId = commit.buildId,
                currentBuildId = commit.buildId,
                currentVersion = version,
                error = null,
                canRollback = true,
            )
            writeMergedStatus(p, finalStatus)
            // 启动后 30s 内若正式 harness 报 failed，自动回滚一次。
            main.postDelayed({
                val failed = manager.autoRollbackIfFailed(HarnessStatusFile())
                if (failed) {
                    writeMergedStatus(
                        p,
                        KernelUpdateStatus.read(p.status).copy(
                            phase = KernelPhase.FAILED,
                            message = "新版本启动失败，已自动回退到旧版本",
                            error = "新版本启动失败，已自动回退到旧版本",
                        ),
                    )
                }
            }, KernelLayerManager.POST_COMMIT_WATCH_MS)
            stopSelf()
        } catch (e: Throwable) {
            val base = KernelUpdateStatus.read(p.status)
            writeMergedStatus(
                p,
                base.copy(
                    jobId = jobId,
                    phase = KernelPhase.FAILED,
                    message = "切换失败：${e.message ?: e.javaClass.simpleName}",
                    error = e.message ?: e.javaClass.simpleName,
                ),
            )
            stopSelf()
        }
    }

    private fun mergeNodeStatus(
        p: KernelLayerManager.Paths,
        nodeStatusFile: File,
        jobId: String,
        version: String?,
        mirror: String?,
        currentInfo: LayerInfo?,
        currentBuildId: String,
        tail: List<String>,
    ) {
        val node = KernelUpdateStatus.read(nodeStatusFile)
        val base = KernelUpdateStatus.read(p.status)
        writeMergedStatus(
            p,
            base.copy(
                available = true,
                jobId = node.jobId ?: jobId,
                phase = node.phase,
                progress = node.progress,
                message = node.message,
                currentVersion = currentInfo?.dshVersion,
                currentBuildId = currentBuildId,
                targetVersion = version ?: node.targetVersion,
                targetBuildId = node.targetBuildId,
                mirror = mirror ?: node.mirror,
                bytesDownloaded = node.bytesDownloaded,
                bytesTotal = node.bytesTotal,
                logTail = tail,
                error = node.error,
                canRollback = currentInfo?.previous != null,
                updatedAt = System.currentTimeMillis(),
            ),
        )
    }

    private fun writeMergedStatus(p: KernelLayerManager.Paths, status: KernelUpdateStatus) {
        try {
            KernelUpdateStatus.atomicWrite(p.status, status)
        } catch (e: Exception) {
            Log.w(TAG, "cannot write kernel status", e)
        }
    }

    private fun HarnessStatusFile(): File = File(filesDir, "harness.status.json")

    /** 真机宿主实现：StatFs + HarnessService 的 boot-check / 正式启停。 */
    private inner class AndroidCommitHost : KernelLayerManager.CommitHost {
        override fun availableBytes(): Long = try {
            android.os.StatFs(filesDir.absolutePath).availableBytes
        } catch (e: Exception) {
            0L
        }

        override fun stopHarness() = HarnessService.stop(this@KernelUpdaterService)

        override fun startHarness(runtimeDir: File) = HarnessService.start(this@KernelUpdaterService)

        override fun bootCheck(stagingLayer: File, timeoutMs: Long): Boolean {
            val intent = Intent(this@KernelUpdaterService, HarnessService::class.java)
                .setAction(HarnessService.ACTION_START)
                .putExtra(HarnessService.EXTRA_RUNTIME_DIR, stagingLayer.absolutePath)
                .putExtra(HarnessService.EXTRA_BOOT_CHECK, true)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                startForegroundService(intent)
            } else {
                startService(intent)
            }
            val statusFile = File(filesDir, KernelLayerManager.BOOT_CHECK_STATUS_NAME)
            val endpointFile = File(filesDir, KernelLayerManager.BOOT_CHECK_ENDPOINT_NAME)
            val deadline = System.currentTimeMillis() + timeoutMs
            while (System.currentTimeMillis() < deadline) {
                if (cancelled) return false
                val state = Regex("\"state\"\\s*:\\s*\"([^\"]+)\"")
                    .find(statusFile.readText())?.groupValues?.get(1)
                if (state == "failed") return false
                if (state == "running" && endpointFile.isFile &&
                    endpointFile.lastModified() >= statusFile.lastModified() - 2_000L
                ) {
                    return true
                }
                Thread.sleep(250)
            }
            return false
        }

        override fun log(line: String) {
            KernelUpdateStatus.appendLog(KernelLayerManager.Paths(filesDir).log, line)
        }
    }

    private fun goForeground(state: String) {
        val manager = getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "内核更新", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val notification: Notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("DSH 内核更新")
            .setContentText(state)
            .setSmallIcon(android.R.drawable.stat_sys_download)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(
                NOTIFICATION_ID,
                notification,
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE,
            )
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    /** 把 job map 序列化成 JSON（不依赖 org.json 以便纯 JVM 侧复用）。 */
    private fun toJson(map: Map<String, Any?>): String = buildString {
        append("{\n")
        for ((i, entry) in map.entries.withIndex()) {
            append("  \"").append(entry.key).append("\": ")
            val v = entry.value
            append(when (v) {
                null -> "null"
                is Number -> v.toString()
                is Boolean -> v.toString()
                else -> LayerInfo.quote(v.toString())
            })
            if (i < map.size - 1) append(',')
            append('\n')
        }
        append("}\n")
    }

    override fun onDestroy() {
        worker.shutdownNow()
        NodeRuntime.stop()
        super.onDestroy()
    }
}
