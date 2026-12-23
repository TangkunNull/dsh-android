// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import android.content.Context
import android.util.Log
import java.io.File
import java.io.FileInputStream
import java.io.FileOutputStream
import java.io.IOException
import java.net.HttpURLConnection
import java.net.URL
import java.nio.file.FileVisitResult
import java.nio.file.Files
import java.nio.file.LinkOption
import java.nio.file.Path
import java.nio.file.SimpleFileVisitor
import java.nio.file.attribute.BasicFileAttributes
import java.security.MessageDigest
import java.util.concurrent.TimeUnit

/**
 * 可选的「轻量版 Linux 沙箱」：一个约 27 MB 的 Debian bookworm arm64 rootfs，
 * 用 PRoot 跑在应用私有目录里。
 *
 * ## 范围（刻意划得很小）
 *
 * 只有两样东西进沙箱：**终端**和 **AI 的 bash 命令**（都通过 `libdsh-sandbox-shell.so`
 * → `libdsh-proot.so`）。Flutter、libnode、插件系统、手机助手继续跑原生 Android ——
 * 不搬 DSH 本体，也不做文件管理器/离线导入/多镜像。沙箱未就绪、未安装或
 * `ENABLED=0` 时启动垫片直接报错并以 127 退出，**不再回退** `/system/bin/sh`。
 *
 * ## 磁盘布局（`filesDir/sandbox/`）
 *
 * ```
 * rootfs/                最终 rootfs（解压 + 基础配置 + apt 工具）
 *   .dsh-base            解压与基础配置完成（有它就能跳过下载重试 apt）
 *   .dsh-tools           git/python 安装完成
 *   .dsh-ready           **唯一**的 ready 判据
 * rootfs.tmp/            解压中的临时树（成功后才替换 rootfs）
 * rootfs.tar.gz.part     下载中的压缩包
 * size.txt               占用大小缓存（避免每次 status 遍历 4 千多个文件）
 * ```
 *
 * ## 校验
 *
 * 下载后核对字节数与 SHA-256（值就是 Release v0.1.54 里那份文件的指纹）；
 * 不符直接删掉 `.part` 并报错。只用 `HttpURLConnection`：不引新依赖，手动跟 3xx
 * （GitHub release 资产会跳到 objects CDN）。
 *
 * ## 取消 / 重试
 *
 * 单线程 worker。取消置标志并断开连接/杀 PRoot；下载阶段删 `.part`，解压阶段删
 * `rootfs.tmp`，已解压的 `rootfs` 保留（`.dsh-base` 在就重试只重跑 apt，不重新下载）。
 */
object SandboxManager {
    private const val TAG = "DshSandbox"

    private const val SANDBOX_DIR_NAME = "sandbox"
    private const val ROOTFS_DIR_NAME = "rootfs"
    private const val ROOTFS_TMP_NAME = "rootfs.tmp"
    private const val PART_NAME = "rootfs.tar.gz.part"
    private const val SIZE_CACHE_NAME = "size.txt"

    const val BASE_MARKER = ".dsh-base"
    const val TOOLS_MARKER = ".dsh-tools"
    const val READY_MARKER = ".dsh-ready"

    /** Debian rootfs（stock `debian:bookworm-slim` arm64，bash/apt/dpkg/coreutils）。 */
    const val ROOTFS_URL =
        "https://github.com/TangkunNull/dsh-android/releases/download/v0.1.54/debian-bookworm-arm64.tar.gz"
    const val ROOTFS_BYTES = 28_311_376L
    const val ROOTFS_SHA256 =
        "4c5abe040b4359682ef08d021b5931e9445df58d56beffb40c10eb5b9dc5a9de"
    const val VERSION = "bookworm"

    const val PHASE_IDLE = "idle"
    const val PHASE_DOWNLOADING = "downloading"
    const val PHASE_EXTRACTING = "extracting"
    const val PHASE_INSTALLING = "installing"
    const val PHASE_READY = "ready"
    const val PHASE_FAILED = "failed"

