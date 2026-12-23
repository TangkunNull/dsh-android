// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android
// AGPL-3.0：可商用，但衍生必须开源；闭源商用需取得授权，见 COMMERCIAL.md。

package ai.dsh.harness.sandbox

import android.content.Context
import android.util.Log
import java.io.File
import java.io.IOException
import java.nio.file.Files

/**
 * Linux 沙箱的可配置项（「沙箱设置」页的后端）。
 *
 * ## 为什么存在 `filesDir/` 而不是 `filesDir/sandbox/`
 *
 * [SandboxManager.remove] 会删掉整个 `filesDir/sandbox/` 目录；配置必须活过
 * 「删除沙箱再重装」。所以 JSON 与给 C 垫片读的 env 文件都放在 `filesDir/` 根。
 *
 * ## 两份落盘文件
 *
 * * `sandbox_config.json`：唯一真相（JSON，固定枚举字符串）。
 * * `sandbox_config.env`：给 `sandbox_shell.c` 读的极简 `KEY=VALUE` 行
 *   （`ENABLED=1|0`、`DEFAULT_CWD=root|workspace`），无引号无空格。垫片在
 *   exec 时只做逐行字符串比较，不解析 JSON。
 *
 * ## 磁盘应用（DNS / apt 源 / 时区）
 *
 * [set] 会立刻把配置应用到已安装的 rootfs（如果存在）。任何一步磁盘写失败都不
 * 抛出到通道外：配置本身保存成功，失败原因作为 `applyWarning` 返回并记日志。
 *
 * 纯逻辑（值校验、JSON 读写、env 文本、apt 源改写、配置应用）都在本对象里，
 * 不依赖 Android framework，JVM 单测可直接断言（见 `SandboxConfigTest`）。
 *
 * ## 沙箱始终启用（0.1.59 起）
 *
 * 0.1.59 起 UI 已移除「启用 Linux 沙箱」开关：终端与 AI 命令只走 Linux 沙箱，
 * 不再回退系统 shell。因此后端把「始终启用」落到这里：
 *
 * * [Config.enabled] 是**只读恒为 `true`** 的派生字段，协议里保留它只为兼容。
 * * 旧版本留下的 `sandbox_config.json` 里的 `"enabled": false` 会被自动迁移：
 *   [readConfig] 读到就立刻回写为 `"enabled": true`；[set] 忽略传入的 `false`。
 * * [envText] 永远写 `ENABLED=1`，所以 C 垫片不会再看到 `ENABLED=0` 而报
 *   「已禁用」退出（垫片里那个分支保留作防御）。
 */
object SandboxConfig {
    private const val TAG = "DshSandboxConfig"

    /** 配置 JSON 文件名（位于 `filesDir/` 根，不在 `sandbox/` 下）。 */
    const val FILE_NAME = "sandbox_config.json"

    /** 给 C 垫片读的环境变量文件名（位于 `filesDir/` 根）。 */
    const val ENV_FILE_NAME = "sandbox_config.env"

    const val CWD_ROOT = "root"
    const val CWD_WORKSPACE = "workspace"

    const val MIRROR_ALIYUN = "aliyun"
    const val MIRROR_TUNA = "tuna"
    const val MIRROR_OFFICIAL = "official"

    const val DNS_DEFAULT = "default"
    const val DNS_ALIDNS = "alidns"
    const val DNS_114 = "114"
    const val DNS_GOOGLE = "google"

    const val TZ_SHANGHAI = "Asia/Shanghai"
    const val TZ_UTC = "UTC"

    private val CWD_VALUES = setOf(CWD_ROOT, CWD_WORKSPACE)
    private val MIRROR_VALUES = setOf(MIRROR_ALIYUN, MIRROR_TUNA, MIRROR_OFFICIAL)
    private val DNS_VALUES = setOf(DNS_DEFAULT, DNS_ALIDNS, DNS_114, DNS_GOOGLE)
    private val TZ_VALUES = setOf(TZ_SHANGHAI, TZ_UTC)

    private val APT_HOST_REGEX = Regex(
        "(https?://)(?:mirrors\\.aliyun\\.com|mirrors\\.tuna\\.tsinghua\\.edu\\.cn|deb\\.debian\\.org)",
    )

    /** 旧版 JSON 里残留的 `"enabled": false`（用于 0.1.59 自动迁移）。 */
    private val LEGACY_DISABLED_REGEX = Regex("\"enabled\"\\s*:\\s*false")

