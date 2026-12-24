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
 * ## 分阶段安装（0.1.60 起）
 *
 * 「安装 Linux 沙箱」不再是一条把 git/python 一口气塞进一个大 `apt-get install`
 * 的黑盒命令（那样卡住就只剩一个转圈，用户既看不到进度也停不下来）。现在拆成：
 *
 * ```
 * idle → downloading → extracting → preparing → ready_base
 *                                                  ↓ (startInstall)
 *                                              installing → ready
 * ```
 *
 * * `preparing`：跑 `apt-get update`（带 Acquire 超时/重试）→ `apt-cache madison`
 *   读六个组件的可用版本 → 写 `catalog.json`（版本目录）。
 * * `ready_base`：基础 rootfs 解压 + 基础配置 + apt 索引 + 版本目录都就绪，
 *   **还没装任何软件**。UI 据此列出「软件 + 版本」让用户勾选。
 * * `installing`：`startInstall(selections)` 逐个软件用**独立 PRoot 进程**装
 *   （单项 180 秒超时、可取消、失败即隔离到该项并停止后续项）。
 * * `ready`：所选软件全部安装成功，`.dsh-ready` 写入。
 *
 * 旧入口 [install] 保持「一键下载安装」语义：内部走同一条状态机（prepare 之后按
 * 默认选六个组件的最新版本），所以 BootScreen / 设置页 / 旧测试不用改语义。
 *
 * ## 磁盘布局（`filesDir/sandbox/`）
 *
 * ```
 * rootfs/                最终 rootfs（解压 + 基础配置 + 已装软件 + apt 列表）
 *   .dsh-base            解压与基础配置完成（有它就能跳过下载重试）
 *   .dsh-tools           git/python 等软件安装完成（兼容旧标记）
 *   .dsh-ready           **唯一**的 ready 判据
 * rootfs.tmp/            解压中的临时树（成功后才替换 rootfs）
 * rootfs.tar.gz.part     下载中的压缩包
 * size.txt               占用大小缓存（避免每次 status 遍历 4 千多个文件）
 * apt.ready              apt 索引 + 版本目录就绪（与 catalog.json 一起失效）
 * catalog.json           `{"packages":[{"id","title","versions":[...]},...]}`
 * ```
 *
 * `apt.ready` 与 `catalog.json` 刻意放在 rootfs **之外**：它们描述的是「apt 索引
 * 这份快照」，和 rootfs 里的 `/var/lib/apt/lists` 是一对；放同一层则删沙箱目录
 * （[remove] 递归删整个 `sandbox/`）时必然一并清掉，不会出现「目录删了标记还在」。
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
 * `rootfs.tmp`。取消的收尾阶段按磁盘上真实存在的标记决定（已 ready → `ready`；
 * 基础已解压 → `ready_base`；否则 `idle`），所以「逐个装软件时取消」不会把已经
 * 装好的软件算成失败，也不会误写 `.dsh-ready`。
 */
object SandboxManager {
    private const val TAG = "DshSandbox"

    private const val SANDBOX_DIR_NAME = "sandbox"
    private const val ROOTFS_DIR_NAME = "rootfs"
    private const val ROOTFS_TMP_NAME = "rootfs.tmp"
    private const val PART_NAME = "rootfs.tar.gz.part"
    private const val SIZE_CACHE_NAME = "size.txt"
    private const val CATALOG_FILE_NAME = "catalog.json"
    private const val APT_MARKER_NAME = "apt.ready"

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

    // ── 阶段 ────────────────────────────────────────────────────────────

    const val PHASE_IDLE = "idle"
    const val PHASE_DOWNLOADING = "downloading"
    const val PHASE_EXTRACTING = "extracting"
    const val PHASE_PREPARING = "preparing"
    const val PHASE_READY_BASE = "ready_base"
    const val PHASE_INSTALLING = "installing"
    const val PHASE_READY = "ready"
    const val PHASE_FAILED = "failed"

    // ── 单个软件的安装阶段 ───────────────────────────────────────────────

    const val PKG_PENDING = "pending"
    const val PKG_INSTALLING = "installing"
    const val PKG_DONE = "done"
    const val PKG_FAILED = "failed"

    /** 安装全部成功后的 detail 文案。 */
    const val DETAIL_DONE = "安装完成"

    // ── 组件表（唯一事实来源，Dart 侧只同步标题）──────────────────────────

    /**
     * 可选装的软件。**固定顺序**就是 UI 里每次出现的顺序，也是 `catalog.json`
     * 与 `apt-cache madison` 解析结果的顺序 —— 新增/删改只改这里。
     */
    data class Pkg(val id: String, val title: String)

    val PACKAGES: List<Pkg> = listOf(
        Pkg("python3", "Python 3"),
        Pkg("git", "Git"),
        Pkg("curl", "curl"),
        Pkg("openssl", "OpenSSL"),
        Pkg("ca-certificates", "CA 证书"),
        Pkg("nano", "Nano 编辑器"),
    )

    private val PACKAGE_IDS: Set<String> = PACKAGES.map { it.id }.toSet()

    /** 装完该软件后应当存在的可执行文件（`ca-certificates` 无二进制，不校验）。 */
    private val PACKAGE_BINARIES: Map<String, String> = mapOf(
        "python3" to "usr/bin/python3",
        "git" to "usr/bin/git",
        "curl" to "usr/bin/curl",
        "openssl" to "usr/bin/openssl",
        "nano" to "usr/bin/nano",
    )

    /** 软件版本的可用字符白名单；也是防 shell 注入的唯一闸门。 */
    private val SAFE_TOKEN = Regex("^[A-Za-z0-9.+:~_-]+$")