    private const val CONNECT_TIMEOUT_MS = 30_000
    private const val READ_TIMEOUT_MS = 30_000
    private const val TOOLS_INSTALL_TIMEOUT_MS = 10 * 60 * 1000L
    private const val TAIL_LINES = 30

    /** remove 取消后等 worker 线程退出的上限；超时仍活着就放弃删除（安全失败）。 */
    private const val WORKER_JOIN_TIMEOUT_MS = 30_000L

    internal const val APT_COMMAND =
        "export DEBIAN_FRONTEND=noninteractive; " +
            // 上次 apt 被取消/中断时 dpkg 状态会留在半截，直接 install 会被
            // "dpkg was interrupted, you must manually run 'dpkg --configure -a'" 拒绝。
            // 先修复再装；两步都以 || true 结尾，避免修复无甚可做时阻断安装。
            "dpkg --configure -a >/dev/null 2>&1 || true; " +
            "apt-get -f install -y --no-install-recommends >/dev/null 2>&1 || true; " +
            "apt-get update && " +
            "apt-get install -y --no-install-recommends git python3 ca-certificates curl && " +
            "rm -rf /var/lib/apt/lists/*"

    @Volatile
    private var phase: String = PHASE_IDLE

    /** 0..100。解压阶段按已读压缩字节粗算；安装阶段停在 100。 */
    @Volatile
    private var progress: Int = 0

    @Volatile
    private var receivedBytes: Long = 0

    @Volatile
    private var totalBytes: Long = ROOTFS_BYTES

    /** 失败原因（中文，可直接显示）。成功/空闲时为 null。 */
    @Volatile
    private var error: String? = null

    @Volatile
    private var cancelRequested: Boolean = false

    @Volatile
    private var workerRunning: Boolean = false

    /** 当前 worker 线程引用：remove 取消后 join 它，确保删目录时 worker 已真正结束。 */
    @Volatile
    private var workerThread: Thread? = null

    /** remove 进行中：期间 install 一律拒绝，防止删到一半又被 worker 重建。 */
    @Volatile
    private var removing: Boolean = false

    @Volatile
    private var activeConnection: HttpURLConnection? = null

    @Volatile
    private var activeProcess: Process? = null

    /**
     * 状态跃迁锁。只保护字段读写与线程启动/取消，**绝不**在 join 或删目录期间持有：
     * worker 收尾要拿这把锁清 `workerRunning`，持锁等它就会死锁。
     */
    private val stateLock = Any()

    /** 串行化 remove：并发 remove 排队执行，不会出现两个删除互相穿插。 */
    private val removeLock = Any()

    // ── 路径 ────────────────────────────────────────────────────────────

    fun sandboxDir(context: Context): File = File(context.filesDir, SANDBOX_DIR_NAME)

    fun rootfsDir(context: Context): File = File(sandboxDir(context), ROOTFS_DIR_NAME)

    // ── 纯逻辑（可单测，不依赖 Android framework）────────────────────────

    /**
     * 把 Debian 默认 apt 源换到阿里云镜像。顺序必须**先长后短**：
     * 先换 `debian-security` 再换 `debian`，否则第二条会把 security 也吃掉。
     */
    internal fun rewriteAptSources(text: String): String =
        SandboxConfig.rewriteAptSources(text, SandboxConfig.MIRROR_ALIYUN)

    internal fun resolvConfText(): String =
        SandboxConfig.resolvConfText(SandboxConfig.DNS_DEFAULT)

    internal fun aptConfText(): String =
        "APT::Sandbox::User \"root\";\n" +
            "Acquire::Languages \"none\";\n"

    /**
     * `.dsh-ready` 是 ready 的唯一判据：marker 在 → 对外就是 ready（除非正在跑
     * 下载/解压/安装这类主动阶段）；marker 不在绝不允许报 ready（冷启动 phase
     * 变量初值是 idle，上次进程的 ready 不能只在内存里残留）。
     */
    internal fun phaseForStatus(readyMarker: Boolean, currentPhase: String): String = when {
        readyMarker && currentPhase != PHASE_DOWNLOADING &&
            currentPhase != PHASE_EXTRACTING && currentPhase != PHASE_INSTALLING -> PHASE_READY
        !readyMarker && currentPhase == PHASE_READY -> PHASE_IDLE
        else -> currentPhase
    }