    /**
     * 校验后的强类型配置。非法值一律回落对应字段的默认值（不是保留旧值）。
     *
     * 注意 [enabled] 已不在构造参数里：沙箱自 0.1.59 起始终启用，不可能被构造成
     * 禁用状态，从类型上就堵住「写出 `ENABLED=0`」这条路。
     */
    data class Config(
        val defaultCwd: String = CWD_ROOT,
        val aptMirror: String = MIRROR_ALIYUN,
        val dns: String = DNS_DEFAULT,
        val timezone: String = TZ_SHANGHAI,
    ) {
        /**
         * 恒为 `true`（沙箱不再提供禁用开关）。保留只为与旧 JSON / 通道字段兼容；
         * 传进 [fromMap] 的任何 `enabled` 值都会被忽略。
         */
        val enabled: Boolean get() = true

        /** 通道 `sandboxGetConfig` / `sandboxSetConfig` 的字段名与 Dart 侧一一对应。 */
        fun toMap(): Map<String, Any> = linkedMapOf(
            "enabled" to enabled,
            "defaultCwd" to defaultCwd,
            "aptMirror" to aptMirror,
            "dns" to dns,
            "timezone" to timezone,
        )

        companion object {
            /**
             * 从任意 Map 读值：缺省/类型不对/不在枚举里 → 默认值。
             *
             * `enabled` 一律忽略（旧值 `false` 被强制纠正为启用）。
             */
            fun fromMap(raw: Map<*, *>?): Config = Config(
                defaultCwd = pick(raw?.get("defaultCwd"), CWD_VALUES, CWD_ROOT),
                aptMirror = pick(raw?.get("aptMirror"), MIRROR_VALUES, MIRROR_ALIYUN),
                dns = pick(raw?.get("dns"), DNS_VALUES, DNS_DEFAULT),
                timezone = pick(raw?.get("timezone"), TZ_VALUES, TZ_SHANGHAI),
            )

            private fun pick(value: Any?, allowed: Set<String>, fallback: String): String {
                val text = (value as? String)?.trim() ?: return fallback
                return if (allowed.contains(text)) text else fallback
            }
        }
    }

    // ── 路径 ────────────────────────────────────────────────────────────

    fun configFile(context: Context): File = File(context.filesDir, FILE_NAME)

    fun envFile(context: Context): File = File(context.filesDir, ENV_FILE_NAME)

    // ── 读写配置 ────────────────────────────────────────────────────────

    /**
     * 通道 `sandboxGetConfig` 的回包：始终包含五个字段（缺省与默认合并）。
     *
     * `enabled` 恒为 `true`：旧配置里的 `false` 已在 [readConfig] 中被迁移回写。
     */
    fun get(context: Context): Map<String, Any> = readConfig(context).toMap()

    /**
     * 通道 `sandboxSetConfig` 的回包：保存后的五个字段 + `ok` + `applyWarning`。
     *
     * `values` 允许只带部分字段（缺省字段沿用当前配置）；非法值回落默认值。
     * `enabled` 一律被忽略（旧 UI 传来的 `false` 会被强制纠正为启用）。
     * 保存 JSON 失败时回 `{...字段, ok:false, error}`（不抛异常）。
     */
    fun set(context: Context, values: Map<*, *>): Map<String, Any> {
        val app = context.applicationContext ?: context
        val current = readConfig(app)
        val merged = LinkedHashMap<Any?, Any?>(current.toMap())
        for ((key, value) in values) {
            if (key is String && merged.containsKey(key)) merged[key] = value
        }
        val cfg = Config.fromMap(merged)
        val warnings = ArrayList<String>()

        try {
            val file = configFile(app)
            file.parentFile?.let { if (!it.isDirectory) it.mkdirs() }
            file.writeText(toJson(cfg))
        } catch (e: Throwable) {
            val reason = e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName
            Log.w(TAG, "save config failed: $reason", e)
            return LinkedHashMap<String, Any>(cfg.toMap()).apply {
                put("ok", false)
                put("error", "保存沙箱配置失败：$reason")
            }
        }

        writeEnvFile(app, cfg)?.let { warnings.add(it) }
        val rootfs = File(File(app.filesDir, "sandbox"), "rootfs")
        if (rootfs.isDirectory) {
            warnings.addAll(applyToRootfs(rootfs, cfg))
        }
        if (warnings.isNotEmpty()) {
            Log.w(TAG, "apply config warnings: ${warnings.joinToString("；")}")
        }
        return LinkedHashMap<String, Any>(cfg.toMap()).apply {
            put("ok", true)
            put("applyWarning", warnings.joinToString("；"))
        }
    }

