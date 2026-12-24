package ai.dsh.harness.kernel

import ai.dsh.harness.BashShim
import ai.dsh.harness.HarnessService
import ai.dsh.harness.SandboxProbe
import ai.dsh.harness.icu.IcuData
import ai.dsh.runtime.NodeRuntime
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.IBinder
import java.io.File
import java.io.IOException

/**
 * 真机 boot gate 试启服务（独立 `:harness_boot` 进程）。
 *
 * libnode 是进程全局单实例，正式 `:harness` 活着时无法在同进程再起一个 node。
 * 因此在独立进程里用真实 Android sandbox / ICU / librg / libpty 环境起一次暂存层，
 * 只写专属的 `harness.boot-check.status.json` 与 `harness.boot-check.endpoint.json`，
 * 通过 [KernelUpdaterService] 的 35s 判据（status=running 且 endpoint 新鲜）后即停。
 * 失败时绝不碰正式 `harness.status.json` / `harness.endpoint.json` / `current.json`。
 */
class KernelBootCheckService : Service() {
    companion object {
        private const val CHANNEL_ID = "dsh.kernel_boot_check.v1"
        private const val NOTIFICATION_ID = 0x4BC1
        private const val EXTRA_DIR = "ai.dsh.kernel_boot_check.DIR"

        fun start(context: Context, runtimeDir: File) {
            val intent = Intent(context, KernelBootCheckService::class.java)
                .putExtra(EXTRA_DIR, runtimeDir.absolutePath)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                context.startForegroundService(intent)
            } else {
                context.startService(intent)
            }
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        goForeground("校验新内核")
        val dir = intent?.getStringExtra(EXTRA_DIR)?.let(::File)
        if (dir == null) {
            writeBootStatus("failed", "boot check 缺少 runtimeDir")
            stopSelf()
            return START_NOT_STICKY
        }
        val statusFile = statusFile()
        val endpointFile = endpointFile()
        val logFile = File(filesDir, "harness.boot-check.log")
        statusFile.delete()
        endpointFile.delete()
        logFile.writeText("")

        try {
            val buildId = KernelLayerManager.assertLayout(dir)
            val nativeLibraryDir = applicationInfo.nativeLibraryDir ?: ""
            val sandboxShell = File(nativeLibraryDir, "libdsh-sandbox-shell.so")
            if (BashShim.ensure(File(dir, HarnessService.BIN_DIR_NAME), sandboxShell) == null) {
                logFile.appendText("[boot-check] bash shim unavailable\n")
            }
            // 把 profile 三件套铺进暂存层的 dsh-home（不触碰正式激活层的 dsh-home）。
            val home = File(dir, HarnessService.DSH_HOME_NAME)
            val target = File(home, "profiles/android")
            target.mkdirs()
            for (name in listOf("cordis.yml", "cordis.patch.yml", "package.json")) {
                val from = File(dir, "profile/$name")
                if (!from.isFile) throw IOException("缺少 profile/$name")
                from.copyTo(File(target, name), overwrite = true)
            }
            val sandbox = SandboxProbe.probe(this)
            val sandboxEnv = arrayOf(
                "DSH_SANDBOX_ANDROID=${if (sandbox.usable) "landlock" else "none"}",
                "DSH_SANDBOX_RUNNER=${sandbox.runnerPath ?: ""}",
                "DSH_NATIVE_LIB_DIR=$nativeLibraryDir",
                "DSH_SANDBOX_ENFORCEMENT=${if (sandbox.partial) "partial" else "full"}",
            )
            val workDir = filesDir.absolutePath
            val workspace = File(workDir, "workspace").apply { mkdirs() }
            File(workDir, "tmp").mkdirs()
            writeBootStatus("starting", "boot check buildId=$buildId")
            val ok = NodeRuntime.start(
                entryPath = File(dir, "harness.js").absolutePath,
                workDir = workDir,
                extraEnv = arrayOf(
                    "DSH_HOME=${home.absolutePath}",
                    "DSH_PROFILE=android",
                    "DSH_WORK_DIR=$workDir",
                    "DSH_HARNESS_DIR=${dir.absolutePath}",
                    "TMPDIR=${File(workDir, "tmp").absolutePath}",
                    "DSH_WORKSPACE_ROOT=${workspace.absolutePath}",
                    "DSH_SOCKET=${File(filesDir, KernelLayerManager.BOOT_CHECK_SOCKET_NAME).absolutePath}",
                    "DSH_ENDPOINT=${endpointFile.absolutePath}",
                    "DSH_BASE_URL=${System.getProperty("dsh.baseUrl") ?: HarnessService.DEFAULT_BASE_URL}",
                    "DSH_SANDBOX_ROOT=${ai.dsh.harness.sandbox.SandboxManager.rootfsDir(this).absolutePath}",
                    "DSH_SANDBOX_PROOT=${File(nativeLibraryDir, "libdsh-proot.so").absolutePath}",
                    "DSH_SANDBOX_LOADER=${File(nativeLibraryDir, "libdsh-proot-loader.so").absolutePath}",
                    "DSH_SANDBOX_LIBDIR=$nativeLibraryDir",
                    "DSH_SANDBOX_SHELL=${File(nativeLibraryDir, "libdsh-sandbox-shell.so").absolutePath}",
                    "DSH_SANDBOX_CONFIG=${ai.dsh.harness.sandbox.SandboxConfig.envFile(this).absolutePath}",
                    "PATH=${File(dir, HarnessService.BIN_DIR_NAME).absolutePath}",
                ) + sandboxEnv + bootCheckNativeEnv(nativeLibraryDir),
                callback = object : NodeRuntime.Callback {
                    override fun onOutput(line: String, isStderr: Boolean) {
                        logFile.appendText((if (isStderr) "E " else "I ") + line + "\n")
                    }

                    override fun onExit(code: Int) {
                        logFile.appendText("[boot-check] node exited with $code\n")
                        writeBootStatus("failed", "boot check node exited with $code")
                        stopSelf()
                    }
                },
            )
            if (!ok) throw IOException("boot check 无法启动 libnode")
            // libnode 起来 ≠ gateway attached：等 Node 真写出 endpoint 才算 boot gate 通过。
            Thread({
                val deadline = System.currentTimeMillis() + KernelLayerManager.BOOT_CHECK_TIMEOUT_MS
                while (System.currentTimeMillis() < deadline) {
                    if (endpointFile.isFile) {
                        writeBootStatus("running", "boot check ok buildId=$buildId")
                        return@Thread
                    }
                    Thread.sleep(200)
                }
                writeBootStatus("failed", "boot check 超时：35s 内未产生 endpoint")
                stopSelf()
            }, "dsh-boot-check-wait").apply { isDaemon = true }.start()
        } catch (e: Throwable) {
            logFile.appendText("[boot-check] ${e.javaClass.simpleName}: ${e.message}\n")
            writeBootStatus("failed", e.message ?: e.javaClass.simpleName)
            stopSelf()
        }
        return START_NOT_STICKY
    }