    // ── 对外状态 / 动作 ──────────────────────────────────────────────────

    /** 通道 `sandboxStatus` 的回包。字段名就是 Dart 侧读的名字。 */
    fun status(context: Context): Map<String, Any> {
        val app = context.applicationContext
        val rootfs = rootfsDir(app)
        val readyMarker = File(rootfs, READY_MARKER).isFile
        val shownPhase = phaseForStatus(readyMarker, phase)
        val hasBase = readyMarker || File(rootfs, BASE_MARKER).isFile
        val size = if (hasBase) directorySizeCached(app, rootfs) else 0L
        return linkedMapOf(
            "available" to true,
            "ready" to readyMarker,
            "phase" to shownPhase,
            "progress" to (if (shownPhase == PHASE_READY) 100 else progress.coerceIn(0, 100)),
            "receivedBytes" to (if (shownPhase == PHASE_READY) ROOTFS_BYTES else receivedBytes),
            "totalBytes" to totalBytes,
            "error" to (error ?: ""),
            "rootfsPath" to rootfs.absolutePath,
            "sizeBytes" to size,
            "version" to VERSION,
        )
    }

    /**
     * 开始安装。**立刻返回**（后台线程）；已经在跑、正在删除或已经 ready 时幂等返回。
     * 返回是否真的启动了一个任务。
     *
     * worker 用独立 [Thread]（不是单线程 executor）：remove 要拿线程引用 join 到真正
     * 结束，而 executor 的队列/屏障没法保证「线程已死」。
     */
    fun install(context: Context): Boolean {
        val app = context.applicationContext
        val rootfs = rootfsDir(app)
        synchronized(stateLock) {
            if (removing) {
                Log.i(TAG, "install ignored: remove in progress")
                return false
            }
            if (File(rootfs, READY_MARKER).isFile) {
                Log.i(TAG, "install skipped: already ready")
                return false
            }
            if (workerRunning || isActive(phase)) {
                Log.i(TAG, "install ignored: already running")
                return false
            }
            cancelRequested = false
            error = null
            progress = 0
            receivedBytes = 0
            totalBytes = ROOTFS_BYTES
            val resume = File(rootfs, BASE_MARKER).isFile
            phase = if (resume) PHASE_INSTALLING else PHASE_DOWNLOADING
            workerRunning = true
            val thread = Thread({ runInstall(app) }, "dsh-sandbox")
            thread.isDaemon = true
            workerThread = thread
            try {
                thread.start()
            } catch (e: Exception) {
                workerThread = null
                workerRunning = false
                phase = PHASE_FAILED
                error = "无法启动安装线程：${e.message ?: e.javaClass.simpleName}"
                return false
            }
            return true
        }
    }

    /**
     * 取消安装。返回是否真的打断了一个在跑的任务。
     *
     * 置标志 + 断开下载连接 / 杀 PRoot，并把对外状态立即置回 idle（保留已解压
     * 的 rootfs）；临时文件由 worker 退出时清理。
     */
    fun cancel(): Boolean {
        synchronized(stateLock) {
            val active = workerRunning || isActive(phase)
            cancelRequested = true
            runCatching { activeConnection?.disconnect() }
            runCatching { activeProcess?.destroyForcibly() }
            if (active) {
                phase = PHASE_IDLE
                progress = 0
                receivedBytes = 0
                error = null
                return true
            }
            cancelRequested = false
            if (phase == PHASE_FAILED) {
                phase = PHASE_IDLE
                progress = 0
                receivedBytes = 0
                error = null
            }
            return false
        }
    }