    /**
     * 读取当前配置（JSON 缺失/损坏/字段非法 → 默认值）。
     *
     * 0.1.59 迁移：如果旧文件里还留着 `"enabled": false`，这里顺手把它回写成
     * `"enabled": true`（失败只记日志，读到的配置本身已经恒为启用）。
     */
    internal fun readConfig(context: Context): Config {
        val file = configFile(context)
        if (!file.isFile) return Config()
        return try {
            val text = file.readText()
            val cfg = parseJson(text)
            if (LEGACY_DISABLED_REGEX.containsMatchIn(text)) {
                migrateLegacyEnabled(file, cfg)
            }
            cfg
        } catch (e: Throwable) {
            Log.w(TAG, "parse config failed: ${e.message}", e)
            Config()
        }
    }

    /** 把旧文件里的 `"enabled": false` 改写为启用（尽力而为，不抛异常）。 */
    private fun migrateLegacyEnabled(file: File, cfg: Config) {
        try {
            file.writeText(toJson(cfg))
            Log.i(TAG, "migrated legacy enabled=false to always-enabled config")
        } catch (e: Throwable) {
            Log.w(TAG, "migrate legacy enabled=false failed: ${e.message}", e)
        }
    }

    /**
     * 按当前 JSON 重写 env 文件。HarnessService 启动时调用：保证旧安装（没有
     * 该文件）也生成，且总是反映最新配置。失败只记日志（不阻断启动）。
     *
     * env 里的 `ENABLED=` 恒为 `1`，所以旧安装残留的 `ENABLED=0` 会被这里纠正。
     */
    fun ensureEnvFile(context: Context) {
        val app = context.applicationContext ?: context
        val cfg = readConfig(app)
        val error = writeEnvFile(app, cfg)
        if (error != null) Log.w(TAG, error)
    }

    private fun writeEnvFile(context: Context, cfg: Config): String? {
        return try {
            val file = envFile(context)
            file.parentFile?.let { if (!it.isDirectory) it.mkdirs() }
            file.writeText(envText(cfg))
            null
        } catch (e: IOException) {
            "写入沙箱配置环境文件失败：${e.message ?: e.javaClass.simpleName}"
        }
    }

    // ── 纯逻辑：JSON / env / 文本 ────────────────────────────────────────

    /** JSON 固定写 `"enabled": true`（沙箱始终启用，不再持久化禁用状态）。 */
    internal fun toJson(cfg: Config): String = buildString {
        append("{\n")
        append("  \"enabled\": ").append(cfg.enabled).append(",\n")
        append("  \"defaultCwd\": \"").append(cfg.defaultCwd).append("\",\n")
        append("  \"aptMirror\": \"").append(cfg.aptMirror).append("\",\n")
        append("  \"dns\": \"").append(cfg.dns).append("\",\n")
        append("  \"timezone\": \"").append(cfg.timezone).append("\"\n")
        append("}\n")
    }

    /**
     * 解析 JSON 文本。旧的 `"enabled": false` 仍能被解析出来，但 [Config.enabled]
     * 恒为 `true`（由 [readConfig] 负责回写修正）。
     */
    internal fun parseJson(text: String): Config {
        fun str(key: String): String? =
            Regex("\"${Regex.escape(key)}\"\\s*:\\s*\"([^\"]*)\"").find(text)?.groupValues?.get(1)

        return Config.fromMap(
            mapOf(
                "defaultCwd" to str("defaultCwd"),
                "aptMirror" to str("aptMirror"),
                "dns" to str("dns"),
                "timezone" to str("timezone"),
            ),
        )
    }

    /**
     * env 文件文本：固定 KEY=VALUE，无引号无空格，C 侧逐行比较。
     *
     * `ENABLED` 恒为 `1` —— 垫片遇到 `ENABLED=0` 会报「已禁用」退出（不回退 sh），
     * 所以这里绝不再输出 `0`。
     */
    internal fun envText(cfg: Config): String =
        "ENABLED=1\n" +
            "DEFAULT_CWD=${cfg.defaultCwd}\n"

    /** DNS 配置 → `/etc/resolv.conf` 文本。 */
    internal fun resolvConfText(dns: String): String {
        val normalized = if (DNS_VALUES.contains(dns)) dns else DNS_DEFAULT
        return when (normalized) {
            DNS_ALIDNS -> "nameserver 223.5.5.5\n"
            DNS_114 -> "nameserver 114.114.114.114\n"
            DNS_GOOGLE -> "nameserver 8.8.8.8\n"
            else -> "nameserver 223.5.5.5\n" +
                "nameserver 114.114.114.114\n" +
                "nameserver 8.8.8.8\n"
        }
    }