    private const val DETAIL_MAX = 200
    private const val TAIL_LINES = 30
    private const val MAX_OUTPUT_CHARS = 64 * 1024

    // ── 超时 ────────────────────────────────────────────────────────────

    private const val CONNECT_TIMEOUT_MS = 30_000
    private const val READ_TIMEOUT_MS = 30_000
    private const val APT_UPDATE_TIMEOUT_MS = 180_000L
    private const val APT_CATALOG_TIMEOUT_MS = 60_000L
    private const val PREFLIGHT_TIMEOUT_MS = 120_000L
    private const val SINGLE_PKG_TIMEOUT_MS = 180_000L

    /** remove 取消后等 worker 线程退出的上限；超时仍活着就放弃删除（安全失败）。 */
    private const val WORKER_JOIN_TIMEOUT_MS = 30_000L

    // ── apt 命令（`internal` 供 JVM 单测断言）────────────────────────────

    /** apt 的网络超时与重试：手机网络差时别无限等，也别一次失败就放弃。 */
    internal const val APT_ACQUIRE_OPTIONS =
        "-o Acquire::http::Timeout=20 -o Acquire::https::Timeout=20 -o Acquire::Retries=2"

    /**
     * preflight：上次 apt 被取消/中断时 dpkg 状态会留在半截，直接 install 会被
     * "dpkg was interrupted, you must manually run 'dpkg --configure -a'" 拒绝。
     * 两步都以 `|| true` 结尾（**不要** `set -e`）：修复无甚可做时不能阻断安装。
     */
    internal const val APT_PREFLIGHT_COMMAND =
        "export DEBIAN_FRONTEND=noninteractive; " +
            "dpkg --configure -a >/dev/null 2>&1 || true; " +
            "apt-get -f install -y --no-install-recommends >/dev/null 2>&1 || true"

    /**
     * 更新 apt 索引。**刻意不删** `/var/lib/apt/lists` 下的文件：后面的
     * `apt-cache madison` 与逐项 install 都要用它；清掉就得每次重跑 update。
     */
    internal const val APT_UPDATE_COMMAND =
        "export DEBIAN_FRONTEND=noninteractive; apt-get update $APT_ACQUIRE_OPTIONS"

    /** 读六个组件的可选版本（输出每行是 `pkg | version | repo`）。 */
    internal fun aptCatalogCommand(): String =
        "export DEBIAN_FRONTEND=noninteractive; apt-cache madison " +
            PACKAGES.joinToString(" ") { it.id }

    /** 单个软件的安装命令；`spec` 是 `id` 或 `id=version`。 */
    internal fun aptInstallCommand(spec: String): String =
        "export DEBIAN_FRONTEND=noninteractive; " +
            "apt-get install -y --no-install-recommends --allow-downgrades " +
            "$APT_ACQUIRE_OPTIONS $spec"

    // ── 内存状态 ────────────────────────────────────────────────────────

    @Volatile
    private var phase: String = PHASE_IDLE

    /** 0..100：下载/解压按已读字节粗算；preparing/安装按阶段推进。 */
    @Volatile
    private var progress: Int = 0

    @Volatile
    private var receivedBytes: Long = 0

    @Volatile
    private var totalBytes: Long = ROOTFS_BYTES

    /** 失败原因（中文，可直接显示）。成功/空闲时为 null。 */
    @Volatile
    private var error: String? = null

    /** 当前正在干的最后一行动态文案（apt 输出末行，trim ≤200 字）。空闲空串。 */
    @Volatile
    private var detail: String = ""

    /** 当前/上次所选软件的逐项进度；未选过时空列表。 */
    @Volatile
    private var packageProgress: List<PkgProgress> = emptyList()

    /** id → 选定 version（空串 = 最新）。未选过时空 map。 */
    @Volatile
    private var selected: Map<String, String> = emptyMap()

    @Volatile
    private var cancelRequested: Boolean = false

    @Volatile
    private var workerRunning: Boolean = false

    /** 当前 worker 线程引用：remove 取消后 join 它，确保删目录时 worker 已真正结束。 */
    @Volatile
    private var workerThread: Thread? = null

    /** remove 进行中：期间 install/prepare 一律拒绝，防止删到一半又被 worker 重建。 */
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

    /** 逐项安装阶段（通道 `packages` 数组的元素）。 */
    data class PkgProgress(
        val id: String,
        val name: String,
        val phase: String,
        val detail: String,
    ) {
        fun toMap(): Map<String, Any> = linkedMapOf(
            "id" to id,
            "name" to name,
            "phase" to phase,
            "detail" to detail,
        )
    }

    /** 版本目录里的一项（`catalog.json` 的数组元素）。 */
    data class CatalogPkg(
        val id: String,
        val title: String,
        val versions: List<String>,
    ) {
        fun toMap(): Map<String, Any> = linkedMapOf(
            "id" to id,
            "title" to title,
            "versions" to versions,
        )
    }

    /** [validateSelections] 的结果：通过时 [selections] 是规范化后的 map。 */
    internal data class SelectionCheck(
        val ok: Boolean,
        val selections: Map<String, String>,
        val error: String,
    )

    /** 逐项安装失败（携带已拼好的中文原因，直接成为 status 的 error）。 */
    private class InstallFailedException(message: String) : IOException(message)

    private enum class TaskKind { PREPARE, INSTALL, AUTO }

    // ── 路径 ────────────────────────────────────────────────────────────

    fun sandboxDir(context: Context): File = File(context.filesDir, SANDBOX_DIR_NAME)

    fun rootfsDir(context: Context): File = File(sandboxDir(context), ROOTFS_DIR_NAME)