    /**
     * 删除整个沙箱目录。
     *
     * 顺序是硬约束：
     *
     * 1. 置 `removing`（此后 `install` 一律拒绝，不会并发重建）并 `cancel()`；
     * 2. **不持锁** join worker 线程直到它真正结束（期间反复补杀连接/进程）；
     * 3. 线程结束后才递归删除（**不跟随**符号链接）。
     *
     * 线程 30 秒仍未退出时不删、返回 false（安全失败），绝不边写边删。
     * 返回目录是否确实已不存在。
     */
    fun remove(context: Context): Boolean {
        val app = context.applicationContext
        synchronized(removeLock) {
            synchronized(stateLock) { removing = true }
            try {
                cancel()

                val thread = workerThread
                if (thread != null && !awaitWorkerExit(thread)) {
                    Log.w(TAG, "remove: worker still alive after ${WORKER_JOIN_TIMEOUT_MS}ms, abort")
                    synchronized(stateLock) { removing = false }
                    return false
                }

                val dir = sandboxDir(app)
                val deleted = try {
                    deleteRecursively(dir)
                    true
                } catch (e: IOException) {
                    Log.w(TAG, "remove: delete failed: ${e.message}", e)
                    false
                }
                synchronized(stateLock) {
                    workerThread = null
                    if (deleted) {
                        phase = PHASE_IDLE
                        progress = 0
                        receivedBytes = 0
                        totalBytes = ROOTFS_BYTES
                        error = null
                        cancelRequested = false
                    }
                    removing = false
                }
                return deleted && !dir.exists() && !Files.isSymbolicLink(dir.toPath())
            } catch (e: Throwable) {
                // 任何意外都不能把 removing 留成 true，否则 install 永远被拒。
                synchronized(stateLock) { removing = false }
                throw e
            }
        }
    }

    /**
     * join 到 worker 线程结束；期间反复补杀连接/进程让它尽快退出。
     * 返回线程是否已结束（false = 超时仍活着）。
     */
    private fun awaitWorkerExit(thread: Thread): Boolean {
        val deadline = System.currentTimeMillis() + WORKER_JOIN_TIMEOUT_MS
        while (thread.isAlive) {
            runCatching { activeConnection?.disconnect() }
            runCatching { activeProcess?.destroyForcibly() }
            val remaining = deadline - System.currentTimeMillis()
            if (remaining <= 0) return false
            try {
                thread.join(minOf(remaining, 500L))
            } catch (e: InterruptedException) {
                Thread.currentThread().interrupt()
                return !thread.isAlive
            }
        }
        return true
    }

    // ── 后台安装流程 ─────────────────────────────────────────────────────

    private class CancelledException : IOException("已取消")

    private fun isActive(p: String): Boolean =
        p == PHASE_DOWNLOADING || p == PHASE_EXTRACTING || p == PHASE_INSTALLING

    private fun checkCancelled() {
        if (cancelRequested) throw CancelledException()
    }