    /** apt 镜像枚举 → URI 主机名（非法值回落 aliyun）。 */
    internal fun mirrorHost(mirror: String): String = when (mirror) {
        MIRROR_TUNA -> "mirrors.tuna.tsinghua.edu.cn"
        MIRROR_OFFICIAL -> "deb.debian.org"
        else -> "mirrors.aliyun.com"
    }

    /**
     * 把 debian.sources 里的已知镜像主机统一换成目标主机，**保留协议与路径**
     * （`/debian`、`/debian-security`）。先把 aliyun/tuna/official 三个主机
     * 当成同一类归一，反复切换不会叠词（例如 aliyun→tuna→aliyun 仍干净）。
     */
    internal fun rewriteAptSources(text: String, mirror: String): String {
        val host = mirrorHost(mirror)
        return APT_HOST_REGEX.replace(text) { match ->
            match.groupValues[1] + host
        }
    }

    // ── 应用到 rootfs 磁盘 ───────────────────────────────────────────────

    /**
     * 把配置应用到 rootfs（resolv.conf / apt 源 / 时区）。rootfs 不存在时直接
     * 返回空列表（调用方在 set 前已判断，这里再兜一次）。
     *
     * 单个子项失败不影响其它子项，失败原因作为返回值（中文），不抛异常。
     *
     * @param createLink 创建符号链接（target, linkPath）。抽成参数是为了 JVM 单测
     *   不依赖 `android.system.Os`（可传 `Files.createSymbolicLink`）。
     */
    internal fun applyToRootfs(
        rootfs: File,
        cfg: Config,
        createLink: (String, String) -> Unit = ::defaultSymlink,
    ): List<String> {
        if (!rootfs.isDirectory) return emptyList()
        val warnings = ArrayList<String>()
        try {
            writeResolvConf(rootfs, cfg.dns)
        } catch (e: Throwable) {
            warnings.add("写入 DNS 配置失败：${reason(e)}")
        }
        try {
            applyAptMirror(rootfs, cfg.aptMirror)
        } catch (e: Throwable) {
            warnings.add("写入 apt 源失败：${reason(e)}")
        }
        try {
            applyTimezone(rootfs, cfg.timezone, createLink)
        } catch (e: Throwable) {
            warnings.add("应用时区失败：${reason(e)}")
        }
        return warnings
    }

    private fun writeResolvConf(rootfs: File, dns: String) {
        val etc = File(rootfs, "etc")
        if (!etc.isDirectory && !etc.mkdirs()) throw IOException("无法创建 etc 目录")
        File(etc, "resolv.conf").writeText(resolvConfText(dns))
    }

    private fun applyAptMirror(rootfs: File, mirror: String) {
        val sources = File(rootfs, "etc/apt/sources.list.d/debian.sources")
        if (!sources.isFile) return
        sources.writeText(rewriteAptSources(sources.readText(), mirror))
    }

    private fun applyTimezone(rootfs: File, timezone: String, createLink: (String, String) -> Unit) {
        val tz = if (TZ_VALUES.contains(timezone)) timezone else TZ_SHANGHAI
        val etc = File(rootfs, "etc")
        if (!etc.isDirectory && !etc.mkdirs()) throw IOException("无法创建 etc 目录")
        File(etc, "timezone").writeText("$tz\n")

        val zoneFile = File(rootfs, "usr/share/zoneinfo/$tz")
        if (!zoneFile.isFile) {
            // rootfs 里没有该时区数据（精简包可能缺）：只写 /etc/timezone 文本。
            return
        }
        val localtime = File(etc, "localtime")
        if (Files.isSymbolicLink(localtime.toPath()) || localtime.exists()) {
            if (localtime.isDirectory && !Files.isSymbolicLink(localtime.toPath())) {
                throw IOException("/etc/localtime 是目录，无法替换为符号链接")
            }
            Files.deleteIfExists(localtime.toPath())
        }
        createLink("/usr/share/zoneinfo/$tz", localtime.absolutePath)
        if (!Files.isSymbolicLink(localtime.toPath())) {
            throw IOException("创建 /etc/localtime 符号链接失败")
        }
    }

    /** Android 上用 Os.symlink（不依赖宿主 JVM API）；失败再退到 NIO。 */
    private fun defaultSymlink(target: String, link: String) {
        try {
            android.system.Os.symlink(target, link)
        } catch (e: Throwable) {
            Files.createSymbolicLink(File(link).toPath(), File(target).toPath())
        }
    }

    private fun reason(e: Throwable): String =
        e.message?.takeIf { it.isNotBlank() } ?: e.javaClass.simpleName
}