    /** 版本目录文件（`filesDir/sandbox/catalog.json`）。 */
    fun catalogFile(context: Context): File = File(sandboxDir(context), CATALOG_FILE_NAME)

    /** apt 索引 + 版本目录就绪标记（`filesDir/sandbox/apt.ready`）。 */
    fun aptMarkerFile(context: Context): File = File(sandboxDir(context), APT_MARKER_NAME)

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

    /** 组件 id → 显示标题；未知 id 原样返回（不会抛）。 */
    fun packageTitle(id: String): String =
        PACKAGES.firstOrNull { it.id == id }?.title ?: id

    /** 默认选择：六个组件的最新版（空串 = 不指定版本）。 */
    internal fun defaultSelections(): Map<String, String> {
        val map = LinkedHashMap<String, String>()
        for (pkg in PACKAGES) map[pkg.id] = ""
        return map
    }

    internal fun isActivePhase(currentPhase: String): Boolean =
        currentPhase == PHASE_DOWNLOADING || currentPhase == PHASE_EXTRACTING ||
            currentPhase == PHASE_PREPARING || currentPhase == PHASE_INSTALLING

    /**
     * `.dsh-ready` 是 ready 的唯一判据：marker 在 → 对外就是 ready（除非正在跑
     * 下载/解压/准备/安装这类主动阶段）；marker 不在绝不允许报 ready（冷启动 phase
     * 变量初值是 idle，上次进程的 ready 不能只在内存里残留）。
     */
    internal fun phaseForStatus(readyMarker: Boolean, currentPhase: String): String = when {
        readyMarker && !isActivePhase(currentPhase) -> PHASE_READY
        !readyMarker && currentPhase == PHASE_READY -> PHASE_IDLE
        else -> currentPhase
    }

    /** 版本字符串白名单校验（`3.11.2-1+b1`、`1:2.39.5-0+deb12u1` 都合法）。 */
    internal fun isValidToken(text: String): Boolean = SAFE_TOKEN.matches(text)

    /** apt 输出的动态文案：trim 后截断到 [DETAIL_MAX] 字。 */
    internal fun tailOf(line: String): String = line.trim().take(DETAIL_MAX)

    /**
     * 解析 `apt-cache madison python3 git ...` 的输出，按 [PACKAGES] 的固定顺序
     * 返回六个包各自去重、保序（最新在前）的版本列表。
     *
     * 每行形如 ` python3 | 3.11.2-1+b1 | http://mirrors.aliyun.com/debian bookworm/main arm64 Packages`；
     * 空行、字段不足、包名不认识、版本号含非法字符的行一律跳过（不抛）。
     */
    internal fun parseMadison(output: String): List<CatalogPkg> {
        val found = HashMap<String, MutableList<String>>()
        for (raw in output.lineSequence()) {
            val parts = raw.split('|')
            if (parts.size < 3) continue
            val id = parts[0].trim()
            if (!PACKAGE_IDS.contains(id)) continue
            val version = parts[1].trim()
            if (version.isEmpty() || !isValidToken(version)) continue
            val list = found.getOrPut(id) { ArrayList() }
            if (!list.contains(version)) list.add(version)
        }
        return PACKAGES.map { pkg ->
            CatalogPkg(pkg.id, pkg.title, (found[pkg.id] ?: emptyList()).toList())
        }
    }

    /** 版本目录的 JSON 文本（手写序列化：不依赖 org.json，JVM 单测可直接跑）。 */
    internal fun catalogToJson(pkgs: List<CatalogPkg>): String = buildString {
        append("{\n  \"packages\": [\n")
        pkgs.forEachIndexed { index, pkg ->
            append("    {\"id\": \"").append(escapeJson(pkg.id))
            append("\", \"title\": \"").append(escapeJson(pkg.title))
            append("\", \"versions\": [")
            append(pkg.versions.joinToString(", ") { "\"${escapeJson(it)}\"" })
            append("]}")
            if (index < pkgs.lastIndex) append(",")
            append("\n")
        }
        append("  ]\n}\n")
    }

    /** 解析 `catalog.json`。空/坏文本 → 空列表（调用方按「没准备好」处理，不抛）。 */
    internal fun parseCatalogJson(text: String): List<CatalogPkg> {
        if (text.isBlank()) return emptyList()
        val out = LinkedHashMap<String, CatalogPkg>()
        for (match in OBJECT_REGEX.findAll(text)) {
            val obj = match.value
            val id = ID_REGEX.find(obj)?.groupValues?.get(1)?.trim()
                ?.takeIf { it.isNotEmpty() } ?: continue
            val titleRaw = TITLE_REGEX.find(obj)?.groupValues?.get(1)?.trim().orEmpty()
            val title = if (titleRaw.isEmpty()) packageTitle(id) else titleRaw
            val versionsRaw = VERSIONS_REGEX.find(obj)?.groupValues?.get(1) ?: ""
            val versions = ArrayList<String>()
            for (vm in QUOTED_REGEX.findAll(versionsRaw)) {
                val version = vm.groupValues[1].trim()
                if (version.isEmpty() || !isValidToken(version)) continue
                if (!versions.contains(version)) versions.add(version)
            }
            out[id] = CatalogPkg(id, title, versions)
        }
        return out.values.toList()
    }