    private fun runInstall(context: Context) {
        val sandbox = sandboxDir(context)
        val rootfs = File(sandbox, ROOTFS_DIR_NAME)
        val tmp = File(sandbox, ROOTFS_TMP_NAME)
        val part = File(sandbox, PART_NAME)
        try {
            // 线程刚起来就被取消（remove 先 cancel 再 join）：立刻退出，不碰目录。
            checkCancelled()
            if (!sandbox.isDirectory && !sandbox.mkdirs()) {
                throw IOException("建不了沙箱目录：${sandbox.absolutePath}")
            }
            File(context.filesDir, "tmp").mkdirs()

            val baseAlready = File(rootfs, BASE_MARKER).isFile
            if (!baseAlready) {
                // 1) 下载 + 校验
                phase = PHASE_DOWNLOADING
                progress = 0
                receivedBytes = 0
                totalBytes = ROOTFS_BYTES
                download(part)
                checkCancelled()
                verifyDownload(part)
                checkCancelled()

                // 2) 解压到 rootfs.tmp 并做基础配置
                phase = PHASE_EXTRACTING
                progress = 0
                deleteRecursively(tmp)
                if (!tmp.isDirectory && !tmp.mkdirs()) {
                    throw IOException("解压失败：无法创建 ${tmp.absolutePath}")
                }
                val compressedBytes = part.length()
                try {
                    FileInputStream(part).use { fis ->
                        SandboxTar.extract(
                            gzip = fis,
                            compressedBytes = compressedBytes,
                            destRoot = tmp,
                            ops = SandboxTar.DefaultOps(),
                            onProgress = { read ->
                                if (compressedBytes > 0) {
                                    progress = ((read * 100) / compressedBytes).toInt().coerceIn(0, 100)
                                }
                            },
                            isCancelled = { cancelRequested },
                        )
                    }
                } catch (e: Throwable) {
                    if (cancelRequested) throw CancelledException()
                    throw IOException("解压失败：${e.message ?: e.javaClass.simpleName}", e)
                }
                checkCancelled()
                ensureBasicConfig(context, tmp)
                checkCancelled()

                // 3) 原子替换 rootfs（旧树先删再 rename）
                deleteRecursively(rootfs)
                if (!tmp.renameTo(rootfs)) {
                    throw IOException("解压失败：无法把 ${tmp.absolutePath} 移到 ${rootfs.absolutePath}")
                }
                runCatching { part.delete() }
                progress = 100
            } else {
                // 重试：rootfs 已解压过，重跑幂等的基础配置，再装 apt 工具。
                ensureBasicConfig(context, rootfs)
                progress = 100
            }

            checkCancelled()
            phase = PHASE_INSTALLING
            progress = 100
            installTools(context, rootfs)
            checkCancelled()

            val git = File(rootfs, "usr/bin/git")
            val python = File(rootfs, "usr/bin/python3")
            if (!git.isFile || !python.isFile) {
                throw IOException("安装 git / Python 失败：缺少 /usr/bin/git 或 /usr/bin/python3（检查网络后重试）")
            }
            // ready 之前按当前沙箱配置再应用一次（DNS / apt 源 / 时区），覆盖
            // 下载解压期间用户可能在设置页改过的选择。失败只记日志：配置本身
            // 仍然保存在 filesDir，不影响 ready 标记。
            runCatching { SandboxConfig.applyToRootfs(rootfs, SandboxConfig.readConfig(context)) }
                .onSuccess { warnings ->
                    if (warnings.isNotEmpty()) {
                        Log.w(TAG, "apply sandbox config warnings: ${warnings.joinToString("；")}")
                    }
                }
                .onFailure { Log.w(TAG, "apply sandbox config failed: ${it.message}", it) }
            try {
                File(rootfs, TOOLS_MARKER).writeText("")
                File(rootfs, READY_MARKER).writeText("")
                val size = directorySize(rootfs)
                if (size > 0) File(sandbox, SIZE_CACHE_NAME).writeText(size.toString())
            } catch (e: IOException) {
                throw IOException("安装 git / Python 失败：无法写入完成标记（${e.message ?: e.javaClass.simpleName}）", e)
            }
            runCatching { part.delete() }
            phase = PHASE_READY
            progress = 100
            receivedBytes = ROOTFS_BYTES
            totalBytes = ROOTFS_BYTES
            error = null
            Log.i(TAG, "sandbox ready root=${rootfs.absolutePath}")
        } catch (e: CancelledException) {
            Log.i(TAG, "install cancelled")
            runCatching { part.delete() }
            runCatching { deleteRecursively(tmp) }
            phase = PHASE_IDLE
            progress = 0
            receivedBytes = 0
            error = null
        } catch (e: Throwable) {
            // 取消可能发生在任何一步的窗口里（包括 apt 进程刚被 kill、退出码非 0
            // 恰好在检查取消标志之前返回）：只要 cancelRequested 在，就按取消收尾，
            // 不能把「用户取消」报成安装失败。
            if (cancelRequested) {
                Log.i(TAG, "install cancelled during ${e.javaClass.simpleName}")
                runCatching { part.delete() }
                runCatching { deleteRecursively(tmp) }
                phase = PHASE_IDLE
                progress = 0
                receivedBytes = 0
                error = null
            } else {
                Log.w(TAG, "install failed", e)
                runCatching { deleteRecursively(tmp) }
                runCatching { if (!File(rootfs, BASE_MARKER).isFile) part.delete() }
                phase = PHASE_FAILED
                error = e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName
            }
        } finally {
            synchronized(stateLock) {
                workerRunning = false
                cancelRequested = false
                if (workerThread === Thread.currentThread()) workerThread = null
            }
        }
    }

    // ── 下载 / 校验 ──────────────────────────────────────────────────────

