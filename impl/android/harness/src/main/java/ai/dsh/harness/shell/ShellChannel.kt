// SPDX-License-Identifier: AGPL-3.0-only
// Copyright (c) 2026 TangkunNull https://github.com/TangkunNull/dsh-android

package ai.dsh.harness.shell

import java.io.ByteArrayOutputStream
import java.util.Locale
import org.json.JSONObject

/**
 * 一条能执行 shell 命令的通道。
 *
 * ## 为什么必须有这条通道（不是可选优化）
 *
 * 虚拟屏里跑的是**别人的应用**，两件事纯无障碍做不到：
 *
 * 1. **启动到指定 display**：`ActivityOptions.setLaunchDisplayId` 从 API 30 起被系统
 *    禁止（非系统应用只能把自己的 Activity 启动到自己建的屏上），启动第三方应用
 *    只能 `am start --display <id>`；
 * 2. **输入注入**：`AccessibilityService.dispatchGesture` 只作用于默认屏，
 *    指定 display 的手势只能 `input --display <id> ...`。
 *
 * 所以两条通道（Shizuku / 自连无线调试）实现的是同一个能力，不是两套功能。
 *
 * ## 为什么 exec 是 suspend 而不是阻塞
 *
 * 调用方有三处：Flutter 的 MethodChannel（主线程，绝不能阻塞）、本地 HTTP 工具
 * 服务（工作线程）、以及虚拟屏启动流程。用 suspend + `Dispatchers.IO` 让前两者
 * 都能直接 `launch`/`runBlocking`，不用各自维护线程池。
 */
interface ShellChannel {

    /** 通道种类。[id] 是给 Dart / 模型看的稳定字符串，不要跟着类名改。 */
    enum class Kind(val id: String) {
        SHIZUKU("shizuku"),
        ADB("adb"),
        NONE("none"),
        ;

        companion object {
            fun fromId(id: String?): Kind =
                values().firstOrNull { it.id == id } ?: NONE
        }
    }

    val kind: Kind

    /**
     * 现在能不能用。**必须便宜**：状态页每秒调一次，所以这里只查 binder/权限位，
     * 不建连接、不发命令。
     */
    fun isAvailable(): Boolean

    /**
     * 跑一条命令。
     *
     * 实现必须保证：超时返回 [ShellResult.timedOut]（不抛）、输出总量封顶
     * [ShellResult.MAX_OUTPUT_BYTES]、不把命令内容写进日志（可能含用户输入）。
     *
     * @throws ShellUnavailableException 通道在调用期间失效（binder 死了 / 连接断了）。
     */
    suspend fun exec(cmd: String, timeoutMs: Long = DEFAULT_TIMEOUT_MS): ShellResult

    companion object {
        /** 默认超时。`am start` 在冷启动的机器上可能到 2~3 秒，`dumpsys` 更慢。 */
        const val DEFAULT_TIMEOUT_MS = 10_000L
    }
}

/** 通道不可用。[code] 直接回给模型，所以是稳定字符串。 */
class ShellUnavailableException(val code: String, message: String) : Exception(message) {
    companion object {
        const val CODE = "phone-shell-unavailable"

        /** 给模型/用户看的统一说明：怎么把通道配起来。 */
        const val HINT =
            "虚拟屏需要一条 shell 通道：装 Shizuku 并授权，或在「设置 → 手机助手 → 虚拟屏」里用无线调试配对"
    }
}

/**
 * 一次命令的结果。
 *
 * [truncated] 单独一个字段而不是靠调用方比长度：截断过的输出如果当成完整输出
 * 解析（比如 `resolve-activity` 的最后一行），会得到一个**看起来正常但错误**的
 * 结论，比直接报错更难查。
 */