    /**
     * 校验 `startInstall` 的 selections。
     *
     * 规则：至少 1 项；id 必须在组件表里；version 允许空串（= 最新）或必须命中
     * [catalog] 里该包的版本列表；不能含 shell 特殊字符（白名单）。
     * 返回规范化（trim 过）的 selections，保持传入顺序。
     */
    internal fun validateSelections(
        raw: Map<String, String>?,
        catalog: Map<String, List<String>>,
    ): SelectionCheck {
        if (raw.isNullOrEmpty()) {
            return SelectionCheck(false, emptyMap(), "请至少选择一个要安装的软件")
        }
        val out = LinkedHashMap<String, String>()
        for ((rawId, rawVersion) in raw) {
            val id = rawId.trim()
            if (!PACKAGE_IDS.contains(id)) {
                return SelectionCheck(false, emptyMap(), "未知的软件：$rawId")
            }
            val version = rawVersion.trim()
            if (version.isNotEmpty()) {
                if (!isValidToken(version)) {
                    return SelectionCheck(false, emptyMap(), "版本号含非法字符：$version")
                }
                val available = catalog[id] ?: emptyList()
                if (available.isEmpty()) {
                    return SelectionCheck(
                        false,
                        emptyMap(),
                        "「${packageTitle(id)}」在当前软件源里没有可用版本",
                    )
                }
                if (!available.contains(version)) {
                    return SelectionCheck(
                        false,
                        emptyMap(),
                        "「${packageTitle(id)}」没有版本 $version（请刷新版本列表）",
                    )
                }
            }
            out[id] = version
        }
        return SelectionCheck(true, out, "")
    }

    private fun escapeJson(text: String): String =
        text.replace("\\", "\\\\").replace("\"", "\\\"")

    private val OBJECT_REGEX = Regex("\\{[^{}]*\\}", RegexOption.DOT_MATCHES_ALL)
    private val ID_REGEX = Regex("\"id\"\\s*:\\s*\"([^\"]*)\"")
    private val TITLE_REGEX = Regex("\"title\"\\s*:\\s*\"([^\"]*)\"")
    private val VERSIONS_REGEX = Regex("\"versions\"\\s*:\\s*\\[([^]]*)]")
    private val QUOTED_REGEX = Regex("\"([^\"]*)\"")

    // ── 对外状态 / 动作 ──────────────────────────────────────────────────

    /** 通道 `sandboxStatus` 的回包。字段名就是 Dart 侧读的名字。 */
    fun status(context: Context): Map<String, Any> {
        val app = context.applicationContext ?: context
        val rootfs = rootfsDir(app)
        val readyMarker = File(rootfs, READY_MARKER).isFile
        val hasBase = readyMarker || File(rootfs, BASE_MARKER).isFile
        val catalogOk = catalogReady(app)
        var shownPhase = phaseForStatus(readyMarker, phase)
        // 冷启动（进程重建后内存 phase 是 idle）但磁盘上基础已解压 + 目录已就绪：
        // 对外就是 ready_base —— 安装页据此直接列出软件选择，不必等 prepare()。
        if (shownPhase == PHASE_IDLE && hasBase && catalogOk) shownPhase = PHASE_READY_BASE
        val size = if (hasBase) directorySizeCached(app, rootfs) else 0L
        val settled = shownPhase == PHASE_READY || shownPhase == PHASE_READY_BASE
        val pkgs = packageProgress.map { it.toMap() }
        return linkedMapOf(
            "available" to true,
            "ready" to readyMarker,
            "phase" to shownPhase,
            "progress" to (if (settled) 100 else progress.coerceIn(0, 100)),
            "receivedBytes" to (if (settled) ROOTFS_BYTES else receivedBytes),
            "totalBytes" to totalBytes,
            "error" to (error ?: ""),
            "rootfsPath" to rootfs.absolutePath,
            "sizeBytes" to size,
            "version" to VERSION,
            "detail" to detail,
            "baseReady" to hasBase,
            "catalogReady" to catalogOk,
            "packages" to pkgs,
            "selected" to LinkedHashMap(selected),
        )
    }

    /** 版本目录是否就绪（catalog.json 存在且能解析出至少一个包）。 */
    fun catalogReady(context: Context): Boolean {
        val app = context.applicationContext ?: context
        return catalogFromDisk(app).isNotEmpty()
    }

    /**
     * 通道 `sandboxCatalog` 的回包：`[{id,title,versions:[...]}]`。
     * 文件缺失/损坏 → 空列表（不抛）。
     */
    fun catalog(context: Context): List<Map<String, Any>> {
        val app = context.applicationContext ?: context
        return catalogFromDisk(app).map { it.toMap() }
    }

    /**
     * 准备基础环境（下载/解压 rootfs → 更新 apt 索引 → 读版本目录）。
     * **立刻返回**（后台线程）；返回是否真的启动了一个任务。
     *
     * 幂等：已有任务在跑 / 正在删除 / 已经准备好（base + apt + catalog）都返回
     * false。已经准备好时顺手把 phase 摆到 `ready_base`（已 ready 的保持 `ready`）。
     *
     * 已 `.dsh-ready` 但**没有** catalog（0.1.59 装的沙箱，或用户删了 catalog.json）
     * 时仍会跑一遍 apt 索引 + 目录：否则老用户可以进「Linux 沙箱安装」页却拿不到
     * 任何可选版本，功能等于不可用。此时 phase 走 `preparing`，完成后仍回到 `ready`。
     */
    fun prepare(context: Context): Boolean {
        val app = context.applicationContext ?: context
        val rootfs = rootfsDir(app)
        synchronized(stateLock) {
            if (removing) {
                Log.i(TAG, "prepare ignored: remove in progress")
                return false
            }
            if (workerRunning || isActivePhase(phase)) {
                Log.i(TAG, "prepare ignored: already running")
                return false
            }
            if (isPrepared(app)) {
                error = null
                detail = ""
                progress = 100
                phase = if (File(rootfs, READY_MARKER).isFile) PHASE_READY else PHASE_READY_BASE
                Log.i(TAG, "prepare skipped: already prepared")
                return false
            }
            cancelRequested = false
            error = null
            detail = ""
            progress = 0
            receivedBytes = 0
            totalBytes = ROOTFS_BYTES
            phase = if (isBaseReady(rootfs)) PHASE_PREPARING else PHASE_DOWNLOADING
            return launchLocked(app, TaskKind.PREPARE, emptyMap())
        }
    }