    private fun download(dest: File) {
        val connection = openConnection(ROOTFS_URL)
        activeConnection = connection
        try {
            val declared = connection.contentLengthLong
            totalBytes = if (declared > 0) declared else ROOTFS_BYTES
            var got = 0L
            FileOutputStream(dest).use { out ->
                connection.inputStream.use { input ->
                    val buffer = ByteArray(8 * 1024)
                    while (true) {
                        if (cancelRequested) throw CancelledException()
                        val n = try {
                            input.read(buffer)
                        } catch (e: IOException) {
                            if (cancelRequested) throw CancelledException()
                            throw IOException("下载失败：${e.message ?: e.javaClass.simpleName}", e)
                        }
                        if (n < 0) break
                        out.write(buffer, 0, n)
                        got += n
                        receivedBytes = got
                        progress = if (totalBytes > 0) {
                            ((got * 100) / totalBytes).toInt().coerceIn(0, 100)
                        } else {
                            0
                        }
                    }
                }
                out.flush()
                out.fd.sync()
            }
            if (got == 0L) throw IOException("下载失败：下载到 0 字节")
        } catch (e: CancelledException) {
            throw e
        } catch (e: IOException) {
            val msg = e.message ?: e.javaClass.simpleName
            if (msg.startsWith("下载失败") || msg == "已取消") throw e
            throw IOException("下载失败：$msg", e)
        } finally {
            activeConnection = null
            runCatching { connection.disconnect() }
        }
    }

    private fun openConnection(url: String): HttpURLConnection {
        var current = url
        for (hop in 0 until 5) {
            if (cancelRequested) {
                activeConnection = null
                throw CancelledException()
            }
            val conn = (URL(current).openConnection() as HttpURLConnection).apply {
                connectTimeout = CONNECT_TIMEOUT_MS
                readTimeout = READ_TIMEOUT_MS
                instanceFollowRedirects = false
                requestMethod = "GET"
                setRequestProperty("User-Agent", "dsh-android/sandbox-installer")
                setRequestProperty("Accept", "application/octet-stream")
            }
            // 先挂上 activeConnection：取消时即使还在 connect 也能断开。
            activeConnection = conn
            val code = try {
                conn.responseCode
            } catch (e: IOException) {
                if (cancelRequested) {
                    runCatching { conn.disconnect() }
                    if (activeConnection === conn) activeConnection = null
                    throw CancelledException()
                }
                conn.disconnect()
                throw IOException("下载失败：${e.message ?: e.javaClass.simpleName}", e)
            }
            if (code in 300..399) {
                val location = conn.getHeaderField("Location")
                conn.disconnect()
                if (location.isNullOrEmpty()) throw IOException("下载失败：HTTP $code 但没有 Location")
                current = if (location.startsWith("http")) {
                    location
                } else {
                    URL(URL(current), location).toString()
                }
                continue
            }
            if (code != HttpURLConnection.HTTP_OK) {
                conn.disconnect()
                throw IOException("下载失败：服务器返回 HTTP $code")
            }
            return conn
        }
        throw IOException("下载失败：重定向次数过多")
    }

    private fun verifyDownload(file: File) {
        if (!file.isFile) throw IOException("下载失败：没有下载到文件")
        val length = file.length()
        if (length != ROOTFS_BYTES) {
            runCatching { file.delete() }
            throw IOException("下载失败：大小不符（期望 $ROOTFS_BYTES 字节，实际 $length 字节）")
        }
        val digest = MessageDigest.getInstance("SHA-256")
        var hashed = 0L
        file.inputStream().use { input ->
            val buffer = ByteArray(64 * 1024)
            while (true) {
                checkCancelled()
                val n = input.read(buffer)
                if (n < 0) break
                digest.update(buffer, 0, n)
                hashed += n
                progress = ((hashed * 100) / ROOTFS_BYTES).toInt().coerceIn(0, 100)
            }
        }
        val actual = digest.digest().joinToString("") { b ->
            "%02x".format(b.toInt() and 0xFF)
        }
        if (!actual.equals(ROOTFS_SHA256, ignoreCase = true)) {
            runCatching { file.delete() }
            throw IOException("下载失败：SHA-256 校验不符（实际 $actual）")
        }
    }