data class ShellResult(
    val exitCode: Int,
    val stdout: String,
    val stderr: String,
    val timedOut: Boolean,
    val truncated: Boolean,
) {
    val ok: Boolean get() = !timedOut && exitCode == 0

    /** 合并输出，诊断用。stdout 在前：正常输出比错误更常被需要。 */
    val allOutput: String get() = if (stderr.isEmpty()) stdout else "$stdout\n$stderr"

    fun toJson(): JSONObject = JSONObject()
        .put("exitCode", exitCode)
        .put("stdout", stdout)
        .put("stderr", stderr)
        .put("timedOut", timedOut)
        .put("truncated", truncated)

    companion object {
        /**
         * stdout + stderr 合计上限（64 KiB）。
         *
         * 为什么要有：`dumpsys window` 在有些 ROM 上是几百 KB，塞进 HTTP 响应、
         * 再塞进模型的上下文，一次就把预算烧完。64 KiB 足够覆盖我们所有命令的
         * 正常输出，也远小于一次 LLM 调用的成本。
         */
        const val MAX_OUTPUT_BYTES = 64 * 1024

        fun timeout(timeoutMs: Long, partialStdout: String = "", partialStderr: String = ""): ShellResult =
            ShellResult(
                exitCode = -1,
                stdout = partialStdout,
                stderr = partialStderr,
                timedOut = true,
                truncated = false,
            )

        /** 从用户服务返回的 JSON 还原。字段缺失按「有东西坏了」处理，不猜。 */
        fun fromJson(raw: String): ShellResult {
            val json = JSONObject(raw)
            return ShellResult(
                exitCode = json.optInt("exitCode", -1),
                stdout = json.optString("stdout", ""),
                stderr = json.optString("stderr", ""),
                timedOut = json.optBoolean("timedOut", false),
                truncated = json.optBoolean("truncated", false),
            )
        }
    }
}

/**
 * 输出缓冲：先写进内存，超过上限就**停止写入并置位**，而不是把已有内容丢掉。
 *
 * 丢掉前缀的做法会让 `resolve-activity --brief` 这类「关键信息在末尾」的命令
 * 永远解析不出来；保留前缀 + 明确标记截断，至少调用方知道自己看到的是开头。
 */
internal class CappedBuffer(private val cap: Int = ShellResult.MAX_OUTPUT_BYTES) {

    private val buffer = ByteArrayOutputStream()

    /** 是否已经发生过截断。 */
    @Volatile
    var truncated: Boolean = false
        private set

    val size: Int get() = buffer.size()

    fun write(src: ByteArray, offset: Int, length: Int): Int {
        if (length <= 0) return 0
        val room = cap - buffer.size()
        if (room <= 0) {
            truncated = true
            return 0
        }
        val take = minOf(room, length)
        buffer.write(src, offset, take)
        if (take < length) truncated = true
        return take
    }

    fun toByteArray(): ByteArray = buffer.toByteArray()

    fun toText(): String = String(buffer.toByteArray(), Charsets.UTF_8)
}

/**
 * 把任意命令文本塞进**单引号**里，供 `/system/bin/sh -c` 使用。
 *
 * 只在必要时用（`am` 的参数都是我们自己拼的，没有用户数据）。真正处理用户输入
 * 的地方（`input text`）走的是白名单，不靠转义 —— 见 `VirtualScreen.encodeText`。
 */
internal fun shellQuote(value: String): String = "'" + value.replace("'", "'\\''") + "'"

/** 日志里打命令时的脱敏：命令可能包含用户输入的文本。 */
internal fun redactCommand(cmd: String, maxChars: Int = 120): String {
    val flat = cmd.replace('\n', ' ').trim()
    if (flat.length <= maxChars) return flat
    return flat.substring(0, maxChars) + "…"
}

/** 统一的线程名，便于在 logcat 里筛。 */
internal fun shellThreadName(tag: String): String =
    String.format(Locale.US, "dsh-shell-%s", tag)

/**
 * 在独立线程上跑一段**阻塞**代码，硬超时。
 *
 * 为什么不用 `withTimeout`：binder 调用和 socket 读都不是可取消的挂起点。
 * `withTimeout` 只能把调用方从挂起中拉回来，被放弃的线程仍然卡在那里，
 * 而这里真正的风险是「一次 exec 卡住后整个工具服务排队」—— 那必须由调用方
 * 先拿到控制权。超时后线程被 leave 掉（daemon），由通道自己在下一次调用前
 * 重建连接。
 */
internal suspend fun <T> runBlockingWithTimeout(
    timeoutMs: Long,
    tag: String,
    onTimeout: () -> T,
    block: () -> T,
): T = kotlinx.coroutines.withContext(kotlinx.coroutines.Dispatchers.IO) {
    val executor = java.util.concurrent.Executors.newSingleThreadExecutor { r ->
        Thread(r, shellThreadName(tag)).apply { isDaemon = true }
    }
    try {
        val future = executor.submit(java.util.concurrent.Callable { block() })
        try {
            future.get(timeoutMs, java.util.concurrent.TimeUnit.MILLISECONDS)
        } catch (e: java.util.concurrent.TimeoutException) {
            future.cancel(true)
            onTimeout()
        } catch (e: java.util.concurrent.ExecutionException) {
            throw e.cause ?: e
        }
    } finally {
        executor.shutdownNow()
    }
}