    /**
     * 按用户勾选的「软件 → 版本」开始安装。**立刻返回**（后台线程）。
     *
     * 校验（见 [validateSelections]）不通过时**不启动任务**：把中文原因写进
     * `status()["error"]`、保持当前 phase（`ready_base`/`ready`）并返回 false。
     */
    fun startInstall(context: Context, selections: Map<String, String>): Boolean {
        val app = context.applicationContext ?: context
        synchronized(stateLock) {
            if (removing) {
                error = "沙箱正在删除，请稍后重试"
                return false
            }
            if (workerRunning || isActivePhase(phase)) {
                error = "已有任务在进行，请先取消或等待完成"
                return false
            }
            if (!isPrepared(app)) {
                error = "基础环境还没准备好，请先准备 Linux 沙箱"
                return false
            }
            val catalogMap = catalogFromDisk(app).associate { it.id to it.versions }
            val check = validateSelections(selections, catalogMap)
            if (!check.ok) {
                error = check.error
                Log.i(TAG, "startInstall rejected: ${check.error}")
                return false
            }
            cancelRequested = false
            error = null
            detail = ""
            progress = 0
            selected = LinkedHashMap(check.selections)
            packageProgress = check.selections.map { (id, _) ->
                PkgProgress(id, packageTitle(id), PKG_PENDING, "")
            }
            phase = PHASE_INSTALLING
            return launchLocked(app, TaskKind.INSTALL, check.selections)
        }
    }