    // ── 基础配置 / 工具安装 ───────────────────────────────────────────────

    private fun ensureBasicConfig(context: Context, rootfs: File) {
        try {
            val cfg = SandboxConfig.readConfig(context)
            val etc = File(rootfs, "etc")
            if (!etc.isDirectory && !etc.mkdirs()) {
                throw IOException("缺少 etc 目录且无法创建")
            }
            File(etc, "resolv.conf").writeText(SandboxConfig.resolvConfText(cfg.dns))
            val sources = File(etc, "apt/sources.list.d/debian.sources")
            if (sources.isFile) {
                val rewritten = SandboxConfig.rewriteAptSources(sources.readText(), cfg.aptMirror)
                sources.writeText(rewritten)
            }
            val aptConfDir = File(etc, "apt/apt.conf.d")
            if (!aptConfDir.isDirectory && !aptConfDir.mkdirs()) {
                throw IOException("无法创建 etc/apt/apt.conf.d")
            }
            File(aptConfDir, "99-dsh-sandbox").writeText(aptConfText())
            val guestRoot = File(rootfs, "root")
            if (!guestRoot.isDirectory && !guestRoot.mkdirs()) {
                throw IOException("无法创建 /root")
            }
            File(rootfs, BASE_MARKER).writeText("")
        } catch (e: IOException) {
            throw IOException("基础配置失败：${e.message ?: e.javaClass.simpleName}", e)
        }
    }

    private fun installTools(context: Context, rootfs: File) {
        val git = File(rootfs, "usr/bin/git")
        val python = File(rootfs, "usr/bin/python3")
        if (File(rootfs, TOOLS_MARKER).isFile && git.isFile && python.isFile) {
            Log.i(TAG, "tools already present")
            return
        }
        val nativeDir = context.applicationInfo.nativeLibraryDir?.takeIf { it.isNotEmpty() }
            ?: throw IOException("安装 git / Python 失败：nativeLibraryDir 不可用（检查网络后重试）")
        val proot = File(nativeDir, "libdsh-proot.so")
        val loader = File(nativeDir, "libdsh-proot-loader.so")
        if (!proot.isFile) {
            throw IOException("安装 git / Python 失败：缺少 libdsh-proot.so（检查网络后重试）")
        }
        if (!loader.isFile) {
            throw IOException("安装 git / Python 失败：缺少 libdsh-proot-loader.so（检查网络后重试）")
        }
        val tmpDir = File(context.filesDir, "tmp").apply { mkdirs() }
        val command = listOf(
            proot.absolutePath,
            "--kill-on-exit",
            "--root-id",
            "--rootfs=${rootfs.absolutePath}",
            "--bind=/dev",
            "--bind=/proc",
            "--bind=/sys",
            "--cwd=/root",
            "/bin/bash",
            "-c",
            APT_COMMAND,
        )
        val builder = ProcessBuilder(command).redirectErrorStream(true)
        val env = builder.environment()
        env["LD_LIBRARY_PATH"] = nativeDir
        env["PROOT_LOADER"] = loader.absolutePath
        env["PROOT_TMP_DIR"] = tmpDir.absolutePath
        env["TMPDIR"] = tmpDir.absolutePath
        env["HOME"] = "/root"
        env["PATH"] = "/usr/sbin:/usr/bin:/sbin:/bin"

        val process = try {
            builder.start()
        } catch (e: IOException) {
            throw IOException(
                "安装 git / Python 失败：无法启动 PRoot（${e.message ?: e.javaClass.simpleName}）",
                e,
            )
        }
        activeProcess = process

        // apt 输出可能很多；只保留最后 ~30 行用于失败原因，但必须持续读走管道。
        val tail = ArrayDeque<String>()
        val reader = Thread({
            try {
                process.inputStream.bufferedReader().use { reader ->
                    while (true) {
                        val line = reader.readLine() ?: break
                        synchronized(tail) {
                            tail.addLast(line)
                            while (tail.size > TAIL_LINES) tail.removeFirst()
                        }
                    }
                }
            } catch (_: IOException) {
                // 进程被取消/杀掉时管道会断，正常。
            }
        }, "dsh-sandbox-apt-tail").apply {
            isDaemon = true
            start()
        }

        val deadline = System.currentTimeMillis() + TOOLS_INSTALL_TIMEOUT_MS
        try {
            while (true) {
                if (cancelRequested) {
                    process.destroyForcibly()
                    throw CancelledException()
                }
                val finished = try {
                    process.waitFor(500, TimeUnit.MILLISECONDS)
                } catch (e: InterruptedException) {
                    process.destroyForcibly()
                    Thread.currentThread().interrupt()
                    throw IOException("安装 git / Python 失败：被中断（检查网络后重试）")
                }
                if (finished) break
                if (System.currentTimeMillis() > deadline) {
                    process.destroyForcibly()
                    throw IOException("安装 git / Python 失败：超时（10 分钟，检查网络后重试）")
                }
            }
            if (cancelRequested) {
                process.destroyForcibly()
                throw CancelledException()
            }
            val code = process.exitValue()
            runCatching { reader.join(1000) }
            if (code != 0) {
                val last = synchronized(tail) {
                    tail.lastOrNull { it.isNotBlank() } ?: tail.lastOrNull() ?: ""
                }.trim().take(300)
                throw IOException(
                    "安装 git / Python 失败：${last.ifBlank { "apt 退出码 $code" }}（检查网络后重试）",
                )
            }
        } finally {
            if (activeProcess === process) activeProcess = null
            if (process.isAlive) runCatching { process.destroyForcibly() }
        }
    }