    /** 与 HarnessService 的 rgEnv/ptyEnv/icuEnv 同源判断，只给真实存在的原生件。 */
    private fun bootCheckNativeEnv(nativeLibraryDir: String): Array<String> {
        val out = mutableListOf<String>()
        val rg = File(nativeLibraryDir, "librg.so")
        if (rg.isFile && rg.canExecute()) out.add("DSH_RG_PATH=${rg.absolutePath}")
        val pty = File(nativeLibraryDir, "libdsh_pty.so")
        if (pty.isFile) out.add("DSH_PTY_NATIVE=${pty.absolutePath}")
        val icu = IcuData.file(this)
        if (icu.isFile && IcuData.verify(icu).ok) out.add("NODE_ICU_DATA=${icu.absolutePath}")
        return out.toTypedArray()
    }

    private fun statusFile() = File(filesDir, KernelLayerManager.BOOT_CHECK_STATUS_NAME)
    private fun endpointFile() = File(filesDir, KernelLayerManager.BOOT_CHECK_ENDPOINT_NAME)

    @Synchronized
    private fun writeBootStatus(state: String, message: String = "") {
        val json = "{\"state\":\"$state\",\"message\":\"${message.replace("\"", "'")}\"," +
            "\"updatedAt\":${System.currentTimeMillis()}}\n"
        val tmp = File(statusFile().absolutePath + ".tmp")
        tmp.writeText(json)
        if (!tmp.renameTo(statusFile())) {
            statusFile().delete()
            tmp.renameTo(statusFile())
        }
    }

    private fun goForeground(state: String) {
        val manager = getSystemService(NotificationManager::class.java)
        if (manager.getNotificationChannel(CHANNEL_ID) == null) {
            manager.createNotificationChannel(
                NotificationChannel(CHANNEL_ID, "内核启动校验", NotificationManager.IMPORTANCE_LOW)
            )
        }
        val notification: Notification = Notification.Builder(this, CHANNEL_ID)
            .setContentTitle("DSH 内核校验")
            .setContentText(state)
            .setSmallIcon(android.R.drawable.stat_sys_download_done)
            .setOngoing(true)
            .build()
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            startForeground(NOTIFICATION_ID, notification, ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)
        } else {
            startForeground(NOTIFICATION_ID, notification)
        }
    }

    override fun onDestroy() {
        NodeRuntime.stop()
        super.onDestroy()
    }
}