    /**
     * 兼容旧入口的「一键安装」：未准备就先准备（下载/解压/apt 索引/目录），
     * 再按默认 selections（六个组件都取最新）逐个安装。
     * **立刻返回**（后台线程）；已经在跑、正在删除或已经 ready 时幂等返回。
     */
    fun install(context: Context): Boolean {
        val app = context.applicationContext ?: context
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
            if (workerRunning || isActivePhase(phase)) {
                Log.i(TAG, "install ignored: already running")
                return false
            }
            cancelRequested = false
            error = null
            detail = ""
            progress = 0
            receivedBytes = 0
            totalBytes = ROOTFS_BYTES
            val defaults = defaultSelections()
            selected = LinkedHashMap(defaults)
            packageProgress = defaults.map { (id, _) ->
                PkgProgress(id, packageTitle(id), PKG_PENDING, "")
            }
            phase = when {
                !isBaseReady(rootfs) -> PHASE_DOWNLOADING
                !isPrepared(app) -> PHASE_PREPARING
                else -> PHASE_INSTALLING
            }
            return launchLocked(app, TaskKind.AUTO, defaults)
        }
    }

    /**
     * 取消安装。返回是否真的打断了一个在跑的任务。
     *
     * 置标志 + 断开下载连接 / 杀 PRoot。下载/解压阶段立刻把对外状态置回 `idle`
     * （保留已解压的 rootfs）；preparing/installing 阶段的最终 phase 由 worker 退出时
     * 按磁盘标记决定（已 ready → `ready`，基础在 → `ready_base`），因为那时才知道
     * 哪些软件已经装完。
     */
    fun cancel(): Boolean {
        synchronized(stateLock) {
            val active = workerRunning || isActivePhase(phase)
            cancelRequested = true
            runCatching { activeConnection?.disconnect() }
            runCatching { activeProcess?.destroyForcibly() }
            if (active) {
                if (phase == PHASE_DOWNLOADING || phase == PHASE_EXTRACTING) {
                    phase = PHASE_IDLE
                    progress = 0
                    receivedBytes = 0
                    error = null
                }
                return true
            }
            cancelRequested = false
            if (phase == PHASE_FAILED) {
                phase = PHASE_IDLE
                progress = 0
                receivedBytes = 0
                error = null
                detail = ""
            }
            return false
        }
    }

    /**
     * 删除整个沙箱目录。
     *
     * 顺序是硬约束：
     *
     * 1. 置 `removing`（此后 `install`/`prepare` 一律拒绝，不会并发重建）并 `cancel()`；
     * 2. **不持锁** join worker 线程直到它真正结束（期间反复补杀连接/进程）；
     * 3. 线程结束后才递归删除（**不跟随**符号链接）。
     *
     * 线程 30 秒仍未退出时不删、返回 false（安全失败），绝不边写边删。
     * 返回目录是否确实已不存在。
     */
    fun remove(context: Context): Boolean {
        val app = context.applicationContext ?: context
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
                        detail = ""
                        cancelRequested = false
                        packageProgress = emptyList()
                        selected = emptyMap()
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

    // ── 磁盘状态判定 ─────────────────────────────────────────────────────

    private fun isBaseReady(rootfs: File): Boolean =
        File(rootfs, BASE_MARKER).isFile || File(rootfs, READY_MARKER).isFile

    /** base + apt 索引 + 版本目录都就绪（`startInstall` 的前置条件）。 */
    private fun isPrepared(app: Context): Boolean {
        val rootfs = rootfsDir(app)
        return isBaseReady(rootfs) && aptMarkerFile(app).isFile && catalogReady(app)
    }

    private fun catalogFromDisk(app: Context): List<CatalogPkg> {
        val file = catalogFile(app)
        if (!file.isFile) return emptyList()
        return try {
            parseCatalogJson(file.readText())
        } catch (e: Throwable) {
            Log.w(TAG, "read catalog failed: ${e.message}", e)
            emptyList()
        }
    }

    /** 写版本目录 + apt 就绪标记（顺序：先目录、后标记）。 */
    private fun writeCatalog(app: Context, pkgs: List<CatalogPkg>) {
        try {
            val sandbox = sandboxDir(app)
            if (!sandbox.isDirectory && !sandbox.mkdirs()) {
                throw IOException("建不了沙箱目录：${sandbox.absolutePath}")
            }
            catalogFile(app).writeText(catalogToJson(pkgs))
            aptMarkerFile(app).writeText("")
        } catch (e: IOException) {
            throw IOException("写入版本目录失败：${reason(e)}", e)
        }
    }

    // ── worker 启动 ──────────────────────────────────────────────────────

    /** 在持有 [stateLock] 的情况下启动 worker；返回是否启动成功。 */
    private fun launchLocked(app: Context, kind: TaskKind, selections: Map<String, String>): Boolean {
        workerRunning = true
        val thread = Thread({ runTask(app, kind, selections) }, "dsh-sandbox")
        thread.isDaemon = true
        workerThread = thread
        return try {
            thread.start()
            true
        } catch (e: Exception) {
            workerThread = null
            workerRunning = false
            phase = PHASE_FAILED
            error = "无法启动安装线程：${e.message ?: e.javaClass.simpleName}"
            false
        }
    }

    // ── 后台流程 ─────────────────────────────────────────────────────────

    private class CancelledException : IOException("已取消")

    private fun checkCancelled() {
        if (cancelRequested) throw CancelledException()
    }

    private fun reason(e: Throwable): String =
        e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName

    private fun runTask(app: Context, kind: TaskKind, selections: Map<String, String>) {
        val sandbox = sandboxDir(app)
        val rootfs = File(sandbox, ROOTFS_DIR_NAME)
        val tmp = File(sandbox, ROOTFS_TMP_NAME)
        val part = File(sandbox, PART_NAME)
        try {
            // 线程刚起来就被取消（remove 先 cancel 再 join）：立刻退出，不碰目录。
            checkCancelled()
            if (!sandbox.isDirectory && !sandbox.mkdirs()) {
                throw IOException("建不了沙箱目录：${sandbox.absolutePath}")
            }
            File(app.filesDir, "tmp").mkdirs()

            ensureBase(app, rootfs, tmp, part)
            checkCancelled()
            applyConfigQuietly(app, rootfs)

            if (!isPrepared(app)) {
                phase = PHASE_PREPARING
                runAptPrepare(app, rootfs)
            }
            checkCancelled()

            if (kind == TaskKind.PREPARE) {
                finishPrepared(app, rootfs)
                return
            }

            phase = PHASE_INSTALLING
            progress = 0
            installSelected(app, rootfs, selections)
            checkCancelled()
            finishInstalled(app, rootfs, sandbox)
        } catch (e: CancelledException) {
            Log.i(TAG, "task cancelled")
            cleanupTemp(part, tmp)
            onCancelled(rootfs)
        } catch (e: Throwable) {
            // 取消可能发生在任何一步的窗口里（包括 apt 进程刚被 kill、退出码非 0
            // 恰好在检查取消标志之前返回）：只要 cancelRequested 在，就按取消收尾，
            // 不能把「用户取消」报成安装失败。
            if (cancelRequested) {
                Log.i(TAG, "task cancelled during ${e.javaClass.simpleName}")
                cleanupTemp(part, tmp)
                onCancelled(rootfs)
            } else {
                Log.w(TAG, "task failed", e)
                runCatching { deleteRecursively(tmp) }
                runCatching { if (!File(rootfs, BASE_MARKER).isFile) part.delete() }
                phase = PHASE_FAILED
                error = reason(e)
            }
        } finally {
            synchronized(stateLock) {
                workerRunning = false
                cancelRequested = false
                if (workerThread === Thread.currentThread()) workerThread = null
            }
        }
    }

    private fun cleanupTemp(part: File, tmp: File) {
        runCatching { part.delete() }
        runCatching { deleteRecursively(tmp) }
    }

    /**
     * 取消后的收尾：按磁盘上真实标记决定 phase，保留已装成功的软件，
     * 把「正在装」的那项退回 pending，**不写** `.dsh-ready`。
     */
    private fun onCancelled(rootfs: File) {
        error = null
        detail = ""
        val readyMarker = File(rootfs, READY_MARKER).isFile
        phase = when {
            readyMarker -> PHASE_READY
            isBaseReady(rootfs) -> PHASE_READY_BASE
            else -> PHASE_IDLE
        }
        progress = if (phase == PHASE_IDLE) 0 else 100
        if (phase == PHASE_IDLE) receivedBytes = 0
        synchronized(stateLock) {
            packageProgress = packageProgress.map {
                if (it.phase == PKG_INSTALLING) it.copy(phase = PKG_PENDING, detail = "") else it
            }
        }
    }

    private fun applyConfigQuietly(app: Context, rootfs: File) {
        runCatching { SandboxConfig.applyToRootfs(rootfs, SandboxConfig.readConfig(app)) }
            .onSuccess { warnings ->
                if (warnings.isNotEmpty()) {
                    Log.w(TAG, "apply sandbox config warnings: ${warnings.joinToString("；")}")
                }
            }
            .onFailure { Log.w(TAG, "apply sandbox config failed: ${it.message}", it) }
    }

    // ── 基础 rootfs ──────────────────────────────────────────────────────

    /**
     * 确保 `rootfs/` 是「解压 + 基础配置」完成的状态。已解压（`.dsh-base` /
     * `.dsh-ready` 在）就只幂等重跑基础配置，**不重新下载**（0.1.59 卡在装
     * 软件的用户点重试或准备时跳过 27 MB 下载）。
     */
    private fun ensureBase(app: Context, rootfs: File, tmp: File, part: File) {
        if (isBaseReady(rootfs)) {
            ensureBasicConfig(app, rootfs)
            progress = 100
            return
        }
        // 1) 下载 + 校验
        phase = PHASE_DOWNLOADING
        progress = 0
        receivedBytes = 0
        totalBytes = ROOTFS_BYTES
        detail = ""
        download(part)
        checkCancelled()
        verifyDownload(part)
        checkCancelled()

        // 2) 解压到 rootfs.tmp 并做基础配置
        phase = PHASE_EXTRACTING
        progress = 0
        detail = ""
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
            throw IOException("解压失败：${reason(e)}", e)
        }
        checkCancelled()
        ensureBasicConfig(app, tmp)
        checkCancelled()

        // 3) 原子替换 rootfs（旧树先删再 rename）
        deleteRecursively(rootfs)
        if (!tmp.renameTo(rootfs)) {
            throw IOException("解压失败：无法把 ${tmp.absolutePath} 移到 ${rootfs.absolutePath}")
        }
        runCatching { part.delete() }
        progress = 100
    }

    // ── apt 索引 + 版本目录 ──────────────────────────────────────────────

    private fun runAptPrepare(app: Context, rootfs: File) {
        detail = "正在更新软件源…"
        val update = runGuest(
            context = app,
            rootfs = rootfs,
            script = APT_UPDATE_COMMAND,
            timeoutMs = APT_UPDATE_TIMEOUT_MS,
            errorPrefix = "更新软件源失败",
            timeoutMessage = "更新软件源失败：超时（${APT_UPDATE_TIMEOUT_MS / 1000} 秒）",
            onLine = { detail = tailOf(it) },
        )
        if (update.exitCode != 0) {
            val last = update.lastLine.ifBlank { "apt-get 退出码 ${update.exitCode}" }
            throw IOException("更新软件源失败：$last")
        }
        checkCancelled()

        detail = "正在读取可选版本…"
        val cache = runGuest(
            context = app,
            rootfs = rootfs,
            script = aptCatalogCommand(),
            timeoutMs = APT_CATALOG_TIMEOUT_MS,
            errorPrefix = "读取可选版本失败",
            timeoutMessage = "读取可选版本失败：超时（${APT_CATALOG_TIMEOUT_MS / 1000} 秒）",
            onLine = { detail = tailOf(it) },
            collectOutput = true,
        )
        if (cache.exitCode != 0) {
            val last = cache.lastLine.ifBlank { "apt-cache 退出码 ${cache.exitCode}" }
            throw IOException("读取可选版本失败：$last")
        }
        checkCancelled()
        val pkgs = parseMadison(cache.output)
        if (pkgs.all { it.versions.isEmpty() }) {
            throw IOException("读取可选版本失败：软件源没有返回任何可用版本")
        }
        writeCatalog(app, pkgs)
        detail = ""
    }

    private fun finishPrepared(app: Context, rootfs: File) {
        detail = ""
        error = null
        progress = 100
        refreshSizeCache(app, rootfs)
        phase = if (File(rootfs, READY_MARKER).isFile) PHASE_READY else PHASE_READY_BASE
        Log.i(TAG, "sandbox base ready root=${rootfs.absolutePath}")
    }

    // ── 逐项安装 ─────────────────────────────────────────────────────────

    private fun installSelected(app: Context, rootfs: File, selections: Map<String, String>) {
        val entries = selections.entries.toList()
        if (entries.isEmpty()) throw InstallFailedException("没有选择要安装的软件")

        // preflight：修上次中断残留的 dpkg 状态。失败不阻断（与旧流程一致）。
        detail = "正在检查软件包状态…"
        runGuest(
            context = app,
            rootfs = rootfs,
            script = APT_PREFLIGHT_COMMAND,
            timeoutMs = PREFLIGHT_TIMEOUT_MS,
            errorPrefix = "检查软件包状态失败",
            timeoutMessage = "检查软件包状态超时（${PREFLIGHT_TIMEOUT_MS / 1000} 秒）",
            onLine = { detail = tailOf(it) },
        )
        checkCancelled()

        val total = entries.size
        for ((index, entry) in entries.withIndex()) {
            checkCancelled()
            val id = entry.key
            val version = entry.value
            val title = packageTitle(id)
            val spec = if (version.isEmpty()) id else "$id=$version"
            setPackageState(id, PKG_INSTALLING, "")
            detail = "正在安装「$title」…"
            var lastLine = ""

            val result: GuestResult = try {
                runGuest(
                    context = app,
                    rootfs = rootfs,
                    script = aptInstallCommand(spec),
                    timeoutMs = SINGLE_PKG_TIMEOUT_MS,
                    errorPrefix = "安装「$title」失败",
                    timeoutMessage = "安装「$title」超时（${SINGLE_PKG_TIMEOUT_MS / 1000} 秒）",
                    onLine = { line ->
                        val text = tailOf(line)
                        if (text.isNotEmpty() && text != lastLine) {
                            lastLine = text
                            setPackageDetail(id, text)
                            detail = text
                        }
                    },
                )
            } catch (e: CancelledException) {
                throw e
            } catch (e: IOException) {
                val msg = reason(e)
                setPackageState(id, PKG_FAILED, lastLine.ifBlank { msg })
                throw InstallFailedException(msg)
            }

            if (result.exitCode != 0) {
                val last = result.lastLine.ifBlank { "apt-get 退出码 ${result.exitCode}" }
                setPackageState(id, PKG_FAILED, last)
                throw InstallFailedException("安装「$title」失败：$last")
            }
            val binary = PACKAGE_BINARIES[id]
            if (binary != null && !File(rootfs, binary).exists()) {
                val msg = "安装「$title」失败：缺少 $binary"
                setPackageState(id, PKG_FAILED, lastLine.ifBlank { msg })
                throw InstallFailedException(msg)
            }
            setPackageState(id, PKG_DONE, lastLine)
            progress = (((index + 1) * 100) / total).coerceIn(0, 100)
            detail = "已安装「$title」（${index + 1}/$total）"
        }
    }

    private fun finishInstalled(app: Context, rootfs: File, sandbox: File) {
        try {
            File(rootfs, TOOLS_MARKER).writeText("")
            File(rootfs, READY_MARKER).writeText("")
            refreshSizeCache(app, rootfs)
        } catch (e: IOException) {
            throw IOException("软件已安装但无法写入完成标记（${reason(e)}）", e)
        }
        runCatching { File(sandbox, PART_NAME).delete() }
        phase = PHASE_READY
        progress = 100
        receivedBytes = ROOTFS_BYTES
        totalBytes = ROOTFS_BYTES
        error = null
        detail = DETAIL_DONE
        Log.i(TAG, "sandbox ready root=${rootfs.absolutePath}")
    }

    private fun setPackageState(id: String, newPhase: String, detailText: String) {
        synchronized(stateLock) {
            packageProgress = packageProgress.map {
                if (it.id == id) it.copy(phase = newPhase, detail = detailText) else it
            }
        }
    }

    private fun setPackageDetail(id: String, detailText: String) {
        synchronized(stateLock) {
            packageProgress = packageProgress.map {
                if (it.id == id && it.phase == PKG_INSTALLING) it.copy(detail = detailText) else it
            }
        }
    }

    // ── PRoot 执行器（apt 索引 / 逐项安装共用）───────────────────────────

    private class GuestResult(
        val exitCode: Int,
        val lastLine: String,
        val output: String,
    )

    /**
     * 在 PRoot 沙箱里跑一段 bash 脚本，**持续读走管道**（输出多时不阻塞进程）。
     *
     * * `onLine`：每读到一行就回调（写 `detail` / 单项进度）。
     * * 返回：[GuestResult]（退出码、最后一个非空行、可选的全量输出）。
     * * 抛出：取消 → [CancelledException]；超时/启动失败/缺 so → [IOException]
     *   （文案已带 `errorPrefix` 前缀，或直接用 `timeoutMessage`）。
     */
    private fun runGuest(
        context: Context,
        rootfs: File,
        script: String,
        timeoutMs: Long,
        errorPrefix: String,
        timeoutMessage: String,
        onLine: ((String) -> Unit)? = null,
        collectOutput: Boolean = false,
    ): GuestResult {
        val nativeDir = context.applicationInfo.nativeLibraryDir?.takeIf { it.isNotEmpty() }
            ?: throw IOException("$errorPrefix：nativeLibraryDir 不可用")
        val proot = File(nativeDir, "libdsh-proot.so")
        val loader = File(nativeDir, "libdsh-proot-loader.so")
        if (!proot.isFile) throw IOException("$errorPrefix：缺少 libdsh-proot.so")
        if (!loader.isFile) throw IOException("$errorPrefix：缺少 libdsh-proot-loader.so")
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
            script,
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
            throw IOException("$errorPrefix：无法启动 PRoot（${reason(e)}）", e)
        }
        activeProcess = process

        val tail = ArrayDeque<String>()
        val full = StringBuilder()
        val reader = Thread({
            try {
                process.inputStream.bufferedReader().use { input ->
                    while (true) {
                        val line = input.readLine() ?: break
                        synchronized(tail) {
                            tail.addLast(line)
                            while (tail.size > TAIL_LINES) tail.removeFirst()
                        }
                        if (collectOutput) {
                            synchronized(full) {
                                if (full.length < MAX_OUTPUT_CHARS) full.append(line).append('\n')
                            }
                        }
                        if (onLine != null) runCatching { onLine.invoke(line) }
                    }
                }
            } catch (_: IOException) {
                // 进程被取消/杀掉时管道会断，正常。
            }
        }, "dsh-sandbox-apt-tail").apply {
            isDaemon = true
            start()
        }

        val deadline = System.currentTimeMillis() + timeoutMs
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
                    throw IOException("$errorPrefix：被中断")
                }
                if (finished) break
                if (System.currentTimeMillis() > deadline) {
                    process.destroyForcibly()
                    throw IOException(timeoutMessage)
                }
            }
            if (cancelRequested) {
                process.destroyForcibly()
                throw CancelledException()
            }
            val code = process.exitValue()
            runCatching { reader.join(1000) }
            val lastLine = synchronized(tail) {
                tail.lastOrNull { it.isNotBlank() } ?: tail.lastOrNull() ?: ""
            }.trim().take(DETAIL_MAX)
            val output = if (collectOutput) synchronized(full) { full.toString() } else ""
            return GuestResult(code, lastLine, output)
        } finally {
            if (activeProcess === process) activeProcess = null
            if (process.isAlive) runCatching { process.destroyForcibly() }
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
                            throw IOException("下载失败：${reason(e)}", e)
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
            val msg = reason(e)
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
                throw IOException("下载失败：${reason(e)}", e)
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

    // ── 基础配置 ─────────────────────────────────────────────────────────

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
            throw IOException("基础配置失败：${reason(e)}", e)
        }
    }

    // ── 占用大小缓存 ──────────────────────────────────────────────────────

    private fun refreshSizeCache(context: Context, rootfs: File) {
        runCatching {
            val size = directorySize(rootfs)
            if (size > 0) File(sandboxDir(context), SIZE_CACHE_NAME).writeText(size.toString())
        }
    }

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