    // ── 占用大小缓存 ──────────────────────────────────────────────────────

    private fun directorySizeCached(context: Context, rootfs: File): Long {
        val cache = File(sandboxDir(context), SIZE_CACHE_NAME)
        if (cache.isFile) {
            val cached = cache.readText().trim().toLongOrNull()
            if (cached != null && cached >= 0) return cached
        }
        if (!rootfs.isDirectory) return 0L
        val size = directorySize(rootfs)
        if (size > 0) {
            runCatching {
                cache.parentFile?.mkdirs()
                cache.writeText(size.toString())
            }
        }
        return size
    }

    /** 目录字节数：只统计普通文件，**不跟随**符号链接（Debian rootfs 绝对链接多）。 */
    private fun directorySize(root: File): Long {
        var total = 0L
        try {
            Files.walkFileTree(
                root.toPath(),
                object : SimpleFileVisitor<Path>() {
                    override fun visitFile(file: Path, attrs: BasicFileAttributes): FileVisitResult {
                        if (!attrs.isSymbolicLink && attrs.isRegularFile) total += attrs.size()
                        return FileVisitResult.CONTINUE
                    }

                    override fun visitFileFailed(file: Path, exc: IOException): FileVisitResult =
                        FileVisitResult.CONTINUE
                },
            )
        } catch (e: IOException) {
            Log.w(TAG, "directorySize(${root.absolutePath}) failed: ${e.message}")
        }
        return total
    }

    /**
     * 递归删除，**绝不跟随符号链接**：rootfs 里 `/bin -> usr/bin` 之类的链接一旦
     * 跟着进去，删的就是 rootfs 自己或更糟的东西。
     */
    private fun deleteRecursively(target: File) {
        val path = target.toPath()
        if (!Files.exists(path, LinkOption.NOFOLLOW_LINKS)) return
        Files.walkFileTree(
            path,
            object : SimpleFileVisitor<Path>() {
                override fun visitFile(file: Path, attrs: BasicFileAttributes): FileVisitResult {
                    Files.deleteIfExists(file)
                    return FileVisitResult.CONTINUE
                }

                override fun postVisitDirectory(dir: Path, exc: IOException?): FileVisitResult {
                    if (exc != null) throw exc
                    Files.deleteIfExists(dir)
                    return FileVisitResult.CONTINUE
                }

                override fun visitFileFailed(file: Path, exc: IOException): FileVisitResult {
                    // 权限/占用导致子项删不掉时如实抛出，由调用方报「删除失败」。
                    throw exc
                }
            },
        )
    }
}
